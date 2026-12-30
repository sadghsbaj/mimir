#+vet explicit-allocators
// Type references, qualified names, type queries, type operators, utility types, and deferred aliases.
package checker

import "mimir:ast"
import "mimir:diag"
import sp "mimir:span"
import "mimir:str"
import "mimir:syntax"
import binder "mimir_check:binder"
import program "mimir_check:program"
import ct "mimir_check:types"

// =============================================================================
// Type References, Qualified Names, Type Queries, Operators & Utility Types
// =============================================================================

@(private = "package", require_results)
_type_from_type_reference :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	ref: ^ast.Ts_Type_Reference,
) -> ct.Type_Id {
	if ref == nil {
		return ct.TYPE_ERROR
	}

	if ref.qualified == nil && ref.id == syntax.NODE_ID_NONE {
		if lazy_tp, hit := _lazy_lib_lookup_type_param(c, file_id, ref.ident.name); hit {
			return lazy_tp
		}
	}

	sym_id, found := _resolve_type_name(c, file_id, ref.id, ast.ts_type_ref_name(ref))
	if !found || sym_id == binder.SYMBOL_ID_NONE {
		// Check if it exists as a value-only symbol for a crisp error code.
		if ref.qualified == nil {
			if atom, a_ok := lookup_pb_atom(c, ref.ident.name); a_ok {
				val_sym := binder.resolve_name(c.pb, file_id, ref.id, atom, binder.SYMBOL_VALUE_MASK)
				if val_sym != binder.SYMBOL_ID_NONE {
					emit_diag(c, file_id, ref.span, diag.DIAG_T_VALUE_ONLY_TYPE, "value_used_as_type", "type", ref.ident.name)
					return ct.TYPE_ERROR
				}
			}
			emit_diag(c, file_id, ref.span, diag.DIAG_T_CANNOT_FIND_NAME, "cannot_find_type", "type name", ref.ident.name)
		} else {
			if _qualified_name_has_unresolved_alias_root(c, file_id, ref.id, ref.qualified) {
				return ct.TYPE_ERROR
			}
			emit_diag(c, file_id, ref.span, diag.DIAG_T_CANNOT_FIND_NAME, "cannot_find_type", "type name", "")
		}
		return ct.TYPE_ERROR
	}

	// Follow import / re-export aliases, stopping at any merged symbol that carries a
	// type meaning (`export type X` merged with `export * as X from "./mod"`).
	sym_id = _resolve_type_alias_target(c, sym_id)
	sym := binder.get_symbol(c.pb, sym_id)
	if sym == nil {
		return ct.TYPE_ERROR
	}

	// Reject imported / namespace-qualified value-only symbols used in type position (TS2749).
	// Unresolved `.Alias` symbols (e.g. missing modules) are skipped so we don't emit cascading errors.
	if (.Alias not_in sym.flags) &&
	   (sym.flags & binder.SYMBOL_TYPE_MASK) == {} &&
	   (sym.flags & binder.SYMBOL_VALUE_MASK) != {} {
		name_str := ref.ident.name if ref.qualified == nil else (ref.qualified.right.name if ref.qualified.right != nil else "")
		emit_diag(c, file_id, ref.span, diag.DIAG_T_VALUE_ONLY_TYPE, "value_used_as_type", "type", name_str)
		return ct.TYPE_ERROR
	}
	if (.Alias in sym.flags) && (sym.flags & binder.SYMBOL_TYPE_MASK) == {} {
		if _, eq_ok := _resolve_alias_export_equals_property(c, sym); eq_ok {
			name_str := ref.ident.name if ref.qualified == nil else (ref.qualified.right.name if ref.qualified.right != nil else "")
			emit_diag(c, file_id, ref.span, diag.DIAG_T_VALUE_ONLY_TYPE, "value_used_as_type", "type", name_str)
			return ct.TYPE_ERROR
		}
	}

	// Intercept intrinsic type aliases (`Uppercase`, `Lowercase`, `Capitalize`, `Uncapitalize`, `NoInfer`).
	if .Type_Alias in sym.flags && _is_intrinsic_type_alias(c, sym) {
		return _eval_intrinsic_type_alias(c, file_id, sym, ref)
	}

	// Handle generic type alias instantiation directly!
	if .Type_Alias in sym.flags {
		return _instantiate_type_alias_ref(c, file_id, sym, ref)
	}

	base_type := get_declared_type_of_symbol(c, sym_id)
	if base_type == ct.TYPE_NONE || base_type == ct.TYPE_ERROR {
		return ct.TYPE_ERROR
	}
	if base_type == ct.TYPE_ANY {
		if ref.type_arguments != nil && len(ref.type_arguments.params) > 0 &&
			!_is_unresolved_or_shorthand_alias_symbol(c, sym) {
			emit_diag(c, file_id, ref.span, diag.DIAG_T_TYPE_ARG_COUNT, "type_not_generic", "0 type arguments", "")
		}
		return ct.TYPE_ANY
	}

	// Check generic type parameters on interfaces / classes.
	base_obj := ct.store_object(&c.store, base_type)
	base_tparams := ct.object_type_params(&c.store, base_obj)
	if base_obj != nil && len(base_tparams) > 0 {
		// Copy type_params because evaluating type arguments may grow store arrays.
		tp_stack: [8]ct.Type_Id = ---
		tparams, tp_heap := _stack_or_heap_copy(base_tparams, tp_stack[:], c.heap_alloc)
		defer if tp_heap {
			delete(tparams, c.heap_alloc)
		}

		need_defer_ref := false
		if c.resolving_type_alias_depth > 0 {
			if ref.type_arguments != nil && _type_args_ref_resolving_alias(c, file_id, ref.type_arguments) {
				need_defer_ref = true
			} else {
				provided_n := len(ref.type_arguments.params) if ref.type_arguments != nil else 0
				if provided_n < len(tparams) {
					for i in provided_n ..< len(tparams) {
						tp_d := ct.store_type_param(&c.store, tparams[i])
						if tp_d != nil && tp_d.has_default {
							if tp_d.default_type == ct.TYPE_NONE {
								need_defer_ref = true
								break
							}
							if _has_real_decl(tp_d.decl) {
								if df := binder.get_file(c.pb, tp_d.decl.file); df != nil && int(tp_d.decl.node) < len(df.nodes) {
									if tp_ast, ok := df.nodes[tp_d.decl.node].(^ast.Ts_Type_Parameter); ok && tp_ast != nil && tp_ast.default_type != nil {
										if _type_node_refs_resolving_alias(c, tp_d.decl.file, tp_ast.default_type) {
											need_defer_ref = true
											break
										}
									}
								}
							}
						}
					}
				}
			}
		}
		if need_defer_ref {
			ref_id, r_err := ct.make_deferred_type_reference(&c.store, base_type, len(tparams))
			if r_err != nil {
				return ct.TYPE_ERROR
			}
			_, _ = append(&c.pending_deferred_types, Pending_Deferred_Type{
				type_id   = ref_id,
				file_id   = file_id,
				node      = ref.id,
				kind      = .Type_Ref_Args,
				this_type = c.cur_this_type,
			})
			return ref_id
		}

		args_stack: [8]ct.Type_Id = ---
		args, args_heap, ok := _resolve_and_check_type_args_buf(c, file_id, ref.span, tparams, ref.type_arguments, args_stack[:])
		defer if args_heap {
			delete(args, c.heap_alloc)
		}
		if !ok {
			return ct.TYPE_ERROR
		}
		inst_id, _ := ct.make_type_reference(&c.store, base_type, args)
		return inst_id
	}

	if ref.type_arguments != nil && len(ref.type_arguments.params) > 0 &&
		base_type != ct.TYPE_ERROR &&
		!(base_type == ct.TYPE_ANY && _is_unresolved_or_shorthand_alias_symbol(c, sym)) {
		emit_diag(c, file_id, ref.span, diag.DIAG_T_TYPE_ARG_COUNT, "type_not_generic", "0 type arguments", "")
	}
	return base_type
}

@(private = "file", require_results)
_qualified_name_has_unresolved_alias_root :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	context_node: syntax.Node_Id,
	qn: ^ast.Ts_Qualified_Name,
) -> bool {
	cur := ast.Ts_Type_Name(qn)
	for _ in 0 ..< 64 {
		switch n in cur {
		case ^ast.Ts_Qualified_Name:
			if n == nil {
				return false
			}
			cur = n.left
		case ^ast.Ident_Ref:
			if n == nil {
				return false
			}
			atom, ok := lookup_pb_atom(c, n.name)
			if !ok {
				return false
			}
			root_sym := binder.resolve_name(
				c.pb,
				file_id,
				_lazy_lib_resolve_context(c, file_id, context_node),
				atom,
				binder.SYMBOL_TYPE_MASK | binder.SYMBOL_NAMESPACE_MASK | {.Alias},
			)
			if root_sym == binder.SYMBOL_ID_NONE {
				return false
			}
			root_sym = binder.get_canonical_symbol(c.pb, root_sym)
			rs := binder.get_symbol(c.pb, root_sym)
			return _is_unresolved_or_shorthand_alias_symbol(c, rs)
		case ^ast.This_Expr:
			return false
		}
	}
	return false
}

@(private = "package", require_results)
_resolve_and_check_type_args_buf :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	span: sp.Span,
	tparams: []ct.Type_Id,
	ta_node: ^ast.Ts_Type_Parameter_Instantiation,
	stack_buf: []ct.Type_Id,
	report: bool = true,
	arg_mapper: ct.Mapper_Id = ct.MAPPER_ID_NONE,
) -> (args: []ct.Type_Id, on_heap: bool, ok: bool) {
	provided := 0
	if ta_node != nil {
		provided = len(ta_node.params)
	}
	min_required := 0
	for tp_id in tparams {
		tp := ct.store_type_param(&c.store, tp_id)
		if tp == nil || (tp.default_type == ct.TYPE_NONE && !tp.has_default) {
			min_required += 1
		}
	}

	if provided < min_required || provided > len(tparams) {
		if !report {
			return nil, false, false
		}
		// In TypeScript, `class Sub extends Map {}` / `class Sub extends Set {}` (an unparameterized
		// class `extends` heritage expression targeting a generic interface+value constructor whose
		// value-side construct signature accepts 0 type arguments, e.g. `MapConstructor`, `SetConstructor`,
		// `ArrayConstructor`) is valid and defaults omitted type arguments to `any` (while `interface Foo extends Map {}`
		// and `class Sub extends GenericClass {}` still report `T3143 type_arg_count_mismatch`).
		if provided == 0 && _is_unparameterized_class_extends_ctor(c, file_id, span) {
			args, on_heap = _stack_or_heap_alloc(ct.Type_Id, stack_buf, len(tparams), c.heap_alloc)
			if len(args) != len(tparams) {
				return nil, false, false
			}
			for i in 0 ..< len(tparams) {
				tp := ct.store_type_param(&c.store, tparams[i])
				def_t := tp.default_type if (tp != nil && tp.default_type != ct.TYPE_NONE) else ct.TYPE_ANY
				if i > 0 && def_t != ct.TYPE_NONE && def_t != ct.TYPE_ANY {
					mapper, _ := ct.make_array_mapper(&c.store, tparams[:i], args[:i])
					def_t = instantiate_type(c, def_t, mapper)
				}
				args[i] = def_t
			}
			return args, on_heap, true
		}
		emit_diag(
			c,
			file_id,
			span,
			diag.DIAG_T_TYPE_ARG_COUNT,
			"type_arg_count_mismatch",
			"valid type argument count",
			"",
		)
		return nil, false, false
	}

	args, on_heap = _stack_or_heap_alloc(ct.Type_Id, stack_buf, len(tparams), c.heap_alloc)
	if len(args) != len(tparams) {
		return nil, false, false
	}
	hits_before := c.instantiation_limit_hits
	for i in 0 ..< provided {
		if _should_abort_instantiation(c, hits_before) {
			for j in i ..< len(tparams) {
				args[j] = ct.TYPE_ERROR
			}
			return args, on_heap, true
		}
		a := get_type_from_type_node(c, file_id, ta_node.params[i])
		if arg_mapper != ct.MAPPER_ID_NONE {
			a = instantiate_type(c, a, arg_mapper)
		}
		args[i] = a
	}
	// Fill defaulted type arguments (instantiating previous type params in defaults against
	// already-substituted concrete `args[:i]` to avoid redundant generic DAG duplication!).
	for i in provided ..< len(tparams) {
		def_t := get_type_param_default(c, tparams[i])
		if def_t == ct.TYPE_NONE {
			def_t = ct.TYPE_ANY
		}
		if i > 0 && def_t != ct.TYPE_NONE {
			if ta_node == nil && provided == 0 && arg_mapper != ct.MAPPER_ID_NONE {
				m_prev, _ := ct.make_shadow_array_mapper(&c.store, tparams[:i], args[:i])
				m_merged, _ := ct.merge_mappers(&c.store, m_prev, arg_mapper)
				def_t = instantiate_type(c, def_t, m_merged)
			} else {
				mapper, _ := ct.make_array_mapper(&c.store, tparams[:i], args[:i])
				def_t = instantiate_type(c, def_t, mapper)
			}
		} else if ta_node == nil && provided == 0 && arg_mapper != ct.MAPPER_ID_NONE && def_t != ct.TYPE_NONE && def_t != ct.TYPE_ANY {
			def_t = instantiate_type(c, def_t, arg_mapper)
		}
		args[i] = def_t
	}

	// Validate constraints on provided concrete arguments (only allocate mapper if any param has a constraint!).
	has_constraint := false
	for i in 0 ..< provided {
		if get_type_param_constraint(c, tparams[i]) != ct.TYPE_NONE {
			if args[i] != ct.TYPE_ERROR && args[i] != ct.TYPE_ANY {
				has_constraint = true
				break
			}
		}
	}
	if has_constraint {
		mapper, _ := ct.make_array_mapper(&c.store, tparams, args)
		for i in 0 ..< provided {
			raw_con := get_type_param_constraint(c, tparams[i])
			if raw_con == ct.TYPE_NONE {
				continue
			}
			if args[i] == ct.TYPE_ERROR || args[i] == ct.TYPE_ANY {
				continue
			}
			// In `Foo<infer U>`, a bare `infer U` (no explicit `extends` clause in AST) inherits
			// `Foo`'s concrete constraint and NEVER emits T3144 — even when the same `infer U`
			// appears multiple times across unions in a conditional `extends` clause!
			is_bare_infer := false
			if ta_node != nil && i < len(ta_node.params) {
				if infer_n, is_infer := _unwrap_paren_type_ast_tn(ta_node.params[i]).(^ast.Ts_Infer_Type); is_infer {
					has_explicit_con := infer_n != nil && infer_n.type_parameter != nil && infer_n.type_parameter.constraint != nil
					is_bare_infer = !has_explicit_con
				}
			}
			if is_bare_infer {
				inst_constraint := instantiate_type(c, raw_con, mapper)
				infer_tp_check := ct.store_type_param(&c.store, args[i])
				if infer_tp_check != nil && inst_constraint != ct.TYPE_NONE && inst_constraint != args[i] &&
					!_constraint_mentions_any_infer_arg(c, inst_constraint, ta_node, args) {
					if infer_tp_check.constraint == ct.TYPE_NONE {
						if infer_tp := ct.store_type_param(&c.store, args[i]); infer_tp != nil {
							infer_tp.constraint = inst_constraint
						}
					} else if infer_tp_check.constraint != inst_constraint {
						// Match `tsgo` `getInferredTypeParameterConstraint` (`checker.go:17212-17277`):
						// multiple `infer T` occurrences intersect their implied constraints.
						narrowed, _ := ct.make_intersection2(&c.store, infer_tp_check.constraint, inst_constraint)
						if infer_tp := ct.store_type_param(&c.store, args[i]); infer_tp != nil {
							infer_tp.constraint = narrowed
						}
					}
				}
				continue
			}
			if !report {
				inst_constraint := instantiate_type(c, raw_con, mapper)
				check_con := get_type_with_this_argument(c, inst_constraint, args[i])
				if !is_type_assignable_to(c, args[i], check_con) {
					if on_heap {
						delete(args, c.heap_alloc)
					}
					return nil, false, false
				}
			} else if c.diags != nil && (c.cur_file == binder.FILE_ID_NONE || file_id == c.cur_file) {
				arg_span := ast.ts_type_span(ta_node.params[i])
				if c.members_resolving_depth > 0 || c.resolving_type_alias_depth > 0 || len(c.pending_heritage_merges) > 0 {
					// Defer instantiation of `raw_con` (e.g. `keyof T`) until active member/alias/heritage
					// resolutions finish so we never bake a half-built `keyof`!
					_, _ = append(&c.pending_constraint_checks, Pending_Constraint_Check{
						file_id        = file_id,
						span           = arg_span,
						arg            = args[i],
						constraint     = ct.TYPE_NONE,
						raw_constraint = raw_con,
						mapper         = mapper,
						to_decl_diags  = c.has_decl_diags && c.diags == &c.decl_diags,
					})
				} else {
					inst_constraint := instantiate_type(c, raw_con, mapper)
					check_con := get_type_with_this_argument(c, inst_constraint, args[i])
					if !is_type_assignable_to(c, args[i], check_con) {
						emit_assign_error(c, file_id, arg_span, diag.DIAG_T_TYPE_ARG_CONSTRAINT, args[i], check_con, "type_arg_constraint")
					}
				}
			}
		}
	}

	return args, on_heap, true
}

