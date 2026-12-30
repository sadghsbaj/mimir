#+vet explicit-allocators
// Symbol resolution entry points, variables, functions, type aliases, enums, namespaces, and ambient modules.
package checker

import "core:math"
import "core:strings"
import "mimir:ast"
import "mimir:diag"
import "mimir:str"
import "mimir:syntax"
import binder "mimir_check:binder"
import program "mimir_check:program"
import ct "mimir_check:types"

// =============================================================================
// Value-Side & Type-Side Symbol Resolution
// =============================================================================

// Compute (and cache) the value-side type of `sym_id` (variables, functions,
// Resolve an alias symbol respecting `esModuleInterop` / `allowSyntheticDefaultImports`
// and Node16/NodeNext ESM->CJS default import semantics.
@(private = "package", require_results)
_is_unresolved_or_shorthand_alias_symbol :: proc(c: ^Checker, sym: ^binder.Check_Symbol) -> bool {
	if sym == nil || (.Alias not_in sym.flags) {
		return false
	}
	if _alias_targets_shorthand_ambient_module(c, sym) {
		return true
	}
	if _, ok := _resolve_alias(c, sym.id); ok {
		return false
	}
	if _, ok := _resolve_wildcard_ambient_alias(c, sym); ok {
		return false
	}
	return true
}

