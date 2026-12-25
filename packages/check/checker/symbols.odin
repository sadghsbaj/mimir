#+vet explicit-allocators
package checker

import "core:math"
import "core:strconv"
import "core:strings"
import "mimir:ast"
import "mimir:diag"
import sp "mimir:span"
import "mimir:str"
import "mimir:syntax"
import binder "mimir_check:binder"
import program "mimir_check:program"
import ct "mimir_check:types"

// =============================================================================
// Value-Side & Type-Side Symbol Resolution
// =============================================================================

// Compute (and cache) the value-side type of `sym_id` (variables, functions,
// Resolve an alias symbol respecting `esModuleInterop` / `allowSyntheticDefaultImports`.
@(private = "package", require_results)
_resolve_alias :: proc(c: ^Checker, sym_id: binder.Symbol_Id) -> (binder.Symbol_Id, bool) {
	allow_synth := c.opts.es_module_interop || c.opts.allow_synthetic_default_imports
	if resolved, ok := binder.resolve_alias(c.pb, sym_id, allow_synth); ok {
		return resolved, true
	}
	if !allow_synth {
		return binder.SYMBOL_ID_NONE, false
	}
	// Under `allowSyntheticDefaultImports` / `esModuleInterop`, a default import targeting
	// a named-only ambient module (e.g. `declare module "node:assert/strict"`) or a `.d.ts`/CJS
	// module synthesizes the module namespace symbol as its default export (matching `tsgo`).
	sym := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, sym_id))
	if sym == nil || .Alias not_in sym.flags {
		return binder.SYMBOL_ID_NONE, false
	}
	ainfo := binder.symbol_alias_info(c.pb, sym)
	if ainfo == nil || ainfo.kind != .Default_Import || len(ainfo.specifier) == 0 {
		return binder.SYMBOL_ID_NONE, false
	}
	if target_file, has_edge := binder.program_binder_get_module_edge(c.pb, ainfo.file, ainfo.specifier); has_edge {
		if tf := binder.get_file(c.pb, target_file); tf != nil && tf.module_symbol != binder.SYMBOL_ID_NONE {
			if _is_declaration_file(c, target_file) || _is_cjs_module_file(c, target_file) {
				return binder.get_canonical_symbol(c.pb, tf.module_symbol), true
			}
		}
		return binder.SYMBOL_ID_NONE, false
	}
	if amb := binder.get_ambient_module(c.pb, ainfo.specifier); amb != binder.SYMBOL_ID_NONE {
		return binder.get_canonical_symbol(c.pb, amb), true
	}
	return binder.SYMBOL_ID_NONE, false
}

@(private = "file", require_results)
_can_cache_symbol_result :: #force_inline proc "contextless" (c: ^Checker, hits_before: u32, result: ct.Type_Id) -> bool {
	if c.oom || c.instantiation_count > INSTANTIATION_COUNT_BUDGET {
		return false
	}
	if c.instantiation_limit_hits != hits_before && (result == ct.TYPE_ERROR || result == ct.TYPE_ANY) {
		return false
	}
	return true
}

// class constructors, enum objects, namespaces, modules, aliases).
@(require_results)
get_type_of_symbol :: proc(c: ^Checker, sym_id_in: binder.Symbol_Id) -> ct.Type_Id {
	if c == nil || c.pb == nil || sym_id_in == binder.SYMBOL_ID_NONE {
		return ct.TYPE_ERROR
	}
	sym_id := binder.get_canonical_symbol(c.pb, sym_id_in)
	if int(sym_id) >= len(c.symbol_types) {
		return ct.TYPE_ERROR
	}

	if cached := c.symbol_types[sym_id]; cached != ct.TYPE_NONE {
		return cached
	}

	// Resolving another symbol's value type must not inherit an outer conditional branch's
	// flow-narrowing stack (otherwise cached symbol types could be polluted by caller context).
	saved_cond_flow_len := c.cond_flow_active_len
	saved_cond_flow_contra := c.cond_flow_contravariant
	c.cond_flow_active_len = 0
	c.cond_flow_contravariant = false
	defer {
		c.cond_flow_active_len = saved_cond_flow_len
		c.cond_flow_contravariant = saved_cond_flow_contra
	}

	sym := binder.get_symbol(c.pb, sym_id)
	if sym == nil {
		return ct.TYPE_ERROR
	}

	hits_before := c.instantiation_limit_hits

	// Follow import / export / `import x = ...` aliases transparently.
	if .Alias in sym.flags && binder.symbol_alias_kind(c.pb, sym) != .None {
		if target_sym, ok := _resolve_alias(c, sym_id); ok && target_sym != sym_id {
			t := get_type_of_symbol(c, target_sym)
			if _can_cache_symbol_result(c, hits_before, t) {
				c.symbol_types[sym_id] = t
			}
			return t
		}
		if target_sym, ok := _resolve_wildcard_ambient_alias(c, sym); ok && target_sym != sym_id {
			t := get_type_of_symbol(c, target_sym)
			if _can_cache_symbol_result(c, hits_before, t) {
				c.symbol_types[sym_id] = t
			}
			return t
		}
		if _alias_targets_shorthand_ambient_module(c, sym) {
			c.symbol_types[sym_id] = ct.TYPE_ANY
			return ct.TYPE_ANY
		}
		return ct.TYPE_ERROR
	}

	// Global `globalThis` binding: build a lazy typed object (with readonly `globalThis`
	// self-property and O(1) on-demand global property resolution) instead of cycling to `any`.
	if sym.name == c.atom_globalthis && sym.parent == binder.SYMBOL_ID_NONE && (.Ambient in sym.flags) {
		gt := get_global_this_type(c, sym_id)
		c.symbol_types[sym_id] = gt
		return gt
	}

	// Cycle guard.
	if c.resolving_value[sym_id] {
		// In TypeScript, self-referencing variable initializers (e.g. `const codec = new Codec({ cb: () => codec })`)
		// break the value cycle as `any` rather than emitting `T3157 circular_type` (which is for type aliases).
		if (sym.flags & binder.SYMBOL_VARIABLE_MASK) != {} {
			if c.opts.no_implicit_any && _should_emit_circular_var_implicit_any(c, sym) {
				_emit_circular_implicit_any_diag(c, sym, "circular_var_implicit_any")
			}
			return ct.TYPE_ANY
		}
		_emit_circular_symbol_diag(c, sym)
		return ct.TYPE_ERROR
	}
	c.resolving_value[sym_id] = true
	_, _ = append(&c.resolution_stack, Resolution_Entry{sym = sym_id, kind = .Symbol_Value})
	defer {
		c.resolving_value[sym_id] = false
		_ = pop(&c.resolution_stack)
	}

	_register_symbol_display_name(c, sym_id)

	result := _compute_value_type_of_symbol(c, sym)
	if result == ct.TYPE_NONE {
		result = ct.TYPE_ANY
	}
	if _can_cache_symbol_result(c, hits_before, result) {
		c.symbol_types[sym_id] = result
	}
	return result
}

// Compute (and cache) the type-side declared type of `sym_id` (interfaces,
// class instance types, type aliases, type parameters, enum unions).
@(require_results)
get_declared_type_of_symbol :: proc(c: ^Checker, sym_id_in: binder.Symbol_Id) -> ct.Type_Id {
	if c == nil || c.pb == nil || sym_id_in == binder.SYMBOL_ID_NONE {
		return ct.TYPE_ERROR
	}
	sym_id := binder.get_canonical_symbol(c.pb, sym_id_in)
	if int(sym_id) >= len(c.declared_types) {
		return ct.TYPE_ERROR
	}

	if cached := c.declared_types[sym_id]; cached != ct.TYPE_NONE {
		return cached
	}

	// Resolving another symbol's declared type must not inherit an outer conditional branch's
	// flow-narrowing stack (otherwise cached symbol types could be polluted by caller context).
	saved_cond_flow_len := c.cond_flow_active_len
	saved_cond_flow_contra := c.cond_flow_contravariant
	c.cond_flow_active_len = 0
	c.cond_flow_contravariant = false
	defer {
		c.cond_flow_active_len = saved_cond_flow_len
		c.cond_flow_contravariant = saved_cond_flow_contra
	}

	sym := binder.get_symbol(c.pb, sym_id)
	if sym == nil {
		return ct.TYPE_ERROR
	}

	hits_before := c.instantiation_limit_hits

	if .Alias in sym.flags && binder.symbol_alias_kind(c.pb, sym) != .None {
		if target_sym, ok := _resolve_alias(c, sym_id); ok && target_sym != sym_id {
			t := get_declared_type_of_symbol(c, target_sym)
			if _can_cache_symbol_result(c, hits_before, t) {
				c.declared_types[sym_id] = t
			}
			return t
		}
		if target_sym, ok := _resolve_wildcard_ambient_alias(c, sym); ok && target_sym != sym_id {
			t := get_declared_type_of_symbol(c, target_sym)
			if _can_cache_symbol_result(c, hits_before, t) {
				c.declared_types[sym_id] = t
			}
			return t
		}
		if _alias_targets_shorthand_ambient_module(c, sym) {
			c.declared_types[sym_id] = ct.TYPE_ANY
			return ct.TYPE_ANY
		}
		return ct.TYPE_ERROR
	}

	_register_symbol_display_name(c, sym_id)

	// Interface and Class create a shell Object immediately (and cache it in `declared_types`)
	// BEFORE resolving heritage/members, enabling recursive self-referencing interfaces/classes cleanly!
	if .Class in sym.flags {
		return _create_class_instance_shell(c, sym)
	}
	if .Interface in sym.flags {
		return _create_interface_shell(c, sym)
	}

	// Cycle guard for type aliases / enums / type params.
	if c.resolving_declared[sym_id] {
		_emit_circular_symbol_diag(c, sym)
		return ct.TYPE_ERROR
	}
	c.resolving_declared[sym_id] = true
	_, _ = append(&c.resolution_stack, Resolution_Entry{sym = sym_id, kind = .Symbol_Declared})
	is_type_alias := .Type_Alias in sym.flags
	if is_type_alias {
		c.resolving_type_alias_depth += 1
	}

	result := _compute_declared_type_of_symbol(c, sym)

	if is_type_alias {
		c.resolving_type_alias_depth -= 1
	}
	c.resolving_declared[sym_id] = false
	_ = pop(&c.resolution_stack)

	if result == ct.TYPE_NONE {
		result = ct.TYPE_ERROR
	}
	if _can_cache_symbol_result(c, hits_before, result) {
		c.declared_types[sym_id] = result
	}

	if is_type_alias && c.resolving_type_alias_depth == 0 {
		if len(c.pending_deferred_types) > 0 {
			_drain_pending_deferred_types(c)
		}
		if c.members_resolving_depth == 0 && len(c.pending_constraint_checks) > 0 {
			_drain_pending_constraint_checks(c)
		}
	}
	return result
}

@(private = "file")
_emit_circular_symbol_diag :: proc(c: ^Checker, sym: ^binder.Check_Symbol) {
	if sym == nil || !binder.symbol_has_decls(sym) {
		return
	}
	ref := binder.symbol_first_decl(sym)
	f := binder.get_file(c.pb, ref.file)
	if f == nil || int(ref.node) >= len(f.nodes) {
		return
	}
	span := ast.node_span(f.nodes[ref.node])
	emit_diag(c, ref.file, span, diag.DIAG_T_CIRCULAR_TYPE, "circular_type", "", atom_str(c, sym.name))
}

// =============================================================================
// Value-Side Type Computation
// =============================================================================

@(private = "file", require_results)
_compute_value_type_of_symbol :: proc(c: ^Checker, sym: ^binder.Check_Symbol) -> ct.Type_Id {
	flags := sym.flags

	if .Class in flags {
		return _build_class_constructor_type(c, sym)
	}
	if (flags & binder.SYMBOL_ENUM_MASK) != {} {
		return _build_enum_value_type(c, sym)
	}
	if .Enum_Member in flags {
		return _resolve_enum_member_type(c, sym)
	}
	if .Function in flags {
		return _build_function_symbol_type(c, sym)
	}
	if (flags & binder.SYMBOL_VARIABLE_MASK) != {} {
		return _resolve_variable_symbol_type(c, sym)
	}
	if (flags & binder.SYMBOL_MODULE_MASK) != {} {
		return _build_namespace_value_type(c, sym)
	}
	if .Export_Value in flags {
		return _resolve_export_value_symbol_type(c, sym)
	}
	if .Property in flags || .Method in flags || (flags & binder.SYMBOL_ACCESSOR_MASK) != {} {
		if sym.parent != binder.SYMBOL_ID_NONE {
			parent_t := get_declared_type_of_symbol(c, sym.parent)
			if prop, ok := get_property_of_type(c, parent_t, sym.name); ok {
				return prop.type_id
			}
		}
	}
	return ct.TYPE_ANY
}

@(private = "file", require_results)
_compute_declared_type_of_symbol :: proc(c: ^Checker, sym: ^binder.Check_Symbol) -> ct.Type_Id {
	flags := sym.flags

	if .Type_Alias in flags {
		return _resolve_type_alias_body(c, sym)
	}
	if .Type_Parameter in flags {
		return _resolve_type_param_symbol(c, sym)
	}
	if (flags & binder.SYMBOL_ENUM_MASK) != {} {
		return _build_enum_declared_type(c, sym)
	}
	if .Enum_Member in flags {
		return _resolve_enum_member_type(c, sym)
	}
	return ct.TYPE_ERROR
}

// =============================================================================
// Variable, Parameter & Destructuring Symbol Type Resolution
// =============================================================================

@(private = "file", require_results)
_resolve_variable_symbol_type :: proc(c: ^Checker, sym: ^binder.Check_Symbol) -> ct.Type_Id {
	decl_ref := sym.value_declaration
	if decl_ref == binder.NODE_REF_NONE && binder.symbol_has_decls(sym) {
		decl_ref = binder.symbol_first_decl(sym)
	}
	if decl_ref == binder.NODE_REF_NONE {
		return ct.TYPE_ANY
	}
	save_diags := c.diags
	if _should_suppress_diags_for_file(c, decl_ref.file) {
		c.diags = nil
	}
	defer c.diags = save_diags
	f := binder.get_file(c.pb, decl_ref.file)
	if f == nil || int(decl_ref.node) >= len(f.nodes) {
		return ct.TYPE_ANY
	}

	node := f.nodes[decl_ref.node]
	#partial switch d in node {
	case ^ast.Variable_Declarator:
		if d == nil {
			return ct.TYPE_ANY
		}
		if d.type_annotation != nil {
			return get_type_from_type_annotation(c, decl_ref.file, d.type_annotation)
		}
		// Check secondary merged `declare var` declarations (e.g. lib.es5.d.ts + lib.dom.d.ts).
		extra_it := binder.symbol_decl_iter(c.pb, sym)
		for extra_ref in binder.symbol_decl_next(&extra_it) {
			if extra_ref == decl_ref {
				continue
			}
			ef := binder.get_file(c.pb, extra_ref.file)
			if ef == nil || int(extra_ref.node) >= len(ef.nodes) {
				continue
			}
			if ed, is_vd := ef.nodes[extra_ref.node].(^ast.Variable_Declarator); is_vd && ed != nil && ed.type_annotation != nil {
				return get_type_from_type_annotation(c, extra_ref.file, ed.type_annotation)
			}
		}
		if d.init != nil {
			if !c.in_const_context && _is_empty_array_literal(d.init) {
				return make_evolving_array_type(c)
			}
			// Pre-cache callable shell for arrow/function-expression initializers before inferring
			// their bodies so recursive closures (`const processError = (e: ZodError) => { ... processError(...) }`)
			// never emit a bogus `T3157 circular_type` diagnostic.
			if fn_t, is_fn_init := _resolve_function_init_variable_type(c, decl_ref.file, sym.id, d.init); is_fn_init {
				return fn_t
			}
			is_const := d.kind == .Const || d.kind == .Using || d.kind == .Await_Using
			init_t := check_expr(c, decl_ref.file, d.init)
			if is_const {
				return _strip_fresh_objects_only(c, init_t)
			}
			return widen_fresh_type(c, init_t)
		}
		// Check if inside for-in / for-of!
		if parent_id := f.parents[d.id]; parent_id != syntax.NODE_ID_NONE && int(parent_id) < len(f.nodes) {
			if vd, is_vd := f.nodes[parent_id].(^ast.Variable_Declaration); is_vd && vd != nil {
				if gp_id := f.parents[vd.id]; gp_id != syntax.NODE_ID_NONE && int(gp_id) < len(f.nodes) {
					#partial switch gp in f.nodes[gp_id] {
					case ^ast.For_In_Stmt:
						return ct.TYPE_STRING
					case ^ast.For_Of_Stmt:
						if gp != nil {
							elem_t := get_for_of_element_type(c, decl_ref.file, gp)
							if elem_t == ct.TYPE_ANY && c.opts.no_implicit_any && c.cur_inferred_returns != nil && c.cur_class_sym != binder.SYMBOL_ID_NONE {
								rhs_t := check_expr(c, decl_ref.file, gp.right)
								if rh := ct.store_header(&c.store, rhs_t); rh != nil && rh.symbol == c.cur_class_sym && (.Members_Resolving in rh.object_flags) {
									if _class_has_unannotated_iterator_method(c, c.cur_class_sym) {
										_emit_circular_implicit_any_diag(c, sym, "circular_return_implicit_any")
									}
								}
							}
							return elem_t
						}
					}
				}
			}
		}
		return ct.TYPE_ANY

	case ^ast.Formal_Parameter:
		if d == nil {
			return ct.TYPE_ANY
		}
		pt := get_type_from_type_annotation(c, decl_ref.file, d.type_annotation)
		if pt == ct.TYPE_NONE {
			if d.initializer != nil {
				pt = widen_fresh_type(c, check_expr(c, decl_ref.file, d.initializer))
			} else {
				pt = ct.TYPE_ANY
			}
		}
		if (.Optional in d.flags) && d.initializer == nil && c.opts.strict_null_checks {
			pt, _ = ct.make_union2(&c.store, pt, ct.TYPE_UNDEFINED)
		}
		return pt

	case ^ast.Formal_Parameter_Rest:
		if d == nil {
			return make_array_type(c, ct.TYPE_ANY, false)
		}
		if d.type_annotation != nil {
			return get_type_from_type_annotation(c, decl_ref.file, d.type_annotation)
		}
		return make_array_type(c, ct.TYPE_ANY, false)

	case ^ast.Binding_Ident:
		if d == nil {
			return ct.TYPE_ANY
		}
		return _resolve_destructured_binding_type(c, decl_ref.file, d.id)
	}
	return ct.TYPE_ANY
}

@(private = "file", require_results)
_resolve_destructured_binding_type :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	ident_node_id: syntax.Node_Id,
) -> ct.Type_Id {
	f := binder.get_file(c.pb, file_id)
	if f == nil || int(ident_node_id) >= len(f.parents) {
		return ct.TYPE_ANY
	}
	// Walk up to the enclosing Variable_Declarator, Catch_Param, Formal_Parameter, or For_In/For_Of.
	cur := f.parents[ident_node_id]
	for _ in 0 ..< 32 {
		if cur == syntax.NODE_ID_NONE || int(cur) >= len(f.nodes) {
			break
		}
		#partial switch n in f.nodes[cur] {
		case ^ast.Catch_Param:
			if n != nil {
				if n.type_annotation != nil {
					return get_type_from_type_annotation(c, file_id, n.type_annotation)
				}
				return ct.TYPE_UNKNOWN if c.opts.use_unknown_in_catch_variables else ct.TYPE_ANY
			}
		case ^ast.Variable_Declarator:
			if n != nil {
				root_t := ct.TYPE_ANY
				if n.type_annotation != nil {
					root_t = get_type_from_type_annotation(c, file_id, n.type_annotation)
				} else if n.init != nil {
					root_t = check_expr(c, file_id, n.init)
				}
				// Populate all bindings in the pattern (including this ident_node_id!).
				is_const := n.kind == .Const || n.kind == .Using || n.kind == .Await_Using
				_bind_pattern_types(c, file_id, n.binding, root_t, is_const, false)
				if sym_id := _node_symbol(c, file_id, ident_node_id); sym_id != binder.SYMBOL_ID_NONE {
					if t := c.symbol_types[sym_id]; t != ct.TYPE_NONE {
						return t
					}
				}
				return ct.TYPE_ANY
			}
		case ^ast.Formal_Parameter:
			if n != nil {
				root_t := get_type_from_type_annotation(c, file_id, n.type_annotation)
				if root_t == ct.TYPE_NONE {
					root_t = ct.TYPE_ANY
				}
				_bind_pattern_types(c, file_id, n.pattern, root_t, false, false)
				if sym_id := _node_symbol(c, file_id, ident_node_id); sym_id != binder.SYMBOL_ID_NONE {
					if t := c.symbol_types[sym_id]; t != ct.TYPE_NONE {
						return t
					}
				}
				return ct.TYPE_ANY
			}
		}
		cur = f.parents[cur]
	}
	return ct.TYPE_ANY
}

// =============================================================================
// Function Symbol Type (Overloads + Return Type Inference)
// =============================================================================

// Build a callable type for a variable initialized with an arrow function or function expression,
// caching its callable shell in `c.symbol_types[sym_id]` BEFORE inferring the body return type
// so self-referential closures (`const f = (x: T) => { f(x); }`) resolve without false circularity.
@(private = "file", require_results)
_resolve_function_init_variable_type :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	sym_id: binder.Symbol_Id,
	init: ast.Expr,
) -> (ct.Type_Id, bool) {
	unwrapped := ast.expr_without_parens(init)
	#partial switch fn in unwrapped {
	case ^ast.Arrow_Function_Expr:
		if fn == nil {
			return ct.TYPE_NONE, false
		}
		obj_id, err := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
		if err != nil {
			return ct.TYPE_ERROR, true
		}
		sig_id := _build_signature_from_parts(
			c,
			file_id,
			fn.id,
			fn.type_parameters,
			nil,
			fn.params,
			fn.return_type,
			false,
			false,
		)
		single_sig := [1]ct.Sig_Id{sig_id}
		_ = ct.object_freeze_members(&c.store, obj_id, nil, single_sig[:], nil, nil, nil)
		// Cache shell BEFORE inferring the body so recursive self-references hit cache cleanly.
		c.symbol_types[sym_id] = obj_id

		if fn.return_type == nil {
			is_async := .Async in fn.flags
			inferred := ct.TYPE_VOID
			body_block: ^ast.Function_Body
			body_expr: ast.Expr
			switch b in fn.body {
			case ^ast.Function_Body:
				body_block = b
				widened_tuple := false
				inferred = _infer_function_body_return_type(c, file_id, b, is_async, false, ct.TYPE_NONE, &widened_tuple, true)
				if widened_tuple && c.opts.no_implicit_any && !c.opts.strict_null_checks && !_is_js_file_id(c, file_id) && c.diags != nil {
					emit_diag(c, file_id, fn.span, diag.DIAG_T_IMPLICIT_ANY, "implicit_any_return", "type annotation", "")
				}
			case ast.Expr:
				body_expr = b
				save_diags := c.diags
				save_async := c.in_async
				c.diags = nil
				c.in_async = is_async
				c.flow_state.eval_depth += 1
				et := check_expr(c, file_id, b)
				c.flow_state.eval_depth -= 1
				c.diags = save_diags
				c.in_async = save_async
				et = widen_fresh_type(c, et)
				inferred = make_promise_type(c, unwrap_awaited_type(c, et)) if is_async else et
			}
			if sig := ct.store_signature(&c.store, sig_id); sig != nil {
				sig.return_type = inferred
				if !is_async && sig.predicate.kind == .None && len(sig.params) > 0 {
					params_snap, _ := make([]ct.Param_Info, len(sig.params), c.heap_alloc)
					defer delete(params_snap, c.heap_alloc)
					copy(params_snap, sig.params)
					if pred := infer_type_predicate_from_expr(c, file_id, params_snap, body_expr, body_block, inferred); pred.kind != .None {
						ct.store_signature(&c.store, sig_id).predicate = pred
					}
				}
			}
		}
		return obj_id, true

	case ^ast.Function_Node:
		if fn == nil {
			return ct.TYPE_NONE, false
		}
		obj_id, err := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
		if err != nil {
			return ct.TYPE_ERROR, true
		}
		sig_id := _build_signature_from_parts(
			c,
			file_id,
			fn.id,
			fn.type_parameters,
			fn.this_param,
			fn.params,
			fn.return_type,
			false,
			false,
		)
		single_sig := [1]ct.Sig_Id{sig_id}
		_ = ct.object_freeze_members(&c.store, obj_id, nil, single_sig[:], nil, nil, nil)
		c.symbol_types[sym_id] = obj_id
		_finish_function_node_signature_inference(c, file_id, fn, sig_id)
		return obj_id, true
	}
	return ct.TYPE_NONE, false
}

@(private = "file", require_results)
_build_function_symbol_type :: proc(c: ^Checker, sym: ^binder.Check_Symbol) -> ct.Type_Id {
	obj_id, err := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved}, sym.id, sym.name)
	if err != nil {
		return ct.TYPE_ERROR
	}
	mb_mark := member_builder_push(c)
	defer member_builder_pop(c, mb_mark)

	has_overloads := false
	ov_it := binder.symbol_decl_iter(c.pb, sym)
	for ref in binder.symbol_decl_next(&ov_it) {
		f := binder.get_file(c.pb, ref.file)
		if f == nil || int(ref.node) >= len(f.nodes) {
			continue
		}
		if fn, ok := f.nodes[ref.node].(^ast.Function_Node); ok && fn != nil && fn.body == nil {
			has_overloads = true
			break
		}
	}

	_Pending_Fn_Sig :: struct {
		file_id: binder.File_Id,
		fn:      ^ast.Function_Node,
		sig_id:  ct.Sig_Id,
	}
	pending_buf: [8]_Pending_Fn_Sig = ---
	pending_len := 0

	is_ambient_fn := _is_ambient_symbol(c, sym.id)
	fn_it := binder.symbol_decl_iter(c.pb, sym)
	for ref in binder.symbol_decl_next(&fn_it) {
		f := binder.get_file(c.pb, ref.file)
		if f == nil || int(ref.node) >= len(f.nodes) {
			continue
		}
		fn, ok := f.nodes[ref.node].(^ast.Function_Node)
		if !ok || fn == nil {
			continue
		}
		if c.diags != nil && !_should_suppress_diags_for_file(c, ref.file) && !_is_js_file_id(c, ref.file) {
			decl_ambient := is_ambient_fn || (.Declare in fn.flags)
			if (.Async in fn.flags) && decl_ambient {
				emit_diag(c, ref.file, fn.span, diag.DIAG_T_INVALID_AMBIENT_CONTEXT, "async_in_ambient_context")
			}
			if (.Generator in fn.flags) && fn.body == nil {
				if decl_ambient {
					emit_diag(c, ref.file, fn.span, diag.DIAG_T_INVALID_AMBIENT_CONTEXT, "generator_in_ambient_context")
				} else {
					emit_diag(c, ref.file, fn.span, diag.DIAG_T_OVERLOAD_INCOMPATIBLE, "generator_overload_signature")
				}
			}
			if fn.body == nil {
				_check_signature_params_no_initializers(c, ref.file, fn.params)
			}
		}
		// In TypeScript, if overload signatures exist, the implementation signature is NOT externally callable!
		if has_overloads && fn.body != nil {
			continue
		}
		sig_id := _build_signature_from_parts(
			c,
			ref.file,
			fn.id,
			fn.type_parameters,
			fn.this_param,
			fn.params,
			fn.return_type,
			false,
			false,
			fn.body == nil,
		)
		if c.diags != nil && !_should_suppress_diags_for_file(c, ref.file) && !_is_js_file_id(c, ref.file) {
			_check_fn_explicit_return_rules(c, ref.file, fn, sig_id)
		}
		member_builder_add_call_sig(c, mb_mark, sig_id)
		if fn.body != nil && (fn.return_type == nil || _is_js_file_id(c, ref.file)) {
			if pending_len < len(pending_buf) {
				pending_buf[pending_len] = _Pending_Fn_Sig{file_id = ref.file, fn = fn, sig_id = sig_id}
				pending_len += 1
			} else {
				_finish_function_node_signature_inference(c, ref.file, fn, sig_id)
			}
		}
	}

	member_builder_freeze(c, obj_id, mb_mark)
	// Cache callable shell BEFORE inferring unannotated bodies so direct recursive functions
	// (`function fact(n: number) { return n <= 1 ? 1 : n * fact(n - 1); }`) never emit T3157!
	c.symbol_types[sym.id] = obj_id

	for i in 0 ..< pending_len {
		pb_item := pending_buf[i]
		_finish_function_node_signature_inference(c, pb_item.file_id, pb_item.fn, pb_item.sig_id)
	}

	// If function is also merged with a namespace, include its exports as static properties!
	if sym.exports != binder.SYMBOL_TABLE_ID_NONE {
		_populate_exports_into_object(c, obj_id, sym.exports)
	}

	// Scan sibling expando property assignments (`function f() {}; f.marked = true;`) and attach
	// them onto `obj_id` so `f.marked` and `new.target.marked` resolve cleanly.
	_populate_function_expando_props(c, sym, obj_id)
	return obj_id
}

@(private = "file")
_populate_function_expando_props :: proc(
	c: ^Checker,
	sym: ^binder.Check_Symbol,
	obj_id: ct.Type_Id,
) {
	fn_name := atom_str(c, sym.name)
	if len(fn_name) == 0 {
		return
	}
	it := binder.symbol_decl_iter(c.pb, sym)
	for ref in binder.symbol_decl_next(&it) {
		f := binder.get_file(c.pb, ref.file)
		if f == nil || int(ref.node) >= len(f.nodes) || _is_declaration_file(c, ref.file) {
			continue
		}
		fn, ok := f.nodes[ref.node].(^ast.Function_Node)
		if !ok || fn == nil || fn.body == nil {
			continue
		}
		cur_id := fn.id
		if cur_id == syntax.NODE_ID_NONE || int(cur_id) >= len(f.parents) {
			continue
		}
		par_id := f.parents[cur_id]
		if par_id == syntax.NODE_ID_NONE || int(par_id) >= len(f.nodes) {
			continue
		}
		// Unwrap `export function f() {}` / `export default function f() {}`.
		#partial switch _ in f.nodes[par_id] {
		case ^ast.Export_Declaration, ^ast.Export_Default_Declaration:
			cur_id = par_id
			if int(cur_id) < len(f.parents) {
				par_id = f.parents[cur_id]
			}
		}
		if par_id == syntax.NODE_ID_NONE || int(par_id) >= len(f.nodes) {
			continue
		}
		sib_stmts: []ast.Stmt
		#partial switch par in f.nodes[par_id] {
		case ^ast.Program:
			if par != nil {
				sib_stmts = par.body
			}
		case ^ast.Block_Stmt:
			if par != nil {
				sib_stmts = par.body
			}
		case ^ast.Function_Body:
			if par != nil {
				sib_stmts = par.statements
			}
		case ^ast.Switch_Case:
			if par != nil {
				sib_stmts = par.consequent
			}
		case ^ast.Ts_Module_Block:
			if par != nil {
				sib_stmts = par.body
			}
		}
		if len(sib_stmts) < 2 {
			continue
		}

		expando_props: [dynamic; 16]ct.Prop_Info
		for st in sib_stmts {
			es, is_es := st.(^ast.Expr_Stmt)
			if !is_es || es == nil {
				continue
			}
			ae, is_ae := ast.expr_without_parens(es.expression).(^ast.Assignment_Expr)
			if !is_ae || ae == nil || ae.op != .Assign {
				continue
			}
			prop_name := ""
			obj_ir: ^ast.Ident_Ref
			#partial switch lhs in ae.left {
			case ^ast.Static_Member_Expr:
				if lhs != nil && !lhs.optional {
					if ir, is_ir := ast.expr_without_parens(lhs.object).(^ast.Ident_Ref); is_ir {
						obj_ir = ir
						prop_name = lhs.property.name
					}
				}
			case ^ast.Computed_Member_Expr:
				if lhs != nil && !lhs.optional {
					if ir, is_ir := ast.expr_without_parens(lhs.object).(^ast.Ident_Ref); is_ir {
						if sl, is_sl := ast.expr_without_parens(lhs.expression).(^ast.String_Literal); is_sl && sl != nil {
							obj_ir = ir
							prop_name = string(sl.value)
						}
					}
				}
			}
			if obj_ir == nil || obj_ir.name != fn_name || len(prop_name) == 0 {
				continue
			}
			prop_atom := intern_str(c, prop_name)
			if _, exists := ct.object_find_prop(&c.store, ct.store_object(&c.store, obj_id), prop_atom); exists {
				continue
			}
			save_diags := c.diags
			c.diags = nil
			c.flow_state.eval_depth += 1
			rhs_t := check_expr(c, ref.file, ae.right)
			c.flow_state.eval_depth -= 1
			c.diags = save_diags
			rhs_t = widen_fresh_type(c, rhs_t)
			replaced := false
			for &ep in expando_props {
				if ep.name == prop_atom {
					ep.type_id, _ = ct.make_union2(&c.store, ep.type_id, rhs_t)
					replaced = true
					break
				}
			}
			if !replaced && len(expando_props) < cap(expando_props) {
				append(&expando_props, ct.Prop_Info{
					name    = prop_atom,
					type_id = rhs_t,
					decl    = binder.Node_Ref{file = ref.file, node = ae.id},
				})
			}
		}
		for ep in expando_props {
			_ = ct.object_add_prop(&c.store, obj_id, ep)
		}
		break
	}
}

@(private = "file")
_finish_function_node_signature_inference :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	fn: ^ast.Function_Node,
	sig_id: ct.Sig_Id,
) {
	// Apply JS-only JSDoc `@param {T}` / `@returns {T}` types on unannotated `.js` functions.
	has_jsdoc_ret := false
	if _is_js_file_id(c, file_id) {
		jparams: [16]_Jsdoc_Param
		jcount, jret := _lookup_jsdoc_fn_types(c, file_id, fn.span.start, jparams[:])
		if sig := ct.store_signature(&c.store, sig_id); sig != nil {
			if jcount > 0 {
				for &sp_p in sig.params {
					if sp_p.type_id == ct.TYPE_ANY {
						pname := atom_str(c, sp_p.name)
						for ji in 0 ..< jcount {
							if jparams[ji].name == pname {
								sp_p.type_id = jparams[ji].type_id
								break
							}
						}
					}
				}
			}
			if fn.return_type == nil && jret != ct.TYPE_NONE {
				sig.return_type = jret
				has_jsdoc_ret = true
			}
		}
	}

	// If return type annotation is omitted on a function with a body, infer return type
	// and (TS 5.5) infer type predicates for single-return narrowing functions!
	if fn.return_type == nil && !has_jsdoc_ret && fn.body != nil {
		is_async := .Async in fn.flags
		is_gen := .Generator in fn.flags
		widened_tuple := false
		save_this := c.cur_this_type
		save_non_arrow := c.in_non_arrow_fn
		c.in_non_arrow_fn = true
		if sig := ct.store_signature(&c.store, sig_id); sig != nil && sig.this_param != ct.TYPE_NONE {
			c.cur_this_type = sig.this_param
		}
		inferred := _infer_function_body_return_type(c, file_id, fn.body, is_async, is_gen, ct.TYPE_NONE, &widened_tuple, fn.kind == .Expression)
		c.cur_this_type = save_this
		c.in_non_arrow_fn = save_non_arrow
		if widened_tuple && c.opts.no_implicit_any && !c.opts.strict_null_checks && !_is_js_file_id(c, file_id) && c.diags != nil {
			fn_name := fn.name.name if fn.name != nil else ""
			emit_diag(c, file_id, fn.span, diag.DIAG_T_IMPLICIT_ANY, "implicit_any_return", "type annotation", fn_name)
		}
		if sig := ct.store_signature(&c.store, sig_id); sig != nil {
			sig.return_type = inferred
			if !is_async && !is_gen && sig.predicate.kind == .None && len(sig.params) > 0 {
				params_snap, _ := make([]ct.Param_Info, len(sig.params), c.heap_alloc)
				defer delete(params_snap, c.heap_alloc)
				copy(params_snap, sig.params)
				if pred := infer_type_predicate_from_expr(c, file_id, params_snap, nil, fn.body, inferred); pred.kind != .None {
					ct.store_signature(&c.store, sig_id).predicate = pred
				}
			}
		}
	}
}

@(private = "package", require_results)
_build_function_node_signature :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	fn: ^ast.Function_Node,
	is_method: bool,
) -> ct.Sig_Id {
	sig_id := _build_signature_from_parts(
		c,
		file_id,
		fn.id,
		fn.type_parameters,
		fn.this_param,
		fn.params,
		fn.return_type,
		is_method,
		false,
		fn.body == nil,
	)
	_finish_function_node_signature_inference(c, file_id, fn, sig_id)
	return sig_id
}

@(private = "package", require_results)
_infer_function_body_return_type :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	body: ^ast.Function_Body,
	is_async: bool,
	is_gen: bool,
	contextual_ret: ct.Type_Id = ct.TYPE_NONE,
	out_widened_tuple: ^bool = nil,
	is_fn_expr_or_arrow: bool = false,
) -> ct.Type_Id {
	if body == nil {
		return make_promise_type(c, ct.TYPE_VOID) if is_async else ct.TYPE_VOID
	}

	returns, _ := make([dynamic]ct.Type_Id, 0, 4, c.heap_alloc)
	defer delete(returns)

	save_inf := c.cur_inferred_returns
	save_ret := c.cur_return_type
	save_async := c.in_async
	save_gen := c.in_generator
	c.cur_inferred_returns = &returns
	c.cur_return_type = contextual_ret
	c.in_async = is_async
	c.in_generator = is_gen
	defer {
		c.cur_inferred_returns = save_inf
		c.cur_return_type = save_ret
		c.in_async = save_async
		c.in_generator = save_gen
	}

	for stmt in body.statements {
		_collect_inferred_returns_in_stmt(c, file_id, stmt, &returns, contextual_ret)
	}

	raw_ret := ct.TYPE_VOID
	if len(returns) > 0 {
		u, _ := ct.make_union(&c.store, returns[:])
		if !c.opts.strict_null_checks && out_widened_tuple != nil && _tuple_has_nullish_widening(c, u) {
			out_widened_tuple^ = true
		}
		raw_ret = widen_fresh_type(c, u)
	} else if is_fn_expr_or_arrow && !is_gen && stmt_list_terminates_with_flow(c, file_id, body.statements) {
		// TypeScript infers `never` (not `void`) for arrow functions and function expressions
		// with zero return statements whose body end is unreachable (e.g. `() => { throw err; }`).
		raw_ret = ct.TYPE_NEVER
	}
	if is_async {
		return make_promise_type(c, unwrap_awaited_type(c, raw_ret))
	}
	return raw_ret
}

@(private = "file")
_collect_inferred_returns_in_stmt :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	stmt: ast.Stmt,
	returns: ^[dynamic]ct.Type_Id,
	contextual_ret: ct.Type_Id = ct.TYPE_NONE,
) {
	if stmt == nil {
		return
	}
	#partial switch s in stmt {
	case ^ast.Return_Stmt:
		if s == nil {
			return
		}
		if s.argument != nil {
			t := check_expr(c, file_id, s.argument, contextual_ret)
			_, _ = append(returns, t)
		} else {
			_, _ = append(returns, ct.TYPE_UNDEFINED)
		}
	case ^ast.Block_Stmt:
		if s != nil {
			for sub in s.body {
				_collect_inferred_returns_in_stmt(c, file_id, sub, returns, contextual_ret)
			}
		}
	case ^ast.If_Stmt:
		if s != nil {
			_collect_inferred_returns_in_stmt(c, file_id, s.consequent, returns, contextual_ret)
			_collect_inferred_returns_in_stmt(c, file_id, s.alternate, returns, contextual_ret)
		}
	case ^ast.While_Stmt:
		if s != nil {
			_collect_inferred_returns_in_stmt(c, file_id, s.body, returns, contextual_ret)
		}
	case ^ast.Do_While_Stmt:
		if s != nil {
			_collect_inferred_returns_in_stmt(c, file_id, s.body, returns, contextual_ret)
		}
	case ^ast.For_Stmt:
		if s != nil {
			_collect_inferred_returns_in_stmt(c, file_id, s.body, returns, contextual_ret)
		}
	case ^ast.For_In_Stmt:
		if s != nil {
			_collect_inferred_returns_in_stmt(c, file_id, s.body, returns, contextual_ret)
		}
	case ^ast.For_Of_Stmt:
		if s != nil {
			_collect_inferred_returns_in_stmt(c, file_id, s.body, returns, contextual_ret)
		}
	case ^ast.Switch_Stmt:
		if s != nil {
			for cs in s.cases {
				if cs == nil {
					continue
				}
				for sub in cs.consequent {
					_collect_inferred_returns_in_stmt(c, file_id, sub, returns, contextual_ret)
				}
			}
		}
	case ^ast.Try_Stmt:
		if s != nil {
			if s.block != nil {
				for sub in s.block.body {
					_collect_inferred_returns_in_stmt(c, file_id, sub, returns, contextual_ret)
				}
			}
			if s.handler != nil && s.handler.body != nil {
				for sub in s.handler.body.body {
					_collect_inferred_returns_in_stmt(c, file_id, sub, returns, contextual_ret)
				}
			}
			if s.finalizer != nil {
				for sub in s.finalizer.body {
					_collect_inferred_returns_in_stmt(c, file_id, sub, returns, contextual_ret)
				}
			}
		}
	case ^ast.Labeled_Stmt:
		if s != nil {
			_collect_inferred_returns_in_stmt(c, file_id, s.body, returns, contextual_ret)
		}
	}
}

// =============================================================================
// Interface, Class & Generic Reference Lazy Member Resolution
// =============================================================================

@(private = "file", require_results)
_create_interface_shell :: proc(c: ^Checker, sym: ^binder.Check_Symbol) -> ct.Type_Id {
	obj_id, err := ct.make_object_type(&c.store, {.Interface}, sym.id, sym.name)
	if err != nil {
		return ct.TYPE_ERROR
	}
	// Cache immediately so recursive references (`interface Node { next?: Node }`) hit cache!
	c.declared_types[sym.id] = obj_id

	// Create dedicated polymorphic `this` type parameter constrained to this interface.
	if this_tp, tp_err := ct.make_type_param(&c.store, sym.id, c.atom_this, obj_id, ct.TYPE_NONE, true, false); tp_err == nil {
		ct.store_object(&c.store, obj_id).this_type = this_tp
	}

	// Resolve type parameters from the merged declaration with the largest arity (handles merged
	// generic interfaces where a later declaration adds defaulted type parameters, e.g. `Foo<A>`
	// merged with `Foo<A, B = undefined>`), and unify type-param symbols across ALL declarations.
	best_tp_decl: ^ast.Ts_Type_Parameter_Declaration = nil
	best_tp_file := binder.FILE_ID_NONE
	best_tp_len := 0
	if_it := binder.symbol_decl_iter(c.pb, sym)
	for ref in binder.symbol_decl_next(&if_it) {
		f := binder.get_file(c.pb, ref.file)
		if f == nil || int(ref.node) >= len(f.nodes) {
			continue
		}
		if iface, ok := f.nodes[ref.node].(^ast.Ts_Interface_Declaration); ok && iface != nil {
			if iface.type_parameters != nil && len(iface.type_parameters.params) > best_tp_len {
				best_tp_decl = iface.type_parameters
				best_tp_file = ref.file
				best_tp_len = len(iface.type_parameters.params)
			}
		}
	}
	if best_tp_decl != nil {
		save_diags := c.diags
		if _should_suppress_diags_for_file(c, best_tp_file) {
			c.diags = nil
		}
		_register_and_resolve_object_type_params(c, sym, obj_id, best_tp_file, best_tp_decl)
		c.diags = save_diags
	}
	return obj_id
}

@(private = "file", require_results)
_create_class_instance_shell :: proc(c: ^Checker, sym: ^binder.Check_Symbol) -> ct.Type_Id {
	obj_id, err := ct.make_object_type(&c.store, {.Class, .Is_Class_Instance}, sym.id, sym.name)
	if err != nil {
		return ct.TYPE_ERROR
	}
	c.declared_types[sym.id] = obj_id

	// Create dedicated polymorphic `this` type parameter constrained to this class instance.
	if this_tp, tp_err := ct.make_type_param(&c.store, sym.id, c.atom_this, obj_id, ct.TYPE_NONE, true, false); tp_err == nil {
		ct.store_object(&c.store, obj_id).this_type = this_tp
	}

	cls_it := binder.symbol_decl_iter(c.pb, sym)
	for ref in binder.symbol_decl_next(&cls_it) {
		f := binder.get_file(c.pb, ref.file)
		if f == nil || int(ref.node) >= len(f.nodes) {
			continue
		}
		if cls, ok := f.nodes[ref.node].(^ast.Class_Node); ok && cls != nil {
			save_diags := c.diags
			if _should_suppress_diags_for_file(c, ref.file) {
				c.diags = nil
			}
			outer_buf: [8]ct.Type_Id = ---
			outer_tps: []ct.Type_Id
			outer_heap := false
			if cls.kind == .Expression {
				outer_tps, outer_heap = _collect_enclosing_type_params(c, ref.file, cls.id, outer_buf[:])
			}
			defer if outer_heap {
				delete(outer_tps, c.heap_alloc)
			}
			if cls.type_parameters != nil && len(cls.type_parameters.params) > 0 {
				_register_and_resolve_object_type_params(c, sym, obj_id, ref.file, cls.type_parameters, outer_tps)
			} else if len(outer_tps) > 0 {
				_ = ct.object_set_type_params(&c.store, obj_id, outer_tps)
				ct.store_object(&c.store, obj_id).outer_type_param_count = u16(len(outer_tps))
				ct.store_header(&c.store, obj_id).object_flags += {.Is_Generic_Object_Type}
			}
			c.diags = save_diags
			break
		}
	}
	return obj_id
}

// Allocate and attach Type_Parameter shells onto `obj_id` BEFORE resolving type-parameter
// constraints/defaults so recursive self-referential constraints (`class C<T extends C<T>>`,
// `interface AA<T extends AA<T>>`) see `obj_id`'s full arity immediately!
@(private = "file")
_register_and_resolve_object_type_params :: proc(
	c: ^Checker,
	sym: ^binder.Check_Symbol,
	obj_id: ct.Type_Id,
	file_id: binder.File_Id,
	tp_decl: ^ast.Ts_Type_Parameter_Declaration,
	outer_tps: []ct.Type_Id = nil,
) {
	if tp_decl == nil || len(tp_decl.params) == 0 {
		return
	}
	own_n := len(tp_decl.params)
	outer_n := len(outer_tps)
	n := outer_n + own_n
	shells_stack: [8]ct.Type_Id = ---
	shells, shells_heap := _stack_or_heap_alloc(ct.Type_Id, shells_stack[:], n, c.heap_alloc)
	if len(shells) != n {
		return
	}
	defer if shells_heap {
		delete(shells, c.heap_alloc)
	}
	if outer_n > 0 {
		copy(shells[:outer_n], outer_tps)
	}

	// Pass 1: create/reuse Type_Parameter shells and register them on `obj_id` BEFORE bounds!
	for &tp, i in tp_decl.params {
		psym := _node_symbol(c, file_id, tp.id)
		if psym != binder.SYMBOL_ID_NONE && int(psym) < len(c.declared_types) && c.declared_types[psym] != ct.TYPE_NONE {
			shells[outer_n + i] = c.declared_types[psym]
			continue
		}
		pname := intern_str(c, tp.name.name) if tp.name != nil else str.ATOM_NONE
		_register_symbol_display_name(c, psym)
		tp_decl_ref := binder.Node_Ref{file = file_id, node = tp.id}
		tid, _ := ct.make_type_param(&c.store, psym, pname, ct.TYPE_NONE, ct.TYPE_NONE, false, .Const in tp.flags, tp_decl_ref, tp.default_type != nil)
		if psym != binder.SYMBOL_ID_NONE && int(psym) < len(c.declared_types) {
			c.declared_types[psym] = tid
		}
		shells[outer_n + i] = tid
	}
	_ = ct.object_set_type_params(&c.store, obj_id, shells)
	if outer_n > 0 {
		ct.store_object(&c.store, obj_id).outer_type_param_count = u16(outer_n)
	}
	ct.store_header(&c.store, obj_id).object_flags += {.Is_Generic_Object_Type}
	_unify_merged_type_params(c, sym, shells[outer_n:])

	// Pass 2: resolve constraints, defaults, and default-vs-constraint checks with shells live.
	// When inside an active type-alias resolution AND a constraint/default actually references
	// a currently-resolving type alias (e.g. `type SchemaNode = StringSchema | ArraySchema<SchemaNode>`
	// where `interface ArraySchema<Item extends SchemaNode>`), defer Pass 2 until the enclosing
	// type alias finishes resolving so constraints/defaults do not trigger false `T3157 circular_type`!
	if c.resolving_type_alias_depth > 0 && _tp_decl_refs_resolving_alias(c, file_id, tp_decl) {
		_, _ = append(&c.pending_deferred_types, Pending_Deferred_Type{
			type_id   = obj_id,
			file_id   = file_id,
			node      = tp_decl.id,
			kind      = .Object_Type_Param_Bounds,
			this_type = c.cur_this_type,
		})
		return
	}
	// Increment `members_resolving_depth` so self-referential type-param constraints
	// (`interface Foo<T extends Foo<T>>`, `interface Bar<T extends Bar<T>> extends Foo<T>`)
	// defer constraint checks until `T`'s own constraint is populated!
	c.members_resolving_depth += 1
	tparams := _resolve_type_param_list(c, file_id, tp_decl)
	delete(tparams, c.heap_alloc)
	c.members_resolving_depth -= 1
	if c.members_resolving_depth == 0 && c.resolving_type_alias_depth == 0 && len(c.pending_constraint_checks) > 0 {
		_drain_pending_constraint_checks(c)
	}
}

// Map type-parameter symbols from secondary merged declarations of a generic interface/class
// to the canonical Type_Ids created by the primary declaration.
@(private = "file")
_unify_merged_type_params :: proc(c: ^Checker, sym: ^binder.Check_Symbol, canonical: []ct.Type_Id) {
	if len(canonical) == 0 || !binder.symbol_has_multiple_decls(sym) {
		return
	}
	it := binder.symbol_decl_iter(c.pb, sym)
	for ref in binder.symbol_decl_next(&it) {
		f := binder.get_file(c.pb, ref.file)
		if f == nil || int(ref.node) >= len(f.nodes) {
			continue
		}
		tp_decl: ^ast.Ts_Type_Parameter_Declaration
		#partial switch d in f.nodes[ref.node] {
		case ^ast.Ts_Interface_Declaration:
			if d != nil {
				tp_decl = d.type_parameters
			}
		case ^ast.Class_Node:
			if d != nil {
				tp_decl = d.type_parameters
			}
		}
		if tp_decl == nil {
			continue
		}
		for &param, idx in tp_decl.params {
			if idx >= len(canonical) {
				break
			}
			psym := _node_symbol(c, ref.file, param.id)
			if psym != binder.SYMBOL_ID_NONE && int(psym) < len(c.declared_types) && c.declared_types[psym] == ct.TYPE_NONE {
				c.declared_types[psym] = canonical[idx]
			}
		}
	}
}

// Lazily populate properties, signatures, indexers, and inherited heritage members of any Object type.
ensure_object_members_resolved :: proc(c: ^Checker, type_id: ct.Type_Id) {
	if c == nil || type_id == ct.TYPE_NONE {
		return
	}
	h := ct.store_header(&c.store, type_id)
	if h == nil || h.kind != .Object {
		return
	}
	if (.Members_Resolved in h.object_flags) || (.Members_Resolving in h.object_flags) {
		return
	}
	// Keep deferred class constructor shells empty while the class is still mid-heritage-resolution
	// so circular mixin bases (`class Base extends Doc<typeof Sub>; class Sub extends Mixin(Base)`)
	// observe no construct signatures during the cycle instead of looping or fabricating one.
	if (.Is_Constructor_Type in h.object_flags) && h.symbol != binder.SYMBOL_ID_NONE && _is_in_heritage_stack(c, h.symbol) {
		return
	}
	// Mark resolving (NOT yet resolved) up-front so recursive cycles do not loop infinitely
	// while re-entrant heritage merges detect that `type_id` is still incomplete!
	h.object_flags += {.Members_Resolving}
	c.members_resolving_depth += 1

	_resolve_object_members_body(c, type_id)

	if h_done := ct.store_header(&c.store, type_id); h_done != nil {
		h_done.object_flags -= {.Members_Resolving}
		// If `type_id` is a generic `Type_Reference` or lazy `.Instantiated` anonymous object
		// whose `target` is STILL mid-resolution on the active stack, leave `.Members_Resolved`
		// unset so a subsequent lookup or replayed heritage merge completes all remaining members!
		target_incomplete := false
		if (.Reference in h_done.object_flags) || (.Instantiated in h_done.object_flags) {
			if ref_obj := ct.store_object(&c.store, type_id); ref_obj != nil && ref_obj.target != ct.TYPE_NONE {
				if th := ct.store_header(&c.store, ref_obj.target); th != nil && (.Members_Resolving in th.object_flags) {
					target_incomplete = true
				}
			}
		}
		if !target_incomplete {
			h_done.object_flags += {.Members_Resolved}
			if (.Instantiated in h_done.object_flags) && (.Reference not_in h_done.object_flags) {
				h_done.object_flags -= {.Contains_Type_Variables_Computed, .Contains_Type_Variables}
			}
		}
	}
	c.members_resolving_depth -= 1

	// Replay any heritage merges that ran while `type_id` was still mid-resolution.
	if len(c.pending_heritage_merges) > 0 {
		_drain_pending_heritage_merges(c, type_id)
	}

	// Validate explicit TS 4.7 `in` / `out` variance annotations ONCE per generic interface or class
	// after `.Members_Resolved` is set and heritage merges are complete.
	if c.diags != nil {
		if h_var := ct.store_header(&c.store, type_id); h_var != nil && h_var.kind == .Object &&
			(.Reference not_in h_var.object_flags) &&
			((.Interface in h_var.object_flags) || (.Class in h_var.object_flags)) {
			if obj_var := ct.store_object(&c.store, type_id); obj_var != nil && len(ct.object_type_params(&c.store, obj_var)) > int(obj_var.outer_type_param_count) {
				_check_explicit_variance_annotations(c, binder.FILE_ID_NONE, type_id)
			}
		}
	}

	// Once all active object member & type alias resolutions have unwound, run deferred type-arg
	// constraint checks so mutually recursive interfaces and aliases are 100% complete!
	if c.members_resolving_depth == 0 && c.resolving_type_alias_depth == 0 && len(c.pending_constraint_checks) > 0 {
		_drain_pending_constraint_checks(c)
	}
}

@(private = "file", require_results)
_has_pending_heritage_dst :: proc "contextless" (c: ^Checker, dst_id: ct.Type_Id) -> bool {
	for entry in c.pending_heritage_merges {
		if entry.dst == dst_id {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_ref_target_of :: proc "contextless" (c: ^Checker, type_id: ct.Type_Id) -> ct.Type_Id {
	h := ct.store_header(&c.store, type_id)
	if h == nil || h.kind != .Object || (.Reference not_in h.object_flags) {
		return ct.TYPE_NONE
	}
	obj := ct.store_object(&c.store, type_id)
	return obj.target if obj != nil else ct.TYPE_NONE
}

@(private = "file")
_drain_pending_heritage_merges :: proc(c: ^Checker, completed_base: ct.Type_Id) {
	// Propagate transitively: if `B` waited on `A` (or `A<T...>`), and `C` waited on `B`,
	// replay `B <- entry.base` then `C <- entry.base`.
	worklist, w_err := make([dynamic]ct.Type_Id, 0, 8, c.heap_alloc)
	if w_err != nil {
		return
	}
	defer delete(worklist)
	_, _ = append(&worklist, completed_base)

	ready, d_err := make([dynamic]Pending_Heritage_Merge, 0, 8, c.heap_alloc)
	if d_err != nil {
		return
	}
	defer delete(ready)

	for work_idx := 0; work_idx < len(worklist) && len(c.pending_heritage_merges) > 0; work_idx += 1 {
		cur_base := worklist[work_idx]
		clear(&ready)

		write_i := 0
		for i in 0 ..< len(c.pending_heritage_merges) {
			entry := c.pending_heritage_merges[i]
			if entry.base == cur_base || _ref_target_of(c, entry.base) == cur_base {
				_, _ = append(&ready, entry)
			} else {
				c.pending_heritage_merges[write_i] = entry
				write_i += 1
			}
		}
		resize(&c.pending_heritage_merges, write_i)

		for pair in ready {
			_merge_base_type_into_object(c, pair.dst, pair.base)
			already_queued := false
			for w in worklist {
				if w == pair.dst {
					already_queued = true
					break
				}
			}
			if !already_queued {
				_, _ = append(&worklist, pair.dst)
			}
		}
	}
}

@(private = "package")
_drain_pending_constraint_checks :: proc(c: ^Checker) {
	if c.diags == nil {
		return
	}
	MAX_CONSTRAINT_DRAIN_ROUNDS :: 256
	rounds := 0
	for len(c.pending_constraint_checks) > 0 {
		rounds += 1
		if rounds > MAX_CONSTRAINT_DRAIN_ROUNDS {
			clear(&c.pending_constraint_checks)
			return
		}
		batch, err := make([]Pending_Constraint_Check, len(c.pending_constraint_checks), c.heap_alloc)
		if err != nil {
			clear(&c.pending_constraint_checks)
			return
		}
		copy(batch, c.pending_constraint_checks[:])
		clear(&c.pending_constraint_checks)
		for chk in batch {
			if c.diags == nil {
				continue
			}
			check_con := get_type_with_this_argument(c, chk.constraint, chk.arg)
			if !is_type_assignable_to(c, chk.arg, check_con) {
				err_code := chk.code if chk.code != 0 else diag.DIAG_T_TYPE_ARG_CONSTRAINT
				err_tag := chk.tag if len(chk.tag) > 0 else "type_arg_constraint"
				emit_assign_error(
					c,
					chk.file_id,
					chk.span,
					err_code,
					chk.arg,
					check_con,
					err_tag,
				)
			}
		}
		delete(batch, c.heap_alloc)
	}
}

@(private = "file")
_resolve_object_members_body :: proc(c: ^Checker, type_id: ct.Type_Id) {
	h := ct.store_header(&c.store, type_id)
	obj := ct.store_object(&c.store, type_id)
	if h == nil || obj == nil {
		return
	}

	// Case 0: Deferred class constructor shell created while the class was mid-heritage-resolution.
	if .Is_Constructor_Type in h.object_flags {
		if h.symbol != binder.SYMBOL_ID_NONE {
			if sym := binder.get_symbol(c.pb, h.symbol); sym != nil {
				_ = _populate_class_constructor_type(c, sym, type_id)
			}
		}
		return
	}

	// Case 1: Generic Type_Reference (`Box<number>`, `Array<string>`, `Promise<User>`).
	if (.Reference in h.object_flags) && obj.target != ct.TYPE_NONE {
		target := obj.target

		ensure_object_members_resolved(c, target)
		tobj := ct.store_object(&c.store, target)
		if tobj == nil {
			return
		}

		mapper := _get_or_create_ref_mapper(c, type_id, target)

		// Snapshot target's members before instantiating (store arrays may grow!).
		tobj = ct.store_object(&c.store, target)
		t_props := ct.object_props(&c.store, tobj)
		t_calls := ct.object_call_sigs(&c.store, tobj)
		t_ctors := ct.object_construct_sigs(&c.store, tobj)
		t_idxs := ct.object_index_infos(&c.store, tobj)

		props_stack: [16]ct.Prop_Info = ---
		props_snap, props_heap := _stack_or_heap_copy(t_props, props_stack[:], c.heap_alloc)
		defer if props_heap {
			delete(props_snap, c.heap_alloc)
		}

		calls_stack: [8]ct.Sig_Id = ---
		calls_snap, calls_heap := _stack_or_heap_copy(t_calls, calls_stack[:], c.heap_alloc)
		defer if calls_heap {
			delete(calls_snap, c.heap_alloc)
		}

		ctors_stack: [8]ct.Sig_Id = ---
		ctors_snap, ctors_heap := _stack_or_heap_copy(t_ctors, ctors_stack[:], c.heap_alloc)
		defer if ctors_heap {
			delete(ctors_snap, c.heap_alloc)
		}

		idx_stack: [4]ct.Index_Info = ---
		idx_snap, idx_heap := _stack_or_heap_copy(t_idxs, idx_stack[:], c.heap_alloc)
		defer if idx_heap {
			delete(idx_snap, c.heap_alloc)
		}

		mb_mark := member_builder_push(c)
		defer member_builder_pop(c, mb_mark)

		for p in props_snap {
			// Reuse properties already materialized lazily via `get_instantiated_property_of_ref`
			// so we always freeze once into exact-sized arena_alloc slices (0 post-freeze reallocs!).
			if existing, already := ct.object_find_prop(&c.store, ct.store_object(&c.store, type_id), p.name); already {
				member_builder_add_prop(c, mb_mark, existing^)
				continue
			}
			np := p
			if mapper != ct.MAPPER_ID_NONE {
				np.type_id = _rebind_instantiated_callable_tparams(c, instantiate_type(c, p.type_id, mapper), mapper)
				if p.write_type_id != ct.TYPE_NONE {
					np.write_type_id = instantiate_type(c, p.write_type_id, mapper)
				}
			}
			member_builder_add_prop(c, mb_mark, np)
		}
		for sid in calls_snap {
			ns := _rebind_instantiated_sig_tparams(c, instantiate_signature(c, sid, mapper), mapper) if mapper != ct.MAPPER_ID_NONE else sid
			member_builder_add_call_sig(c, mb_mark, ns, true)
		}
		for sid in ctors_snap {
			ns := _rebind_instantiated_sig_tparams(c, instantiate_signature(c, sid, mapper), mapper) if mapper != ct.MAPPER_ID_NONE else sid
			member_builder_add_construct_sig(c, mb_mark, ns, true)
		}
		for ii in idx_snap {
			nii := ii
			if mapper != ct.MAPPER_ID_NONE {
				nii.key_type = instantiate_type(c, ii.key_type, mapper)
				nii.value_type = instantiate_type(c, ii.value_type, mapper)
			}
			member_builder_add_index_info(c, mb_mark, nii, true)
		}
		// Preserve any pre-existing base types before freezing exact-sized slices.
		if cur_obj := ct.store_object(&c.store, type_id); cur_obj != nil && cur_obj.members_id != ct.MEMBERS_ID_NONE {
			for bt in ct.object_base_types(&c.store, cur_obj) {
				member_builder_add_base_type(c, mb_mark, bt, true)
			}
		}
		member_builder_freeze(c, type_id, mb_mark)
		return
	}

	// Case 1b: Lazy instantiated anonymous object (`tsgo` `resolveAnonymousTypeMembers`).
	if (.Instantiated in h.object_flags) && (.Reference not_in h.object_flags) &&
		obj.target != ct.TYPE_NONE && obj.mapper != ct.MAPPER_ID_NONE {
		target := obj.target
		mapper := obj.mapper
		ensure_object_members_resolved(c, target)
		tobj := ct.store_object(&c.store, target)
		if tobj == nil {
			return
		}

		t_props := ct.object_props(&c.store, tobj)
		t_calls := ct.object_call_sigs(&c.store, tobj)
		t_ctors := ct.object_construct_sigs(&c.store, tobj)
		t_idxs := ct.object_index_infos(&c.store, tobj)

		props_stack: [16]ct.Prop_Info = ---
		props_snap, props_heap := _stack_or_heap_copy(t_props, props_stack[:], c.heap_alloc)
		defer if props_heap {
			delete(props_snap, c.heap_alloc)
		}

		calls_stack: [8]ct.Sig_Id = ---
		calls_snap, calls_heap := _stack_or_heap_copy(t_calls, calls_stack[:], c.heap_alloc)
		defer if calls_heap {
			delete(calls_snap, c.heap_alloc)
		}

		ctors_stack: [8]ct.Sig_Id = ---
		ctors_snap, ctors_heap := _stack_or_heap_copy(t_ctors, ctors_stack[:], c.heap_alloc)
		defer if ctors_heap {
			delete(ctors_snap, c.heap_alloc)
		}

		idx_stack: [4]ct.Index_Info = ---
		idx_snap, idx_heap := _stack_or_heap_copy(t_idxs, idx_stack[:], c.heap_alloc)
		defer if idx_heap {
			delete(idx_snap, c.heap_alloc)
		}

		mb_mark := member_builder_push(c, type_id)
		defer member_builder_pop(c, mb_mark)
		hits_before := c.instantiation_limit_hits
		aborted := false

		for p in props_snap {
			if existing, already := ct.object_find_prop(&c.store, ct.store_object(&c.store, type_id), p.name); already {
				member_builder_add_prop(c, mb_mark, existing^)
				continue
			}
			if _should_abort_instantiation(c, hits_before) {
				aborted = true
				break
			}
			np := p
			np.type_id = instantiate_type(c, p.type_id, mapper)
			if p.write_type_id != ct.TYPE_NONE {
				if _should_abort_instantiation(c, hits_before) {
					aborted = true
					break
				}
				np.write_type_id = instantiate_type(c, p.write_type_id, mapper)
			}
			member_builder_add_prop(c, mb_mark, np)
		}
		if !aborted {
			for sid in calls_snap {
				if _should_abort_instantiation(c, hits_before) {
					aborted = true
					break
				}
				ns := instantiate_signature(c, sid, mapper)
				member_builder_add_call_sig(c, mb_mark, ns, true)
			}
		}
		if !aborted {
			for sid in ctors_snap {
				if _should_abort_instantiation(c, hits_before) {
					aborted = true
					break
				}
				ns := instantiate_signature(c, sid, mapper)
				member_builder_add_construct_sig(c, mb_mark, ns, true)
			}
		}
		if !aborted {
			for ii in idx_snap {
				if _should_abort_instantiation(c, hits_before) {
					aborted = true
					break
				}
				nii := ii
				nii.key_type = instantiate_type(c, ii.key_type, mapper)
				nii.value_type = instantiate_type(c, ii.value_type, mapper)
				member_builder_add_index_info(c, mb_mark, nii, true)
			}
		}
		member_builder_freeze(c, type_id, mb_mark)
		return
	}

	// Case 2: Deferred anonymous object / function / constructor type literal backed by `obj.decl`.
	if h.symbol == binder.SYMBOL_ID_NONE && obj.decl != binder.NODE_REF_NONE {
		f := binder.get_file(c.pb, obj.decl.file)
		if f == nil || int(obj.decl.node) >= len(f.nodes) {
			return
		}
		save_this := c.cur_this_type
		if obj.this_type != ct.TYPE_NONE {
			c.cur_this_type = obj.this_type
		}
		defer c.cur_this_type = save_this

		save_diags := c.diags
		if _should_suppress_diags_for_file(c, obj.decl.file) {
			c.diags = nil
		}
		defer c.diags = save_diags

		decl_file := obj.decl.file
		#partial switch d in f.nodes[obj.decl.node] {
		case ^ast.Ts_Type_Literal:
			if d != nil {
				mb_mark := member_builder_push(c, type_id)
				defer member_builder_pop(c, mb_mark)
				_populate_ts_signatures(c, decl_file, mb_mark, d.members)
				if c.diags != nil {
					_check_ts_signature_list_rules(c, decl_file, d.members)
				}
				member_builder_freeze(c, type_id, mb_mark)
			}
		case ^ast.Ts_Function_Type:
			if d != nil {
				if c.diags != nil {
					_check_signature_params_no_initializers(c, decl_file, d.params)
				}
				sig_id := _build_signature_from_parts(
					c,
					decl_file,
					d.id,
					d.type_parameters,
					d.this_param,
					d.params,
					d.return_type,
					false,
					false,
					true,
				)
				single_sig := [1]ct.Sig_Id{sig_id}
				_ = ct.object_freeze_members(&c.store, type_id, nil, single_sig[:], nil, nil, nil)
			}
		case ^ast.Ts_Constructor_Type:
			if d != nil {
				if c.diags != nil {
					_check_signature_params_no_initializers(c, decl_file, d.params)
				}
				sig_id := _build_signature_from_parts(
					c,
					decl_file,
					d.id,
					d.type_parameters,
					nil,
					d.params,
					d.return_type,
					false,
					d.is_abstract,
					true,
				)
				single_sig := [1]ct.Sig_Id{sig_id}
				_ = ct.object_freeze_members(&c.store, type_id, nil, nil, single_sig[:], nil, nil)
			}
		}
		return
	}

	// Case 3: Interface or Class instance object backed by `h.symbol`.
	sym_id := h.symbol
	if sym_id == binder.SYMBOL_ID_NONE {
		return
	}
	sym := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, sym_id))
	if sym == nil {
		return
	}

	this_t := obj.this_type if obj.this_type != ct.TYPE_NONE else type_id
	save_this := c.cur_this_type
	save_cls := c.cur_class_sym
	c.cur_this_type = this_t
	is_class_sym := .Class in sym.flags
	if is_class_sym {
		c.cur_class_sym = sym.id
	}
	defer {
		c.cur_this_type = save_this
		c.cur_class_sym = save_cls
	}

	// Defer unannotated class field initializers, getter bodies, and method return-type inference
	// until AFTER all own class members, merged interfaces, AND `extends` heritage members have
	// been populated on `type_id`. Zero stack zeroing for interfaces / non-class objects!
	deferred_class: _Deferred_Class_Inferences = ---
	if is_class_sym {
		deferred_class = {}
	}
	defer if is_class_sym {
		_deferred_class_inferences_destroy(&deferred_class)
	}

	// Populate own members + inherited heritage members in a single re-entrant builder frame
	// indexed by `type_id` (zero per-interface heap allocs, AND 100% live-visible to self-references
	// like `interface Foo { a: number; b: Foo["a"] }` while `.Members_Resolving` is active!).
	mb_mark := member_builder_push(c, type_id)
	defer member_builder_pop(c, mb_mark)

	if is_class_sym {
		cls_it := binder.symbol_decl_iter(c.pb, sym)
		for ref in binder.symbol_decl_next(&cls_it) {
			f := binder.get_file(c.pb, ref.file)
			if f == nil || int(ref.node) >= len(f.nodes) {
				continue
			}
			d, is_cls := f.nodes[ref.node].(^ast.Class_Node)
			if !is_cls || d == nil {
				continue
			}
			save_diags := c.diags
			if _should_suppress_diags_for_file(c, ref.file) {
				c.diags = nil
			}
			_populate_class_instance_members(c, ref.file, mb_mark, d, sym.id, &deferred_class)
			c.diags = save_diags
		}
	}
	decl_stack: [16]binder.Node_Ref = ---
	decls_buf, decls_heap := binder.symbol_collect_decls(c.pb, sym, decl_stack[:], c.heap_alloc)
	defer if decls_heap {
		delete(decls_buf, c.heap_alloc)
	}
	#reverse for ref in decls_buf {
		f := binder.get_file(c.pb, ref.file)
		if f == nil || int(ref.node) >= len(f.nodes) {
			continue
		}
		d, is_iface := f.nodes[ref.node].(^ast.Ts_Interface_Declaration)
		if !is_iface || d == nil || d.body == nil {
			continue
		}
		save_diags := c.diags
		if _should_suppress_diags_for_file(c, ref.file) {
			c.diags = nil
		}
		_populate_ts_signatures(c, ref.file, mb_mark, d.body.body)
		if c.diags != nil {
			_check_ts_signature_list_rules(c, ref.file, d.body.body)
		}
		c.diags = save_diags
	}

	// Resolve heritage (`extends`) directly into `mb_mark` BEFORE freezing & inferring unannotated class bodies.
	_resolve_heritage_for_symbol(c, type_id, sym, &mb_mark)

	// Freeze own + inherited members into exact-sized immutable arena slices on `type_id`.
	member_builder_freeze(c, type_id, mb_mark)

	// Run deferred class property/getter/method body inference now that all own + inherited members exist.
	if is_class_sym && (len(deferred_class.props) > 0 || len(deferred_class.getters) > 0 || len(deferred_class.methods) > 0) {
		_run_deferred_class_inferences(c, type_id, &deferred_class)
	}

	// TS2411: validate dynamic computed class instance members (e.g. `get [1 << 6]()`) against index signatures.
	if is_class_sym && c.diags != nil {
		if cls_obj := ct.store_object(&c.store, type_id); cls_obj != nil && len(ct.object_index_infos(&c.store, cls_obj)) > 0 {
			_check_dynamic_computed_class_members_index_compat(c, type_id, sym)
		}
	}

	// Validate declaration-merging invariants (TS2428 type-parameter list identity & TS2717/TS2687 property conflicts).
	// Fast O(1) skip for single-declaration symbols and when diagnostics are disabled.
	if binder.symbol_has_multiple_decls(sym) && c.diags != nil {
		_check_merged_type_declarations(c, type_id, sym)
	}
}

@(private = "file")
_Seen_Merged_Prop :: struct {
	type_id:  ct.Type_Id,
	optional: bool,
}

@(private = "file", cold)
_check_merged_type_declarations :: #force_no_inline proc(
	c: ^Checker,
	obj_id: ct.Type_Id,
	sym: ^binder.Check_Symbol,
) {
	type_decl_count := 0
	iface_decl_count := 0
	cls_decl_count := 0
	has_non_suppressed := false

	it := binder.symbol_decl_iter(c.pb, sym)
	for ref in binder.symbol_decl_next(&it) {
		f := binder.get_file(c.pb, ref.file)
		if f == nil || int(ref.node) >= len(f.nodes) {
			continue
		}
		#partial switch d in f.nodes[ref.node] {
		case ^ast.Ts_Interface_Declaration:
			if d != nil {
				type_decl_count += 1
				iface_decl_count += 1
				if !_should_suppress_diags_for_file(c, ref.file) {
					has_non_suppressed = true
				}
			}
		case ^ast.Class_Node:
			if d != nil {
				type_decl_count += 1
				cls_decl_count += 1
				if !_should_suppress_diags_for_file(c, ref.file) {
					has_non_suppressed = true
				}
			}
		}
	}

	if !has_non_suppressed || type_decl_count <= 1 {
		return
	}

	_check_merged_type_param_lists(c, obj_id, sym)
	if iface_decl_count > 1 {
		_check_merged_interface_property_conflicts(c, sym)
	}
	if cls_decl_count > 0 && iface_decl_count > 0 {
		_check_merged_class_interface_modifier_conflicts(c, obj_id, sym)
	}
}

// TS2428: All merged declarations of a generic interface/class must have identical type parameters.
@(private = "file")
_check_merged_type_param_lists :: proc(
	c: ^Checker,
	obj_id: ct.Type_Id,
	sym: ^binder.Check_Symbol,
) {
	obj := ct.store_object(&c.store, obj_id)
	if obj == nil {
		return
	}
	target_params := ct.object_type_params(&c.store, obj)
	max_count := len(target_params)
	min_count := 0
	for tp, i in target_params {
		if tpd := ct.store_type_param(&c.store, tp); tpd == nil || tpd.default_type == ct.TYPE_NONE {
			min_count = i + 1
		}
	}

	identical := true
	chk_it := binder.symbol_decl_iter(c.pb, sym)
	for ref in binder.symbol_decl_next(&chk_it) {
		f := binder.get_file(c.pb, ref.file)
		if f == nil || int(ref.node) >= len(f.nodes) {
			continue
		}
		tp_decl: ^ast.Ts_Type_Parameter_Declaration
		is_type_decl := false
		#partial switch d in f.nodes[ref.node] {
		case ^ast.Ts_Interface_Declaration:
			if d != nil {
				tp_decl = d.type_parameters
				is_type_decl = true
			}
		case ^ast.Class_Node:
			if d != nil {
				tp_decl = d.type_parameters
				is_type_decl = true
			}
		}
		if !is_type_decl {
			continue
		}

		src_count := len(tp_decl.params) if tp_decl != nil else 0
		if src_count < min_count || src_count > max_count {
			identical = false
			break
		}
		if tp_decl == nil {
			continue
		}

		save_diags := c.diags
		if _should_suppress_diags_for_file(c, ref.file) {
			c.diags = nil
		}
		for &param, i in tp_decl.params {
			target_tp := target_params[i]
			tpd := ct.store_type_param(&c.store, target_tp)
			if tpd == nil {
				continue
			}
			if param.name == nil || param.name.name != atom_str(c, tpd.name) {
				identical = false
				break
			}
			target_con := tpd.constraint
			if param.constraint != nil && target_con != ct.TYPE_NONE {
				src_con := get_type_from_type_node(c, ref.file, param.constraint)
				if src_con != ct.TYPE_ERROR && target_con != ct.TYPE_ERROR && !is_type_identical_to(c, src_con, target_con) {
					identical = false
					break
				}
			}
			// Re-fetch tpd in case resolving constraint grew store pools.
			tpd = ct.store_type_param(&c.store, target_tp)
			target_def := tpd.default_type if tpd != nil else ct.TYPE_NONE
			if param.default_type != nil && target_def != ct.TYPE_NONE {
				src_def := get_type_from_type_node(c, ref.file, param.default_type)
				if src_def != ct.TYPE_ERROR && target_def != ct.TYPE_ERROR && !is_type_identical_to(c, src_def, target_def) {
					identical = false
					break
				}
			}
		}
		c.diags = save_diags
		if !identical {
			break
		}
	}

	if !identical {
		sym_name := atom_str(c, sym.name)
		err_it := binder.symbol_decl_iter(c.pb, sym)
		for ref in binder.symbol_decl_next(&err_it) {
			f := binder.get_file(c.pb, ref.file)
			if f == nil || int(ref.node) >= len(f.nodes) {
				continue
			}
			span := sp.SPAN_NONE
			#partial switch d in f.nodes[ref.node] {
			case ^ast.Ts_Interface_Declaration:
				if d != nil {
					span = d.name.span if d.name != nil else d.span
				}
			case ^ast.Class_Node:
				if d != nil {
					span = d.name.span if d.name != nil else d.span
				}
			}
			if span != sp.SPAN_NONE {
				emit_diag(c, ref.file, span, diag.DIAG_T_INVALID_INTERFACE, "merged_type_params_mismatch", "", sym_name)
			}
		}
	}
}

// TS2717: Subsequent property declarations across merged interfaces must have identical types.
@(private = "file")
_check_merged_interface_property_conflicts :: proc(c: ^Checker, sym: ^binder.Check_Symbol) {
	seen, m_err := make(map[str.Atom]_Seen_Merged_Prop, 16, c.heap_alloc)
	if m_err != nil {
		return
	}
	defer delete(seen)

	it := binder.symbol_decl_iter(c.pb, sym)
	for ref in binder.symbol_decl_next(&it) {
		f := binder.get_file(c.pb, ref.file)
		if f == nil || int(ref.node) >= len(f.nodes) {
			continue
		}
		d, is_iface := f.nodes[ref.node].(^ast.Ts_Interface_Declaration)
		if !is_iface || d == nil || d.body == nil {
			continue
		}
		save_diags := c.diags
		if _should_suppress_diags_for_file(c, ref.file) {
			c.diags = nil
		}
		for mem_sig in d.body.body {
			s, is_prop := mem_sig.(^ast.Ts_Property_Signature)
			if !is_prop || s == nil {
				continue
			}
			key_atom, key_ok := _property_key_atom(c, ref.file, ast.ts_property_signature_key(s), s.computed)
			if !key_ok {
				continue
			}
			prop_t := get_type_from_type_annotation(c, ref.file, s.type_annotation)
			if prop_t == ct.TYPE_NONE {
				prop_t = ct.TYPE_ANY
			}
			if prev, exists := seen[key_atom]; exists {
				if prev.type_id != ct.TYPE_ERROR && prop_t != ct.TYPE_ERROR {
					if !is_type_identical_to(c, prev.type_id, prop_t) || prev.optional != s.optional {
						emit_diag(
							c,
							ref.file,
							s.span,
							diag.DIAG_T_INVALID_INTERFACE,
							"interface_property_conflict",
							type_string(c, prev.type_id),
							type_string(c, prop_t),
						)
					}
				}
			} else {
				seen[key_atom] = _Seen_Merged_Prop{
					type_id  = prop_t,
					optional = s.optional,
				}
			}
		}
		c.diags = save_diags
	}
}

@(private = "file")
_resolve_heritage_for_symbol :: proc(
	c: ^Checker,
	obj_id: ct.Type_Id,
	sym: ^binder.Check_Symbol,
	mb_mark: ^Member_Builder_Mark = nil,
) {
	// Check if sym is already in Heritage resolution stack -> circular base!
	for entry in c.resolution_stack {
		if entry.sym == sym.id && entry.kind == .Heritage {
			return
		}
	}
	_, _ = append(&c.resolution_stack, Resolution_Entry{sym = sym.id, kind = .Heritage})
	defer _ = pop(&c.resolution_stack)

	it := binder.symbol_decl_iter(c.pb, sym)
	for ref in binder.symbol_decl_next(&it) {
		f := binder.get_file(c.pb, ref.file)
		if f == nil || int(ref.node) >= len(f.nodes) {
			continue
		}
		save_diags := c.diags
		if _should_suppress_diags_for_file(c, ref.file) {
			c.diags = nil
		}
		#partial switch d in f.nodes[ref.node] {
		case ^ast.Ts_Interface_Declaration:
			if d == nil {
				c.diags = save_diags
				continue
			}
			for ext in d.extends {
				if ext == nil {
					continue
				}
				base_t := _resolve_heritage_expr_as_type(c, ref.file, ext.id, ext.expression, ext.type_arguments, sym.id, ext.span)
				if base_t != ct.TYPE_NONE && base_t != ct.TYPE_ERROR {
					_merge_base_type_into_object(c, obj_id, base_t, 0, mb_mark)
				}
			}
		case ^ast.Class_Node:
			if d == nil || d.super_class == nil {
				c.diags = save_diags
				continue
			}
			base_t := _resolve_heritage_expr_as_type(c, ref.file, d.id, d.super_class, d.super_type_arguments, sym.id, ast.expr_span(d.super_class), true)
			if base_t != ct.TYPE_NONE && base_t != ct.TYPE_ERROR {
				_merge_base_type_into_object(c, obj_id, base_t, 0, mb_mark)
			}
		}
		c.diags = save_diags
	}
}

@(private = "package", require_results)
_resolve_heritage_expr_as_type :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	context_node: syntax.Node_Id,
	expr: ast.Expr,
	type_args: ^ast.Ts_Type_Parameter_Instantiation,
	derived_sym: binder.Symbol_Id,
	span: sp.Span,
	is_class_extends: bool = false,
) -> ct.Type_Id {
	// Fast path: identifier or member chain referencing a named interface/class/type symbol.
	// Value-only symbols (e.g. mixin parameter `Base: TBase` where `TBase extends Constructor`)
	// fall through to value-expression evaluation below!
	if base_sym := _resolve_heritage_symbol(c, file_id, context_node, expr, is_class_extends); base_sym != binder.SYMBOL_ID_NONE {
		if resolved, ok := _resolve_alias(c, base_sym); ok {
			base_sym = resolved
		}
		base_sym = binder.get_canonical_symbol(c.pb, base_sym)
		bs := binder.get_symbol(c.pb, base_sym)
		if bs != nil && (bs.flags & (binder.SYMBOL_TYPE_MASK | {.Class, .Interface, .Type_Alias})) != {} {
			// Direct or indirect circular base check!
			if base_sym == derived_sym || _is_in_heritage_stack(c, base_sym) {
				emit_diag(c, file_id, span, diag.DIAG_T_CIRCULAR_BASE, "circular_base", "", atom_str(c, binder.get_symbol(c.pb, derived_sym).name))
				return ct.TYPE_ERROR
			}
			// Instantiate concrete or generic type aliases (e.g. `Omit<Base<T>, K>`, `Pick<Base, K>`,
			// `Partial<Base>`, `Readonly<Base>`, or intersection aliases `A & B`) directly!
			if .Type_Alias in bs.flags {
				return _instantiate_type_alias_with_args(c, file_id, bs, span, type_args)
			}
			base_decl := get_declared_type_of_symbol(c, base_sym)
			if base_decl == ct.TYPE_NONE || base_decl == ct.TYPE_ERROR {
				return ct.TYPE_ERROR
			}
			base_obj := ct.store_object(&c.store, base_decl)
			base_tparams := ct.object_type_params(&c.store, base_obj)
			if base_obj != nil && len(base_tparams) > 0 {
				tp_copy, _ := make([]ct.Type_Id, len(base_tparams), c.heap_alloc)
				defer delete(tp_copy, c.heap_alloc)
				copy(tp_copy, base_tparams)
				args, ok := _resolve_and_check_type_args(c, file_id, span, tp_copy, type_args)
				defer delete(args, c.heap_alloc)
				if !ok {
					return ct.TYPE_ERROR
				}
				inst, _ := ct.make_type_reference(&c.store, base_decl, args)
				return inst
			}
			return base_decl
		}
	}

	// Fallback: evaluate `extends expr` as a value expression (including generic mixin `Base: TBase`,
	// intersection mixins `Mixin(ConcreteBase)`, or class expressions) and extract construct return type.
	ctor_t := check_expr(c, file_id, expr)
	eff_ctor := get_base_constraint_type(c, ctor_t) if ct.store_kind(&c.store, ctor_t) == .Type_Parameter else ctor_t
	eff_h := ct.store_header(&c.store, eff_ctor)
	if eff_h == nil {
		return ct.TYPE_NONE
	}
	if (eff_h.flags & {.Any, .Error_Flag, .Never, .Null}) != {} {
		return ct.TYPE_NONE
	}

	switch eff_h.kind {
	case .Object:
		ensure_object_members_resolved(c, eff_ctor)
		obj := ct.store_object(&c.store, eff_ctor)
		obj_ctors := ct.object_construct_sigs(&c.store, obj)
		if obj != nil && len(obj_ctors) > 0 {
			if sig := ct.store_signature(&c.store, obj_ctors[0]); sig != nil {
				return _instantiate_heritage_ctor_return(c, file_id, span, sig, type_args)
			}
		}
		if is_class_extends {
			emit_diag(c, file_id, span, diag.DIAG_T_NOT_CONSTRUCTABLE, "not_constructable_base", "constructor", type_string(c, ctor_t))
			return ct.TYPE_ERROR
		}
		return ct.TYPE_NONE

	case .Intersection:
		// Preserve ALL constructable layers of an intersection mixin constructor
		// (e.g. `typeof ConcreteBase & (abstract new (...args: any) => Mixin)` -> `ConcreteBase & Mixin`)!
		inter := ct.store_intersection(&c.store, eff_ctor)
		if inter != nil && len(inter.types) > 0 {
			m_stack: [8]ct.Type_Id = ---
			members, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
			defer if m_heap {
				delete(members, c.heap_alloc)
			}
			rets_stack: [8]ct.Type_Id = ---
			rets_dyn: [dynamic]ct.Type_Id
			defer if rets_dyn.allocator.procedure != nil {
				delete(rets_dyn)
			}
			rets_len := 0
			has_permissive := false
			for m in members {
				em := get_base_constraint_type(c, m) if ct.store_kind(&c.store, m) == .Type_Parameter else m
				if (ct.store_flags(&c.store, em) & {.Any, .Error_Flag, .Never}) != {} {
					has_permissive = true
					continue
				}
				mbuf: _Sig_Buf
				_collect_signatures_buf(c, em, true, &mbuf)
				msigs := _sig_buf_slice(&mbuf)
				if len(msigs) > 0 {
					if sig := ct.store_signature(&c.store, msigs[0]); sig != nil && sig.return_type != ct.TYPE_NONE {
						rt := _instantiate_heritage_ctor_return(c, file_id, span, sig, type_args)
						if rt != ct.TYPE_NONE && rt != ct.TYPE_ERROR {
							if rets_dyn.allocator.procedure == nil {
								if rets_len < len(rets_stack) {
									rets_stack[rets_len] = rt
									rets_len += 1
								} else {
									rets_dyn, _ = make([dynamic]ct.Type_Id, rets_len, rets_len * 2, c.heap_alloc)
									copy(rets_dyn[:], rets_stack[:rets_len])
									_, _ = append(&rets_dyn, rt)
								}
							} else {
								_, _ = append(&rets_dyn, rt)
							}
						}
					}
				}
				_sig_buf_destroy(&mbuf)
			}
			rets := rets_dyn[:] if rets_dyn.allocator.procedure != nil else rets_stack[:rets_len]
			if len(rets) == 1 {
				return rets[0]
			}
			if len(rets) > 1 {
				combined, _ := ct.make_intersection(&c.store, rets)
				return combined
			}
			if has_permissive {
				return ct.TYPE_NONE
			}
		}
		if is_class_extends {
			emit_diag(c, file_id, span, diag.DIAG_T_NOT_CONSTRUCTABLE, "not_constructable_base", "constructor", type_string(c, ctor_t))
			return ct.TYPE_ERROR
		}
		return ct.TYPE_NONE

	case .Intrinsic, .Literal, .Unique_Symbol, .Tuple, .Type_Parameter, .Union, .Index, .Indexed_Access, .Conditional, .Mapped, .Template_Literal, .String_Mapping, .Substitution:
		sbuf: _Sig_Buf
		defer _sig_buf_destroy(&sbuf)
		_collect_signatures_buf(c, eff_ctor, true, &sbuf)
		sigs := _sig_buf_slice(&sbuf)
		if len(sigs) > 0 {
			if sig := ct.store_signature(&c.store, sigs[0]); sig != nil {
				return _instantiate_heritage_ctor_return(c, file_id, span, sig, type_args)
			}
		}
		if is_class_extends {
			// Allow unions whose every constituent is constructable or null/any/error/never.
			allow_union := false
			if eff_h.kind == .Union {
				if u := ct.store_union(&c.store, eff_ctor); u != nil && len(u.types) > 0 {
					all_ok := true
					for m in u.types {
						mf := ct.store_flags(&c.store, m)
						if (mf & {.Any, .Error_Flag, .Never, .Null}) != {} {
							continue
						}
						ubuf: _Sig_Buf
						_collect_signatures_buf(c, m, true, &ubuf)
						has_c := len(_sig_buf_slice(&ubuf)) > 0
						_sig_buf_destroy(&ubuf)
						if !has_c {
							all_ok = false
							break
						}
					}
					allow_union = all_ok
				}
			}
			if !allow_union {
				emit_diag(c, file_id, span, diag.DIAG_T_NOT_CONSTRUCTABLE, "not_constructable_base", "constructor", type_string(c, ctor_t))
				return ct.TYPE_ERROR
			}
		}
	}
	return ct.TYPE_NONE
}

@(private = "file", require_results)
_instantiate_heritage_ctor_return :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	span: sp.Span,
	sig: ^ct.Signature,
	type_args: ^ast.Ts_Type_Parameter_Instantiation,
) -> ct.Type_Id {
	if sig == nil {
		return ct.TYPE_NONE
	}
	ret_t := sig.return_type
	if type_args != nil && len(type_args.params) > 0 && len(sig.type_params) > 0 {
		tp_copy, _ := make([]ct.Type_Id, len(sig.type_params), c.heap_alloc)
		defer delete(tp_copy, c.heap_alloc)
		copy(tp_copy, sig.type_params)
		args, ok := _resolve_and_check_type_args(c, file_id, span, tp_copy, type_args)
		defer delete(args, c.heap_alloc)
		if ok {
			if mapper, m_err := ct.make_array_mapper(&c.store, tp_copy, args); m_err == nil && mapper != ct.MAPPER_ID_NONE {
				return instantiate_type(c, ret_t, mapper)
			}
		}
	}
	return ret_t
}

@(private = "file", require_results)
_resolve_heritage_symbol :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	context_node: syntax.Node_Id,
	expr: ast.Expr,
	is_class_extends: bool,
	is_qualifier: bool = false,
) -> binder.Symbol_Id {
	#partial switch e in expr {
	case ^ast.Ident_Ref:
		if e == nil {
			return binder.SYMBOL_ID_NONE
		}
		atom, ok := lookup_pb_atom(c, e.name)
		if !ok {
			return binder.SYMBOL_ID_NONE
		}
		meaning := binder.SYMBOL_TYPE_MASK | binder.SYMBOL_VALUE_MASK | binder.SYMBOL_NAMESPACE_MASK | {.Alias}
		if !is_class_extends {
			meaning = (binder.SYMBOL_NAMESPACE_MASK | {.Alias}) if is_qualifier else (binder.SYMBOL_TYPE_MASK | binder.SYMBOL_NAMESPACE_MASK | {.Alias})
		}
		return binder.resolve_name(
			c.pb,
			file_id,
			context_node,
			atom,
			meaning,
		)
	case ^ast.Static_Member_Expr:
		if e == nil {
			return binder.SYMBOL_ID_NONE
		}
		left_sym := _resolve_heritage_symbol(c, file_id, context_node, e.object, is_class_extends, true)
		if left_sym != binder.SYMBOL_ID_NONE {
			if resolved, ok := _resolve_alias(c, left_sym); ok {
				left_sym = resolved
			}
			ls := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, left_sym))
			if ls != nil && ls.exports != binder.SYMBOL_TABLE_ID_NONE {
				ratom, ok := lookup_pb_atom(c, e.property.name)
				if !ok {
					return binder.SYMBOL_ID_NONE
				}
				if mem, found := binder.symbol_table_pool_get(&c.pb.tables, ls.exports, ratom); found {
					return binder.get_canonical_symbol(c.pb, mem)
				}
				return binder.SYMBOL_ID_NONE
			}
		}
		// Resolve `extends globalThis.<TypeName>` (e.g. `interface Foo extends globalThis.ResponseInit`)
		// when `globalThis` is not shadowed by a local namespace/module.
		if lid, is_id := e.object.(^ast.Ident_Ref); is_id && lid != nil && lid.name == "globalThis" {
			if ratom, ok := lookup_pb_atom(c, e.property.name); ok {
				if g_sym, found := binder.symbol_table_pool_get(&c.pb.tables, c.pb.globals, ratom); found {
					return binder.get_canonical_symbol(c.pb, g_sym)
				}
			}
		}
	}
	return binder.SYMBOL_ID_NONE
}

@(private = "file", require_results)
_is_in_heritage_stack :: proc "contextless" (c: ^Checker, sym: binder.Symbol_Id) -> bool {
	for e in c.resolution_stack {
		if e.sym == sym && e.kind == .Heritage {
			return true
		}
	}
	return false
}

@(private = "file")
_merge_base_type_into_object :: proc(
	c: ^Checker,
	dst_id, base_id: ct.Type_Id,
	depth: int = 0,
	mb_mark: ^Member_Builder_Mark = nil,
	intersect_inherited: bool = false,
) {
	if depth >= 16 || dst_id == base_id || base_id == ct.TYPE_NONE || base_id == ct.TYPE_ERROR {
		return
	}
	bk := ct.store_kind(&c.store, base_id)
	if bk == .Substitution {
		if sub := ct.store_substitution(&c.store, base_id); sub != nil && sub.base_type != ct.TYPE_NONE && sub.base_type != base_id {
			_merge_base_type_into_object(c, dst_id, sub.base_type, depth + 1, mb_mark, intersect_inherited)
		}
		return
	}
	if bk == .Mapped {
		resolved := eval_mapped_type(c, base_id)
		if resolved != base_id && resolved != ct.TYPE_NONE && resolved != ct.TYPE_ERROR {
			_merge_base_type_into_object(c, dst_id, resolved, depth + 1, mb_mark, intersect_inherited)
		}
		return
	}
	if bk == .Intersection {
		if inter := ct.store_intersection(&c.store, base_id); inter != nil && len(inter.types) > 0 {
			m_stack: [8]ct.Type_Id = ---
			members, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
			defer if m_heap {
				delete(members, c.heap_alloc)
			}
			for m in members {
				_merge_base_type_into_object(c, dst_id, m, depth + 1, mb_mark, true)
			}
		}
		return
	}
	if bk != .Object {
		return
	}

	// If `base_id` is a generic Type_Reference (e.g. `class Sub extends Box<number>`) and `dst`
	// has a polymorphic `this_type`, instantiate directly from `base.target` mapping
	// `[type_params -> type_args, target_this_types -> dst.this_type]` WITHOUT eagerly resolving
	// `base_id` first — eliminates double heritage instantiation!
	base_h := ct.store_header(&c.store, base_id)
	base_has_h := base_h != nil
	base_is_ref := base_has_h && (.Reference in base_h.object_flags)
	dst_this := ct.store_object(&c.store, dst_id).this_type
	src_obj_id := base_id
	inherit_mapper := ct.MAPPER_ID_NONE

	if base_is_ref && dst_this != ct.TYPE_NONE {
		ref_obj := ct.store_object(&c.store, base_id)
		if ref_obj != nil && ref_obj.target != ct.TYPE_NONE {
			target := ref_obj.target
			ensure_object_members_resolved(c, target)
			tobj := ct.store_object(&c.store, target)
			ref_obj = ct.store_object(&c.store, base_id)
			if tobj != nil && ref_obj != nil {
				this_tps: [dynamic; 32]ct.Type_Id
				_collect_hierarchy_this_types_wide(c, target, &this_tps)
				if len(this_tps) > 0 {
					t_tparams := ct.object_type_params(&c.store, tobj)
					r_targs := ct.object_type_args(&c.store, ref_obj)
					src_obj_id = target
					total := len(t_tparams) + len(this_tps)
					srcs_stack: [32]ct.Type_Id = ---
					tgts_stack: [32]ct.Type_Id = ---
					srcs, srcs_heap := _stack_or_heap_alloc(ct.Type_Id, srcs_stack[:], total, c.heap_alloc)
					tgts, tgts_heap := _stack_or_heap_alloc(ct.Type_Id, tgts_stack[:], total, c.heap_alloc)
					defer {
						if srcs_heap {
							delete(srcs, c.heap_alloc)
						}
						if tgts_heap {
							delete(tgts, c.heap_alloc)
						}
					}
					if len(srcs) != total || len(tgts) != total {
						c.oom = true
						return
					}
					n_tp := min(len(t_tparams), len(r_targs))
					for i in 0 ..< n_tp {
						srcs[i] = t_tparams[i]
						tgts[i] = r_targs[i]
					}
					w_idx := n_tp
					for tp in this_tps {
						srcs[w_idx] = tp
						tgts[w_idx] = dst_this
						w_idx += 1
					}
					inherit_mapper, _ = ct.make_array_mapper(&c.store, srcs[:w_idx], tgts[:w_idx])
				}
			}
		}
	}

	if src_obj_id == base_id {
		ensure_object_members_resolved(c, base_id)
		// Also rebind polymorphic `this_type`s inherited from non-generic base classes/interfaces
		// (`interface ZodUUID extends ZodString`), ONLY when `base_id` actually mentions a `this_type`!
		if dst_this != ct.TYPE_NONE && base_has_h && !base_is_ref &&
			_object_has_polymorphic_this(c, base_id) {
			this_tps: [dynamic; 32]ct.Type_Id
			_collect_hierarchy_this_types_wide(c, base_id, &this_tps)
			if len(this_tps) > 0 && !(len(this_tps) == 1 && this_tps[0] == dst_this) {
				tgts: [32]ct.Type_Id = ---
				for i in 0 ..< len(this_tps) {
					tgts[i] = dst_this
				}
				inherit_mapper, _ = ct.make_array_mapper(&c.store, this_tps[:], tgts[:len(this_tps)])
			}
		}
	}

	// If `src_obj_id` (or `base_id` / its generic target for a `Type_Reference`) is still
	// mid-resolution on the active stack (or awaits a pending base merge), defer a follow-up
	// merge once it completes so no properties/inherited bases are ever lost!
	bh_check := ct.store_header(&c.store, src_obj_id)
	base_incomplete := (bh_check != nil && (.Members_Resolving in bh_check.object_flags)) ||
		(len(c.pending_heritage_merges) > 0 && _has_pending_heritage_dst(c, src_obj_id))
	if !base_incomplete && src_obj_id == base_id && bh_check != nil && (.Reference in bh_check.object_flags) {
		if ref_target := _ref_target_of(c, base_id); ref_target != ct.TYPE_NONE {
			if th := ct.store_header(&c.store, ref_target); th != nil && (.Members_Resolving in th.object_flags) {
				base_incomplete = true
			} else if len(c.pending_heritage_merges) > 0 && _has_pending_heritage_dst(c, ref_target) {
				base_incomplete = true
			}
		}
	}
	if base_incomplete {
		dup := false
		for entry in c.pending_heritage_merges {
			if entry.dst == dst_id && entry.base == base_id {
				dup = true
				break
			}
		}
		if !dup {
			_, _ = append(&c.pending_heritage_merges, Pending_Heritage_Merge{dst = dst_id, base = base_id})
		}
	}

	if mb_mark != nil {
		member_builder_add_base_type(c, mb_mark^, base_id, true)
	} else {
		_ = ct.object_add_base_type(&c.store, dst_id, base_id, true)
	}

	base := ct.store_object(&c.store, src_obj_id)
	if base == nil {
		return
	}

	// Snapshot base members (store could grow during instantiation / add_prop).
	props_stack: [16]ct.Prop_Info = ---
	props_snap, props_heap := _stack_or_heap_copy(ct.object_props(&c.store, base), props_stack[:], c.heap_alloc)
	defer if props_heap {
		delete(props_snap, c.heap_alloc)
	}

	calls_stack: [8]ct.Sig_Id = ---
	calls_snap, calls_heap := _stack_or_heap_copy(ct.object_call_sigs(&c.store, base), calls_stack[:], c.heap_alloc)
	defer if calls_heap {
		delete(calls_snap, c.heap_alloc)
	}

	ctors_stack: [8]ct.Sig_Id = ---
	ctors_snap, ctors_heap := _stack_or_heap_copy(ct.object_construct_sigs(&c.store, base), ctors_stack[:], c.heap_alloc)
	defer if ctors_heap {
		delete(ctors_snap, c.heap_alloc)
	}

	idx_stack: [4]ct.Index_Info = ---
	idx_snap, idx_heap := _stack_or_heap_copy(ct.object_index_infos(&c.store, base), idx_stack[:], c.heap_alloc)
	defer if idx_heap {
		delete(idx_snap, c.heap_alloc)
	}

	if mb_mark != nil {
		for p in props_snap {
			if existing, exists := member_builder_find_prop(c, mb_mark^, p.name); !exists {
				inherited := p
				inherited.flags += {.Inherited}
				if inherit_mapper != ct.MAPPER_ID_NONE {
					inherited.type_id = _rebind_instantiated_callable_tparams(c, instantiate_type(c, p.type_id, inherit_mapper), inherit_mapper)
					if p.write_type_id != ct.TYPE_NONE {
						inherited.write_type_id = instantiate_type(c, p.write_type_id, inherit_mapper)
					}
				}
				member_builder_push_prop_unique(c, inherited)
			} else if intersect_inherited && existing != nil && (.Inherited in existing.flags) {
				prev_t := existing.type_id
				inst_t := p.type_id
				if inherit_mapper != ct.MAPPER_ID_NONE {
					inst_t = _rebind_instantiated_callable_tparams(c, instantiate_type(c, p.type_id, inherit_mapper), inherit_mapper)
				}
				merged_t := prev_t
				if inst_t != prev_t {
					pair := [2]ct.Type_Id{prev_t, inst_t}
					merged_t = make_reduced_intersection(c, pair[:])
				}
				// Re-lookup after instantiation/intersection so pointer cannot be stale.
				if cur, cur_ok := member_builder_find_prop(c, mb_mark^, p.name); cur_ok && cur != nil {
					if .Optional not_in p.flags {
						cur.flags -= {.Optional}
					}
					cur.type_id = merged_t
				}
			}
		}
		for sid in calls_snap {
			ns := _rebind_instantiated_sig_tparams(c, instantiate_signature(c, sid, inherit_mapper), inherit_mapper) if inherit_mapper != ct.MAPPER_ID_NONE else sid
			member_builder_add_call_sig(c, mb_mark^, ns, true)
		}
		for sid in ctors_snap {
			ns := _rebind_instantiated_sig_tparams(c, instantiate_signature(c, sid, inherit_mapper), inherit_mapper) if inherit_mapper != ct.MAPPER_ID_NONE else sid
			member_builder_add_construct_sig(c, mb_mark^, ns, true)
		}
		for ii in idx_snap {
			nii := ii
			if inherit_mapper != ct.MAPPER_ID_NONE {
				nii.key_type = instantiate_type(c, ii.key_type, inherit_mapper)
				nii.value_type = instantiate_type(c, ii.value_type, inherit_mapper)
			}
			member_builder_add_index_info(c, mb_mark^, nii, true)
		}
		return
	}

	// Replayed deferred heritage merge adds members after initial freeze; invalidate cached
	// polymorphic-this bit so the next check reflects newly inherited members.
	if dh := ct.store_header(&c.store, dst_id); dh != nil {
		dh.object_flags -= {.Polymorphic_This_Checked, .Has_Polymorphic_This}
	}

	for p in props_snap {
		dst := ct.store_object(&c.store, dst_id)
		if existing, exists := ct.object_find_prop(&c.store, dst, p.name); !exists {
			inherited := p
			inherited.flags += {.Inherited}
			if inherit_mapper != ct.MAPPER_ID_NONE {
				inherited.type_id = _rebind_instantiated_callable_tparams(c, instantiate_type(c, p.type_id, inherit_mapper), inherit_mapper)
				if p.write_type_id != ct.TYPE_NONE {
					inherited.write_type_id = instantiate_type(c, p.write_type_id, inherit_mapper)
				}
			}
			_ = ct.object_add_prop(&c.store, dst_id, inherited)
		} else if intersect_inherited && existing != nil && (.Inherited in existing.flags) {
			prev_t := existing.type_id
			inst_t := p.type_id
			if inherit_mapper != ct.MAPPER_ID_NONE {
				inst_t = _rebind_instantiated_callable_tparams(c, instantiate_type(c, p.type_id, inherit_mapper), inherit_mapper)
			}
			merged_t := prev_t
			if inst_t != prev_t {
				pair := [2]ct.Type_Id{prev_t, inst_t}
				merged_t = make_reduced_intersection(c, pair[:])
			}
			// Re-lookup after instantiation/intersection so pointer cannot be stale.
			dst_after := ct.store_object(&c.store, dst_id)
			if cur, cur_ok := ct.object_find_prop(&c.store, dst_after, p.name); cur_ok && cur != nil {
				if .Optional not_in p.flags {
					cur.flags -= {.Optional}
				}
				cur.type_id = merged_t
			}
		}
	}
	for sid in calls_snap {
		ns := _rebind_instantiated_sig_tparams(c, instantiate_signature(c, sid, inherit_mapper), inherit_mapper) if inherit_mapper != ct.MAPPER_ID_NONE else sid
		_ = ct.object_add_call_sig(&c.store, dst_id, ns, true)
	}
	for sid in ctors_snap {
		ns := _rebind_instantiated_sig_tparams(c, instantiate_signature(c, sid, inherit_mapper), inherit_mapper) if inherit_mapper != ct.MAPPER_ID_NONE else sid
		_ = ct.object_add_construct_sig(&c.store, dst_id, ns, true)
	}
	for ii in idx_snap {
		nii := ii
		if inherit_mapper != ct.MAPPER_ID_NONE {
			nii.key_type = instantiate_type(c, ii.key_type, inherit_mapper)
			nii.value_type = instantiate_type(c, ii.value_type, inherit_mapper)
		}
		_ = ct.object_add_index_info(&c.store, dst_id, nii, true)
	}
}

// =============================================================================
// Class Instance Members & Constructor Type
// =============================================================================

@(private = "file")
_Deferred_Class_Prop :: struct {
	file_id:     binder.File_Id,
	name:        str.Atom,
	span:        sp.Span,
	value:       ast.Expr,
	is_readonly: bool,
}

@(private = "file")
_Deferred_Class_Getter :: struct {
	file_id: binder.File_Id,
	name:    str.Atom,
	span:    sp.Span,
	body:    ^ast.Function_Body,
}

@(private = "file")
_Deferred_Class_Method :: struct {
	file_id:     binder.File_Id,
	sig_id:      ct.Sig_Id,
	fn:          ^ast.Function_Node,
	is_iterator: bool,
}

@(private = "file")
_Deferred_Class_Inferences :: struct {
	props:               [dynamic]_Deferred_Class_Prop,
	getters:             [dynamic]_Deferred_Class_Getter,
	methods:             [dynamic]_Deferred_Class_Method,
	unannotated_setters: [dynamic]str.Atom,
}

@(private = "file")
_deferred_class_inferences_destroy :: proc(d: ^_Deferred_Class_Inferences) {
	if d.props.allocator.procedure != nil {
		delete(d.props)
	}
	if d.getters.allocator.procedure != nil {
		delete(d.getters)
	}
	if d.methods.allocator.procedure != nil {
		delete(d.methods)
	}
	if d.unannotated_setters.allocator.procedure != nil {
		delete(d.unannotated_setters)
	}
}

@(private = "file")
_run_deferred_class_inferences :: proc(
	c: ^Checker,
	inst_id: ct.Type_Id,
	d: ^_Deferred_Class_Inferences,
) {
	// Detect direct/mutual circular references among unannotated instance property initializers
	// (e.g. `#foo = this.#bar; #bar = this.#foo;` or `["#baz"] = this["#baz"]`) under `noImplicitAny`.
	if c.opts.no_implicit_any && len(d.props) > 0 {
		_check_circular_class_prop_inits(c, d.props[:])
	}
	for item in d.props {
		save_diags := c.diags
		if _should_suppress_diags_for_file(c, item.file_id) {
			c.diags = nil
		}
		init_t := check_expr(c, item.file_id, item.value)
		pt := ct.get_regular_type(&c.store, init_t) if item.is_readonly else widen_fresh_type(c, init_t)
		if prop, ok := ct.object_find_prop(&c.store, ct.store_object(&c.store, inst_id), item.name); ok {
			prop.type_id = pt
		}
		c.diags = save_diags
	}
	for item in d.getters {
		save_diags := c.diags
		if _should_suppress_diags_for_file(c, item.file_id) {
			c.diags = nil
		}
		setter_t := ct.TYPE_NONE
		if prop, has_prop := ct.object_find_prop(&c.store, ct.store_object(&c.store, inst_id), item.name); has_prop {
			if (.Set_Accessor in prop.flags) && prop.write_type_id != ct.TYPE_NONE && prop.write_type_id != ct.TYPE_ANY {
				setter_t = prop.write_type_id
			}
		}
		ret_t := _infer_function_body_return_type(c, item.file_id, item.body, false, false, setter_t)
		if setter_t != ct.TYPE_NONE && ret_t != ct.TYPE_NONE && ret_t != ct.TYPE_ERROR && ret_t != ct.TYPE_ANY {
			if !is_type_assignable_to(c, ret_t, setter_t) {
				emit_assign_error(c, item.file_id, item.span, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, ret_t, setter_t, "getter_setter_type_mismatch")
			}
		}
		if prop, ok := ct.object_find_prop(&c.store, ct.store_object(&c.store, inst_id), item.name); ok {
			prop.type_id = setter_t if setter_t != ct.TYPE_NONE else ret_t
		}
		c.diags = save_diags
	}
	for key_atom in d.unannotated_setters {
		if prop, ok := ct.object_find_prop(&c.store, ct.store_object(&c.store, inst_id), key_atom); ok {
			if (.Get_Accessor in prop.flags) && prop.write_type_id == ct.TYPE_ANY && prop.type_id != ct.TYPE_ANY && prop.type_id != ct.TYPE_NONE {
				prop.write_type_id = prop.type_id
			}
		}
	}
	// Infer `[Symbol.iterator]`/`[Symbol.asyncIterator]`/`next` methods first so non-iterator
	// methods referencing a `for-of` loop over `this` class see the finalized iterator type.
	for pass in 0 ..< 2 {
		want_iter := pass == 0
		for item in d.methods {
			if item.is_iterator != want_iter {
				continue
			}
			save_diags := c.diags
			if _should_suppress_diags_for_file(c, item.file_id) {
				c.diags = nil
			}
			_finish_function_node_signature_inference(c, item.file_id, item.fn, item.sig_id)
			c.diags = save_diags
		}
	}
}

@(private = "file", require_results)
_class_has_constructor_body :: proc "contextless" (cls: ^ast.Class_Node) -> bool {
	if cls == nil || cls.body == nil {
		return false
	}
	for elem in cls.body.body {
		if md, ok := elem.(^ast.Method_Definition); ok && md != nil && md.kind == .Constructor && md.value != nil && md.value.body != nil {
			return true
		}
	}
	return false
}

@(private = "file")
_populate_class_instance_members :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	mb_mark: Member_Builder_Mark,
	cls: ^ast.Class_Node,
	cls_sym: binder.Symbol_Id,
	deferred: ^_Deferred_Class_Inferences,
) {
	if cls == nil || cls.body == nil {
		return
	}
	is_ambient_cls := (.Declare in cls.flags) || _is_ambient_symbol(c, cls_sym)
	has_ctor_body := !is_ambient_cls && _class_has_constructor_body(cls)
	is_js := _is_js_file_id(c, file_id)

	for elem in cls.body.body {
		switch el in elem {
		case ^ast.Static_Block:
			continue

		case ^ast.Ts_Index_Signature:
			if el == nil || el.static || len(el.parameters) == 0 || el.parameters[0] == nil {
				continue
			}
			kt := get_type_from_type_annotation(c, file_id, el.parameters[0].type_annotation)
			if kt == ct.TYPE_NONE {
				kt = ct.TYPE_STRING
			}
			vt := get_type_from_type_annotation(c, file_id, el.type_annotation)
			if vt == ct.TYPE_NONE {
				vt = ct.TYPE_ANY
			}
			replaced_synth := false
			for &ex_idx in c.member_builder.index_infos[mb_mark.indexes_base:] {
				if ex_idx.key_type == kt && !_is_explicit_index_sig_decl(c, ex_idx.decl) {
					ex_idx = ct.Index_Info{
						key_type    = kt,
						value_type  = vt,
						decl        = binder.Node_Ref{file = file_id, node = el.id},
						is_readonly = el.readonly,
					}
					replaced_synth = true
					break
				}
			}
			if !replaced_synth {
				member_builder_add_index_info(c, mb_mark, ct.Index_Info{
					key_type    = kt,
					value_type  = vt,
					decl        = binder.Node_Ref{file = file_id, node = el.id},
					is_readonly = el.readonly,
				})
			}

		case ^ast.Property_Definition:
			if el == nil || (.Static in el.flags) {
				continue
			}
			if (.Computed in el.flags) && c.diags != nil {
				_check_computed_class_key_restrictions(c, file_id, el.key, cls_sym)
			}
			key_atom, key_ok, key_type := _property_key_atom_or_type(c, file_id, el.key, .Computed in el.flags)
			if !key_ok {
				if (.Computed in el.flags) && key_type != ct.TYPE_NONE && _is_entity_name_property_key(el.key) {
					pt := get_type_from_type_annotation(c, file_id, el.type_annotation)
					if pt == ct.TYPE_NONE {
						if synth_t, synth_ok := _try_synthesize_explicit_fn_field_type(c, file_id, el.value); synth_ok {
							pt = synth_t
						} else if el.value != nil {
							pt = widen_fresh_type(c, check_expr(c, file_id, el.value))
						} else {
							pt = ct.TYPE_ANY
						}
					}
					_synthesize_late_bound_index_sig(
						c,
						mb_mark,
						key_type,
						pt,
						.Optional in el.flags,
						.Readonly in el.flags,
						binder.Node_Ref{file = file_id, node = el.id},
					)
				}
				continue
			}
			pt := get_type_from_type_annotation(c, file_id, el.type_annotation)
			if pt == ct.TYPE_NONE {
				if synth_t, synth_ok := _try_synthesize_explicit_fn_field_type(c, file_id, el.value); synth_ok {
					pt = synth_t
				} else {
					pt = ct.TYPE_ANY
					if el.value != nil {
						if deferred.props.allocator.procedure == nil {
							deferred.props, _ = make([dynamic]_Deferred_Class_Prop, 0, 4, c.heap_alloc)
						}
						_, _ = append(&deferred.props, _Deferred_Class_Prop{
							file_id     = file_id,
							name        = key_atom,
							span        = el.span,
							value       = el.value,
							is_readonly = .Readonly in el.flags,
						})
					} else if c.opts.no_implicit_any && !is_js && (is_ambient_cls || (.Declare in el.flags) || (.Abstract in el.flags) || !has_ctor_body) {
						if !((is_ambient_cls || (.Declare in el.flags)) && el.accessibility == .Private) {
							emit_diag(c, file_id, el.span, diag.DIAG_T_IMPLICIT_ANY, "implicit_any_member", "type annotation", atom_str(c, key_atom))
						}
					}
				}
			}
			pflags := _class_member_prop_flags(el.accessibility, el.flags, el.key)
			member_builder_add_prop(c, mb_mark, ct.Prop_Info{
				name    = key_atom,
				type_id = pt,
				symbol  = _node_symbol(c, file_id, el.id),
				decl    = binder.Node_Ref{file = file_id, node = el.id},
				flags   = pflags,
			})

		case ^ast.Accessor_Property:
			if el == nil || (.Static in el.flags) {
				continue
			}
			if (.Computed in el.flags) && c.diags != nil {
				_check_computed_class_key_restrictions(c, file_id, el.key, cls_sym)
			}
			key_atom, key_ok, key_type := _property_key_atom_or_type(c, file_id, el.key, .Computed in el.flags)
			if !key_ok {
				if (.Computed in el.flags) && key_type != ct.TYPE_NONE && _is_entity_name_property_key(el.key) {
					pt := get_type_from_type_annotation(c, file_id, el.type_annotation)
					if pt == ct.TYPE_NONE {
						if el.value != nil {
							pt = widen_fresh_type(c, check_expr(c, file_id, el.value))
						} else {
							pt = ct.TYPE_ANY
						}
					}
					_synthesize_late_bound_index_sig(
						c,
						mb_mark,
						key_type,
						pt,
						.Optional in el.flags,
						false,
						binder.Node_Ref{file = file_id, node = el.id},
					)
				}
				continue
			}
			pt := get_type_from_type_annotation(c, file_id, el.type_annotation)
			if pt == ct.TYPE_NONE {
				pt = ct.TYPE_ANY
				if el.value != nil {
					if deferred.props.allocator.procedure == nil {
						deferred.props, _ = make([dynamic]_Deferred_Class_Prop, 0, 4, c.heap_alloc)
					}
					_, _ = append(&deferred.props, _Deferred_Class_Prop{
						file_id     = file_id,
						name        = key_atom,
						span        = el.span,
						value       = el.value,
						is_readonly = false,
					})
				} else if c.opts.no_implicit_any && !is_js && (is_ambient_cls || (.Declare in el.flags) || (.Abstract in el.flags) || !has_ctor_body) {
					if !((is_ambient_cls || (.Declare in el.flags)) && el.accessibility == .Private) {
						emit_diag(c, file_id, el.span, diag.DIAG_T_IMPLICIT_ANY, "implicit_any_member", "type annotation", atom_str(c, key_atom))
					}
				}
			}
			pflags := _class_member_prop_flags(el.accessibility, el.flags, el.key)
			member_builder_add_prop(c, mb_mark, ct.Prop_Info{
				name    = key_atom,
				type_id = pt,
				symbol  = _node_symbol(c, file_id, el.id),
				decl    = binder.Node_Ref{file = file_id, node = el.id},
				flags   = pflags,
			})

		case ^ast.Method_Definition:
			if el == nil || (.Static in el.flags) {
				continue
			}
			if el.kind == .Constructor {
				// Constructor parameter properties (`constructor(public x: number, private readonly y: string)`).
				if el.value != nil && el.value.params != nil {
					for &p in el.value.params.items {
						is_param_prop := p.accessibility != .None || (.Readonly in p.flags) || (.Override in p.flags)
						if !is_param_prop {
							continue
						}
						bi, is_bi := p.pattern.(^ast.Binding_Ident)
						if !is_bi || bi == nil {
							continue
						}
						pt := get_type_from_type_annotation(c, file_id, p.type_annotation)
						if pt == ct.TYPE_NONE {
							if p.initializer != nil {
								pt = widen_fresh_type(c, check_expr(c, file_id, p.initializer))
							} else {
								pt = ct.TYPE_ANY
							}
						}
						pflags: ct.Prop_Flags
						switch p.accessibility {
						case .Private:
							pflags += {.Private}
						case .Protected:
							pflags += {.Protected}
						case .Public, .None:
							pflags += {.Public}
						}
						if .Readonly in p.flags {
							pflags += {.Readonly}
						}
						if .Optional in p.flags {
							pflags += {.Optional}
						}
						if .Override in p.flags {
							pflags += {.Override}
						}
						key_atom := intern_str(c, bi.name)
						// Find member symbol in class members table if bound.
						mem_sym := binder.SYMBOL_ID_NONE
						if csym := binder.get_symbol(c.pb, cls_sym); csym != nil && csym.members != binder.SYMBOL_TABLE_ID_NONE {
							if ms, found := binder.symbol_table_pool_get(&c.pb.tables, csym.members, key_atom); found {
								mem_sym = binder.get_canonical_symbol(c.pb, ms)
							}
						}
						member_builder_add_prop(c, mb_mark, ct.Prop_Info{
							name    = key_atom,
							type_id = pt,
							symbol  = mem_sym,
							decl    = binder.Node_Ref{file = file_id, node = p.id},
							flags   = pflags,
						})
					}
				}
				continue
			}

			if (.Computed in el.flags) && c.diags != nil {
				_check_computed_class_key_restrictions(c, file_id, el.key, cls_sym)
			}
			if el.value != nil && c.diags != nil && !is_js {
				if (.Async in el.value.flags) && is_ambient_cls {
					emit_diag(c, file_id, el.span, diag.DIAG_T_INVALID_AMBIENT_CONTEXT, "async_in_ambient_context")
				}
				if (.Generator in el.value.flags) && el.value.body == nil {
					if is_ambient_cls {
						emit_diag(c, file_id, el.span, diag.DIAG_T_INVALID_AMBIENT_CONTEXT, "generator_in_ambient_context")
					} else {
						emit_diag(c, file_id, el.span, diag.DIAG_T_OVERLOAD_INCOMPATIBLE, "generator_overload_signature")
					}
				}
				if el.value.body == nil {
					_check_signature_params_no_initializers(c, file_id, el.value.params)
				}
			}
			key_atom, key_ok, key_type := _property_key_atom_or_type(c, file_id, el.key, .Computed in el.flags)
			if !key_ok || el.value == nil {
				if !key_ok && el.value != nil && (.Computed in el.flags) && key_type != ct.TYPE_NONE && _is_entity_name_property_key(el.key) {
					if el.kind == .Get {
						ret_t := get_type_from_type_annotation(c, file_id, el.value.return_type)
						if ret_t == ct.TYPE_NONE {
							ret_t = ct.TYPE_ANY
						}
						_synthesize_late_bound_index_sig(
							c,
							mb_mark,
							key_type,
							ret_t,
							.Optional in el.flags,
							true,
							binder.Node_Ref{file = file_id, node = el.id},
						)
					} else if el.kind == .Set {
						write_t := ct.TYPE_ANY
						if el.value.params != nil && len(el.value.params.items) > 0 {
							if pt := get_type_from_type_annotation(c, file_id, el.value.params.items[0].type_annotation); pt != ct.TYPE_NONE {
								write_t = pt
							}
						}
						_synthesize_late_bound_index_sig(
							c,
							mb_mark,
							key_type,
							write_t,
							.Optional in el.flags,
							false,
							binder.Node_Ref{file = file_id, node = el.id},
						)
					} else {
						sig_id := _build_signature_from_parts(
							c,
							file_id,
							el.value.id,
							el.value.type_parameters,
							el.value.this_param,
							el.value.params,
							el.value.return_type,
							true,
							false,
							el.value.body == nil,
						)
						if el.value.body != nil && (el.value.return_type == nil || is_js) {
							if deferred.methods.allocator.procedure == nil {
								deferred.methods, _ = make([dynamic]_Deferred_Class_Method, 0, 8, c.heap_alloc)
							}
							_, _ = append(&deferred.methods, _Deferred_Class_Method{
								file_id     = file_id,
								sig_id      = sig_id,
								fn          = el.value,
								is_iterator = false,
							})
						}
						if fn_obj, f_err := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved}); f_err == nil {
							single_sig := [1]ct.Sig_Id{sig_id}
							_ = ct.object_freeze_members(&c.store, fn_obj, nil, single_sig[:], nil, nil, nil)
							_synthesize_late_bound_index_sig(
								c,
								mb_mark,
								key_type,
								fn_obj,
								.Optional in el.flags,
								false,
								binder.Node_Ref{file = file_id, node = el.id},
							)
						}
					}
				}
				continue
			}
			pflags := _class_member_prop_flags(el.accessibility, el.flags, el.key)

			if el.kind == .Get {
				ret_t := get_type_from_type_annotation(c, file_id, el.value.return_type)
				if ret_t == ct.TYPE_NONE {
					ret_t = ct.TYPE_ANY
					if deferred.getters.allocator.procedure == nil {
						deferred.getters, _ = make([dynamic]_Deferred_Class_Getter, 0, 4, c.heap_alloc)
					}
					_, _ = append(&deferred.getters, _Deferred_Class_Getter{
						file_id = file_id,
						name    = key_atom,
						span    = el.span,
						body    = el.value.body,
					})
				}
				if existing, ok := member_builder_find_prop(c, mb_mark, key_atom); ok {
					existing.type_id = ret_t
					existing.flags += {.Get_Accessor}
					if .Set_Accessor in existing.flags {
						existing.flags -= {.Readonly}
					}
				} else {
					member_builder_add_prop(c, mb_mark, ct.Prop_Info{
						name    = key_atom,
						type_id = ret_t,
						symbol  = _node_symbol(c, file_id, el.id),
						decl    = binder.Node_Ref{file = file_id, node = el.id},
						flags   = pflags | {.Get_Accessor, .Readonly},
					})
				}
				continue
			}

			if el.kind == .Set {
				write_t := ct.TYPE_ANY
				has_param_ann := false
				if el.value.params != nil && len(el.value.params.items) > 0 {
					if pt := get_type_from_type_annotation(c, file_id, el.value.params.items[0].type_annotation); pt != ct.TYPE_NONE {
						write_t = pt
						has_param_ann = true
					}
				}
				if existing, ok := member_builder_find_prop(c, mb_mark, key_atom); ok {
					if !has_param_ann && (.Get_Accessor in existing.flags) && existing.type_id != ct.TYPE_ANY && existing.type_id != ct.TYPE_NONE {
						write_t = existing.type_id
					}
					existing.write_type_id = write_t
					existing.flags += {.Set_Accessor}
					existing.flags -= {.Readonly}
					if !has_param_ann {
						if deferred.unannotated_setters.allocator.procedure == nil {
							deferred.unannotated_setters, _ = make([dynamic]str.Atom, 0, 4, c.heap_alloc)
						}
						_, _ = append(&deferred.unannotated_setters, key_atom)
					}
				} else {
					member_builder_add_prop(c, mb_mark, ct.Prop_Info{
						name          = key_atom,
						type_id       = write_t,
						write_type_id = write_t,
						symbol        = _node_symbol(c, file_id, el.id),
						decl          = binder.Node_Ref{file = file_id, node = el.id},
						flags         = pflags | {.Set_Accessor},
					})
					if !has_param_ann {
						if deferred.unannotated_setters.allocator.procedure == nil {
							deferred.unannotated_setters, _ = make([dynamic]str.Atom, 0, 4, c.heap_alloc)
						}
						_, _ = append(&deferred.unannotated_setters, key_atom)
					}
				}
				continue
			}

			// Regular / overloaded class method.
			// Skip implementation body immediately when overload signatures already exist!
			if existing, ok := member_builder_find_prop(c, mb_mark, key_atom); ok && (.Method in existing.flags) {
				if el.value.body != nil {
					continue
				}
				existing_type_id := existing.type_id
				sig_id := _build_signature_from_parts(
					c,
					file_id,
					el.value.id,
					el.value.type_parameters,
					el.value.this_param,
					el.value.params,
					el.value.return_type,
					true,
					false,
					true,
				)
				if ct.store_object(&c.store, existing_type_id) != nil {
					_ = ct.object_add_call_sig(&c.store, existing_type_id, sig_id)
				}
				continue
			}

			sig_id := _build_signature_from_parts(
				c,
				file_id,
				el.value.id,
				el.value.type_parameters,
				el.value.this_param,
				el.value.params,
				el.value.return_type,
				true,
				false,
				el.value.body == nil,
			)
			if c.diags != nil && !is_js {
				_check_fn_explicit_return_rules(c, file_id, el.value, sig_id)
			}
			if el.value.body != nil && (el.value.return_type == nil || _is_js_file_id(c, file_id)) {
				if deferred.methods.allocator.procedure == nil {
					deferred.methods, _ = make([dynamic]_Deferred_Class_Method, 0, 8, c.heap_alloc)
				}
				_, _ = append(&deferred.methods, _Deferred_Class_Method{
					file_id     = file_id,
					sig_id      = sig_id,
					fn          = el.value,
					is_iterator = _is_iterator_method_key(c, key_atom, el.key, .Computed in el.flags),
				})
			}
			fn_obj, f_err := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
			if f_err != nil {
				continue
			}
			single_sig := [1]ct.Sig_Id{sig_id}
			_ = ct.object_freeze_members(&c.store, fn_obj, nil, single_sig[:], nil, nil, nil)
			member_builder_add_prop(c, mb_mark, ct.Prop_Info{
				name    = key_atom,
				type_id = fn_obj,
				symbol  = _node_symbol(c, file_id, el.id),
				decl    = binder.Node_Ref{file = file_id, node = el.id},
				flags   = pflags | {.Method},
			})
		}
	}
}

@(private = "file")
_set_or_add_ctor_prop :: proc(c: ^Checker, ctor_obj_id: ct.Type_Id, info: ct.Prop_Info) {
	if existing, ok := ct.object_find_prop(&c.store, ct.store_object(&c.store, ctor_obj_id), info.name); ok {
		existing^ = info
		return
	}
	_ = ct.object_add_prop(&c.store, ctor_obj_id, info)
}

@(private = "file", require_results)
_try_synthesize_explicit_fn_field_type :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	init: ast.Expr,
) -> (ct.Type_Id, bool) {
	if init == nil {
		return ct.TYPE_NONE, false
	}
	unw := ast.expr_without_parens(init)
	#partial switch fn in unw {
	case ^ast.Arrow_Function_Expr:
		if fn == nil || fn.return_type == nil {
			return ct.TYPE_NONE, false
		}
		if fn.params != nil {
			for &p in fn.params.items {
				if p.type_annotation == nil && p.initializer == nil {
					return ct.TYPE_NONE, false
				}
			}
			if fn.params.rest != nil && fn.params.rest.type_annotation == nil {
				return ct.TYPE_NONE, false
			}
		}
		obj_id, err := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
		if err != nil {
			return ct.TYPE_NONE, false
		}
		sig_id := _build_signature_from_parts(
			c,
			file_id,
			fn.id,
			fn.type_parameters,
			nil,
			fn.params,
			fn.return_type,
			false,
			false,
		)
		single_sig := [1]ct.Sig_Id{sig_id}
		_ = ct.object_freeze_members(&c.store, obj_id, nil, single_sig[:], nil, nil, nil)
		return obj_id, true

	case ^ast.Function_Node:
		if fn == nil || fn.return_type == nil {
			return ct.TYPE_NONE, false
		}
		if fn.params != nil {
			for &p in fn.params.items {
				if p.type_annotation == nil && p.initializer == nil {
					return ct.TYPE_NONE, false
				}
			}
			if fn.params.rest != nil && fn.params.rest.type_annotation == nil {
				return ct.TYPE_NONE, false
			}
		}
		obj_id, err := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
		if err != nil {
			return ct.TYPE_NONE, false
		}
		sig_id := _build_signature_from_parts(
			c,
			file_id,
			fn.id,
			fn.type_parameters,
			fn.this_param,
			fn.params,
			fn.return_type,
			false,
			false,
		)
		single_sig := [1]ct.Sig_Id{sig_id}
		_ = ct.object_freeze_members(&c.store, obj_id, nil, single_sig[:], nil, nil, nil)
		return obj_id, true
	}
	return ct.TYPE_NONE, false
}

@(private = "file", require_results)
_class_has_explicit_ctor :: proc "contextless" (cls: ^ast.Class_Node) -> bool {
	if cls == nil || cls.body == nil {
		return false
	}
	for elem in cls.body.body {
		if md, is_md := elem.(^ast.Method_Definition); is_md && md != nil && md.kind == .Constructor {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_build_class_constructor_type :: proc(c: ^Checker, sym: ^binder.Check_Symbol) -> ct.Type_Id {
	// Find primary Class_Node declaration first so circular heritage cycles with inherited
	// constructors can return a deferred (lazy) constructor shell until heritage unwinds.
	cls: ^ast.Class_Node
	cls_it := binder.symbol_decl_iter(c.pb, sym)
	for ref in binder.symbol_decl_next(&cls_it) {
		f := binder.get_file(c.pb, ref.file)
		if f == nil || int(ref.node) >= len(f.nodes) {
			continue
		}
		if cn, ok := f.nodes[ref.node].(^ast.Class_Node); ok && cn != nil {
			cls = cn
			break
		}
	}
	if cls != nil && cls.super_class != nil && !_class_has_explicit_ctor(cls) && _is_in_heritage_stack(c, sym.id) {
		ctor_obj_id, err := ct.make_object_type(&c.store, {.Anonymous, .Is_Constructor_Type, .Base_Types_Resolved}, sym.id, sym.name)
		if err != nil {
			return ct.TYPE_ERROR
		}
		c.symbol_types[sym.id] = ctor_obj_id
		return ctor_obj_id
	}

	ctor_obj_id, err := ct.make_object_type(&c.store, {.Anonymous, .Is_Constructor_Type, .Members_Resolved, .Base_Types_Resolved}, sym.id, sym.name)
	if err != nil {
		return ct.TYPE_ERROR
	}
	// Pre-cache constructor shell BEFORE resolving `super_class` so merged class+namespace
	// hierarchies (`class Stream {}; namespace Stream { class Duplex extends Stream {}; }`
	// checked bottom-up from `Duplex`) do not trigger false `T3157 circular_type` when
	// `Stream`'s namespace exports reference `Duplex`!
	c.symbol_types[sym.id] = ctor_obj_id
	return _populate_class_constructor_type(c, sym, ctor_obj_id)
}

@(private = "file", require_results)
_populate_class_constructor_type :: proc(c: ^Checker, sym: ^binder.Check_Symbol, ctor_obj_id: ct.Type_Id) -> ct.Type_Id {
	inst_type := get_declared_type_of_symbol(c, sym.id)

	// Find primary Class_Node declaration.
	cls: ^ast.Class_Node
	cls_file := binder.FILE_ID_NONE
	cls_it := binder.symbol_decl_iter(c.pb, sym)
	for ref in binder.symbol_decl_next(&cls_it) {
		f := binder.get_file(c.pb, ref.file)
		if f == nil || int(ref.node) >= len(f.nodes) {
			continue
		}
		if cn, ok := f.nodes[ref.node].(^ast.Class_Node); ok && cn != nil {
			cls = cn
			cls_file = ref.file
			break
		}
	}
	if cls == nil {
		return ctor_obj_id
	}

	save_diags := c.diags
	if _should_suppress_diags_for_file(c, cls_file) {
		c.diags = nil
	}
	defer c.diags = save_diags

	is_abstract := .Abstract in cls.flags
	inst_obj := ct.store_object(&c.store, inst_type)
	// `ct.object_type_params` is an immutable arena-backed Type_List slice; slice past any
	// captured outer type parameters so constructor signatures & TS2302 only see own params!
	all_cls_tparams := ct.object_type_params(&c.store, inst_obj)
	outer_tp_count := int(inst_obj.outer_type_param_count) if inst_obj != nil else 0
	cls_tparams := all_cls_tparams[outer_tp_count:] if outer_tp_count <= len(all_cls_tparams) else nil

	has_explicit_ctor := false
	mb_mark := member_builder_push(c)

	// Phase 1: Collect explicit `constructor` signatures FIRST (without evaluating static initializers).
	if cls.body != nil {
		ctor_acc_seen := false
		ctor_acc_expected := ast.Ts_Accessibility.Public
		for elem in cls.body.body {
			el, is_md := elem.(^ast.Method_Definition)
			if !is_md || el == nil || el.value == nil || el.kind != .Constructor {
				continue
			}
			if c.diags != nil && !_is_js_file_id(c, cls_file) {
				eff_acc := el.accessibility if el.accessibility != .None else ast.Ts_Accessibility.Public
				if !ctor_acc_seen {
					ctor_acc_seen = true
					ctor_acc_expected = eff_acc
				} else if eff_acc != ctor_acc_expected {
					emit_diag(c, cls_file, el.span, diag.DIAG_T_OVERLOAD_INCOMPATIBLE, "constructor_overload_accessibility")
				}
				if el.value.body == nil {
					_check_signature_params_no_initializers(c, cls_file, el.value.params)
				}
			}
			has_explicit_ctor = true
			sig_id := _build_signature_from_parts(
				c,
				cls_file,
				el.id,
				nil,
				nil,
				el.value.params,
				nil,
				false,
				is_abstract,
				el.value.body == nil,
			)
			if sig := ct.store_signature(&c.store, sig_id); sig != nil {
				sig.return_type = inst_type
				if len(cls_tparams) > 0 {
					_ = ct.store_signature_set_type_params(&c.store, sig_id, cls_tparams)
				}
			}
			member_builder_add_construct_sig(c, mb_mark, sig_id)
		}
	}

	// Inherit base class construct signatures & static properties (and generic mixin intersection).
	mixin_base_tp := ct.TYPE_NONE
	if cls.super_class != nil {
		base_ctor_t := check_expr(c, cls_file, cls.super_class)
		if ct.store_kind(&c.store, base_ctor_t) == .Type_Parameter {
			mixin_base_tp = base_ctor_t
			base_inst_t := _make_mixin_instance_type(c, base_ctor_t)
			ret_inst_t, _ := ct.make_intersection2(&c.store, inst_type, base_inst_t)
			if has_explicit_ctor {
				for sid in c.member_builder.construct_sigs[mb_mark.ctors_base:] {
					if sig := ct.store_signature(&c.store, sid); sig != nil {
						sig.return_type = ret_inst_t
					}
				}
			} else {
				inherited_ctor := false
				eff_base := get_base_constraint_type(c, base_ctor_t)
				sbuf: _Sig_Buf
				defer _sig_buf_destroy(&sbuf)
				_collect_signatures_buf(c, eff_base, true, &sbuf)
				for bsig_id in _sig_buf_slice(&sbuf) {
					if bsig := ct.store_signature(&c.store, bsig_id); bsig != nil {
						derived_sig := bsig^
						derived_sig.decl = binder.NODE_REF_NONE
						derived_sig.target = ct.SIG_ID_NONE
						derived_sig.mapper = ct.MAPPER_ID_NONE
						derived_sig.return_type = ret_inst_t
						derived_sig.is_abstract = is_abstract
						if len(cls_tparams) > 0 {
							derived_sig.type_params = cls_tparams
						}
						new_sid, _ := ct.store_add_signature(&c.store, derived_sig)
						member_builder_add_construct_sig(c, mb_mark, new_sid)
						inherited_ctor = true
					}
				}
				if !inherited_ctor {
					rest_params := [1]ct.Param_Info{{
						name    = intern_str(c, "args"),
						type_id = make_array_type(c, ct.TYPE_ANY, false),
						is_rest = true,
					}}
					def_sig, _ := ct.store_add_signature(&c.store, ct.Signature{
						type_params = cls_tparams,
						params      = rest_params[:],
						return_type = ret_inst_t,
						has_rest    = true,
						is_abstract = is_abstract,
					})
					member_builder_add_construct_sig(c, mb_mark, def_sig)
				}
			}
		} else if ct.store_kind(&c.store, base_ctor_t) == .Object && base_ctor_t != ctor_obj_id {
			ensure_object_members_resolved(c, base_ctor_t)
			bobj := ct.store_object(&c.store, base_ctor_t)
			if bobj != nil {
				// Snapshot props and construct signatures before mutating store pools.
				bprops_stack: [16]ct.Prop_Info = ---
				bprops, bprops_heap := _stack_or_heap_copy(ct.object_props(&c.store, bobj), bprops_stack[:], c.heap_alloc)
				defer if bprops_heap {
					delete(bprops, c.heap_alloc)
				}
				bsigs_stack: [8]ct.Sig_Id = ---
				bsigs, bsigs_heap := _stack_or_heap_copy(ct.object_construct_sigs(&c.store, bobj), bsigs_stack[:], c.heap_alloc)
				defer if bsigs_heap {
					delete(bsigs, c.heap_alloc)
				}
				bidxs_stack: [4]ct.Index_Info = ---
				bidxs, bidxs_heap := _stack_or_heap_copy(ct.object_index_infos(&c.store, bobj), bidxs_stack[:], c.heap_alloc)
				defer if bidxs_heap {
					delete(bidxs, c.heap_alloc)
				}
				// Inherit static props & static index signatures from base constructor (own static props overwrite below).
				for p in bprops {
					if _, exists := member_builder_find_prop(c, mb_mark, p.name); !exists {
						ip := p
						ip.flags += {.Inherited}
						member_builder_push_prop_unique(c, ip)
					}
				}
				for ii in bidxs {
					member_builder_add_index_info(c, mb_mark, ii, true)
				}
				if !has_explicit_ctor {
					// Only instantiate inherited constructor parameters when at least one base
					// construct signature actually has BOTH type parameters AND formal parameters!
					needs_param_inst := false
					for bsig_id in bsigs {
						if bsig := ct.store_signature(&c.store, bsig_id); bsig != nil && len(bsig.type_params) > 0 && len(bsig.params) > 0 {
							needs_param_inst = true
							break
						}
					}

					super_args_stack: [8]ct.Type_Id = ---
					super_args: []ct.Type_Id
					super_args_heap := false
					if needs_param_inst && cls.super_type_arguments != nil && len(cls.super_type_arguments.params) > 0 {
						n_super := len(cls.super_type_arguments.params)
						super_args, super_args_heap = _stack_or_heap_alloc(ct.Type_Id, super_args_stack[:], n_super, c.heap_alloc)
						if len(super_args) != n_super {
							if super_args_heap {
								delete(super_args, c.heap_alloc)
								super_args_heap = false
							}
							super_args = nil
							c.oom = true
						} else {
							for ta, ti in cls.super_type_arguments.params {
								super_args[ti] = get_type_from_type_node(c, cls_file, ta)
							}
						}
					}
					defer if super_args_heap {
						delete(super_args, c.heap_alloc)
					}

					for bsig_id in bsigs {
						if bsig := ct.store_signature(&c.store, bsig_id); bsig != nil {
							derived_sig := bsig^
							inst_p_stack: [8]ct.Param_Info = ---
							inst_params: []ct.Param_Info
							inst_params_heap := false
							if needs_param_inst && len(bsig.type_params) > 0 && len(bsig.params) > 0 {
								tp_count := len(bsig.type_params)
								b_tps_stack: [8]ct.Type_Id = ---
								b_tps, b_tps_heap := _stack_or_heap_copy(bsig.type_params, b_tps_stack[:], c.heap_alloc)
								b_args_stack: [8]ct.Type_Id = ---
								b_args, b_args_heap := _stack_or_heap_alloc(ct.Type_Id, b_args_stack[:], tp_count, c.heap_alloc)
								if len(b_tps) == tp_count && len(b_args) == tp_count {
									for i in 0 ..< tp_count {
										if i < len(super_args) {
											b_args[i] = super_args[i]
										} else if tpd := ct.store_type_param(&c.store, b_tps[i]); tpd != nil && tpd.default_type != ct.TYPE_NONE {
											b_args[i] = tpd.default_type
										} else {
											b_args[i] = ct.TYPE_ANY
										}
									}
									if smapper, m_err := ct.make_array_mapper(&c.store, b_tps, b_args); m_err == nil && smapper != ct.MAPPER_ID_NONE {
										// Instantiate only parameter types (return_type and type_params are overwritten below).
										n_params := len(ct.store_signature(&c.store, bsig_id).params)
										inst_params, inst_params_heap = _stack_or_heap_alloc(ct.Param_Info, inst_p_stack[:], n_params, c.heap_alloc)
										if len(inst_params) == n_params {
											for pi in 0 ..< n_params {
												pinfo := ct.store_signature(&c.store, bsig_id).params[pi]
												pinfo.type_id = instantiate_type(c, pinfo.type_id, smapper)
												inst_params[pi] = pinfo
											}
											derived_sig.params = inst_params
										}
									}
								}
								if b_tps_heap {
									delete(b_tps, c.heap_alloc)
								}
								if b_args_heap {
									delete(b_args, c.heap_alloc)
								}
							}
							derived_sig.decl = binder.NODE_REF_NONE
							derived_sig.target = ct.SIG_ID_NONE
							derived_sig.mapper = ct.MAPPER_ID_NONE
							derived_sig.return_type = inst_type
							derived_sig.is_abstract = is_abstract
							derived_sig.type_params = cls_tparams
							new_sid, _ := ct.store_add_signature(&c.store, derived_sig)
							if inst_params_heap {
								delete(inst_params, c.heap_alloc)
							}
							member_builder_add_construct_sig(c, mb_mark, new_sid)
						}
					}
				}
			}
		} else if ct.store_kind(&c.store, base_ctor_t) == .Intersection {
			// Inherit static properties, static index signatures, and construct signatures from
			// intersection mixin constructors (`Mixin(ConcreteBase)`, `typeof M1 & typeof C1`, etc.).
			if inter := ct.store_intersection(&c.store, base_ctor_t); inter != nil && len(inter.types) > 0 {
				m_stack: [8]ct.Type_Id = ---
				members, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
				defer if m_heap {
					delete(members, c.heap_alloc)
				}
				for m in members {
					em := get_base_constraint_type(c, m) if ct.store_kind(&c.store, m) == .Type_Parameter else m
					if ct.store_kind(&c.store, em) != .Object || em == ctor_obj_id {
						continue
					}
					ensure_object_members_resolved(c, em)
					mobj := ct.store_object(&c.store, em)
					if mobj == nil {
						continue
					}
					mp_stack: [16]ct.Prop_Info = ---
					mprops, mp_heap := _stack_or_heap_copy(ct.object_props(&c.store, mobj), mp_stack[:], c.heap_alloc)
					for p in mprops {
						if _, exists := member_builder_find_prop(c, mb_mark, p.name); !exists {
							ip := p
							ip.flags += {.Inherited}
							member_builder_push_prop_unique(c, ip)
						}
					}
					if mp_heap {
						delete(mprops, c.heap_alloc)
					}
					mi_stack: [4]ct.Index_Info = ---
					midxs, mi_heap := _stack_or_heap_copy(ct.object_index_infos(&c.store, mobj), mi_stack[:], c.heap_alloc)
					for ii in midxs {
						member_builder_add_index_info(c, mb_mark, ii, true)
					}
					if mi_heap {
						delete(midxs, c.heap_alloc)
					}
				}
				if !has_explicit_ctor {
					sbuf: _Sig_Buf
					defer _sig_buf_destroy(&sbuf)
					_collect_signatures_buf(c, base_ctor_t, true, &sbuf)
					for bsig_id in _sig_buf_slice(&sbuf) {
						if bsig := ct.store_signature(&c.store, bsig_id); bsig != nil {
							derived_sig := bsig^
							derived_sig.decl = binder.NODE_REF_NONE
							derived_sig.target = ct.SIG_ID_NONE
							derived_sig.mapper = ct.MAPPER_ID_NONE
							derived_sig.return_type = inst_type
							derived_sig.is_abstract = is_abstract
							derived_sig.type_params = cls_tparams
							new_sid, _ := ct.store_add_signature(&c.store, derived_sig)
							member_builder_add_construct_sig(c, mb_mark, new_sid)
						}
					}
				}
			}
		}
	}

	if len(c.member_builder.construct_sigs[mb_mark.ctors_base:]) == 0 {
		def_sig, _ := ct.store_add_signature(&c.store, ct.Signature{
			type_params = cls_tparams,
			return_type = inst_type,
			is_abstract = is_abstract,
		})
		member_builder_add_construct_sig(c, mb_mark, def_sig)
	}

	member_builder_freeze(c, ctor_obj_id, mb_mark)
	member_builder_pop(c, mb_mark)

	// Cache the constructor type BEFORE evaluating static member initializers / methods so
	// self-referencing factories (`static create = (issues) => new ZodError(issues)`) resolve
	// cleanly to `ctor_obj_id` with full `construct_sigs` and zero bogus `T3157 circular_type`!
	final_ctor_t := ctor_obj_id
	if mixin_base_tp != ct.TYPE_NONE {
		final_ctor_t, _ = ct.make_intersection2(&c.store, ctor_obj_id, mixin_base_tp)
	}
	c.symbol_types[sym.id] = final_ctor_t

	// Phase 2 (2-pass): Register ALL static member shells, annotated types, static index
	// signatures, and getter/setter pairs BEFORE evaluating static field initializers,
	// unannotated static getter bodies, and unannotated static method bodies so forward
	// static references (`static s = C.#method()`, `static get #f() { A.#x = 1; }`, etc.)
	// resolve cleanly!
	save_cls := c.cur_class_sym
	save_this := c.cur_this_type
	c.cur_class_sym = sym.id
	c.cur_this_type = final_ctor_t
	defer {
		c.cur_class_sym = save_cls
		c.cur_this_type = save_this
	}

	if cls.body != nil {
		_Deferred_Static_Prop :: struct {
			name:        str.Atom,
			span:        sp.Span,
			value:       ast.Expr,
			is_readonly: bool,
		}
		_Deferred_Static_Getter :: struct {
			name: str.Atom,
			span: sp.Span,
			body: ^ast.Function_Body,
		}
		_Deferred_Static_Method :: struct {
			span:   sp.Span,
			sig_id: ct.Sig_Id,
			fn:     ^ast.Function_Node,
		}
		def_props: [dynamic]_Deferred_Static_Prop
		def_getters: [dynamic]_Deferred_Static_Getter
		def_methods: [dynamic]_Deferred_Static_Method
		unannotated_setters: [dynamic]str.Atom
		defer {
			if def_props.allocator.procedure != nil { delete(def_props) }
			if def_getters.allocator.procedure != nil { delete(def_getters) }
			if def_methods.allocator.procedure != nil { delete(def_methods) }
			if unannotated_setters.allocator.procedure != nil { delete(unannotated_setters) }
		}

		// Pass 2A: Register all static index signatures, field/accessor/method shells & explicit types.
		for elem in cls.body.body {
			switch el in elem {
			case ^ast.Static_Block:
				// Checked in Pass 2B after all static shells are registered.

			case ^ast.Ts_Index_Signature:
				if el == nil || !el.static || len(el.parameters) == 0 || el.parameters[0] == nil {
					continue
				}
				kt := get_type_from_type_annotation(c, cls_file, el.parameters[0].type_annotation)
				if kt == ct.TYPE_NONE {
					kt = ct.TYPE_STRING
				}
				vt := get_type_from_type_annotation(c, cls_file, el.type_annotation)
				if vt == ct.TYPE_NONE {
					vt = ct.TYPE_ANY
				}
				if len(cls_tparams) > 0 {
					if _type_refs_any_type_param(c, kt, cls_tparams, 0) || _type_refs_any_type_param(c, vt, cls_tparams, 0) {
						emit_diag(c, cls_file, el.span, diag.DIAG_T_INVALID_TYPE_PARAM, "static_member_class_tparam")
					}
				}
				new_ii := ct.Index_Info{
					key_type    = kt,
					value_type  = vt,
					decl        = binder.Node_Ref{file = cls_file, node = el.id},
					is_readonly = el.readonly,
				}
				// Own static index signature overrides any inherited base static index signature of the same key type.
				updated_ii := false
				if ctor_o := ct.store_object(&c.store, ctor_obj_id); ctor_o != nil {
					for &existing_ii in ct.object_index_infos(&c.store, ctor_o) {
						if existing_ii.key_type == kt {
							existing_ii = new_ii
							updated_ii = true
							break
						}
					}
				}
				if !updated_ii {
					_ = ct.object_add_index_info(&c.store, ctor_obj_id, new_ii, true)
				}

			case ^ast.Property_Definition:
				if el == nil || (.Static not_in el.flags) {
					continue
				}
				key_atom, key_ok := _property_key_atom(c, cls_file, el.key, .Computed in el.flags)
				if !key_ok {
					continue
				}
				pt := get_type_from_type_annotation(c, cls_file, el.type_annotation)
				if pt == ct.TYPE_NONE {
					if synth_t, synth_ok := _try_synthesize_explicit_fn_field_type(c, cls_file, el.value); synth_ok {
						pt = synth_t
						if len(cls_tparams) > 0 && _type_refs_any_type_param(c, pt, cls_tparams, 0) {
							emit_diag(c, cls_file, el.span, diag.DIAG_T_INVALID_TYPE_PARAM, "static_member_class_tparam")
						}
					} else {
						pt = ct.TYPE_ANY
						if el.value != nil {
							if def_props.allocator.procedure == nil {
								def_props, _ = make([dynamic]_Deferred_Static_Prop, 0, 4, c.heap_alloc)
							}
							_, _ = append(&def_props, _Deferred_Static_Prop{
								name        = key_atom,
								span        = el.span,
								value       = el.value,
								is_readonly = .Readonly in el.flags,
							})
						}
					}
				} else if len(cls_tparams) > 0 && _type_refs_any_type_param(c, pt, cls_tparams, 0) {
					emit_diag(c, cls_file, el.span, diag.DIAG_T_INVALID_TYPE_PARAM, "static_member_class_tparam")
				}
				pflags := _class_member_prop_flags(el.accessibility, el.flags, el.key)
				_set_or_add_ctor_prop(c, ctor_obj_id, ct.Prop_Info{
					name    = key_atom,
					type_id = pt,
					symbol  = _node_symbol(c, cls_file, el.id),
					decl    = binder.Node_Ref{file = cls_file, node = el.id},
					flags   = pflags,
				})

			case ^ast.Accessor_Property:
				if el == nil || (.Static not_in el.flags) {
					continue
				}
				key_atom, key_ok := _property_key_atom(c, cls_file, el.key, .Computed in el.flags)
				if !key_ok {
					continue
				}
				pt := get_type_from_type_annotation(c, cls_file, el.type_annotation)
				if pt == ct.TYPE_NONE {
					pt = ct.TYPE_ANY
					if el.value != nil {
						if def_props.allocator.procedure == nil {
							def_props, _ = make([dynamic]_Deferred_Static_Prop, 0, 4, c.heap_alloc)
						}
						_, _ = append(&def_props, _Deferred_Static_Prop{
							name        = key_atom,
							span        = el.span,
							value       = el.value,
							is_readonly = false,
						})
					}
				} else if len(cls_tparams) > 0 && _type_refs_any_type_param(c, pt, cls_tparams, 0) {
					emit_diag(c, cls_file, el.span, diag.DIAG_T_INVALID_TYPE_PARAM, "static_member_class_tparam")
				}
				pflags := _class_member_prop_flags(el.accessibility, el.flags, el.key)
				_set_or_add_ctor_prop(c, ctor_obj_id, ct.Prop_Info{
					name    = key_atom,
					type_id = pt,
					symbol  = _node_symbol(c, cls_file, el.id),
					decl    = binder.Node_Ref{file = cls_file, node = el.id},
					flags   = pflags,
				})

			case ^ast.Method_Definition:
				if el == nil || el.value == nil || el.kind == .Constructor || (.Static not_in el.flags) {
					continue
				}
				key_atom, key_ok := _property_key_atom(c, cls_file, el.key, .Computed in el.flags)
				if !key_ok {
					continue
				}
				pflags := _class_member_prop_flags(el.accessibility, el.flags, el.key)
				if el.kind == .Get {
					ret_t := get_type_from_type_annotation(c, cls_file, el.value.return_type)
					if ret_t == ct.TYPE_NONE {
						ret_t = ct.TYPE_ANY
						if el.value.body != nil {
							if def_getters.allocator.procedure == nil {
								def_getters, _ = make([dynamic]_Deferred_Static_Getter, 0, 4, c.heap_alloc)
							}
							_, _ = append(&def_getters, _Deferred_Static_Getter{
								name = key_atom,
								span = el.span,
								body = el.value.body,
							})
						}
					} else if len(cls_tparams) > 0 && _type_refs_any_type_param(c, ret_t, cls_tparams, 0) {
						emit_diag(c, cls_file, el.span, diag.DIAG_T_INVALID_TYPE_PARAM, "static_member_class_tparam")
					}
					if existing, ok := ct.object_find_prop(&c.store, ct.store_object(&c.store, ctor_obj_id), key_atom); ok && (.Inherited not_in existing.flags) && (.Set_Accessor in existing.flags) {
						existing.type_id = ret_t
						existing.flags |= pflags | {.Get_Accessor}
						existing.flags -= {.Readonly}
					} else {
						_set_or_add_ctor_prop(c, ctor_obj_id, ct.Prop_Info{
							name    = key_atom,
							type_id = ret_t,
							symbol  = _node_symbol(c, cls_file, el.id),
							decl    = binder.Node_Ref{file = cls_file, node = el.id},
							flags   = pflags | {.Get_Accessor, .Readonly},
						})
					}
					continue
				}

				if el.kind == .Set {
					write_t := ct.TYPE_ANY
					has_param_ann := false
					if el.value.params != nil && len(el.value.params.items) > 0 {
						if pt := get_type_from_type_annotation(c, cls_file, el.value.params.items[0].type_annotation); pt != ct.TYPE_NONE {
							write_t = pt
							has_param_ann = true
						}
					}
					if len(cls_tparams) > 0 && _type_refs_any_type_param(c, write_t, cls_tparams, 0) {
						emit_diag(c, cls_file, el.span, diag.DIAG_T_INVALID_TYPE_PARAM, "static_member_class_tparam")
					}
					if existing, ok := ct.object_find_prop(&c.store, ct.store_object(&c.store, ctor_obj_id), key_atom); ok && (.Inherited not_in existing.flags) && (.Get_Accessor in existing.flags) {
						if !has_param_ann && existing.type_id != ct.TYPE_ANY && existing.type_id != ct.TYPE_NONE {
							write_t = existing.type_id
						}
						existing.write_type_id = write_t
						existing.flags |= pflags | {.Set_Accessor}
						existing.flags -= {.Readonly}
						if !has_param_ann {
							if unannotated_setters.allocator.procedure == nil {
								unannotated_setters, _ = make([dynamic]str.Atom, 0, 4, c.heap_alloc)
							}
							_, _ = append(&unannotated_setters, key_atom)
						}
					} else {
						_set_or_add_ctor_prop(c, ctor_obj_id, ct.Prop_Info{
							name          = key_atom,
							type_id       = write_t,
							write_type_id = write_t,
							symbol        = _node_symbol(c, cls_file, el.id),
							decl          = binder.Node_Ref{file = cls_file, node = el.id},
							flags         = pflags | {.Set_Accessor},
						})
						if !has_param_ann {
							if unannotated_setters.allocator.procedure == nil {
								unannotated_setters, _ = make([dynamic]str.Atom, 0, 4, c.heap_alloc)
							}
							_, _ = append(&unannotated_setters, key_atom)
						}
					}
					continue
				}

				// Overloaded static method: skip implementation body if overload sigs already exist on THIS class.
				if existing, ok := ct.object_find_prop(&c.store, ct.store_object(&c.store, ctor_obj_id), key_atom); ok && (.Inherited not_in existing.flags) && (.Method in existing.flags) {
					if el.value.body != nil {
						continue
					}
					existing_type_id := existing.type_id
					sig_id := _build_signature_from_parts(
						c,
						cls_file,
						el.value.id,
						el.value.type_parameters,
						el.value.this_param,
						el.value.params,
						el.value.return_type,
						true,
						false,
						true,
					)
					if len(cls_tparams) > 0 && _sig_refs_any_type_param(c, sig_id, cls_tparams, 0) {
						emit_diag(c, cls_file, el.span, diag.DIAG_T_INVALID_TYPE_PARAM, "static_member_class_tparam")
					}
					if ct.store_object(&c.store, existing_type_id) != nil {
						_ = ct.object_add_call_sig(&c.store, existing_type_id, sig_id)
					}
					continue
				}

				sig_id := _build_signature_from_parts(
					c,
					cls_file,
					el.value.id,
					el.value.type_parameters,
					el.value.this_param,
					el.value.params,
					el.value.return_type,
					true,
					false,
					el.value.body == nil,
				)
				if el.value.body != nil && (el.value.return_type == nil || _is_js_file_id(c, cls_file)) {
					if def_methods.allocator.procedure == nil {
						def_methods, _ = make([dynamic]_Deferred_Static_Method, 0, 4, c.heap_alloc)
					}
					_, _ = append(&def_methods, _Deferred_Static_Method{
						span   = el.span,
						sig_id = sig_id,
						fn     = el.value,
					})
				} else if len(cls_tparams) > 0 && _sig_refs_any_type_param(c, sig_id, cls_tparams, 0) {
					emit_diag(c, cls_file, el.span, diag.DIAG_T_INVALID_TYPE_PARAM, "static_member_class_tparam")
				}
				fn_obj, f_err := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
				if f_err == nil {
					single_sig := [1]ct.Sig_Id{sig_id}
					_ = ct.object_freeze_members(&c.store, fn_obj, nil, single_sig[:], nil, nil, nil)
					_set_or_add_ctor_prop(c, ctor_obj_id, ct.Prop_Info{
						name    = key_atom,
						type_id = fn_obj,
						symbol  = _node_symbol(c, cls_file, el.id),
						decl    = binder.Node_Ref{file = cls_file, node = el.id},
						flags   = pflags | {.Method},
					})
				}
			}
		}

		// Pass 2B: Run deferred static method, getter, and field inferences now that ALL static shells exist!
		for item in def_methods {
			_finish_function_node_signature_inference(c, cls_file, item.fn, item.sig_id)
			if len(cls_tparams) > 0 && _sig_refs_any_type_param(c, item.sig_id, cls_tparams, 0) {
				emit_diag(c, cls_file, item.span, diag.DIAG_T_INVALID_TYPE_PARAM, "static_member_class_tparam")
			}
		}
		for item in def_getters {
			ret_t := _infer_function_body_return_type(c, cls_file, item.body, false, false)
			if len(cls_tparams) > 0 && _type_refs_any_type_param(c, ret_t, cls_tparams, 0) {
				emit_diag(c, cls_file, item.span, diag.DIAG_T_INVALID_TYPE_PARAM, "static_member_class_tparam")
			}
			if prop, ok := ct.object_find_prop(&c.store, ct.store_object(&c.store, ctor_obj_id), item.name); ok {
				prop.type_id = ret_t
			}
		}
		for key_atom in unannotated_setters {
			if prop, ok := ct.object_find_prop(&c.store, ct.store_object(&c.store, ctor_obj_id), key_atom); ok {
				if (.Get_Accessor in prop.flags) && prop.write_type_id == ct.TYPE_ANY && prop.type_id != ct.TYPE_ANY && prop.type_id != ct.TYPE_NONE {
					prop.write_type_id = prop.type_id
				}
			}
		}
		for item in def_props {
			init_t := check_expr(c, cls_file, item.value)
			pt := ct.get_regular_type(&c.store, init_t) if item.is_readonly else widen_fresh_type(c, init_t)
			if len(cls_tparams) > 0 && _type_refs_any_type_param(c, pt, cls_tparams, 0) {
				emit_diag(c, cls_file, item.span, diag.DIAG_T_INVALID_TYPE_PARAM, "static_member_class_tparam")
			}
			if prop, ok := ct.object_find_prop(&c.store, ct.store_object(&c.store, ctor_obj_id), item.name); ok {
				prop.type_id = pt
			}
		}
		// TS2729: check synchronous static field initializers that read a later static field
		// declared below them (e.g. `static bar = A.foo + 1; static foo = 1;`).
		_check_static_field_init_order(c, cls_file, cls, sym.name)
		if len(cls_tparams) > 0 {
			for elem in cls.body.body {
				#partial switch el in elem {
				case ^ast.Static_Block:
					if el != nil {
						_check_static_block_class_tparams(c, cls_file, el, cls_tparams)
					}
				case ^ast.Method_Definition:
					if el != nil && (.Static in el.flags) && el.value != nil && el.value.body != nil {
						_check_static_member_body_class_tparams(c, cls_file, el.value.body, cls_tparams)
					}
				case ^ast.Property_Definition:
					if el != nil && (.Static in el.flags) && el.value != nil {
						_check_expr_class_tparams(c, cls_file, el.value, cls_tparams)
					}
				}
			}
		}
		// TS2411 / TS2413: validate static index signature compatibility on `ctor_obj_id`.
		_check_static_index_signature_compat(c, cls_file, ctor_obj_id, cls.span)
	}

	// Expose built-in `prototype: C` (or `C<any, ...>` for generic classes) on `ctor_obj_id`
	// when not overridden by an own explicit `static prototype` member.
	proto_atom := intern_str(c, "prototype")
	existing_proto, has_proto := ct.object_find_prop(&c.store, ct.store_object(&c.store, ctor_obj_id), proto_atom)
	if !has_proto || (.Inherited in existing_proto.flags) {
		proto_t := inst_type
		if len(all_cls_tparams) > 0 {
			any_stack: [8]ct.Type_Id = ---
			any_args, any_heap := _stack_or_heap_alloc(ct.Type_Id, any_stack[:], len(all_cls_tparams), c.heap_alloc)
			if len(any_args) == len(all_cls_tparams) {
				for i in 0 ..< len(any_args) {
					any_args[i] = ct.TYPE_ANY
				}
				proto_t, _ = ct.make_type_reference(&c.store, inst_type, any_args)
			}
			if any_heap {
				delete(any_args, c.heap_alloc)
			}
		}
		_set_or_add_ctor_prop(c, ctor_obj_id, ct.Prop_Info{
			name    = proto_atom,
			type_id = proto_t,
			flags   = {.Inherited},
		})
	}

	// If class is merged with a namespace, expose the namespace's exported values as static properties!
	if (sym.flags & binder.SYMBOL_MODULE_MASK) != {} && sym.exports != binder.SYMBOL_TABLE_ID_NONE {
		_populate_merged_namespace_exports(c, ctor_obj_id, sym.exports, true)
	}

	return final_ctor_t
}

// Populate exported value members of a namespace merged with a class or enum into `obj_id`,
// skipping already-populated class static members or enum members so they are never overwritten.
@(private = "file")
_populate_merged_namespace_exports :: proc(
	c: ^Checker,
	obj_id: ct.Type_Id,
	tbl_id: binder.Symbol_Table_Id,
	is_class: bool,
) {
	entries := binder.symbol_table_pool_entries(&c.pb.tables, tbl_id)
	for e in entries {
		if str.interner_str(&c.pb.interner, e.key) == "export=" {
			continue
		}
		if _, exists := ct.object_find_prop(&c.store, ct.store_object(&c.store, obj_id), e.key); exists {
			continue
		}
		raw_id := binder.get_canonical_symbol(c.pb, e.sym)
		if raw_sym := binder.get_symbol(c.pb, raw_id); raw_sym != nil {
			if binder.symbol_is_type_only_alias(raw_sym) {
				continue
			}
			if is_class && ((.Static in raw_sym.flags) || (raw_sym.flags & binder.SYMBOL_CLASS_MEMBER) != {}) {
				continue
			}
			if !is_class && (.Enum_Member in raw_sym.flags) {
				continue
			}
		}
		esym_id := raw_id
		if resolved, ok := _resolve_alias(c, esym_id); ok {
			esym_id = resolved
		}
		esym := binder.get_symbol(c.pb, esym_id)
		if esym == nil || (esym.flags & binder.SYMBOL_VALUE_MASK) == {} {
			continue
		}
		et := get_type_of_symbol(c, esym_id)
		is_mutable_var := ((esym.flags & binder.SYMBOL_VARIABLE_MASK) != {}) && (.Const_Variable not_in esym.flags) && (.Readonly not_in esym.flags)
		pflags: ct.Prop_Flags = {} if is_mutable_var else {.Readonly}
		_ = ct.object_add_prop(&c.store, obj_id, ct.Prop_Info{
			name    = e.key,
			type_id = et,
			symbol  = esym_id,
			flags   = pflags,
		})
	}
}

// TS2302 helpers: check whether a resolved type/signature references any enclosing class type parameter.
@(private = "file", require_results)
_type_refs_any_type_param :: proc(
	c: ^Checker,
	tid: ct.Type_Id,
	targets: []ct.Type_Id,
	depth: int,
	visited: ^_Type_Visit_Set = nil,
) -> bool {
	if tid < ct.TYPE_FIRST_DYNAMIC || depth >= 12 {
		return false
	}
	for t in targets {
		if tid == t {
			return true
		}
	}
	h := ct.store_header(&c.store, tid)
	if h == nil {
		return false
	}
	#partial switch h.kind {
	case .Intrinsic, .Literal, .Unique_Symbol, .Type_Parameter:
		return false
	}
	local_v: _Type_Visit_Set = ---
	v := visited
	if v == nil {
		local_v.len = 0
		v = &local_v
	}
	if !_type_visit_enter(v, tid) {
		return false
	}
	#partial switch h.kind {
	case .Union:
		if u := ct.store_union(&c.store, tid); u != nil {
			for m in u.types {
				if _type_refs_any_type_param(c, m, targets, depth + 1, v) {
					return true
				}
			}
		}
	case .Intersection:
		if inter := ct.store_intersection(&c.store, tid); inter != nil {
			for m in inter.types {
				if _type_refs_any_type_param(c, m, targets, depth + 1, v) {
					return true
				}
			}
		}
	case .Tuple:
		if tup := ct.store_tuple(&c.store, tid); tup != nil {
			for el in tup.elem_types {
				if _type_refs_any_type_param(c, el, targets, depth + 1, v) {
					return true
				}
			}
		}
	case .Index:
		if idx := ct.store_index_type(&c.store, tid); idx != nil {
			return _type_refs_any_type_param(c, idx.target, targets, depth + 1, v)
		}
	case .Indexed_Access:
		if ia := ct.store_indexed_access(&c.store, tid); ia != nil {
			return _type_refs_any_type_param(c, ia.object_type, targets, depth + 1, v) ||
				_type_refs_any_type_param(c, ia.index_type, targets, depth + 1, v)
		}
	case .Conditional:
		if cond := ct.store_conditional(&c.store, tid); cond != nil {
			return _type_refs_any_type_param(c, cond.check_type, targets, depth + 1, v) ||
				_type_refs_any_type_param(c, cond.extends_type, targets, depth + 1, v) ||
				_type_refs_any_type_param(c, cond.true_type, targets, depth + 1, v) ||
				_type_refs_any_type_param(c, cond.false_type, targets, depth + 1, v)
		}
	case .Mapped:
		if m := ct.store_mapped(&c.store, tid); m != nil {
			return _type_refs_any_type_param(c, m.constraint_type, targets, depth + 1, v) ||
				_type_refs_any_type_param(c, m.name_type, targets, depth + 1, v) ||
				_type_refs_any_type_param(c, m.template_type, targets, depth + 1, v)
		}
	case .Template_Literal:
		if tl := ct.store_template_literal(&c.store, tid); tl != nil {
			for sub in tl.types {
				if _type_refs_any_type_param(c, sub, targets, depth + 1, v) {
					return true
				}
			}
		}
	case .String_Mapping:
		if sm := ct.store_string_mapping(&c.store, tid); sm != nil {
			return _type_refs_any_type_param(c, sm.target, targets, depth + 1, v)
		}
	case .Substitution:
		if sub := ct.store_substitution(&c.store, tid); sub != nil {
			return _type_refs_any_type_param(c, sub.base_type, targets, depth + 1, v) ||
				_type_refs_any_type_param(c, sub.constraint, targets, depth + 1, v)
		}
	case .Object:
		obj := ct.store_object(&c.store, tid)
		if obj == nil {
			return false
		}
		if .Reference in h.object_flags {
			for a in ct.object_type_args(&c.store, obj) {
				if _type_refs_any_type_param(c, a, targets, depth + 1, v) {
					return true
				}
			}
			return false
		}
		if (.Class in h.object_flags) || (.Interface in h.object_flags) {
			return false
		}
		for sid in ct.object_call_sigs(&c.store, obj) {
			if _sig_refs_any_type_param(c, sid, targets, depth + 1, v) {
				return true
			}
		}
		for sid in ct.object_construct_sigs(&c.store, obj) {
			if _sig_refs_any_type_param(c, sid, targets, depth + 1, v) {
				return true
			}
		}
		for p in ct.object_props(&c.store, obj) {
			if _type_refs_any_type_param(c, p.type_id, targets, depth + 1, v) ||
				(p.write_type_id != ct.TYPE_NONE && _type_refs_any_type_param(c, p.write_type_id, targets, depth + 1, v)) {
				return true
			}
		}
		for ii in ct.object_index_infos(&c.store, obj) {
			if _type_refs_any_type_param(c, ii.key_type, targets, depth + 1, v) ||
				_type_refs_any_type_param(c, ii.value_type, targets, depth + 1, v) {
				return true
			}
		}
	}
	return false
}

@(private = "file", require_results)
_sig_refs_any_type_param :: proc(
	c: ^Checker,
	sig_id: ct.Sig_Id,
	targets: []ct.Type_Id,
	depth: int,
	visited: ^_Type_Visit_Set = nil,
) -> bool {
	if sig_id == ct.SIG_ID_NONE || depth >= 12 {
		return false
	}
	sig := ct.store_signature(&c.store, sig_id)
	if sig == nil {
		return false
	}
	for tp in sig.type_params {
		if tpd := ct.store_type_param(&c.store, tp); tpd != nil {
			if tpd.constraint != ct.TYPE_NONE && _type_refs_any_type_param(c, tpd.constraint, targets, depth + 1, visited) {
				return true
			}
			if tpd.default_type != ct.TYPE_NONE && _type_refs_any_type_param(c, tpd.default_type, targets, depth + 1, visited) {
				return true
			}
		}
	}
	if sig.this_param != ct.TYPE_NONE && _type_refs_any_type_param(c, sig.this_param, targets, depth + 1, visited) {
		return true
	}
	if sig.return_type != ct.TYPE_NONE && _type_refs_any_type_param(c, sig.return_type, targets, depth + 1, visited) {
		return true
	}
	if sig.predicate.type_id != ct.TYPE_NONE && _type_refs_any_type_param(c, sig.predicate.type_id, targets, depth + 1, visited) {
		return true
	}
	for p in sig.params {
		if _type_refs_any_type_param(c, p.type_id, targets, depth + 1, visited) {
			return true
		}
	}
	return false
}

@(private = "file")
_check_static_block_class_tparams :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	sb: ^ast.Static_Block,
	cls_tparams: []ct.Type_Id,
) {
	if sb == nil || len(cls_tparams) == 0 {
		return
	}
	for stmt in sb.body {
		_check_stmt_class_tparams(c, file_id, stmt, cls_tparams)
	}
}

@(private = "file")
_check_stmt_class_tparams :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	stmt: ast.Stmt,
	cls_tparams: []ct.Type_Id,
) {
	if stmt == nil {
		return
	}
	#partial switch s in stmt {
	case ^ast.Variable_Declaration:
		if s != nil {
			for &d in s.declarations {
				if d.type_annotation != nil {
					t := get_type_from_type_annotation(c, file_id, d.type_annotation)
					if _type_refs_any_type_param(c, t, cls_tparams, 0) {
						emit_diag(c, file_id, d.span, diag.DIAG_T_INVALID_TYPE_PARAM, "static_member_class_tparam")
					}
				}
			}
		}
	case ^ast.Block_Stmt:
		if s != nil {
			for sub in s.body {
				_check_stmt_class_tparams(c, file_id, sub, cls_tparams)
			}
		}
	case ^ast.If_Stmt:
		if s != nil {
			_check_stmt_class_tparams(c, file_id, s.consequent, cls_tparams)
			_check_stmt_class_tparams(c, file_id, s.alternate, cls_tparams)
		}
	}
}

// Build a deferred `InstanceType<TBase>` conditional (`TBase extends abstract new (...args: any[]) => infer R ? R : any`)
// so generic mixins preserve the concrete base class's instance members upon instantiation.
@(private = "file", require_results)
_make_mixin_instance_type :: proc(c: ^Checker, base_ctor_t: ct.Type_Id) -> ct.Type_Id {
	r_tp, tp_err := ct.make_type_param(&c.store, binder.SYMBOL_ID_NONE, intern_str(c, "R"))
	if tp_err != nil {
		return ct.TYPE_EMPTY_OBJECT
	}
	ext_obj, obj_err := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	if obj_err != nil {
		return ct.TYPE_EMPTY_OBJECT
	}
	rest_params := [1]ct.Param_Info{{
		name    = intern_str(c, "args"),
		type_id = make_array_type(c, ct.TYPE_ANY, false),
		is_rest = true,
	}}
	sig_id, _ := ct.store_add_signature(&c.store, ct.Signature{
		params      = rest_params[:],
		return_type = r_tp,
		has_rest    = true,
		is_abstract = true,
	})
	single_sig := [1]ct.Sig_Id{sig_id}
	_ = ct.object_freeze_members(&c.store, ext_obj, nil, nil, single_sig[:], nil, nil)

	inf_params := [1]ct.Type_Id{r_tp}
	cond_id, _ := ct.make_conditional_type(&c.store, ct.Conditional_Data{
		infer_params    = inf_params[:],
		decl            = binder.NODE_REF_NONE,
		check_type      = base_ctor_t,
		extends_type    = ext_obj,
		true_type       = r_tp,
		false_type      = ct.TYPE_EMPTY_OBJECT,
		is_distributive = true,
	})
	return eval_conditional_type(c, cond_id)
}

@(private = "file", require_results)
_class_member_prop_flags :: proc "contextless" (
	acc: ast.Ts_Accessibility,
	mflags: ast.Class_Member_Flags,
	key: ast.Property_Key,
) -> ct.Prop_Flags {
	pf: ct.Prop_Flags
	switch acc {
	case .Private:
		pf += {.Private}
	case .Protected:
		pf += {.Protected}
	case .Public:
		pf += {.Public}
	case .None:
		if _, is_priv := key.(^ast.Private_Ident); is_priv {
			pf += {.Private}
		} else {
			pf += {.Public}
		}
	}
	if .Optional in mflags {
		pf += {.Optional}
	}
	if .Readonly in mflags {
		pf += {.Readonly}
	}
	if .Static in mflags {
		pf += {.Static}
	}
	if .Abstract in mflags {
		pf += {.Abstract}
	}
	if .Override in mflags {
		pf += {.Override}
	}
	return pf
}

// =============================================================================
// Type Alias & Type Parameter Symbol Resolution
// =============================================================================

@(private = "package", require_results)
_find_type_alias_decl :: proc(
	c: ^Checker,
	sym: ^binder.Check_Symbol,
) -> (^ast.Ts_Type_Alias_Declaration, binder.File_Id) {
	if sym == nil {
		return nil, binder.FILE_ID_NONE
	}
	it := binder.symbol_decl_iter(c.pb, sym)
	for ref in binder.symbol_decl_next(&it) {
		f := binder.get_file(c.pb, ref.file)
		if f == nil || int(ref.node) >= len(f.nodes) {
			continue
		}
		if ta, ok := f.nodes[ref.node].(^ast.Ts_Type_Alias_Declaration); ok && ta != nil {
			return ta, ref.file
		}
	}
	return nil, binder.FILE_ID_NONE
}

@(private = "file", require_results)
_resolve_type_alias_body :: proc(c: ^Checker, sym: ^binder.Check_Symbol) -> ct.Type_Id {
	decl, file_id := _find_type_alias_decl(c, sym)
	if decl == nil {
		return ct.TYPE_ERROR
	}
	save_diags := c.diags
	if _should_suppress_diags_for_file(c, file_id) {
		c.diags = nil
	}
	defer c.diags = save_diags
	// Register type parameter shells first and defer resolving their constraints/defaults until
	// the alias body is cached (matching TypeScript's lazy `getConstraintOfTypeParameter`), so
	// mutually recursive generic alias constraints (e.g. `ComposeTransform<S extends ComposeTransformSource<any>>`
	// + `ComposeTransformSource<O> = ComposeSource<O> | ComposeTransform<any, O>`) do not trigger
	// false `T3157 circular_type`!
	if decl.type_parameters != nil {
		if _tp_decl_refs_resolving_alias(c, file_id, decl.type_parameters) {
			tp_stack: [8]ct.Type_Id = ---
			tps, tp_heap := _register_type_param_shells_buf(c, file_id, decl.type_parameters, tp_stack[:])
			if tp_heap {
				delete(tps, c.heap_alloc)
			}
			_, _ = append(&c.pending_deferred_types, Pending_Deferred_Type{
				type_id   = ct.TYPE_NONE,
				file_id   = file_id,
				node      = decl.type_parameters.id,
				kind      = .Object_Type_Param_Bounds,
				this_type = c.cur_this_type,
			})
		} else {
			tps := _resolve_type_param_list(c, file_id, decl.type_parameters)
			delete(tps, c.heap_alloc)
		}
	} else if decl.type_annotation != nil {
		inner_ann := decl.type_annotation
		for {
			if paren, is_p := inner_ann.(^ast.Ts_Parenthesized_Type); is_p && paren != nil {
				inner_ann = paren.type_annotation
				continue
			}
			break
		}
		if mapped_node, is_mapped := inner_ann.(^ast.Ts_Mapped_Type); is_mapped && mapped_node != nil {
			return _resolve_non_generic_mapped_alias(c, file_id, sym.id, mapped_node)
		}
	}
	t := get_type_from_type_node(c, file_id, decl.type_annotation)
	return t
}

@(private = "file", require_results)
_resolve_type_param_symbol :: proc(c: ^Checker, sym: ^binder.Check_Symbol) -> ct.Type_Id {
	if !binder.symbol_has_decls(sym) {
		id, _ := ct.make_type_param(&c.store, sym.id, sym.name)
		return id
	}
	ref := binder.symbol_first_decl(sym)
	f := binder.get_file(c.pb, ref.file)
	if f == nil || int(ref.node) >= len(f.nodes) {
		id, _ := ct.make_type_param(&c.store, sym.id, sym.name)
		return id
	}
	if tp, ok := f.nodes[ref.node].(^ast.Ts_Type_Parameter); ok && tp != nil {
		save_diags := c.diags
		if _should_suppress_diags_for_file(c, ref.file) {
			c.diags = nil
		}
		defer c.diags = save_diags
		id, _ := ct.make_type_param(&c.store, sym.id, sym.name, ct.TYPE_NONE, ct.TYPE_NONE, false, .Const in tp.flags)
		c.declared_types[sym.id] = id
		if tp.constraint != nil {
			con := get_type_from_type_node(c, ref.file, tp.constraint)
			if d := ct.store_type_param(&c.store, id); d != nil {
				d.constraint = con
			}
		}
		if tp.default_type != nil {
			def := get_type_from_type_node(c, ref.file, tp.default_type)
			if d := ct.store_type_param(&c.store, id); d != nil {
				d.default_type = def
			}
		}
		return id
	}
	id, _ := ct.make_type_param(&c.store, sym.id, sym.name)
	return id
}

// =============================================================================
// Enum Value & Declared Type Resolution (with Constant Folding)
// =============================================================================

@(private = "file", require_results)
_build_enum_value_type :: proc(c: ^Checker, sym: ^binder.Check_Symbol) -> ct.Type_Id {
	obj_id, err := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved}, sym.id, sym.name)
	if err != nil {
		return ct.TYPE_ERROR
	}
	_populate_enum_members(c, sym, obj_id)

	// If enum is merged with a namespace, cache early so namespace helpers referencing
	// `Color` as a type resolve cleanly, then expose exported namespace values on the enum object!
	if (sym.flags & binder.SYMBOL_MODULE_MASK) != {} && sym.exports != binder.SYMBOL_TABLE_ID_NONE {
		c.symbol_types[sym.id] = obj_id
		_populate_merged_namespace_exports(c, obj_id, sym.exports, false)
	}
	return obj_id
}

@(private = "file", require_results)
_build_enum_declared_type :: proc(c: ^Checker, sym: ^binder.Check_Symbol) -> ct.Type_Id {
	// Ensure value side (and member literal types) are computed first!
	val_obj := get_type_of_symbol(c, sym.id)
	obj := ct.store_object(&c.store, val_obj)
	obj_props := ct.object_props(&c.store, obj)
	if obj == nil || len(obj_props) == 0 {
		return ct.TYPE_NUMBER
	}
	has_merged_ns := (sym.flags & binder.SYMBOL_MODULE_MASK) != {}
	members, _ := make([]ct.Type_Id, len(obj_props), c.heap_alloc)
	defer delete(members, c.heap_alloc)
	count := 0
	for p in obj_props {
		if has_merged_ns {
			psym := binder.get_symbol(c.pb, p.symbol)
			if psym == nil || (.Enum_Member not_in psym.flags) {
				continue
			}
		}
		members[count] = p.type_id
		count += 1
	}
	if count == 0 {
		return ct.TYPE_NUMBER
	}
	u, _ := ct.make_union(&c.store, members[:count])
	return u
}

@(private = "file", require_results)
_resolve_enum_member_type :: proc(c: ^Checker, sym: ^binder.Check_Symbol) -> ct.Type_Id {
	if sym.parent != binder.SYMBOL_ID_NONE {
		_ = get_type_of_symbol(c, sym.parent)
		if cached := c.symbol_types[sym.id]; cached != ct.TYPE_NONE {
			return cached
		}
	}
	return ct.TYPE_NUMBER
}

@(private = "file")
_populate_enum_members :: proc(c: ^Checker, sym: ^binder.Check_Symbol, obj_id: ct.Type_Id) {
	_register_symbol_display_name(c, sym.id)
	next_num: f64 = 0
	has_next_num := true
	has_numeric_member := false
	is_const_enum := .Const_Enum in sym.flags
	seen_missing_first_init := false
	eval_nums, _ := make(map[str.Atom]f64, 8, c.heap_alloc)
	defer delete(eval_nums)
	eval_strs, _ := make(map[str.Atom]string, 4, c.heap_alloc)
	defer delete(eval_strs)

	mb_mark := member_builder_push(c)
	defer member_builder_pop(c, mb_mark)

	it := binder.symbol_decl_iter(c.pb, sym)
	for ref in binder.symbol_decl_next(&it) {
		f := binder.get_file(c.pb, ref.file)
		if f == nil || int(ref.node) >= len(f.nodes) {
			continue
		}
		ed, ok := f.nodes[ref.node].(^ast.Ts_Enum_Declaration)
		if !ok || ed == nil || ed.body == nil {
			continue
		}
		if ed.is_const {
			is_const_enum = true
		}
		// Each merged enum block starts its auto-increment sequence at 0,
		// and at most ONE declaration may omit an initializer on its first member (TS2432).
		next_num = 0
		has_next_num = true
		for m, m_idx in ed.body.members {
			if m == nil {
				continue
			}
			if m_idx == 0 && m.initializer == nil {
				if seen_missing_first_init {
					emit_diag(c, ref.file, m.span, diag.DIAG_T_INVALID_ENUM, "enum_merge_missing_initializer")
				} else {
					seen_missing_first_init = true
				}
			}
			m_atom := _enum_member_name_atom(c, m.name)
			if m_atom == str.ATOM_NONE {
				continue
			}
			m_sym := _node_symbol(c, ref.file, m.id)
			if m_sym != binder.SYMBOL_ID_NONE {
				_ = ct.store_register_symbol_name(&c.store, m_sym, m_atom)
			}

			member_t: ct.Type_Id
			if m.initializer == nil {
				if has_next_num {
					base_lit, _ := ct.make_number_literal(&c.store, next_num)
					member_t, _ = ct.make_enum_literal(&c.store, m_sym, base_lit, sym.id)
					eval_nums[m_atom] = next_num
					next_num += 1
					has_numeric_member = true
				} else {
					emit_diag(c, ref.file, m.span, diag.DIAG_T_ENUM_MEMBER_INITIALIZER, "enum_member_needs_initializer")
					member_t = ct.TYPE_NUMBER
				}
			} else {
				if num_v, is_num := _eval_const_enum_num(c, m.initializer, &eval_nums); is_num {
					if is_const_enum && (math.is_nan(num_v) || math.is_inf(num_v, 0)) {
						emit_diag(c, ref.file, m.span, diag.DIAG_T_INVALID_ENUM, "const_enum_non_finite")
					}
					base_lit, _ := ct.make_number_literal(&c.store, num_v)
					member_t, _ = ct.make_enum_literal(&c.store, m_sym, base_lit, sym.id)
					eval_nums[m_atom] = num_v
					next_num = num_v + 1
					has_next_num = true
					has_numeric_member = true
				} else if str_v, is_str := _eval_const_enum_str(c, m.initializer, &eval_strs); is_str {
					s_atom := intern_str(c, str_v)
					base_lit, _ := ct.make_string_literal(&c.store, s_atom, str_v)
					member_t, _ = ct.make_enum_literal(&c.store, m_sym, base_lit, sym.id)
					eval_strs[m_atom] = str_v
					has_next_num = false
				} else {
					// Computed enum initializer: check expression (resolving sibling enum members & shadowed Infinity/NaN).
					expr_t := _check_enum_member_init_expr(c, ref.file, sym, m.initializer, mb_mark)
					member_t = widen_fresh_type(c, expr_t)
					if is_const_enum {
						if _is_non_finite_const_enum_expr(c, ref.file, m.initializer) {
							emit_diag(c, ref.file, m.span, diag.DIAG_T_INVALID_ENUM, "const_enum_non_finite")
						} else if expr_t != ct.TYPE_ERROR && ct.store_kind(&c.store, expr_t) != .Literal {
							emit_diag(c, ref.file, m.span, diag.DIAG_T_INVALID_ENUM, "const_enum_not_constant")
						}
					} else if expr_t != ct.TYPE_ANY && expr_t != ct.TYPE_ERROR && expr_t != ct.TYPE_NEVER {
						// TS18033: computed enum member values must be assignable to `number` (unless pure string literal).
						ef := ct.store_flags(&c.store, expr_t)
						if (.String_Literal not_in ef) && !is_type_assignable_to(c, expr_t, ct.TYPE_NUMBER) {
							emit_assign_error(c, ref.file, m.span, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, expr_t, ct.TYPE_NUMBER, "enum_computed_not_number")
						}
					}
					if (ct.store_flags(&c.store, member_t) & ct.TYPE_FLAGS_NUMBER_LIKE) != {} {
						has_numeric_member = true
					}
					has_next_num = false
				}
			}

			if m_sym != binder.SYMBOL_ID_NONE && int(m_sym) < len(c.symbol_types) {
				c.symbol_types[m_sym] = member_t
				c.declared_types[m_sym] = member_t
			}
			member_builder_add_prop(c, mb_mark, ct.Prop_Info{
				name    = m_atom,
				type_id = member_t,
				symbol  = m_sym,
				decl    = binder.Node_Ref{file = ref.file, node = m.id},
				flags   = {.Readonly},
			})
		}
	}

	// Non-const enums with at least one numeric member support reverse mapping (`Enum[Enum.A]: string`).
	if !is_const_enum && has_numeric_member {
		member_builder_add_index_info(c, mb_mark, ct.Index_Info{
			key_type   = ct.TYPE_NUMBER,
			value_type = ct.TYPE_STRING,
		})
	}

	member_builder_freeze(c, obj_id, mb_mark)

	// Stamp total member count onto every enum member literal so the type printer can collapse
	// complete enum unions back to the enum's name (e.g. `Color`, `Color | undefined`).
	if obj := ct.store_object(&c.store, obj_id); obj != nil {
		e_props := ct.object_props(&c.store, obj)
		if len(e_props) > 0 {
			total_members := u16(min(len(e_props), int(max(u16))))
			for p in e_props {
				if .Enum_Literal in ct.store_flags(&c.store, p.type_id) {
					if lit := ct.store_literal(&c.store, p.type_id); lit != nil && lit.enum_parent == sym.id {
						lit.enum_member_count = total_members
					}
				}
			}
		}
	}
}

@(private = "file", require_results)
_enum_member_name_atom :: proc(c: ^Checker, name: ast.Ts_Enum_Member_Name) -> str.Atom {
	switch n in name {
	case ^ast.Ident_Name:
		if n != nil {
			return intern_str(c, n.name)
		}
	case ^ast.String_Literal:
		if n != nil {
			return intern_str(c, string(n.value))
		}
	case ^ast.Template_Literal:
		if n != nil && len(n.quasis) > 0 {
			return intern_str(c, string(n.quasis[0].cooked))
		}
	}
	return str.ATOM_NONE
}

@(private = "file", require_results)
_eval_const_enum_str :: proc(c: ^Checker, expr: ast.Expr, env: ^map[str.Atom]string) -> (string, bool) {
	inner := ast.expr_without_parens(expr)
	#partial switch e in inner {
	case ^ast.String_Literal:
		if e != nil {
			return string(e.value), true
		}
	case ^ast.Template_Literal:
		if e != nil && len(e.expressions) == 0 && len(e.quasis) > 0 {
			return string(e.quasis[0].cooked), true
		}
	case ^ast.Ident_Ref:
		if e != nil && env != nil {
			atom := intern_str(c, e.name)
			if v, ok := env^[atom]; ok {
				return v, true
			}
		}
	case ^ast.Binary_Expr:
		if e != nil && e.op == .Addition {
			lv, lok := _eval_const_enum_str(c, e.left, env)
			rv, rok := _eval_const_enum_str(c, e.right, env)
			if lok && rok {
				joined, jerr := strings.concatenate({lv, rv}, c.heap_alloc)
				if jerr == nil {
					defer delete(joined, c.heap_alloc)
					atom := intern_str(c, joined)
					return atom_str(c, atom), true
				}
			}
		}
	}
	return "", false
}

@(private = "file", require_results)
_is_non_finite_const_enum_expr :: proc(c: ^Checker, file_id: binder.File_Id, expr: ast.Expr) -> bool {
	inner := ast.expr_without_parens(expr)
	#partial switch e in inner {
	case ^ast.Ident_Ref:
		if e != nil && (e.name == "NaN" || e.name == "Infinity") {
			// Ensure `NaN`/`Infinity` is not locally shadowed.
			if atom, ok := lookup_pb_atom(c, e.name); ok {
				sym := binder.resolve_name(c.pb, file_id, e.id, atom, binder.SYMBOL_VALUE_MASK | {.Alias})
				if sym == binder.SYMBOL_ID_NONE || _is_global_symbol(c, sym) {
					return true
				}
			}
		}
	case ^ast.Unary_Expr:
		if e != nil && (e.op == .Unary_Negation || e.op == .Unary_Plus) {
			return _is_non_finite_const_enum_expr(c, file_id, e.argument)
		}
	}
	return false
}

@(private = "file", require_results)
_is_global_symbol :: proc(c: ^Checker, sym_id: binder.Symbol_Id) -> bool {
	sym := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, sym_id))
	if sym == nil {
		return false
	}
	return sym.parent == binder.SYMBOL_ID_NONE && (.Ambient in sym.flags)
}

@(private = "file", require_results)
_eval_const_enum_num :: proc(c: ^Checker, expr: ast.Expr, env: ^map[str.Atom]f64) -> (f64, bool) {
	inner := ast.expr_without_parens(expr)
	#partial switch e in inner {
	case ^ast.Numeric_Literal:
		if e != nil {
			return e.value, true
		}
	case ^ast.Ident_Ref:
		if e != nil {
			atom := intern_str(c, e.name)
			if v, ok := env^[atom]; ok {
				return v, true
			}
		}
	case ^ast.Unary_Expr:
		if e != nil {
			v, ok := _eval_const_enum_num(c, e.argument, env)
			if !ok {
				return 0, false
			}
			#partial switch e.op {
			case .Unary_Plus:
				return v, true
			case .Unary_Negation:
				return -v, true
			case .Bitwise_Not:
				return f64(~i32(v)), true
			}
		}
	case ^ast.Binary_Expr:
		if e != nil {
			lv, lok := _eval_const_enum_num(c, e.left, env)
			rv, rok := _eval_const_enum_num(c, e.right, env)
			if !lok || !rok {
				return 0, false
			}
			#partial switch e.op {
			case .Addition:
				return lv + rv, true
			case .Subtraction:
				return lv - rv, true
			case .Multiplication:
				return lv * rv, true
			case .Division:
				return lv / rv, true
			case .Remainder:
				return math.mod(lv, rv), true
			case .Exponential:
				return math.pow(lv, rv), true
			case .Shift_Left:
				return f64(i32(lv) << u32(i32(rv) & 0x1F)), true
			case .Shift_Right:
				return f64(i32(lv) >> u32(i32(rv) & 0x1F)), true
			case .Shift_Right_Zero_Fill:
				return f64(u32(i32(lv)) >> u32(i32(rv) & 0x1F)), true
			case .Bitwise_Or:
				return f64(i32(lv) | i32(rv)), true
			case .Bitwise_Xor:
				return f64(i32(lv) ~ i32(rv)), true
			case .Bitwise_And:
				return f64(i32(lv) & i32(rv)), true
			}
		}
	}
	return 0, false
}

// =============================================================================
// Namespace / External Module Value Object
// =============================================================================

@(private = "file", require_results)
_build_namespace_value_type :: proc(c: ^Checker, sym: ^binder.Check_Symbol) -> ct.Type_Id {
	// R4: Shorthand ambient module (`declare module "x";` with no body) has module namespace type `any`.
	if _is_pure_shorthand_ambient_module(c, sym) {
		c.symbol_types[sym.id] = ct.TYPE_ANY
		return ct.TYPE_ANY
	}

	obj_id, err := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved}, sym.id, sym.name)
	if err != nil {
		return ct.TYPE_ERROR
	}
	// Cache early to avoid cycles on circular module imports!
	c.symbol_types[sym.id] = obj_id

	is_es_module := false
	if binder.symbol_has_decls(sym) {
		ref := binder.symbol_first_decl(sym)
		if f := binder.get_file(c.pb, ref.file); f != nil && f.module_symbol == sym.id {
			is_es_module = true
		}
	}

	if sym.exports != binder.SYMBOL_TABLE_ID_NONE {
		_populate_exports_into_object(c, obj_id, sym.exports, is_es_module)
	}

	// Include `export * from "..."` exports for unlinked external file module symbols
	// (when `c.pb.linked` is true, Pass 5 has already materialized all unambiguous star exports
	// into `sym.exports` while excluding ambiguous exports and preserving type-only aliases).
	if !c.pb.linked && is_es_module {
		ref := binder.symbol_first_decl(sym)
		visited_files: [dynamic; 32]binder.File_Id
		_populate_star_exports_into_object(c, obj_id, ref.file, &visited_files)
	}
	return obj_id
}

@(private = "file")
_populate_exports_into_object :: proc(c: ^Checker, obj_id: ct.Type_Id, tbl_id: binder.Symbol_Table_Id, is_es_module: bool = false) {
	entries := binder.symbol_table_pool_entries(&c.pb.tables, tbl_id)
	for e in entries {
		// Never expose synthetic CJS `"export="` symbol as a namespace property on `import * as X`.
		if str.interner_str(&c.pb.interner, e.key) == "export=" {
			continue
		}
		esym_id := binder.get_canonical_symbol(c.pb, e.sym)
		if raw_sym := binder.get_symbol(c.pb, esym_id); raw_sym != nil && binder.symbol_is_type_only_alias(raw_sym) {
			continue
		}
		if resolved, ok := _resolve_alias(c, esym_id); ok {
			esym_id = resolved
		}
		esym := binder.get_symbol(c.pb, esym_id)
		if esym == nil {
			continue
		}
		if (esym.flags & binder.SYMBOL_VALUE_MASK) == {} {
			continue
		}
		et := get_type_of_symbol(c, esym_id)
		// ES module namespace objects are always readonly; inside TS `namespace` declarations,
		// `export var` / `export let` members are writable while `export const` / `readonly` stay readonly.
		is_mutable_var := !is_es_module && ((esym.flags & binder.SYMBOL_VARIABLE_MASK) != {}) && (.Const_Variable not_in esym.flags) && (.Readonly not_in esym.flags)
		pflags: ct.Prop_Flags = {} if is_mutable_var else {.Readonly}
		_ = ct.object_add_prop(&c.store, obj_id, ct.Prop_Info{
			name    = e.key,
			type_id = et,
			symbol  = esym_id,
			flags   = pflags,
		})
	}
}

@(private = "file")
_populate_star_exports_into_object :: proc(
	c: ^Checker,
	obj_id: ct.Type_Id,
	file_id: binder.File_Id,
	visited: ^[dynamic; 32]binder.File_Id,
) {
	for v in visited {
		if v == file_id {
			return
		}
	}
	if len(visited) >= cap(visited) {
		return
	}
	append(visited, file_id)

	f := binder.get_file(c.pb, file_id)
	if f == nil {
		return
	}
	for se in f.star_exports {
		if se.owner_sym != binder.SYMBOL_ID_NONE || se.is_type_only {
			continue
		}
		target_fid, ok := binder.program_binder_get_module_edge(c.pb, file_id, se.specifier)
		if !ok {
			continue
		}
		tf := binder.get_file(c.pb, target_fid)
		if tf == nil || tf.module_symbol == binder.SYMBOL_ID_NONE {
			continue
		}
		msym := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, tf.module_symbol))
		if msym != nil && msym.exports != binder.SYMBOL_TABLE_ID_NONE {
			entries := binder.symbol_table_pool_entries(&c.pb.tables, msym.exports)
			for e in entries {
				if e.key == str.ATOM_DEFAULT {
					continue
				}
				if _, exists := ct.object_find_prop(&c.store, ct.store_object(&c.store, obj_id), e.key); exists {
					continue
				}
				esym_id := binder.get_canonical_symbol(c.pb, e.sym)
				if raw_sym := binder.get_symbol(c.pb, esym_id); raw_sym != nil && binder.symbol_is_type_only_alias(raw_sym) {
					continue
				}
				if resolved, rok := _resolve_alias(c, esym_id); rok {
					esym_id = resolved
				}
				esym := binder.get_symbol(c.pb, esym_id)
				if esym == nil || (esym.flags & binder.SYMBOL_VALUE_MASK) == {} {
					continue
				}
				et := get_type_of_symbol(c, esym_id)
				_ = ct.object_add_prop(&c.store, obj_id, ct.Prop_Info{
					name    = e.key,
					type_id = et,
					symbol  = esym_id,
					flags   = {.Readonly},
				})
			}
		}
		_populate_star_exports_into_object(c, obj_id, target_fid, visited)
	}
}

// =============================================================================
// Well-Known Types (Array, Promise, Apparent Types, Property Lookup)
// =============================================================================

@(require_results)
make_array_type :: proc(c: ^Checker, elem: ct.Type_Id, is_readonly: bool) -> ct.Type_Id {
	_ensure_globals_cached(c)
	target_sym := c.global_readonly_array_sym if is_readonly else c.global_array_sym
	target_type := ct.TYPE_NONE
	if target_sym != binder.SYMBOL_ID_NONE {
		target_type = get_declared_type_of_symbol(c, target_sym)
	} else {
		// Synthetic fallback for `noLib` mode so `T[]` / `readonly T[]` still work cleanly!
		target_type = _get_or_create_fallback_array_target(c, is_readonly)
	}
	args := [1]ct.Type_Id{elem}
	ref, _ := ct.make_type_reference(&c.store, target_type, args[:])
	return ref
}

@(private = "package", require_results)
_get_or_create_fallback_array_target :: proc(c: ^Checker, is_readonly: bool) -> ct.Type_Id {
	if is_readonly && c.fallback_readonly_array_target != ct.TYPE_NONE {
		return c.fallback_readonly_array_target
	}
	if !is_readonly && c.fallback_array_target != ct.TYPE_NONE {
		return c.fallback_array_target
	}
	name := c.atom_readonly_array if is_readonly else c.atom_array
	tp, _ := ct.make_type_param(&c.store, binder.SYMBOL_ID_NONE, intern_str(c, "T"))
	obj_id, _ := ct.make_object_type(&c.store, {.Interface, .Is_Generic_Object_Type, .Members_Resolved, .Base_Types_Resolved}, binder.SYMBOL_ID_NONE, name)
	tps := [1]ct.Type_Id{tp}
	_ = ct.object_set_type_params(&c.store, obj_id, tps[:])
	props := [1]ct.Prop_Info{{
		name    = c.atom_length,
		type_id = ct.TYPE_NUMBER,
		flags   = {.Readonly} if is_readonly else {},
	}}
	idxs := [1]ct.Index_Info{{
		key_type    = ct.TYPE_NUMBER,
		value_type  = tp,
		is_readonly = is_readonly,
	}}
	_ = ct.object_freeze_members(&c.store, obj_id, props[:], nil, nil, idxs[:], nil)
	if is_readonly {
		c.fallback_readonly_array_target = obj_id
	} else {
		c.fallback_array_target = obj_id
	}
	return obj_id
}

@(require_results)
get_array_element_type :: proc(c: ^Checker, type_id: ct.Type_Id) -> (elem: ct.Type_Id, is_readonly: bool, ok: bool) {
	h := ct.store_header(&c.store, type_id)
	if h == nil || h.kind != .Object || (.Reference not_in h.object_flags) {
		return ct.TYPE_NONE, false, false
	}
	obj := ct.store_object(&c.store, type_id)
	targs := ct.object_type_args(&c.store, obj)
	if obj == nil || len(targs) != 1 {
		return ct.TYPE_NONE, false, false
	}
	_ensure_globals_cached(c)
	if (c.global_array_sym != binder.SYMBOL_ID_NONE && h.symbol == c.global_array_sym) ||
		(c.fallback_array_target != ct.TYPE_NONE && obj.target == c.fallback_array_target) {
		return targs[0], false, true
	}
	if (c.global_readonly_array_sym != binder.SYMBOL_ID_NONE && h.symbol == c.global_readonly_array_sym) ||
		(c.fallback_readonly_array_target != ct.TYPE_NONE && obj.target == c.fallback_readonly_array_target) {
		return targs[0], true, true
	}
	return ct.TYPE_NONE, false, false
}

@(require_results)
make_promise_type :: proc(c: ^Checker, inner: ct.Type_Id) -> ct.Type_Id {
	_ensure_globals_cached(c)
	if c.global_promise_sym == binder.SYMBOL_ID_NONE {
		return inner
	}
	target := get_declared_type_of_symbol(c, c.global_promise_sym)
	args := [1]ct.Type_Id{inner}
	ref, _ := ct.make_type_reference(&c.store, target, args[:])
	return ref
}

// Unwrap `Promise<T>` / `PromiseLike<T>` recursively (for `await` and `async` return checks).
@(require_results)
unwrap_awaited_type :: proc(c: ^Checker, type_id: ct.Type_Id, depth: int = 0) -> ct.Type_Id {
	if type_id == ct.TYPE_NONE || type_id == ct.TYPE_ANY || type_id == ct.TYPE_ERROR || depth >= 16 {
		return type_id
	}
	h := ct.store_header(&c.store, type_id)
	if h == nil {
		return type_id
	}
	if h.kind == .Union {
		u := ct.store_union(&c.store, type_id)
		if u == nil || len(u.types) == 0 {
			return type_id
		}
		parts_stack: [16]ct.Type_Id = ---
		parts, parts_heap := _stack_or_heap_copy(u.types, parts_stack[:], c.heap_alloc)
		defer if parts_heap {
			delete(parts, c.heap_alloc)
		}
		for m, i in parts {
			parts[i] = unwrap_awaited_type(c, m, depth + 1)
		}
		res, _ := ct.make_union(&c.store, parts)
		return res
	}
	if h.kind == .Object || h.kind == .Intersection {
		_ensure_globals_cached(c)
		if h.kind == .Object {
			obj := ct.store_object(&c.store, type_id)
			obj_targs := ct.object_type_args(&c.store, obj)
			if obj != nil && (.Reference in h.object_flags) && len(obj_targs) == 1 {
				if (c.global_promise_sym != binder.SYMBOL_ID_NONE && h.symbol == c.global_promise_sym) ||
					(c.global_promise_like_sym != binder.SYMBOL_ID_NONE && h.symbol == c.global_promise_like_sym) {
					return unwrap_awaited_type(c, obj_targs[0], depth + 1)
				}
			}
		}
		// Structural thenable fallback: `{ then(onfulfilled: (value: V) => any): any }`
		// (also covers `interface Sub<V> extends Promise<V>` and `Promise<V> & Extra`, where
		// `then` and its callback parameter are lazy instantiated anonymous objects).
		if prop, ok := get_property_of_type(c, type_id, c.atom_then); ok {
			if ct.store_kind(&c.store, prop.type_id) == .Object {
				ensure_object_members_resolved(c, prop.type_id)
			}
			if then_obj := ct.store_object(&c.store, prop.type_id); then_obj != nil {
				then_calls := ct.object_call_sigs(&c.store, then_obj)
				if len(then_calls) > 0 {
					if sig := ct.store_signature(&c.store, then_calls[0]); sig != nil && len(sig.params) > 0 {
						cb_t, _ := ct.get_non_nullable_type(&c.store, sig.params[0].type_id)
						if ct.store_kind(&c.store, cb_t) == .Object {
							ensure_object_members_resolved(c, cb_t)
						}
						if cb_obj := ct.store_object(&c.store, cb_t); cb_obj != nil {
							cb_calls := ct.object_call_sigs(&c.store, cb_obj)
							if len(cb_calls) > 0 {
								if cb_sig := ct.store_signature(&c.store, cb_calls[0]); cb_sig != nil && len(cb_sig.params) > 0 {
									return unwrap_awaited_type(c, cb_sig.params[0].type_id, depth + 1)
								}
							}
						}
					}
				}
			}
		}
	}
	return type_id
}

// Resolve the apparent base constraint of a deferred `.Conditional` type for property/index
// lookup, following TS/tsgo's `getApparentType` / `getConstraintOfConditionalType` rules.
@(private = "package", require_results)
_get_conditional_apparent_constraint :: proc(c: ^Checker, type_id: ct.Type_Id) -> ct.Type_Id {
	if type_id == ct.TYPE_NONE || c.eval_depth >= MAX_EVAL_DEPTH {
		return ct.TYPE_NONE
	}
	c.eval_depth += 1
	defer c.eval_depth -= 1

	bc := get_conditional_base_constraint(c, type_id)
	if bc != ct.TYPE_NONE && bc != type_id && bc != ct.TYPE_UNKNOWN && bc != ct.TYPE_NEVER && bc != ct.TYPE_ERROR && bc != ct.TYPE_ANY {
		return bc
	}

	// When the memoized base constraint collapsed to `any` (e.g. `InstanceType<T>` /
	// `ReturnType<F>` whose false branch is `any`, or `T extends X ? Obj : any`),
	// try distributive constraint substitution first and then 1-step `any`-branch elision,
	// caching any concrete result in `c.cond_base_constraint_memo` so repeated lookups are O(1).
	if bc == ct.TYPE_ANY {
		if cd := ct.store_conditional(&c.store, type_id); cd != nil {
			resolved := ct.TYPE_NONE
			if cd.is_distributive && len(cd.infer_params) > 0 {
				dist_c := get_constraint_of_distributive_conditional_type(c, type_id)
				if dist_c != ct.TYPE_NONE && dist_c != type_id && dist_c != ct.TYPE_UNKNOWN && dist_c != ct.TYPE_NEVER && dist_c != ct.TYPE_ERROR && dist_c != ct.TYPE_ANY {
					resolved = dist_c
				}
			}
			if resolved == ct.TYPE_NONE {
				f_t := get_conditional_false_type(c, type_id)
				t_t := get_conditional_true_type(c, type_id)
				if f_t == ct.TYPE_ANY && t_t != ct.TYPE_ANY && t_t != ct.TYPE_NONE && t_t != ct.TYPE_UNKNOWN && t_t != ct.TYPE_NEVER && t_t != ct.TYPE_ERROR && t_t != type_id {
					resolved = t_t
				} else if t_t == ct.TYPE_ANY && f_t != ct.TYPE_ANY && f_t != ct.TYPE_NONE && f_t != ct.TYPE_UNKNOWN && f_t != ct.TYPE_NEVER && f_t != ct.TYPE_ERROR && f_t != type_id {
					resolved = f_t
				}
			}
			if resolved != ct.TYPE_NONE {
				return resolved
			}
		}
	}
	return ct.TYPE_NONE
}

// Map primitive / type-parameter / conditional / tuple types to their apparent Object types for property lookup.
@(require_results)
get_apparent_type :: proc(c: ^Checker, type_id: ct.Type_Id, depth: int = 0) -> ct.Type_Id {
	if depth >= 16 {
		return type_id
	}
	h := ct.store_header(&c.store, type_id)
	if h == nil {
		return type_id
	}
	_ensure_globals_cached(c)

	if h.kind == .Type_Parameter {
		if con := get_type_param_constraint(c, type_id); con != ct.TYPE_NONE {
			return get_apparent_type(c, con, depth + 1)
		}
		return ct.TYPE_EMPTY_OBJECT
	}
	if h.kind == .Mapped {
		return resolve_mapped_type(c, type_id)
	}
	if h.kind == .Conditional {
		if bc := _get_conditional_apparent_constraint(c, type_id); bc != ct.TYPE_NONE && bc != type_id {
			return get_apparent_type(c, bc, depth + 1)
		}
		return type_id
	}
	if h.kind == .Substitution {
		if sub := ct.store_substitution(&c.store, type_id); sub != nil {
			return get_apparent_type(c, sub.base_type, depth + 1)
		}
	}

	f := h.flags
	if (f & ct.TYPE_FLAGS_STRING_LIKE) != {} && c.global_string_sym != binder.SYMBOL_ID_NONE {
		return get_declared_type_of_symbol(c, c.global_string_sym)
	}
	if (f & ct.TYPE_FLAGS_NUMBER_LIKE) != {} && c.global_number_sym != binder.SYMBOL_ID_NONE {
		return get_declared_type_of_symbol(c, c.global_number_sym)
	}
	if (f & ct.TYPE_FLAGS_BOOLEAN_LIKE) != {} && c.global_boolean_sym != binder.SYMBOL_ID_NONE {
		return get_declared_type_of_symbol(c, c.global_boolean_sym)
	}
	if (f & ct.TYPE_FLAGS_ES_SYMBOL_LIKE) != {} && c.global_symbol_sym != binder.SYMBOL_ID_NONE {
		return get_declared_type_of_symbol(c, c.global_symbol_sym)
	}
	if (f & ct.TYPE_FLAGS_BIGINT_LIKE) != {} && c.global_bigint_sym != binder.SYMBOL_ID_NONE {
		return get_declared_type_of_symbol(c, c.global_bigint_sym)
	}
	return type_id
}

// Lazily instantiate and cache a SINGLE property of a generic `Type_Reference` (e.g. `Array<T>.length`,
// `Promise<T>.then`, `Map<K, V>.get`) without eagerly materializing all 50+ sibling methods!
@(require_results)
get_instantiated_property_of_ref :: proc(
	c: ^Checker,
	ref_id: ct.Type_Id,
	prop_name: str.Atom,
) -> (ct.Prop_Info, bool) {
	if c == nil || ref_id == ct.TYPE_NONE || prop_name == str.ATOM_NONE {
		return {}, false
	}
	h := ct.store_header(&c.store, ref_id)
	if h == nil || h.kind != .Object || (.Reference not_in h.object_flags) {
		return {}, false
	}
	obj := ct.store_object(&c.store, ref_id)
	if obj == nil {
		return {}, false
	}

	// Fast O(1) hit if this property was already lazily materialized on `ref_id`.
	if cached, hit := ct.object_find_prop(&c.store, obj, prop_name); hit {
		return cached^, true
	}
	if .Members_Resolved in h.object_flags {
		return {}, false
	}

	target := obj.target
	if target == ct.TYPE_NONE {
		return {}, false
	}
	ensure_object_members_resolved(c, target)
	tobj := ct.store_object(&c.store, target)
	if tobj == nil {
		return {}, false
	}
	raw_ptr, found := ct.object_find_prop(&c.store, tobj, prop_name)
	if !found {
		return {}, false
	}
	raw_prop := raw_ptr^

	hits_before := c.instantiation_limit_hits
	mapper := _get_or_create_ref_mapper(c, ref_id, target)
	inst_prop := raw_prop
	if mapper != ct.MAPPER_ID_NONE {
		inst_prop.type_id = _rebind_instantiated_callable_tparams(c, instantiate_type(c, raw_prop.type_id, mapper), mapper)
		if raw_prop.write_type_id != ct.TYPE_NONE {
			inst_prop.write_type_id = instantiate_type(c, raw_prop.write_type_id, mapper)
		}
	}
	if _can_cache_symbol_result(c, hits_before, inst_prop.type_id) &&
		(inst_prop.write_type_id == ct.TYPE_NONE || _can_cache_symbol_result(c, hits_before, inst_prop.write_type_id)) {
		_ = ct.object_add_prop(&c.store, ref_id, inst_prop)
	}
	return inst_prop, true
}

@(private = "package", require_results)
_get_or_create_ref_mapper :: proc(c: ^Checker, ref_id, target: ct.Type_Id) -> ct.Mapper_Id {
	obj := ct.store_object(&c.store, ref_id)
	if obj == nil {
		return ct.MAPPER_ID_NONE
	}
	if obj.mapper != ct.MAPPER_ID_NONE {
		return obj.mapper
	}
	tobj := ct.store_object(&c.store, target)
	if tobj == nil {
		return ct.MAPPER_ID_NONE
	}

	this_tps: [dynamic; 32]ct.Type_Id = ---
	this_tps_len := 0
	if _object_has_polymorphic_this(c, target) {
		this_tps = {}
		_collect_hierarchy_this_types_wide(c, target, &this_tps)
		this_tps_len = len(this_tps)
	}
	// Re-fetch `obj` and `tobj` because `_object_mentions_hierarchy_this` may have resolved
	// `target`'s members and grown `c.store.objects`!
	obj = ct.store_object(&c.store, ref_id)
	tobj = ct.store_object(&c.store, target)
	if obj == nil || tobj == nil {
		return ct.MAPPER_ID_NONE
	}
	if obj.mapper != ct.MAPPER_ID_NONE {
		return obj.mapper
	}

	t_tparams := ct.object_type_params(&c.store, tobj)
	o_targs := ct.object_type_args(&c.store, obj)
	n_tp := min(len(t_tparams), len(o_targs))
	total := n_tp + this_tps_len
	if total == 0 {
		return ct.MAPPER_ID_NONE
	}
	if total == 1 && n_tp == 1 {
		mapper, _ := ct.make_simple_mapper(&c.store, t_tparams[0], o_targs[0])
		ct.store_object(&c.store, ref_id).mapper = mapper
		return mapper
	}

	tp_stack: [32]ct.Type_Id = ---
	args_stack: [32]ct.Type_Id = ---
	tp_copy, tp_heap := _stack_or_heap_alloc(ct.Type_Id, tp_stack[:], total, c.heap_alloc)
	args_copy, args_heap := _stack_or_heap_alloc(ct.Type_Id, args_stack[:], total, c.heap_alloc)
	if len(tp_copy) != total || len(args_copy) != total {
		if tp_heap {
			delete(tp_copy, c.heap_alloc)
		}
		if args_heap {
			delete(args_copy, c.heap_alloc)
		}
		return ct.MAPPER_ID_NONE
	}
	defer {
		if tp_heap {
			delete(tp_copy, c.heap_alloc)
		}
		if args_heap {
			delete(args_copy, c.heap_alloc)
		}
	}
	for i in 0 ..< n_tp {
		tp_copy[i] = t_tparams[i]
		args_copy[i] = o_targs[i]
	}
	// Honor explicit `this_type` substitution argument set by `get_type_with_this_argument`!
	if this_tps_len > 0 {
		this_arg := obj.this_type if obj.this_type != ct.TYPE_NONE else ref_id
		for i in 0 ..< this_tps_len {
			tp_copy[n_tp + i] = this_tps[i]
			args_copy[n_tp + i] = this_arg
		}
	}
	mapper, _ := ct.make_array_mapper(&c.store, tp_copy, args_copy)
	ct.store_object(&c.store, ref_id).mapper = mapper
	return mapper
}

// Look up property `prop_name` on any type (Object, Union, Intersection, Tuple, Primitive apparent type).
@(require_results)
get_property_of_type :: proc(
	c: ^Checker,
	type_id: ct.Type_Id,
	prop_name: str.Atom,
) -> (ct.Prop_Info, bool) {
	return _get_property_of_type_with_receiver(c, type_id, prop_name, type_id)
}

@(private = "file", require_results)
_get_instantiated_property_of_ref_with_receiver :: proc(
	c: ^Checker,
	ref_id: ct.Type_Id,
	prop_name: str.Atom,
	receiver_t: ct.Type_Id,
) -> (ct.Prop_Info, bool) {
	if receiver_t == ref_id {
		return get_instantiated_property_of_ref(c, ref_id, prop_name)
	}
	obj := ct.store_object(&c.store, ref_id)
	if obj == nil || obj.target == ct.TYPE_NONE {
		return get_instantiated_property_of_ref(c, ref_id, prop_name)
	}
	target := obj.target
	if !_object_has_polymorphic_this(c, target) {
		return get_instantiated_property_of_ref(c, ref_id, prop_name)
	}
	ensure_object_members_resolved(c, target)
	obj = ct.store_object(&c.store, ref_id)
	tobj := ct.store_object(&c.store, target)
	if obj == nil || tobj == nil {
		return {}, false
	}
	raw_ptr, found := ct.object_find_prop(&c.store, tobj, prop_name)
	if !found {
		return {}, false
	}
	raw_prop := raw_ptr^
	this_tps: [dynamic; 32]ct.Type_Id
	_collect_hierarchy_this_types_wide(c, target, &this_tps)
	t_tparams := ct.object_type_params(&c.store, tobj)
	o_targs := ct.object_type_args(&c.store, obj)
	n_tp := min(len(t_tparams), len(o_targs))
	total := n_tp + len(this_tps)
	if total == 0 {
		return raw_prop, true
	}
	tp_stack: [32]ct.Type_Id = ---
	args_stack: [32]ct.Type_Id = ---
	tp_copy, tp_heap := _stack_or_heap_alloc(ct.Type_Id, tp_stack[:], total, c.heap_alloc)
	args_copy, args_heap := _stack_or_heap_alloc(ct.Type_Id, args_stack[:], total, c.heap_alloc)
	defer {
		if tp_heap {
			delete(tp_copy, c.heap_alloc)
		}
		if args_heap {
			delete(args_copy, c.heap_alloc)
		}
	}
	if len(tp_copy) != total || len(args_copy) != total {
		return get_instantiated_property_of_ref(c, ref_id, prop_name)
	}
	for i in 0 ..< n_tp {
		tp_copy[i] = t_tparams[i]
		args_copy[i] = o_targs[i]
	}
	for i in 0 ..< len(this_tps) {
		tp_copy[n_tp + i] = this_tps[i]
		args_copy[n_tp + i] = receiver_t
	}
	mapper, _ := ct.make_array_mapper(&c.store, tp_copy, args_copy)
	inst_prop := raw_prop
	if mapper != ct.MAPPER_ID_NONE {
		inst_prop.type_id = _rebind_instantiated_callable_tparams(c, instantiate_type(c, raw_prop.type_id, mapper), mapper)
		if raw_prop.write_type_id != ct.TYPE_NONE {
			inst_prop.write_type_id = instantiate_type(c, raw_prop.write_type_id, mapper)
		}
	}
	return inst_prop, true
}

// Lazy on-demand single-property lookup for unmaterialized instantiated anonymous objects
// (matching `tsgo` `resolveAnonymousTypeMembers` without expanding unrelated sibling properties!).
@(private = "package", require_results)
get_instantiated_property_of_anon :: proc(
	c: ^Checker,
	anon_id: ct.Type_Id,
	prop_name: str.Atom,
) -> (ct.Prop_Info, bool) {
	if c == nil || anon_id == ct.TYPE_NONE || prop_name == str.ATOM_NONE {
		return {}, false
	}
	h := ct.store_header(&c.store, anon_id)
	if h == nil || h.kind != .Object || (.Instantiated not_in h.object_flags) || (.Reference in h.object_flags) {
		return {}, false
	}
	obj := ct.store_object(&c.store, anon_id)
	if obj == nil || obj.target == ct.TYPE_NONE || obj.mapper == ct.MAPPER_ID_NONE {
		return {}, false
	}
	if cached, hit := ct.object_find_prop(&c.store, obj, prop_name); hit {
		return cached^, true
	}
	if .Members_Resolved in h.object_flags {
		return {}, false
	}
	target := obj.target
	mapper := obj.mapper
	ensure_object_members_resolved(c, target)
	tobj := ct.store_object(&c.store, target)
	if tobj == nil {
		return {}, false
	}
	raw_ptr, found := ct.object_find_prop(&c.store, tobj, prop_name)
	if !found {
		return {}, false
	}
	raw_prop := raw_ptr^

	hits_before := c.instantiation_limit_hits
	inst_prop := raw_prop
	inst_prop.type_id = instantiate_type(c, raw_prop.type_id, mapper)
	if raw_prop.write_type_id != ct.TYPE_NONE {
		inst_prop.write_type_id = instantiate_type(c, raw_prop.write_type_id, mapper)
	}
	if _can_cache_symbol_result(c, hits_before, inst_prop.type_id) &&
		(inst_prop.write_type_id == ct.TYPE_NONE || _can_cache_symbol_result(c, hits_before, inst_prop.write_type_id)) {
		_ = ct.object_add_prop(&c.store, anon_id, inst_prop)
	}
	return inst_prop, true
}

@(private = "file", require_results)
_get_property_of_type_with_receiver :: proc(
	c: ^Checker,
	type_id: ct.Type_Id,
	prop_name: str.Atom,
	receiver_t: ct.Type_Id,
) -> (ct.Prop_Info, bool) {
	if type_id == ct.TYPE_NONE || prop_name == str.ATOM_NONE {
		return {}, false
	}
	h := ct.store_header(&c.store, type_id)
	if h == nil {
		return {}, false
	}
	kind := h.kind
	sym := h.symbol
	obj_flags := h.object_flags

	switch kind {
	case .Object:
		// Re-bind polymorphic `this` on already-materialized generic `Type_Reference`s when accessed
		// through a wider/intersection receiver (e.g. `Mock<T> = MockInstance<T> & { (...args): any }`).
		if (.Reference in obj_flags) && (.Members_Resolved in obj_flags) && receiver_t != type_id {
			if p, ok := _get_instantiated_property_of_ref_with_receiver(c, type_id, prop_name, receiver_t); ok {
				return p, true
			}
		}
		// Lazy on-demand property lookup for generic `Type_Reference`s without materializing all members!
		if (.Reference in obj_flags) && (.Members_Resolved not_in obj_flags) {
			if p, ok := _get_instantiated_property_of_ref_with_receiver(c, type_id, prop_name, receiver_t); ok {
				return p, true
			}
			// Check if target has call/construct signatures for `Function` fallback without materializing `ref_id`.
			ref_obj := ct.store_object(&c.store, type_id)
			has_sigs := false
			if ref_obj != nil && ref_obj.target != ct.TYPE_NONE {
				target := ref_obj.target
				ensure_object_members_resolved(c, target)
				if tobj := ct.store_object(&c.store, target); tobj != nil {
					has_sigs = len(ct.object_call_sigs(&c.store, tobj)) > 0 || len(ct.object_construct_sigs(&c.store, tobj)) > 0
				}
			}
			if has_sigs {
				_ensure_globals_cached(c)
				if c.global_function_sym != binder.SYMBOL_ID_NONE && sym != c.global_function_sym {
					fn_t := get_declared_type_of_symbol(c, c.global_function_sym)
					if fn_t != type_id {
						if p, ok := get_property_of_type(c, fn_t, prop_name); ok {
							return p, true
						}
					}
				}
			}
			_ensure_globals_cached(c)
			if c.global_object_sym != binder.SYMBOL_ID_NONE && sym != c.global_object_sym {
				obj_t := get_declared_type_of_symbol(c, c.global_object_sym)
				if obj_t != type_id {
					ensure_object_members_resolved(c, obj_t)
					if base_o := ct.store_object(&c.store, obj_t); base_o != nil {
						if p, ok := ct.object_find_prop(&c.store, base_o, prop_name); ok {
							return p^, true
						}
					}
				}
			}
			return {}, false
		}
		// Lazy on-demand property lookup for unmaterialized instantiated anonymous objects!
		if (.Instantiated in obj_flags) && (.Reference not_in obj_flags) && (.Members_Resolved not_in obj_flags) {
			if anon_obj := ct.store_object(&c.store, type_id); anon_obj != nil && anon_obj.target != ct.TYPE_NONE && anon_obj.mapper != ct.MAPPER_ID_NONE {
				if p, ok := get_instantiated_property_of_anon(c, type_id, prop_name); ok {
					return p, true
				}
				has_sigs := false
				target := anon_obj.target
				ensure_object_members_resolved(c, target)
				if tobj := ct.store_object(&c.store, target); tobj != nil {
					has_sigs = len(ct.object_call_sigs(&c.store, tobj)) > 0 || len(ct.object_construct_sigs(&c.store, tobj)) > 0
				}
				if has_sigs {
					_ensure_globals_cached(c)
					if c.global_function_sym != binder.SYMBOL_ID_NONE && sym != c.global_function_sym {
						fn_t := get_declared_type_of_symbol(c, c.global_function_sym)
						if fn_t != type_id {
							if p, ok := get_property_of_type(c, fn_t, prop_name); ok {
								return p, true
							}
						}
					}
				}
				_ensure_globals_cached(c)
				if c.global_object_sym != binder.SYMBOL_ID_NONE && sym != c.global_object_sym {
					obj_t := get_declared_type_of_symbol(c, c.global_object_sym)
					if obj_t != type_id {
						ensure_object_members_resolved(c, obj_t)
						if base_o := ct.store_object(&c.store, obj_t); base_o != nil {
							if p, ok := ct.object_find_prop(&c.store, base_o, prop_name); ok {
								return p^, true
							}
						}
					}
				}
				return {}, false
			}
		}

		ensure_object_members_resolved(c, type_id)
		obj := ct.store_object(&c.store, type_id)
		if obj != nil {
			if (.Members_Resolving in ct.store_object_flags(&c.store, type_id)) && obj.members_id == ct.MEMBERS_ID_NONE {
				if live_prop, ok := member_builder_live_find_prop(c, type_id, prop_name); ok {
					prop := live_prop
					if (.Reference not_in obj_flags) && obj.this_type != ct.TYPE_NONE {
						prop = _instantiate_prop_this_types(c, prop, type_id, receiver_t)
					}
					return prop, true
				}
			}
			if p, ok := ct.object_find_prop(&c.store, obj, prop_name); ok {
				prop := p^
				cur_flags := ct.store_object_flags(&c.store, type_id)
				if (.Reference not_in cur_flags) &&
					((.Polymorphic_This_Checked not_in cur_flags) || (.Has_Polymorphic_This in cur_flags)) &&
					(obj.this_type != ct.TYPE_NONE || len(ct.object_base_types(&c.store, obj)) > 0) {
					prop = _instantiate_prop_this_types(c, prop, type_id, receiver_t)
				}
				return prop, true
			}
			// O(1) lazy property resolution on `globalThis` object (avoids eagerly resolving all globals).
			if obj.name == c.atom_globalthis && _is_global_this_symbol(c, sym) {
				if gp, gok := _lookup_global_this_property(c, prop_name); gok {
					return gp, true
				}
			}
			has_sigs := len(ct.object_call_sigs(&c.store, obj)) > 0 || len(ct.object_construct_sigs(&c.store, obj)) > 0
			// Fallback to global `Function` properties (call/apply/bind) for callables.
			if has_sigs {
				_ensure_globals_cached(c)
				if c.global_function_sym != binder.SYMBOL_ID_NONE && sym != c.global_function_sym {
					fn_t := get_declared_type_of_symbol(c, c.global_function_sym)
					if fn_t != type_id {
						if p, ok := get_property_of_type(c, fn_t, prop_name); ok {
							return p, true
						}
					}
				}
			}
			// `const enum` objects are erased at runtime and must NOT inherit `Object.prototype` members.
			if sym != binder.SYMBOL_ID_NONE {
				if esym := binder.get_symbol(c.pb, sym); esym != nil && (.Const_Enum in esym.flags) {
					return {}, false
				}
			}
			// Fallback to global `Object` prototype methods (toString/valueOf/hasOwnProperty).
			_ensure_globals_cached(c)
			if c.global_object_sym != binder.SYMBOL_ID_NONE && sym != c.global_object_sym {
				obj_t := get_declared_type_of_symbol(c, c.global_object_sym)
				if obj_t != type_id {
					ensure_object_members_resolved(c, obj_t)
					if base_o := ct.store_object(&c.store, obj_t); base_o != nil {
						if p, ok := ct.object_find_prop(&c.store, base_o, prop_name); ok {
							return p^, true
						}
					}
				}
			}
		}
		return {}, false

	case .Tuple:
		tup := ct.store_tuple(&c.store, type_id)
		if tup == nil {
			return {}, false
		}
		is_ro := tup.is_readonly
		if prop_name == c.atom_length {
			len_t := _tuple_length_type(c, type_id)
			return ct.Prop_Info{
				name    = c.atom_length,
				type_id = len_t,
				flags   = {.Readonly} if is_ro else {},
			}, true
		}
		if idx, ok := strconv.parse_int(atom_str(c, prop_name)); ok && idx >= 0 {
			if el, is_opt, el_ok := _tuple_elem_type_at_variadic(c, type_id, idx); el_ok {
				pf: ct.Prop_Flags
				if is_ro {
					pf += {.Readonly}
				}
				if is_opt {
					pf += {.Optional}
				}
				return ct.Prop_Info{name = prop_name, type_id = el, flags = pf}, true
			}
		}
		// Fallback to apparent Array<ElemUnion> / ReadonlyArray<ElemUnion> methods!
		arr_t := make_array_type(c, _tuple_element_union(c, type_id), is_ro)
		return get_property_of_type(c, arr_t, prop_name)

	case .Union:
		u := ct.store_union(&c.store, type_id)
		if u == nil || len(u.types) == 0 {
			return {}, false
		}
		members_stack: [16]ct.Type_Id = ---
		members_copy, members_heap := _stack_or_heap_copy(u.types, members_stack[:], c.heap_alloc)
		defer if members_heap {
			delete(members_copy, c.heap_alloc)
		}
		if len(members_copy) != len(u.types) {
			c.oom = true
			return {}, false
		}

		prop_stack: [16]ct.Type_Id = ---
		prop_types, prop_heap := _stack_or_heap_alloc(ct.Type_Id, prop_stack[:], len(members_copy) + 1, c.heap_alloc)
		defer if prop_heap {
			delete(prop_types, c.heap_alloc)
		}
		if len(prop_types) != len(members_copy) + 1 {
			c.oom = true
			return {}, false
		}
		any_opt := false
		any_ro := false
		found_explicit := false
		saw_empty_lit := false
		saw_non_fresh_empty_lit := false
		seen_prim_mask: u8 = 0
		prop_len := 0
		idx_key_type := ct.TYPE_NONE
		for m in members_copy {
			// Fast skip & dedup for primitive/unit literal unions (`"a" | "b" | ... | "z"`):
			// unit types with no properties fail immediately; repeated literals of the same
			// primitive family share the identical apparent prototype property!
			mf := ct.store_flags(&c.store, m)
			if !c.opts.strict_null_checks && (mf & ct.TYPE_FLAGS_NULLABLE) != {} {
				continue
			}
			prim_bit: u8 = 0
			if (mf & ct.Type_Flags{.Undefined, .Null, .Void, .Never, .Unknown, .Any, .Non_Primitive}) != {} {
				return {}, false
			}
			if (mf & ct.TYPE_FLAGS_STRING_LIKE) != {} {
				prim_bit = 1
			} else if (mf & ct.TYPE_FLAGS_NUMBER_LIKE) != {} {
				prim_bit = 2
			} else if (mf & ct.TYPE_FLAGS_BOOLEAN_LIKE) != {} {
				prim_bit = 4
			} else if (mf & ct.TYPE_FLAGS_ES_SYMBOL_LIKE) != {} {
				prim_bit = 8
			} else if (mf & ct.TYPE_FLAGS_BIGINT_LIKE) != {} {
				prim_bit = 16
			}
			if prim_bit != 0 && (seen_prim_mask & prim_bit) != 0 {
				continue
			}

			if p, ok := get_property_of_type(c, m, prop_name); ok {
				found_explicit = true
				if prim_bit != 0 {
					seen_prim_mask |= prim_bit
				}
				pt := p.type_id
				if .Optional in p.flags {
					any_opt = true
					if c.opts.strict_null_checks {
						pt, _ = ct.make_union2(&c.store, pt, ct.TYPE_UNDEFINED)
					}
				}
				if .Readonly in p.flags {
					any_ro = true
				}
				prop_types[prop_len] = pt
				prop_len += 1
				continue
			}

			// Fallback 1 (TS `getPropertyOfUnionOrIntersectionType`): check matching index signature!
			if idx_key_type == ct.TYPE_NONE {
				idx_key_type = _index_key_type_for_prop_name(c, prop_name)
			}
			if idx_val, has_idx := get_index_value_of_type(c, m, idx_key_type); has_idx {
				prop_types[prop_len] = idx_val
				prop_len += 1
				continue
			}

			// Fallback 2 (TS 3.5+ `isEmptyAnonymousObjectType`): an empty anonymous object literal `{}`
			// in a union (`const { signal } = maybeObj ?? {}` or `const opts = maybeAllOpt || {}`)
			// contributes `undefined` (optional) provided at least one other constituent declares `prop_name`.
			if is_empty, is_fresh := _is_empty_object_literal(c, m); is_empty {
				saw_empty_lit = true
				if !is_fresh {
					saw_non_fresh_empty_lit = true
				}
				continue
			}

			return {}, false
		}
		if !found_explicit {
			return {}, false
		}
		if saw_non_fresh_empty_lit {
			has_all_optional_obj := false
			for m in members_copy {
				if _object_all_props_optional(c, m) {
					has_all_optional_obj = true
					break
				}
			}
			if !has_all_optional_obj {
				return {}, false
			}
		}
		if saw_empty_lit {
			any_opt = true
			if c.opts.strict_null_checks {
				prop_types[prop_len] = ct.TYPE_UNDEFINED
				prop_len += 1
			}
		}
		res_t, _ := ct.make_union(&c.store, prop_types[:prop_len])
		pf: ct.Prop_Flags
		if any_opt {
			pf += {.Optional}
		}
		if any_ro {
			pf += {.Readonly}
		}
		return ct.Prop_Info{name = prop_name, type_id = res_t, flags = pf}, true

	case .Intersection:
		inter := ct.store_intersection(&c.store, type_id)
		if inter == nil || len(inter.types) == 0 {
			return {}, false
		}
		members_stack: [16]ct.Type_Id = ---
		members_copy, members_heap := _stack_or_heap_copy(inter.types, members_stack[:], c.heap_alloc)
		if len(members_copy) != len(inter.types) {
			if members_heap {
				delete(members_copy, c.heap_alloc)
			}
			c.oom = true
			return {}, false
		}
		defer if members_heap {
			delete(members_copy, c.heap_alloc)
		}

		found_stack: [16]ct.Type_Id = ---
		found_buf, found_heap := _stack_or_heap_alloc(ct.Type_Id, found_stack[:], len(members_copy), c.heap_alloc)
		if len(found_buf) != len(members_copy) {
			if found_heap {
				delete(found_buf, c.heap_alloc)
			}
			c.oom = true
			return {}, false
		}
		defer if found_heap {
			delete(found_buf, c.heap_alloc)
		}
		opt_stack: [16]bool = ---
		opt_buf, opt_heap := _stack_or_heap_alloc(bool, opt_stack[:], len(members_copy), c.heap_alloc)
		if len(opt_buf) != len(members_copy) {
			if opt_heap {
				delete(opt_buf, c.heap_alloc)
			}
			c.oom = true
			return {}, false
		}
		defer if opt_heap {
			delete(opt_buf, c.heap_alloc)
		}
		found_len := 0
		first_prop: ct.Prop_Info
		all_opt := true
		all_ro := true
		for m in members_copy {
			if p, ok := _get_property_of_type_with_receiver(c, m, prop_name, receiver_t); ok {
				if found_len == 0 {
					first_prop = p
				}
				is_opt := .Optional in p.flags
				if !is_opt {
					all_opt = false
				}
				if .Readonly not_in p.flags {
					all_ro = false
				}
				if found_len < len(found_buf) && found_len < len(opt_buf) {
					found_buf[found_len] = p.type_id
					opt_buf[found_len] = is_opt
					found_len += 1
				}
			}
		}
		if found_len == 0 {
			return {}, false
		}
		if found_len >= 2 && c.opts.strict_null_checks {
			for fi in 0 ..< found_len {
				if opt_buf[fi] {
					found_buf[fi], _ = ct.make_union2(&c.store, found_buf[fi], ct.TYPE_UNDEFINED)
				}
			}
		}
		res_t, _ := ct.make_intersection(&c.store, found_buf[:found_len])
		pf := first_prop.flags - {.Optional, .Readonly}
		if all_opt {
			pf += {.Optional}
		}
		if all_ro {
			pf += {.Readonly}
		}
		return ct.Prop_Info{
			name    = prop_name,
			type_id = res_t,
			symbol  = first_prop.symbol,
			decl    = first_prop.decl,
			flags   = pf,
		}, true

	case .Mapped:
		if md := ct.store_mapped(&c.store, type_id); md != nil && md.template_type == ct.TYPE_NONE && md.decl != binder.NODE_REF_NONE {
			_populate_deferred_mapped_template(c, md.decl.file, type_id, md.decl.node)
		}
		if p, found, handled, is_concrete := get_property_of_mapped_type(c, type_id, prop_name); handled {
			if found {
				return p, true
			}
			if is_concrete {
				// Resolved mapped object still inherits global `Object` prototype members (toString/hasOwnProperty).
				_ensure_globals_cached(c)
				if c.global_object_sym != binder.SYMBOL_ID_NONE {
					obj_t := get_declared_type_of_symbol(c, c.global_object_sym)
					if obj_t != type_id {
						ensure_object_members_resolved(c, obj_t)
						if base_o := ct.store_object(&c.store, obj_t); base_o != nil {
							if op, op_ok := ct.object_find_prop(&c.store, base_o, prop_name); op_ok {
								return op^, true
							}
						}
					}
				}
			}
			return {}, false
		}
		resolved := resolve_mapped_type(c, type_id)
		if resolved != type_id {
			return get_property_of_type(c, resolved, prop_name)
		}
		return {}, false

	case .Type_Parameter, .Substitution:
		// Polymorphic `this` type parameter, constrained type parameter (`U extends T extends A`),
		// or narrowed substitution type (`Rest` narrowed from `ZodTypeAny | null` -> `Substitution(Rest, ZodTypeAny)`):
		// resolve property on narrowed/base constraint with polymorphic `this` bound to `receiver_t`!
		if kind == .Substitution {
			if sub := ct.store_substitution(&c.store, type_id); sub != nil && !sub.is_no_infer {
				if sub.constraint != ct.TYPE_NONE && sub.constraint != ct.TYPE_UNKNOWN && sub.constraint != type_id {
					if p, ok := _get_property_of_type_with_receiver(c, sub.constraint, prop_name, receiver_t); ok {
						return p, true
					}
				}
			}
		}
		if con := get_base_constraint_type(c, type_id); con != ct.TYPE_NONE && con != type_id {
			if p, ok := _get_property_of_type_with_receiver(c, con, prop_name, receiver_t); ok {
				return p, true
			}
		}
		apparent := get_apparent_type(c, type_id)
		if apparent != type_id && apparent != ct.TYPE_NONE {
			return _get_property_of_type_with_receiver(c, apparent, prop_name, receiver_t)
		}
		return {}, false

	case .Intrinsic, .Literal, .Unique_Symbol, .Template_Literal, .String_Mapping:
		// Fast unit-type skip: null/undefined/void/never/unknown/any have no properties.
		if kind == .Intrinsic {
			if (h.flags & ct.Type_Flags{.Undefined, .Null, .Void, .Never, .Unknown, .Any}) != {} {
				return {}, false
			}
			// `object` (`TYPE_NON_PRIMITIVE_OBJECT`) inherits global `Object` prototype methods (toString/valueOf/hasOwnProperty).
			if .Non_Primitive in h.flags {
				_ensure_globals_cached(c)
				if c.global_object_sym != binder.SYMBOL_ID_NONE {
					obj_t := get_declared_type_of_symbol(c, c.global_object_sym)
					ensure_object_members_resolved(c, obj_t)
					if base_o := ct.store_object(&c.store, obj_t); base_o != nil {
						if op, op_ok := ct.object_find_prop(&c.store, base_o, prop_name); op_ok {
							return op^, true
						}
					}
				}
				return {}, false
			}
		}
		apparent := get_apparent_type(c, type_id)
		if apparent != type_id && apparent != ct.TYPE_NONE {
			return _get_property_of_type_with_receiver(c, apparent, prop_name, receiver_t)
		}
		return {}, false

	case .Conditional:
		if c.eval_depth < MAX_EVAL_DEPTH {
			if bc := _get_conditional_apparent_constraint(c, type_id); bc != ct.TYPE_NONE && bc != type_id {
				c.eval_depth += 1
				defer c.eval_depth -= 1
				return get_property_of_type(c, bc, prop_name)
			}
		}
		return {}, false

	case .Index:
		return {}, false

	case .Indexed_Access:
		if c.eval_depth < MAX_EVAL_DEPTH {
			if bc := get_base_constraint_type(c, type_id); bc != ct.TYPE_NONE && bc != type_id {
				c.eval_depth += 1
				defer c.eval_depth -= 1
				return _get_property_of_type_with_receiver(c, bc, prop_name, receiver_t)
			}
		}
		return {}, false
	}
	return {}, false
}

// Look up an index signature value type matching `key_type` on `obj_t`.
@(require_results)
get_index_value_of_type :: proc(
	c: ^Checker,
	obj_t, key_type: ct.Type_Id,
	allow_string_fallback: bool = true,
) -> (ct.Type_Id, bool) {
	if obj_t == ct.TYPE_NONE || key_type == ct.TYPE_NONE {
		return ct.TYPE_NONE, false
	}
	h := ct.store_header(&c.store, obj_t)
	if h == nil {
		return ct.TYPE_NONE, false
	}

	if h.kind == .Mapped {
		if md := ct.store_mapped(&c.store, obj_t); md != nil && md.template_type == ct.TYPE_NONE && md.decl != binder.NODE_REF_NONE {
			_populate_deferred_mapped_template(c, md.decl.file, obj_t, md.decl.node)
		}
		if key_type == ct.TYPE_ANY {
			if vt, found, handled := get_index_value_of_mapped_type(c, obj_t, ct.TYPE_STRING); handled && found {
				return vt, true
			}
			if vt, found, handled := get_index_value_of_mapped_type(c, obj_t, ct.TYPE_NUMBER); handled && found {
				return vt, true
			}
			if vt, found, handled := get_index_value_of_mapped_type(c, obj_t, ct.TYPE_ES_SYMBOL); handled && found {
				return vt, true
			}
			if vt, found, handled := get_index_value_of_mapped_type(c, obj_t, ct.TYPE_ANY); handled {
				return vt, found
			}
		} else if allow_string_fallback {
			if vt, found, handled := get_index_value_of_mapped_type(c, obj_t, key_type); handled {
				return vt, found
			}
		}
		res := resolve_mapped_type(c, obj_t)
		if res != obj_t {
			return get_index_value_of_type(c, res, key_type, allow_string_fallback)
		}
		if !allow_string_fallback {
			// Preserve homomorphic array/tuple mapped types (e.g. `{ [I in keyof K]: F<K[I]> }`)
			// which legitimately expose an explicit numeric index signature.
			if md := ct.store_mapped(&c.store, obj_t); md != nil && ct.store_kind(&c.store, md.constraint_type) == .Index {
				if vt, found, handled := get_index_value_of_mapped_type(c, obj_t, key_type); handled {
					return vt, found
				}
			}
		}
		return ct.TYPE_NONE, false
	}
	if h.kind == .Union {
		u := ct.store_union(&c.store, obj_t)
		if u == nil || len(u.types) == 0 {
			return ct.TYPE_NONE, false
		}
		m_stack: [16]ct.Type_Id = ---
		members, m_heap := _stack_or_heap_copy(u.types, m_stack[:], c.heap_alloc)
		defer if m_heap {
			delete(members, c.heap_alloc)
		}
		if len(members) != len(u.types) {
			c.oom = true
			return ct.TYPE_NONE, false
		}
		v_stack: [16]ct.Type_Id = ---
		vals, v_heap := _stack_or_heap_alloc(ct.Type_Id, v_stack[:], len(members), c.heap_alloc)
		defer if v_heap {
			delete(vals, c.heap_alloc)
		}
		if len(vals) != len(members) {
			c.oom = true
			return ct.TYPE_NONE, false
		}
		val_len := 0
		for m in members {
			if m == ct.TYPE_NEVER {
				continue
			}
			vt, ok := get_index_value_of_type(c, m, key_type, allow_string_fallback)
			if !ok {
				return ct.TYPE_NONE, false
			}
			vals[val_len] = vt
			val_len += 1
		}
		if val_len == 0 {
			return ct.TYPE_NONE, false
		}
		res, _ := ct.make_union(&c.store, vals[:val_len])
		return res, true
	}
	if h.kind == .Intersection {
		inter := ct.store_intersection(&c.store, obj_t)
		if inter == nil || len(inter.types) == 0 {
			return ct.TYPE_NONE, false
		}
		m_stack: [16]ct.Type_Id = ---
		members, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
		defer if m_heap {
			delete(members, c.heap_alloc)
		}
		if len(members) != len(inter.types) {
			c.oom = true
			return ct.TYPE_NONE, false
		}
		v_stack: [16]ct.Type_Id = ---
		vals, v_heap := _stack_or_heap_alloc(ct.Type_Id, v_stack[:], len(members), c.heap_alloc)
		defer if v_heap {
			delete(vals, c.heap_alloc)
		}
		if len(vals) != len(members) {
			c.oom = true
			return ct.TYPE_NONE, false
		}
		is_num_key := (ct.store_flags(&c.store, key_type) & ct.TYPE_FLAGS_NUMBER_LIKE) != {}
		val_len := 0
		first_allow_fallback := allow_string_fallback && !is_num_key
		any_has_index_info := false
		for m in members {
			if vt, ok := get_index_value_of_type(c, m, key_type, first_allow_fallback); ok {
				vals[val_len] = vt
				val_len += 1
			} else if is_num_key && allow_string_fallback && !any_has_index_info {
				mh := ct.store_header(&c.store, m)
				if mh != nil && mh.kind == .Object {
					if mobj := ct.store_object(&c.store, m); mobj != nil {
						if (.Reference in mh.object_flags) && (.Members_Resolved not_in mh.object_flags) && mobj.target != ct.TYPE_NONE {
							if tobj := ct.store_object(&c.store, mobj.target); tobj != nil {
								is_live := (.Members_Resolving in ct.store_object_flags(&c.store, mobj.target)) && tobj.members_id == ct.MEMBERS_ID_NONE
								idxs := member_builder_live_index_infos(c, mobj.target) if is_live else ct.object_index_infos(&c.store, tobj)
								if len(idxs) > 0 {
									any_has_index_info = true
								}
							}
						} else {
							is_live := (.Members_Resolving in ct.store_object_flags(&c.store, m)) && mobj.members_id == ct.MEMBERS_ID_NONE
							idxs := member_builder_live_index_infos(c, m) if is_live else ct.object_index_infos(&c.store, mobj)
							if len(idxs) > 0 {
								any_has_index_info = true
							}
						}
					}
				} else {
					any_has_index_info = true
				}
			}
		}
		if val_len == 0 && any_has_index_info && is_num_key && allow_string_fallback {
			for m in members {
				if vt, ok := get_index_value_of_type(c, m, key_type, true); ok {
					vals[val_len] = vt
					val_len += 1
				}
			}
		}
		if val_len == 0 {
			return ct.TYPE_NONE, false
		}
		if val_len == 1 {
			return vals[0], true
		}
		res, _ := ct.make_intersection(&c.store, vals[:val_len])
		return res, true
	}
	if h.kind == .Conditional {
		if c.eval_depth < MAX_EVAL_DEPTH {
			if bc := _get_conditional_apparent_constraint(c, obj_t); bc != ct.TYPE_NONE && bc != obj_t {
				c.eval_depth += 1
				defer c.eval_depth -= 1
				return get_index_value_of_type(c, bc, key_type, allow_string_fallback)
			}
		}
		return ct.TYPE_NONE, false
	}
	if h.kind != .Object {
		apparent := get_apparent_type(c, obj_t)
		if apparent != obj_t && apparent != ct.TYPE_NONE {
			return get_index_value_of_type(c, apparent, key_type, allow_string_fallback)
		}
		return ct.TYPE_NONE, false
	}

	// Lazy index-signature lookup for unmaterialized generic `Type_Reference`s and lazy instantiated anonymous objects!
	if ((.Reference in h.object_flags) || (.Instantiated in h.object_flags)) && (.Members_Resolved not_in h.object_flags) {
		is_ref := .Reference in h.object_flags
		if ref_obj := ct.store_object(&c.store, obj_t); ref_obj != nil && ref_obj.target != ct.TYPE_NONE && (is_ref || ref_obj.mapper != ct.MAPPER_ID_NONE) {
			target := ref_obj.target
			anon_mapper := ref_obj.mapper
			ensure_object_members_resolved(c, target)
			if raw_val, ok := get_index_value_of_type(c, target, key_type, allow_string_fallback); ok {
				mapper := _get_or_create_ref_mapper(c, obj_t, target) if is_ref else anon_mapper
				if mapper != ct.MAPPER_ID_NONE {
					return instantiate_type(c, raw_val, mapper), true
				}
				return raw_val, true
			}
			return ct.TYPE_NONE, false
		}
	}

	ensure_object_members_resolved(c, obj_t)
	obj := ct.store_object(&c.store, obj_t)
	is_live_resolving := obj != nil && (.Members_Resolving in ct.store_object_flags(&c.store, obj_t)) && obj.members_id == ct.MEMBERS_ID_NONE
	obj_idxs := member_builder_live_index_infos(c, obj_t) if is_live_resolving else ct.object_index_infos(&c.store, obj)
	if obj == nil || len(obj_idxs) == 0 {
		return ct.TYPE_NONE, false
	}

	kf := ct.store_flags(&c.store, key_type)
	want_num := (kf & ct.TYPE_FLAGS_NUMBER_LIKE) != {}
	want_str := (kf & (ct.TYPE_FLAGS_STRING_LIKE | ct.Type_Flags{.Any})) != {}
	want_sym := (kf & ct.TYPE_FLAGS_ES_SYMBOL_LIKE) != {}

	if want_num {
		for ii in obj_idxs {
			if ii.key_type == ct.TYPE_NUMBER {
				return ii.value_type, true
			}
		}
		if allow_string_fallback {
			for ii in obj_idxs {
				if ii.key_type == ct.TYPE_STRING {
					return ii.value_type, true
				}
			}
		}
	}
	if want_str {
		for ii in obj_idxs {
			if ii.key_type == ct.TYPE_STRING {
				return ii.value_type, true
			}
		}
	}
	if want_sym {
		for ii in obj_idxs {
			if ii.key_type == ct.TYPE_ES_SYMBOL {
				return ii.value_type, true
			}
		}
	}
	// Exact / assignable index key fallback (e.g. template literal index sig).
	idx_count := len(obj_idxs)
	for i in 0 ..< idx_count {
		idx := member_builder_live_index_infos(c, obj_t)[i] if is_live_resolving else ct.object_index_infos(&c.store, ct.store_object(&c.store, obj_t))[i]
		if !allow_string_fallback && want_num && idx.key_type == ct.TYPE_STRING {
			continue
		}
		if is_type_assignable_to(c, key_type, idx.key_type) {
			return idx.value_type, true
		}
	}
	return ct.TYPE_NONE, false
}

// Strip `.Fresh_Literal` from object literals (so `const obj = { a: 1 }` does not trigger
// excess-property checks when passed around) while PRESERVING `.Fresh_Literal` on primitive
// literals (so `const C = 123; let x = C;` widens `x` to `number`, matching TS `getWidenedLiteralType`).
@(private = "package", require_results)
_strip_fresh_objects_only :: proc(c: ^Checker, id: ct.Type_Id) -> ct.Type_Id {
	h := ct.store_header(&c.store, id)
	if h == nil {
		return id
	}
	if h.kind == .Object {
		if .Fresh_Literal in h.object_flags {
			return ct.get_regular_type(&c.store, id)
		}
		return id
	}
	if h.kind == .Union {
		u := ct.store_union(&c.store, id)
		if u == nil || len(u.types) == 0 {
			return id
		}
		has_fresh_lit := false
		has_fresh_obj := false
		for m in u.types {
			mh := ct.store_header(&c.store, m)
			if mh == nil || (.Fresh_Literal not_in mh.object_flags) {
				continue
			}
			if mh.kind == .Literal {
				has_fresh_lit = true
			} else if mh.kind == .Object {
				has_fresh_obj = true
			}
		}
		if !has_fresh_lit {
			return ct.get_regular_type(&c.store, id)
		}
		if !has_fresh_obj {
			return id
		}
		parts_stack: [16]ct.Type_Id = ---
		parts, parts_heap := _stack_or_heap_copy(u.types, parts_stack[:], c.heap_alloc)
		defer if parts_heap {
			delete(parts, c.heap_alloc)
		}
		for m, i in parts {
			mh := ct.store_header(&c.store, m)
			if mh != nil && mh.kind == .Object && (.Fresh_Literal in mh.object_flags) {
				parts[i] = ct.get_regular_type(&c.store, m)
			}
		}
		res, _ := ct.make_union(&c.store, parts)
		return res
	}
	return id
}

// Widen fresh literals (and unions of fresh literals) to their base primitives.
@(require_results)
widen_fresh_type :: proc(c: ^Checker, id: ct.Type_Id) -> ct.Type_Id {
	if !c.opts.strict_null_checks && (id == ct.TYPE_NULL || id == ct.TYPE_UNDEFINED) {
		return ct.TYPE_ANY
	}
	h := ct.store_header(&c.store, id)
	if h == nil {
		return id
	}
	if h.kind == .Literal {
		if .Enum_Literal in h.flags {
			if lit := ct.store_literal(&c.store, id); lit != nil && lit.enum_parent != binder.SYMBOL_ID_NONE {
				return get_declared_type_of_symbol(c, lit.enum_parent)
			}
		}
		return ct.widen_fresh_literal_type(&c.store, id)
	}
	if h.kind == .Object && (.Fresh_Literal in h.object_flags) {
		return ct.get_regular_type(&c.store, id)
	}
	if h.kind == .Tuple && !c.opts.strict_null_checks {
		if tup := ct.store_tuple(&c.store, id); tup != nil && len(tup.elem_types) > 0 {
			has_nullish := false
			for el in tup.elem_types {
				if el == ct.TYPE_NULL || el == ct.TYPE_UNDEFINED {
					has_nullish = true
					break
				}
			}
			if has_nullish {
				elems_stack: [8]ct.Type_Id = ---
				elems, elems_heap := _stack_or_heap_copy(tup.elem_types, elems_stack[:], c.heap_alloc)
				defer if elems_heap {
					delete(elems, c.heap_alloc)
				}
				if len(elems) == len(tup.elem_types) {
					for el, i in elems {
						if el == ct.TYPE_NULL || el == ct.TYPE_UNDEFINED {
							elems[i] = ct.TYPE_ANY
						}
					}
					res, err := ct.make_tuple_type(&c.store, elems, tup.elem_flags, tup.elem_names, tup.is_readonly)
					if err == nil {
						return res
					}
				}
			}
		}
	}
	if h.kind == .Union {
		u := ct.store_union(&c.store, id)
		if u == nil || len(u.types) == 0 {
			return id
		}
		changed := false
		parts_stack: [16]ct.Type_Id = ---
		parts, parts_heap := _stack_or_heap_copy(u.types, parts_stack[:], c.heap_alloc)
		defer if parts_heap {
			delete(parts, c.heap_alloc)
		}
		all_nullish := true
		for m in parts {
			if m != ct.TYPE_NULL && m != ct.TYPE_UNDEFINED {
				all_nullish = false
				break
			}
		}
		if !c.opts.strict_null_checks && all_nullish {
			return ct.TYPE_ANY
		}
		for m, i in parts {
			if !c.opts.strict_null_checks && (m == ct.TYPE_NULL || m == ct.TYPE_UNDEFINED) {
				continue
			}
			wm := widen_fresh_type(c, m)
			if wm != m {
				changed = true
			}
			parts[i] = wm
		}
		if !changed {
			return id
		}
		res, _ := ct.make_union(&c.store, parts)
		return res
	}
	return id
}

// Return true iff class `derived_sym` is the same as or inherits from `base_sym`.
@(private = "package", require_results)
_is_class_derived_from :: proc(c: ^Checker, derived_sym, base_sym: binder.Symbol_Id) -> bool {
	if derived_sym == binder.SYMBOL_ID_NONE || base_sym == binder.SYMBOL_ID_NONE {
		return false
	}
	d := binder.get_canonical_symbol(c.pb, derived_sym)
	b := binder.get_canonical_symbol(c.pb, base_sym)
	if d == b {
		return true
	}
	cur := d
	for _ in 0 ..< 32 {
		inst := get_declared_type_of_symbol(c, cur)
		ensure_object_members_resolved(c, inst)
		obj := ct.store_object(&c.store, inst)
		bases := ct.object_base_types(&c.store, obj)
		if obj == nil || len(bases) == 0 {
			return false
		}
		next_sym := binder.SYMBOL_ID_NONE
		for bt in bases {
			bh := ct.store_header(&c.store, bt)
			if bh != nil && bh.symbol != binder.SYMBOL_ID_NONE {
				bc := binder.get_canonical_symbol(c.pb, bh.symbol)
				if bc == b {
					return true
				}
				if next_sym == binder.SYMBOL_ID_NONE {
					next_sym = bc
				}
			}
		}
		if next_sym == binder.SYMBOL_ID_NONE || next_sym == cur {
			return false
		}
		cur = next_sym
	}
	return false
}

// =============================================================================
// Phase 4B: Polymorphic `this`, Evolving Arrays & Wildcard Ambient Helpers
// =============================================================================

// Create a fresh evolving array type (`Object_Flag.Evolving_Array`) backed by `Array<any>`.
// Mutation sites (`arr.push(...)`, `arr[0] = ...`) accept any element type, while read sites
// run CFA over `Flow_Flag.Array_Mutation` nodes to compute the evolved element union!
@(private = "package", require_results)
make_evolving_array_type :: proc(c: ^Checker) -> ct.Type_Id {
	_ensure_globals_cached(c)
	target_sym := c.global_array_sym
	target_type := ct.TYPE_NONE
	if target_sym != binder.SYMBOL_ID_NONE {
		target_type = get_declared_type_of_symbol(c, target_sym)
	} else {
		target_type = _get_or_create_fallback_array_target(c, false)
	}
	th := ct.store_header(&c.store, target_type)
	tobj := ct.store_object(&c.store, target_type)
	sym_id := th.symbol if th != nil else binder.SYMBOL_ID_NONE
	name := tobj.name if tobj != nil else c.atom_array

	obj_id, err := ct.make_object_type(&c.store, {.Reference, .Evolving_Array}, sym_id, name)
	if err != nil {
		return make_array_type(c, ct.TYPE_ANY, false)
	}
	ct.store_object(&c.store, obj_id).target = target_type
	single_arg := [1]ct.Type_Id{ct.TYPE_ANY}
	if a_err := ct.object_set_type_args(&c.store, obj_id, single_arg[:]); a_err != nil {
		return make_array_type(c, ct.TYPE_ANY, false)
	}
	_ = ct.object_set_evolving_element(&c.store, obj_id, ct.TYPE_AUTO)
	return obj_id
}

@(private = "package", require_results)
_is_empty_array_literal :: proc "contextless" (expr: ast.Expr) -> bool {
	if expr == nil {
		return false
	}
	arr, is_arr := ast.expr_without_parens(expr).(^ast.Array_Expr)
	return is_arr && arr != nil && len(arr.elements) == 0
}

// Collect `obj_id.this_type` and all inherited base `this_type`s into `out` (deduplicated).
// Note: for `.Reference` views created by `get_type_with_this_argument`, `obj.this_type` stores
// the replacement `thisArgument` rather than a declared polymorphic `this_type` parameter, so
// we only collect `obj.this_type` on non-Reference declarations.
@(private = "package")
_collect_hierarchy_this_types :: proc(
	c: ^Checker,
	obj_id: ct.Type_Id,
	out: ^[dynamic; 8]ct.Type_Id,
	depth: int = 0,
) {
	if depth >= 16 || obj_id == ct.TYPE_NONE || len(out) >= cap(out) {
		return
	}
	h := ct.store_header(&c.store, obj_id)
	if h == nil || h.kind != .Object {
		return
	}
	obj := ct.store_object(&c.store, obj_id)
	if obj == nil {
		return
	}
	if (.Reference not_in h.object_flags) && obj.this_type != ct.TYPE_NONE {
		dup := false
		for existing in out {
			if existing == obj.this_type {
				dup = true
				break
			}
		}
		if !dup && len(out) < cap(out) {
			append(out, obj.this_type)
		}
	}
	if (.Reference in h.object_flags) && obj.target != ct.TYPE_NONE {
		_collect_hierarchy_this_types(c, obj.target, out, depth + 1)
	}
	for bt in ct.object_base_types(&c.store, obj) {
		_collect_hierarchy_this_types(c, bt, out, depth + 1)
	}
}

// Wide collector (`cap == 32`) for deep diamond class/interface hierarchies (e.g. Zod v4).
@(private = "package")
_collect_hierarchy_this_types_wide :: proc(
	c: ^Checker,
	obj_id: ct.Type_Id,
	out: ^[dynamic; 32]ct.Type_Id,
	depth: int = 0,
) {
	if depth >= 16 || obj_id == ct.TYPE_NONE || len(out) >= cap(out) {
		return
	}
	h := ct.store_header(&c.store, obj_id)
	if h == nil || h.kind != .Object {
		return
	}
	obj := ct.store_object(&c.store, obj_id)
	if obj == nil {
		return
	}
	if (.Reference not_in h.object_flags) && obj.this_type != ct.TYPE_NONE {
		dup := false
		for existing in out {
			if existing == obj.this_type {
				dup = true
				break
			}
		}
		if !dup && len(out) < cap(out) {
			append(out, obj.this_type)
		}
	}
	if (.Reference in h.object_flags) && obj.target != ct.TYPE_NONE {
		_collect_hierarchy_this_types_wide(c, obj.target, out, depth + 1)
	}
	for bt in ct.object_base_types(&c.store, obj) {
		_collect_hierarchy_this_types_wide(c, bt, out, depth + 1)
	}
}

// Substitute any polymorphic `this_type` from `owner_obj_id`'s class/interface hierarchy with
// `receiver_t` on `prop` (fast zero-alloc skip when `prop` does not mention any `this_type`).
@(private = "file", require_results)
_instantiate_prop_this_types :: proc(
	c: ^Checker,
	prop: ct.Prop_Info,
	owner_obj_id: ct.Type_Id,
	receiver_t: ct.Type_Id,
) -> ct.Prop_Info {
	// Fast 1-bit skip when `owner_obj_id` is already known to have NO polymorphic `this`!
	owner_flags := ct.store_object_flags(&c.store, owner_obj_id)
	if (.Polymorphic_This_Checked in owner_flags) && (.Has_Polymorphic_This not_in owner_flags) {
		return prop
	}
	// O(1)-cached skip: `this_type` is a Type_Parameter, so any property type without free
	// type variables (primitives, literals, string[], non-generic objects/methods) can NEVER
	// mention a hierarchy `this_type` — skip scanning `owner_obj_id` completely!
	// Also check generic method call/construct signature type-parameter constraints (`<T extends this>`).
	has_r_tv := _type_may_mention_free_this_type(c, prop.type_id)
	has_w_tv := prop.write_type_id != ct.TYPE_NONE && _type_may_mention_free_this_type(c, prop.write_type_id)
	if !has_r_tv && !has_w_tv {
		return prop
	}
	// Compute & cache `.Polymorphic_This_Checked` / `.Has_Polymorphic_This` on `owner_obj_id`
	// once so the 99.5% of interfaces/classes without polymorphic `this` skip in 1 bit forever!
	if (.Polymorphic_This_Checked not_in owner_flags) && !_object_mentions_hierarchy_this(c, owner_obj_id) {
		return prop
	}
	this_tps: [dynamic; 32]ct.Type_Id
	_collect_hierarchy_this_types_wide(c, owner_obj_id, &this_tps)
	if len(this_tps) == 0 {
		return prop
	}
	// If all hierarchy this_types already equal receiver_t, nothing to substitute!
	if len(this_tps) == 1 && this_tps[0] == receiver_t {
		return prop
	}
	needs_r := has_r_tv && _type_contains_any_target(c, prop.type_id, this_tps[:], 0)
	needs_w := has_w_tv && _type_contains_any_target(c, prop.write_type_id, this_tps[:], 0)
	if !needs_r && !needs_w {
		return prop
	}
	targets: [32]ct.Type_Id = ---
	for i in 0 ..< len(this_tps) {
		targets[i] = receiver_t
	}
	mapper, err := ct.make_array_mapper(&c.store, this_tps[:], targets[:len(this_tps)])
	if err != nil || mapper == ct.MAPPER_ID_NONE {
		return prop
	}
	out := prop
	if needs_r {
		if rh := ct.store_header(&c.store, prop.type_id); rh != nil {
			rh.object_flags += {.Contains_Type_Variables_Computed, .Contains_Type_Variables}
		}
		out.type_id = instantiate_type(c, prop.type_id, mapper)
	}
	if needs_w {
		if wh := ct.store_header(&c.store, prop.write_type_id); wh != nil {
			wh.object_flags += {.Contains_Type_Variables_Computed, .Contains_Type_Variables}
		}
		out.write_type_id = instantiate_type(c, prop.write_type_id, mapper)
	}
	return out
}

// Fast check for whether `tid` could contain a free `this_type` — either directly via
// `could_contain_type_variables` OR inside a generic method's `sig.type_params` constraint/default
// (e.g. `check<TProp extends this>(prop: TProp): boolean`).
@(private = "file", require_results)
_type_may_mention_free_this_type :: proc(c: ^Checker, tid: ct.Type_Id) -> bool {
	if tid < ct.TYPE_FIRST_DYNAMIC {
		return false
	}
	if could_contain_type_variables(c, tid) {
		return true
	}
	h := ct.store_header(&c.store, tid)
	if h == nil || h.kind != .Object || (.Reference in h.object_flags) || (.Class in h.object_flags) || (.Interface in h.object_flags) {
		return false
	}
	obj := ct.store_object(&c.store, tid)
	if obj == nil {
		return false
	}
	for sid in ct.object_call_sigs(&c.store, obj) {
		if _sig_tparams_have_type_vars(c, sid) {
			return true
		}
	}
	for sid in ct.object_construct_sigs(&c.store, obj) {
		if _sig_tparams_have_type_vars(c, sid) {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_sig_tparams_have_type_vars :: proc(c: ^Checker, sid: ct.Sig_Id) -> bool {
	sig := ct.store_signature(&c.store, sid)
	if sig == nil || len(sig.type_params) == 0 {
		return false
	}
	for tp_id in sig.type_params {
		if tp := ct.store_type_param(&c.store, tp_id); tp != nil {
			if (tp.constraint != ct.TYPE_NONE && could_contain_type_variables(c, tp.constraint)) ||
				(tp.default_type != ct.TYPE_NONE && could_contain_type_variables(c, tp.default_type)) {
				return true
			}
		}
	}
	return false
}

@(private = "file", require_results)
_mapper_targets_contain_any_target :: proc(
	c: ^Checker,
	mapper_id: ct.Mapper_Id,
	targets: []ct.Type_Id,
	depth: int,
	visited: ^_Type_Visit_Set,
) -> bool {
	if mapper_id == ct.MAPPER_ID_NONE || depth >= 16 {
		return false
	}
	m_ptr := ct.store_mapper(&c.store, mapper_id)
	if m_ptr == nil {
		return false
	}
	m := m_ptr^
	switch m.kind {
	case .Identity:
		return false
	case .Simple:
		return _type_contains_any_target(c, ct.Type_Id(m.b), targets, depth + 1, visited)
	case .Array:
		tgts := ct.store_type_list(&c.store, ct.Type_List_Id(m.b))
		for t in tgts {
			if _type_contains_any_target(c, t, targets, depth + 1, visited) {
				return true
			}
		}
		return false
	case .Merged, .Composite:
		return _mapper_targets_contain_any_target(c, ct.Mapper_Id(m.a), targets, depth + 1, visited) ||
			_mapper_targets_contain_any_target(c, ct.Mapper_Id(m.b), targets, depth + 1, visited)
	}
	return false
}

@(private = "file", require_results)
_type_contains_any_target :: proc(
	c: ^Checker,
	tid: ct.Type_Id,
	targets: []ct.Type_Id,
	depth: int,
	visited: ^_Type_Visit_Set = nil,
) -> bool {
	if tid < ct.TYPE_FIRST_DYNAMIC || depth >= 16 {
		return false
	}
	for t in targets {
		if tid == t {
			return true
		}
	}
	h := ct.store_header(&c.store, tid)
	if h == nil {
		return false
	}
	#partial switch h.kind {
	case .Intrinsic, .Literal, .Unique_Symbol, .Type_Parameter:
		return false
	}
	local_v: _Type_Visit_Set = ---
	v := visited
	if v == nil {
		local_v.len = 0
		v = &local_v
	}
	if !_type_visit_enter(v, tid) {
		return false
	}
	#partial switch h.kind {
	case .Union:
		if u := ct.store_union(&c.store, tid); u != nil {
			for m in u.types {
				if _type_contains_any_target(c, m, targets, depth + 1, v) {
					return true
				}
			}
		}
	case .Intersection:
		if inter := ct.store_intersection(&c.store, tid); inter != nil {
			for m in inter.types {
				if _type_contains_any_target(c, m, targets, depth + 1, v) {
					return true
				}
			}
		}
	case .Tuple:
		if tup := ct.store_tuple(&c.store, tid); tup != nil {
			for el in tup.elem_types {
				if _type_contains_any_target(c, el, targets, depth + 1, v) {
					return true
				}
			}
		}
	case .Object:
		obj := ct.store_object(&c.store, tid)
		if obj == nil {
			return false
		}
		if .Reference in h.object_flags {
			for a in ct.object_type_args(&c.store, obj) {
				if _type_contains_any_target(c, a, targets, depth + 1, v) {
					return true
				}
			}
			return false
		}
		// Only inspect anonymous objects / callable method wrappers (not nominal classes/interfaces).
		if (.Class in h.object_flags) || (.Interface in h.object_flags) {
			return false
		}
		if (.Instantiated in h.object_flags) && (.Members_Resolved not_in h.object_flags) && obj.target != ct.TYPE_NONE {
			return _type_contains_any_target(c, obj.target, targets, depth + 1, v) ||
				_mapper_targets_contain_any_target(c, obj.mapper, targets, depth + 1, v)
		}
		for sid in ct.object_call_sigs(&c.store, obj) {
			if sig := ct.store_signature(&c.store, sid); sig != nil {
				for tp_id in sig.type_params {
					if tp := ct.store_type_param(&c.store, tp_id); tp != nil {
						if tp.constraint != ct.TYPE_NONE && _type_contains_any_target(c, tp.constraint, targets, depth + 1, v) {
							return true
						}
						if tp.default_type != ct.TYPE_NONE && _type_contains_any_target(c, tp.default_type, targets, depth + 1, v) {
							return true
						}
					}
				}
				if _type_contains_any_target(c, sig.return_type, targets, depth + 1, v) {
					return true
				}
				if sig.this_param != ct.TYPE_NONE && _type_contains_any_target(c, sig.this_param, targets, depth + 1, v) {
					return true
				}
				if sig.predicate.type_id != ct.TYPE_NONE && _type_contains_any_target(c, sig.predicate.type_id, targets, depth + 1, v) {
					return true
				}
				for p in sig.params {
					if _type_contains_any_target(c, p.type_id, targets, depth + 1, v) {
						return true
					}
				}
			}
		}
		for sid in ct.object_construct_sigs(&c.store, obj) {
			if sig := ct.store_signature(&c.store, sid); sig != nil {
				for tp_id in sig.type_params {
					if tp := ct.store_type_param(&c.store, tp_id); tp != nil {
						if tp.constraint != ct.TYPE_NONE && _type_contains_any_target(c, tp.constraint, targets, depth + 1, v) {
							return true
						}
						if tp.default_type != ct.TYPE_NONE && _type_contains_any_target(c, tp.default_type, targets, depth + 1, v) {
							return true
						}
					}
				}
				if _type_contains_any_target(c, sig.return_type, targets, depth + 1, v) {
					return true
				}
				for p in sig.params {
					if _type_contains_any_target(c, p.type_id, targets, depth + 1, v) {
						return true
					}
				}
			}
		}
		for p in ct.object_props(&c.store, obj) {
			if _type_contains_any_target(c, p.type_id, targets, depth + 1, v) {
				return true
			}
			if p.write_type_id != ct.TYPE_NONE && p.write_type_id != p.type_id &&
				_type_contains_any_target(c, p.write_type_id, targets, depth + 1, v) {
				return true
			}
		}
		for ii in ct.object_index_infos(&c.store, obj) {
			if _type_contains_any_target(c, ii.key_type, targets, depth + 1, v) ||
				_type_contains_any_target(c, ii.value_type, targets, depth + 1, v) {
				return true
			}
		}
	case .Index:
		if idx := ct.store_index_type(&c.store, tid); idx != nil {
			return _type_contains_any_target(c, idx.target, targets, depth + 1, v)
		}
	case .Indexed_Access:
		if ia := ct.store_indexed_access(&c.store, tid); ia != nil {
			return _type_contains_any_target(c, ia.object_type, targets, depth + 1, v) ||
				_type_contains_any_target(c, ia.index_type, targets, depth + 1, v)
		}
	case .Conditional:
		if cd := ct.store_conditional(&c.store, tid); cd != nil {
			if cd.mapper != ct.MAPPER_ID_NONE && _mapper_targets_contain_any_target(c, cd.mapper, targets, depth + 1, v) {
				return true
			}
			if _type_contains_any_target(c, cd.check_type, targets, depth + 1, v) ||
				_type_contains_any_target(c, cd.extends_type, targets, depth + 1, v) ||
				_type_contains_any_target(c, cd.true_type, targets, depth + 1, v) ||
				_type_contains_any_target(c, cd.false_type, targets, depth + 1, v) {
				return true
			}
			// Lazy AST branches (`true_type == TYPE_NONE || false_type == TYPE_NONE`): check
			// syntactically whether any target `this_type` is referenced inside `cd.decl`!
			if (cd.true_type == ct.TYPE_NONE || cd.false_type == ct.TYPE_NONE) && _has_real_decl(cd.decl) {
				for tgt in targets {
					if is_type_param_possibly_referenced(c, tgt, cd.decl) {
						return true
					}
				}
			}
			return false
		}
	case .Mapped:
		if md := ct.store_mapped(&c.store, tid); md != nil {
			if md.mapper != ct.MAPPER_ID_NONE && _mapper_targets_contain_any_target(c, md.mapper, targets, depth + 1, v) {
				return true
			}
			return _type_contains_any_target(c, md.constraint_type, targets, depth + 1, v) ||
				(md.name_type != ct.TYPE_NONE && _type_contains_any_target(c, md.name_type, targets, depth + 1, v)) ||
				_type_contains_any_target(c, md.template_type, targets, depth + 1, v)
		}
	case .Template_Literal:
		if tpl := ct.store_template_literal(&c.store, tid); tpl != nil {
			for et in tpl.types {
				if _type_contains_any_target(c, et, targets, depth + 1, v) {
					return true
				}
			}
		}
	case .String_Mapping:
		if sm := ct.store_string_mapping(&c.store, tid); sm != nil {
			return _type_contains_any_target(c, sm.target, targets, depth + 1, v)
		}
	case .Substitution:
		if sub := ct.store_substitution(&c.store, tid); sub != nil {
			return _type_contains_any_target(c, sub.base_type, targets, depth + 1, v) ||
				(sub.constraint != ct.TYPE_NONE && _type_contains_any_target(c, sub.constraint, targets, depth + 1, v))
		}
	}
	return false
}

// O(1) 1-bit hot-path test for whether nominal class/interface `target` mentions any
// polymorphic `this_type` from its hierarchy in its resolved members.
@(private = "file", require_results)
_object_has_polymorphic_this :: #force_inline proc(c: ^Checker, target: ct.Type_Id) -> bool {
	if target < ct.TYPE_FIRST_DYNAMIC {
		return false
	}
	flags := ct.store_object_flags(&c.store, target)
	if .Polymorphic_This_Checked in flags {
		return .Has_Polymorphic_This in flags
	}
	return _object_mentions_hierarchy_this(c, target)
}

// Fast cached check: returns true iff nominal class/interface `target` (whose members are resolved)
// mentions any polymorphic `this_type` from its hierarchy in any property, signature, or index info.
// Cached directly on `Type_Header.object_flags` (`.Polymorphic_This_Checked` / `.Has_Polymorphic_This`)
// so 99.5% of interfaces/classes short-circuit in a single bit test!
@(private = "file", require_results)
_object_mentions_hierarchy_this :: proc(c: ^Checker, target: ct.Type_Id) -> bool {
	if target < ct.TYPE_FIRST_DYNAMIC {
		return false
	}
	th := ct.store_header(&c.store, target)
	tobj := ct.store_object(&c.store, target)
	if th == nil || tobj == nil || th.kind != .Object {
		return false
	}
	if .Polymorphic_This_Checked in th.object_flags {
		return .Has_Polymorphic_This in th.object_flags
	}
	// Resolve `target`'s members if not currently mid-resolution so we can accurately cache
	// `false` for flat interfaces/classes (`Entity`, `User`) without creating spurious views!
	if (.Members_Resolved not_in th.object_flags) && (.Members_Resolving not_in th.object_flags) {
		ensure_object_members_resolved(c, target)
		th = ct.store_header(&c.store, target)
		tobj = ct.store_object(&c.store, target)
		if th == nil || tobj == nil {
			return false
		}
		if .Polymorphic_This_Checked in th.object_flags {
			return .Has_Polymorphic_This in th.object_flags
		}
	}
	if .Members_Resolved not_in th.object_flags {
		return tobj.this_type != ct.TYPE_NONE
	}
	// Quick pre-scan before zeroing `this_tps: [dynamic; 32]`: 99% of flat non-generic
	// interfaces/classes (`Entity`, `User`) have zero members containing any type variables!
	has_any_tv := false
	for p in ct.object_props(&c.store, tobj) {
		if _type_may_mention_free_this_type(c, p.type_id) ||
			(p.write_type_id != ct.TYPE_NONE && p.write_type_id != p.type_id && _type_may_mention_free_this_type(c, p.write_type_id)) {
			has_any_tv = true
			break
		}
	}
	if !has_any_tv {
		for sid in ct.object_call_sigs(&c.store, tobj) {
			if _sig_tparams_have_type_vars(c, sid) {
				has_any_tv = true
				break
			}
			if sig := ct.store_signature(&c.store, sid); sig != nil {
				if (sig.this_param != ct.TYPE_NONE && could_contain_type_variables(c, sig.this_param)) ||
					could_contain_type_variables(c, sig.return_type) ||
					(sig.predicate.type_id != ct.TYPE_NONE && could_contain_type_variables(c, sig.predicate.type_id)) {
					has_any_tv = true
					break
				}
				for prm in sig.params {
					if could_contain_type_variables(c, prm.type_id) {
						has_any_tv = true
						break
					}
				}
				if has_any_tv {
					break
				}
			}
		}
	}
	if !has_any_tv {
		for sid in ct.object_construct_sigs(&c.store, tobj) {
			if _sig_tparams_have_type_vars(c, sid) {
				has_any_tv = true
				break
			}
			if sig := ct.store_signature(&c.store, sid); sig != nil {
				if could_contain_type_variables(c, sig.return_type) {
					has_any_tv = true
					break
				}
				for prm in sig.params {
					if could_contain_type_variables(c, prm.type_id) {
						has_any_tv = true
						break
					}
				}
				if has_any_tv {
					break
				}
			}
		}
	}
	if !has_any_tv {
		for ii in ct.object_index_infos(&c.store, tobj) {
			if could_contain_type_variables(c, ii.key_type) || could_contain_type_variables(c, ii.value_type) {
				has_any_tv = true
				break
			}
		}
	}
	if !has_any_tv {
		if h_done := ct.store_header(&c.store, target); h_done != nil {
			h_done.object_flags += {.Polymorphic_This_Checked}
		}
		return false
	}

	this_tps: [dynamic; 32]ct.Type_Id
	_collect_hierarchy_this_types_wide(c, target, &this_tps)
	if len(this_tps) == 0 {
		if h_done := ct.store_header(&c.store, target); h_done != nil {
			h_done.object_flags += {.Polymorphic_This_Checked}
		}
		return false
	}
	tobj = ct.store_object(&c.store, target)
	if tobj == nil {
		return false
	}
	found := false
	for p in ct.object_props(&c.store, tobj) {
		if _type_may_mention_free_this_type(c, p.type_id) && _type_contains_any_target(c, p.type_id, this_tps[:], 0) {
			found = true
			break
		}
		if p.write_type_id != ct.TYPE_NONE && p.write_type_id != p.type_id &&
			_type_may_mention_free_this_type(c, p.write_type_id) &&
			_type_contains_any_target(c, p.write_type_id, this_tps[:], 0) {
			found = true
			break
		}
	}
	if !found {
		for sid in ct.object_call_sigs(&c.store, tobj) {
			if sig := ct.store_signature(&c.store, sid); sig != nil {
				for tp_id in sig.type_params {
					if tp := ct.store_type_param(&c.store, tp_id); tp != nil {
						if (tp.constraint != ct.TYPE_NONE && could_contain_type_variables(c, tp.constraint) && _type_contains_any_target(c, tp.constraint, this_tps[:], 0)) ||
							(tp.default_type != ct.TYPE_NONE && could_contain_type_variables(c, tp.default_type) && _type_contains_any_target(c, tp.default_type, this_tps[:], 0)) {
							found = true
							break
						}
					}
				}
				if found {
					break
				}
				if (sig.this_param != ct.TYPE_NONE && could_contain_type_variables(c, sig.this_param) && _type_contains_any_target(c, sig.this_param, this_tps[:], 0)) ||
					(could_contain_type_variables(c, sig.return_type) && _type_contains_any_target(c, sig.return_type, this_tps[:], 0)) ||
					(sig.predicate.type_id != ct.TYPE_NONE && could_contain_type_variables(c, sig.predicate.type_id) && _type_contains_any_target(c, sig.predicate.type_id, this_tps[:], 0)) {
					found = true
					break
				}
				for prm in sig.params {
					if could_contain_type_variables(c, prm.type_id) && _type_contains_any_target(c, prm.type_id, this_tps[:], 0) {
						found = true
						break
					}
				}
				if found {
					break
				}
			}
		}
	}
	if !found {
		for sid in ct.object_construct_sigs(&c.store, tobj) {
			if sig := ct.store_signature(&c.store, sid); sig != nil {
				for tp_id in sig.type_params {
					if tp := ct.store_type_param(&c.store, tp_id); tp != nil {
						if (tp.constraint != ct.TYPE_NONE && could_contain_type_variables(c, tp.constraint) && _type_contains_any_target(c, tp.constraint, this_tps[:], 0)) ||
							(tp.default_type != ct.TYPE_NONE && could_contain_type_variables(c, tp.default_type) && _type_contains_any_target(c, tp.default_type, this_tps[:], 0)) {
							found = true
							break
						}
					}
				}
				if found {
					break
				}
				if could_contain_type_variables(c, sig.return_type) && _type_contains_any_target(c, sig.return_type, this_tps[:], 0) {
					found = true
					break
				}
				for prm in sig.params {
					if could_contain_type_variables(c, prm.type_id) && _type_contains_any_target(c, prm.type_id, this_tps[:], 0) {
						found = true
						break
					}
				}
				if found {
					break
				}
			}
		}
	}
	if !found {
		for ii in ct.object_index_infos(&c.store, tobj) {
			if (could_contain_type_variables(c, ii.key_type) && _type_contains_any_target(c, ii.key_type, this_tps[:], 0)) ||
				(could_contain_type_variables(c, ii.value_type) && _type_contains_any_target(c, ii.value_type, this_tps[:], 0)) {
				found = true
				break
			}
		}
	}
	if h_done := ct.store_header(&c.store, target); h_done != nil {
		h_done.object_flags += {.Polymorphic_This_Checked}
		if found {
			h_done.object_flags += {.Has_Polymorphic_This}
		}
	}
	return found
}

// Mirror `tsgo`'s `getTypeWithThisArgument(t, thisArgument)`: produce a view of `type_id`
// (generic `Type_Reference`, class/interface, or intersection thereof) where polymorphic `this`
// parameters in `type_id`'s hierarchy are bound to `this_arg` instead of `type_id` itself.
// Used on generic type-argument constraint checks, default constraint checks, and `extends`/`implements`.
@(private = "package", require_results)
get_type_with_this_argument :: proc(
	c: ^Checker,
	type_id: ct.Type_Id,
	this_arg: ct.Type_Id,
	depth: int = 0,
) -> ct.Type_Id {
	if c == nil || type_id < ct.TYPE_FIRST_DYNAMIC || depth >= 8 {
		return type_id
	}
	h := ct.store_header(&c.store, type_id)
	if h == nil {
		return type_id
	}
	if h.kind == .Intersection {
		inter := ct.store_intersection(&c.store, type_id)
		if inter == nil || len(inter.types) == 0 {
			return type_id
		}
		m_stack: [8]ct.Type_Id = ---
		members, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
		if len(members) != len(inter.types) {
			return type_id
		}
		defer if m_heap {
			delete(members, c.heap_alloc)
		}
		changed := false
		for m, i in members {
			nm := get_type_with_this_argument(c, m, this_arg, depth + 1)
			if nm != m {
				members[i] = nm
				changed = true
			}
		}
		if !changed {
			return type_id
		}
		res, err := ct.make_intersection(&c.store, members)
		return res if err == nil else type_id
	}
	if h.kind != .Object {
		return type_id
	}
	obj := ct.store_object(&c.store, type_id)
	if obj == nil {
		return type_id
	}

	is_ref := .Reference in h.object_flags
	target := obj.target if (is_ref && obj.target != ct.TYPE_NONE) else type_id
	th := ct.store_header(&c.store, target)
	tobj := ct.store_object(&c.store, target)
	if th == nil || tobj == nil {
		return type_id
	}
	// Anonymous objects without a class/interface target have no polymorphic `this_type`.
	if !is_ref && (.Class not_in th.object_flags) && (.Interface not_in th.object_flags) {
		return type_id
	}

	// O(1)-cached skip: if `target` does not mention any polymorphic `this_type` in its
	// resolved members, substituting `thisArgument` is a guaranteed identity no-op!
	if !_object_has_polymorphic_this(c, target) {
		return type_id
	}
	// Re-fetch `obj`, `th`, `tobj` because `_object_mentions_hierarchy_this` may have resolved
	// `target`'s members and grown `c.store.headers` / `c.store.objects`!
	obj = ct.store_object(&c.store, type_id)
	th = ct.store_header(&c.store, target)
	tobj = ct.store_object(&c.store, target)
	if obj == nil || th == nil || tobj == nil {
		return type_id
	}

	eff_this := this_arg if this_arg != ct.TYPE_NONE else tobj.this_type
	if eff_this == ct.TYPE_NONE {
		return type_id
	}
	if cached_view, hit := _steady_pair_map_get(&c.variance_cache.this_arg_cache, u32(type_id), u32(eff_this)); hit {
		return cached_view
	}
	if is_ref {
		cur_this := obj.this_type if obj.this_type != ct.TYPE_NONE else type_id
		if cur_this == eff_this {
			return type_id
		}
		target_sym := th.symbol
		target_name := tobj.name
		targs_list := obj.type_args
		view_flags := ct.Object_Flags{.Reference}
		if targs_list != ct.TYPE_LIST_NONE {
			view_flags |= {.Instantiated}
		}
		view_id, v_err := ct.make_object_type(&c.store, view_flags, target_sym, target_name)
		if v_err != nil {
			return type_id
		}
		vobj := ct.store_object(&c.store, view_id)
		vobj.target = target
		vobj.type_args = targs_list
		vobj.this_type = eff_this
		if (.Base_Types_Resolved in ct.store_object_flags(&c.store, target)) ||
			(.Members_Resolved in ct.store_object_flags(&c.store, target)) {
			_ = _get_or_create_ref_mapper(c, view_id, target)
		}
		_steady_pair_map_put(&c.variance_cache.this_arg_cache, u32(type_id), u32(eff_this), view_id)
		return view_id
	}

	// Non-reference class/interface: if `eff_this` already matches its sole `this_type`, no-op.
	if tobj.this_type == eff_this && len(ct.object_base_types(&c.store, tobj)) == 0 {
		return type_id
	}
	target_sym := th.symbol
	target_name := tobj.name
	tparams_list := tobj.type_params
	view_flags := ct.Object_Flags{.Reference}
	if tparams_list != ct.TYPE_LIST_NONE {
		view_flags |= {.Instantiated}
	}
	view_id, v_err := ct.make_object_type(&c.store, view_flags, target_sym, target_name)
	if v_err != nil {
		return type_id
	}
	vobj := ct.store_object(&c.store, view_id)
	vobj.target = target
	vobj.type_args = tparams_list
	vobj.this_type = eff_this
	if (.Base_Types_Resolved in ct.store_object_flags(&c.store, target)) ||
		(.Members_Resolved in ct.store_object_flags(&c.store, target)) {
		_ = _get_or_create_ref_mapper(c, view_id, target)
	}
	_steady_pair_map_put(&c.variance_cache.this_arg_cache, u32(type_id), u32(eff_this), view_id)
	return view_id
}

// When checking `class C implements I` or `interface D extends B`, substitute `I`/`B`'s
// polymorphic `this` directly from its target declaration with `replacement_this` (WITHOUT
// prematurely baking `I`'s `this` to `I` itself first!).
@(private = "package", require_results)
_instantiate_interface_this_for_implements :: proc(
	c: ^Checker,
	iface_t: ct.Type_Id,
	replacement_this: ct.Type_Id,
) -> ct.Type_Id {
	if iface_t == ct.TYPE_NONE || replacement_this == ct.TYPE_NONE {
		return iface_t
	}
	return get_type_with_this_argument(c, iface_t, replacement_this)
}

// Fallback alias resolution for wildcard ambient modules (e.g. `declare module "*.css"`).
@(private = "file", require_results)
_resolve_wildcard_ambient_alias :: proc(
	c: ^Checker,
	sym: ^binder.Check_Symbol,
) -> (binder.Symbol_Id, bool) {
	if c == nil || c.prog == nil || sym == nil {
		return binder.SYMBOL_ID_NONE, false
	}
	ainfo := binder.symbol_alias_info(c.pb, sym)
	if ainfo == nil || len(ainfo.specifier) == 0 {
		return binder.SYMBOL_ID_NONE, false
	}
	_, amb_sym, ok := program.program_match_ambient_module(c.prog, ainfo.specifier)
	if !ok || amb_sym == binder.SYMBOL_ID_NONE {
		return binder.SYMBOL_ID_NONE, false
	}
	#partial switch ainfo.kind {
	case .Namespace_Import, .Namespace_Export, .Require_Import:
		return amb_sym, true
	case .Named_Import, .Default_Import, .Re_Export:
		mod := binder.get_symbol(c.pb, amb_sym)
		if mod != nil && mod.exports != binder.SYMBOL_TABLE_ID_NONE && ainfo.export_name != str.ATOM_NONE {
			if exp_id, found := binder.symbol_table_pool_get(&c.pb.tables, mod.exports, ainfo.export_name); found {
				return binder.get_canonical_symbol(c.pb, exp_id), true
			}
			if ainfo.kind == .Default_Import && (c.opts.es_module_interop || c.opts.allow_synthetic_default_imports) {
				if eq_atom, eq_ok := lookup_pb_atom(c, "export="); eq_ok {
					if eq_sym, eq_found := binder.symbol_table_pool_get(&c.pb.tables, mod.exports, eq_atom); eq_found {
						if resolved, r_ok := _resolve_alias(c, eq_sym); r_ok {
							return resolved, true
						}
						return binder.get_canonical_symbol(c.pb, eq_sym), true
					}
				}
				return binder.get_canonical_symbol(c.pb, amb_sym), true
			}
		}
	}
	return binder.SYMBOL_ID_NONE, false
}

// =============================================================================
// Shorthand Ambient Module & Circular Implicit-Any Helpers
// =============================================================================

@(private = "file", require_results)
_inspect_ambient_module_shorthand :: proc(c: ^Checker, sym: ^binder.Check_Symbol) -> (has_shorthand: bool, has_body: bool) {
	if c == nil || sym == nil || (sym.flags & binder.SYMBOL_MODULE_MASK) == {} || !binder.symbol_has_decls(sym) {
		return false, false
	}
	it := binder.symbol_decl_iter(c.pb, sym)
	for ref in binder.symbol_decl_next(&it) {
		f := binder.get_file(c.pb, ref.file)
		if f == nil || int(ref.node) >= len(f.nodes) {
			continue
		}
		md, is_md := f.nodes[ref.node].(^ast.Ts_Module_Declaration)
		if !is_md || md == nil {
			continue
		}
		if md.body == nil {
			has_shorthand = true
		} else {
			has_body = true
		}
	}
	return has_shorthand, has_body
}

@(private = "file", require_results)
_is_pure_shorthand_ambient_module :: proc(c: ^Checker, sym: ^binder.Check_Symbol) -> bool {
	has_shorthand, has_body := _inspect_ambient_module_shorthand(c, sym)
	return has_shorthand && !has_body
}

@(private = "file", require_results)
_alias_targets_shorthand_ambient_module :: proc(c: ^Checker, sym_in: ^binder.Check_Symbol) -> bool {
	if c == nil || sym_in == nil {
		return false
	}
	cur := sym_in
	for _ in 0 ..< 8 {
		ainfo := binder.symbol_alias_info(c.pb, cur)
		if ainfo == nil || len(ainfo.specifier) == 0 {
			return false
		}
		// Check exact ambient module or wildcard ambient module match.
		amb_sym := binder.get_ambient_module(c.pb, ainfo.specifier)
		if amb_sym == binder.SYMBOL_ID_NONE && c.prog != nil {
			if _, matched_sym, ok := program.program_match_ambient_module(c.prog, ainfo.specifier); ok {
				amb_sym = matched_sym
			}
		}
		if amb_sym != binder.SYMBOL_ID_NONE {
			if amb := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, amb_sym)); amb != nil {
				has_shorthand, _ := _inspect_ambient_module_shorthand(c, amb)
				if has_shorthand {
					return true
				}
			}
		}
		// Follow chained re-exports (`export { x } from "jquery"` -> `import { x } from "./reExportX"`).
		if ainfo.file != binder.FILE_ID_NONE && ainfo.export_name != str.ATOM_NONE {
			if target_fid, ok := binder.program_binder_get_module_edge(c.pb, ainfo.file, ainfo.specifier); ok {
				if exp_sym, amb := binder.resolve_module_export(c.pb, target_fid, ainfo.export_name, emit_diag = false); !amb && exp_sym != binder.SYMBOL_ID_NONE {
					next_sym := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, exp_sym))
					if next_sym != nil && next_sym != cur && (.Alias in next_sym.flags) {
						cur = next_sym
						continue
					}
				}
			}
		}
		break
	}
	return false
}

@(private = "file", require_results)
_is_ambient_symbol :: proc(c: ^Checker, sym_id: binder.Symbol_Id) -> bool {
	if sym_id == binder.SYMBOL_ID_NONE {
		return false
	}
	sym := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, sym_id))
	if sym == nil {
		return false
	}
	if .Ambient in sym.flags {
		return true
	}
	if binder.symbol_has_decls(sym) {
		ref := binder.symbol_first_decl(sym)
		if f := binder.get_file(c.pb, ref.file); f != nil && f.is_declaration_file {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_should_emit_circular_var_implicit_any :: proc(c: ^Checker, sym: ^binder.Check_Symbol) -> bool {
	if sym == nil || !binder.symbol_has_decls(sym) {
		return false
	}
	decl_ref := sym.value_declaration
	if decl_ref == binder.NODE_REF_NONE {
		decl_ref = binder.symbol_first_decl(sym)
	}
	if decl_ref == binder.NODE_REF_NONE || _is_js_file_id(c, decl_ref.file) {
		return false
	}
	f := binder.get_file(c.pb, decl_ref.file)
	if f == nil || int(decl_ref.node) >= len(f.nodes) {
		return false
	}
	// Emit TS7022/TS7023 for circular `for-of` loop variables (`for (var v of v)` or
	// `for (var v of new Iter)` where `Iter`'s unannotated `[Symbol.iterator]`/`next` returns `v`).
	if d, is_vd := f.nodes[decl_ref.node].(^ast.Variable_Declarator); is_vd && d != nil && d.type_annotation == nil {
		if parent_id := f.parents[d.id]; parent_id != syntax.NODE_ID_NONE && int(parent_id) < len(f.nodes) {
			if vd, ok := f.nodes[parent_id].(^ast.Variable_Declaration); ok && vd != nil {
				if gp_id := f.parents[vd.id]; gp_id != syntax.NODE_ID_NONE && int(gp_id) < len(f.nodes) {
					if _, is_for_of := f.nodes[gp_id].(^ast.For_Of_Stmt); is_for_of {
						return true
					}
				}
			}
		}
	}
	return false
}

@(private = "file")
_emit_circular_implicit_any_diag :: proc(c: ^Checker, sym: ^binder.Check_Symbol, reason: string) {
	if sym == nil || !binder.symbol_has_decls(sym) {
		return
	}
	ref := sym.value_declaration
	if ref == binder.NODE_REF_NONE {
		ref = binder.symbol_first_decl(sym)
	}
	f := binder.get_file(c.pb, ref.file)
	if f == nil || int(ref.node) >= len(f.nodes) {
		return
	}
	span := ast.node_span(f.nodes[ref.node])
	emit_diag(c, ref.file, span, diag.DIAG_T_IMPLICIT_ANY, reason, "type annotation", atom_str(c, sym.name))
}

@(private = "file")
_check_circular_class_prop_inits :: proc(c: ^Checker, props: []_Deferred_Class_Prop) {
	n := len(props)
	if n == 0 || n > 64 {
		return
	}
	// Build adjacency bitmask: `deps[i]` has bit `j` set iff `props[i].value` directly references `this.<props[j]>`.
	deps: [64]u64
	for i in 0 ..< n {
		if _is_js_file_id(c, props[i].file_id) {
			continue
		}
		_collect_this_prop_deps(c, props[i].value, props, &deps[i])
	}
	for i in 0 ..< n {
		if deps[i] == 0 {
			continue
		}
		// Reachability check: can `i` reach `i` through `deps`?
		visited: u64 = 0
		frontier := deps[i]
		for frontier != 0 {
			if (frontier & (u64(1) << u64(i))) != 0 {
				emit_diag(c, props[i].file_id, props[i].span, diag.DIAG_T_IMPLICIT_ANY, "circular_member_implicit_any", "type annotation", atom_str(c, props[i].name))
				break
			}
			next_frontier: u64 = 0
			for j in 0 ..< n {
				bit := u64(1) << u64(j)
				if (frontier & bit) != 0 && (visited & bit) == 0 {
					visited |= bit
					next_frontier |= deps[j]
				}
			}
			frontier = next_frontier & ~visited
		}
	}
}

@(private = "file")
_collect_this_prop_deps :: proc(c: ^Checker, expr: ast.Expr, props: []_Deferred_Class_Prop, mask: ^u64) {
	if expr == nil {
		return
	}
	#partial switch e in expr {
	case ^ast.Paren_Expr:
		if e != nil { _collect_this_prop_deps(c, e.expression, props, mask) }
	case ^ast.Private_Field_Expr:
		if e != nil && e.field != nil {
			if _, is_this := ast.expr_without_parens(e.object).(^ast.This_Expr); is_this {
				atom := _private_field_name_atom(c, e.field.name)
				for p, j in props {
					if p.name == atom {
						mask^ |= u64(1) << u64(j)
						break
					}
				}
			}
			_collect_this_prop_deps(c, e.object, props, mask)
		}
	case ^ast.Static_Member_Expr:
		if e != nil {
			if _, is_this := ast.expr_without_parens(e.object).(^ast.This_Expr); is_this {
				atom := intern_str(c, e.property.name)
				for p, j in props {
					if p.name == atom {
						mask^ |= u64(1) << u64(j)
						break
					}
				}
			}
			_collect_this_prop_deps(c, e.object, props, mask)
		}
	case ^ast.Computed_Member_Expr:
		if e != nil {
			if _, is_this := ast.expr_without_parens(e.object).(^ast.This_Expr); is_this {
				if sl, is_sl := ast.expr_without_parens(e.expression).(^ast.String_Literal); is_sl && sl != nil {
					atom := intern_str(c, string(sl.value))
					for p, j in props {
						if p.name == atom {
							mask^ |= u64(1) << u64(j)
							break
						}
					}
				}
			}
			_collect_this_prop_deps(c, e.object, props, mask)
			_collect_this_prop_deps(c, e.expression, props, mask)
		}
	case ^ast.Binary_Expr:
		if e != nil {
			_collect_this_prop_deps(c, e.left, props, mask)
			_collect_this_prop_deps(c, e.right, props, mask)
		}
	case ^ast.Logical_Expr:
		if e != nil {
			_collect_this_prop_deps(c, e.left, props, mask)
			_collect_this_prop_deps(c, e.right, props, mask)
		}
	case ^ast.Conditional_Expr:
		if e != nil {
			_collect_this_prop_deps(c, e.test, props, mask)
			_collect_this_prop_deps(c, e.consequent, props, mask)
			_collect_this_prop_deps(c, e.alternate, props, mask)
		}
	case ^ast.Unary_Expr:
		if e != nil { _collect_this_prop_deps(c, e.argument, props, mask) }
	case ^ast.Call_Expr:
		if e != nil {
			_collect_this_prop_deps(c, e.callee, props, mask)
			for arg in e.arguments {
				if sp_el, is_sp := arg.(^ast.Spread_Element); is_sp {
					if sp_el != nil {
						_collect_this_prop_deps(c, sp_el.argument, props, mask)
					}
				} else if ae, ok := ast.argument_as_expr(arg); ok {
					_collect_this_prop_deps(c, ae, props, mask)
				}
			}
		}
	case ^ast.Array_Expr:
		if e != nil {
			for el in e.elements {
				if sp_el, is_sp := el.(^ast.Spread_Element); is_sp {
					if sp_el != nil {
						_collect_this_prop_deps(c, sp_el.argument, props, mask)
					}
				} else if ee, ok := ast.array_elem_as_expr(el); ok {
					_collect_this_prop_deps(c, ee, props, mask)
				}
			}
		}
	case ^ast.Object_Expr:
		if e != nil {
			for item in e.properties {
				#partial switch pk in item {
				case ^ast.Object_Property:
					if pk != nil {
						_collect_this_prop_deps(c, pk.value, props, mask)
					}
				case ^ast.Spread_Element:
					if pk != nil {
						_collect_this_prop_deps(c, pk.argument, props, mask)
					}
				}
			}
		}
	case ^ast.Ts_As_Expr:
		if e != nil { _collect_this_prop_deps(c, e.expression, props, mask) }
	case ^ast.Ts_Satisfies_Expr:
		if e != nil { _collect_this_prop_deps(c, e.expression, props, mask) }
	case ^ast.Ts_Non_Null_Expr:
		if e != nil { _collect_this_prop_deps(c, e.expression, props, mask) }
	case ^ast.Ts_Type_Assertion:
		if e != nil { _collect_this_prop_deps(c, e.expression, props, mask) }
	// Do NOT descend into Function_Node / Arrow_Function_Expr / Class_Node (deferred execution).
	}
}

// TS2411 / TS2413: validate static index signatures on a class constructor type.
@(private = "file")
_check_static_index_signature_compat :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	ctor_obj_id: ct.Type_Id,
	fallback_span: sp.Span,
) {
	if c.diags == nil {
		return
	}
	obj := ct.store_object(&c.store, ctor_obj_id)
	if obj == nil {
		return
	}
	idxs_raw := ct.object_index_infos(&c.store, obj)
	if len(idxs_raw) == 0 {
		return
	}
	idxs_stack: [4]ct.Index_Info = ---
	idxs, idxs_heap := _stack_or_heap_copy(idxs_raw, idxs_stack[:], c.heap_alloc)
	defer if idxs_heap {
		delete(idxs, c.heap_alloc)
	}
	str_val := ct.TYPE_NONE
	num_val := ct.TYPE_NONE
	num_decl := binder.NODE_REF_NONE
	for ii in idxs {
		if ii.key_type == ct.TYPE_STRING {
			str_val = ii.value_type
		} else if ii.key_type == ct.TYPE_NUMBER {
			num_val = ii.value_type
			num_decl = ii.decl
		}
	}
	// TS2413: `number` static index type must be assignable to `string` static index type.
	if str_val != ct.TYPE_NONE && num_val != ct.TYPE_NONE {
		if !is_type_assignable_to(c, num_val, str_val) {
			err_span := fallback_span
			if num_decl.file == file_id {
				if f := binder.get_file(c.pb, file_id); f != nil && int(num_decl.node) < len(f.nodes) {
					err_span = ast.node_span(f.nodes[num_decl.node])
				}
			}
			emit_assign_error(c, file_id, err_span, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, num_val, str_val, "index_signature_incompatible")
		}
	}
	// TS2411: own static properties must be assignable to static index signatures.
	props_stack: [16]ct.Prop_Info = ---
	props, props_heap := _stack_or_heap_copy(ct.object_props(&c.store, ct.store_object(&c.store, ctor_obj_id)), props_stack[:], c.heap_alloc)
	defer if props_heap {
		delete(props, c.heap_alloc)
	}
	for p in props {
		if (.Inherited in p.flags) || (.Private in p.flags) {
			continue
		}
		kstr := atom_str(c, p.name)
		if len(kstr) > 0 && kstr[0] == '#' {
			continue
		}
		key_t := _index_key_type_for_prop_name(c, p.name)
		target_t := ct.TYPE_NONE
		if key_t == ct.TYPE_NUMBER && num_val != ct.TYPE_NONE {
			target_t = num_val
		} else if (key_t == ct.TYPE_STRING || key_t == ct.TYPE_NUMBER) && str_val != ct.TYPE_NONE {
			target_t = str_val
		}
		if target_t == ct.TYPE_NONE || target_t == ct.TYPE_ANY {
			continue
		}
		if !is_type_assignable_to(c, p.type_id, target_t) {
			err_span := fallback_span
			if p.decl.file == file_id {
				if f := binder.get_file(c.pb, file_id); f != nil && int(p.decl.node) < len(f.nodes) {
					err_span = ast.node_span(f.nodes[p.decl.node])
				}
			}
			emit_assign_error(c, file_id, err_span, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, p.type_id, target_t, "property_not_assignable_to_index")
		}
	}
}

@(private = "file")
_Static_Field_Pos :: struct {
	name:  str.Atom,
	start: u32,
}

// TS2729: flag synchronous static field initializers that read a static field declared later.
@(private = "file")
_check_static_field_init_order :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	cls: ^ast.Class_Node,
	cls_name: str.Atom,
) {
	if c.diags == nil || cls == nil || cls.body == nil {
		return
	}
	fields_stack: [16]_Static_Field_Pos = ---
	fields_len := 0
	for elem in cls.body.body {
		#partial switch el in elem {
		case ^ast.Property_Definition:
			if el != nil && (.Static in el.flags) && fields_len < len(fields_stack) {
				if k, ok := _property_key_atom(c, file_id, el.key, .Computed in el.flags); ok {
					fields_stack[fields_len] = _Static_Field_Pos{name = k, start = el.span.start}
					fields_len += 1
				}
			}
		case ^ast.Accessor_Property:
			if el != nil && (.Static in el.flags) && fields_len < len(fields_stack) {
				if k, ok := _property_key_atom(c, file_id, el.key, .Computed in el.flags); ok {
					fields_stack[fields_len] = _Static_Field_Pos{name = k, start = el.span.start}
					fields_len += 1
				}
			}
		}
	}
	if fields_len < 2 {
		return
	}
	cls_name_str := atom_str(c, cls_name) if cls_name != str.ATOM_NONE else ""
	for elem in cls.body.body {
		init_expr: ast.Expr
		init_pos: u32
		#partial switch el in elem {
		case ^ast.Property_Definition:
			if el != nil && (.Static in el.flags) && el.value != nil {
				init_expr = el.value
				init_pos = el.span.start
			}
		case ^ast.Accessor_Property:
			if el != nil && (.Static in el.flags) && el.value != nil {
				init_expr = el.value
				init_pos = el.span.start
			}
		}
		if init_expr == nil {
			continue
		}
		_scan_expr_for_later_static_field(c, file_id, init_expr, init_pos, cls_name_str, fields_stack[:fields_len])
	}
}

@(private = "file")
_scan_expr_for_later_static_field :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	expr: ast.Expr,
	cur_pos: u32,
	cls_name: string,
	fields: []_Static_Field_Pos,
) {
	if expr == nil {
		return
	}
	#partial switch e in expr {
	case ^ast.Paren_Expr:
		if e != nil { _scan_expr_for_later_static_field(c, file_id, e.expression, cur_pos, cls_name, fields) }
	case ^ast.Static_Member_Expr:
		if e != nil {
			is_self := false
			obj := ast.expr_without_parens(e.object)
			if _, is_this := obj.(^ast.This_Expr); is_this {
				is_self = true
			} else if id, is_id := obj.(^ast.Ident_Ref); is_id && id != nil && len(cls_name) > 0 && id.name == cls_name {
				is_self = true
			}
			if is_self {
				prop_atom := intern_str(c, e.property.name)
				for f in fields {
					if f.name == prop_atom && f.start > cur_pos {
						emit_diag(c, file_id, e.property.span, diag.DIAG_T_DEFINITE_ASSIGNMENT, "static_prop_used_before_init", "initialized property", e.property.name)
						break
					}
				}
			}
			_scan_expr_for_later_static_field(c, file_id, e.object, cur_pos, cls_name, fields)
		}
	case ^ast.Private_Field_Expr:
		if e != nil && e.field != nil {
			is_self := false
			obj := ast.expr_without_parens(e.object)
			if _, is_this := obj.(^ast.This_Expr); is_this {
				is_self = true
			} else if id, is_id := obj.(^ast.Ident_Ref); is_id && id != nil && len(cls_name) > 0 && id.name == cls_name {
				is_self = true
			}
			if is_self {
				prop_atom := _private_field_name_atom(c, e.field.name)
				for f in fields {
					if f.name == prop_atom && f.start > cur_pos {
						emit_diag(c, file_id, e.field.span, diag.DIAG_T_DEFINITE_ASSIGNMENT, "static_prop_used_before_init", "initialized property", e.field.name)
						break
					}
				}
			}
			_scan_expr_for_later_static_field(c, file_id, e.object, cur_pos, cls_name, fields)
		}
	case ^ast.Binary_Expr:
		if e != nil {
			_scan_expr_for_later_static_field(c, file_id, e.left, cur_pos, cls_name, fields)
			_scan_expr_for_later_static_field(c, file_id, e.right, cur_pos, cls_name, fields)
		}
	case ^ast.Logical_Expr:
		if e != nil {
			_scan_expr_for_later_static_field(c, file_id, e.left, cur_pos, cls_name, fields)
			_scan_expr_for_later_static_field(c, file_id, e.right, cur_pos, cls_name, fields)
		}
	case ^ast.Conditional_Expr:
		if e != nil {
			_scan_expr_for_later_static_field(c, file_id, e.test, cur_pos, cls_name, fields)
			_scan_expr_for_later_static_field(c, file_id, e.consequent, cur_pos, cls_name, fields)
			_scan_expr_for_later_static_field(c, file_id, e.alternate, cur_pos, cls_name, fields)
		}
	case ^ast.Unary_Expr:
		if e != nil { _scan_expr_for_later_static_field(c, file_id, e.argument, cur_pos, cls_name, fields) }
	case ^ast.Call_Expr:
		if e != nil {
			_scan_expr_for_later_static_field(c, file_id, e.callee, cur_pos, cls_name, fields)
			for arg in e.arguments {
				if sp_el, is_sp := arg.(^ast.Spread_Element); is_sp {
					if sp_el != nil {
						_scan_expr_for_later_static_field(c, file_id, sp_el.argument, cur_pos, cls_name, fields)
					}
				} else if ae, ok := ast.argument_as_expr(arg); ok {
					_scan_expr_for_later_static_field(c, file_id, ae, cur_pos, cls_name, fields)
				}
			}
		}
	case ^ast.Array_Expr:
		if e != nil {
			for el in e.elements {
				if sp_el, is_sp := el.(^ast.Spread_Element); is_sp {
					if sp_el != nil {
						_scan_expr_for_later_static_field(c, file_id, sp_el.argument, cur_pos, cls_name, fields)
					}
				} else if ee, ok := ast.array_elem_as_expr(el); ok {
					_scan_expr_for_later_static_field(c, file_id, ee, cur_pos, cls_name, fields)
				}
			}
		}
	case ^ast.Object_Expr:
		if e != nil {
			for item in e.properties {
				#partial switch pk in item {
				case ^ast.Object_Property:
					if pk != nil {
						_scan_expr_for_later_static_field(c, file_id, pk.value, cur_pos, cls_name, fields)
					}
				case ^ast.Spread_Element:
					if pk != nil {
						_scan_expr_for_later_static_field(c, file_id, pk.argument, cur_pos, cls_name, fields)
					}
				}
			}
		}
	case ^ast.Ts_As_Expr:
		if e != nil { _scan_expr_for_later_static_field(c, file_id, e.expression, cur_pos, cls_name, fields) }
	case ^ast.Ts_Satisfies_Expr:
		if e != nil { _scan_expr_for_later_static_field(c, file_id, e.expression, cur_pos, cls_name, fields) }
	case ^ast.Ts_Non_Null_Expr:
		if e != nil { _scan_expr_for_later_static_field(c, file_id, e.expression, cur_pos, cls_name, fields) }
	case ^ast.Ts_Type_Assertion:
		if e != nil { _scan_expr_for_later_static_field(c, file_id, e.expression, cur_pos, cls_name, fields) }
	}
}

@(private = "file", require_results)
_private_field_name_atom :: proc(c: ^Checker, name: string) -> str.Atom {
	if len(name) > 0 && name[0] == '#' {
		return intern_str(c, name)
	}
	if len(name) + 1 <= 128 {
		buf: [128]u8 = ---
		buf[0] = '#'
		copy(buf[1:], name)
		return intern_str(c, string(buf[:len(name) + 1]))
	}
	joined, err := strings.concatenate({"#", name}, c.heap_alloc)
	if err != nil {
		return intern_str(c, name)
	}
	defer delete(joined, c.heap_alloc)
	return intern_str(c, joined)
}

// Determine the matching index-signature key type for property `prop_name` when falling back
// to index signatures during union property lookup.
@(private = "file", require_results)
_index_key_type_for_prop_name :: proc(c: ^Checker, prop_name: str.Atom) -> ct.Type_Id {
	s := atom_str(c, prop_name)
	if _is_unique_symbol_key_str(s) {
		return ct.TYPE_ES_SYMBOL
	}
	if len(s) > 0 && s[0] >= '0' && s[0] <= '9' {
		if idx, ok := strconv.parse_int(s); ok && idx >= 0 {
			return ct.TYPE_NUMBER
		}
	}
	return ct.TYPE_STRING
}

// Returns `(is_empty, is_fresh)` iff `id` is an empty anonymous object literal `{}`
// (0 properties, 0 call/construct signatures, 0 index signatures) — strictly excluding
// nominal types and type-annotation `{}` (`TYPE_EMPTY_OBJECT`).
@(private = "file", require_results)
_is_empty_object_literal :: proc "contextless" (c: ^Checker, id: ct.Type_Id) -> (is_empty: bool, is_fresh: bool) {
	if id < ct.TYPE_FIRST_DYNAMIC {
		return false, false
	}
	h := ct.store_header(&c.store, id)
	if h == nil || h.kind != .Object {
		return false, false
	}
	if (.Anonymous not_in h.object_flags) || (.Object_Literal not_in h.object_flags) {
		return false, false
	}
	if (.Class in h.object_flags) || (.Interface in h.object_flags) || (.Reference in h.object_flags) {
		return false, false
	}
	obj := ct.store_object(&c.store, id)
	if obj == nil {
		return false, false
	}
	if len(ct.object_props(&c.store, obj)) != 0 ||
		len(ct.object_call_sigs(&c.store, obj)) != 0 ||
		len(ct.object_construct_sigs(&c.store, obj)) != 0 ||
		len(ct.object_index_infos(&c.store, obj)) != 0 {
		return false, false
	}
	return true, (.Fresh_Literal in h.object_flags)
}

// Returns true iff `id` is an object type (or mapped/intersection of object types) whose
// declared properties are ALL optional and has no call/construct signatures (so `{}` is a subtype).
@(private = "file", require_results)
_object_all_props_optional :: proc(c: ^Checker, id: ct.Type_Id) -> bool {
	if id < ct.TYPE_FIRST_DYNAMIC {
		return false
	}
	h := ct.store_header(&c.store, id)
	if h == nil {
		return false
	}
	if h.kind == .Mapped {
		res := resolve_mapped_type(c, id)
		if res != id {
			return _object_all_props_optional(c, res)
		}
		return false
	}
	if h.kind != .Object {
		return false
	}
	ensure_object_members_resolved(c, id)
	obj := ct.store_object(&c.store, id)
	if obj == nil {
		return false
	}
	if len(ct.object_call_sigs(&c.store, obj)) > 0 || len(ct.object_construct_sigs(&c.store, obj)) > 0 {
		return false
	}
	props := ct.object_props(&c.store, obj)
	if len(props) == 0 {
		return false
	}
	for p in props {
		if .Optional not_in p.flags {
			return false
		}
	}
	return true
}

// Rebind method-level generic type parameters whose constraint or default references an outer
// class/interface type parameter (e.g. `Array<T>.filter<S extends T>` instantiated at `T = string | number`
// produces `S' extends string | number` so generic call constraint validation succeeds!).
// Clones into a fresh anonymous object whenever any signature changes so shared generic method
// objects on base classes/interfaces are never mutated in place.
@(private = "file", require_results)
_rebind_instantiated_callable_tparams :: proc(
	c: ^Checker,
	type_id: ct.Type_Id,
	outer_mapper: ct.Mapper_Id,
) -> ct.Type_Id {
	if outer_mapper == ct.MAPPER_ID_NONE || type_id < ct.TYPE_FIRST_DYNAMIC {
		return type_id
	}
	h := ct.store_header(&c.store, type_id)
	if h == nil {
		return type_id
	}
	// Handle optional generic methods (`foo?: <T extends DB>(x: T) => void`, represented as `Callable | undefined`).
	if h.kind == .Union {
		u := ct.store_union(&c.store, type_id)
		if u == nil || len(u.types) == 0 {
			return type_id
		}
		m_stack: [8]ct.Type_Id = ---
		members, m_heap := _stack_or_heap_copy(u.types, m_stack[:], c.heap_alloc)
		defer if m_heap {
			delete(members, c.heap_alloc)
		}
		if len(members) != len(u.types) {
			return type_id
		}
		any_u_changed := false
		for m, i in members {
			nm := _rebind_instantiated_callable_tparams(c, m, outer_mapper)
			if nm != m {
				members[i] = nm
				any_u_changed = true
			}
		}
		if !any_u_changed {
			return type_id
		}
		res, err := ct.make_union(&c.store, members)
		return res if err == nil else type_id
	}
	if h.kind != .Object || (.Class in h.object_flags) || (.Interface in h.object_flags) || (.Reference in h.object_flags) {
		return type_id
	}
	obj := ct.store_object(&c.store, type_id)
	if obj == nil {
		return type_id
	}
	if (.Instantiated in h.object_flags) && (.Members_Resolved not_in h.object_flags) && obj.target != ct.TYPE_NONE {
		if _mapper_ends_with(c, obj.mapper, outer_mapper) {
			return type_id
		}
		target := obj.target
		ensure_object_members_resolved(c, target)
		tobj := ct.store_object(&c.store, target)
		if tobj == nil {
			return type_id
		}
		has_target_generic := false
		for sid in ct.object_call_sigs(&c.store, tobj) {
			if sig := ct.store_signature(&c.store, sid); sig != nil && len(sig.type_params) > 0 {
				has_target_generic = true
				break
			}
		}
		if !has_target_generic {
			for sid in ct.object_construct_sigs(&c.store, tobj) {
				if sig := ct.store_signature(&c.store, sid); sig != nil && len(sig.type_params) > 0 {
					has_target_generic = true
					break
				}
			}
		}
		if !has_target_generic {
			return type_id
		}
		ensure_object_members_resolved(c, type_id)
		obj = ct.store_object(&c.store, type_id)
		if obj == nil {
			return type_id
		}
	}
	obj_calls := ct.object_call_sigs(&c.store, obj)
	obj_ctors := ct.object_construct_sigs(&c.store, obj)
	if len(obj_calls) == 0 && len(obj_ctors) == 0 {
		return type_id
	}

	// Fast O(1) scan: skip completely when no signature has its own type parameters.
	has_generic_sig := false
	for sid in obj_calls {
		if sig := ct.store_signature(&c.store, sid); sig != nil && len(sig.type_params) > 0 {
			has_generic_sig = true
			break
		}
	}
	if !has_generic_sig {
		for sid in obj_ctors {
			if sig := ct.store_signature(&c.store, sid); sig != nil && len(sig.type_params) > 0 {
				has_generic_sig = true
				break
			}
		}
	}
	if !has_generic_sig {
		return type_id
	}

	call_n := len(obj_calls)
	ctor_n := len(obj_ctors)
	call_stack: [8]ct.Sig_Id = ---
	ctor_stack: [8]ct.Sig_Id = ---
	new_calls, calls_heap := _stack_or_heap_copy(obj_calls, call_stack[:], c.heap_alloc)
	new_ctors, ctors_heap := _stack_or_heap_copy(obj_ctors, ctor_stack[:], c.heap_alloc)
	defer {
		if calls_heap {
			delete(new_calls, c.heap_alloc)
		}
		if ctors_heap {
			delete(new_ctors, c.heap_alloc)
		}
	}
	if len(new_calls) != call_n || len(new_ctors) != ctor_n {
		return type_id
	}

	any_changed := false
	for sid, i in new_calls {
		rebound := _rebind_instantiated_sig_tparams(c, sid, outer_mapper)
		if rebound != sid {
			new_calls[i] = rebound
			any_changed = true
		}
	}
	for sid, i in new_ctors {
		rebound := _rebind_instantiated_sig_tparams(c, sid, outer_mapper)
		if rebound != sid {
			new_ctors[i] = rebound
			any_changed = true
		}
	}
	if !any_changed {
		return type_id
	}

	// Clone into a fresh anonymous callable object so shared method objects are never mutated in place!
	src_obj := ct.store_object(&c.store, type_id)
	props_stack: [8]ct.Prop_Info = ---
	idx_stack: [4]ct.Index_Info = ---
	props_snap, props_heap := _stack_or_heap_copy(ct.object_props(&c.store, src_obj), props_stack[:], c.heap_alloc)
	idx_snap, idx_heap := _stack_or_heap_copy(ct.object_index_infos(&c.store, src_obj), idx_stack[:], c.heap_alloc)
	defer {
		if props_heap {
			delete(props_snap, c.heap_alloc)
		}
		if idx_heap {
			delete(idx_snap, c.heap_alloc)
		}
	}

	new_obj_id, err := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	if err != nil {
		return type_id
	}
	_ = ct.object_freeze_members(&c.store, new_obj_id, props_snap, new_calls, new_ctors, idx_snap)
	return new_obj_id
}

@(private = "file", require_results)
_rebind_instantiated_sig_tparams :: proc(
	c: ^Checker,
	sig_id: ct.Sig_Id,
	outer_mapper: ct.Mapper_Id,
) -> ct.Sig_Id {
	if sig_id == ct.SIG_ID_NONE || outer_mapper == ct.MAPPER_ID_NONE {
		return sig_id
	}
	sig := ct.store_signature(&c.store, sig_id)
	if sig == nil || len(sig.type_params) == 0 {
		return sig_id
	}
	old_stack: [8]ct.Type_Id = ---
	old_tps, old_heap := _stack_or_heap_copy(sig.type_params, old_stack[:], c.heap_alloc)
	if len(old_tps) == 0 {
		return sig_id
	}
	defer if old_heap {
		delete(old_tps, c.heap_alloc)
	}

	new_stack: [8]ct.Type_Id = ---
	new_tps, new_heap := _stack_or_heap_alloc(ct.Type_Id, new_stack[:], len(old_tps), c.heap_alloc)
	if len(new_tps) != len(old_tps) {
		return sig_id
	}
	defer if new_heap {
		delete(new_tps, c.heap_alloc)
	}

	any_changed := false
	for tp, i in old_tps {
		new_tps[i] = tp
		tpd := ct.store_type_param(&c.store, tp)
		if tpd == nil {
			continue
		}
		orig_con := tpd.constraint
		orig_def := tpd.default_type
		inst_con := instantiate_type(c, orig_con, outer_mapper) if orig_con != ct.TYPE_NONE else ct.TYPE_NONE
		inst_def := instantiate_type(c, orig_def, outer_mapper) if orig_def != ct.TYPE_NONE else ct.TYPE_NONE
		if inst_con != orig_con || inst_def != orig_def {
			// Re-fetch tpd after instantiate_type (store pools may have grown).
			tpd2 := ct.store_type_param(&c.store, tp)
			if cloned, c_err := ct.make_type_param(&c.store, tpd2.symbol, tpd2.name, inst_con, inst_def, tpd2.is_this_type, tpd2.is_const); c_err == nil {
				new_tps[i] = cloned
				any_changed = true
			}
		}
	}
	if !any_changed {
		return sig_id
	}

	rebind_mapper, m_err := ct.make_array_mapper(&c.store, old_tps, new_tps)
	if m_err != nil || rebind_mapper == ct.MAPPER_ID_NONE {
		return sig_id
	}
	// Substitute inter-parameter constraint/default references among `new_tps`.
	for tp in new_tps {
		tpd := ct.store_type_param(&c.store, tp)
		if tpd == nil {
			continue
		}
		con := tpd.constraint
		def := tpd.default_type
		if con != ct.TYPE_NONE {
			nc := instantiate_type(c, con, rebind_mapper)
			ct.store_type_param(&c.store, tp).constraint = nc
		}
		if def != ct.TYPE_NONE {
			nd := instantiate_type(c, def, rebind_mapper)
			ct.store_type_param(&c.store, tp).default_type = nd
		}
	}

	rebound_sid := instantiate_signature(c, sig_id, rebind_mapper, true)
	_ = ct.store_signature_set_type_params(&c.store, rebound_sid, new_tps)
	return rebound_sid
}

@(private = "package", require_results)
_mapper_ends_with :: proc(c: ^Checker, mapper_id, tail: ct.Mapper_Id) -> bool {
	if mapper_id == tail {
		return true
	}
	cur := mapper_id
	for _ in 0 ..< 16 {
		if cur == ct.MAPPER_ID_NONE {
			return false
		}
		if cur == tail {
			return true
		}
		m := ct.store_mapper(&c.store, cur)
		if m == nil || m.kind != .Composite {
			return false
		}
		cur = ct.Mapper_Id(m.b)
	}
	return false
}

// =============================================================================
// Wave 2 Symbol, Class, Enum, GlobalThis & Signature Helpers
// =============================================================================

// Build (lazily, O(1)) the singleton `typeof globalThis` object type with a readonly `globalThis`
// self-reference; all other global properties are resolved on demand via `lookup_global_this_property`.
@(require_results)
get_global_this_type :: proc(c: ^Checker, sym_id: binder.Symbol_Id = binder.SYMBOL_ID_NONE) -> ct.Type_Id {
	if c.global_this_type_id != ct.TYPE_NONE {
		if sym_id != binder.SYMBOL_ID_NONE && int(sym_id) < len(c.symbol_types) && c.symbol_types[sym_id] == ct.TYPE_NONE {
			c.symbol_types[sym_id] = c.global_this_type_id
		}
		return c.global_this_type_id
	}
	if sym_id != binder.SYMBOL_ID_NONE && int(sym_id) < len(c.symbol_types) && c.symbol_types[sym_id] != ct.TYPE_NONE {
		c.global_this_type_id = c.symbol_types[sym_id]
		return c.global_this_type_id
	}
	obj_id, err := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved}, sym_id, c.atom_globalthis)
	if err != nil {
		return ct.TYPE_ANY
	}
	self_prop := [1]ct.Prop_Info{{
		name    = c.atom_globalthis,
		type_id = obj_id,
		symbol  = sym_id,
		flags   = {.Readonly},
	}}
	_ = ct.object_freeze_members(&c.store, obj_id, self_prop[:], nil, nil, nil, nil)
	c.global_this_type_id = obj_id
	if sym_id != binder.SYMBOL_ID_NONE && int(sym_id) < len(c.symbol_types) {
		c.symbol_types[sym_id] = obj_id
	}
	return obj_id
}

@(private = "package", require_results)
is_global_this_type :: #force_inline proc "contextless" (c: ^Checker, type_id: ct.Type_Id) -> bool {
	return type_id != ct.TYPE_NONE && type_id == c.global_this_type_id
}

@(private = "package", require_results)
_is_global_this_symbol :: proc(c: ^Checker, sym_id: binder.Symbol_Id) -> bool {
	if sym_id == binder.SYMBOL_ID_NONE {
		return true
	}
	sym := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, sym_id))
	return sym != nil && sym.name == c.atom_globalthis && sym.parent == binder.SYMBOL_ID_NONE && (.Ambient in sym.flags)
}

@(private = "package", require_results)
lookup_global_this_property :: proc(c: ^Checker, prop_name: str.Atom) -> (ct.Prop_Info, bool) {
	return _lookup_global_this_property(c, prop_name)
}

@(private = "file", require_results)
_lookup_global_this_property :: proc(c: ^Checker, prop_name: str.Atom) -> (ct.Prop_Info, bool) {
	pb_atom, ok := lookup_pb_atom(c, atom_str(c, prop_name))
	if !ok {
		return {}, false
	}
	gsym_id, found := binder.symbol_table_pool_get(&c.pb.tables, c.pb.globals, pb_atom)
	if !found {
		return {}, false
	}
	canon := binder.get_canonical_symbol(c.pb, gsym_id)
	gsym := binder.get_symbol(c.pb, canon)
	if gsym == nil || (gsym.flags & binder.SYMBOL_VALUE_MASK) == {} {
		return {}, false
	}
	// ES2019: top-level `let` bindings (`Block_Scoped_Variable` without `Const_Variable`) do NOT create properties on `globalThis`.
	// Note: top-level `const` bindings are kept readonly here to preserve existing `test_handoff_globalthis_*` & `test_w2_globalthis_*` expectations.
	if (.Block_Scoped_Variable in gsym.flags) && (.Const_Variable not_in gsym.flags) &&
		((gsym.flags & (binder.SYMBOL_VALUE_MASK - {.Block_Scoped_Variable, .Const_Variable})) == {}) {
		return {}, false
	}
	gt := get_type_of_symbol(c, canon)
	is_readonly := (.Const_Variable in gsym.flags) || (.Readonly in gsym.flags) || ((gsym.flags & binder.SYMBOL_VARIABLE_MASK) == {})
	pflags: ct.Prop_Flags = {.Readonly} if is_readonly else {}
	return ct.Prop_Info{
		name    = prop_name,
		type_id = gt,
		symbol  = canon,
		flags   = pflags,
	}, true
}

// Resolve `export default <expr>` and `export = <expr>` synthetic `.Export_Value` symbols.
@(private = "file", require_results)
_resolve_export_value_symbol_type :: proc(c: ^Checker, sym: ^binder.Check_Symbol) -> ct.Type_Id {
	decl_ref := sym.value_declaration
	if decl_ref == binder.NODE_REF_NONE && binder.symbol_has_decls(sym) {
		decl_ref = binder.symbol_first_decl(sym)
	}
	if decl_ref == binder.NODE_REF_NONE {
		return ct.TYPE_ANY
	}
	f := binder.get_file(c.pb, decl_ref.file)
	if f == nil || int(decl_ref.node) >= len(f.nodes) {
		return ct.TYPE_ANY
	}
	save_diags := c.diags
	if _should_suppress_diags_for_file(c, decl_ref.file) {
		c.diags = nil
	}
	defer c.diags = save_diags

	#partial switch d in f.nodes[decl_ref.node] {
	case ^ast.Export_Default_Declaration:
		if d != nil {
			if expr, is_expr := d.declaration.(ast.Expr); is_expr && expr != nil {
				return ct.get_regular_type(&c.store, check_expr(c, decl_ref.file, expr))
			}
		}
	case ^ast.Ts_Export_Assignment:
		if d != nil && d.expression != nil {
			return ct.get_regular_type(&c.store, check_expr(c, decl_ref.file, d.expression))
		}
	}
	return ct.TYPE_ANY
}

@(private = "file", require_results)
_is_iterator_method_key :: proc(c: ^Checker, key_atom: str.Atom, key: ast.Property_Key, computed: bool) -> bool {
	if !computed {
		return atom_str(c, key_atom) == "next"
	}
	if expr, ok := ast.property_key_as_expr(key); ok {
		if mem, is_mem := ast.expr_without_parens(expr).(^ast.Static_Member_Expr); is_mem && mem != nil {
			if id, is_id := ast.expr_without_parens(mem.object).(^ast.Ident_Ref); is_id && id != nil && id.name == "Symbol" {
				return mem.property.name == "iterator" || mem.property.name == "asyncIterator"
			}
		}
	}
	return false
}

@(private = "file", require_results)
_class_has_unannotated_iterator_method :: proc(c: ^Checker, cls_sym: binder.Symbol_Id) -> bool {
	sym := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, cls_sym))
	if sym == nil {
		return false
	}
	it := binder.symbol_decl_iter(c.pb, sym)
	for ref in binder.symbol_decl_next(&it) {
		f := binder.get_file(c.pb, ref.file)
		if f == nil || int(ref.node) >= len(f.nodes) {
			continue
		}
		cls, ok := f.nodes[ref.node].(^ast.Class_Node)
		if !ok || cls == nil || cls.body == nil {
			continue
		}
		for elem in cls.body.body {
			md, is_md := elem.(^ast.Method_Definition)
			if !is_md || md == nil || md.value == nil || md.kind != .Method || (.Static in md.flags) {
				continue
			}
			if md.value.return_type != nil || md.value.body == nil {
				continue
			}
			if .Computed in md.flags {
				if _is_iterator_method_key(c, str.ATOM_NONE, md.key, true) {
					return true
				}
			} else if id, is_id := md.key.(^ast.Ident_Name); is_id && id != nil && id.name == "next" {
				return true
			}
		}
	}
	return false
}

@(private = "file")
_check_signature_params_no_initializers :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	params: ^ast.Formal_Parameters,
) {
	if params == nil || c.diags == nil || _is_js_file_id(c, file_id) {
		return
	}
	for &p in params.items {
		if p.initializer != nil {
			emit_diag(c, file_id, p.span, diag.DIAG_T_INVALID_TYPE_ANNOTATION, "param_initializer_not_allowed")
		}
	}
}

@(private = "file")
_check_fn_explicit_return_rules :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	fn: ^ast.Function_Node,
	sig_id: ct.Sig_Id,
) {
	if fn == nil || fn.return_type == nil || c.diags == nil || _is_js_file_id(c, file_id) {
		return
	}
	sig := ct.store_signature(&c.store, sig_id)
	if sig == nil {
		return
	}
	ret_t := sig.return_type
	// TS2505: A generator cannot have a 'void' type annotation.
	if (.Generator in fn.flags) && ret_t == ct.TYPE_VOID {
		emit_diag(c, file_id, fn.span, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "generator_void_return", "Generator", "void")
		return
	}
	// TS1064: The return type of an async function or method must be the global Promise<T> type.
	if (.Async in fn.flags) && (.Generator not_in fn.flags) && ret_t != ct.TYPE_NONE && ret_t != ct.TYPE_ANY && ret_t != ct.TYPE_ERROR {
		_ensure_globals_cached(c)
		if c.global_promise_sym != binder.SYMBOL_ID_NONE {
			if rh := ct.store_header(&c.store, ret_t); rh != nil && rh.kind == .Object && rh.symbol != c.global_promise_sym {
				// Only flag explicit qualified or non-Promise class/interface returns (never type-alias wrappers of Promise,
				// which already resolve to `rh.symbol == c.global_promise_sym`).
				if (.Class in rh.object_flags) || (.Interface in rh.object_flags) || (.Reference in rh.object_flags) {
					emit_diag(c, file_id, fn.span, diag.DIAG_T_ASYNC_RETURN_NOT_PROMISE, "async_return_not_promise", "Promise<T>", type_string(c, ret_t))
				}
			}
		}
	}
}

@(private = "package", require_results)
_tuple_has_nullish_widening :: proc(c: ^Checker, id: ct.Type_Id) -> bool {
	h := ct.store_header(&c.store, id)
	if h == nil {
		return false
	}
	if h.kind == .Tuple {
		if tup := ct.store_tuple(&c.store, id); tup != nil {
			for el in tup.elem_types {
				if el == ct.TYPE_ANY || el == ct.TYPE_NULL || el == ct.TYPE_UNDEFINED {
					return true
				}
			}
		}
		return false
	}
	if h.kind == .Union {
		if u := ct.store_union(&c.store, id); u != nil {
			for m in u.types {
				if _tuple_has_nullish_widening(c, m) {
					return true
				}
			}
		}
	}
	return false
}

// Collect enclosing outer type parameters (outer-to-inner) for a class expression nested inside
// generic functions / arrows / classes so generic instantiation substitutes captured outer params!
@(private = "file", require_results)
_collect_enclosing_type_params :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	start_node: syntax.Node_Id,
	stack_buf: []ct.Type_Id,
) -> (res: []ct.Type_Id, heap: bool) {
	f := binder.get_file(c.pb, file_id)
	if f == nil || int(start_node) >= len(f.parents) {
		return nil, false
	}

	// Collect ancestor Ts_Type_Parameter_Declaration pointers (inner-to-outer), then emit outer-to-inner.
	decls_buf: [8]^ast.Ts_Type_Parameter_Declaration = ---
	decl_count := 0
	cur := f.parents[start_node]
	for _ in 0 ..< 64 {
		if cur == syntax.NODE_ID_NONE || int(cur) >= len(f.nodes) {
			break
		}
		tp_decl: ^ast.Ts_Type_Parameter_Declaration
		#partial switch n in f.nodes[cur] {
		case ^ast.Function_Node:
			if n != nil { tp_decl = n.type_parameters }
		case ^ast.Arrow_Function_Expr:
			if n != nil { tp_decl = n.type_parameters }
		case ^ast.Class_Node:
			if n != nil { tp_decl = n.type_parameters }
		}
		if tp_decl != nil && len(tp_decl.params) > 0 && decl_count < len(decls_buf) {
			decls_buf[decl_count] = tp_decl
			decl_count += 1
		}
		cur = f.parents[cur]
	}
	if decl_count == 0 {
		return nil, false
	}

	total := 0
	for i in 0 ..< decl_count {
		total += len(decls_buf[i].params)
	}
	out, is_heap := _stack_or_heap_alloc(ct.Type_Id, stack_buf, total, c.heap_alloc)
	if len(out) != total {
		return nil, false
	}
	w := 0
	for i := decl_count - 1; i >= 0; i -= 1 {
		for &tp in decls_buf[i].params {
			psym := _node_symbol(c, file_id, tp.id)
			tid := ct.TYPE_NONE
			if psym != binder.SYMBOL_ID_NONE && int(psym) < len(c.declared_types) {
				tid = c.declared_types[psym]
				if tid == ct.TYPE_NONE {
					tid = get_declared_type_of_symbol(c, psym)
				}
			}
			if tid != ct.TYPE_NONE && tid != ct.TYPE_ERROR {
				out[w] = tid
				w += 1
			}
		}
	}
	return out[:w], is_heap
}

// Validate TS7010 (implicit any return on signature), TS2386 (method overload optionality mismatch),
// and TS2371 (parameter initializers on non-implementation signatures) across interface / type-literal members.
@(private = "file")
_check_ts_signature_list_rules :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	sigs: []ast.Ts_Signature,
) {
	if c.diags == nil || _is_js_file_id(c, file_id) || len(sigs) == 0 {
		return
	}
	is_decl_file := _is_declaration_file(c, file_id)
	_Seen_Method_Opt :: struct {
		name:     str.Atom,
		optional: bool,
	}
	seen_buf: [16]_Seen_Method_Opt = ---
	seen_len := 0

	for sig in sigs {
		#partial switch s in sig {
		case ^ast.Ts_Method_Signature:
			if s == nil {
				continue
			}
			_check_signature_params_no_initializers(c, file_id, s.params)
			if c.opts.no_implicit_any && !is_decl_file && s.kind != .Set && s.return_type == nil {
				emit_diag(c, file_id, s.span, diag.DIAG_T_IMPLICIT_ANY, "implicit_any_return", "type annotation", "")
			}
			if s.kind == .Method {
				if key_atom, key_ok := _property_key_atom(c, file_id, s.key, s.computed); key_ok {
					found_prev := false
					for i in 0 ..< seen_len {
						if seen_buf[i].name == key_atom {
							found_prev = true
							if seen_buf[i].optional != s.optional {
								emit_diag(c, file_id, s.span, diag.DIAG_T_OVERLOAD_INCOMPATIBLE, "overload_optionality_mismatch", "", atom_str(c, key_atom))
							}
							break
						}
					}
					if !found_prev && seen_len < len(seen_buf) {
						seen_buf[seen_len] = _Seen_Method_Opt{name = key_atom, optional = s.optional}
						seen_len += 1
					}
				}
			}

		case ^ast.Ts_Call_Signature_Declaration:
			if s == nil {
				continue
			}
			_check_signature_params_no_initializers(c, file_id, s.params)
			if c.opts.no_implicit_any && !is_decl_file && s.return_type == nil {
				emit_diag(c, file_id, s.span, diag.DIAG_T_IMPLICIT_ANY, "implicit_any_return", "type annotation", "")
			}

		case ^ast.Ts_Construct_Signature_Declaration:
			if s == nil {
				continue
			}
			_check_signature_params_no_initializers(c, file_id, s.params)
			if c.opts.no_implicit_any && !is_decl_file && s.return_type == nil {
				emit_diag(c, file_id, s.span, diag.DIAG_T_IMPLICIT_ANY, "implicit_any_return", "type annotation", "")
			}
		}
	}
}

// TS2687: When a class merges with an interface, `private`/`protected` class members conflict
// with matching `public` interface declarations.
@(private = "file")
_check_merged_class_interface_modifier_conflicts :: proc(
	c: ^Checker,
	obj_id: ct.Type_Id,
	sym: ^binder.Check_Symbol,
) {
	if c.diags == nil || obj_id == ct.TYPE_NONE {
		return
	}
	non_public_stack: [32]str.Atom = ---
	non_public_len := 0
	cls_it := binder.symbol_decl_iter(c.pb, sym)
	for ref in binder.symbol_decl_next(&cls_it) {
		f := binder.get_file(c.pb, ref.file)
		if f == nil || int(ref.node) >= len(f.nodes) {
			continue
		}
		cls, is_cls := f.nodes[ref.node].(^ast.Class_Node)
		if !is_cls || cls == nil || cls.body == nil {
			continue
		}
		for elem in cls.body.body {
			acc := ast.Ts_Accessibility.None
			key: ast.Property_Key
			computed := false
			#partial switch el in elem {
			case ^ast.Property_Definition:
				if el != nil && (.Static not_in el.flags) {
					acc = el.accessibility
					key = el.key
					computed = .Computed in el.flags
				}
			case ^ast.Accessor_Property:
				if el != nil && (.Static not_in el.flags) {
					acc = el.accessibility
					key = el.key
					computed = .Computed in el.flags
				}
			case ^ast.Method_Definition:
				if el != nil && (.Static not_in el.flags) && el.kind != .Constructor {
					acc = el.accessibility
					key = el.key
					computed = .Computed in el.flags
				}
			}
			if acc != .Private && acc != .Protected {
				continue
			}
			if key_atom, ok := _property_key_atom(c, ref.file, key, computed); ok && non_public_len < len(non_public_stack) {
				non_public_stack[non_public_len] = key_atom
				non_public_len += 1
			}
		}
	}
	if non_public_len == 0 {
		return
	}

	it := binder.symbol_decl_iter(c.pb, sym)
	for ref in binder.symbol_decl_next(&it) {
		f := binder.get_file(c.pb, ref.file)
		if f == nil || int(ref.node) >= len(f.nodes) {
			continue
		}
		d, is_iface := f.nodes[ref.node].(^ast.Ts_Interface_Declaration)
		if !is_iface || d == nil || d.body == nil || _should_suppress_diags_for_file(c, ref.file) {
			continue
		}
		for mem_sig in d.body.body {
			key_atom := str.ATOM_NONE
			key_ok := false
			err_span := sp.SPAN_NONE
			#partial switch s in mem_sig {
			case ^ast.Ts_Property_Signature:
				if s != nil {
					key_atom, key_ok = _property_key_atom(c, ref.file, ast.ts_property_signature_key(s), s.computed)
					err_span = s.span
				}
			case ^ast.Ts_Method_Signature:
				if s != nil {
					key_atom, key_ok = _property_key_atom(c, ref.file, s.key, s.computed)
					err_span = s.span
				}
			}
			if !key_ok {
				continue
			}
			for i in 0 ..< non_public_len {
				if non_public_stack[i] == key_atom {
					emit_diag(c, ref.file, err_span, diag.DIAG_T_INVALID_MODIFIER, "merged_member_modifier_conflict", "public", atom_str(c, key_atom))
					break
				}
			}
		}
	}
}

// TS2411: Check dynamic computed instance members (e.g. `get [1 << 6]()`) against class index signatures.
@(private = "file")
_check_dynamic_computed_class_members_index_compat :: proc(
	c: ^Checker,
	type_id: ct.Type_Id,
	sym: ^binder.Check_Symbol,
) {
	it := binder.symbol_decl_iter(c.pb, sym)
	for ref in binder.symbol_decl_next(&it) {
		f := binder.get_file(c.pb, ref.file)
		if f == nil || int(ref.node) >= len(f.nodes) || _should_suppress_diags_for_file(c, ref.file) {
			continue
		}
		cls, is_cls := f.nodes[ref.node].(^ast.Class_Node)
		if !is_cls || cls == nil || cls.body == nil {
			continue
		}
		for elem in cls.body.body {
			key_expr: ast.Expr
			member_t := ct.TYPE_NONE
			err_span := sp.SPAN_NONE
			#partial switch el in elem {
			case ^ast.Property_Definition:
				if el == nil || (.Static in el.flags) || (.Computed not_in el.flags) {
					continue
				}
				if ex, ok := ast.property_key_as_expr(el.key); ok {
					key_expr = ex
					err_span = el.span
					if el.type_annotation != nil {
						member_t = get_type_from_type_annotation(c, ref.file, el.type_annotation)
					} else if el.value != nil {
						member_t = widen_fresh_type(c, check_expr(c, ref.file, el.value))
					}
				}
			case ^ast.Method_Definition:
				if el == nil || (.Static in el.flags) || (.Computed not_in el.flags) || el.value == nil || el.kind == .Constructor || el.kind == .Set {
					continue
				}
				if ex, ok := ast.property_key_as_expr(el.key); ok {
					key_expr = ex
					err_span = el.span
					if el.kind == .Get {
						if el.value.return_type != nil {
							member_t = get_type_from_type_annotation(c, ref.file, el.value.return_type)
						} else if el.value.body != nil {
							member_t = _infer_function_body_return_type(c, ref.file, el.value.body, false, false)
						}
					} else {
						sig_id := _build_function_node_signature(c, ref.file, el.value, true)
						if fn_obj, f_err := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved}); f_err == nil {
							single_sig := [1]ct.Sig_Id{sig_id}
							_ = ct.object_freeze_members(&c.store, fn_obj, nil, single_sig[:], nil, nil, nil)
							member_t = fn_obj
						}
					}
				}
			}
			if key_expr == nil || member_t == ct.TYPE_NONE || member_t == ct.TYPE_ANY || member_t == ct.TYPE_ERROR {
				continue
			}
			kt := check_expr(c, ref.file, key_expr)
			// Skip literal/unique-symbol keys already checked via named properties.
			if ct.store_literal(&c.store, kt) != nil || ct.store_kind(&c.store, kt) == .Unique_Symbol {
				continue
			}
			if target_t, has_idx := get_index_value_of_type(c, type_id, kt); has_idx && target_t != ct.TYPE_NONE && target_t != ct.TYPE_ANY {
				if !is_type_assignable_to(c, member_t, target_t) {
					emit_assign_error(c, ref.file, err_span, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, member_t, target_t, "property_not_assignable_to_index")
				}
			}
		}
	}
}

// TS2465 (`this`), TS2466 (`super`), TS2449 (self-class TDZ) inside class computed property names.
@(private = "file")
_check_computed_class_key_restrictions :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	key: ast.Property_Key,
	cls_sym: binder.Symbol_Id,
) {
	if c.diags == nil {
		return
	}
	if expr, ok := ast.property_key_as_expr(key); ok && expr != nil {
		canon_cls := binder.get_canonical_symbol(c.pb, cls_sym) if cls_sym != binder.SYMBOL_ID_NONE else binder.SYMBOL_ID_NONE
		_scan_computed_key_expr(c, file_id, expr, canon_cls)
	}
}

@(private = "file")
_scan_computed_key_expr :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	expr: ast.Expr,
	cls_sym: binder.Symbol_Id,
) {
	if expr == nil {
		return
	}
	#partial switch e in expr {
	case ^ast.This_Expr:
		if e != nil {
			emit_diag(c, file_id, e.span, diag.DIAG_T_INVALID_TYPE_ANNOTATION, "this_in_computed_property_name")
		}
	case ^ast.Super_Expr:
		if e != nil {
			emit_diag(c, file_id, e.span, diag.DIAG_T_INVALID_TYPE_ANNOTATION, "super_in_computed_property_name")
		}
	case ^ast.Ident_Ref:
		if e != nil && cls_sym != binder.SYMBOL_ID_NONE {
			if atom, ok := lookup_pb_atom(c, e.name); ok {
				if sym := binder.resolve_name(c.pb, file_id, e.id, atom, binder.SYMBOL_VALUE_MASK | {.Alias}); sym != binder.SYMBOL_ID_NONE {
					if binder.get_canonical_symbol(c.pb, sym) == cls_sym {
						emit_diag(c, file_id, e.span, diag.DIAG_T_DEFINITE_ASSIGNMENT, "class_used_before_declaration", "declared class", e.name)
					}
				}
			}
		}
	case ^ast.Paren_Expr:
		if e != nil { _scan_computed_key_expr(c, file_id, e.expression, cls_sym) }
	case ^ast.Static_Member_Expr:
		if e != nil { _scan_computed_key_expr(c, file_id, e.object, cls_sym) }
	case ^ast.Computed_Member_Expr:
		if e != nil {
			_scan_computed_key_expr(c, file_id, e.object, cls_sym)
			_scan_computed_key_expr(c, file_id, e.expression, cls_sym)
		}
	case ^ast.Binary_Expr:
		if e != nil {
			_scan_computed_key_expr(c, file_id, e.left, cls_sym)
			_scan_computed_key_expr(c, file_id, e.right, cls_sym)
		}
	case ^ast.Logical_Expr:
		if e != nil {
			_scan_computed_key_expr(c, file_id, e.left, cls_sym)
			_scan_computed_key_expr(c, file_id, e.right, cls_sym)
		}
	case ^ast.Conditional_Expr:
		if e != nil {
			_scan_computed_key_expr(c, file_id, e.test, cls_sym)
			_scan_computed_key_expr(c, file_id, e.consequent, cls_sym)
			_scan_computed_key_expr(c, file_id, e.alternate, cls_sym)
		}
	case ^ast.Unary_Expr:
		if e != nil { _scan_computed_key_expr(c, file_id, e.argument, cls_sym) }
	case ^ast.Call_Expr:
		if e != nil {
			_scan_computed_key_expr(c, file_id, e.callee, cls_sym)
			for arg in e.arguments {
				if sp_el, is_sp := arg.(^ast.Spread_Element); is_sp {
					if sp_el != nil { _scan_computed_key_expr(c, file_id, sp_el.argument, cls_sym) }
				} else if ae, ok := ast.argument_as_expr(arg); ok {
					_scan_computed_key_expr(c, file_id, ae, cls_sym)
				}
			}
		}
	case ^ast.New_Expr:
		if e != nil {
			_scan_computed_key_expr(c, file_id, e.callee, cls_sym)
			for arg in e.arguments {
				if sp_el, is_sp := arg.(^ast.Spread_Element); is_sp {
					if sp_el != nil { _scan_computed_key_expr(c, file_id, sp_el.argument, cls_sym) }
				} else if ae, ok := ast.argument_as_expr(arg); ok {
					_scan_computed_key_expr(c, file_id, ae, cls_sym)
				}
			}
		}
	case ^ast.Array_Expr:
		if e != nil {
			for el in e.elements {
				if sp_el, is_sp := el.(^ast.Spread_Element); is_sp {
					if sp_el != nil { _scan_computed_key_expr(c, file_id, sp_el.argument, cls_sym) }
				} else if ee, ok := ast.array_elem_as_expr(el); ok {
					_scan_computed_key_expr(c, file_id, ee, cls_sym)
				}
			}
		}
	case ^ast.Object_Expr:
		if e != nil {
			for item in e.properties {
				#partial switch pk in item {
				case ^ast.Object_Property:
					if pk != nil {
						if .Computed in pk.flags {
							if kex, ok := ast.property_key_as_expr(pk.key); ok {
								_scan_computed_key_expr(c, file_id, kex, cls_sym)
							}
						}
						_scan_computed_key_expr(c, file_id, pk.value, cls_sym)
					}
				case ^ast.Object_Method_Property:
					if pk != nil && (.Computed in pk.flags) {
						if kex, ok := ast.property_key_as_expr(pk.key); ok {
							_scan_computed_key_expr(c, file_id, kex, cls_sym)
						}
					}
				case ^ast.Spread_Element:
					if pk != nil { _scan_computed_key_expr(c, file_id, pk.argument, cls_sym) }
				}
			}
		}
	case ^ast.Template_Literal:
		if e != nil {
			for sub in e.expressions {
				_scan_computed_key_expr(c, file_id, sub, cls_sym)
			}
		}
	case ^ast.Ts_As_Expr:
		if e != nil { _scan_computed_key_expr(c, file_id, e.expression, cls_sym) }
	case ^ast.Ts_Satisfies_Expr:
		if e != nil { _scan_computed_key_expr(c, file_id, e.expression, cls_sym) }
	case ^ast.Ts_Non_Null_Expr:
		if e != nil { _scan_computed_key_expr(c, file_id, e.expression, cls_sym) }
	case ^ast.Ts_Type_Assertion:
		if e != nil { _scan_computed_key_expr(c, file_id, e.expression, cls_sym) }
	}
}

// TS2302: Static method/getter/setter bodies and static field initializers cannot reference enclosing class type parameters.
@(private = "file")
_check_static_member_body_class_tparams :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	body: ^ast.Function_Body,
	cls_tparams: []ct.Type_Id,
) {
	if body == nil || len(cls_tparams) == 0 || c.diags == nil {
		return
	}
	for stmt in body.statements {
		_check_static_stmt_class_tparams(c, file_id, stmt, cls_tparams)
	}
}

@(private = "file")
_check_static_stmt_class_tparams :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	stmt: ast.Stmt,
	cls_tparams: []ct.Type_Id,
) {
	if stmt == nil {
		return
	}
	#partial switch s in stmt {
	case ^ast.Variable_Declaration:
		if s != nil {
			for &d in s.declarations {
				if d.type_annotation != nil {
					_check_type_node_class_tparams(c, file_id, d.type_annotation, cls_tparams)
				}
				if d.init != nil {
					_check_expr_class_tparams(c, file_id, d.init, cls_tparams)
				}
			}
		}
	case ^ast.Expr_Stmt:
		if s != nil { _check_expr_class_tparams(c, file_id, s.expression, cls_tparams) }
	case ^ast.Return_Stmt:
		if s != nil && s.argument != nil { _check_expr_class_tparams(c, file_id, s.argument, cls_tparams) }
	case ^ast.Block_Stmt:
		if s != nil {
			for sub in s.body { _check_static_stmt_class_tparams(c, file_id, sub, cls_tparams) }
		}
	case ^ast.If_Stmt:
		if s != nil {
			_check_expr_class_tparams(c, file_id, s.test, cls_tparams)
			_check_static_stmt_class_tparams(c, file_id, s.consequent, cls_tparams)
			_check_static_stmt_class_tparams(c, file_id, s.alternate, cls_tparams)
		}
	}
}

@(private = "file")
_check_expr_class_tparams :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	expr: ast.Expr,
	cls_tparams: []ct.Type_Id,
) {
	if expr == nil {
		return
	}
	#partial switch e in expr {
	case ^ast.Paren_Expr:
		if e != nil { _check_expr_class_tparams(c, file_id, e.expression, cls_tparams) }
	case ^ast.Call_Expr:
		if e != nil {
			if e.type_arguments != nil {
				for ta in e.type_arguments.params {
					_check_type_node_class_tparams(c, file_id, ta, cls_tparams)
				}
			}
			_check_expr_class_tparams(c, file_id, e.callee, cls_tparams)
			for arg in e.arguments {
				if sp_el, is_sp := arg.(^ast.Spread_Element); is_sp {
					if sp_el != nil { _check_expr_class_tparams(c, file_id, sp_el.argument, cls_tparams) }
				} else if ae, ok := ast.argument_as_expr(arg); ok {
					_check_expr_class_tparams(c, file_id, ae, cls_tparams)
				}
			}
		}
	case ^ast.New_Expr:
		if e != nil {
			if e.type_arguments != nil {
				for ta in e.type_arguments.params {
					_check_type_node_class_tparams(c, file_id, ta, cls_tparams)
				}
			}
			_check_expr_class_tparams(c, file_id, e.callee, cls_tparams)
		}
	case ^ast.Object_Expr:
		if e != nil {
			for item in e.properties {
				#partial switch pk in item {
				case ^ast.Object_Property:
					if pk != nil {
						if .Computed in pk.flags {
							if kex, ok := ast.property_key_as_expr(pk.key); ok {
								_check_expr_class_tparams(c, file_id, kex, cls_tparams)
							}
						}
						_check_expr_class_tparams(c, file_id, pk.value, cls_tparams)
					}
				case ^ast.Object_Method_Property:
					if pk != nil {
						if .Computed in pk.flags {
							if kex, ok := ast.property_key_as_expr(pk.key); ok {
								_check_expr_class_tparams(c, file_id, kex, cls_tparams)
							}
						}
						if pk.value != nil && pk.value.body != nil {
							_check_static_member_body_class_tparams(c, file_id, pk.value.body, cls_tparams)
						}
					}
				case ^ast.Spread_Element:
					if pk != nil { _check_expr_class_tparams(c, file_id, pk.argument, cls_tparams) }
				}
			}
		}
	case ^ast.Array_Expr:
		if e != nil {
			for el in e.elements {
				if ee, ok := ast.array_elem_as_expr(el); ok {
					_check_expr_class_tparams(c, file_id, ee, cls_tparams)
				}
			}
		}
	case ^ast.Binary_Expr:
		if e != nil {
			_check_expr_class_tparams(c, file_id, e.left, cls_tparams)
			_check_expr_class_tparams(c, file_id, e.right, cls_tparams)
		}
	case ^ast.Ts_As_Expr:
		if e != nil {
			_check_expr_class_tparams(c, file_id, e.expression, cls_tparams)
			_check_type_node_class_tparams(c, file_id, e.type_annotation, cls_tparams)
		}
	case ^ast.Ts_Satisfies_Expr:
		if e != nil {
			_check_expr_class_tparams(c, file_id, e.expression, cls_tparams)
			_check_type_node_class_tparams(c, file_id, e.type_annotation, cls_tparams)
		}
	case ^ast.Ts_Type_Assertion:
		if e != nil {
			_check_expr_class_tparams(c, file_id, e.expression, cls_tparams)
			_check_type_node_class_tparams(c, file_id, e.type_annotation, cls_tparams)
		}
	}
}

@(private = "file")
_check_type_node_class_tparams :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	tn: ast.Ts_Type,
	cls_tparams: []ct.Type_Id,
) {
	if tn == nil {
		return
	}
	#partial switch n in tn {
	case ^ast.Ts_Type_Reference:
		if n != nil {
			if n.qualified == nil {
				if atom, ok := lookup_pb_atom(c, n.ident.name); ok {
					if sym := binder.resolve_name(c.pb, file_id, n.id, atom, binder.SYMBOL_TYPE_MASK | {.Alias}); sym != binder.SYMBOL_ID_NONE {
						canon := binder.get_canonical_symbol(c.pb, sym)
						for tp in cls_tparams {
							if tpd := ct.store_type_param(&c.store, tp); tpd != nil && tpd.symbol == canon {
								emit_diag(c, file_id, n.span, diag.DIAG_T_INVALID_TYPE_PARAM, "static_member_class_tparam")
								break
							}
						}
					}
				}
			}
			if n.type_arguments != nil {
				for ta in n.type_arguments.params {
					_check_type_node_class_tparams(c, file_id, ta, cls_tparams)
				}
			}
		}
	case ^ast.Ts_Array_Type:
		if n != nil { _check_type_node_class_tparams(c, file_id, n.element_type, cls_tparams) }
	case ^ast.Ts_Union_Type:
		if n != nil {
			for sub in n.types { _check_type_node_class_tparams(c, file_id, sub, cls_tparams) }
		}
	case ^ast.Ts_Intersection_Type:
		if n != nil {
			for sub in n.types { _check_type_node_class_tparams(c, file_id, sub, cls_tparams) }
		}
	case ^ast.Ts_Parenthesized_Type:
		if n != nil { _check_type_node_class_tparams(c, file_id, n.type_annotation, cls_tparams) }
	}
}

// Evaluate computed enum member initializers while resolving sibling enum member identifiers
// (e.g. `enum E { A = "foo".length, B = A + 1 }`) AND respecting locally shadowed `Infinity`/`NaN`.
@(private = "file", require_results)
_check_enum_member_init_expr :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	enum_sym: ^binder.Check_Symbol,
	expr: ast.Expr,
	mb_mark: Member_Builder_Mark,
) -> ct.Type_Id {
	inner := ast.expr_without_parens(expr)
	#partial switch e in inner {
	case ^ast.Ident_Ref:
		if e == nil {
			return ct.TYPE_ERROR
		}
		m_atom := intern_str(c, e.name)
		// 1. Check already-evaluated sibling members of this enum!
		if prev, found := member_builder_find_prop(c, mb_mark, m_atom); found {
			return prev.type_id
		}
		// 2. Check forward/merged member in `enum_sym.exports`.
		if enum_sym != nil && enum_sym.exports != binder.SYMBOL_TABLE_ID_NONE {
			if pb_atom, ok := lookup_pb_atom(c, e.name); ok {
				if ms, found := binder.symbol_table_pool_get(&c.pb.tables, enum_sym.exports, pb_atom); found {
					canon := binder.get_canonical_symbol(c.pb, ms)
					if int(canon) < len(c.symbol_types) && c.symbol_types[canon] != ct.TYPE_NONE {
						return c.symbol_types[canon]
					}
					return ct.TYPE_NUMBER
				}
			}
		}
		// 3. Respect locally shadowed `Infinity` / `NaN` (TS18033: shadowed binding is NOT a numeric constant).
		if e.name == "Infinity" || e.name == "NaN" {
			if pb_atom, ok := lookup_pb_atom(c, e.name); ok {
				if sym := binder.resolve_name(c.pb, file_id, e.id, pb_atom, binder.SYMBOL_VALUE_MASK | {.Alias}); sym != binder.SYMBOL_ID_NONE && !_is_global_symbol(c, sym) {
					return get_type_of_symbol(c, sym)
				}
			}
			return ct.TYPE_NUMBER
		}
		return check_expr(c, file_id, expr)

	case ^ast.Unary_Expr:
		if e != nil {
			_ = _check_enum_member_init_expr(c, file_id, enum_sym, e.argument, mb_mark)
			#partial switch e.op {
			case .Unary_Plus, .Unary_Negation, .Bitwise_Not:
				return ct.TYPE_NUMBER
			case .Logical_Not:
				return ct.TYPE_BOOLEAN
			case .Typeof:
				return ct.TYPE_STRING
			case .Void:
				return ct.TYPE_UNDEFINED
			}
		}

	case ^ast.Binary_Expr:
		if e != nil {
			lt := _check_enum_member_init_expr(c, file_id, enum_sym, e.left, mb_mark)
			rt := _check_enum_member_init_expr(c, file_id, enum_sym, e.right, mb_mark)
			#partial switch e.op {
			case .Addition:
				lf := ct.store_flags(&c.store, lt)
				rf := ct.store_flags(&c.store, rt)
				if (lf & ct.TYPE_FLAGS_STRING_LIKE) != {} || (rf & ct.TYPE_FLAGS_STRING_LIKE) != {} {
					return ct.TYPE_STRING
				}
				return ct.TYPE_NUMBER
			case .Subtraction, .Multiplication, .Division, .Remainder, .Exponential,
			     .Shift_Left, .Shift_Right, .Shift_Right_Zero_Fill,
			     .Bitwise_Or, .Bitwise_Xor, .Bitwise_And:
				return ct.TYPE_NUMBER
			case .Equality, .Inequality, .Strict_Equality, .Strict_Inequality,
			     .Less_Than, .Less_Equal_Than, .Greater_Than, .Greater_Equal_Than, .In, .Instanceof:
				return ct.TYPE_BOOLEAN
			}
		}

	case ^ast.Conditional_Expr:
		if e != nil {
			_ = _check_enum_member_init_expr(c, file_id, enum_sym, e.test, mb_mark)
			ct_t := _check_enum_member_init_expr(c, file_id, enum_sym, e.consequent, mb_mark)
			at_t := _check_enum_member_init_expr(c, file_id, enum_sym, e.alternate, mb_mark)
			u, _ := ct.make_union2(&c.store, ct_t, at_t)
			return u
		}
	}
	return check_expr(c, file_id, expr)
}