@(private = "package", require_results)
_resolve_and_check_type_args :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	span: sp.Span,
	tparams: []ct.Type_Id,
	ta_node: ^ast.Ts_Type_Parameter_Instantiation,
) -> ([]ct.Type_Id, bool) {
	args, _, ok := _resolve_and_check_type_args_buf(c, file_id, span, tparams, ta_node, nil)
	return args, ok
}

// Resolve a heritage value expression (`Ident_Ref` or `Static_Member_Expr`, including `globalThis.X`)
// to its canonical symbol for unparameterized `class Sub extends Map` constructor validation.
@(private = "file", require_results)
_resolve_class_extends_sym :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	context_node: syntax.Node_Id,
	expr: ast.Expr,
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
		return binder.resolve_name(
			c.pb,
			file_id,
			context_node,
			atom,
			binder.SYMBOL_TYPE_MASK | binder.SYMBOL_VALUE_MASK | binder.SYMBOL_NAMESPACE_MASK | {.Alias},
		)
	case ^ast.Static_Member_Expr:
		if e == nil {
			return binder.SYMBOL_ID_NONE
		}
		left_sym := _resolve_class_extends_sym(c, file_id, context_node, e.object)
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

// Return true iff we are currently resolving an unparameterized `class Sub extends Base` heritage
// expression (never `interface Sub extends Base` or `implements`) whose base is a non-class
// constructor value (e.g. `interface Map<K, V>` + `declare var Map: MapConstructor`) with at least
// one construct signature accepting 0 type arguments.
@(private = "file", require_results)
_is_unparameterized_class_extends_ctor :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	span: sp.Span,
) -> bool {
	if len(c.resolution_stack) == 0 {
		return false
	}
	top := c.resolution_stack[len(c.resolution_stack) - 1]
	if top.kind != .Heritage {
		return false
	}
	derived_sym := binder.get_symbol(c.pb, top.sym)
	if derived_sym == nil || (.Class not_in derived_sym.flags) {
		return false
	}
	it := binder.symbol_decl_iter(c.pb, derived_sym)
	for ref in binder.symbol_decl_next(&it) {
		if ref.file != file_id {
			continue
		}
		f := binder.get_file(c.pb, ref.file)
		if f == nil || int(ref.node) >= len(f.nodes) {
			continue
		}
		d, is_cls := f.nodes[ref.node].(^ast.Class_Node)
		if !is_cls || d == nil || d.super_class == nil || d.super_type_arguments != nil {
			continue
		}
		if ast.expr_span(d.super_class) != span {
			continue
		}
		base_sym := _resolve_class_extends_sym(c, file_id, d.id, d.super_class)
		if base_sym == binder.SYMBOL_ID_NONE {
			return false
		}
		if resolved, ok := _resolve_alias(c, base_sym); ok {
			base_sym = resolved
		}
		base_sym = binder.get_canonical_symbol(c.pb, base_sym)
		bs := binder.get_symbol(c.pb, base_sym)
		// True `class Base<T>` still requires explicit type arguments (TS2314).
		if bs == nil || (.Class in bs.flags) || (bs.flags & binder.SYMBOL_VALUE_MASK) == {} {
			return false
		}
		ctor_t := get_type_of_symbol(c, base_sym)
		if ctor_t == ct.TYPE_NONE || ctor_t == ct.TYPE_ERROR {
			return false
		}
		if ctor_t == ct.TYPE_ANY {
			return true
		}
		sbuf: _Sig_Buf
		defer _sig_buf_destroy(&sbuf)
		_collect_signatures_buf(c, ctor_t, true, &sbuf)
		for sid in _sig_buf_slice(&sbuf) {
			sig := ct.store_signature(&c.store, sid)
			if sig == nil {
				continue
			}
			sig_min := 0
			for stp_id in sig.type_params {
				stp := ct.store_type_param(&c.store, stp_id)
				if stp == nil || stp.default_type == ct.TYPE_NONE {
					sig_min += 1
				}
			}
			if sig_min == 0 {
				return true
			}
		}
		return false
	}
	return false
}

@(private = "file", require_results)
_instantiate_type_alias_ref :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	sym: ^binder.Check_Symbol,
	ref: ^ast.Ts_Type_Reference,
) -> ct.Type_Id {
	// Find Ts_Type_Alias_Declaration node.
	decl_node, decl_file := _find_type_alias_decl(c, sym)
	if decl_node == nil {
		return get_declared_type_of_symbol(c, sym.id)
	}
	if decl_node.type_parameters == nil || len(decl_node.type_parameters.params) == 0 {
		base_type := get_declared_type_of_symbol(c, sym.id)
		if ref.type_arguments != nil && len(ref.type_arguments.params) > 0 &&
			base_type != ct.TYPE_ERROR {
			emit_diag(c, file_id, ref.span, diag.DIAG_T_TYPE_ARG_COUNT, "type_not_generic")
		}
		return base_type
	}

	tp_stack: [8]ct.Type_Id = ---
	tparams: []ct.Type_Id
	tp_heap: bool
	{
		tp_xf := _enter_cross_file_budget(c, decl_file)
		save_tp_diags := c.diags
		c.diags = _decl_diags_for_file(c, binder.Node_Ref{file = decl_file, node = decl_node.id})
		if c.resolving_type_alias_depth > 0 && _tp_decl_refs_resolving_alias(c, decl_file, decl_node.type_parameters) {
			tparams, tp_heap = _register_type_param_shells_buf(c, decl_file, decl_node.type_parameters, tp_stack[:])
			_, _ = append(&c.pending_deferred_types, Pending_Deferred_Type{
				type_id   = ct.TYPE_NONE,
				file_id   = decl_file,
				node      = decl_node.type_parameters.id,
				kind      = .Object_Type_Param_Bounds,
				this_type = c.cur_this_type,
			})
		} else {
			tparams, tp_heap = _resolve_type_param_list_buf(c, decl_file, decl_node.type_parameters, tp_stack[:])
		}
		c.diags = save_tp_diags
		_exit_cross_file_budget(c, tp_xf)
	}
	defer if tp_heap {
		delete(tparams, c.heap_alloc)
	}

	// Defer generic object/mapped type alias instantiation (e.g. `Record<string, Json>`, `Box<Tree>`)
	// when its type arguments reference an actively-resolving recursive alias (while still catching
	// direct cycles through identity aliases like `type Id<T> = T; type A = Id<A>`!).
	if c.resolving_type_alias_depth > 0 &&
		int(sym.id) < len(c.resolving_declared) && !c.resolving_declared[sym.id] &&
		ref.type_arguments != nil && _type_args_ref_resolving_alias(c, file_id, ref.type_arguments) {
		body_preview := get_declared_type_of_symbol(c, sym.id)
		bk := ct.store_kind(&c.store, body_preview)
		if bk == .Mapped || bk == .Object {
			obj_id, o_err := ct.make_object_type(&c.store, {.Anonymous, .Base_Types_Resolved})
			if o_err != nil {
				return ct.TYPE_ERROR
			}
			_, _ = append(&c.pending_deferred_types, Pending_Deferred_Type{
				type_id   = obj_id,
				file_id   = file_id,
				node      = ref.id,
				kind      = .Generic_Alias_Obj,
				this_type = c.cur_this_type,
			})
			return obj_id
		}
	}

	args_stack: [8]ct.Type_Id = ---
	args, args_heap, ok := _resolve_and_check_type_args_buf(c, file_id, ref.span, tparams, ref.type_arguments, args_stack[:])
	defer if args_heap {
		delete(args, c.heap_alloc)
	}
	if !ok {
		return ct.TYPE_ERROR
	}

	return _instantiate_type_alias_body(c, sym.id, tparams, args, file_id, ref.span)
}

@(private = "package", require_results)
_instantiate_type_alias_body :: proc(
	c: ^Checker,
	sym_id: binder.Symbol_Id,
	tparams: []ct.Type_Id,
	args: []ct.Type_Id,
	file_id: binder.File_Id,
	span: sp.Span,
) -> ct.Type_Id {
	// Identity instantiation (`Tree<T>` inside `type Tree<T> = ...`): return `body_t` directly!
	all_identity := len(args) == len(tparams)
	if all_identity {
		for i in 0 ..< len(tparams) {
			if args[i] != tparams[i] {
				all_identity = false
				break
			}
		}
	}
	if all_identity {
		hits_before := c.instantiation_limit_hits
		res := get_declared_type_of_symbol(c, sym_id)
		if res != ct.TYPE_NONE &&
			res != ct.TYPE_ERROR &&
			!c.oom &&
			c.instantiation_limit_hits == hits_before &&
			c.instantiation_count <= INSTANTIATION_COUNT_BUDGET {
			_record_alias_origin(c, res, sym_id, args)
		}
		return res
	}

	// O(1) memoization lookup for `(alias_sym, args)`.
	if cached, found := _alias_inst_cache_get(&c.alias_inst_cache, sym_id, args); found {
		return cached
	}

	// Coinductive cycle guard for recursive generic type aliases (e.g. `VitestAssertion<Chai.Deep, void, T>`).
	for i in 0 ..< len(c.active_alias_insts) {
		entry := &c.active_alias_insts[i]
		entry_args := entry.args_heap if len(entry.args_heap) > 0 else entry.args_inline[:entry.args_len]
		if entry.sym == sym_id && _type_slices_equal(entry_args, args) {
			body_preview := get_declared_type_of_symbol(c, sym_id)
			bk := ct.store_kind(&c.store, body_preview)
			if bk == .Object || bk == .Mapped || bk == .Intersection {
				if c.active_alias_insts[i].dst == ct.TYPE_NONE {
					shell, s_err := ct.make_object_type(&c.store, {.Anonymous, .Base_Types_Resolved})
					if s_err != nil {
						return ct.TYPE_ERROR
					}
					c.active_alias_insts[i].dst = shell
					c.unpopulated_inst_shells += 1
				}
				return c.active_alias_insts[i].dst
			}
			c.instantiation_limit_hits += 1
			return ct.TYPE_ANY
		}
	}

	// Runaway recursive generic alias depth limit (silent inside non-reporting relater probes).
	if c.oom || c.file_aborted || c.store.budget_exceeded {
		c.instantiation_limit_hits += 1
		return ct.TYPE_ERROR
	}
	if c.instantiation_depth >= INSTANTIATION_DEPTH_LIMIT {
		c.instantiation_limit_hits += 1
		if !(c.relater.call_depth > 0 && !c.relater.report_errors) {
			_emit_complexity_limit_once(c, span, "instantiation_depth_limit")
		}
		return ct.TYPE_ERROR
	}

	hits_before := c.instantiation_limit_hits
	circ_before := c.circular_alias_hits
	c.instantiation_depth += 1
	body_t := get_declared_type_of_symbol(c, sym_id)
	active_entry := Active_Alias_Inst{
		sym      = sym_id,
		dst      = ct.TYPE_NONE,
		args_len = u32(len(args)),
	}
	if len(args) <= len(active_entry.args_inline) {
		for a, i in args {
			active_entry.args_inline[i] = a
		}
	} else {
		hb, h_err := make([]ct.Type_Id, len(args), c.heap_alloc)
		if h_err != nil {
			c.oom = true
			c.instantiation_depth -= 1
			return ct.TYPE_ERROR
		}
		copy(hb, args)
		active_entry.args_heap = hb
	}
	if _, a_err := append(&c.active_alias_insts, active_entry); a_err != nil {
		if active_entry.args_heap != nil {
			delete(active_entry.args_heap, c.heap_alloc)
		}
		c.oom = true
		c.instantiation_depth -= 1
		return ct.TYPE_ERROR
	}
	mapper, _ := ct.make_array_mapper(&c.store, tparams, args)
	res := instantiate_type(c, body_t, mapper)
	popped := pop(&c.active_alias_insts)
	if popped.args_heap != nil {
		delete(popped.args_heap, c.heap_alloc)
	}
	c.instantiation_depth -= 1

	if popped.dst != ct.TYPE_NONE {
		mb_mark := member_builder_push(c)
		_populate_alias_shell_from_type(c, popped.dst, res, mb_mark, 0)
		member_builder_freeze(c, popped.dst, mb_mark)
		member_builder_pop(c, mb_mark)
		if dh := ct.store_header(&c.store, popped.dst); dh != nil {
			dh.object_flags += {.Members_Resolved}
			dh.object_flags -= {.Contains_Type_Variables_Computed, .Contains_Type_Variables}
		}
		c.unpopulated_inst_shells -= 1
		res = popped.dst
	}

	if res != ct.TYPE_NONE &&
		res != ct.TYPE_ERROR &&
		!c.oom &&
		c.instantiation_limit_hits == hits_before &&
		c.instantiation_count <= INSTANTIATION_COUNT_BUDGET {
		_record_alias_origin(c, res, sym_id, args)
		if c.circular_alias_hits == circ_before &&
			len(c.pending_deferred_types) == 0 &&
			c.unpopulated_inst_shells == 0 {
			_alias_inst_cache_put(&c.alias_inst_cache, c.store.arena_alloc, sym_id, args, res)
		}
	}
	return res
}

@(private = "file")
_populate_alias_shell_from_type :: proc(
	c: ^Checker,
	dst_id: ct.Type_Id,
	src_id_in: ct.Type_Id,
	mb_mark: Member_Builder_Mark,
	depth: int,
) {
	if depth >= 8 || dst_id == ct.TYPE_NONE || src_id_in == ct.TYPE_NONE || src_id_in == dst_id {
		return
	}
	src_id := src_id_in
	if ct.store_kind(&c.store, src_id) == .Mapped {
		src_id = resolve_mapped_type(c, src_id)
	}
	sk := ct.store_kind(&c.store, src_id)
	if sk == .Intersection {
		if inter := ct.store_intersection(&c.store, src_id); inter != nil && len(inter.types) > 0 {
			m_stack: [8]ct.Type_Id = ---
			members, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
			defer if m_heap {
				delete(members, c.heap_alloc)
			}
			for m in members {
				_populate_alias_shell_from_type(c, dst_id, m, mb_mark, depth + 1)
			}
		}
	} else if sk == .Object {
		ensure_object_members_resolved(c, src_id)
		if src_obj := ct.store_object(&c.store, src_id); src_obj != nil {
			props_stack: [16]ct.Prop_Info = ---
			props_snap, props_heap := _stack_or_heap_copy(ct.object_props(&c.store, src_obj), props_stack[:], c.heap_alloc)
			calls_stack: [8]ct.Sig_Id = ---
			calls_snap, calls_heap := _stack_or_heap_copy(ct.object_call_sigs(&c.store, src_obj), calls_stack[:], c.heap_alloc)
			ctors_stack: [8]ct.Sig_Id = ---
			ctors_snap, ctors_heap := _stack_or_heap_copy(ct.object_construct_sigs(&c.store, src_obj), ctors_stack[:], c.heap_alloc)
			idx_stack: [4]ct.Index_Info = ---
			idx_snap, idx_heap := _stack_or_heap_copy(ct.object_index_infos(&c.store, src_obj), idx_stack[:], c.heap_alloc)
			defer {
				if props_heap {
					delete(props_snap, c.heap_alloc)
				}
				if calls_heap {
					delete(calls_snap, c.heap_alloc)
				}
				if ctors_heap {
					delete(ctors_snap, c.heap_alloc)
				}
				if idx_heap {
					delete(idx_snap, c.heap_alloc)
				}
			}

			for p in props_snap {
				if _, exists := member_builder_find_prop(c, mb_mark, p.name); !exists {
					member_builder_push_prop_unique(c, p)
				}
			}
			for s in calls_snap {
				member_builder_add_call_sig(c, mb_mark, s)
			}
			for s in ctors_snap {
				member_builder_add_construct_sig(c, mb_mark, s)
			}
			for ii in idx_snap {
				member_builder_add_index_info(c, mb_mark, ii)
			}
		}
	}
}