@(private = "package", require_results)
_resolve_alias :: proc(c: ^Checker, sym_id: binder.Symbol_Id) -> (binder.Symbol_Id, bool) {
	allow_synth := c.opts.es_module_interop || c.opts.allow_synthetic_default_imports
	sym := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, sym_id))
	ainfo := binder.symbol_alias_info(c.pb, sym) if (sym != nil && .Alias in sym.flags) else nil

	// Under Node16/NodeNext, an ESM file default-importing a CJS file (`import d from './a.cjs'`)
	// ALWAYS receives the CJS `module.exports` object (i.e. `export =` if present, else the whole
	// CJS module namespace object — even if the CJS file also has `export default ...`).
	if ainfo != nil && ainfo.kind == .Default_Import && len(ainfo.specifier) > 0 &&
		(c.opts.module == .Node16 || c.opts.module == .NodeNext) && !_is_cjs_module_file(c, ainfo.file) {
		if target_file, has_edge := binder.program_binder_get_module_edge(c.pb, ainfo.file, ainfo.specifier); has_edge {
			if tf := binder.get_file(c.pb, target_file); tf != nil && tf.module_symbol != binder.SYMBOL_ID_NONE && _is_cjs_module_file(c, target_file) {
				if tf.export_assignment != binder.SYMBOL_ID_NONE {
					if eq_res, eq_ok := binder.resolve_alias(c.pb, tf.export_assignment, allow_synth); eq_ok {
						return eq_res, true
					}
					return binder.get_canonical_symbol(c.pb, tf.export_assignment), true
				}
				return binder.get_canonical_symbol(c.pb, tf.module_symbol), true
			}
		}
	}

	if resolved, ok := binder.resolve_alias(c.pb, sym_id, allow_synth); ok {
		return resolved, true
	}
	if !allow_synth {
		return binder.SYMBOL_ID_NONE, false
	}
	// Under `allowSyntheticDefaultImports` / `esModuleInterop`, a default import (including
	// `import { default as Foo }` and `export { default } from "..."`) targeting a named-only
	// ambient module or a `.d.ts`/CJS module synthesizes the module namespace symbol as its default export.
	if ainfo == nil || len(ainfo.specifier) == 0 {
		return binder.SYMBOL_ID_NONE, false
	}
	is_default_lookup := ainfo.kind == .Default_Import ||
		((ainfo.kind == .Named_Import || ainfo.kind == .Re_Export) && ainfo.export_name == str.ATOM_DEFAULT)
	if !is_default_lookup {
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

@(private = "package", require_results)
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
		// Fallback for named imports / re-exports targeting value-typed `export =` modules
		// (e.g. `import { join, extname } from "node:path"` where `const path: path.PlatformPath; export = path;`,
		// or `export = Class` static members / `export * from` such modules).
		if !c.resolving_value[sym_id] {
			c.resolving_value[sym_id] = true
			eq_prop, eq_ok := _resolve_alias_export_equals_property(c, sym)
			c.resolving_value[sym_id] = false
			if eq_ok {
				if _can_cache_symbol_result(c, hits_before, eq_prop.type_id) {
					c.symbol_types[sym_id] = eq_prop.type_id
				}
				return eq_prop.type_id
			}
		}
		// Fallback for qualified entity-name `export default obj.prop` / `export = obj.prop`
		// where `obj` is a runtime variable rather than a namespace/class/enum symbol.
		if ak := binder.symbol_alias_kind(c.pb, sym); ak == .Default_Export_Ident || ak == .Export_Assignment {
			t := _resolve_export_value_symbol_type(c, sym)
			if _can_cache_symbol_result(c, hits_before, t) {
				c.symbol_types[sym_id] = t
			}
			return t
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

	decl_file := sym.value_declaration.file
	if decl_file == binder.FILE_ID_NONE && binder.symbol_has_decls(sym) {
		decl_file = binder.symbol_first_decl(sym).file
	}
	xf_guard := _enter_cross_file_budget(c, decl_file)
	defer _exit_cross_file_budget(c, xf_guard)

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

	decl_file := binder.symbol_first_decl(sym).file if binder.symbol_has_decls(sym) else binder.FILE_ID_NONE
	xf_guard := _enter_cross_file_budget(c, decl_file)
	defer _exit_cross_file_budget(c, xf_guard)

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
		c.circular_alias_hits += 1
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
		if _can_drain_pending_constraint_checks(c) {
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
			parent_t := get_type_of_symbol(c, sym.parent) if (.Static in flags) else get_declared_type_of_symbol(c, sym.parent)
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
			save_this := c.cur_this_type
			save_cls := c.cur_class_sym
			if enc_this, enc_cls, has_enc := _enclosing_decl_this_type(c, decl_ref.file, d.id); has_enc {
				c.cur_this_type = enc_this
				c.cur_class_sym = enc_cls
			}
			defer {
				c.cur_this_type = save_this
				c.cur_class_sym = save_cls
			}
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
			// Restore lexical `this` / class context of the declarator's own enclosing scope so
			// lazy resolution from inside a nested method (e.g. `test(this: TestContext) { ... limit ... }`)
			// never leaks the inner method's `cur_this_type` into `let limit = this.prep(...)`!
			save_this := c.cur_this_type
			save_cls := c.cur_class_sym
			if enc_this, enc_cls, has_enc := _enclosing_decl_this_type(c, decl_ref.file, d.id); has_enc {
				c.cur_this_type = enc_this
				c.cur_class_sym = enc_cls
			}
			defer {
				c.cur_this_type = save_this
				c.cur_class_sym = save_cls
			}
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
			// Suppress diagnostics during speculative initializer inference here so
			// `_check_variable_declaration` remains the single authoritative diagnostic pass
			// (prevents duplicate diagnostics on self-referencing initializers like
			// `const promise = new Promise(resolve => { ... return promise; })`).
			save_init_diags := c.diags
			c.diags = nil
			init_t := check_expr(c, decl_ref.file, d.init)
			c.diags = save_init_diags
			if is_const {
				return _strip_fresh_objects_only(c, init_t)
			}
			wt := widen_fresh_type(c, init_t)
			if !_expr_is_type_assertion(d.init) {
				wt = widen_unique_symbols(c, wt)
			}
			return wt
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
				save_this := c.cur_this_type
				save_cls := c.cur_class_sym
				if enc_this, enc_cls, has_enc := _enclosing_decl_this_type(c, file_id, n.id); has_enc {
					c.cur_this_type = enc_this
					c.cur_class_sym = enc_cls
				}
				defer {
					c.cur_this_type = save_this
					c.cur_class_sym = save_cls
				}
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

// Resolve the lexical `this` type and enclosing class symbol of `node_id`'s own declaration scope
// (skipping arrow functions, which inherit outer `this`). Returns `found = false` when enclosed
// directly by an object-literal method whose contextual `ThisType` is only known at the call site.
@(private = "file", require_results)
_enclosing_decl_this_type :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	node_id: syntax.Node_Id,
) -> (this_type: ct.Type_Id, class_sym: binder.Symbol_Id, found: bool) {
	f := binder.get_file(c.pb, file_id)
	if f == nil || node_id == syntax.NODE_ID_NONE || int(node_id) >= len(f.parents) {
		return ct.TYPE_NONE, binder.SYMBOL_ID_NONE, false
	}
	cur := f.parents[node_id]
	for _ in 0 ..< 64 {
		if cur == syntax.NODE_ID_NONE || int(cur) >= len(f.nodes) {
			break
		}
		#partial switch n in f.nodes[cur] {
		case ^ast.Function_Node:
			if n == nil {
				return ct.TYPE_NONE, binder.SYMBOL_ID_NONE, true
			}
			enc_cls := binder.SYMBOL_ID_NONE
			is_static_method := false
			is_obj_method := false
			if int(n.id) < len(f.parents) {
				p_id := f.parents[n.id]
				if p_id != syntax.NODE_ID_NONE && int(p_id) < len(f.nodes) {
					#partial switch p in f.nodes[p_id] {
					case ^ast.Method_Definition:
						if p != nil {
							is_static_method = .Static in p.flags
							if int(p.id) < len(f.parents) {
								cb_id := f.parents[p.id]
								if cb_id != syntax.NODE_ID_NONE && int(cb_id) < len(f.parents) {
									cls_id := f.parents[cb_id]
									if cls_id != syntax.NODE_ID_NONE && int(cls_id) < len(f.nodes) {
										if _, is_cls := f.nodes[cls_id].(^ast.Class_Node); is_cls {
											enc_cls = _node_symbol(c, file_id, cls_id)
										}
									}
								}
							}
						}
					case ^ast.Object_Property:
						is_obj_method = true
					}
				}
			}
			if n.this_param != nil && n.this_param.type_annotation != nil {
				save_diags := c.diags
				c.diags = nil
				tp := get_type_from_type_annotation(c, file_id, n.this_param.type_annotation)
				c.diags = save_diags
				return tp, enc_cls, true
			}
			if enc_cls != binder.SYMBOL_ID_NONE {
				save_diags := c.diags
				c.diags = nil
				defer c.diags = save_diags
				if is_static_method {
					return get_type_of_symbol(c, enc_cls), enc_cls, true
				}
				inst_t := get_declared_type_of_symbol(c, enc_cls)
				if inst_obj := ct.store_object(&c.store, inst_t); inst_obj != nil && inst_obj.this_type != ct.TYPE_NONE {
					return inst_obj.this_type, enc_cls, true
				}
				return inst_t, enc_cls, true
			}
			if is_obj_method {
				return ct.TYPE_NONE, binder.SYMBOL_ID_NONE, false
			}
			return ct.TYPE_NONE, binder.SYMBOL_ID_NONE, true

		case ^ast.Property_Definition:
			if n != nil && int(n.id) < len(f.parents) {
				cb_id := f.parents[n.id]
				if cb_id != syntax.NODE_ID_NONE && int(cb_id) < len(f.parents) {
					cls_id := f.parents[cb_id]
					if cls_id != syntax.NODE_ID_NONE && int(cls_id) < len(f.nodes) {
						if _, is_cls := f.nodes[cls_id].(^ast.Class_Node); is_cls {
							enc_cls := _node_symbol(c, file_id, cls_id)
							if enc_cls != binder.SYMBOL_ID_NONE {
								save_diags := c.diags
								c.diags = nil
								defer c.diags = save_diags
								if .Static in n.flags {
									return get_type_of_symbol(c, enc_cls), enc_cls, true
								}
								inst_t := get_declared_type_of_symbol(c, enc_cls)
								if inst_obj := ct.store_object(&c.store, inst_t); inst_obj != nil && inst_obj.this_type != ct.TYPE_NONE {
									return inst_obj.this_type, enc_cls, true
								}
								return inst_t, enc_cls, true
							}
						}
					}
				}
			}
			return ct.TYPE_NONE, binder.SYMBOL_ID_NONE, true

		case ^ast.Static_Block:
			if n != nil && int(n.id) < len(f.parents) {
				cb_id := f.parents[n.id]
				if cb_id != syntax.NODE_ID_NONE && int(cb_id) < len(f.parents) {
					cls_id := f.parents[cb_id]
					if cls_id != syntax.NODE_ID_NONE && int(cls_id) < len(f.nodes) {
						if _, is_cls := f.nodes[cls_id].(^ast.Class_Node); is_cls {
							enc_cls := _node_symbol(c, file_id, cls_id)
							if enc_cls != binder.SYMBOL_ID_NONE {
								save_diags := c.diags
								c.diags = nil
								ctor_t := get_type_of_symbol(c, enc_cls)
								c.diags = save_diags
								return ctor_t, enc_cls, true
							}
						}
					}
				}
			}
			return ct.TYPE_NONE, binder.SYMBOL_ID_NONE, true

		case ^ast.Program, ^ast.Ts_Module_Block:
			return ct.TYPE_NONE, binder.SYMBOL_ID_NONE, true
		}
		cur = f.parents[cur]
	}
	return ct.TYPE_NONE, binder.SYMBOL_ID_NONE, false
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
		if sym_ptr := binder.get_symbol(c.pb, sym_id); sym_ptr != nil {
			_populate_function_expando_props(c, sym_ptr, obj_id)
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
		if sym_ptr := binder.get_symbol(c.pb, sym_id); sym_ptr != nil {
			_populate_function_expando_props(c, sym_ptr, obj_id)
		}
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
	// Pre-cache callable shell BEFORE building parameter/return type annotations so
	// self-referential function signatures (`function f(): typeof f`, `function f(n: typeof f): string`,
	// `function maker(): typeof maker.Bar`, `function fn() { return fn.n; }`) resolve cleanly
	// without false `T3157 circular_type`!
	c.symbol_types[sym.id] = obj_id

	// Pre-populate ONLY class/namespace/enum exports from a merged namespace BEFORE building
	// signatures (`function maker(): typeof maker.Bar`), deferring variable exports (which may
	// call `point(0, 0)` as in `mergedDeclarations1.ts`) until call signatures are attached!
	if sym.exports != binder.SYMBOL_TABLE_ID_NONE {
		_populate_non_var_namespace_exports(c, obj_id, sym.exports)
	}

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

		// Attach a placeholder callable signature (with type parameter shells already registered)
		// onto `obj_id` BEFORE evaluating parameter/return annotations and default initializers so
		// self-referential generic instantiations (`declare function foo<T>(t: T): typeof foo<T>`)
		// and mutually recursive default initializers (`function foo(a = bar()) {}`) see `obj_id`
		// as callable/generic instead of `{}`!
		shell_tps_stack: [8]ct.Type_Id = ---
		shell_tps: []ct.Type_Id
		shell_tps_heap := false
		if fn.type_parameters != nil {
			shell_tps, shell_tps_heap = _register_type_param_shells_buf(c, ref.file, fn.type_parameters, shell_tps_stack[:])
		}
		shell_sig, _ := ct.store_add_signature(&c.store, ct.Signature{
			type_params = shell_tps,
			return_type = ct.TYPE_ANY,
		})
		if shell_tps_heap {
			delete(shell_tps, c.heap_alloc)
		}
		_ = ct.object_add_call_sig(&c.store, obj_id, shell_sig)
		sig_slot := len(ct.object_call_sigs(&c.store, ct.store_object(&c.store, obj_id))) - 1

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
		if sigs_slice := ct.object_call_sigs(&c.store, ct.store_object(&c.store, obj_id)); sig_slot >= 0 && sig_slot < len(sigs_slice) {
			sigs_slice[sig_slot] = sig_id
		}
		if fn.body != nil && (fn.return_type == nil || _is_js_file_id(c, ref.file)) {
			if pending_len < len(pending_buf) {
				pending_buf[pending_len] = _Pending_Fn_Sig{file_id = ref.file, fn = fn, sig_id = sig_id}
				pending_len += 1
			} else {
				_finish_function_node_signature_inference(c, ref.file, fn, sig_id)
			}
		}
	}

	// Now that all call signatures are attached onto `obj_id`, populate full merged namespace
	// exports (including `export var origin = point(0, 0)`), BEFORE inferring unannotated bodies
	// (so `function fn() { return fn.n; }` sees `fn.n`).
	if sym.exports != binder.SYMBOL_TABLE_ID_NONE {
		_populate_exports_into_object(c, obj_id, sym.exports)
		_invalidate_prop_lookup_cache(c)
	}

	for i in 0 ..< pending_len {
		pb_item := pending_buf[i]
		_finish_function_node_signature_inference(c, pb_item.file_id, pb_item.fn, pb_item.sig_id)
	}

	// Scan sibling expando property assignments (`function f() {}; f.marked = true;`) and attach
	// them onto `obj_id` so `f.marked` and `new.target.marked` resolve cleanly.
	_populate_function_expando_props(c, sym, obj_id)
	return obj_id
}