// Beta-reduce conditional branch references to module/namespace-scoped generic type aliases
// (e.g. `VitestAssertion<A[K], R, T>`): substitute `mapper` directly into the alias type arguments
// BEFORE calling `_instantiate_type_alias_body` so `Alias_Inst_Cache` and `active_alias_insts`
// deduplicate and cycle-break on concrete arguments without building deep composite mappers!
@(private = "package", require_results)
_try_instantiate_alias_ref_with_mapper :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	ref: ^ast.Ts_Type_Reference,
	mapper: ct.Mapper_Id,
) -> (ct.Type_Id, bool) {
	sym_id, found := _resolve_type_name(c, file_id, ref.id, ast.ts_type_ref_name(ref))
	if !found || sym_id == binder.SYMBOL_ID_NONE {
		return ct.TYPE_NONE, false
	}
	if resolved, r_ok := _resolve_alias(c, sym_id); r_ok {
		sym_id = resolved
	}
	sym_id = binder.get_canonical_symbol(c.pb, sym_id)
	sym := binder.get_symbol(c.pb, sym_id)
	if sym == nil || (.Type_Alias not_in sym.flags) || _is_intrinsic_type_alias(c, sym) {
		return ct.TYPE_NONE, false
	}
	// Only beta-reduce module/namespace/global type aliases that cannot capture outer local type params.
	if sym.parent != binder.SYMBOL_ID_NONE {
		psym := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, sym.parent))
		if psym == nil || (psym.flags & {.Value_Module, .Namespace_Module}) == {} {
			return ct.TYPE_NONE, false
		}
	}
	decl_node, decl_file := _find_type_alias_decl(c, sym)
	if decl_node == nil || decl_node.type_parameters == nil || len(decl_node.type_parameters.params) == 0 {
		return ct.TYPE_NONE, false
	}
	if c.resolving_type_alias_depth > 0 &&
		int(sym.id) < len(c.resolving_declared) && c.resolving_declared[sym.id] {
		return ct.TYPE_NONE, false
	}

	tp_stack: [8]ct.Type_Id = ---
	tparams: []ct.Type_Id
	tp_heap: bool
	{
		tp_xf := _enter_cross_file_budget(c, decl_file)
		save_tp_diags := c.diags
		c.diags = _decl_diags_for_file(c, binder.Node_Ref{file = decl_file, node = decl_node.id})
		if c.resolving_type_alias_depth > 0 && _tp_decl_refs_resolving_alias(c, decl_file, decl_node.type_parameters) {
			tparams, tp_heap = _register_type_param_shells_buf(c, decl_file, decl_node.type_parameters, tp_stack[:])
			_, _ = append(&c.pending_deferred_types, Pending_Deferred_Type{
				type_id   = ct.TYPE_NONE,
				file_id   = decl_file,
				node      = decl_node.type_parameters.id,
				kind      = .Object_Type_Param_Bounds,
				this_type = c.cur_this_type,
			})
		} else {
			tparams, tp_heap = _resolve_type_param_list_buf(c, decl_file, decl_node.type_parameters, tp_stack[:])
		}
		c.diags = save_tp_diags
		_exit_cross_file_budget(c, tp_xf)
	}
	defer if tp_heap {
		delete(tparams, c.heap_alloc)
	}

	save_diags := c.diags
	c.diags = nil
	args_stack: [8]ct.Type_Id = ---
	args, args_heap, ok := _resolve_and_check_type_args_buf(c, file_id, ref.span, tparams, ref.type_arguments, args_stack[:], arg_mapper = mapper)
	c.diags = save_diags
	defer if args_heap {
		delete(args, c.heap_alloc)
	}
	if !ok {
		return ct.TYPE_NONE, false
	}

	return _instantiate_type_alias_body(c, sym.id, tparams, args, file_id, ref.span), true
}

@(private = "package", require_results)
_is_intrinsic_type_alias :: proc(c: ^Checker, sym: ^binder.Check_Symbol) -> bool {
	decl, _ := _find_type_alias_decl(c, sym)
	if decl == nil {
		return false
	}
	_, is_intr := decl.type_annotation.(^ast.Ts_Intrinsic_Keyword)
	return is_intr
}

@(private = "file", require_results)
_eval_intrinsic_type_alias :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	sym: ^binder.Check_Symbol,
	ref: ^ast.Ts_Type_Reference,
) -> ct.Type_Id {
	return _eval_intrinsic_type_alias_args(c, file_id, sym, ref.type_arguments, ref.span)
}

@(private = "file", require_results)
_eval_intrinsic_type_alias_args :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	sym: ^binder.Check_Symbol,
	ta_node: ^ast.Ts_Type_Parameter_Instantiation,
	span: sp.Span,
) -> ct.Type_Id {
	if sym.name == c.atom_builtin_iterator_return {
		if ta_node != nil && len(ta_node.params) > 0 {
			emit_diag(c, file_id, span, diag.DIAG_T_TYPE_ARG_COUNT, "type_not_generic", "0 type arguments", "")
			return ct.TYPE_ERROR
		}
		return ct.TYPE_UNDEFINED if c.opts.strict else ct.TYPE_ANY
	}
	if ta_node == nil || len(ta_node.params) != 1 {
		emit_diag(c, file_id, span, diag.DIAG_T_TYPE_ARG_COUNT, "type_arg_count_mismatch")
		return ct.TYPE_ERROR
	}
	arg := get_type_from_type_node(c, file_id, ta_node.params[0])
	switch sym.name {
	case c.atom_uppercase, c.atom_lowercase, c.atom_capitalize, c.atom_uncapitalize:
		is_bare_infer := false
		if unwrapped := _unwrap_paren_type_ast_tn(ta_node.params[0]); unwrapped != nil {
			if inf, is_inf := unwrapped.(^ast.Ts_Infer_Type); is_inf && inf != nil && inf.type_parameter != nil && inf.type_parameter.constraint == nil {
				is_bare_infer = true
				if tp := ct.store_type_param(&c.store, arg); tp != nil {
					if tp.constraint == ct.TYPE_NONE {
						tp.constraint = ct.TYPE_STRING
					} else if tp.constraint != ct.TYPE_STRING {
						narrowed, _ := ct.make_intersection2(&c.store, tp.constraint, ct.TYPE_STRING)
						if tp2 := ct.store_type_param(&c.store, arg); tp2 != nil {
							tp2.constraint = narrowed
						}
					}
				}
			}
		}
		if !is_bare_infer && c.diags != nil && (c.cur_file == binder.FILE_ID_NONE || file_id == c.cur_file) {
			_check_string_mapping_arg_constraint(c, file_id, ast.ts_type_span(ta_node.params[0]), arg)
		}
		switch sym.name {
		case c.atom_uppercase:
			return _eval_string_mapping(c, .Uppercase, arg)
		case c.atom_lowercase:
			return _eval_string_mapping(c, .Lowercase, arg)
		case c.atom_capitalize:
			return _eval_string_mapping(c, .Capitalize, arg)
		case c.atom_uncapitalize:
			return _eval_string_mapping(c, .Uncapitalize, arg)
		}
	case c.atom_noinfer:
		sub, _ := ct.make_substitution_type(&c.store, arg, ct.TYPE_UNKNOWN, true)
		return sub
	}
	return arg
}

@(private = "package", require_results)
_eval_string_mapping :: proc(
	c: ^Checker,
	kind: ct.String_Mapping_Kind,
	target: ct.Type_Id,
) -> ct.Type_Id {
	return eval_string_mapping_type(c, kind, target)
}

@(private = "package", require_results)
_resolve_type_name :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	context_node: syntax.Node_Id,
	tn: ast.Ts_Type_Name,
) -> (binder.Symbol_Id, bool) {
	switch name in tn {
	case ^ast.Ident_Ref:
		if name == nil {
			return binder.SYMBOL_ID_NONE, false
		}
		atom, ok := lookup_pb_atom(c, name.name)
		if !ok {
			return binder.SYMBOL_ID_NONE, false
		}
		sym := binder.resolve_name(
			c.pb,
			file_id,
			_lazy_lib_resolve_context(c, file_id, context_node),
			atom,
			binder.SYMBOL_TYPE_MASK | binder.SYMBOL_NAMESPACE_MASK | {.Alias},
		)
		if sym == binder.SYMBOL_ID_NONE {
			return binder.SYMBOL_ID_NONE, false
		}
		return sym, true

	case ^ast.Ts_Qualified_Name:
		if name == nil || name.right == nil {
			return binder.SYMBOL_ID_NONE, false
		}
		left_sym, l_ok := _resolve_type_name(c, file_id, context_node, name.left)
		if !l_ok || left_sym == binder.SYMBOL_ID_NONE {
			// In TypeScript, `globalThis.<TypeName>` (when `globalThis` is not shadowed by a local
			// type/namespace) resolves `<TypeName>` directly in the global scope, bypassing local
			// declarations of the same name (e.g. `globalThis.ResponseInit`, `globalThis.Intl.DateTimeFormat`).
			if left_ident, is_id := name.left.(^ast.Ident_Ref); is_id && left_ident != nil && left_ident.name == "globalThis" {
				if right_atom, r_ok := lookup_pb_atom(c, name.right.name); r_ok {
					if g_sym, g_found := binder.symbol_table_pool_get(&c.pb.tables, c.pb.globals, right_atom); g_found {
						return binder.get_canonical_symbol(c.pb, g_sym), true
					}
				}
			}
			return binder.SYMBOL_ID_NONE, false
		}
		if resolved, r_ok := _resolve_alias(c, left_sym); r_ok {
			left_sym = resolved
		}
		left_sym = binder.get_canonical_symbol(c.pb, left_sym)
		ls := binder.get_symbol(c.pb, left_sym)
		if ls == nil || ls.exports == binder.SYMBOL_TABLE_ID_NONE {
			return binder.SYMBOL_ID_NONE, false
		}
		right_atom, r_ok := lookup_pb_atom(c, name.right.name)
		if !r_ok {
			return binder.SYMBOL_ID_NONE, false
		}
		if mem_sym, found := binder.symbol_table_pool_get(&c.pb.tables, ls.exports, right_atom); found {
			return binder.get_canonical_symbol(c.pb, mem_sym), true
		}
		return binder.SYMBOL_ID_NONE, false

	case ^ast.This_Expr:
		return binder.SYMBOL_ID_NONE, false
	}
	return binder.SYMBOL_ID_NONE, false
}

@(private = "package", require_results)
_type_from_type_query :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	n: ^ast.Ts_Type_Query,
) -> ct.Type_Id {
	if n == nil {
		return ct.TYPE_ERROR
	}
	res := ct.TYPE_ERROR
	switch q in n.expr_name {
	case ^ast.Ident_Ref:
		if q == nil {
			return ct.TYPE_ERROR
		}
		if q.name == "undefined" {
			return ct.TYPE_UNDEFINED if c.opts.strict_null_checks else ct.TYPE_ANY
		}
		atom, ok := lookup_pb_atom(c, q.name)
		if !ok {
			if q.name == "globalThis" {
				res = get_global_this_type(c)
				break
			}
			emit_diag(c, file_id, q.span, diag.DIAG_T_CANNOT_FIND_NAME, "cannot_find_name", "value", q.name)
			return ct.TYPE_ERROR
		}
		ctx_node := _lazy_lib_resolve_context(c, file_id, n.id)
		sym := binder.resolve_name(c.pb, file_id, ctx_node, atom, binder.SYMBOL_VALUE_MASK | {.Alias})
		if sym == binder.SYMBOL_ID_NONE {
			// Check if it resolves to an uninstantiated (type-only) namespace -> emit TS2708!
			ns_sym := binder.resolve_name(c.pb, file_id, ctx_node, atom, {.Namespace_Module, .Alias})
			if ns_sym != binder.SYMBOL_ID_NONE {
				emit_diag(c, file_id, q.span, diag.DIAG_T_TYPE_ONLY_VALUE, "cannot_use_namespace_as_value", "value", q.name)
				return ct.TYPE_ERROR
			}
			if q.name == "globalThis" {
				res = get_global_this_type(c)
				break
			}
			emit_diag(c, file_id, q.span, diag.DIAG_T_CANNOT_FIND_NAME, "cannot_find_name", "value", q.name)
			return ct.TYPE_ERROR
		}
		// Reject `typeof a` when `a` aliases an uninstantiated (type-only) namespace (`TS2708`).
		if srec := binder.get_symbol(c.pb, sym); srec != nil && (.Alias in srec.flags) && (srec.flags & binder.SYMBOL_VALUE_MASK) == {} {
			if target_sym, r_ok := _resolve_alias(c, sym); r_ok {
				if trec := binder.get_symbol(c.pb, target_sym); trec != nil &&
					(.Namespace_Module in trec.flags) && (trec.flags & binder.SYMBOL_VALUE_MASK) == {} {
					emit_diag(c, file_id, q.span, diag.DIAG_T_TYPE_ONLY_VALUE, "cannot_use_namespace_as_value", "value", q.name)
					return ct.TYPE_ERROR
				}
			}
		}
		decl_t := get_type_of_symbol(c, sym)
		res = get_flow_type_of_reference(c, file_id, q.id, sym, decl_t, check_da = false)

	case ^ast.Ts_Qualified_Name:
		res = _type_from_qualified_value_query(c, file_id, n.id, q)
		if res != ct.TYPE_ERROR && res != ct.TYPE_NONE && q != nil {
			res = _narrow_qualified_type_query(c, file_id, q, res)
		}

	case ^ast.This_Expr:
		decl_this := c.cur_this_type if c.cur_this_type != ct.TYPE_NONE else ct.TYPE_ANY
		res = get_flow_type_of_this(c, file_id, q, decl_this) if q != nil else decl_this

	case ^ast.Ts_Import_Type:
		res = _type_from_import_type(c, file_id, q, true)
	}

	// TS 4.7 instantiation type query (`typeof fn<A, B>`): instantiate generic call/construct signatures!
	if n.type_arguments != nil && len(n.type_arguments.params) > 0 && res != ct.TYPE_ERROR && res != ct.TYPE_ANY && res != ct.TYPE_NONE {
		return _instantiate_type_query_args(c, file_id, res, n.type_arguments, n.span)
	}
	return res
}

@(private = "file", require_results)
_narrow_qualified_type_query :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	qn: ^ast.Ts_Qualified_Name,
	prop_t: ct.Type_Id,
) -> ct.Type_Id {
	// Reconstruct stack-local `Static_Member_Expr` chain rooted at `qn.id` so `get_flow_type_of_member`
	// applies control-flow narrowing for `typeof x.p` / `typeof x.a.b` / `typeof this.p`!
	MAX_CHAIN :: 8
	props: [MAX_CHAIN]ast.Ident_Name = ---
	n_props := 0
	cur: ast.Ts_Type_Name = qn
	base_ident: ^ast.Ident_Ref
	base_this: ^ast.This_Expr
	for {
		switch v in cur {
		case ^ast.Ts_Qualified_Name:
			if v == nil || v.right == nil || n_props >= MAX_CHAIN {
				return prop_t
			}
			props[n_props] = ast.Ident_Name{span = v.right.span, id = v.right.id, name = v.right.name}
			n_props += 1
			cur = v.left
			continue
		case ^ast.Ident_Ref:
			base_ident = v
		case ^ast.This_Expr:
			base_this = v
		}
		break
	}
	if n_props == 0 || (base_ident == nil && base_this == nil) {
		return prop_t
	}
	members: [MAX_CHAIN]ast.Static_Member_Expr = ---
	cur_expr: ast.Expr
	if base_ident != nil {
		cur_expr = base_ident
	} else {
		cur_expr = base_this
	}
	// Build bottom-up from innermost (`n_props - 1`) to outermost (`0`), placing `qn.id` on outermost!
	for i := n_props - 1; i >= 0; i -= 1 {
		members[i] = ast.Static_Member_Expr{
			id       = qn.id if i == 0 else syntax.NODE_ID_NONE,
			object   = cur_expr,
			property = props[i],
		}
		cur_expr = &members[i]
	}
	return get_flow_type_of_member(c, file_id, &members[0], prop_t)
}

@(private = "file", require_results)
_instantiate_type_query_args :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	base_t: ct.Type_Id,
	ta_node: ^ast.Ts_Type_Parameter_Instantiation,
	span: sp.Span,
) -> ct.Type_Id {
	if ta_node == nil || len(ta_node.params) == 0 {
		return base_t
	}
	call_buf: _Sig_Buf
	defer _sig_buf_destroy(&call_buf)
	_collect_signatures_buf(c, base_t, false, &call_buf)
	ctor_buf: _Sig_Buf
	defer _sig_buf_destroy(&ctor_buf)
	_collect_signatures_buf(c, base_t, true, &ctor_buf)

	call_sigs := _sig_buf_slice(&call_buf)
	ctor_sigs := _sig_buf_slice(&ctor_buf)

	provided := len(ta_node.params)
	inst_calls, e1 := make([dynamic]ct.Sig_Id, 0, len(call_sigs), c.heap_alloc)
	inst_ctors, e2 := make([dynamic]ct.Sig_Id, 0, len(ctor_sigs), c.heap_alloc)
	if e1 != nil || e2 != nil {
		delete(inst_calls)
		delete(inst_ctors)
		return ct.TYPE_ERROR
	}
	defer {
		delete(inst_calls)
		delete(inst_ctors)
	}

	any_generic := false
	matched_any := false
	for sid in call_sigs {
		s := ct.store_signature(&c.store, sid)
		if s == nil || len(s.type_params) == 0 {
			continue
		}
		any_generic = true
		tp_stack: [8]ct.Type_Id = ---
		tparams, tp_heap := _stack_or_heap_copy(s.type_params, tp_stack[:], c.heap_alloc)
		min_tp := 0
		for tp in tparams {
			if tpd := ct.store_type_param(&c.store, tp); tpd == nil || tpd.default_type == ct.TYPE_NONE {
				min_tp += 1
			}
		}
		if provided >= min_tp && provided <= len(tparams) {
			ta_stack: [8]ct.Type_Id = ---
			targs, ta_heap, ok := _resolve_and_check_type_args_buf(c, file_id, span, tparams, ta_node, ta_stack[:], report = len(call_sigs) == 1)
			if ok {
				mapper, _ := ct.make_array_mapper(&c.store, tparams, targs)
				_, _ = append(&inst_calls, instantiate_signature(c, sid, mapper, true))
				matched_any = true
			}
			if ta_heap {
				delete(targs, c.heap_alloc)
			}
		}
		if tp_heap {
			delete(tparams, c.heap_alloc)
		}
	}
	for sid in ctor_sigs {
		s := ct.store_signature(&c.store, sid)
		if s == nil || len(s.type_params) == 0 {
			continue
		}
		any_generic = true
		tp_stack: [8]ct.Type_Id = ---
		tparams, tp_heap := _stack_or_heap_copy(s.type_params, tp_stack[:], c.heap_alloc)
		min_tp := 0
		for tp in tparams {
			if tpd := ct.store_type_param(&c.store, tp); tpd == nil || tpd.default_type == ct.TYPE_NONE {
				min_tp += 1
			}
		}
		if provided >= min_tp && provided <= len(tparams) {
			ta_stack: [8]ct.Type_Id = ---
			targs, ta_heap, ok := _resolve_and_check_type_args_buf(c, file_id, span, tparams, ta_node, ta_stack[:], report = len(ctor_sigs) == 1)
			if ok {
				mapper, _ := ct.make_array_mapper(&c.store, tparams, targs)
				_, _ = append(&inst_ctors, instantiate_signature(c, sid, mapper, true))
				matched_any = true
			}
			if ta_heap {
				delete(targs, c.heap_alloc)
			}
		}
		if tp_heap {
			delete(tparams, c.heap_alloc)
		}
	}

	if !any_generic {
		emit_diag(c, file_id, span, diag.DIAG_T_TYPE_ARG_COUNT, "type_not_generic", "0 type arguments", type_string(c, base_t))
		return ct.TYPE_ERROR
	}
	if !matched_any {
		// Fall back to reporting the mismatch against the first generic signature.
		first_sid := ct.SIG_ID_NONE
		for sid in call_sigs {
			if s := ct.store_signature(&c.store, sid); s != nil && len(s.type_params) > 0 {
				first_sid = sid
				break
			}
		}
		if first_sid == ct.SIG_ID_NONE {
			for sid in ctor_sigs {
				if s := ct.store_signature(&c.store, sid); s != nil && len(s.type_params) > 0 {
					first_sid = sid
					break
				}
			}
		}
		if first_sid != ct.SIG_ID_NONE {
			if s := ct.store_signature(&c.store, first_sid); s != nil {
				tp_stack: [8]ct.Type_Id = ---
				tparams, tp_heap := _stack_or_heap_copy(s.type_params, tp_stack[:], c.heap_alloc)
				ta_stack: [8]ct.Type_Id = ---
				targs, ta_heap, _ := _resolve_and_check_type_args_buf(c, file_id, span, tparams, ta_node, ta_stack[:], report = true)
				if ta_heap {
					delete(targs, c.heap_alloc)
				}
				if tp_heap {
					delete(tparams, c.heap_alloc)
				}
			}
		}
		return ct.TYPE_ERROR
	}

	obj_id, o_err := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	if o_err != nil {
		return ct.TYPE_ERROR
	}
	mb_mark := member_builder_push(c, obj_id)
	defer member_builder_pop(c, mb_mark)
	for sid in inst_calls {
		member_builder_add_call_sig(c, mb_mark, sid)
	}
	for sid in inst_ctors {
		member_builder_add_construct_sig(c, mb_mark, sid)
	}
	// Preserve any static/own properties from `base_t` when it is an object type.
	if ct.store_kind(&c.store, base_t) == .Object {
		ensure_object_members_resolved(c, base_t)
		if bobj := ct.store_object(&c.store, base_t); bobj != nil {
			bprops := ct.object_props(&c.store, bobj)
			for i in 0 ..< len(bprops) {
				member_builder_add_prop(c, mb_mark, ct.object_props(&c.store, ct.store_object(&c.store, base_t))[i])
			}
		}
	}
	member_builder_freeze(c, obj_id, mb_mark)
	return obj_id
}

@(private = "file", require_results)
_type_from_qualified_value_query :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	context_node: syntax.Node_Id,
	qn: ^ast.Ts_Qualified_Name,
) -> ct.Type_Id {
	if qn == nil || qn.right == nil {
		return ct.TYPE_ERROR
	}
	base_t := ct.TYPE_ERROR
	switch l in qn.left {
	case ^ast.Ident_Ref:
		if l != nil {
			if atom, ok := lookup_pb_atom(c, l.name); ok {
				sym := binder.resolve_name(c.pb, file_id, _lazy_lib_resolve_context(c, file_id, context_node), atom, binder.SYMBOL_VALUE_MASK | {.Alias})
				if sym != binder.SYMBOL_ID_NONE {
					base_t = get_type_of_symbol(c, sym)
				} else if l.name == "globalThis" {
					base_t = get_global_this_type(c)
				} else {
					emit_diag(c, file_id, l.span, diag.DIAG_T_CANNOT_FIND_NAME, "cannot_find_name", "value", l.name)
					return ct.TYPE_ERROR
				}
			} else if l.name == "globalThis" {
				base_t = get_global_this_type(c)
			} else {
				emit_diag(c, file_id, l.span, diag.DIAG_T_CANNOT_FIND_NAME, "cannot_find_name", "value", l.name)
				return ct.TYPE_ERROR
			}
		}
	case ^ast.Ts_Qualified_Name:
		base_t = _type_from_qualified_value_query(c, file_id, context_node, l)
	case ^ast.This_Expr:
		base_t = c.cur_this_type if c.cur_this_type != ct.TYPE_NONE else ct.TYPE_ANY
	}
	if base_t == ct.TYPE_ERROR || base_t == ct.TYPE_ANY {
		return base_t
	}
	prop_atom := intern_str(c, qn.right.name)
	if prop, ok := get_property_of_type(c, base_t, prop_atom); ok {
		return prop.type_id
	}
	emit_diag(c, file_id, qn.right.span, diag.DIAG_T_PROPERTY_NOT_EXIST, "property_not_exist", type_string(c, base_t), qn.right.name)
	return ct.TYPE_ERROR
}

@(private = "package", require_results)
_type_from_type_operator :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	n: ^ast.Ts_Type_Operator,
) -> ct.Type_Id {
	if n == nil {
		return ct.TYPE_ERROR
	}
	switch n.op {
	case .Keyof:
		target := get_type_from_type_node(c, file_id, n.type_annotation)
		return get_index_type_of(c, target)
	case .Readonly:
		if arr, is_arr := n.type_annotation.(^ast.Ts_Array_Type); is_arr && arr != nil {
			return _type_from_array_type(c, file_id, arr, true)
		}
		if tup, is_tup := n.type_annotation.(^ast.Ts_Tuple_Type); is_tup && tup != nil {
			return _type_from_tuple_type(c, file_id, tup, true)
		}
		inner := get_type_from_type_node(c, file_id, n.type_annotation)
		if elem, _, is_arr := get_array_element_type(c, inner); is_arr {
			return make_array_type(c, elem, true)
		}
		if tup := ct.store_tuple(&c.store, inner); tup != nil {
			ro, _ := ct.make_tuple_type(&c.store, tup.elem_types, tup.elem_flags, tup.elem_names, true)
			return ro
		}
		return inner
	case .Unique:
		if cached := _get_cached_node_type(c, file_id, n.id); cached != ct.TYPE_NONE && ct.store_kind(&c.store, cached) == .Unique_Symbol {
			return cached
		}
		sym_id := _node_symbol(c, file_id, n.id)
		if sym_id == binder.SYMBOL_ID_NONE {
			if f := binder.get_file(c.pb, file_id); f != nil && int(n.id) < len(f.parents) {
				cur_id := f.parents[n.id]
				for step := 0; cur_id != syntax.NODE_ID_NONE && int(cur_id) < len(f.nodes) && step < 8; step += 1 {
					#partial switch par in f.nodes[cur_id] {
					case ^ast.Ts_Parenthesized_Type:
						cur_id = f.parents[cur_id] if int(cur_id) < len(f.parents) else syntax.NODE_ID_NONE
						continue
					case ^ast.Variable_Declarator:
						if par != nil {
							sym_id = _node_symbol(c, file_id, par.id)
						}
					case ^ast.Property_Definition:
						if par != nil {
							sym_id = _node_symbol(c, file_id, par.id)
						}
					case ^ast.Ts_Property_Signature:
						if par != nil {
							sym_id = _node_symbol(c, file_id, par.id)
						}
					case ^ast.Method_Definition:
						if par != nil {
							sym_id = _node_symbol(c, file_id, par.id)
						}
					case ^ast.Ts_Method_Signature:
						if par != nil {
							sym_id = _node_symbol(c, file_id, par.id)
						}
					case ^ast.Ts_Type_Alias_Declaration:
						if par != nil {
							sym_id = _node_symbol(c, file_id, par.id)
						}
					case ^ast.Formal_Parameter:
						if par != nil {
							sym_id = _node_symbol(c, file_id, par.id)
						}
					}
					break
				}
			}
		}
		if sym_id != binder.SYMBOL_ID_NONE {
			sym_id = binder.get_canonical_symbol(c.pb, sym_id)
			if int(sym_id) < len(c.symbol_types) && c.symbol_types[sym_id] != ct.TYPE_NONE &&
				ct.store_kind(&c.store, c.symbol_types[sym_id]) == .Unique_Symbol {
				us := c.symbol_types[sym_id]
				_cache_node_type(c, file_id, n.id, us)
				return us
			}
			if int(sym_id) < len(c.declared_types) && c.declared_types[sym_id] != ct.TYPE_NONE &&
				ct.store_kind(&c.store, c.declared_types[sym_id]) == .Unique_Symbol {
				us := c.declared_types[sym_id]
				_cache_node_type(c, file_id, n.id, us)
				return us
			}
		}
		name := str.ATOM_NONE
		if sym := binder.get_symbol(c.pb, sym_id); sym != nil {
			name = sym.name
			if sym.parent != binder.SYMBOL_ID_NONE {
				if parent_sym := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, sym.parent)); parent_sym != nil &&
					atom_str(c, parent_sym.name) == "SymbolConstructor" {
					prop_s := atom_str(c, sym.name)
					if len(prop_s) > 0 && len(prop_s) < 56 {
						qbuf: [64]u8 = ---
						copy(qbuf[:7], "Symbol.")
						copy(qbuf[7:7 + len(prop_s)], prop_s)
						name = intern_str(c, string(qbuf[:7 + len(prop_s)]))
					}
				}
			}
		}
		us, _ := ct.make_unique_symbol(&c.store, name, sym_id)
		_cache_node_type(c, file_id, n.id, us)
		return us
	}
	return ct.TYPE_ERROR
}

// Evaluate `keyof T` concretely when possible, or return a deferred `Index` type.
// Under active conditional-branch flow narrowing (`c.cond_flow_active_len > 0`), preserve
// non-`NoInfer` `.Substitution(T, C)` targets when `C` contributes keys (`keyof C != never`).
@(require_results)
get_index_type_of :: proc(c: ^Checker, target: ct.Type_Id) -> ct.Type_Id {
	if c != nil && c.cond_flow_active_len > 0 && ct.store_kind(&c.store, target) == .Substitution {
		if sub := ct.store_substitution(&c.store, target); sub != nil && !sub.is_no_infer &&
			sub.constraint != ct.TYPE_NONE && sub.constraint != ct.TYPE_UNKNOWN {
			if eval_keyof_type(c, sub.constraint) != ct.TYPE_NEVER {
				idx, _ := ct.make_index_type(&c.store, target)
				return idx
			}
		}
	}
	return eval_keyof_type(c, target)
}

// Evaluate `T[K]` concretely when possible, or return a deferred `Indexed_Access` type.
@(require_results)
get_indexed_access_type :: proc(c: ^Checker, obj_t, idx_t: ct.Type_Id) -> ct.Type_Id {
	return eval_indexed_access_type(c, obj_t, idx_t)
}

@(private = "package", require_results)
_tuple_elem_type_at_index :: proc(
	c: ^Checker,
	tup: ^ct.Tuple_Data,
	idx: int,
) -> (ct.Type_Id, bool, bool) {
	for i in 0 ..< len(tup.elem_types) {
		f := tup.elem_flags[i]
		if .Rest in f || .Variadic in f {
			et := tup.elem_types[i]
			if .Variadic in f {
				if arr_el, _, ok := get_array_element_type(c, et); ok {
					et = arr_el
				}
			}
			if c.opts.no_unchecked_indexed_access && c.opts.strict_null_checks {
				et, _ = ct.make_union2(&c.store, et, ct.TYPE_UNDEFINED)
			}
			return et, true, true
		}
		if i == idx {
			et := tup.elem_types[i]
			opt := .Optional in f
			if opt && c.opts.strict_null_checks {
				et, _ = ct.make_union2(&c.store, et, ct.TYPE_UNDEFINED)
			}
			return et, opt, true
		}
	}
	return ct.TYPE_NONE, false, false
}

@(private = "package", require_results)
_is_top_level_type_alias_node :: proc(c: ^Checker, file_id: binder.File_Id, node_id: syntax.Node_Id) -> bool {
	if c == nil || c.pb == nil || file_id == binder.FILE_ID_NONE || node_id == syntax.NODE_ID_NONE {
		return false
	}
	f := binder.get_file(c.pb, file_id)
	if f == nil || int(node_id) >= len(f.parents) {
		return false
	}
	cur := f.parents[node_id]
	for steps := 0; cur != syntax.NODE_ID_NONE && int(cur) < len(f.nodes) && steps < 24; steps += 1 {
		#partial switch _ in f.nodes[cur] {
		case ^ast.Ts_Type_Alias_Declaration:
			return true
		case ^ast.Class_Node, ^ast.Ts_Interface_Declaration, ^ast.Object_Expr:
			return false
		}
		if int(cur) >= len(f.parents) {
			break
		}
		cur = f.parents[cur]
	}
	return false
}