@(private = "file")
_populate_non_var_namespace_exports :: proc(c: ^Checker, obj_id: ct.Type_Id, tbl_id: binder.Symbol_Table_Id) {
	entries := binder.symbol_table_pool_entries(&c.pb.tables, tbl_id)
	for e in entries {
		if str.interner_str(&c.pb.interner, e.key) == "export=" {
			continue
		}
		esym_id := binder.get_canonical_symbol(c.pb, e.sym)
		esym := binder.get_symbol(c.pb, esym_id)
		if esym == nil || (esym.flags & {.Class, .Value_Module, .Regular_Enum, .Const_Enum}) == {} {
			continue
		}
		if _, exists := ct.object_find_prop(&c.store, ct.store_object(&c.store, obj_id), e.key); exists {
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
		cur_id := syntax.NODE_ID_NONE
		#partial switch d in f.nodes[ref.node] {
		case ^ast.Function_Node:
			if d != nil && d.body != nil {
				cur_id = d.id
			}
		case ^ast.Variable_Declarator:
			if d != nil && d.init != nil && int(d.id) < len(f.parents) {
				// Step up from Variable_Declarator -> Variable_Declaration.
				cur_id = f.parents[d.id]
			}
		}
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
			#partial switch s in st {
			case ^ast.Expr_Stmt:
				if s != nil {
					_collect_expando_from_expr(c, ref.file, fn_name, obj_id, s.expression, &expando_props)
				}
			case ^ast.Variable_Declaration:
				if s != nil {
					for &vd in s.declarations {
						if vd.init != nil {
							_collect_expando_from_expr(c, ref.file, fn_name, obj_id, vd.init, &expando_props)
						}
					}
				}
			case ^ast.Export_Declaration:
				if s != nil && s.declaration != nil {
					if vd_stmt, is_vd := s.declaration.(^ast.Variable_Declaration); is_vd && vd_stmt != nil {
						for &vd in vd_stmt.declarations {
							if vd.init != nil {
								_collect_expando_from_expr(c, ref.file, fn_name, obj_id, vd.init, &expando_props)
							}
						}
					}
				}
			}
		}
		for ep in expando_props {
			_ = ct.object_add_prop(&c.store, obj_id, ep)
		}
		if len(expando_props) > 0 {
			_invalidate_prop_lookup_cache(c)
		}
		break
	}
}