@(private = "package", require_results)
_type_from_conditional_type :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	n: ^ast.Ts_Conditional_Type,
) -> ct.Type_Id {
	if n == nil {
		return ct.TYPE_ERROR
	}
	can_cache := n.id != syntax.NODE_ID_NONE &&
		(c.diags != nil || !c.has_diag_bag || file_id != c.cur_file) &&
		c.cond_flow_active_len == 0 &&
		(c.cur_this_type == ct.TYPE_NONE || _is_top_level_type_alias_node(c, file_id, n.id))
	if can_cache {
		if cached := _get_cached_node_type(c, file_id, n.id); cached != ct.TYPE_NONE {
			return cached
		}
	}
	hits_before := c.instantiation_limit_hits
	res := _build_conditional_from_ast(c, file_id, n)
	if can_cache && res != ct.TYPE_NONE && res != ct.TYPE_ERROR && !c.oom && c.instantiation_limit_hits == hits_before {
		_cache_node_type(c, file_id, n.id, res)
	}
	return res
}

@(require_results)
evaluate_conditional_type :: proc(c: ^Checker, cond_id: ct.Type_Id) -> ct.Type_Id {
	return eval_conditional_type(c, cond_id)
}

@(private = "package", require_results)
_resolve_non_generic_mapped_alias :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	sym_id: binder.Symbol_Id,
	n: ^ast.Ts_Mapped_Type,
) -> ct.Type_Id {
	if n == nil || n.type_parameter == nil {
		return ct.TYPE_ERROR
	}
	tp_id := _get_or_make_type_param(c, file_id, n.type_parameter)
	constraint_t := ct.TYPE_NONE
	homomorphic_src := ct.TYPE_NONE
	direct_keyof := false
	if n.type_parameter.constraint != nil {
		if op, is_op := n.type_parameter.constraint.(^ast.Ts_Type_Operator); is_op && op != nil && op.op == .Keyof {
			homomorphic_src = get_type_from_type_node(c, file_id, op.type_annotation)
			direct_keyof = true
			if n.name_type == nil {
				hs := _unwrap_algebra_wrapper_pkg(c, homomorphic_src)
				hk := ct.store_kind(&c.store, hs)
				if hk == .Object || (hk == .Mapped && !could_contain_type_variables(c, hs)) {
					constraint_t, _ = ct.make_index_type(&c.store, hs)
				} else {
					constraint_t = get_index_type_of(c, homomorphic_src)
				}
			} else {
				constraint_t = get_index_type_of(c, homomorphic_src)
			}
		} else {
			constraint_t = get_type_from_type_node(c, file_id, n.type_parameter.constraint)
		}
	}
	name_t := ct.TYPE_NONE
	if n.name_type != nil {
		name_t = get_type_from_type_node(c, file_id, n.name_type)
	}
	ro_mod := _mapped_mod_from_ast(n.readonly)
	opt_mod := _mapped_mod_from_ast(n.optional)

	mapped_id, _ := ct.make_mapped_type(&c.store, ct.Mapped_Data{
		decl            = binder.Node_Ref{file = file_id, node = n.id},
		type_param      = tp_id,
		constraint_type = constraint_t,
		name_type       = name_t,
		template_type   = ct.TYPE_NONE,
		readonly_mod    = ro_mod,
		optional_mod    = opt_mod,
	})
	// Register the `.Mapped` shell in `c.declared_types[sym_id]` BEFORE resolving its template
	// so recursive/mutually-recursive aliases (`JsonObject <-> JsonValue`, `DependencyOverrides`)
	// resolve back to `mapped_id` cleanly without triggering `T3157 circular_type`.
	if sym_id != binder.SYMBOL_ID_NONE && int(sym_id) < len(c.declared_types) {
		c.declared_types[sym_id] = mapped_id
	}

	if n.type_annotation != nil && _type_node_refs_resolving_alias(c, file_id, n.type_annotation) {
		if md_rec := ct.store_mapped(&c.store, mapped_id); md_rec != nil {
			md_rec.is_recursive = true
		}
		if homomorphic_src != ct.TYPE_NONE && !direct_keyof {
			_steady_type_map_put(&c.mapped_homomorphic_src, mapped_id, homomorphic_src)
		}
		_, _ = append(&c.pending_deferred_types, Pending_Deferred_Type{
			type_id   = mapped_id,
			file_id   = file_id,
			node      = n.id,
			kind      = .Type_Literal,
			this_type = c.cur_this_type,
		})
		return mapped_id
	}

	tmpl_t := ct.TYPE_ANY
	if n.type_annotation == nil {
		if c.opts.no_implicit_any && c.diags != nil {
			emit_diag(c, file_id, n.span, diag.DIAG_T_IMPLICIT_ANY, "implicit_any_mapped_template", "type annotation", "any")
		}
	} else {
		// Inside a homomorphic mapped type `{ [K in keyof T]: ... }` (without `as` remapping)
		// where `T` is constrained to an array or tuple type, TypeScript narrows `K`'s implied
		// constraint within the template to `keyof T & (number | `${number}`)`.
		// Keep this tightened constraint on the mapped type's local `K` parameter so deferred
		// `pending_constraint_checks` (e.g. `type T21<T extends unknown[]> = { [K in keyof T]: T20<K> }`)
		// also observe it (while `data.constraint_type` remains `keyof T`).
		if direct_keyof && n.name_type == nil && homomorphic_src != ct.TYPE_NONE &&
			ct.store_kind(&c.store, homomorphic_src) == .Type_Parameter {
			if src_con := get_type_param_constraint(c, homomorphic_src); src_con != ct.TYPE_NONE && _is_all_array_or_tuple_type(c, src_con, 0) {
				if tpd := ct.store_type_param(&c.store, tp_id); tpd != nil {
					orig_con := tpd.constraint
					num_str := _make_numeric_string_template_type(c)
					arr_keys, _ := ct.make_union2(&c.store, ct.TYPE_NUMBER, num_str)
					tight_con := arr_keys
					if orig_con != ct.TYPE_NONE {
						tight_con, _ = ct.make_intersection2(&c.store, orig_con, arr_keys)
					}
					if tpd2 := ct.store_type_param(&c.store, tp_id); tpd2 != nil {
						tpd2.constraint = tight_con
					}
				}
			}
		}
		tmpl_t = get_type_from_type_node(c, file_id, n.type_annotation)
	}
	if md := ct.store_mapped(&c.store, mapped_id); md != nil {
		md.template_type = tmpl_t
	}
	if mh := ct.store_header(&c.store, mapped_id); mh != nil {
		mh.object_flags -= {.Contains_Type_Variables_Computed, .Contains_Type_Variables}
	}
	return eval_mapped_type_or_defer(c, mapped_id, homomorphic_src, direct_keyof)
}

@(private = "package", require_results)
_type_from_mapped_type :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	n: ^ast.Ts_Mapped_Type,
) -> ct.Type_Id {
	if n == nil || n.type_parameter == nil {
		return ct.TYPE_ERROR
	}
	can_cache := n.id != syntax.NODE_ID_NONE &&
		(c.diags != nil || !c.has_diag_bag || file_id != c.cur_file) && c.resolving_type_alias_depth == 0 &&
		c.cond_flow_active_len == 0 &&
		(c.cur_this_type == ct.TYPE_NONE || _is_top_level_type_alias_node(c, file_id, n.id))
	if can_cache {
		if cached := _get_cached_node_type(c, file_id, n.id); cached != ct.TYPE_NONE {
			return cached
		}
	}
	hits_before := c.instantiation_limit_hits
	tp_id := _get_or_make_type_param(c, file_id, n.type_parameter)
	tp_lazy_mark := _lazy_lib_tp_mark(c)
	if n.id == syntax.NODE_ID_NONE && _lazy_lib_is_active(c, file_id) && n.type_parameter.name != nil {
		_lazy_lib_push_type_param(c, n.type_parameter.name.name, tp_id)
	}
	defer _lazy_lib_tp_restore(c, tp_lazy_mark)
	constraint_t := ct.TYPE_NONE
	homomorphic_src := ct.TYPE_NONE
	direct_keyof := false
	if n.type_parameter.constraint != nil {
		if op, is_op := n.type_parameter.constraint.(^ast.Ts_Type_Operator); is_op && op != nil && op.op == .Keyof {
			homomorphic_src = get_type_from_type_node(c, file_id, op.type_annotation)
			direct_keyof = true
			if n.name_type == nil {
				hs := _unwrap_algebra_wrapper_pkg(c, homomorphic_src)
				hk := ct.store_kind(&c.store, hs)
				if hk == .Object || (hk == .Mapped && !could_contain_type_variables(c, hs)) {
					constraint_t, _ = ct.make_index_type(&c.store, hs)
				} else {
					constraint_t = get_index_type_of(c, homomorphic_src)
				}
			} else {
				constraint_t = get_index_type_of(c, homomorphic_src)
			}
		} else {
			constraint_t = get_type_from_type_node(c, file_id, n.type_parameter.constraint)
		}
	}
	name_t := ct.TYPE_NONE
	if n.name_type != nil {
		name_t = get_type_from_type_node(c, file_id, n.name_type)
	}
	ro_mod := _mapped_mod_from_ast(n.readonly)
	opt_mod := _mapped_mod_from_ast(n.optional)

	// Defer mapped type template resolution inside recursive aliases
	// (e.g. `type DeepReadonly<T> = { readonly [P in keyof T]: DeepReadonly<T[P]> }`,
	// `type JsonifiableObject = { [K in string]: Jsonifiable | undefined } | { toJSON: ... }`).
	if c.resolving_type_alias_depth > 0 && n.type_annotation != nil &&
		_type_node_refs_resolving_alias(c, file_id, n.type_annotation) {
		mapped_id, _ := ct.make_mapped_type(&c.store, ct.Mapped_Data{
			decl            = binder.Node_Ref{file = file_id, node = n.id},
			type_param      = tp_id,
			constraint_type = constraint_t,
			name_type       = name_t,
			template_type   = ct.TYPE_NONE,
			readonly_mod    = ro_mod,
			optional_mod    = opt_mod,
			is_recursive    = true,
		})
		if homomorphic_src != ct.TYPE_NONE && !direct_keyof {
			_steady_type_map_put(&c.mapped_homomorphic_src, mapped_id, homomorphic_src)
		}
		_, _ = append(&c.pending_deferred_types, Pending_Deferred_Type{
			type_id   = mapped_id,
			file_id   = file_id,
			node      = n.id,
			kind      = .Type_Literal,
			this_type = c.cur_this_type,
		})
		return mapped_id
	}

	tmpl_t := ct.TYPE_ANY
	if n.type_annotation == nil {
		if c.opts.no_implicit_any && c.diags != nil {
			emit_diag(c, file_id, n.span, diag.DIAG_T_IMPLICIT_ANY, "implicit_any_mapped_template", "type annotation", "any")
		}
	} else {
		// Inside a homomorphic mapped type `{ [K in keyof T]: ... }` (without `as` remapping)
		// where `T` is constrained to an array or tuple type, TypeScript narrows `K`'s implied
		// constraint within the template to `keyof T & (number | `${number}`)`.
		// Keep this tightened constraint on the mapped type's local `K` parameter so deferred
		// `pending_constraint_checks` (e.g. `type T21<T extends unknown[]> = { [K in keyof T]: T20<K> }`)
		// also observe it (while `data.constraint_type` remains `keyof T`).
		if direct_keyof && n.name_type == nil && homomorphic_src != ct.TYPE_NONE &&
			ct.store_kind(&c.store, homomorphic_src) == .Type_Parameter {
			if src_con := get_type_param_constraint(c, homomorphic_src); src_con != ct.TYPE_NONE && _is_all_array_or_tuple_type(c, src_con, 0) {
				if tpd := ct.store_type_param(&c.store, tp_id); tpd != nil {
					orig_con := tpd.constraint
					num_str := _make_numeric_string_template_type(c)
					arr_keys, _ := ct.make_union2(&c.store, ct.TYPE_NUMBER, num_str)
					tight_con := arr_keys
					if orig_con != ct.TYPE_NONE {
						tight_con, _ = ct.make_intersection2(&c.store, orig_con, arr_keys)
					}
					if tpd2 := ct.store_type_param(&c.store, tp_id); tpd2 != nil {
						tpd2.constraint = tight_con
					}
				}
			}
		}
		tmpl_t = get_type_from_type_node(c, file_id, n.type_annotation)
	}

	mapped_id, _ := ct.make_mapped_type(&c.store, ct.Mapped_Data{
		decl            = binder.Node_Ref{file = file_id, node = n.id},
		type_param      = tp_id,
		constraint_type = constraint_t,
		name_type       = name_t,
		template_type   = tmpl_t,
		readonly_mod    = ro_mod,
		optional_mod    = opt_mod,
	})
	res := eval_mapped_type_or_defer(c, mapped_id, homomorphic_src, direct_keyof)
	if can_cache && res != ct.TYPE_NONE && res != ct.TYPE_ERROR && !c.oom && c.instantiation_limit_hits == hits_before {
		_cache_node_type(c, file_id, n.id, res)
	}
	return res
}

@(private = "package")
_populate_deferred_mapped_template :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	mapped_id: ct.Type_Id,
	node_id: syntax.Node_Id,
) {
	md := ct.store_mapped(&c.store, mapped_id)
	if md == nil || md.template_type != ct.TYPE_NONE {
		return
	}
	mh := ct.store_header(&c.store, mapped_id)
	if mh == nil || (.Members_Resolving in mh.object_flags) {
		// Re-entrant lookup while this mapped template is actively being populated:
		// leave `template_type == TYPE_NONE` so callers refuse to cache partial/poisoned results!
		return
	}
	f := binder.get_file(c.pb, file_id)
	if f == nil || int(node_id) >= len(f.nodes) {
		md.template_type = ct.TYPE_ANY
		return
	}
	n, ok := f.nodes[node_id].(^ast.Ts_Mapped_Type)
	if !ok || n == nil || n.type_annotation == nil {
		md.template_type = ct.TYPE_ANY
		return
	}
	// Mark `.Members_Resolving` (instead of setting `template_type = TYPE_ANY`) so re-entrant
	// queries never permanently poison `c.mapped_inst_cache` or `c.lazy_mapped_props` with `any`!
	mh.object_flags += {.Members_Resolving}
	tmpl_t := get_type_from_type_node(c, file_id, n.type_annotation)
	if mh2 := ct.store_header(&c.store, mapped_id); mh2 != nil {
		mh2.object_flags -= {.Members_Resolving, .Contains_Type_Variables_Computed, .Contains_Type_Variables}
	}
	if md2 := ct.store_mapped(&c.store, mapped_id); md2 != nil {
		md2.template_type = tmpl_t
		md2.resolved_object = ct.TYPE_NONE
	}
}

@(private = "file", require_results)
_mapped_mod_from_ast :: proc "contextless" (m: ast.Ts_Mapped_Type_Modifier) -> ct.Mapped_Mod_Kind {
	switch m {
	case .None:
		return .None
	case .True, .Plus:
		return .Add
	case .Minus:
		return .Remove
	}
	return .None
}

@(private = "package", require_results)
_ensure_mapped_template_populated :: proc(c: ^Checker, mapped_id: ct.Type_Id) -> ^ct.Mapped_Data {
	md := ct.store_mapped(&c.store, mapped_id)
	if md == nil {
		return nil
	}
	if md.template_type == ct.TYPE_NONE {
		if md.origin != ct.TYPE_NONE && md.origin != mapped_id {
			orig_md := _ensure_mapped_template_populated(c, md.origin)
			md = ct.store_mapped(&c.store, mapped_id)
			if md != nil && orig_md != nil && orig_md.template_type != ct.TYPE_NONE {
				md.template_type = orig_md.template_type
				if mh := ct.store_header(&c.store, mapped_id); mh != nil {
					mh.object_flags -= {.Contains_Type_Variables_Computed, .Contains_Type_Variables}
				}
			}
		} else if md.decl != binder.NODE_REF_NONE {
			_populate_deferred_mapped_template(c, md.decl.file, mapped_id, md.decl.node)
			md = ct.store_mapped(&c.store, mapped_id)
		}
	}
	return md
}

// Evaluate a Mapped type into a concrete Object, Tuple, or Array when concrete.
@(require_results)
resolve_mapped_type :: proc(c: ^Checker, mapped_id: ct.Type_Id) -> ct.Type_Id {
	_ = _ensure_mapped_template_populated(c, mapped_id)
	return eval_mapped_type(c, mapped_id)
}

@(private = "package", require_results)
_type_from_template_literal_type :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	n: ^ast.Ts_Template_Literal_Type,
) -> ct.Type_Id {
	if n == nil || len(n.quasis) == 0 {
		return ct.TYPE_STRING
	}
	texts_stack: [9]string = ---
	texts, texts_heap := _stack_or_heap_alloc(string, texts_stack[:], len(n.quasis), c.heap_alloc)
	defer if texts_heap {
		delete(texts, c.heap_alloc)
	}
	for &q, i in n.quasis {
		texts[i] = string(q.cooked)
	}
	types_stack: [8]ct.Type_Id = ---
	types, types_heap := _stack_or_heap_alloc(ct.Type_Id, types_stack[:], len(n.types), c.heap_alloc)
	defer if types_heap {
		delete(types, c.heap_alloc)
	}
	for t, i in n.types {
		types[i] = get_type_from_type_node(c, file_id, t)
		if c.diags != nil && (c.cur_file == binder.FILE_ID_NONE || file_id == c.cur_file) {
			_check_template_literal_placeholder(c, file_id, ast.ts_type_span(t), types[i])
		}
	}
	return eval_template_literal_type(c, texts, types, n.span)
}

@(private = "package", require_results)
_type_from_import_type :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	n: ^ast.Ts_Import_Type,
	is_typeof: bool,
) -> ct.Type_Id {
	if n == nil || n.source == nil {
		return ct.TYPE_ERROR
	}
	spec := string(n.source.value)
	target_file, has_edge := binder.program_binder_get_module_edge(c.pb, file_id, spec)
	amb_mod := binder.SYMBOL_ID_NONE
	if has_edge {
		tf := binder.get_file(c.pb, target_file)
		if tf == nil || (tf.module_symbol == binder.SYMBOL_ID_NONE && tf.export_assignment == binder.SYMBOL_ID_NONE) {
			amb_mod = binder.get_ambient_module(c.pb, spec)
		}
	} else {
		amb_mod = binder.get_ambient_module(c.pb, spec)
		if amb_mod == binder.SYMBOL_ID_NONE && c.prog != nil {
			if _, matched_sym, ok := program.program_match_ambient_module(c.prog, spec); ok {
				amb_mod = matched_sym
			}
		}
		if amb_mod == binder.SYMBOL_ID_NONE {
			return ct.TYPE_ANY
		}
	}

	if n.qualifier == nil {
		if has_edge && amb_mod == binder.SYMBOL_ID_NONE {
			tf := binder.get_file(c.pb, target_file)
			if tf != nil {
				if tf.export_assignment != binder.SYMBOL_ID_NONE {
					return get_type_of_symbol(c, tf.export_assignment)
				}
				if tf.module_symbol != binder.SYMBOL_ID_NONE {
					return get_type_of_symbol(c, tf.module_symbol)
				}
			}
		}
		if amb_mod != binder.SYMBOL_ID_NONE {
			if eq_atom, eq_ok := lookup_pb_atom(c, "export="); eq_ok {
				if mod := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, amb_mod)); mod != nil && mod.exports != binder.SYMBOL_TABLE_ID_NONE {
					if eq_sym, found := binder.symbol_table_pool_get(&c.pb.tables, mod.exports, eq_atom); found {
						return get_type_of_symbol(c, eq_sym)
					}
				}
			}
			return get_type_of_symbol(c, amb_mod)
		}
		return ct.TYPE_ANY
	}

	// Resolve qualifier export from target module or ambient module.
	q_sym := binder.SYMBOL_ID_NONE
	if has_edge && amb_mod == binder.SYMBOL_ID_NONE {
		q_sym = _resolve_import_type_qualifier(c, target_file, binder.SYMBOL_ID_NONE, n.qualifier)
	} else if amb_mod != binder.SYMBOL_ID_NONE {
		q_sym = _resolve_import_type_qualifier(c, binder.FILE_ID_NONE, amb_mod, n.qualifier)
	}
	if q_sym == binder.SYMBOL_ID_NONE {
		if is_typeof {
			if val_t, ok := _resolve_import_type_typeof_value(c, target_file if (has_edge && amb_mod == binder.SYMBOL_ID_NONE) else binder.FILE_ID_NONE, amb_mod, n.qualifier); ok {
				return val_t
			}
		}
		q_name := _import_type_qualifier_leaf_name(n.qualifier)
		emit_diag(c, file_id, n.span, diag.DIAG_T_MODULE_NO_EXPORT, "module_no_export", spec, q_name)
		return ct.TYPE_ERROR
	}
	if resolved, ok := _resolve_alias(c, q_sym); ok {
		q_sym = resolved
	}
	q_sym = binder.get_canonical_symbol(c.pb, q_sym)
	sym := binder.get_symbol(c.pb, q_sym)
	if sym == nil {
		return ct.TYPE_ERROR
	}

	if is_typeof {
		return get_type_of_symbol(c, q_sym)
	}

	if .Type_Alias in sym.flags {
		return _instantiate_type_alias_with_args(c, file_id, sym, n.span, n.type_arguments)
	}

	base_type := get_declared_type_of_symbol(c, q_sym)
	if base_type == ct.TYPE_NONE || base_type == ct.TYPE_ERROR {
		return ct.TYPE_ERROR
	}
	if base_type == ct.TYPE_ANY {
		if n.type_arguments != nil && len(n.type_arguments.params) > 0 &&
			!_is_unresolved_or_shorthand_alias_symbol(c, sym) {
			emit_diag(c, file_id, n.span, diag.DIAG_T_TYPE_ARG_COUNT, "type_not_generic", "0 type arguments", "")
		}
		return ct.TYPE_ANY
	}

	base_obj := ct.store_object(&c.store, base_type)
	base_tparams := ct.object_type_params(&c.store, base_obj)
	if base_obj != nil && len(base_tparams) > 0 {
		tparams, _ := make([]ct.Type_Id, len(base_tparams), c.heap_alloc)
		defer delete(tparams, c.heap_alloc)
		copy(tparams, base_tparams)

		args, ok := _resolve_and_check_type_args(c, file_id, n.span, tparams, n.type_arguments)
		defer delete(args, c.heap_alloc)
		if !ok {
			return ct.TYPE_ERROR
		}
		inst_id, _ := ct.make_type_reference(&c.store, base_type, args)
		return inst_id
	}

	if n.type_arguments != nil && len(n.type_arguments.params) > 0 {
		emit_diag(c, file_id, n.span, diag.DIAG_T_TYPE_ARG_COUNT, "type_not_generic", "0 type arguments", "")
	}
	return base_type
}

@(private = "package", require_results)
_instantiate_type_alias_with_args :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	sym: ^binder.Check_Symbol,
	span: sp.Span,
	ta_node: ^ast.Ts_Type_Parameter_Instantiation,
) -> ct.Type_Id {
	if _is_intrinsic_type_alias(c, sym) {
		return _eval_intrinsic_type_alias_args(c, file_id, sym, ta_node, span)
	}
	decl_node, decl_file := _find_type_alias_decl(c, sym)
	if decl_node == nil {
		return get_declared_type_of_symbol(c, sym.id)
	}
	if decl_node.type_parameters == nil || len(decl_node.type_parameters.params) == 0 {
		base_type := get_declared_type_of_symbol(c, sym.id)
		if ta_node != nil && len(ta_node.params) > 0 &&
			base_type != ct.TYPE_ERROR {
			emit_diag(c, file_id, span, diag.DIAG_T_TYPE_ARG_COUNT, "type_not_generic")
		}
		return base_type
	}

	tp_stack: [8]ct.Type_Id = ---
	tparams: []ct.Type_Id
	tp_heap: bool
	{
		tp_xf := _enter_cross_file_budget(c, decl_file)
		save_tp_diags := c.diags
		c.diags = _decl_diags_for_file(c, binder.Node_Ref{file = decl_file, node = decl_node.id})
		if c.resolving_type_alias_depth > 0 && _tp_decl_refs_resolving_alias(c, decl_file, decl_node.type_parameters) {
			tparams, tp_heap = _register_type_param_shells_buf(c, decl_file, decl_node.type_parameters, tp_stack[:])
			_, _ = append(&c.pending_deferred_types, Pending_Deferred_Type{
				type_id   = ct.TYPE_NONE,
				file_id   = decl_file,
				node      = decl_node.type_parameters.id,
				kind      = .Object_Type_Param_Bounds,
				this_type = c.cur_this_type,
			})
		} else {
			tparams, tp_heap = _resolve_type_param_list_buf(c, decl_file, decl_node.type_parameters, tp_stack[:])
		}
		c.diags = save_tp_diags
		_exit_cross_file_budget(c, tp_xf)
	}
	defer if tp_heap {
		delete(tparams, c.heap_alloc)
	}

	args_stack: [8]ct.Type_Id = ---
	args, args_heap, ok := _resolve_and_check_type_args_buf(c, file_id, span, tparams, ta_node, args_stack[:])
	defer if args_heap {
		delete(args, c.heap_alloc)
	}
	if !ok {
		return ct.TYPE_ERROR
	}

	return _instantiate_type_alias_body(c, sym.id, tparams, args, file_id, span)
}

@(private = "file", require_results)
_resolve_import_type_qualifier :: proc(
	c: ^Checker,
	target_file: binder.File_Id,
	amb_mod: binder.Symbol_Id,
	q: ast.Ts_Import_Type_Qualifier,
) -> binder.Symbol_Id {
	switch v in q {
	case ^ast.Ident_Name:
		if v == nil {
			return binder.SYMBOL_ID_NONE
		}
		atom, ok := lookup_pb_atom(c, v.name)
		if !ok {
			return binder.SYMBOL_ID_NONE
		}
		if amb_mod != binder.SYMBOL_ID_NONE {
			if mod := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, amb_mod)); mod != nil && mod.exports != binder.SYMBOL_TABLE_ID_NONE {
				if exp_sym, found := binder.symbol_table_pool_get(&c.pb.tables, mod.exports, atom); found {
					return exp_sym
				}
			}
			return binder.SYMBOL_ID_NONE
		}
		sym, _ := binder.resolve_module_export(c.pb, target_file, atom)
		return sym
	case ^ast.Ts_Import_Type_Qualified_Name:
		if v == nil || v.right == nil {
			return binder.SYMBOL_ID_NONE
		}
		left_sym := _resolve_import_type_qualifier(c, target_file, amb_mod, v.left)
		if left_sym == binder.SYMBOL_ID_NONE {
			return binder.SYMBOL_ID_NONE
		}
		if resolved, ok := _resolve_alias(c, left_sym); ok {
			left_sym = resolved
		}
		ls := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, left_sym))
		if ls == nil || ls.exports == binder.SYMBOL_TABLE_ID_NONE {
			return binder.SYMBOL_ID_NONE
		}
		ratom, ok := lookup_pb_atom(c, v.right.name)
		if !ok {
			return binder.SYMBOL_ID_NONE
		}
		if mem, found := binder.symbol_table_pool_get(&c.pb.tables, ls.exports, ratom); found {
			return binder.get_canonical_symbol(c.pb, mem)
		}
	}
	return binder.SYMBOL_ID_NONE
}

@(private = "file", require_results)
_import_type_qualifier_leaf_name :: proc "contextless" (q: ast.Ts_Import_Type_Qualifier) -> string {
	switch v in q {
	case ^ast.Ident_Name:
		return v.name if v != nil else ""
	case ^ast.Ts_Import_Type_Qualified_Name:
		return v.right.name if (v != nil && v.right != nil) else ""
	}
	return ""
}

// Value-side property fallback for `typeof import("./mod").obj.prop` where `obj` is an exported
// value (not a namespace/module) and `.prop` accesses a property on its value type.
@(private = "file", require_results)
_resolve_import_type_typeof_value :: proc(
	c: ^Checker,
	target_file: binder.File_Id,
	amb_mod: binder.Symbol_Id,
	q: ast.Ts_Import_Type_Qualifier,
) -> (ct.Type_Id, bool) {
	switch v in q {
	case ^ast.Ident_Name:
		sym := _resolve_import_type_qualifier(c, target_file, amb_mod, q)
		if sym == binder.SYMBOL_ID_NONE {
			if v != nil {
				if eq_prop, eq_ok := _resolve_module_export_equals_property(c, target_file, amb_mod, intern_str(c, v.name)); eq_ok {
					return eq_prop.type_id, true
				}
			}
			return ct.TYPE_ERROR, false
		}
		if resolved, ok := _resolve_alias(c, sym); ok {
			sym = resolved
		}
		return get_type_of_symbol(c, binder.get_canonical_symbol(c.pb, sym)), true
	case ^ast.Ts_Import_Type_Qualified_Name:
		if v == nil || v.right == nil {
			return ct.TYPE_ERROR, false
		}
		left_t, ok := _resolve_import_type_typeof_value(c, target_file, amb_mod, v.left)
		if !ok || left_t == ct.TYPE_NONE || left_t == ct.TYPE_ERROR {
			return ct.TYPE_ERROR, false
		}
		prop_atom := intern_str(c, v.right.name)
		if prop, found := get_property_of_type(c, left_t, prop_atom); found {
			return prop.type_id, true
		}
	}
	return ct.TYPE_ERROR, false
}

// =============================================================================
// Deferred Recursive Type Alias Resolution
// =============================================================================