@(private = "file")
_collect_expando_from_expr :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	fn_name: string,
	obj_id: ct.Type_Id,
	expr: ast.Expr,
	expando_props: ^[dynamic; 16]ct.Prop_Info,
) {
	cur := ast.expr_without_parens(expr)
	for _ in 0 ..< 8 {
		ae, is_ae := cur.(^ast.Assignment_Expr)
		if !is_ae || ae == nil || ae.op != .Assign {
			return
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
		if obj_ir != nil && obj_ir.name == fn_name && len(prop_name) > 0 {
			prop_atom := intern_str(c, prop_name)
			if _, exists := ct.object_find_prop(&c.store, ct.store_object(&c.store, obj_id), prop_atom); !exists {
				save_diags := c.diags
				c.diags = nil
				c.flow_state.eval_depth += 1
				rhs_t := check_expr(c, file_id, ae.right)
				c.flow_state.eval_depth -= 1
				c.diags = save_diags
				rhs_t = widen_fresh_type(c, rhs_t)
				if !_expr_is_type_assertion(ae.right) {
					rhs_t = widen_unique_symbols(c, rhs_t)
				}
				replaced := false
				for &ep in expando_props {
					if ep.name == prop_atom {
						ep.type_id, _ = ct.make_union2(&c.store, ep.type_id, rhs_t)
						replaced = true
						break
					}
				}
				if !replaced && len(expando_props) < cap(expando_props) {
					append(expando_props, ct.Prop_Info{
						name    = prop_atom,
						type_id = rhs_t,
						decl    = binder.Node_Ref{file = file_id, node = ae.id},
					})
				}
			}
			return
		}
		cur = ast.expr_without_parens(ae.right)
	}
}

@(private = "package")
_finish_function_node_signature_inference :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	fn: ^ast.Function_Node,
	sig_id: ct.Sig_Id,
	contextual_ret: ct.Type_Id = ct.TYPE_NONE,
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
		inferred := _infer_function_body_return_type(c, file_id, fn.body, is_async, is_gen, contextual_ret, &widened_tuple, fn.kind == .Expression)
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
		if contextual_ret != ct.TYPE_NONE && contextual_ret != ct.TYPE_ANY && contextual_ret != ct.TYPE_UNKNOWN &&
			is_type_assignable_to(c, ct.get_regular_type(&c.store, u), contextual_ret) {
			raw_ret = ct.get_regular_type(&c.store, u)
		} else {
			raw_ret = widen_fresh_type(c, u)
		}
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
	c.diags = _decl_diags_for_file(c, binder.Node_Ref{file = file_id, node = decl.id})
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
		c.diags = _decl_diags_for_file(c, ref)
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
				if num_v, is_num := _eval_const_enum_num(c, ref.file, sym, m.initializer, &eval_nums); is_num {
					if is_const_enum && (math.is_nan(num_v) || math.is_inf(num_v, 0)) {
						emit_diag(c, ref.file, m.span, diag.DIAG_T_INVALID_ENUM, "const_enum_non_finite")
					}
					base_lit, _ := ct.make_number_literal(&c.store, num_v)
					member_t, _ = ct.make_enum_literal(&c.store, m_sym, base_lit, sym.id)
					eval_nums[m_atom] = num_v
					next_num = num_v + 1
					has_next_num = true
					has_numeric_member = true
				} else if str_v, is_str := _eval_const_enum_str(c, ref.file, sym, m.initializer, &eval_strs); is_str {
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
					} else if ed.declare && !f.is_declaration_file && expr_t != ct.TYPE_ERROR && ct.store_kind(&c.store, expr_t) != .Literal {
						// TS1066: In ambient enum declarations member initializer must be a constant expression.
						emit_diag(c, ref.file, m.span, diag.DIAG_T_ENUM_MEMBER_INITIALIZER, "ambient_enum_non_constant")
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
_resolve_enum_entity_expr :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	expr: ast.Expr,
) -> binder.Symbol_Id {
	inner := ast.expr_without_parens(expr)
	#partial switch e in inner {
	case ^ast.Ident_Ref:
		if e == nil {
			return binder.SYMBOL_ID_NONE
		}
		atom, ok := lookup_pb_atom(c, e.name)
		if !ok {
			return binder.SYMBOL_ID_NONE
		}
		sym_id := binder.resolve_name(c.pb, file_id, e.id, atom, binder.SYMBOL_NAMESPACE_MASK | binder.SYMBOL_VALUE_MASK | {.Alias})
		if sym_id == binder.SYMBOL_ID_NONE {
			return binder.SYMBOL_ID_NONE
		}
		if res, rok := _resolve_alias(c, sym_id); rok {
			sym_id = res
		}
		return binder.get_canonical_symbol(c.pb, sym_id)
	case ^ast.Static_Member_Expr:
		if e == nil || e.optional {
			return binder.SYMBOL_ID_NONE
		}
		left_id := _resolve_enum_entity_expr(c, file_id, e.object)
		if left_id == binder.SYMBOL_ID_NONE {
			return binder.SYMBOL_ID_NONE
		}
		lsym := binder.get_symbol(c.pb, left_id)
		if lsym == nil || lsym.exports == binder.SYMBOL_TABLE_ID_NONE {
			return binder.SYMBOL_ID_NONE
		}
		ratom, ok := lookup_pb_atom(c, e.property.name)
		if !ok {
			return binder.SYMBOL_ID_NONE
		}
		mid, found := binder.symbol_table_pool_get(&c.pb.tables, lsym.exports, ratom)
		if !found {
			return binder.SYMBOL_ID_NONE
		}
		if res, rok := _resolve_alias(c, mid); rok {
			mid = res
		}
		return binder.get_canonical_symbol(c.pb, mid)
	}
	return binder.SYMBOL_ID_NONE
}

@(private = "file", require_results)
_extract_const_member_access :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	expr: ast.Expr,
) -> (target_sym: binder.Symbol_Id, prop_atom: str.Atom, ok: bool) {
	inner := ast.expr_without_parens(expr)
	#partial switch e in inner {
	case ^ast.Static_Member_Expr:
		if e != nil && !e.optional {
			if tsym := _resolve_enum_entity_expr(c, file_id, e.object); tsym != binder.SYMBOL_ID_NONE {
				return tsym, intern_str(c, e.property.name), true
			}
		}
	case ^ast.Computed_Member_Expr:
		if e != nil && !e.optional {
			key_str := ""
			has_key := false
			key_expr := ast.expr_without_parens(e.expression)
			#partial switch ke in key_expr {
			case ^ast.String_Literal:
				if ke != nil {
					key_str = string(ke.value)
					has_key = true
				}
			case ^ast.Template_Literal:
				if ke != nil && len(ke.expressions) == 0 && len(ke.quasis) == 1 {
					key_str = string(ke.quasis[0].cooked)
					has_key = true
				}
			}
			if has_key {
				if tsym := _resolve_enum_entity_expr(c, file_id, e.object); tsym != binder.SYMBOL_ID_NONE {
					return tsym, intern_str(c, key_str), true
				}
			}
		}
	}
	return binder.SYMBOL_ID_NONE, str.ATOM_NONE, false
}