@(private = "package", require_results)
_tp_decl_refs_resolving_alias :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	tp_decl: ^ast.Ts_Type_Parameter_Declaration,
) -> bool {
	if tp_decl == nil {
		return false
	}
	for &tp in tp_decl.params {
		if tp.constraint != nil && _type_node_refs_resolving_alias(c, file_id, tp.constraint) {
			return true
		}
		if tp.default_type != nil && _type_node_refs_resolving_alias(c, file_id, tp.default_type) {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_type_args_ref_resolving_alias :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	ta: ^ast.Ts_Type_Parameter_Instantiation,
	depth: int = 0,
	visited: ^[dynamic; 16]binder.Symbol_Id = nil,
) -> bool {
	if ta == nil {
		return false
	}
	for p in ta.params {
		if _type_node_refs_resolving_alias(c, file_id, p, depth + 1, visited) {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_tuple_elem_refs_resolving_alias :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	el: ast.Ts_Tuple_Elem,
	depth: int,
	visited: ^[dynamic; 16]binder.Symbol_Id = nil,
) -> bool {
	if v, is_opt := el.(^ast.Ts_Optional_Type); is_opt {
		return v != nil && _type_node_refs_resolving_alias(c, file_id, v.type_annotation, depth + 1, visited)
	}
	if v, is_rest := el.(^ast.Ts_Rest_Type); is_rest {
		return v != nil && _type_node_refs_resolving_alias(c, file_id, v.type_annotation, depth + 1, visited)
	}
	if v, is_named := el.(^ast.Ts_Named_Tuple_Member); is_named {
		return v != nil && _tuple_elem_refs_resolving_alias(c, file_id, v.element_type, depth + 1, visited)
	}
	if ty, ok := ast.ts_tuple_elem_as_type(el); ok {
		return _type_node_refs_resolving_alias(c, file_id, ty, depth + 1, visited)
	}
	return false
}

@(private = "package", require_results)
_type_node_refs_resolving_alias :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	tn: ast.Ts_Type,
	depth: int = 0,
	visited: ^[dynamic; 16]binder.Symbol_Id = nil,
) -> bool {
	if tn == nil || depth >= 32 {
		return false
	}
	local_visited: [dynamic; 16]binder.Symbol_Id
	vis := visited
	if vis == nil {
		vis = &local_visited
	}
	#partial switch n in tn {
	case ^ast.Ts_Type_Reference:
		if n == nil {
			return false
		}
		if sym_id, found := _resolve_type_name(c, file_id, n.id, ast.ts_type_ref_name(n)); found && sym_id != binder.SYMBOL_ID_NONE {
			if resolved, r_ok := _resolve_alias(c, sym_id); r_ok {
				sym_id = resolved
			}
			sym_id = binder.get_canonical_symbol(c.pb, sym_id)
			if int(sym_id) < len(c.resolving_declared) && c.resolving_declared[sym_id] {
				return true
			}
			// Follow both non-generic AND generic type aliases (up to depth 8, cycle-guarded by `vis`)
			// to catch mutually recursive mapped/generic cycles (e.g. `A<T> <-> B<T>`,
			// `StructuredCloneableCollection <-> StructuredCloneable`, `JsonifiableObject <-> Jsonifiable`).
			if depth < 8 {
				sym := binder.get_symbol(c.pb, sym_id)
				if sym != nil && (.Type_Alias in sym.flags) {
					seen := false
					for prev in vis {
						if prev == sym_id {
							seen = true
							break
						}
					}
					if !seen && len(vis) < cap(vis) {
						append(vis, sym_id)
						if alias_decl, alias_file := _find_type_alias_decl(c, sym); alias_decl != nil &&
							alias_decl.type_annotation != nil {
							if _type_node_refs_resolving_alias(c, alias_file, alias_decl.type_annotation, depth + 1, vis) {
								return true
							}
						}
					}
				}
			}
		}
		return _type_args_ref_resolving_alias(c, file_id, n.type_arguments, depth + 1, vis)

	case ^ast.Ts_Type_Literal:
		if n == nil {
			return false
		}
		for m in n.members {
			switch s in m {
			case ^ast.Ts_Property_Signature:
				if s != nil && _type_node_refs_resolving_alias(c, file_id, s.type_annotation, depth + 1, vis) {
					return true
				}
			case ^ast.Ts_Method_Signature:
				if s != nil {
					if _formal_params_ref_resolving_alias(c, file_id, s.params, depth + 1, vis) ||
						_type_node_refs_resolving_alias(c, file_id, s.return_type, depth + 1, vis) {
						return true
					}
				}
			case ^ast.Ts_Call_Signature_Declaration:
				if s != nil {
					if _formal_params_ref_resolving_alias(c, file_id, s.params, depth + 1, vis) ||
						_type_node_refs_resolving_alias(c, file_id, s.return_type, depth + 1, vis) {
						return true
					}
				}
			case ^ast.Ts_Construct_Signature_Declaration:
				if s != nil {
					if _formal_params_ref_resolving_alias(c, file_id, s.params, depth + 1, vis) ||
						_type_node_refs_resolving_alias(c, file_id, s.return_type, depth + 1, vis) {
						return true
					}
				}
			case ^ast.Ts_Index_Signature:
				if s != nil && _type_node_refs_resolving_alias(c, file_id, s.type_annotation, depth + 1, vis) {
					return true
				}
			}
		}
		return false

	case ^ast.Ts_Function_Type:
		if n == nil {
			return false
		}
		return _formal_params_ref_resolving_alias(c, file_id, n.params, depth + 1, vis) ||
			_type_node_refs_resolving_alias(c, file_id, n.return_type, depth + 1, vis)

	case ^ast.Ts_Constructor_Type:
		if n == nil {
			return false
		}
		return _formal_params_ref_resolving_alias(c, file_id, n.params, depth + 1, vis) ||
			_type_node_refs_resolving_alias(c, file_id, n.return_type, depth + 1, vis)

	case ^ast.Ts_Parenthesized_Type:
		return n != nil && _type_node_refs_resolving_alias(c, file_id, n.type_annotation, depth + 1, vis)

	case ^ast.Ts_Array_Type:
		return n != nil && _type_node_refs_resolving_alias(c, file_id, n.element_type, depth + 1, vis)

	case ^ast.Ts_Type_Operator:
		return n != nil && _type_node_refs_resolving_alias(c, file_id, n.type_annotation, depth + 1, vis)

	case ^ast.Ts_Union_Type:
		if n == nil {
			return false
		}
		for t in n.types {
			if _type_node_refs_resolving_alias(c, file_id, t, depth + 1, vis) {
				return true
			}
		}
		return false

	case ^ast.Ts_Intersection_Type:
		if n == nil {
			return false
		}
		for t in n.types {
			if _type_node_refs_resolving_alias(c, file_id, t, depth + 1, vis) {
				return true
			}
		}
		return false

	case ^ast.Ts_Tuple_Type:
		if n == nil {
			return false
		}
		for el in n.element_types {
			if _tuple_elem_refs_resolving_alias(c, file_id, el, depth + 1, vis) {
				return true
			}
		}
		return false

	case ^ast.Ts_Indexed_Access_Type:
		if n == nil {
			return false
		}
		return _type_node_refs_resolving_alias(c, file_id, n.object_type, depth + 1, vis) ||
			_type_node_refs_resolving_alias(c, file_id, n.index_type, depth + 1, vis)

	case ^ast.Ts_Conditional_Type:
		if n == nil {
			return false
		}
		return _type_node_refs_resolving_alias(c, file_id, n.check_type, depth + 1, vis) ||
			_type_node_refs_resolving_alias(c, file_id, n.extends_type, depth + 1, vis) ||
			_type_node_refs_resolving_alias(c, file_id, n.true_type, depth + 1, vis) ||
			_type_node_refs_resolving_alias(c, file_id, n.false_type, depth + 1, vis)

	case ^ast.Ts_Mapped_Type:
		if n == nil {
			return false
		}
		if n.type_parameter != nil && _type_node_refs_resolving_alias(c, file_id, n.type_parameter.constraint, depth + 1, vis) {
			return true
		}
		return _type_node_refs_resolving_alias(c, file_id, n.name_type, depth + 1, vis) ||
			_type_node_refs_resolving_alias(c, file_id, n.type_annotation, depth + 1, vis)

	case ^ast.Jsdoc_Nullable_Type:
		return n != nil && _type_node_refs_resolving_alias(c, file_id, n.type_annotation, depth + 1, vis)

	case ^ast.Jsdoc_Non_Nullable_Type:
		return n != nil && _type_node_refs_resolving_alias(c, file_id, n.type_annotation, depth + 1, vis)
	}
	return false
}

// Detect TS4109 (`Type arguments for 'X' circularly reference themselves`):
// inside a deferred generic interface/class reference `X<...>` whose own alias resolves to
// `self_type`, any type argument that eagerly evaluates `self_type` via an indexed access
// (`Mxs['p1']`), conditional check/extends (`X extends {} ? ... : ...`), or `keyof X`
// circularly depends on `X`'s own unresolved type arguments.
@(private = "file", require_results)
_type_node_is_self_type :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	tn: ast.Ts_Type,
	self_type: ct.Type_Id,
	depth: int,
) -> bool {
	if tn == nil || self_type == ct.TYPE_NONE || depth >= 16 {
		return false
	}
	#partial switch n in tn {
	case ^ast.Ts_Parenthesized_Type:
		return n != nil && _type_node_is_self_type(c, file_id, n.type_annotation, self_type, depth + 1)
	case ^ast.Ts_Type_Reference:
		if n == nil {
			return false
		}
		if sym_id, found := _resolve_type_name(c, file_id, n.id, ast.ts_type_ref_name(n)); found && sym_id != binder.SYMBOL_ID_NONE {
			if resolved, r_ok := _resolve_alias(c, sym_id); r_ok {
				sym_id = resolved
			}
			sym_id = binder.get_canonical_symbol(c.pb, sym_id)
			if int(sym_id) < len(c.declared_types) && c.declared_types[sym_id] == self_type {
				return true
			}
		}
	case ^ast.Ts_Indexed_Access_Type:
		return n != nil && _type_node_is_self_type(c, file_id, n.object_type, self_type, depth + 1)
	}
	return false
}

@(private = "file", require_results)
_type_node_circularly_evals_self :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	tn: ast.Ts_Type,
	self_type: ct.Type_Id,
	depth: int,
) -> bool {
	if tn == nil || self_type == ct.TYPE_NONE || depth >= 16 {
		return false
	}
	#partial switch n in tn {
	case ^ast.Ts_Parenthesized_Type:
		return n != nil && _type_node_circularly_evals_self(c, file_id, n.type_annotation, self_type, depth + 1)
	case ^ast.Ts_Indexed_Access_Type:
		if n == nil {
			return false
		}
		if _type_node_is_self_type(c, file_id, n.object_type, self_type, depth + 1) {
			return true
		}
		return _type_node_circularly_evals_self(c, file_id, n.object_type, self_type, depth + 1) ||
			_type_node_circularly_evals_self(c, file_id, n.index_type, self_type, depth + 1)
	case ^ast.Ts_Conditional_Type:
		if n == nil {
			return false
		}
		if _type_node_is_self_type(c, file_id, n.check_type, self_type, depth + 1) ||
			_type_node_is_self_type(c, file_id, n.extends_type, self_type, depth + 1) {
			return true
		}
		return _type_node_circularly_evals_self(c, file_id, n.check_type, self_type, depth + 1) ||
			_type_node_circularly_evals_self(c, file_id, n.extends_type, self_type, depth + 1) ||
			_type_node_circularly_evals_self(c, file_id, n.true_type, self_type, depth + 1) ||
			_type_node_circularly_evals_self(c, file_id, n.false_type, self_type, depth + 1)
	case ^ast.Ts_Type_Operator:
		if n == nil {
			return false
		}
		if n.op == .Keyof && _type_node_is_self_type(c, file_id, n.type_annotation, self_type, depth + 1) {
			return true
		}
		return _type_node_circularly_evals_self(c, file_id, n.type_annotation, self_type, depth + 1)
	case ^ast.Ts_Union_Type:
		if n != nil {
			for m in n.types {
				if _type_node_circularly_evals_self(c, file_id, m, self_type, depth + 1) {
					return true
				}
			}
		}
	case ^ast.Ts_Intersection_Type:
		if n != nil {
			for m in n.types {
				if _type_node_circularly_evals_self(c, file_id, m, self_type, depth + 1) {
					return true
				}
			}
		}
	case ^ast.Ts_Type_Reference:
		if n != nil && n.type_arguments != nil {
			return _type_args_circularly_eval_self(c, file_id, n.type_arguments, self_type, depth + 1)
		}
	case ^ast.Ts_Array_Type:
		return n != nil && _type_node_circularly_evals_self(c, file_id, n.element_type, self_type, depth + 1)
	case ^ast.Ts_Tuple_Type:
		if n != nil {
			for el in n.element_types {
				if _tuple_elem_circularly_evals_self(c, file_id, el, self_type, depth + 1) {
					return true
				}
			}
		}
	}
	return false
}

@(private = "file", require_results)
_tuple_elem_circularly_evals_self :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	el: ast.Ts_Tuple_Elem,
	self_type: ct.Type_Id,
	depth: int,
) -> bool {
	if depth >= 16 {
		return false
	}
	if v, is_opt := el.(^ast.Ts_Optional_Type); is_opt {
		return v != nil && _type_node_circularly_evals_self(c, file_id, v.type_annotation, self_type, depth + 1)
	}
	if v, is_rest := el.(^ast.Ts_Rest_Type); is_rest {
		return v != nil && _type_node_circularly_evals_self(c, file_id, v.type_annotation, self_type, depth + 1)
	}
	if v, is_named := el.(^ast.Ts_Named_Tuple_Member); is_named {
		return v != nil && _tuple_elem_circularly_evals_self(c, file_id, v.element_type, self_type, depth + 1)
	}
	if tt, ok := ast.ts_tuple_elem_as_type(el); ok {
		return _type_node_circularly_evals_self(c, file_id, tt, self_type, depth + 1)
	}
	return false
}

@(private = "file", require_results)
_type_args_circularly_eval_self :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	ta: ^ast.Ts_Type_Parameter_Instantiation,
	self_type: ct.Type_Id,
	depth: int,
) -> bool {
	if ta == nil {
		return false
	}
	for p in ta.params {
		if _type_node_circularly_evals_self(c, file_id, p, self_type, depth + 1) {
			return true
		}
	}
	return false
}

@(private = "file")
_populate_deferred_tuple_from_ast :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	tup_id: ct.Type_Id,
	n: ^ast.Ts_Tuple_Type,
) {
	if n == nil || len(n.element_types) == 0 {
		return
	}
	count := len(n.element_types)
	elem_types, e1 := make([]ct.Type_Id, count, c.heap_alloc)
	elem_flags, e2 := make([]ct.Tuple_Elem_Flags, count, c.heap_alloc)
	elem_names, e3 := make([]str.Atom, count, c.heap_alloc)
	if e1 != nil || e2 != nil || e3 != nil {
		delete(elem_types, c.heap_alloc)
		delete(elem_flags, c.heap_alloc)
		delete(elem_names, c.heap_alloc)
		return
	}
	defer {
		delete(elem_types, c.heap_alloc)
		delete(elem_flags, c.heap_alloc)
		delete(elem_names, c.heap_alloc)
	}

	has_names := false
	seen_unbounded_rest := false
	hits_before := c.instantiation_limit_hits
	for raw_el, i in n.element_types {
		if _should_abort_instantiation(c, hits_before) {
			return
		}
		elem_names[i] = str.ATOM_NONE
		flags := ct.Tuple_Elem_Flags{.Required}
		et: ct.Type_Id = ct.TYPE_ERROR

		if el, is_opt := raw_el.(^ast.Ts_Optional_Type); is_opt {
			flags = {.Optional}
			if el != nil {
				et = get_type_from_type_node(c, file_id, el.type_annotation)
			}
		} else if el, is_rest := raw_el.(^ast.Ts_Rest_Type); is_rest {
			if el != nil {
				inner := get_type_from_type_node(c, file_id, el.type_annotation)
				if arr_el, _, is_arr := get_array_element_type(c, inner); is_arr {
					flags = {.Rest}
					et = arr_el
				} else {
					flags = {.Variadic}
					et = inner
				}
			}
		} else if named, is_named := raw_el.(^ast.Ts_Named_Tuple_Member); is_named && named != nil {
			if named.label != nil {
				elem_names[i] = intern_str(c, named.label.name)
				has_names = true
			}
			if sub, is_sub_rest := named.element_type.(^ast.Ts_Rest_Type); is_sub_rest {
				if sub != nil {
					inner := get_type_from_type_node(c, file_id, sub.type_annotation)
					if arr_el, _, is_arr := get_array_element_type(c, inner); is_arr {
						flags = {.Rest}
						et = arr_el
					} else {
						flags = {.Variadic}
						et = inner
					}
				}
			} else if sub, is_sub_opt := named.element_type.(^ast.Ts_Optional_Type); is_sub_opt {
				flags = {.Optional}
				if sub != nil {
					et = get_type_from_type_node(c, file_id, sub.type_annotation)
				}
			} else if sub_ty, sub_ok := ast.ts_tuple_elem_as_type(named.element_type); sub_ok {
				if named.optional {
					flags = {.Optional}
				}
				et = get_type_from_type_node(c, file_id, sub_ty)
			}
		} else if ty, ty_ok := ast.ts_tuple_elem_as_type(raw_el); ty_ok {
			et = get_type_from_type_node(c, file_id, ty)
		}

		// TS1262: a tuple type cannot contain more than one unbounded rest element
		// (e.g. `[...string[], ...number[]]`), while bounded variadics (`[...T, ...U]`) remain valid.
		is_unbounded_rest := .Rest in flags
		if !is_unbounded_rest && (.Variadic in flags) {
			if et == ct.TYPE_ANY {
				is_unbounded_rest = true
			} else if ct.store_kind(&c.store, et) == .Tuple {
				if sub_tup := ct.store_tuple(&c.store, et); sub_tup != nil && (.Rest in sub_tup.combined_flags) {
					is_unbounded_rest = true
				}
			}
		}
		if is_unbounded_rest {
			if seen_unbounded_rest {
				emit_diag(
					c,
					file_id,
					ast.ts_tuple_elem_span(raw_el),
					diag.DIAG_T_INVALID_TUPLE_ELEMENT,
					"multiple_rest_tuple_elements",
					"single rest element",
					"rest element",
				)
			}
			seen_unbounded_rest = true
		}

		elem_types[i] = et
		elem_flags[i] = flags
	}

	names_arg := elem_names if has_names else nil
	_ = ct.populate_deferred_tuple_shell(&c.store, tup_id, elem_types, elem_flags, names_arg)
}

@(private = "package", require_results)
_is_pending_deferred_type :: proc "contextless" (c: ^Checker, type_id: ct.Type_Id) -> bool {
	for p in c.pending_deferred_types {
		if p.type_id == type_id {
			return true
		}
	}
	for d in 0 ..< c.draining_deferred_depth {
		for p in c.draining_deferred_batches[d] {
			if p.type_id == type_id {
				return true
			}
		}
	}
	return false
}

@(private = "package", require_results)
_find_pending_deferred_entry :: proc "contextless" (c: ^Checker, type_id: ct.Type_Id) -> (Pending_Deferred_Type, bool) {
	for p in c.pending_deferred_types {
		if p.type_id == type_id {
			return p, true
		}
	}
	for d := c.draining_deferred_depth - 1; d >= 0; d -= 1 {
		for p in c.draining_deferred_batches[d] {
			if p.type_id == type_id {
				return p, true
			}
		}
	}
	return {}, false
}

@(private = "package", require_results)
_find_pending_instantiated_entry :: proc "contextless" (
	c: ^Checker,
	kind: Deferred_Alias_Node_Kind,
	src_type: ct.Type_Id,
	mapper: ct.Mapper_Id,
) -> (ct.Type_Id, bool) {
	for p in c.pending_deferred_types {
		if p.kind == kind && p.src_type == src_type && p.mapper == mapper {
			return p.type_id, true
		}
	}
	for d := c.draining_deferred_depth - 1; d >= 0; d -= 1 {
		for p in c.draining_deferred_batches[d] {
			if p.kind == kind && p.src_type == src_type && p.mapper == mapper {
				return p.type_id, true
			}
		}
	}
	return ct.TYPE_NONE, false
}

@(private = "file")
_collect_mapper_source_params :: proc(
	s: ^ct.Type_Store,
	mapper_id: ct.Mapper_Id,
	out: ^[dynamic]ct.Type_Id,
	depth: int = 0,
) {
	if s == nil || mapper_id == ct.MAPPER_ID_NONE || depth >= 32 {
		return
	}
	m := ct.store_mapper(s, mapper_id)
	if m == nil {
		return
	}
	switch m.kind {
	case .Identity:
		return
	case .Simple:
		tp := ct.Type_Id(m.a)
		if tp == ct.TYPE_NONE {
			return
		}
		for ex in out^ {
			if ex == tp {
				return
			}
		}
		_, _ = append(out, tp)
	case .Array:
		srcs := ct.store_type_list(s, ct.Type_List_Id(m.a))
		for tp in srcs {
			if tp == ct.TYPE_NONE {
				continue
			}
			exists := false
			for ex in out^ {
				if ex == tp {
					exists = true
					break
				}
			}
			if !exists {
				_, _ = append(out, tp)
			}
		}
	case .Merged, .Composite:
		_collect_mapper_source_params(s, ct.Mapper_Id(m.a), out, depth + 1)
		_collect_mapper_source_params(s, ct.Mapper_Id(m.b), out, depth + 1)
	}
}

// Compose `m1` followed by `m2` into a canonical sorted flat mapper, dropping identity entries
// (`T -> T`) so cyclic deferred-tuple / deferred-ref instantiations hit fixed points in O(1).
@(private = "package", require_results)
_compose_flat_mapper :: proc(c: ^Checker, m1, m2: ct.Mapper_Id) -> ct.Mapper_Id {
	if m1 == ct.MAPPER_ID_NONE && m2 == ct.MAPPER_ID_NONE {
		return ct.MAPPER_ID_NONE
	}
	srcs, s_err := make([dynamic]ct.Type_Id, 0, 8, c.heap_alloc)
	if s_err != nil {
		combined, _ := ct.combine_mappers(&c.store, m1, m2)
		return combined
	}
	defer delete(srcs)

	_collect_mapper_source_params(&c.store, m1, &srcs)
	_collect_mapper_source_params(&c.store, m2, &srcs)
	if len(srcs) == 0 {
		return ct.MAPPER_ID_NONE
	}

	// Insertion sort by Type_Id for canonical mapper interning.
	for i in 1 ..< len(srcs) {
		key := srcs[i]
		j := i - 1
		for j >= 0 && srcs[j] > key {
			srcs[j + 1] = srcs[j]
			j -= 1
		}
		srcs[j + 1] = key
	}

	dsts, d_err := make([]ct.Type_Id, len(srcs), c.heap_alloc)
	if d_err != nil {
		combined, _ := ct.combine_mappers(&c.store, m1, m2)
		return combined
	}
	defer delete(dsts, c.heap_alloc)

	kept := 0
	for src in srcs {
		mid := _apply_mapper_to_type_param(c, src, m1) if m1 != ct.MAPPER_ID_NONE else src
		dst := instantiate_type(c, mid, m2) if m2 != ct.MAPPER_ID_NONE else mid
		if dst != src {
			srcs[kept] = src
			dsts[kept] = dst
			kept += 1
		}
	}
	if kept == 0 {
		return ct.MAPPER_ID_NONE
	}
	if kept == 1 {
		res, _ := ct.make_simple_mapper(&c.store, srcs[0], dsts[0])
		return res
	}
	res, _ := ct.make_array_mapper(&c.store, srcs[:kept], dsts[:kept])
	return res
}

@(private = "package")
_drain_pending_deferred_types :: proc(c: ^Checker) {
	if c.draining_deferred_depth > 0 {
		return
	}
	prev_active_cond_base := c.active_cond_base
	c.active_cond_base = nil
	defer c.active_cond_base = prev_active_cond_base
	MAX_DRAIN_ROUNDS :: 1024
	for round := 0; len(c.pending_deferred_types) > 0 && round < MAX_DRAIN_ROUNDS; round += 1 {
		batch, err := make([]Pending_Deferred_Type, len(c.pending_deferred_types), c.heap_alloc)
		if err != nil {
			clear(&c.pending_deferred_types)
			return
		}
		copy(batch, c.pending_deferred_types[:])
		clear(&c.pending_deferred_types)

		pushed_batch := false
		if c.draining_deferred_depth < len(c.draining_deferred_batches) {
			c.draining_deferred_batches[c.draining_deferred_depth] = batch
			c.draining_deferred_depth += 1
			pushed_batch = true
		}

		has_inst_entries := false
		for entry in batch {
			if entry.kind == .Instantiated_Tuple || entry.kind == .Instantiated_Ref {
				has_inst_entries = true
				continue
			}
			save_this := c.cur_this_type
			if entry.this_type != ct.TYPE_NONE {
				c.cur_this_type = entry.this_type
			}
			save_diags := c.diags
			if _should_suppress_diags_for_file(c, entry.file_id) {
				c.diags = nil
			}

			switch entry.kind {
			case .Type_Literal, .Function_Type, .Constructor_Type:
				if ct.store_kind(&c.store, entry.type_id) == .Mapped {
					_populate_deferred_mapped_template(c, entry.file_id, entry.type_id, entry.node)
				} else {
					ensure_object_members_resolved(c, entry.type_id)
				}

			case .Array_Type:
				if f := binder.get_file(c.pb, entry.file_id); f != nil && int(entry.node) < len(f.nodes) {
					if arr_node, ok := f.nodes[entry.node].(^ast.Ts_Array_Type); ok && arr_node != nil {
						elem := get_type_from_type_node(c, entry.file_id, arr_node.element_type)
						single_arg := [1]ct.Type_Id{elem}
						_ = ct.object_set_type_args(&c.store, entry.type_id, single_arg[:])
					}
				}

			case .Tuple_Type:
				if f := binder.get_file(c.pb, entry.file_id); f != nil && int(entry.node) < len(f.nodes) {
					if tup_node, ok := f.nodes[entry.node].(^ast.Ts_Tuple_Type); ok && tup_node != nil {
						_populate_deferred_tuple_from_ast(c, entry.file_id, entry.type_id, tup_node)
					}
				}

			case .Object_Type_Param_Bounds:
				if f := binder.get_file(c.pb, entry.file_id); f != nil && int(entry.node) < len(f.nodes) {
					if tp_decl, ok := f.nodes[entry.node].(^ast.Ts_Type_Parameter_Declaration); ok && tp_decl != nil {
						c.members_resolving_depth += 1
						tparams := _resolve_type_param_list(c, entry.file_id, tp_decl)
						if entry.type_id != ct.TYPE_NONE {
							if oh := ct.store_header(&c.store, entry.type_id); oh != nil && oh.symbol != binder.SYMBOL_ID_NONE {
								if osym := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, oh.symbol)); osym != nil && binder.symbol_has_multiple_decls(osym) {
									_resolve_merged_type_param_bounds(c, osym, tp_decl, tparams)
								}
							}
						}
						delete(tparams, c.heap_alloc)
						c.members_resolving_depth -= 1
					}
				}

			case .Type_Ref_Args:
				if f := binder.get_file(c.pb, entry.file_id); f != nil && int(entry.node) < len(f.nodes) {
					if ref, ok := f.nodes[entry.node].(^ast.Ts_Type_Reference); ok && ref != nil {
						obj := ct.store_object(&c.store, entry.type_id)
						if obj != nil && obj.target != ct.TYPE_NONE {
							if ref.type_arguments != nil &&
								_type_args_circularly_eval_self(c, entry.file_id, ref.type_arguments, entry.type_id, 0) {
								if !_should_suppress_diags_for_file(c, entry.file_id) {
									emit_diag(c, entry.file_id, ref.span, diag.DIAG_T_CIRCULAR_TYPE, "circular_type_args", "", "")
								}
							}
							target := obj.target
							base_obj := ct.store_object(&c.store, target)
							base_tparams := ct.object_type_params(&c.store, base_obj)
							if base_obj != nil && len(base_tparams) > 0 {
								tp_stack: [8]ct.Type_Id = ---
								tparams, tp_heap := _stack_or_heap_copy(base_tparams, tp_stack[:], c.heap_alloc)
								args_stack: [8]ct.Type_Id = ---
								args, args_heap, ta_ok := _resolve_and_check_type_args_buf(c, entry.file_id, ref.span, tparams, ref.type_arguments, args_stack[:])
								if ta_ok {
									_ = ct.object_set_type_args(&c.store, entry.type_id, args)
								}
								if args_heap {
									delete(args, c.heap_alloc)
								}
								if tp_heap {
									delete(tparams, c.heap_alloc)
								}
							}
						}
					}
				}

			case .Generic_Alias_Obj:
				if f := binder.get_file(c.pb, entry.file_id); f != nil && int(entry.node) < len(f.nodes) {
					if ref, ok := f.nodes[entry.node].(^ast.Ts_Type_Reference); ok && ref != nil {
						raw_resolved := _type_from_type_reference(c, entry.file_id, ref)
						resolved := raw_resolved
						if ct.store_kind(&c.store, resolved) == .Mapped {
							resolved = resolve_mapped_type(c, resolved)
						}
						if ct.store_kind(&c.store, resolved) == .Object {
							ensure_object_members_resolved(c, resolved)
							if src_obj := ct.store_object(&c.store, resolved); src_obj != nil {
								props_stack: [16]ct.Prop_Info = ---
								props_snap, props_heap := _stack_or_heap_copy(ct.object_props(&c.store, src_obj), props_stack[:], c.heap_alloc)
								calls_stack: [8]ct.Sig_Id = ---
								calls_snap, calls_heap := _stack_or_heap_copy(ct.object_call_sigs(&c.store, src_obj), calls_stack[:], c.heap_alloc)
								ctors_stack: [8]ct.Sig_Id = ---
								ctors_snap, ctors_heap := _stack_or_heap_copy(ct.object_construct_sigs(&c.store, src_obj), ctors_stack[:], c.heap_alloc)
								idx_stack: [4]ct.Index_Info = ---
								idx_snap, idx_heap := _stack_or_heap_copy(ct.object_index_infos(&c.store, src_obj), idx_stack[:], c.heap_alloc)

								_ = ct.object_freeze_members(&c.store, entry.type_id, props_snap, calls_snap, ctors_snap, idx_snap, nil)

								if props_heap {
									delete(props_snap, c.heap_alloc)
								}
								if calls_heap {
									delete(calls_snap, c.heap_alloc)
								}
								if ctors_heap {
									delete(ctors_snap, c.heap_alloc)
								}
								if idx_heap {
									delete(idx_snap, c.heap_alloc)
								}
							}
						}
						if orig_sym, orig_args, has_orig := _alias_origin_get(&c.variance_cache, raw_resolved); has_orig && len(orig_args) > 0 {
							_record_alias_origin(c, entry.type_id, orig_sym, orig_args)
						} else if resolved != raw_resolved {
							if orig_sym2, orig_args2, has_orig2 := _alias_origin_get(&c.variance_cache, resolved); has_orig2 && len(orig_args2) > 0 {
								_record_alias_origin(c, entry.type_id, orig_sym2, orig_args2)
							}
						}
						if dh := ct.store_header(&c.store, entry.type_id); dh != nil {
							dh.object_flags += {.Members_Resolved}
						}
					}
				}

			case .Instantiated_Tuple, .Instantiated_Ref:
			}

			if eh := ct.store_header(&c.store, entry.type_id); eh != nil {
				eh.object_flags -= {.Contains_Type_Variables_Computed, .Contains_Type_Variables}
			}

			c.diags = save_diags
			c.cur_this_type = save_this
		}

		// Pass 2: populate deferred tuple/ref instantiations once their source shells are populated.
		if has_inst_entries {
			for entry in batch {
				if entry.kind == .Instantiated_Tuple {
					if dst_tup := ct.store_tuple(&c.store, entry.type_id); dst_tup != nil && len(dst_tup.elem_types) > 0 {
						continue
					}
					src_tup := ct.store_tuple(&c.store, entry.src_type)
					if src_tup == nil || len(src_tup.elem_types) == 0 {
						_, _ = append(&c.pending_deferred_types, entry)
						continue
					}
					elems_stack: [8]ct.Type_Id = ---
					elems, elems_heap := _stack_or_heap_copy(src_tup.elem_types, elems_stack[:], c.heap_alloc)
					flags_stack: [8]ct.Tuple_Elem_Flags = ---
					flags, flags_heap := _stack_or_heap_copy(src_tup.elem_flags, flags_stack[:], c.heap_alloc)
					names_stack: [8]str.Atom = ---
					names, names_heap := _stack_or_heap_copy(src_tup.elem_names, names_stack[:], c.heap_alloc)

					_, _ = append(&c.instantiating_objects, Instantiating_Object_Entry{
						src    = entry.src_type,
						mapper = entry.mapper,
						dst    = entry.type_id,
					})
					c.unpopulated_inst_shells += 1
					hits_before := c.instantiation_limit_hits
					aborted := false
					for et, i in elems {
						if _should_abort_instantiation(c, hits_before) {
							aborted = true
							break
						}
						elems[i] = instantiate_type(c, et, entry.mapper)
					}
					_ = pop(&c.instantiating_objects)
					c.unpopulated_inst_shells -= 1

					if !aborted {
						_ = ct.populate_deferred_tuple_shell(&c.store, entry.type_id, elems, flags, names)
					}
					if eh := ct.store_header(&c.store, entry.type_id); eh != nil {
						eh.object_flags -= {.Contains_Type_Variables_Computed, .Contains_Type_Variables}
					}
					if elems_heap {
						delete(elems, c.heap_alloc)
					}
					if flags_heap {
						delete(flags, c.heap_alloc)
					}
					if names_heap {
						delete(names, c.heap_alloc)
					}
				} else if entry.kind == .Instantiated_Ref {
					if dst_obj := ct.store_object(&c.store, entry.type_id); dst_obj != nil {
						dst_args := ct.object_type_args(&c.store, dst_obj)
						if len(dst_args) > 0 && dst_args[0] != ct.TYPE_NONE {
							continue
						}
					}
					src_obj := ct.store_object(&c.store, entry.src_type)
					src_args := ct.object_type_args(&c.store, src_obj) if src_obj != nil else nil
					if len(src_args) == 0 || src_args[0] == ct.TYPE_NONE {
						_, _ = append(&c.pending_deferred_types, entry)
						continue
					}
					args_stack: [8]ct.Type_Id = ---
					args, args_heap := _stack_or_heap_copy(src_args, args_stack[:], c.heap_alloc)

					_, _ = append(&c.instantiating_objects, Instantiating_Object_Entry{
						src    = entry.src_type,
						mapper = entry.mapper,
						dst    = entry.type_id,
					})
					c.unpopulated_inst_shells += 1
					hits_before := c.instantiation_limit_hits
					aborted := false
					for a, i in args {
						if _should_abort_instantiation(c, hits_before) {
							aborted = true
							break
						}
						args[i] = instantiate_type(c, a, entry.mapper)
					}
					_ = pop(&c.instantiating_objects)
					c.unpopulated_inst_shells -= 1

					if !aborted {
						_ = ct.object_set_type_args(&c.store, entry.type_id, args)
					}
					if eh := ct.store_header(&c.store, entry.type_id); eh != nil {
						eh.object_flags -= {.Contains_Type_Variables_Computed, .Contains_Type_Variables}
					}
					if args_heap {
						delete(args, c.heap_alloc)
					}
				}
			}
		}

		if pushed_batch {
			c.draining_deferred_depth -= 1
			c.draining_deferred_batches[c.draining_deferred_depth] = nil
		}
		delete(batch, c.heap_alloc)
	}
	if len(c.pending_deferred_types) > 0 {
		clear(&c.pending_deferred_types)
	}
}