@(private = "file", require_results)
_eval_const_enum_str :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	enum_sym: ^binder.Check_Symbol,
	expr: ast.Expr,
	env: ^map[str.Atom]string,
) -> (string, bool) {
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
	case ^ast.Static_Member_Expr, ^ast.Computed_Member_Expr:
		if target_sym, prop_atom, ok := _extract_const_member_access(c, file_id, inner); ok {
			if enum_sym != nil && target_sym == enum_sym.id {
				if env != nil {
					if v, found := env^[prop_atom]; found {
						return v, true
					}
				}
			} else if tsym := binder.get_symbol(c.pb, target_sym); tsym != nil && (tsym.flags & binder.SYMBOL_ENUM_MASK) != {} {
				val_t := get_type_of_symbol(c, target_sym)
				if prop, p_ok := get_property_of_type(c, val_t, prop_atom); p_ok {
					if lit := ct.store_literal(&c.store, prop.type_id); lit != nil && lit.kind == .String {
						return lit.raw_text, true
					}
				}
			}
		}
	case ^ast.Binary_Expr:
		if e != nil && e.op == .Addition {
			lv, lok := _eval_const_enum_str(c, file_id, enum_sym, e.left, env)
			rv, rok := _eval_const_enum_str(c, file_id, enum_sym, e.right, env)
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
_eval_const_enum_num :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	enum_sym: ^binder.Check_Symbol,
	expr: ast.Expr,
	env: ^map[str.Atom]f64,
) -> (f64, bool) {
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
	case ^ast.Static_Member_Expr, ^ast.Computed_Member_Expr:
		if target_sym, prop_atom, ok := _extract_const_member_access(c, file_id, inner); ok {
			if enum_sym != nil && target_sym == enum_sym.id {
				if env != nil {
					if v, found := env^[prop_atom]; found {
						return v, true
					}
				}
			} else if tsym := binder.get_symbol(c.pb, target_sym); tsym != nil && (tsym.flags & binder.SYMBOL_ENUM_MASK) != {} {
				val_t := get_type_of_symbol(c, target_sym)
				if prop, p_ok := get_property_of_type(c, val_t, prop_atom); p_ok {
					if lit := ct.store_literal(&c.store, prop.type_id); lit != nil && lit.kind == .Number {
						return lit.num_val, true
					}
				}
			}
		}
	case ^ast.Unary_Expr:
		if e != nil {
			v, ok := _eval_const_enum_num(c, file_id, enum_sym, e.argument, env)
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
			lv, lok := _eval_const_enum_num(c, file_id, enum_sym, e.left, env)
			rv, rok := _eval_const_enum_num(c, file_id, enum_sym, e.right, env)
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
	mod_file_id := binder.FILE_ID_NONE
	if binder.symbol_has_decls(sym) {
		ref := binder.symbol_first_decl(sym)
		if f := binder.get_file(c.pb, ref.file); f != nil && f.module_symbol == sym.id {
			is_es_module = true
			mod_file_id = ref.file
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

	// Also propagate value-typed `export =` properties re-exported through `export * from "..."`
	// (e.g. `export * from "node:path"` -> `import * as p from "./reexport"; p.join(...)`).
	_populate_star_export_equals_into_namespace(c, obj_id, sym, is_es_module, mod_file_id)

	// Under Node16/NodeNext, importing a CJS file via `import * as ns from './a.cjs'`
	// exposes `ns.default` pointing to the CJS module exports object itself (even if the CJS
	// file also has an `export default` property, `ns.default.a` accesses the CJS exports!).
	if is_es_module && mod_file_id != binder.FILE_ID_NONE &&
		(c.opts.module == .Node16 || c.opts.module == .NodeNext) && _is_cjs_module_file(c, mod_file_id) {
		has_eq := false
		if f := binder.get_file(c.pb, mod_file_id); f != nil && f.export_assignment != binder.SYMBOL_ID_NONE {
			has_eq = true
		}
		if !has_eq {
			if existing_def, has_def := ct.object_find_prop(&c.store, ct.store_object(&c.store, obj_id), str.ATOM_DEFAULT); has_def {
				existing_def.type_id = obj_id
			} else {
				_ = ct.object_add_prop(&c.store, obj_id, ct.Prop_Info{
					name    = str.ATOM_DEFAULT,
					type_id = obj_id,
					flags   = {.Readonly},
				})
			}
		}
	}
	return obj_id
}

@(private = "file")
_copy_type_props_onto_namespace :: proc(c: ^Checker, dst_obj: ct.Type_Id, src_t: ct.Type_Id, depth: int = 0, skip_default: bool = false) {
	if src_t == ct.TYPE_NONE || src_t == ct.TYPE_ANY || src_t == ct.TYPE_ERROR || depth >= 4 {
		return
	}
	h := ct.store_header(&c.store, src_t)
	if h == nil {
		return
	}
	#partial switch h.kind {
	case .Object:
		ensure_object_members_resolved(c, src_t)
		sobj := ct.store_object(&c.store, src_t)
		if sobj == nil {
			return
		}
		p_stack: [16]ct.Prop_Info = ---
		props, p_heap := _stack_or_heap_copy(ct.object_props(&c.store, sobj), p_stack[:], c.heap_alloc)
		defer if p_heap {
			delete(props, c.heap_alloc)
		}
		for p in props {
			if skip_default && p.name == str.ATOM_DEFAULT {
				continue
			}
			if _, exists := ct.object_find_prop(&c.store, ct.store_object(&c.store, dst_obj), p.name); !exists {
				np := p
				np.flags += {.Readonly}
				_ = ct.object_add_prop(&c.store, dst_obj, np)
			}
		}
	case .Intersection:
		if inter := ct.store_intersection(&c.store, src_t); inter != nil && len(inter.types) > 0 {
			m_stack: [8]ct.Type_Id = ---
			members, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
			defer if m_heap {
				delete(members, c.heap_alloc)
			}
			for m in members {
				_copy_type_props_onto_namespace(c, dst_obj, m, depth + 1, skip_default)
			}
		}
	}
}

@(private = "file")
_Export_Eq_Prop_State :: struct {
	visited_files: [dynamic; 32]binder.File_Id,
	visited_syms:  [dynamic; 32]binder.Symbol_Id,
	depth:         int,
}

@(private = "file", require_results)
_lookup_export_equals_value_prop :: proc(
	c: ^Checker,
	eq_t: ct.Type_Id,
	export_name: str.Atom,
) -> (ct.Prop_Info, bool) {
	if eq_t == ct.TYPE_NONE || eq_t == ct.TYPE_ERROR || eq_t == ct.TYPE_NEVER ||
		eq_t == ct.TYPE_VOID || eq_t == ct.TYPE_UNDEFINED || eq_t == ct.TYPE_NULL {
		return {}, false
	}
	if eq_t == ct.TYPE_ANY {
		return ct.Prop_Info{name = export_name, type_id = ct.TYPE_ANY}, true
	}
	h := ct.store_header(&c.store, eq_t)
	if h == nil {
		return {}, false
	}
	#partial switch h.kind {
	case .Object, .Intersection, .Union, .Mapped, .Conditional, .Indexed_Access, .Substitution, .Type_Parameter:
		return get_property_of_type(c, eq_t, export_name)
	}
	return {}, false
}

// Resolve a named value export from a module whose value is defined by `export = expr`
// (e.g. `const path: path.PlatformPath; export = path;` or `class C { static f(): void } export = C;`),
// traversing `export * from "..."` chains with cycle protection.
@(private = "package", require_results)
_resolve_module_export_equals_property :: proc(
	c: ^Checker,
	target_file: binder.File_Id,
	amb_mod: binder.Symbol_Id,
	export_name: str.Atom,
) -> (ct.Prop_Info, bool) {
	state: _Export_Eq_Prop_State
	return _resolve_module_export_equals_property_rec(c, target_file, amb_mod, export_name, &state)
}

@(private = "file", require_results)
_resolve_module_export_equals_property_rec :: proc(
	c: ^Checker,
	target_file: binder.File_Id,
	amb_mod: binder.Symbol_Id,
	export_name: str.Atom,
	state: ^_Export_Eq_Prop_State,
) -> (ct.Prop_Info, bool) {
	if state.depth >= 16 || export_name == str.ATOM_NONE || export_name == str.ATOM_DEFAULT {
		return {}, false
	}
	state.depth += 1
	defer state.depth -= 1

	if target_file != binder.FILE_ID_NONE {
		for v in state.visited_files {
			if v == target_file {
				return {}, false
			}
		}
		if len(state.visited_files) >= cap(state.visited_files) {
			return {}, false
		}
		append(&state.visited_files, target_file)
		defer _ = pop(&state.visited_files)

		tf := binder.get_file(c.pb, target_file)
		if tf == nil {
			return {}, false
		}
		if tf.export_assignment != binder.SYMBOL_ID_NONE {
			eq_t := get_type_of_symbol(c, tf.export_assignment)
			if prop, ok := _lookup_export_equals_value_prop(c, eq_t, export_name); ok {
				return prop, true
			}
		}
		for se in tf.star_exports {
			if se.owner_sym != binder.SYMBOL_ID_NONE || len(se.specifier) == 0 {
				continue
			}
			if sub_fid, has_edge := binder.program_binder_get_module_edge(c.pb, target_file, se.specifier); has_edge {
				if sf := binder.get_file(c.pb, sub_fid); sf != nil && (sf.module_symbol != binder.SYMBOL_ID_NONE || sf.export_assignment != binder.SYMBOL_ID_NONE) {
					if prop, ok := _resolve_module_export_equals_property_rec(c, sub_fid, binder.SYMBOL_ID_NONE, export_name, state); ok {
						return prop, true
					}
					continue
				}
			}
			if sub_amb := binder.get_ambient_module(c.pb, se.specifier); sub_amb != binder.SYMBOL_ID_NONE {
				if prop, ok := _resolve_module_export_equals_property_rec(c, binder.FILE_ID_NONE, sub_amb, export_name, state); ok {
					return prop, true
				}
			}
		}
		return {}, false
	}

	if amb_mod != binder.SYMBOL_ID_NONE {
		canon_mod := binder.get_canonical_symbol(c.pb, amb_mod)
		for v in state.visited_syms {
			if v == canon_mod {
				return {}, false
			}
		}
		if len(state.visited_syms) >= cap(state.visited_syms) {
			return {}, false
		}
		append(&state.visited_syms, canon_mod)
		defer _ = pop(&state.visited_syms)

		mod := binder.get_symbol(c.pb, canon_mod)
		if mod == nil {
			return {}, false
		}
		if mod.exports != binder.SYMBOL_TABLE_ID_NONE {
			if eq_atom, eq_ok := lookup_pb_atom(c, "export="); eq_ok {
				if eq_sym, found := binder.symbol_table_pool_get(&c.pb.tables, mod.exports, eq_atom); found {
					eq_t := get_type_of_symbol(c, eq_sym)
					if prop, ok := _lookup_export_equals_value_prop(c, eq_t, export_name); ok {
						return prop, true
					}
				}
			}
		}
		last_file := binder.FILE_ID_NONE
		it := binder.symbol_decl_iter(c.pb, mod)
		for ref in binder.symbol_decl_next(&it) {
			if ref.file == last_file {
				continue
			}
			last_file = ref.file
			df := binder.get_file(c.pb, ref.file)
			if df == nil || len(df.star_exports) == 0 {
				continue
			}
			for se in df.star_exports {
				if se.owner_sym == binder.SYMBOL_ID_NONE || len(se.specifier) == 0 {
					continue
				}
				if binder.get_canonical_symbol(c.pb, se.owner_sym) != canon_mod {
					continue
				}
				if sub_fid, has_edge := binder.program_binder_get_module_edge(c.pb, ref.file, se.specifier); has_edge {
					if sf := binder.get_file(c.pb, sub_fid); sf != nil && (sf.module_symbol != binder.SYMBOL_ID_NONE || sf.export_assignment != binder.SYMBOL_ID_NONE) {
						if prop, ok := _resolve_module_export_equals_property_rec(c, sub_fid, binder.SYMBOL_ID_NONE, export_name, state); ok {
							return prop, true
						}
						continue
					}
				}
				if sub_amb := binder.get_ambient_module(c.pb, se.specifier); sub_amb != binder.SYMBOL_ID_NONE {
					if prop, ok := _resolve_module_export_equals_property_rec(c, binder.FILE_ID_NONE, sub_amb, export_name, state); ok {
						return prop, true
					}
				}
			}
		}
	}
	return {}, false
}

// Resolve a named import / re-export / local-export alias chain targeting a value-typed `export =` property.
@(private = "package", require_results)
_resolve_alias_export_equals_property :: proc(
	c: ^Checker,
	sym_in: ^binder.Check_Symbol,
) -> (ct.Prop_Info, bool) {
	if c == nil || sym_in == nil || (.Alias not_in sym_in.flags) {
		return {}, false
	}
	visited: [dynamic; 16]binder.Symbol_Id
	cur := sym_in
	for _ in 0 ..< 16 {
		if cur == nil || (.Alias not_in cur.flags) {
			return {}, false
		}
		for v in visited {
			if v == cur.id {
				return {}, false
			}
		}
		if len(visited) >= cap(visited) {
			return {}, false
		}
		append(&visited, cur.id)

		ainfo := binder.symbol_alias_info(c.pb, cur)
		if ainfo == nil {
			return {}, false
		}
		#partial switch ainfo.kind {
		case .Local_Export:
			f := binder.get_file(c.pb, ainfo.file)
			if f == nil || f.program == nil || ainfo.export_name == str.ATOM_NONE {
				return {}, false
			}
			if locals := f.node_locals[f.program.id]; locals != binder.SYMBOL_TABLE_ID_NONE {
				if local_sym, ok := binder.symbol_table_pool_get(&c.pb.tables, locals, ainfo.export_name); ok {
					next_id := binder.get_canonical_symbol(c.pb, local_sym)
					if next_id != cur.id {
						cur = binder.get_symbol(c.pb, next_id)
						continue
					}
				}
			}
			return {}, false

		case .Named_Import, .Re_Export:
			if len(ainfo.specifier) == 0 || ainfo.export_name == str.ATOM_NONE || ainfo.export_name == str.ATOM_DEFAULT {
				return {}, false
			}
			target_file, has_edge := binder.program_binder_get_module_edge(c.pb, ainfo.file, ainfo.specifier)
			if has_edge {
				if tf := binder.get_file(c.pb, target_file); tf == nil || (tf.module_symbol == binder.SYMBOL_ID_NONE && tf.export_assignment == binder.SYMBOL_ID_NONE) {
					has_edge = false
				}
			}
			if has_edge {
				if exp_sym, amb := binder.resolve_module_export(c.pb, target_file, ainfo.export_name, emit_diag = false); !amb && exp_sym != binder.SYMBOL_ID_NONE {
					next_id := binder.get_canonical_symbol(c.pb, exp_sym)
					if next_id != cur.id {
						if next_sym := binder.get_symbol(c.pb, next_id); next_sym != nil && (.Alias in next_sym.flags) {
							cur = next_sym
							continue
						}
					}
					return {}, false
				}
				return _resolve_module_export_equals_property(c, target_file, binder.SYMBOL_ID_NONE, ainfo.export_name)
			}
			amb_mod := binder.get_ambient_module(c.pb, ainfo.specifier)
			if amb_mod == binder.SYMBOL_ID_NONE && c.prog != nil {
				if _, matched_sym, ok := program.program_match_ambient_module(c.prog, ainfo.specifier); ok {
					amb_mod = matched_sym
				}
			}
			if amb_mod != binder.SYMBOL_ID_NONE {
				canon_amb := binder.get_canonical_symbol(c.pb, amb_mod)
				if mod := binder.get_symbol(c.pb, canon_amb); mod != nil && mod.exports != binder.SYMBOL_TABLE_ID_NONE {
					if exp_sym, found := binder.symbol_table_pool_get(&c.pb.tables, mod.exports, ainfo.export_name); found {
						next_id := binder.get_canonical_symbol(c.pb, exp_sym)
						if next_id != cur.id {
							if next_sym := binder.get_symbol(c.pb, next_id); next_sym != nil && (.Alias in next_sym.flags) {
								cur = next_sym
								continue
							}
						}
						return {}, false
					}
				}
				return _resolve_module_export_equals_property(c, binder.FILE_ID_NONE, canon_amb, ainfo.export_name)
			}
			return {}, false

		case:
			return {}, false
		}
	}
	return {}, false
}

@(private = "file")
_populate_star_export_equals_into_namespace :: proc(
	c: ^Checker,
	dst_obj: ct.Type_Id,
	sym: ^binder.Check_Symbol,
	is_es_module: bool,
	mod_file_id: binder.File_Id,
) {
	state: _Export_Eq_Prop_State
	if is_es_module {
		if mod_file_id == binder.FILE_ID_NONE {
			return
		}
		f := binder.get_file(c.pb, mod_file_id)
		if f == nil || len(f.star_exports) == 0 {
			return
		}
		append(&state.visited_files, mod_file_id)
		for se in f.star_exports {
			if se.owner_sym != binder.SYMBOL_ID_NONE || se.is_type_only || len(se.specifier) == 0 {
				continue
			}
			if sub_fid, has_edge := binder.program_binder_get_module_edge(c.pb, mod_file_id, se.specifier); has_edge {
				if sf := binder.get_file(c.pb, sub_fid); sf != nil && (sf.module_symbol != binder.SYMBOL_ID_NONE || sf.export_assignment != binder.SYMBOL_ID_NONE) {
					_copy_star_export_equals_rec(c, dst_obj, sub_fid, binder.SYMBOL_ID_NONE, &state)
					continue
				}
			}
			if sub_amb := binder.get_ambient_module(c.pb, se.specifier); sub_amb != binder.SYMBOL_ID_NONE {
				_copy_star_export_equals_rec(c, dst_obj, binder.FILE_ID_NONE, sub_amb, &state)
			}
		}
		return
	}
	if sym == nil || (.Ambient not_in sym.flags) {
		return
	}
	canon_mod := binder.get_canonical_symbol(c.pb, sym.id)
	append(&state.visited_syms, canon_mod)
	last_file := binder.FILE_ID_NONE
	it := binder.symbol_decl_iter(c.pb, sym)
	for ref in binder.symbol_decl_next(&it) {
		if ref.file == last_file {
			continue
		}
		last_file = ref.file
		df := binder.get_file(c.pb, ref.file)
		if df == nil || len(df.star_exports) == 0 {
			continue
		}
		for se in df.star_exports {
			if se.owner_sym == binder.SYMBOL_ID_NONE || se.is_type_only || len(se.specifier) == 0 {
				continue
			}
			if binder.get_canonical_symbol(c.pb, se.owner_sym) != canon_mod {
				continue
			}
			if sub_fid, has_edge := binder.program_binder_get_module_edge(c.pb, ref.file, se.specifier); has_edge {
				if sf := binder.get_file(c.pb, sub_fid); sf != nil && (sf.module_symbol != binder.SYMBOL_ID_NONE || sf.export_assignment != binder.SYMBOL_ID_NONE) {
					_copy_star_export_equals_rec(c, dst_obj, sub_fid, binder.SYMBOL_ID_NONE, &state)
					continue
				}
			}
			if sub_amb := binder.get_ambient_module(c.pb, se.specifier); sub_amb != binder.SYMBOL_ID_NONE {
				_copy_star_export_equals_rec(c, dst_obj, binder.FILE_ID_NONE, sub_amb, &state)
			}
		}
	}
}

@(private = "file")
_copy_star_export_equals_rec :: proc(
	c: ^Checker,
	dst_obj: ct.Type_Id,
	target_file: binder.File_Id,
	amb_mod: binder.Symbol_Id,
	state: ^_Export_Eq_Prop_State,
) {
	if state.depth >= 16 {
		return
	}
	state.depth += 1
	defer state.depth -= 1

	if target_file != binder.FILE_ID_NONE {
		for v in state.visited_files {
			if v == target_file {
				return
			}
		}
		if len(state.visited_files) >= cap(state.visited_files) {
			return
		}
		append(&state.visited_files, target_file)
		tf := binder.get_file(c.pb, target_file)
		if tf == nil {
			return
		}
		if tf.export_assignment != binder.SYMBOL_ID_NONE {
			eq_t := get_type_of_symbol(c, tf.export_assignment)
			_copy_type_props_onto_namespace(c, dst_obj, eq_t, 0, true)
		}
		for se in tf.star_exports {
			if se.owner_sym != binder.SYMBOL_ID_NONE || se.is_type_only || len(se.specifier) == 0 {
				continue
			}
			if sub_fid, has_edge := binder.program_binder_get_module_edge(c.pb, target_file, se.specifier); has_edge {
				if sf := binder.get_file(c.pb, sub_fid); sf != nil && (sf.module_symbol != binder.SYMBOL_ID_NONE || sf.export_assignment != binder.SYMBOL_ID_NONE) {
					_copy_star_export_equals_rec(c, dst_obj, sub_fid, binder.SYMBOL_ID_NONE, state)
					continue
				}
			}
			if sub_amb := binder.get_ambient_module(c.pb, se.specifier); sub_amb != binder.SYMBOL_ID_NONE {
				_copy_star_export_equals_rec(c, dst_obj, binder.FILE_ID_NONE, sub_amb, state)
			}
		}
		return
	}

	if amb_mod != binder.SYMBOL_ID_NONE {
		canon_mod := binder.get_canonical_symbol(c.pb, amb_mod)
		for v in state.visited_syms {
			if v == canon_mod {
				return
			}
		}
		if len(state.visited_syms) >= cap(state.visited_syms) {
			return
		}
		append(&state.visited_syms, canon_mod)
		mod := binder.get_symbol(c.pb, canon_mod)
		if mod == nil {
			return
		}
		if mod.exports != binder.SYMBOL_TABLE_ID_NONE {
			if eq_atom, eq_ok := lookup_pb_atom(c, "export="); eq_ok {
				if eq_sym, found := binder.symbol_table_pool_get(&c.pb.tables, mod.exports, eq_atom); found {
					eq_t := get_type_of_symbol(c, eq_sym)
					_copy_type_props_onto_namespace(c, dst_obj, eq_t, 0, true)
				}
			}
		}
		last_file := binder.FILE_ID_NONE
		it := binder.symbol_decl_iter(c.pb, mod)
		for ref in binder.symbol_decl_next(&it) {
			if ref.file == last_file {
				continue
			}
			last_file = ref.file
			df := binder.get_file(c.pb, ref.file)
			if df == nil || len(df.star_exports) == 0 {
				continue
			}
			for se in df.star_exports {
				if se.owner_sym == binder.SYMBOL_ID_NONE || se.is_type_only || len(se.specifier) == 0 {
					continue
				}
				if binder.get_canonical_symbol(c.pb, se.owner_sym) != canon_mod {
					continue
				}
				if sub_fid, has_edge := binder.program_binder_get_module_edge(c.pb, ref.file, se.specifier); has_edge {
					if sf := binder.get_file(c.pb, sub_fid); sf != nil && (sf.module_symbol != binder.SYMBOL_ID_NONE || sf.export_assignment != binder.SYMBOL_ID_NONE) {
						_copy_star_export_equals_rec(c, dst_obj, sub_fid, binder.SYMBOL_ID_NONE, state)
						continue
					}
				}
				if sub_amb := binder.get_ambient_module(c.pb, se.specifier); sub_amb != binder.SYMBOL_ID_NONE {
					_copy_star_export_equals_rec(c, dst_obj, binder.FILE_ID_NONE, sub_amb, state)
				}
			}
		}
	}
}

@(private = "package")
_populate_exports_into_object :: proc(c: ^Checker, obj_id: ct.Type_Id, tbl_id: binder.Symbol_Table_Id, is_es_module: bool = false) {
	entries := binder.symbol_table_pool_entries(&c.pb.tables, tbl_id)
	// Pass 1 (internal namespaces): Pre-register nested namespace shells on `obj_id` BEFORE
	// evaluating sibling/nested initializers so `namespace X.Y.base.Z { export var f = X.Y.base.f; }`
	// sees `X.Y.base` already attached on `X` (`declarationEmitNameConflicts2.ts`)!
	if !is_es_module {
		for e in entries {
			if str.interner_str(&c.pb.interner, e.key) == "export=" {
				continue
			}
			esym_id := binder.get_canonical_symbol(c.pb, e.sym)
			esym := binder.get_symbol(c.pb, esym_id)
			if esym == nil || (.Value_Module not_in esym.flags) || (.Class in esym.flags) || (.Function in esym.flags) || (esym.flags & binder.SYMBOL_ENUM_MASK) != {} {
				continue
			}
			if int(esym_id) < len(c.symbol_types) && c.symbol_types[esym_id] == ct.TYPE_NONE {
				// Leave `.Members_Resolved` unset so forward references (`typeof constants.DONT_CONTEXTIFY`)
				// materialize `sub_obj` on demand via `ensure_object_members_resolved`!
				if sub_obj, s_err := ct.make_object_type(&c.store, {.Anonymous, .Base_Types_Resolved}, esym_id, esym.name); s_err == nil {
					c.symbol_types[esym_id] = sub_obj
					_ = ct.object_add_prop(&c.store, obj_id, ct.Prop_Info{
						name    = e.key,
						type_id = sub_obj,
						symbol  = esym_id,
						flags   = {.Readonly},
					})
				}
			}
		}
	}

	eq_sym_id := binder.SYMBOL_ID_NONE
	for e in entries {
		// Record CJS `"export="` symbol separately so we never expose literal `"export="` as a property.
		if str.interner_str(&c.pb.interner, e.key) == "export=" {
			eq_sym_id = binder.get_canonical_symbol(c.pb, e.sym)
			continue
		}
		esym_id := binder.get_canonical_symbol(c.pb, e.sym)
		if raw_sym := binder.get_symbol(c.pb, esym_id); raw_sym != nil && binder.symbol_is_type_only_alias(raw_sym) {
			continue
		}
		if resolved, ok := _resolve_alias(c, esym_id); ok {
			esym_id = resolved
		} else if raw_sym := binder.get_symbol(c.pb, esym_id); raw_sym != nil && (.Alias in raw_sym.flags) {
			if eq_prop, eq_ok := _resolve_alias_export_equals_property(c, raw_sym); eq_ok {
				_ = ct.object_add_prop(&c.store, obj_id, ct.Prop_Info{
					name    = e.key,
					type_id = eq_prop.type_id,
					symbol  = esym_id,
					flags   = {.Readonly},
				})
				continue
			}
			if _alias_targets_shorthand_ambient_module(c, raw_sym) {
				_ = ct.object_add_prop(&c.store, obj_id, ct.Prop_Info{
					name    = e.key,
					type_id = ct.TYPE_ANY,
					symbol  = esym_id,
					flags   = {.Readonly},
				})
				continue
			}
		}
		esym := binder.get_symbol(c.pb, esym_id)
		if esym == nil {
			continue
		}
		if (esym.flags & binder.SYMBOL_VALUE_MASK) == {} {
			continue
		}
		// If Pass 1 pre-registered a nested namespace shell on `obj_id`, populate its exports now.
		if !is_es_module && (.Value_Module in esym.flags) && (.Class not_in esym.flags) && (.Function not_in esym.flags) && (esym.flags & binder.SYMBOL_ENUM_MASK) == {} {
			if existing, has_ex := ct.object_find_prop(&c.store, ct.store_object(&c.store, obj_id), e.key); has_ex && existing.symbol == esym_id && esym.exports != binder.SYMBOL_TABLE_ID_NONE {
				ensure_object_members_resolved(c, existing.type_id)
				continue
			}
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

	// For modules using `export = X` (both physical files and ambient modules):
	// 1. Expose properties of `X`'s type onto the module namespace object (`esModuleIntersectionCrash.ts`).
	// 2. Under `esModuleInterop` / `allowSyntheticDefaultImports`, synthesize a `default` property
	//    holding `X`'s type (`esModuleInteropImportNamespace.ts`, `esModuleInteropImportCall.ts`).
	if eq_sym_id != binder.SYMBOL_ID_NONE {
		eq_t := get_type_of_symbol(c, eq_sym_id)
		_copy_type_props_onto_namespace(c, obj_id, eq_t)
		if c.opts.es_module_interop || c.opts.allow_synthetic_default_imports {
			if _, has_def := ct.object_find_prop(&c.store, ct.store_object(&c.store, obj_id), str.ATOM_DEFAULT); !has_def {
				_ = ct.object_add_prop(&c.store, obj_id, ct.Prop_Info{
					name    = str.ATOM_DEFAULT,
					type_id = eq_t,
					symbol  = eq_sym_id,
					flags   = {.Readonly},
				})
			}
		}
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

@(private = "package", require_results)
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
		// 2. Check forward/merged member in `enum_sym.exports` (only actual Enum_Members, NOT merged namespace exports!).
		if enum_sym != nil && enum_sym.exports != binder.SYMBOL_TABLE_ID_NONE {
			if pb_atom, ok := lookup_pb_atom(c, e.name); ok {
				if ms, found := binder.symbol_table_pool_get(&c.pb.tables, enum_sym.exports, pb_atom); found {
					canon := binder.get_canonical_symbol(c.pb, ms)
					if m_sym := binder.get_symbol(c.pb, canon); m_sym != nil && (.Enum_Member in m_sym.flags) {
						if int(canon) < len(c.symbol_types) && c.symbol_types[canon] != ct.TYPE_NONE {
							return c.symbol_types[canon]
						}
						// TS2565 / TS2651: self-reference or forward reference to an uninitialized enum member.
						if c.diags != nil && !_should_suppress_diags_for_file(c, file_id) {
							emit_diag(c, file_id, e.span, diag.DIAG_T_DEFINITE_ASSIGNMENT, "enum_member_used_before_init", "initialized enum member", e.name)
						}
						return ct.TYPE_NUMBER
					}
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

	case ^ast.Static_Member_Expr, ^ast.Computed_Member_Expr:
		if target_sym, prop_atom, ok := _extract_const_member_access(c, file_id, inner); ok && enum_sym != nil && target_sym == enum_sym.id {
			if prev, found := member_builder_find_prop(c, mb_mark, prop_atom); found {
				return prev.type_id
			}
			if enum_sym.exports != binder.SYMBOL_TABLE_ID_NONE {
				if pb_atom, p_ok := lookup_pb_atom(c, atom_str(c, prop_atom)); p_ok {
					if ms, found := binder.symbol_table_pool_get(&c.pb.tables, enum_sym.exports, pb_atom); found {
						canon := binder.get_canonical_symbol(c.pb, ms)
						if m_sym := binder.get_symbol(c.pb, canon); m_sym != nil && (.Enum_Member in m_sym.flags) {
							if int(canon) < len(c.symbol_types) && c.symbol_types[canon] != ct.TYPE_NONE {
								return c.symbol_types[canon]
							}
							// TS2565 / TS2651: self-reference or forward reference to an uninitialized enum member.
							if c.diags != nil && !_should_suppress_diags_for_file(c, file_id) {
								emit_diag(c, file_id, ast.expr_span(expr), diag.DIAG_T_DEFINITE_ASSIGNMENT, "enum_member_used_before_init", "initialized enum member", atom_str(c, prop_atom))
							}
							return ct.TYPE_NUMBER
						}
					}
				}
			}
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
