#+vet explicit-allocators
// Member access, optional chaining, element indexing, private fields, and destructuring assignments.
package checker

import "core:strings"
import "mimir:arena"
import "mimir:ast"
import "mimir:diag"
import sp "mimir:span"
import "mimir:str"
import "mimir:syntax"
import binder "mimir_check:binder"
import ct "mimir_check:types"

// =============================================================================
// Member Access, Optional Chaining & Accessibility Checks
// =============================================================================

@(private = "package", require_results)
_check_chain_elem :: proc(c: ^Checker, file_id: binder.File_Id, elem: ast.Chain_Elem, chain_short: ^bool) -> ct.Type_Id {
	switch el in elem {
	case ^ast.Static_Member_Expr:
		return _check_static_member(c, file_id, el, true, chain_short)
	case ^ast.Computed_Member_Expr:
		return _check_computed_member(c, file_id, el, true, chain_short)
	case ^ast.Private_Field_Expr:
		return _check_private_field(c, file_id, el, true, chain_short)
	case ^ast.Call_Expr:
		return _check_call_expr(c, file_id, el, true, chain_short)
	case ^ast.Ts_Non_Null_Expr:
		if el == nil {
			return ct.TYPE_ERROR
		}
		inner := _check_chain_child(c, file_id, el.expression, chain_short)
		return _get_non_null_assert_type(c, inner)
	}
	return ct.TYPE_ERROR
}

@(private = "package", require_results)
_check_chain_child :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	expr: ast.Expr,
	chain_short: ^bool,
) -> ct.Type_Id {
	if expr == nil {
		return ct.TYPE_ERROR
	}
	res: ct.Type_Id
	#partial switch el in expr {
	case ^ast.Static_Member_Expr:
		res = _check_static_member(c, file_id, el, true, chain_short)
	case ^ast.Computed_Member_Expr:
		res = _check_computed_member(c, file_id, el, true, chain_short)
	case ^ast.Private_Field_Expr:
		res = _check_private_field(c, file_id, el, true, chain_short)
	case ^ast.Call_Expr:
		res = _check_call_expr(c, file_id, el, true, chain_short)
	case ^ast.Ts_Non_Null_Expr:
		inner := _check_chain_child(c, file_id, el.expression, chain_short)
		res = _get_non_null_assert_type(c, inner)
	case:
		// Anything else (including `Paren_Expr`, which explicitly breaks optional chain
		// short-circuiting per JS/TS spec!) evaluates via normal `check_expr`.
		return check_expr(c, file_id, expr)
	}
	if c.flow_state.eval_depth == 0 {
		_cache_node_type(c, file_id, ast.expr_id(expr), res)
	}
	return res
}

@(private = "package", require_results)
_check_static_member :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	e: ^ast.Static_Member_Expr,
	in_chain: bool,
	chain_short: ^bool = nil,
) -> ct.Type_Id {
	if e == nil {
		return ct.TYPE_ERROR
	}
	obj_t := _check_chain_child(c, file_id, e.object, chain_short) if in_chain else check_expr(c, file_id, e.object)
	is_opt := e.optional || (in_chain && chain_short == nil && _expr_is_optional_chain(e.object))
	if !is_opt && !c.opts.strict_null_checks && (obj_t == ct.TYPE_UNDEFINED || obj_t == ct.TYPE_NULL) &&
		_is_syntactic_null_or_undefined(c, file_id, e.object) {
		emit_diag(c, file_id, ast.expr_span(e.object), diag.DIAG_T_POSSIBLY_NULLISH, "possibly_nullish", "non-nullish", type_string(c, obj_t))
		return ct.TYPE_ERROR
	}

	effective_obj, became_opt := _unwrap_nullish_for_access(c, file_id, ast.expr_span(e.object), obj_t, is_opt)
	if became_opt && chain_short != nil {
		chain_short^ = true
	}
	return _finish_static_member_lookup(c, file_id, e, effective_obj, became_opt, chain_short)
}

@(private = "package", require_results)
_finish_static_member_lookup :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	e: ^ast.Static_Member_Expr,
	effective_obj: ct.Type_Id,
	became_opt: bool,
	chain_short: ^bool,
) -> ct.Type_Id {
	if effective_obj == ct.TYPE_ANY || effective_obj == ct.TYPE_ERROR {
		return effective_obj
	}
	if effective_obj == ct.TYPE_SILENT_NEVER || (effective_obj == ct.TYPE_NEVER && became_opt) {
		return ct.TYPE_UNDEFINED if (became_opt && chain_short == nil) else effective_obj
	}

	prop_atom := intern_str(c, e.property.name)
	is_super_obj := _is_super_expr(e.object)
	res_t := _lookup_property_access(c, file_id, e.property.span, effective_obj, prop_atom, e.property.name, false, e.id, is_super_obj)
	if res_t != ct.TYPE_ERROR {
		if _may_be_prop_used_before_init_receiver(c, e.object) {
			_check_property_used_before_init(c, file_id, e.id, e.property.span, e.object, effective_obj, prop_atom, e.property.name)
		}
		// TS2715: Abstract property in class cannot be accessed in the constructor or class field initializer.
		if c.diags != nil && (c.in_constructor_of_class != binder.SYMBOL_ID_NONE || c.in_class_field_init) &&
			_is_this_expr(e.object) && !is_super_obj {
			if prop, ok := get_property_of_type(c, effective_obj, prop_atom); ok &&
				(.Abstract in prop.flags) && (.Method not_in prop.flags) {
				emit_diag(c, file_id, e.property.span, diag.DIAG_T_ABSTRACT_IN_CONCRETE, "abstract_property_in_constructor", "concrete property", e.property.name)
			}
		}
		// TS2449: namespace-qualified class used before its declaration (e.g. `class D extends a.C` where `C` is declared later).
		if c.diags != nil && !_expr_is_declaration_file(c, file_id) {
			if rh := ct.store_header(&c.store, res_t); rh != nil && rh.kind == .Object && (.Is_Constructor_Type in rh.object_flags) && rh.symbol != binder.SYMBOL_ID_NONE {
				if csym := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, rh.symbol)); csym != nil && (.Class in csym.flags) {
					_check_class_member_tdz(c, file_id, e.id, e.property.span, e.property.name, csym)
				}
			}
		}
	}
	if became_opt && chain_short == nil && c.opts.strict_null_checks {
		res_t, _ = ct.make_union2(&c.store, res_t, ct.TYPE_UNDEFINED)
	} else if !became_opt && (chain_short == nil || !chain_short^) && res_t != ct.TYPE_ERROR && res_t != ct.TYPE_ANY {
		prev_t := res_t
		res_t = get_flow_type_of_member(c, file_id, e, res_t)
		if res_t == ct.TYPE_NEVER && prev_t != ct.TYPE_NEVER {
			res_t = ct.TYPE_SILENT_NEVER
		}
	}
	return res_t
}

@(private = "package", require_results)
_check_private_field :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	e: ^ast.Private_Field_Expr,
	in_chain: bool,
	chain_short: ^bool = nil,
) -> ct.Type_Id {
	if e == nil || e.field == nil {
		return ct.TYPE_ERROR
	}
	obj_t := _check_chain_child(c, file_id, e.object, chain_short) if in_chain else check_expr(c, file_id, e.object)
	is_opt := e.optional || (in_chain && chain_short == nil && _expr_is_optional_chain(e.object))
	effective_obj, became_opt := _unwrap_nullish_for_access(c, file_id, ast.expr_span(e.object), obj_t, is_opt)
	if became_opt && chain_short != nil {
		chain_short^ = true
	}

	b, _ := strings.builder_make(0, len(e.field.name) + 1, arena.allocator(&c.arena))
	strings.write_byte(&b, '#')
	strings.write_string(&b, e.field.name)
	priv_name := strings.to_string(b)
	prop_atom := intern_str(c, priv_name)

	if c.cur_class_sym == binder.SYMBOL_ID_NONE && !_node_has_any_enclosing_class(c, file_id, e.id) {
		emit_diag(c, file_id, e.field.span, diag.DIAG_S_PRIVATE_NOT_IN_CLASS, "private_ident_outside_class", "class body", priv_name)
		return ct.TYPE_ERROR
	}

	if effective_obj == ct.TYPE_ANY || effective_obj == ct.TYPE_ERROR {
		return effective_obj
	}

	res_t := _lookup_property_access(c, file_id, e.field.span, effective_obj, prop_atom, priv_name, true, e.id)
	if res_t != ct.TYPE_ERROR && _may_be_prop_used_before_init_receiver(c, e.object) {
		_check_property_used_before_init(c, file_id, e.id, e.field.span, e.object, effective_obj, prop_atom, priv_name)
	}
	if became_opt && chain_short == nil && c.opts.strict_null_checks {
		res_t, _ = ct.make_union2(&c.store, res_t, ct.TYPE_UNDEFINED)
	} else if !became_opt && (chain_short == nil || !chain_short^) && res_t != ct.TYPE_ERROR && res_t != ct.TYPE_ANY {
		prev_t := res_t
		res_t = get_flow_type_of_member(c, file_id, e, res_t)
		if res_t == ct.TYPE_NEVER && prev_t != ct.TYPE_NEVER {
			res_t = ct.TYPE_SILENT_NEVER
		}
	}
	return res_t
}

@(private = "package", require_results)
_check_computed_member :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	e: ^ast.Computed_Member_Expr,
	in_chain: bool,
	chain_short: ^bool = nil,
) -> ct.Type_Id {
	if e == nil {
		return ct.TYPE_ERROR
	}
	obj_t := _check_chain_child(c, file_id, e.object, chain_short) if in_chain else check_expr(c, file_id, e.object)
	idx_t: ct.Type_Id
	if tpl, is_tpl := ast.expr_without_parens(e.expression).(^ast.Template_Literal); is_tpl && tpl != nil {
		idx_t = _check_template_literal(c, file_id, tpl, ct.TYPE_NONE, true)
		if c.flow_state.eval_depth == 0 {
			_cache_node_type(c, file_id, ast.expr_id(e.expression), idx_t)
		}
	} else {
		idx_t = check_expr(c, file_id, e.expression)
	}
	is_opt := e.optional || (in_chain && chain_short == nil && _expr_is_optional_chain(e.object))
	if !is_opt && !c.opts.strict_null_checks && (obj_t == ct.TYPE_UNDEFINED || obj_t == ct.TYPE_NULL) &&
		_is_syntactic_null_or_undefined(c, file_id, e.object) {
		emit_diag(c, file_id, ast.expr_span(e.object), diag.DIAG_T_POSSIBLY_NULLISH, "possibly_nullish", "non-nullish", type_string(c, obj_t))
		return ct.TYPE_ERROR
	}

	effective_obj, became_opt := _unwrap_nullish_for_access(c, file_id, ast.expr_span(e.object), obj_t, is_opt)
	if became_opt && chain_short != nil {
		chain_short^ = true
	}
	if effective_obj == ct.TYPE_ANY || effective_obj == ct.TYPE_ERROR {
		return effective_obj
	}
	// TS2476: A `const enum` member can only be accessed using a string literal (even when index is `any`).
	if _is_const_enum_object_type(c, effective_obj) && !_is_string_literal_like_expr(e.expression) {
		emit_diag(c, file_id, ast.expr_span(e.expression), diag.DIAG_T_INVALID_INDEX, "const_enum_non_literal_index", type_string(c, effective_obj), type_string(c, idx_t))
		return ct.TYPE_ERROR
	}
	// In TypeScript (`tsgo`), `errorType` carries `TypeFlags.Any`, so indexing a concrete object
	// without an index signature by an error type (e.g. unresolved import value) still reports
	// TS7053 under `noImplicitAny` while arrays/tuples/index-signature objects succeed cleanly.
	if idx_t == ct.TYPE_ERROR {
		idx_t = ct.TYPE_ANY
	}

	res_t := _lookup_element_access(c, file_id, e.span, effective_obj, idx_t, e.expression, e.id)
	if became_opt && chain_short == nil && c.opts.strict_null_checks {
		res_t, _ = ct.make_union2(&c.store, res_t, ct.TYPE_UNDEFINED)
	} else if !became_opt && (chain_short == nil || !chain_short^) && res_t != ct.TYPE_ERROR && res_t != ct.TYPE_ANY {
		prev_t := res_t
		res_t = get_flow_type_of_member(c, file_id, e, res_t)
		if res_t == ct.TYPE_NEVER && prev_t != ct.TYPE_NEVER {
			res_t = ct.TYPE_SILENT_NEVER
		}
	}
	return res_t
}

@(private = "package", require_results)
_is_empty_non_nullish_object :: proc(c: ^Checker, id: ct.Type_Id) -> bool {
	if id == ct.TYPE_EMPTY_OBJECT {
		return true
	}
	h := ct.store_header(&c.store, id)
	if h == nil || h.kind != .Object || (.Anonymous not_in h.object_flags) {
		return false
	}
	if .Members_Resolving in h.object_flags {
		return false
	}
	if .Members_Resolved not_in h.object_flags {
		ensure_object_members_resolved(c, id)
	}
	obj := ct.store_object(&c.store, id)
	if obj == nil {
		return false
	}
	return len(ct.object_props(&c.store, obj)) == 0 &&
		len(ct.object_call_sigs(&c.store, obj)) == 0 &&
		len(ct.object_construct_sigs(&c.store, obj)) == 0 &&
		len(ct.object_index_infos(&c.store, obj)) == 0 &&
		len(ct.object_base_types(&c.store, obj)) == 0
}

@(private = "file", require_results)
_strip_nullish_and_void :: proc(c: ^Checker, id: ct.Type_Id, depth: int = 0) -> (ct.Type_Id, bool) {
	STRIP_MASK :: ct.TYPE_FLAGS_NULLABLE | ct.Type_Flags{.Void}
	if depth >= 8 {
		return id, false
	}
	h := ct.store_header(&c.store, id)
	if h == nil {
		return id, false
	}
	if (h.flags & STRIP_MASK) != {} {
		return ct.TYPE_NEVER, true
	}
	if h.kind == .Type_Parameter {
		con := get_base_constraint_type(c, id)
		if con == ct.TYPE_NONE || con == ct.TYPE_UNKNOWN {
			nn, _ := ct.make_intersection2(&c.store, id, ct.TYPE_EMPTY_OBJECT)
			return nn, true
		}
		if con != id {
			if stripped_con, ch := _strip_nullish_and_void(c, con, depth + 1); ch {
				if stripped_con == ct.TYPE_NEVER {
					return ct.TYPE_NEVER, true
				}
				nn, _ := ct.make_intersection2(&c.store, id, ct.TYPE_EMPTY_OBJECT)
				return nn, true
			}
		}
		return id, false
	}
	if h.kind == .Substitution {
		if sub := ct.store_substitution(&c.store, id); sub != nil && !sub.is_no_infer {
			if sub.constraint != ct.TYPE_NONE && sub.constraint != id {
				if stripped_con, ch := _strip_nullish_and_void(c, sub.constraint, depth + 1); ch {
					if stripped_con == ct.TYPE_NEVER {
						return ct.TYPE_NEVER, true
					}
					nn, _ := ct.make_substitution_type(&c.store, sub.base_type, stripped_con, false)
					return nn, true
				}
			}
		}
		return id, false
	}
	if h.kind == .Conditional {
		true_t := get_conditional_true_type(c, id)
		false_t := get_conditional_false_type(c, id)
		st, ch_t := _strip_nullish_and_void(c, true_t, depth + 1)
		sf, ch_f := _strip_nullish_and_void(c, false_t, depth + 1)
		if ch_t || ch_f {
			if st == ct.TYPE_NEVER && sf == ct.TYPE_NEVER {
				return ct.TYPE_NEVER, true
			}
			if st == ct.TYPE_NEVER {
				return sf, true
			}
			if sf == ct.TYPE_NEVER {
				return st, true
			}
			if st == sf {
				return st, true
			}
			u, _ := ct.make_union2(&c.store, st, sf)
			return u, true
		}
		return id, false
	}
	if h.kind == .Union {
		u := ct.store_union(&c.store, id)
		if u == nil || len(u.types) == 0 {
			return id, false
		}
		snap_stack: [16]ct.Type_Id = ---
		snap, snap_heap := _stack_or_heap_copy(u.types, snap_stack[:], c.heap_alloc)
		defer if snap_heap {
			delete(snap, c.heap_alloc)
		}
		rem_stack: [16]ct.Type_Id = ---
		rem_buf, rem_heap := _stack_or_heap_alloc(ct.Type_Id, rem_stack[:], len(snap), c.heap_alloc)
		defer if rem_heap {
			delete(rem_buf, c.heap_alloc)
		}
		any_changed := false
		rem_len := 0
		for m in snap {
			if (ct.store_flags(&c.store, m) & STRIP_MASK) != {} {
				any_changed = true
				continue
			}
			sm, ch := _strip_nullish_and_void(c, m, depth + 1)
			if ch {
				any_changed = true
				if sm == ct.TYPE_NEVER {
					continue
				}
				rem_buf[rem_len] = sm
				rem_len += 1
				continue
			}
			rem_buf[rem_len] = m
			rem_len += 1
		}
		if !any_changed {
			return id, false
		}
		if rem_len == 0 {
			return ct.TYPE_NEVER, true
		}
		if rem_len == 1 {
			return rem_buf[0], true
		}
		res, _ := ct.make_union(&c.store, rem_buf[:rem_len])
		return res, true
	}
	return id, false
}

@(private = "package", require_results)
_unwrap_nullish_for_access :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	span: sp.Span,
	obj_t: ct.Type_Id,
	is_optional: bool,
) -> (effective: ct.Type_Id, became_optional: bool) {
	if obj_t == ct.TYPE_ANY || obj_t == ct.TYPE_ERROR {
		return obj_t, is_optional
	}
	if obj_t == ct.TYPE_UNKNOWN {
		if !c.opts.strict_null_checks || is_optional {
			return ct.TYPE_EMPTY_OBJECT, is_optional
		}
		emit_diag(c, file_id, span, diag.DIAG_T_POSSIBLY_NULLISH, "object_is_unknown", "object", "unknown")
		return ct.TYPE_ERROR, is_optional
	}
	if is_optional {
		// Optional chaining (`?.`, `?.()`, `?.[k]`) strips `undefined | null | void`
		// (matching tsgo: `void` is runtime-undefined for optional calls/accesses).
		// When the LHS is provably non-nullish (`changed == false`), do NOT add `| undefined`!
		if stripped, changed := _strip_nullish_and_void(c, obj_t); changed {
			return stripped, true
		}
		return obj_t, false
	}
	if ct.is_nullable_type(&c.store, obj_t) {
		if c.opts.strict_null_checks {
			emit_diag(c, file_id, span, diag.DIAG_T_POSSIBLY_NULLISH, "possibly_nullish", "non-nullish", type_string(c, obj_t))
			nn, _ := ct.get_non_nullable_type(&c.store, obj_t)
			if nn == ct.TYPE_NEVER {
				return ct.TYPE_ERROR, false
			}
			return nn, false
		}
		// Under `strictNullChecks: false`, strip `null | undefined` constituents from unions
		// (e.g. `RegExpExecArray | null` -> `RegExpExecArray`) while preserving pure `null`/`undefined`.
		nn, _ := ct.get_non_nullable_type(&c.store, obj_t)
		if nn != ct.TYPE_NEVER {
			return nn, false
		}
	}
	return obj_t, false
}

@(private = "file", require_results)
_lookup_property_access :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	span: sp.Span,
	obj_t: ct.Type_Id,
	prop_atom: str.Atom,
	prop_str: string,
	is_private_syntax: bool,
	access_node: syntax.Node_Id = syntax.NODE_ID_NONE,
	is_super_obj: bool = false,
) -> ct.Type_Id {
	if is_super_obj {
		if super_prop, super_ok := _super_prop_with_derived_this(c, obj_t, prop_atom); super_ok {
			_check_member_accessibility(c, file_id, span, obj_t, super_prop, prop_str, access_node)
			if .Abstract in super_prop.flags {
				emit_diag(c, file_id, span, diag.DIAG_T_ABSTRACT_IN_CONCRETE, "abstract_member_super_access", "concrete member", prop_str)
			}
			_check_super_instance_field_access(c, file_id, span, obj_t, super_prop, prop_str)
			pt := super_prop.type_id
			if (.Optional in super_prop.flags) && c.opts.strict_null_checks {
				pt, _ = ct.make_union2(&c.store, pt, ct.TYPE_UNDEFINED)
			}
			return pt
		}
	}
	if prop, ok := get_property_of_type(c, obj_t, prop_atom); ok {
		_check_member_accessibility(c, file_id, span, obj_t, prop, prop_str, access_node)
		if is_super_obj && (.Abstract in prop.flags) {
			emit_diag(c, file_id, span, diag.DIAG_T_ABSTRACT_IN_CONCRETE, "abstract_member_super_access", "concrete member", prop_str)
		}
		if is_super_obj {
			_check_super_instance_field_access(c, file_id, span, obj_t, prop, prop_str)
		}
		if is_private_syntax && (.Set_Accessor in prop.flags) && (.Get_Accessor not_in prop.flags) {
			emit_diag(c, file_id, span, diag.DIAG_T_ACCESSIBILITY, "private_setter_no_getter", "readable private accessor", prop_str)
		}
		pt := prop.type_id
		if (.Optional in prop.flags) && c.opts.strict_null_checks {
			pt, _ = ct.make_union2(&c.store, pt, ct.TYPE_UNDEFINED)
		}
		return pt
	}

	// Fallback for deferred Indexed_Access (`N[A]` where `N extends { [K in A]: readonly Op[] }`),
	// Index (`keyof T` -> `string | number | symbol`),
	// narrowed Substitution (`T` narrowed from `ReadonlyArray<Op> | undefined` to `ReadonlyArray<Op>`),
	// NonNullable intersections (`T & {}`, `T["params"] & {}`),
	// and Conditional types whose base constraint resolves to a concrete object/array type.
	if obj_k := ct.store_kind(&c.store, obj_t); obj_k == .Indexed_Access || obj_k == .Index || obj_k == .Conditional || obj_k == .Substitution || obj_k == .Intersection {
		if resolved := _resolve_deferred_property_base(c, obj_t); resolved != ct.TYPE_NONE && resolved != obj_t {
			if obj_k == .Indexed_Access && (resolved == ct.TYPE_ANY || resolved == ct.TYPE_ERROR) {
				return resolved
			}
			if prop, ok := get_property_of_type(c, resolved, prop_atom); ok {
				_check_member_accessibility(c, file_id, span, resolved, prop, prop_str, access_node)
				pt := prop.type_id
				if (.Optional in prop.flags) && c.opts.strict_null_checks {
					pt, _ = ct.make_union2(&c.store, pt, ct.TYPE_UNDEFINED)
				}
				return pt
			}
			if !is_private_syntax {
				if val_t, has_idx := get_index_value_of_type(c, resolved, ct.TYPE_STRING); has_idx {
					if c.opts.no_property_access_from_index_signature {
						emit_diag(c, file_id, span, diag.DIAG_T_PROPERTY_NOT_EXIST, "index_signature_dot_access", "bracket access", prop_str)
					}
					if c.opts.no_unchecked_indexed_access && c.opts.strict_null_checks {
						val_t, _ = ct.make_union2(&c.store, val_t, ct.TYPE_UNDEFINED)
					}
					return val_t
				}
			}
		}
	}

	// Fallback for non-primitive `object` (`v.toString()`, etc.) -> global `Object` interface.
	if !is_private_syntax && obj_t == ct.TYPE_NON_PRIMITIVE_OBJECT {
		if obj_iface := _get_global_object_type(c); obj_iface != ct.TYPE_NONE && obj_iface != ct.TYPE_ERROR {
			if prop, ok := get_property_of_type(c, obj_iface, prop_atom); ok {
				pt := prop.type_id
				if (.Optional in prop.flags) && c.opts.strict_null_checks {
					pt, _ = ct.make_union2(&c.store, pt, ct.TYPE_UNDEFINED)
				}
				return pt
			}
		}
	}

	// Type parameter constrained to `error` (e.g. from an unresolved import): allow property access without cascading error.
	// Note: `<T extends any>` MUST still report TS2339 on missing properties (matches `tsgo`)!
	if ct.store_kind(&c.store, obj_t) == .Type_Parameter {
		if bc := get_base_constraint_type(c, obj_t); bc == ct.TYPE_ERROR {
			return bc
		}
	}

	// Fallback to string index signature.
	if !is_private_syntax {
		if val_t, has_idx := get_index_value_of_type(c, obj_t, ct.TYPE_STRING); has_idx {
			if c.opts.no_property_access_from_index_signature {
				emit_diag(c, file_id, span, diag.DIAG_T_PROPERTY_NOT_EXIST, "index_signature_dot_access", "bracket access", prop_str)
			}
			if c.opts.no_unchecked_indexed_access && c.opts.strict_null_checks {
				val_t, _ = ct.make_union2(&c.store, val_t, ct.TYPE_UNDEFINED)
			}
			return val_t
		}
	}

	emit_diag(
		c,
		file_id,
		span,
		diag.DIAG_T_PROPERTY_NOT_EXIST,
		"property_not_exist",
		type_string(c, obj_t),
		prop_str,
	)
	return ct.TYPE_ERROR
}

@(private = "package", require_results)
_resolve_deferred_property_base :: proc(c: ^Checker, obj_t: ct.Type_Id, depth: int = 0) -> ct.Type_Id {
	if depth >= 6 || obj_t == ct.TYPE_NONE {
		return ct.TYPE_NONE
	}
	#partial switch ct.store_kind(&c.store, obj_t) {
	case .Indexed_Access:
		if ia := ct.store_indexed_access(&c.store, obj_t); ia != nil {
			ia_obj := ia.object_type
			ia_idx := ia.index_type
			base_obj := get_base_constraint_type(c, ia_obj)
			if base_obj != ct.TYPE_NONE && base_obj != ia_obj {
				// First try indexing `base_obj` with the original `ia_idx` so mapped intersections
				// like `({ func: string } & { [K in A]: readonly Op[] })[A]` match `K in A` directly!
				if ct.store_kind(&c.store, base_obj) == .Intersection {
					if inter := ct.store_intersection(&c.store, base_obj); inter != nil && len(inter.types) > 0 {
						m_stack: [16]ct.Type_Id = ---
						m_copy, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
						defer if m_heap {
							delete(m_copy, c.heap_alloc)
						}
						r_stack: [16]ct.Type_Id = ---
						r_buf, r_heap := _stack_or_heap_alloc(ct.Type_Id, r_stack[:], len(m_copy), c.heap_alloc)
						defer if r_heap {
							delete(r_buf, c.heap_alloc)
						}
						r_len := 0
						for m in m_copy {
							ev := eval_indexed_access_type(c, m, ia_idx)
							if ev != ct.TYPE_NONE && ev != ct.TYPE_ERROR && ev != ct.TYPE_UNKNOWN &&
								ct.store_kind(&c.store, ev) != .Indexed_Access && r_len < len(r_buf) {
								r_buf[r_len] = ev
								r_len += 1
							}
						}
						if r_len == 1 {
							return r_buf[0]
						}
						if r_len > 1 {
							res, _ := ct.make_intersection(&c.store, r_buf[:r_len])
							return res
						}
					}
				}
				ev := eval_indexed_access_type(c, base_obj, ia_idx)
				if ev != ct.TYPE_NONE && ev != obj_t && ct.store_kind(&c.store, ev) != .Indexed_Access {
					return ev
				}
			}
		}
		if base_ia := get_indexed_access_base_constraint(c, obj_t); base_ia != ct.TYPE_NONE && base_ia != obj_t {
			return base_ia
		}
		base := get_base_constraint_type(c, obj_t)
		if base != ct.TYPE_NONE && base != obj_t {
			return base
		}
	case .Index:
		u, _ := ct.make_union(&c.store, []ct.Type_Id{ct.TYPE_STRING, ct.TYPE_NUMBER, ct.TYPE_ES_SYMBOL})
		return u
	case .Substitution:
		if sub := ct.store_substitution(&c.store, obj_t); sub != nil && !sub.is_no_infer {
			if sub.constraint != ct.TYPE_NONE && sub.constraint != ct.TYPE_UNKNOWN && sub.constraint != obj_t {
				return sub.constraint
			}
		}
	case .Conditional:
		ev := eval_conditional_type(c, obj_t)
		if ev != ct.TYPE_NONE && ev != obj_t {
			return ev
		}
		base := get_base_constraint_type(c, obj_t)
		if base != ct.TYPE_NONE && base != obj_t {
			return base
		}
	case .Intersection:
		if inter := ct.store_intersection(&c.store, obj_t); inter != nil && len(inter.types) >= 2 {
			has_empty_obj := false
			for m in inter.types {
				if _is_empty_non_nullish_object(c, m) {
					has_empty_obj = true
					break
				}
			}
			if has_empty_obj {
				m_stack: [16]ct.Type_Id = ---
				m_copy, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
				defer if m_heap {
					delete(m_copy, c.heap_alloc)
				}
				r_stack: [16]ct.Type_Id = ---
				r_buf, r_heap := _stack_or_heap_alloc(ct.Type_Id, r_stack[:], len(m_copy), c.heap_alloc)
				defer if r_heap {
					delete(r_buf, c.heap_alloc)
				}
				r_len := 0
				for m in m_copy {
					if _is_empty_non_nullish_object(c, m) {
						continue
					}
					base_m := _resolve_deferred_property_base(c, m, depth + 1)
					if base_m == ct.TYPE_NONE {
						base_m = get_base_constraint_type(c, m)
					}
					if base_m == ct.TYPE_NONE {
						base_m = m
					}
					nn_m, _ := ct.get_non_nullable_type(&c.store, base_m)
					if nn_m != ct.TYPE_NONE && nn_m != ct.TYPE_NEVER && r_len < len(r_buf) {
						r_buf[r_len] = nn_m
						r_len += 1
					}
				}
				if r_len == 1 {
					return r_buf[0]
				}
				if r_len > 1 {
					res, _ := ct.make_intersection(&c.store, r_buf[:r_len])
					return res
				}
			}
		}
	}
	return ct.TYPE_NONE
}

@(private = "file", require_results)
_is_empty_object_literal_type :: proc(c: ^Checker, id: ct.Type_Id) -> bool {
	h := ct.store_header(&c.store, id)
	if h == nil || h.kind != .Object || (.Object_Literal not_in h.object_flags) {
		return false
	}
	obj := ct.store_object(&c.store, id)
	if obj == nil {
		return false
	}
	return len(ct.object_props(&c.store, obj)) == 0 &&
		len(ct.object_call_sigs(&c.store, obj)) == 0 &&
		len(ct.object_construct_sigs(&c.store, obj)) == 0 &&
		len(ct.object_index_infos(&c.store, obj)) == 0
}

// Check if `idx_t` is provably excluded from a deferred mapped type `Omit<Obj, K>`
// (`{ [P in Exclude<keyof Obj, K>]: ... }`).
@(private = "file", require_results)
_is_key_excluded_from_mapped_type :: proc(c: ^Checker, obj_t, idx_t: ct.Type_Id) -> bool {
	if ct.store_kind(&c.store, obj_t) != .Mapped || idx_t == ct.TYPE_NEVER {
		return false
	}
	md := ct.store_mapped(&c.store, obj_t)
	if md == nil || md.name_type != ct.TYPE_NONE {
		return false
	}
	con := md.constraint_type
	if con == ct.TYPE_NONE || ct.store_kind(&c.store, con) != .Conditional {
		return false
	}
	cd := ct.store_conditional(&c.store, con)
	if cd == nil {
		return false
	}
	cd_copy := cd^
	true_t := get_conditional_true_type(c, con)
	false_t := get_conditional_false_type(c, con)
	if true_t != ct.TYPE_NEVER {
		return false
	}
	chk_t := instantiate_type(c, cd_copy.check_type, cd_copy.mapper) if cd_copy.mapper != ct.MAPPER_ID_NONE else cd_copy.check_type
	if false_t != chk_t {
		return false
	}
	ext_t := instantiate_type(c, cd_copy.extends_type, cd_copy.mapper) if cd_copy.mapper != ct.MAPPER_ID_NONE else cd_copy.extends_type
	if ext_t == ct.TYPE_NONE || ext_t == ct.TYPE_ANY || ext_t == ct.TYPE_UNKNOWN || ext_t == ct.TYPE_NEVER {
		return false
	}
	if is_type_assignable_to(c, idx_t, con) {
		return false
	}
	return is_type_assignable_to(c, idx_t, ext_t) || is_type_assignable_to(c, ext_t, idx_t)
}

@(private = "file", require_results)
_lookup_element_access :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	span: sp.Span,
	obj_t, idx_t: ct.Type_Id,
	idx_expr: ast.Expr = nil,
	access_node: syntax.Node_Id = syntax.NODE_ID_NONE,
) -> ct.Type_Id {
	res, _ := _lookup_element_access_inner(c, file_id, span, obj_t, idx_t, idx_expr, access_node, true)
	return res
}

@(private = "file", require_results)
_lookup_element_access_inner :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	span: sp.Span,
	obj_t, idx_t_in: ct.Type_Id,
	idx_expr: ast.Expr,
	access_node: syntax.Node_Id,
	report_errors: bool,
) -> (ct.Type_Id, bool) {
	if obj_t == ct.TYPE_ANY || obj_t == ct.TYPE_ERROR || obj_t == ct.TYPE_NEVER || obj_t == ct.TYPE_SILENT_NEVER {
		return obj_t, true
	}
	idx_t := idx_t_in
	if idx_t == ct.TYPE_ERROR {
		idx_t = ct.TYPE_ANY
	}
	// Indexing any type by `never` cleanly yields `never` without emitting `invalid_index_access`.
	if idx_t == ct.TYPE_NEVER || idx_t == ct.TYPE_SILENT_NEVER {
		return ct.TYPE_NEVER, true
	}
	// TS2538: `undefined` and `null` cannot be used as index types (even under `strictNullChecks: false`).
	if idx_t == ct.TYPE_UNDEFINED || idx_t == ct.TYPE_NULL {
		if report_errors {
			emit_diag(c, file_id, span, diag.DIAG_T_INVALID_INDEX, "invalid_index_access", type_string(c, obj_t), type_string(c, idx_t))
		}
		return ct.TYPE_ERROR, false
	}

	// 0. Union object (`middleware[i]` where `middleware: A[] | B[]`, `([A] | [A, B])[1]`, or
	// `headers: Record<'Content-Type', Mime> | Record<string, string | string[]>`):
	// distribute element access across every union constituent. For non-negative integer literal
	// indexing over a union of tuples/arrays (`([A] | [A, B])[1]`), out-of-bounds tuple
	// constituents yield `undefined` cleanly as long as at least one constituent matches (`tsgo`).
	if ct.store_kind(&c.store, obj_t) == .Union {
		u := ct.store_union(&c.store, obj_t)
		if u != nil && len(u.types) > 0 {
			is_nonneg_int_idx := false
			if lit := ct.store_literal(&c.store, idx_t); lit != nil && lit.kind == .Number {
				iv := int(lit.num_val)
				if iv >= 0 && f64(iv) == lit.num_val {
					is_nonneg_int_idx = true
				}
			}
			u_stack: [16]ct.Type_Id = ---
			u_copy, u_heap := _stack_or_heap_copy(u.types, u_stack[:], c.heap_alloc)
			defer if u_heap {
				delete(u_copy, c.heap_alloc)
			}
			parts_stack: [16]ct.Type_Id = ---
			parts, parts_heap := _stack_or_heap_alloc(ct.Type_Id, parts_stack[:], len(u_copy), c.heap_alloc)
			defer if parts_heap {
				delete(parts, c.heap_alloc)
			}
			all_ok := true
			any_matched := false
			for m, i in u_copy {
				part, ok := _lookup_element_access_inner(c, file_id, span, m, idx_t, idx_expr, access_node, false)
				if ok {
					parts[i] = part
					any_matched = true
				} else if is_nonneg_int_idx && ct.store_kind(&c.store, m) == .Tuple {
					parts[i] = ct.TYPE_UNDEFINED if c.opts.strict_null_checks else ct.TYPE_NEVER
				} else if _is_empty_object_literal_type(c, m) {
					parts[i] = ct.TYPE_UNDEFINED if c.opts.strict_null_checks else ct.TYPE_NEVER
				} else {
					all_ok = false
					break
				}
			}
			if all_ok && any_matched {
				res, _ := ct.make_union(&c.store, parts)
				return res, true
			}
			// If `keyof obj_t` is `any` (e.g. `ArrayLike<T> | Record<any, any>` via mapped `Record<any, any>`)
			// or `idx_t` is an instantiable key assignable to `keyof obj_t`, allow the union index access.
			obj_keys := eval_keyof_type(c, obj_t)
			if (obj_keys == ct.TYPE_ANY && _is_valid_index_key_type(c, idx_t)) ||
				((ct.store_flags(&c.store, idx_t) & ct.TYPE_FLAGS_INSTANTIABLE) != {} && _index_assignable_to_keyof(c, idx_t, obj_keys)) {
				ia_res := get_indexed_access_type(c, obj_t, idx_t)
				if ia_res != ct.TYPE_NONE && ia_res != ct.TYPE_ERROR {
					return ia_res, true
				}
				return ct.TYPE_ANY, true
			}
			if !c.opts.no_implicit_any && _is_valid_index_key_type(c, idx_t) {
				return ct.TYPE_ANY, true
			}
			if report_errors {
				emit_diag(c, file_id, span, diag.DIAG_T_INVALID_INDEX, "invalid_index_access", type_string(c, obj_t), type_string(c, idx_t))
			}
			return ct.TYPE_ERROR, false
		}
	}

	// 1. Literal string/number index -> exact property or tuple element lookup!
	if lit_ptr := ct.store_literal(&c.store, idx_t); lit_ptr != nil {
		lit := lit_ptr^
		if lit.kind == .Number && ct.store_kind(&c.store, obj_t) == .Tuple {
			tup := ct.store_tuple(&c.store, obj_t)
			idx := int(lit.num_val)
			if tup != nil && idx >= 0 && f64(idx) == lit.num_val {
				// Generic variadic tuple spread `[...T][0]` resolves to `T[number]` (without adding
				// `| undefined` under `noUncheckedIndexedAccess`, matching `tsgo`).
				if var_el, var_ok := _tuple_generic_variadic_elem_at(c, obj_t, idx); var_ok {
					return var_el, true
				}
				if el, is_opt, ok := _tuple_elem_type_at_variadic(c, obj_t, idx); ok {
					if is_opt && c.opts.no_unchecked_indexed_access && c.opts.strict_null_checks {
						el, _ = ct.make_union2(&c.store, el, ct.TYPE_UNDEFINED)
					}
					return el, true
				}
				if report_errors {
					emit_diag(c, file_id, span, diag.DIAG_T_INVALID_INDEX, "tuple_index_out_of_bounds", type_string(c, obj_t), lit.raw_text)
				}
				return ct.TYPE_UNDEFINED, false
			}
		}
		prop_atom := lit.str_atom if lit.kind == .String else intern_str(c, lit.raw_text)
		if prop, ok := get_property_of_type(c, obj_t, prop_atom); ok {
			pt := prop.type_id
			if (.Optional in prop.flags) && c.opts.strict_null_checks {
				pt, _ = ct.make_union2(&c.store, pt, ct.TYPE_UNDEFINED)
			}
			return pt, true
		}
		// TS2339: Accessing a non-existent member on a `const enum` via string/number literal
		// always errors even when `noImplicitAny` is disabled.
		if _is_const_enum_object_type(c, obj_t) {
			if report_errors {
				emit_diag(c, file_id, span, diag.DIAG_T_PROPERTY_NOT_EXIST, "property_not_exist", type_string(c, obj_t), lit.raw_text)
			}
			return ct.TYPE_ERROR, false
		}
	}

	// 1b. Unique symbol index (`obj[TAG]` where `const TAG: unique symbol = Symbol()`).
	if ct.store_kind(&c.store, idx_t) == .Unique_Symbol {
		sym_atom := _unique_symbol_prop_atom(c, file_id, idx_t, idx_expr)
		if sym_atom != str.ATOM_NONE {
			if prop, ok := get_property_of_type(c, obj_t, sym_atom); ok {
				if report_errors {
					_check_member_accessibility(c, file_id, span, obj_t, prop, atom_str(c, sym_atom), access_node)
				}
				pt := prop.type_id
				if (.Optional in prop.flags) && c.opts.strict_null_checks {
					pt, _ = ct.make_union2(&c.store, pt, ct.TYPE_UNDEFINED)
				}
				return pt, true
			}
		}
	}

	// 2. Tuple indexed by `number` or `any`.
	if ct.store_kind(&c.store, obj_t) == .Tuple &&
		(idx_t == ct.TYPE_ANY || (ct.store_flags(&c.store, idx_t) & ct.TYPE_FLAGS_NUMBER_LIKE) != {}) {
		el := _tuple_apparent_element_type(c, obj_t)
		if c.opts.no_unchecked_indexed_access && c.opts.strict_null_checks {
			el, _ = ct.make_union2(&c.store, el, ct.TYPE_UNDEFINED)
		}
		return el, true
	}

	// 3. Array / ReadonlyArray indexed by `number` or `any`.
	if arr_el, _, is_arr := get_array_element_type(c, obj_t); is_arr &&
		(idx_t == ct.TYPE_ANY || (ct.store_flags(&c.store, idx_t) & ct.TYPE_FLAGS_NUMBER_LIKE) != {}) {
		res := arr_el
		if c.opts.no_unchecked_indexed_access && c.opts.strict_null_checks {
			res, _ = ct.make_union2(&c.store, res, ct.TYPE_UNDEFINED)
		}
		return res, true
	}

	// 4. Union of literal keys (`obj[k]` where `k: "a" | "b"`).
	if ct.store_kind(&c.store, idx_t) == .Union {
		u := ct.store_union(&c.store, idx_t)
		if u != nil && len(u.types) > 0 {
			u_stack: [16]ct.Type_Id = ---
			u_copy, u_heap := _stack_or_heap_copy(u.types, u_stack[:], c.heap_alloc)
			defer if u_heap {
				delete(u_copy, c.heap_alloc)
			}
			parts_stack: [16]ct.Type_Id = ---
			parts, parts_heap := _stack_or_heap_alloc(ct.Type_Id, parts_stack[:], len(u_copy), c.heap_alloc)
			defer if parts_heap {
				delete(parts, c.heap_alloc)
			}
			all_ok := true
			for m, i in u_copy {
				part, ok := _lookup_element_access_inner(c, file_id, span, obj_t, m, nil, access_node, false)
				if !ok {
					all_ok = false
					break
				}
				parts[i] = part
			}
			if all_ok {
				res, _ := ct.make_union(&c.store, parts)
				return res, true
			}
			if !c.opts.no_implicit_any && _is_valid_index_key_type(c, idx_t) {
				return ct.TYPE_ANY, true
			}
			if report_errors {
				emit_diag(c, file_id, span, diag.DIAG_T_INVALID_INDEX, "invalid_index_access", type_string(c, obj_t), type_string(c, idx_t))
			}
			return ct.TYPE_ERROR, false
		}
	}

	// 5. Index signature lookup (`[k: string]: V`, `[i: number]: V`).
	// When `obj_t` is an uninstantiated generic Type_Parameter (e.g. `keys: T` where
	// `T extends readonly string[]`), preserve the generic indexed access `T[0]` instead
	// of collapsing early to `string` so it remains assignable to `T[number]`!
	if val_t, has_idx := get_index_value_of_type(c, obj_t, idx_t); has_idx {
		res := val_t
		if ct.store_kind(&c.store, obj_t) == .Type_Parameter {
			reg_idx := ct.get_regular_type(&c.store, idx_t)
			res = get_indexed_access_type(c, obj_t, reg_idx)
		}
		if c.opts.no_unchecked_indexed_access && c.opts.strict_null_checks {
			res, _ = ct.make_union2(&c.store, res, ct.TYPE_UNDEFINED)
		}
		return res, true
	}

	// 5a. Constrained Type_Parameter / Substitution / instantiable Intersection indexed by `number`
	// or key valid on its base constraint (e.g. `T extends [ZodTypeAny, ...] | []` or `(TType & {})[idx]`
	// after `v is NonNullable<TType>` -> `T[number]` / `(TType & {})[number]`!).
	if obj_k := ct.store_kind(&c.store, obj_t); obj_k == .Type_Parameter || obj_k == .Substitution ||
		(obj_k == .Intersection && _is_instantiable_type(c, obj_t)) {
		if base := get_base_constraint_type(c, obj_t); base != ct.TYPE_NONE && base != obj_t && base != ct.TYPE_UNKNOWN {
			if base_el, ok := _lookup_element_access_inner(c, file_id, span, base, idx_t, idx_expr, access_node, false); ok {
				reg_idx := ct.get_regular_type(&c.store, idx_t)
				res := get_indexed_access_type(c, obj_t, reg_idx)
				if obj_k == .Intersection && ct.store_kind(&c.store, res) == .Indexed_Access {
					if ia_base := get_indexed_access_base_constraint(c, res); ia_base == res || ct.store_kind(&c.store, ia_base) == .Indexed_Access {
						res = base_el
					}
				}
				if c.opts.no_unchecked_indexed_access && c.opts.strict_null_checks {
					res, _ = ct.make_union2(&c.store, res, ct.TYPE_UNDEFINED)
				}
				return res, true
			}
		}
	}

	// 5a-2. Concrete Intersection containing a Tuple / Array / indexable constituent
	// (e.g. `[string, ...number[]] & {}` from reducing `(TType & {})`'s base constraint, or `string[] & { tag: 1 }`).
	if ct.store_kind(&c.store, obj_t) == .Intersection {
		if inter := ct.store_intersection(&c.store, obj_t); inter != nil && len(inter.types) > 0 {
			m_stack: [16]ct.Type_Id = ---
			m_copy, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
			defer if m_heap {
				delete(m_copy, c.heap_alloc)
			}
			parts_stack: [16]ct.Type_Id = ---
			parts, parts_heap := _stack_or_heap_alloc(ct.Type_Id, parts_stack[:], len(m_copy), c.heap_alloc)
			defer if parts_heap {
				delete(parts, c.heap_alloc)
			}
			pn := 0
			for m in m_copy {
				if part, ok := _lookup_element_access_inner(c, file_id, span, m, idx_t, idx_expr, access_node, false); ok && pn < len(parts) {
					parts[pn] = part
					pn += 1
				}
			}
			if pn == 1 {
				return parts[0], true
			}
			if pn > 1 {
				res, _ := ct.make_intersection(&c.store, parts[:pn])
				return res, true
			}
		}
	}

	// 5b. Branded primitive intersection key (`obj[k]` where `k: number & { __brand: true }`
	// or `k: "lazy" & { __brand: "lazy" }` or `k: symbol & { __brand: true }`): unwrap to the
	// primitive/literal/unique-symbol key constituent and retry lookup cleanly.
	// Do NOT unwrap instantiable key intersections like `Extract<keyof T, string>` (`keyof T & string`)!
	if ct.store_kind(&c.store, idx_t) == .Intersection && !_intersection_has_instantiable_key(c, idx_t) {
		if key_prim := _unwrap_branded_index_key(c, idx_t); key_prim != ct.TYPE_NONE && key_prim != idx_t {
			return _lookup_element_access_inner(c, file_id, span, obj_t, key_prim, idx_expr, access_node, report_errors)
		}
	}

	// 6. Generic `obj[k]` where `k: keyof T`, `keyof T & string`, or type param constrained to `keyof T`.
	if (ct.store_flags(&c.store, idx_t) & ct.TYPE_FLAGS_INSTANTIABLE) != {} ||
		(ct.store_kind(&c.store, idx_t) == .Intersection && _intersection_has_instantiable_key(c, idx_t)) {
		if _is_key_excluded_from_mapped_type(c, obj_t, idx_t) {
			if !c.opts.no_implicit_any && _is_valid_index_key_type(c, idx_t) {
				return ct.TYPE_ANY, true
			}
			if report_errors {
				emit_diag(c, file_id, span, diag.DIAG_T_INVALID_INDEX, "invalid_index_access", type_string(c, obj_t), type_string(c, idx_t))
			}
			return ct.TYPE_ERROR, false
		}
		ia_res := get_indexed_access_type(c, obj_t, idx_t)
		if ct.store_kind(&c.store, ia_res) == .Indexed_Access {
			if !_check_indexed_access_index_type(c, ia_res) {
				if report_errors {
					emit_diag(c, file_id, span, diag.DIAG_T_INVALID_INDEX, "invalid_index_access", type_string(c, obj_t), type_string(c, idx_t))
				}
				return ct.TYPE_ERROR, false
			}
		}
		return ia_res, true
	}

	// 6b. Fresh object literal indexed by non-literal `string` or `number` (`({ _: '/', '-': '+' })[m]`):
	// matches `tsgo` (`checker.go:27255-27266`) — yields union of property values `| undefined`!
	// Never apply to specific literal keys like `'z'` (which must report TS2339!).
	if obj_h := ct.store_header(&c.store, obj_t); obj_h != nil && obj_h.kind == .Object &&
		(.Fresh_Literal in obj_h.object_flags) && (.Object_Literal in obj_h.object_flags) &&
		(idx_t == ct.TYPE_STRING || idx_t == ct.TYPE_NUMBER) {
		idx_f := ct.store_flags(&c.store, idx_t)
		if (idx_f & (ct.TYPE_FLAGS_STRING_LIKE | ct.TYPE_FLAGS_NUMBER_LIKE)) != {} {
			if obj := ct.store_object(&c.store, obj_t); obj != nil {
				props := ct.object_props(&c.store, obj)
				if len(props) > 0 {
					vals_stack: [16]ct.Type_Id = ---
					needed := len(props) + 1
					vals, v_heap := _stack_or_heap_alloc(ct.Type_Id, vals_stack[:], needed, c.heap_alloc)
					if len(vals) != needed {
						if v_heap {
							delete(vals, c.heap_alloc)
						}
						c.oom = true
						return ct.TYPE_ERROR, false
					}
					defer if v_heap {
						delete(vals, c.heap_alloc)
					}
					vn := 0
					for p in props {
						if (idx_f & ct.TYPE_FLAGS_NUMBER_LIKE) != {} && !_expr_is_numeric_prop_name(atom_str(c, p.name)) {
							continue
						}
						vals[vn] = ct.get_regular_type(&c.store, p.type_id)
						vn += 1
					}
					if vn > 0 {
						if c.opts.strict_null_checks {
							vals[vn] = ct.TYPE_UNDEFINED
							vn += 1
						}
						res, _ := ct.make_union(&c.store, vals[:vn])
						return res, true
					}
				}
			}
		}
	}

	// RC2: TS7053 (element implicitly has 'any' type for a valid string|number|symbol index key)
	// is ONLY emitted when `noImplicitAny` is enabled. Non-indexable key types (TS2538, e.g.
	// `boolean`, `object`, `{}`) always error regardless of `noImplicitAny`.
	if !c.opts.no_implicit_any && _is_valid_index_key_type(c, idx_t) {
		return ct.TYPE_ANY, true
	}

	if report_errors {
		emit_diag(c, file_id, span, diag.DIAG_T_INVALID_INDEX, "invalid_index_access", type_string(c, obj_t), type_string(c, idx_t))
	}
	return ct.TYPE_ERROR, false
}

@(private = "file", require_results)
_is_const_enum_object_type :: proc(c: ^Checker, t: ct.Type_Id) -> bool {
	h := ct.store_header(&c.store, t)
	if h == nil || h.kind != .Object || h.symbol == binder.SYMBOL_ID_NONE {
		return false
	}
	sym := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, h.symbol))
	return sym != nil && (.Const_Enum in sym.flags)
}

@(private = "file", require_results)
_is_string_literal_like_expr :: proc(e: ast.Expr) -> bool {
	if e == nil {
		return false
	}
	inner := ast.expr_without_parens(e)
	#partial switch n in inner {
	case ^ast.String_Literal:
		return n != nil
	case ^ast.Template_Literal:
		return n != nil && len(n.expressions) == 0
	}
	return false
}

@(private = "file", require_results)
_is_applicable_number_index :: proc(c: ^Checker, t: ct.Type_Id) -> bool {
	if is_type_assignable_to(c, t, ct.TYPE_NUMBER) {
		return true
	}
	if ct.store_kind(&c.store, t) == .Template_Literal {
		if tl := ct.store_template_literal(&c.store, t); tl != nil && len(tl.types) == 1 && len(tl.texts) == 2 &&
			tl.texts[0] == "" && tl.texts[1] == "" && tl.types[0] == ct.TYPE_NUMBER {
			return true
		}
	}
	if lit := ct.store_literal(&c.store, t); lit != nil && lit.kind == .String {
		return _expr_is_numeric_prop_name(atom_str(c, lit.str_atom))
	}
	return false
}

@(private = "file", require_results)
_tuple_generic_variadic_elem_at :: proc(c: ^Checker, tuple_id: ct.Type_Id, idx: int) -> (ct.Type_Id, bool) {
	tup := ct.store_tuple(&c.store, tuple_id)
	if tup == nil || idx < 0 {
		return ct.TYPE_NONE, false
	}
	n := len(tup.elem_types)
	for i in 0 ..< n {
		tup_now := ct.store_tuple(&c.store, tuple_id)
		ef := tup_now.elem_flags[i]
		if .Rest in ef {
			return ct.TYPE_NONE, false
		}
		if .Variadic in ef {
			if !_is_instantiable_type(c, tup_now.elem_types[i]) {
				return ct.TYPE_NONE, false
			}
			parts_stack: [8]ct.Type_Id = ---
			parts, parts_heap := _stack_or_heap_alloc(ct.Type_Id, parts_stack[:], n - i, c.heap_alloc)
			defer if parts_heap {
				delete(parts, c.heap_alloc)
			}
			if len(parts) != n - i {
				return ct.TYPE_NONE, false
			}
			for j in i ..< n {
				t_cur := ct.store_tuple(&c.store, tuple_id)
				ej := t_cur.elem_types[j]
				fj := t_cur.elem_flags[j]
				if .Variadic in fj {
					if _is_instantiable_type(c, ej) {
						ej = eval_indexed_access_type(c, ej, ct.TYPE_NUMBER)
					} else if arr_el, _, is_arr := get_array_element_type(c, ej); is_arr {
						ej = arr_el
					} else if ct.store_kind(&c.store, ej) == .Tuple {
						ej = _tuple_element_union(c, ej)
					}
				} else if (.Optional in fj) && c.opts.strict_null_checks {
					ej, _ = ct.make_union2(&c.store, ej, ct.TYPE_UNDEFINED)
				}
				parts[j - i] = ej
			}
			u, _ := ct.make_union(&c.store, parts)
			return u, true
		}
		if i == idx {
			return ct.TYPE_NONE, false
		}
	}
	return ct.TYPE_NONE, false
}

@(private = "file", require_results)
_index_assignable_to_keyof :: proc(c: ^Checker, idx_t, obj_keyof: ct.Type_Id, depth: int = 0) -> bool {
	if depth >= 4 {
		return is_type_assignable_to(c, idx_t, obj_keyof)
	}
	// A type parameter constrained to `any`/`error`/`unknown` (not `never`) cannot index `{}` (`keyof {} == never`)
	// or a generic target whose base constraint has `keyof == never` (e.g. `T[number]` where `T extends readonly unknown[]`).
	is_empty_keyof := obj_keyof == ct.TYPE_NEVER || obj_keyof == ct.TYPE_SILENT_NEVER
	if !is_empty_keyof && ct.store_kind(&c.store, obj_keyof) == .Index {
		if idx_d := ct.store_index_type(&c.store, obj_keyof); idx_d != nil {
			t_base := get_base_constraint_type(c, idx_d.target)
			if t_base == ct.TYPE_UNKNOWN || t_base == ct.TYPE_EMPTY_OBJECT ||
				(t_base != ct.TYPE_NONE && t_base != idx_d.target && eval_keyof_type(c, t_base) == ct.TYPE_NEVER) {
				is_empty_keyof = true
			}
		}
	}
	if is_empty_keyof {
		ik := ct.store_kind(&c.store, idx_t)
		if ik == .Type_Parameter || ik == .Substitution {
			con := get_base_constraint_type(c, idx_t)
			if con == ct.TYPE_NONE || con == ct.TYPE_ANY || con == ct.TYPE_ERROR || con == ct.TYPE_UNKNOWN ||
				((obj_keyof == ct.TYPE_NEVER || obj_keyof == ct.TYPE_SILENT_NEVER) && con != ct.TYPE_NEVER && con != ct.TYPE_SILENT_NEVER) {
				return false
			}
		}
	}
	// A distributive conditional wrapping contravariant `keyof ...` over a union-constrained type parameter
	// (e.g. `Value extends LocaleUnitValue ? keyof LocalizeValues<Value> : number`) distributes `keyof`
	// into a union of branch keys rather than an intersection; validate its distributive base constraint
	// instead of letting non-distributive conditional simplification collapse it to `keyof LocalizeValues<Value>`.
	if ct.store_kind(&c.store, idx_t) == .Conditional {
		if cd := ct.store_conditional(&c.store, idx_t); cd != nil && cd.is_distributive {
			inst_check := instantiate_type(c, cd.check_type, cd.mapper)
			if ck := ct.store_kind(&c.store, inst_check); ck == .Type_Parameter || ck == .Substitution {
				if check_con := get_base_constraint_type(c, inst_check); check_con != ct.TYPE_NONE && ct.store_kind(&c.store, check_con) == .Union {
					if true_t := get_conditional_true_type(c, idx_t); ct.store_kind(&c.store, true_t) == .Index {
						if dist_con := get_conditional_base_constraint(c, idx_t); dist_con != ct.TYPE_NONE && dist_con != idx_t && dist_con != ct.TYPE_UNKNOWN {
							return _index_assignable_to_keyof(c, dist_con, obj_keyof, depth + 1)
						}
					}
				}
			}
		}
	}
	return is_type_assignable_to(c, idx_t, obj_keyof)
}

// Mirrors `tsgo` `checkIndexedAccessIndexType` (`checker.go:8310-8345`):
// validate that a deferred `obj_t[idx_t]` has `idx_t` assignable to `keyof obj_t`
// (or applicable to an explicit numeric index signature).
@(private = "file", require_results)
_check_indexed_access_index_type :: proc(c: ^Checker, ia_type: ct.Type_Id) -> bool {
	ia := ct.store_indexed_access(&c.store, ia_type)
	if ia == nil {
		return true
	}
	obj_t := ia.object_type
	idx_t := ia.index_type

	obj_keyof := ct.TYPE_NONE
	if ct.store_kind(&c.store, obj_t) == .Mapped {
		if md := ct.store_mapped(&c.store, obj_t); md != nil && md.name_type != ct.TYPE_NONE {
			data := md^
			con := data.constraint_type
			if con != ct.TYPE_NONE {
				key_m: ct.Mapper_Id
				if data.mapper != ct.MAPPER_ID_NONE {
					key_m, _ = ct.make_shadow_simple_mapper(&c.store, data.type_param, con)
					key_m, _ = ct.merge_mappers(&c.store, key_m, data.mapper)
				} else {
					key_m, _ = ct.make_simple_mapper(&c.store, data.type_param, con)
				}
				obj_keyof = instantiate_type(c, data.name_type, key_m)
			}
		}
	}
	if obj_keyof == ct.TYPE_NONE {
		obj_keyof = eval_keyof_type(c, obj_t)
	}

	num_idx_checked := false
	has_explicit_num_idx := false

	if ct.store_kind(&c.store, idx_t) == .Union {
		if u := ct.store_union(&c.store, idx_t); u != nil && len(u.types) > 0 {
			m_stack: [16]ct.Type_Id = ---
			members, m_heap := _stack_or_heap_copy(u.types, m_stack[:], c.heap_alloc)
			defer if m_heap {
				delete(members, c.heap_alloc)
			}
			if len(members) != len(u.types) {
				return true
			}
			for m in members {
				if !_index_assignable_to_keyof(c, m, obj_keyof) {
					if !num_idx_checked {
						_, has_explicit_num_idx = get_index_value_of_type(c, obj_t, ct.TYPE_NUMBER, allow_string_fallback = false)
						num_idx_checked = true
					}
					if !(has_explicit_num_idx && _is_applicable_number_index(c, m)) {
						return false
					}
				}
			}
			return true
		}
	}
	if _index_assignable_to_keyof(c, idx_t, obj_keyof) {
		return true
	}
	_, has_explicit_num_idx = get_index_value_of_type(c, obj_t, ct.TYPE_NUMBER, allow_string_fallback = false)
	return has_explicit_num_idx && _is_applicable_number_index(c, idx_t)
}

@(private = "file", require_results)
_intersection_has_instantiable_key :: proc(c: ^Checker, id: ct.Type_Id) -> bool {
	if inter := ct.store_intersection(&c.store, id); inter != nil {
		for m in inter.types {
			if (ct.store_flags(&c.store, m) & ct.TYPE_FLAGS_INSTANTIABLE) != {} {
				return true
			}
		}
	}
	return false
}

@(private = "file")
_check_member_accessibility :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	span: sp.Span,
	obj_t: ct.Type_Id,
	prop: ct.Prop_Info,
	prop_str: string,
	access_node: syntax.Node_Id = syntax.NODE_ID_NONE,
	is_read: bool = true,
	is_write: bool = false,
) {
	if (.Private not_in prop.flags) && (.Protected not_in prop.flags) {
		return
	}
	// Asymmetric getter/setter accessibility (TS 4.3+): when a property has both getter and setter,
	// determine effective visibility from the specific accessor(s) actually invoked (independent of
	// declaration order!).
	eff_flags := prop.flags
	if (.Get_Accessor in prop.flags) && (.Set_Accessor in prop.flags) && prop.symbol != binder.SYMBOL_ID_NONE {
		if ps := binder.get_symbol(c.pb, prop.symbol); ps != nil {
			get_vis: ast.Ts_Accessibility = .None
			set_vis: ast.Ts_Accessibility = .None
			has_get := false
			has_set := false
			dit := binder.symbol_decl_iter(c.pb, ps)
			for dref in binder.symbol_decl_next(&dit) {
				if df := binder.get_file(c.pb, dref.file); df != nil && int(dref.node) < len(df.nodes) {
					if md, is_md := df.nodes[dref.node].(^ast.Method_Definition); is_md && md != nil {
						if md.kind == .Get {
							get_vis = md.accessibility
							has_get = true
						} else if md.kind == .Set {
							set_vis = md.accessibility
							has_set = true
						}
					}
				}
			}
			if has_get && has_set {
				eff_flags -= {.Private, .Protected}
				if is_read {
					if get_vis == .Private {
						eff_flags += {.Private}
					} else if get_vis == .Protected {
						eff_flags += {.Protected}
					}
				}
				if is_write {
					if set_vis == .Private {
						eff_flags += {.Private}
					} else if set_vis == .Protected && (.Private not_in eff_flags) {
						eff_flags += {.Protected}
					}
				}
				if (.Private not_in eff_flags) && (.Protected not_in eff_flags) {
					return
				}
			}
		}
	}
	decl_class := binder.SYMBOL_ID_NONE
	if prop.symbol != binder.SYMBOL_ID_NONE {
		if ps := binder.get_symbol(c.pb, prop.symbol); ps != nil {
			decl_class = binder.get_canonical_symbol(c.pb, ps.parent)
		}
	}
	if decl_class == binder.SYMBOL_ID_NONE {
		if h := ct.store_header(&c.store, obj_t); h != nil && h.symbol != binder.SYMBOL_ID_NONE {
			decl_class = binder.get_canonical_symbol(c.pb, h.symbol)
		}
	}
	if decl_class == binder.SYMBOL_ID_NONE {
		return
	}

	if .Private in eff_flags {
		// ES `#private` identifiers are lexically scoped to the innermost enclosing class declaring `#name` (TS18014).
		if len(prop_str) > 1 && prop_str[0] == '#' && access_node != syntax.NODE_ID_NONE {
			lex_cls := _innermost_enclosing_class_declaring_private(c, file_id, access_node, prop_str[1:])
			if lex_cls != binder.SYMBOL_ID_NONE {
				if lex_cls == decl_class {
					return
				}
				emit_diag(c, file_id, span, diag.DIAG_T_ACCESSIBILITY, "private_member_access", "accessible member", prop_str)
				return
			}
		}
		if access_node != syntax.NODE_ID_NONE {
			if _node_has_enclosing_class(c, file_id, access_node, decl_class, false) {
				return
			}
		} else if c.cur_class_sym != binder.SYMBOL_ID_NONE && binder.get_canonical_symbol(c.pb, c.cur_class_sym) == decl_class {
			return
		}
		emit_diag(c, file_id, span, diag.DIAG_T_ACCESSIBILITY, "private_member_access", "accessible member", prop_str)
		return
	}
	if .Protected in eff_flags {
		if access_node != syntax.NODE_ID_NONE {
			if _node_has_enclosing_class(c, file_id, access_node, decl_class, true) {
				return
			}
		} else if c.cur_class_sym != binder.SYMBOL_ID_NONE && _is_class_derived_from(c, c.cur_class_sym, decl_class) {
			return
		}
		emit_diag(c, file_id, span, diag.DIAG_T_ACCESSIBILITY, "protected_member_access", "accessible member", prop_str)
	}
}

@(private = "package", require_results)
_expr_is_optional_chain :: proc "contextless" (expr: ast.Expr) -> bool {
	#partial switch e in expr {
	case ^ast.Static_Member_Expr:
		return e != nil && (e.optional || _expr_is_optional_chain(e.object))
	case ^ast.Computed_Member_Expr:
		return e != nil && (e.optional || _expr_is_optional_chain(e.object))
	case ^ast.Private_Field_Expr:
		return e != nil && (e.optional || _expr_is_optional_chain(e.object))
	case ^ast.Call_Expr:
		return e != nil && (e.optional || _expr_is_optional_chain(e.callee))
	case ^ast.Chain_Expr:
		return true
	}
	return false
}

@(private = "package", require_results)
_is_this_expr :: proc "contextless" (expr: ast.Expr) -> bool {
	cur := expr
	for {
		#partial switch n in cur {
		case ^ast.This_Expr:
			return n != nil
		case ^ast.Paren_Expr:
			if n == nil {
				return false
			}
			cur = n.expression
		case:
			return false
		}
	}
}

@(private = "file", require_results)
_can_assign_readonly_in_constructor :: proc(c: ^Checker, obj_expr: ast.Expr, prop: ct.Prop_Info) -> bool {
	if c.in_constructor_of_class == binder.SYMBOL_ID_NONE {
		return false
	}
	if !_is_this_expr(obj_expr) {
		return false
	}
	// Getter-only accessors (without a setter) are not writable even in a constructor.
	if (.Get_Accessor in prop.flags) && (.Set_Accessor not_in prop.flags) {
		return false
	}
	// Inherited readonly properties from a base class cannot be assigned in a subclass constructor (TS2540).
	if .Inherited in prop.flags {
		return false
	}
	// Verify the property belongs to the exact class whose constructor we are inside.
	if prop.symbol != binder.SYMBOL_ID_NONE {
		if ps := binder.get_symbol(c.pb, prop.symbol); ps != nil && ps.parent != binder.SYMBOL_ID_NONE {
			return binder.get_canonical_symbol(c.pb, ps.parent) == binder.get_canonical_symbol(c.pb, c.in_constructor_of_class)
		}
	}
	return true
}

@(private = "file", require_results)
_get_union_prop_write_type :: proc(c: ^Checker, union_t: ct.Type_Id, prop_atom: str.Atom) -> (ct.Type_Id, bool) {
	if ct.store_kind(&c.store, union_t) != .Union {
		return ct.TYPE_NONE, false
	}
	u := ct.store_union(&c.store, union_t)
	if u == nil || len(u.types) < 2 {
		return ct.TYPE_NONE, false
	}
	u_stack: [16]ct.Type_Id = ---
	members, u_heap := _stack_or_heap_copy(u.types, u_stack[:], c.heap_alloc)
	defer if u_heap {
		delete(members, c.heap_alloc)
	}
	writes_stack: [16]ct.Type_Id = ---
	writes, w_heap := _stack_or_heap_alloc(ct.Type_Id, writes_stack[:], len(members), c.heap_alloc)
	defer if w_heap {
		delete(writes, c.heap_alloc)
	}
	any_divergent := false
	wn := 0
	for m in members {
		mp, ok := get_property_of_type(c, m, prop_atom)
		if !ok {
			return ct.TYPE_NONE, false
		}
		wt := mp.write_type_id if mp.write_type_id != ct.TYPE_NONE else mp.type_id
		if mp.write_type_id != ct.TYPE_NONE && mp.write_type_id != mp.type_id {
			any_divergent = true
		}
		if (.Optional in mp.flags) && c.opts.strict_null_checks && !c.opts.exact_optional_property_types {
			wt, _ = ct.make_union2(&c.store, wt, ct.TYPE_UNDEFINED)
		}
		writes[wn] = wt
		wn += 1
	}
	if !any_divergent || wn == 0 {
		return ct.TYPE_NONE, false
	}
	union_w, _ := ct.make_union(&c.store, writes[:wn])
	return union_w, true
}

@(private = "package", require_results)
_check_assign_static_member :: proc(c: ^Checker, file_id: binder.File_Id, e: ^ast.Static_Member_Expr, is_write_only: bool, out_obj_t: ^ct.Type_Id = nil, out_write_t: ^ct.Type_Id = nil) -> ct.Type_Id {
	if e == nil {
		return ct.TYPE_ERROR
	}
	obj_t := check_expr(c, file_id, e.object)
	effective_obj, _ := _unwrap_nullish_for_access(c, file_id, ast.expr_span(e.object), obj_t, false)
	if out_obj_t != nil {
		out_obj_t^ = effective_obj
	}
	if effective_obj == ct.TYPE_ANY || effective_obj == ct.TYPE_ERROR {
		if effective_obj == ct.TYPE_ANY && c.diags != nil {
			_check_global_this_readonly_assign(c, file_id, e)
		}
		return effective_obj
	}
	prop_atom := intern_str(c, e.property.name)
	if prop, ok := get_property_of_type(c, effective_obj, prop_atom); ok {
		_check_member_accessibility(c, file_id, e.property.span, effective_obj, prop, e.property.name, e.id, !is_write_only, true)
		if _may_be_prop_used_before_init_receiver(c, e.object) {
			_check_property_used_before_init(c, file_id, e.id, e.property.span, e.object, effective_obj, prop_atom, e.property.name, is_write_only)
		}
		if (.Readonly in prop.flags) && !_can_assign_readonly_in_constructor(c, e.object, prop) {
			emit_diag(c, file_id, e.property.span, diag.DIAG_T_READONLY_ASSIGN, "readonly_property_assign", "writable property", e.property.name)
		}
		eff_write_t := prop.write_type_id
		if ct.store_kind(&c.store, effective_obj) == .Union {
			if uwt, has_uwt := _get_union_prop_write_type(c, effective_obj, prop_atom); has_uwt {
				eff_write_t = uwt
			}
		}
		if out_write_t != nil && eff_write_t != ct.TYPE_NONE {
			out_write_t^ = eff_write_t
		}
		if eff_write_t != ct.TYPE_NONE && is_write_only {
			return eff_write_t
		}
		pt := prop.type_id
		if (.Optional in prop.flags) && c.opts.strict_null_checks && !c.opts.exact_optional_property_types {
			pt, _ = ct.make_union2(&c.store, pt, ct.TYPE_UNDEFINED)
		}
		if !is_write_only && pt != ct.TYPE_ERROR && pt != ct.TYPE_ANY {
			pt = get_flow_type_of_member(c, file_id, e, pt)
		}
		return pt
	}
	if val_t, has_idx := get_index_value_of_type(c, effective_obj, ct.TYPE_STRING); has_idx {
		if _is_index_readonly(c, effective_obj, ct.TYPE_STRING) {
			emit_diag(c, file_id, e.property.span, diag.DIAG_T_READONLY_ASSIGN, "readonly_index_assign", "writable index", e.property.name)
		}
		return val_t
	}
	emit_diag(c, file_id, e.property.span, diag.DIAG_T_PROPERTY_NOT_EXIST, "property_not_exist", type_string(c, effective_obj), e.property.name)
	return ct.TYPE_ERROR
}

@(private = "package", require_results)
_check_assign_computed_member :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	e: ^ast.Computed_Member_Expr,
	is_write_only: bool = false,
	out_obj_t: ^ct.Type_Id = nil,
	out_write_t: ^ct.Type_Id = nil,
) -> ct.Type_Id {
	if e == nil {
		return ct.TYPE_ERROR
	}
	obj_t := check_expr(c, file_id, e.object)
	idx_t := check_expr(c, file_id, e.expression)
	effective_obj, _ := _unwrap_nullish_for_access(c, file_id, ast.expr_span(e.object), obj_t, false)
	if out_obj_t != nil {
		out_obj_t^ = effective_obj
	}
	if effective_obj == ct.TYPE_ANY || effective_obj == ct.TYPE_ERROR {
		return effective_obj
	}
	ro_emitted := false
	// Reject writes to `readonly T[]` or `readonly [...]`.
	if _, is_ro, is_arr := get_array_element_type(c, effective_obj); is_arr && is_ro {
		emit_diag(c, file_id, e.span, diag.DIAG_T_READONLY_ASSIGN, "readonly_array_assign", "mutable array", type_string(c, effective_obj))
		ro_emitted = true
	} else if tup := ct.store_tuple(&c.store, effective_obj); tup != nil && tup.is_readonly {
		emit_diag(c, file_id, e.span, diag.DIAG_T_READONLY_ASSIGN, "readonly_tuple_assign", "mutable tuple", type_string(c, effective_obj))
		ro_emitted = true
	} else if _is_index_readonly(c, effective_obj, idx_t) {
		emit_diag(c, file_id, e.span, diag.DIAG_T_READONLY_ASSIGN, "readonly_index_assign", "writable index", type_string(c, effective_obj))
		ro_emitted = true
	}
	// Resolve divergent setter `write_type_id` when indexing with a known literal or unique-symbol property key.
	known_atom := str.ATOM_NONE
	if ct.store_kind(&c.store, idx_t) == .Unique_Symbol {
		known_atom = _unique_symbol_key_atom(c, idx_t)
	} else if lit := ct.store_literal(&c.store, idx_t); lit != nil {
		if lit.kind == .String {
			known_atom = lit.str_atom
		} else if lit.kind == .Number && len(lit.raw_text) > 0 {
			known_atom = intern_str(c, lit.raw_text)
		}
	}
	if known_atom != str.ATOM_NONE {
		if prop, ok := get_property_of_type(c, effective_obj, known_atom); ok {
			if !ro_emitted && (.Readonly in prop.flags) && !_can_assign_readonly_in_constructor(c, e.object, prop) {
				emit_diag(c, file_id, e.span, diag.DIAG_T_READONLY_ASSIGN, "readonly_property_assign", "writable property", atom_str(c, known_atom))
			}
			eff_write_t := prop.write_type_id
			if ct.store_kind(&c.store, effective_obj) == .Union {
				if uwt, has_uwt := _get_union_prop_write_type(c, effective_obj, known_atom); has_uwt {
					eff_write_t = uwt
				}
			}
			if out_write_t != nil && eff_write_t != ct.TYPE_NONE {
				out_write_t^ = eff_write_t
			}
			if eff_write_t != ct.TYPE_NONE && is_write_only {
				return eff_write_t
			}
		}
	}
	return _lookup_element_access(c, file_id, e.span, effective_obj, idx_t, e.expression, e.id)
}

@(private = "package", require_results)
_check_assign_private_field :: proc(c: ^Checker, file_id: binder.File_Id, e: ^ast.Private_Field_Expr, is_write_only: bool) -> ct.Type_Id {
	if e == nil || e.field == nil {
		return ct.TYPE_ERROR
	}
	obj_t := check_expr(c, file_id, e.object)
	effective_obj, _ := _unwrap_nullish_for_access(c, file_id, ast.expr_span(e.object), obj_t, false)
	b, _ := strings.builder_make(0, len(e.field.name) + 1, arena.allocator(&c.arena))
	strings.write_byte(&b, '#')
	strings.write_string(&b, e.field.name)
	priv_name := strings.to_string(b)
	prop_atom := intern_str(c, priv_name)
	if c.cur_class_sym == binder.SYMBOL_ID_NONE && !_node_has_any_enclosing_class(c, file_id, e.id) {
		emit_diag(c, file_id, e.field.span, diag.DIAG_S_PRIVATE_NOT_IN_CLASS, "private_ident_outside_class", "class body", priv_name)
		return ct.TYPE_ERROR
	}
	if effective_obj == ct.TYPE_ANY || effective_obj == ct.TYPE_ERROR {
		return effective_obj
	}
	if prop, ok := get_property_of_type(c, effective_obj, prop_atom); ok {
		_check_member_accessibility(c, file_id, e.field.span, effective_obj, prop, priv_name, e.id)
		if _may_be_prop_used_before_init_receiver(c, e.object) {
			_check_property_used_before_init(c, file_id, e.id, e.field.span, e.object, effective_obj, prop_atom, priv_name, is_write_only)
		}
		if !is_write_only && (.Set_Accessor in prop.flags) && (.Get_Accessor not_in prop.flags) {
			emit_diag(c, file_id, e.field.span, diag.DIAG_T_ACCESSIBILITY, "private_setter_no_getter", "readable private accessor", priv_name)
		}
		if (.Readonly in prop.flags) && !_can_assign_readonly_in_constructor(c, e.object, prop) {
			emit_diag(c, file_id, e.field.span, diag.DIAG_T_READONLY_ASSIGN, "readonly_property_assign", "writable property", priv_name)
		}
		if prop.write_type_id != ct.TYPE_NONE {
			return prop.write_type_id
		}
		pt := prop.type_id
		if (.Optional in prop.flags) && c.opts.strict_null_checks && !c.opts.exact_optional_property_types {
			pt, _ = ct.make_union2(&c.store, pt, ct.TYPE_UNDEFINED)
		}
		return pt
	}
	emit_diag(c, file_id, e.field.span, diag.DIAG_T_PROPERTY_NOT_EXIST, "property_not_exist", type_string(c, effective_obj), priv_name)
	return ct.TYPE_ERROR
}

@(private = "package", require_results)
_is_index_readonly :: proc(c: ^Checker, obj_t, key_t: ct.Type_Id, depth: int = 0) -> bool {
	if obj_t == ct.TYPE_NONE || key_t == ct.TYPE_NONE || depth >= 8 {
		return false
	}
	h := ct.store_header(&c.store, obj_t)
	if h == nil {
		return false
	}
	if h.kind == .Mapped {
		if is_ro, handled := _is_mapped_index_readonly(c, obj_t, key_t); handled {
			return is_ro
		}
		res := resolve_mapped_type(c, obj_t)
		if res != obj_t && res != ct.TYPE_NONE {
			return _is_index_readonly(c, res, key_t, depth + 1)
		}
		if md := ct.store_mapped(&c.store, obj_t); md != nil && md.readonly_mod == .Add {
			return true
		}
		return false
	}
	if h.kind == .Intersection {
		if inter := ct.store_intersection(&c.store, obj_t); inter != nil {
			for m in inter.types {
				if _is_index_readonly(c, m, key_t, depth + 1) {
					return true
				}
			}
		}
		return false
	}
	if h.kind == .Union {
		if u := ct.store_union(&c.store, obj_t); u != nil {
			for m in u.types {
				if _is_index_readonly(c, m, key_t, depth + 1) {
					return true
				}
			}
		}
		return false
	}
	if h.kind != .Object {
		return false
	}
	if (.Reference in h.object_flags) && (.Members_Resolved not_in h.object_flags) {
		if ref_obj := ct.store_object(&c.store, obj_t); ref_obj != nil && ref_obj.target != ct.TYPE_NONE {
			return _is_index_readonly(c, ref_obj.target, key_t, depth + 1)
		}
	}
	ensure_object_members_resolved(c, obj_t)
	obj := ct.store_object(&c.store, obj_t)
	if obj == nil {
		return false
	}
	for idx in ct.object_index_infos(&c.store, obj) {
		if idx.key_type == key_t || (idx.key_type == ct.TYPE_STRING && (ct.store_flags(&c.store, key_t) & ct.TYPE_FLAGS_STRING_LIKE) != {}) ||
			(idx.key_type == ct.TYPE_NUMBER && (ct.store_flags(&c.store, key_t) & ct.TYPE_FLAGS_NUMBER_LIKE) != {}) {
			if idx.is_readonly {
				return true
			}
		}
	}
	return false
}

// =============================================================================
// `#private in expr` Enclosing Class Validation (TS18013 / TS18014)
// =============================================================================

@(private = "package")
_check_private_in_expr :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	e: ^ast.Private_In_Expr,
) {
	if c == nil || c.diags == nil || e == nil || e.left == nil {
		return
	}
	b, _ := strings.builder_make(0, len(e.left.name) + 1, arena.allocator(&c.arena))
	strings.write_byte(&b, '#')
	strings.write_string(&b, e.left.name)
	priv_name := strings.to_string(b)
	priv_atom := intern_str(c, priv_name)

	if c.cur_class_sym != binder.SYMBOL_ID_NONE {
		if _class_declares_private_member(c, c.cur_class_sym, priv_atom) {
			return
		}
	}
	f := binder.get_file(c.pb, file_id)
	if f != nil && int(e.id) < len(f.parents) {
		cur := f.parents[e.id]
		for _ in 0 ..< 128 {
			if cur == syntax.NODE_ID_NONE || int(cur) >= len(f.nodes) {
				break
			}
			if cls, ok := f.nodes[cur].(^ast.Class_Node); ok && cls != nil {
				if cls_sym := _node_symbol(c, file_id, cls.id); cls_sym != binder.SYMBOL_ID_NONE {
					if _class_declares_private_member(c, cls_sym, priv_atom) {
						return
					}
				}
			}
			if int(cur) >= len(f.parents) {
				break
			}
			cur = f.parents[cur]
		}
	}

	emit_diag(
		c,
		file_id,
		e.left.span,
		diag.DIAG_T_ACCESSIBILITY,
		"private_in_outside_class",
		"enclosing class declaring private member",
		priv_name,
		"private identifiers are only allowed within class bodies declaring them",
	)
}

@(private = "file", require_results)
_class_declares_private_member :: proc(
	c: ^Checker,
	cls_sym: binder.Symbol_Id,
	priv_atom: str.Atom,
) -> bool {
	if cls_sym == binder.SYMBOL_ID_NONE || priv_atom == str.ATOM_NONE {
		return false
	}
	inst_t := get_declared_type_of_symbol(c, cls_sym)
	if _, found := get_property_of_type(c, inst_t, priv_atom); found {
		return true
	}
	ctor_t := get_type_of_symbol(c, cls_sym)
	if _, found := get_property_of_type(c, ctor_t, priv_atom); found {
		return true
	}
	return false
}

// Unwrap a branded primitive intersection index key (e.g. `number & { __brand: true }`,
// `"lazy" & { __brand: "lazy" }`, `symbol & { __brand: true }`) to its underlying
// literal/unique-symbol/primitive key constituent.
@(private = "file", require_results)
_unwrap_branded_index_key :: proc(c: ^Checker, id: ct.Type_Id, depth: int = 0) -> ct.Type_Id {
	if depth >= 4 || id == ct.TYPE_NONE {
		return ct.TYPE_NONE
	}
	if ct.store_kind(&c.store, id) != .Intersection {
		return ct.TYPE_NONE
	}
	inter := ct.store_intersection(&c.store, id)
	if inter == nil || len(inter.types) == 0 {
		return ct.TYPE_NONE
	}
	KEY_MASK :: ct.TYPE_FLAGS_STRING_LIKE | ct.TYPE_FLAGS_NUMBER_LIKE | ct.TYPE_FLAGS_ES_SYMBOL_LIKE
	best_wide := ct.TYPE_NONE
	for m in inter.types {
		mf := ct.store_flags(&c.store, m)
		if (mf & KEY_MASK) != {} {
			mk := ct.store_kind(&c.store, m)
			if mk == .Literal || mk == .Unique_Symbol {
				return m
			}
			if best_wide == ct.TYPE_NONE {
				best_wide = m
			}
		} else if ct.store_kind(&c.store, m) == .Intersection {
			if sub := _unwrap_branded_index_key(c, m, depth + 1); sub != ct.TYPE_NONE {
				return sub
			}
		}
	}
	return best_wide
}

// =============================================================================
// W1 Conformance Helpers (Index Keys, Super, Object Literals, Spread,
// Truthiness, Comma, TDZ, Init-Order, Private Fields, Destructuring, Dynamic Import)
// =============================================================================

@(private = "package", require_results)
_is_valid_index_key_type :: proc(c: ^Checker, idx_t: ct.Type_Id, depth: int = 0) -> bool {
	if idx_t == ct.TYPE_NONE || depth >= 8 {
		return false
	}
	f := ct.store_flags(&c.store, idx_t)
	valid_mask := ct.TYPE_FLAGS_STRING_LIKE | ct.TYPE_FLAGS_NUMBER_LIKE | ct.TYPE_FLAGS_ES_SYMBOL_LIKE |
		ct.Type_Flags{.Any, .Never, .Error_Flag, .Index}
	if !c.opts.strict_null_checks {
		valid_mask += ct.TYPE_FLAGS_NULLABLE
	}
	if (f & valid_mask) != {} {
		return true
	}
	k := ct.store_kind(&c.store, idx_t)
	if k == .Union {
		if u := ct.store_union(&c.store, idx_t); u != nil && len(u.types) > 0 {
			for m in u.types {
				if !_is_valid_index_key_type(c, m, depth + 1) {
					return false
				}
			}
			return true
		}
	}
	if k == .Intersection {
		if inter := ct.store_intersection(&c.store, idx_t); inter != nil {
			for m in inter.types {
				if _is_valid_index_key_type(c, m, depth + 1) {
					return true
				}
			}
		}
	}
	if k == .Type_Parameter || k == .Indexed_Access || k == .Substitution || k == .Conditional {
		if base := get_base_constraint_type(c, idx_t); base != ct.TYPE_NONE && base != idx_t {
			return _is_valid_index_key_type(c, base, depth + 1)
		}
	}
	return false
}

@(private = "file", require_results)
_node_has_any_enclosing_class :: proc "contextless" (c: ^Checker, file_id: binder.File_Id, node_id: syntax.Node_Id) -> bool {
	if c == nil || c.pb == nil || file_id == binder.FILE_ID_NONE || node_id == syntax.NODE_ID_NONE {
		return false
	}
	f := binder.get_file(c.pb, file_id)
	if f == nil || int(node_id) >= len(f.parents) {
		return false
	}
	cur := f.parents[node_id]
	for _ in 0 ..< 128 {
		if cur == syntax.NODE_ID_NONE || int(cur) >= len(f.nodes) {
			return false
		}
		if _, ok := f.nodes[cur].(^ast.Class_Node); ok {
			return true
		}
		if int(cur) >= len(f.parents) {
			return false
		}
		cur = f.parents[cur]
	}
	return false
}

@(private = "file", require_results)
_class_declares_private_name :: proc "contextless" (cls: ^ast.Class_Node, priv_name_no_hash: string) -> bool {
	if cls == nil || cls.body == nil {
		return false
	}
	for elem in cls.body.body {
		#partial switch el in elem {
		case ^ast.Property_Definition:
			if el != nil {
				if pi, ok := el.key.(^ast.Private_Ident); ok && pi != nil && pi.name == priv_name_no_hash {
					return true
				}
			}
		case ^ast.Accessor_Property:
			if el != nil {
				if pi, ok := el.key.(^ast.Private_Ident); ok && pi != nil && pi.name == priv_name_no_hash {
					return true
				}
			}
		case ^ast.Method_Definition:
			if el != nil {
				if pi, ok := el.key.(^ast.Private_Ident); ok && pi != nil && pi.name == priv_name_no_hash {
					return true
				}
			}
		}
	}
	return false
}

@(private = "file", require_results)
_innermost_enclosing_class_declaring_private :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	node_id: syntax.Node_Id,
	priv_name_no_hash: string,
) -> binder.Symbol_Id {
	if c == nil || c.pb == nil || file_id == binder.FILE_ID_NONE || node_id == syntax.NODE_ID_NONE {
		return binder.SYMBOL_ID_NONE
	}
	f := binder.get_file(c.pb, file_id)
	if f == nil || int(node_id) >= len(f.parents) {
		return binder.SYMBOL_ID_NONE
	}
	cur := f.parents[node_id]
	for _ in 0 ..< 128 {
		if cur == syntax.NODE_ID_NONE || int(cur) >= len(f.nodes) {
			return binder.SYMBOL_ID_NONE
		}
		if cls, ok := f.nodes[cur].(^ast.Class_Node); ok && cls != nil {
			if _class_declares_private_name(cls, priv_name_no_hash) {
				sym_id := _node_symbol(c, file_id, cls.id)
				if sym_id != binder.SYMBOL_ID_NONE {
					return binder.get_canonical_symbol(c.pb, sym_id)
				}
			}
		}
		if int(cur) >= len(f.parents) {
			return binder.SYMBOL_ID_NONE
		}
		cur = f.parents[cur]
	}
	return binder.SYMBOL_ID_NONE
}

// Side-effect-free peek of a destructuring assignment target to provide tuple contextual
// typing for RHS array literals (`[a, b] = [1, "x"]`) without double-evaluating expressions.
@(private = "package", require_results)
_peek_destructuring_contextual_type :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	target: ast.Assign_Target,
	depth: int = 0,
) -> ct.Type_Id {
	if target == nil || depth >= 4 {
		return ct.TYPE_NONE
	}
	#partial switch t in target {
	case ^ast.Ident_Ref:
		if t != nil {
			if atom, ok := lookup_pb_atom(c, t.name); ok {
				if sym_id := binder.resolve_name(c.pb, file_id, t.id, atom, binder.SYMBOL_VALUE_MASK | {.Alias}); sym_id != binder.SYMBOL_ID_NONE {
					dt := get_type_of_symbol(c, sym_id)
					if dt != ct.TYPE_NONE && dt != ct.TYPE_ERROR {
						return dt
					}
				}
			}
		}
		return ct.TYPE_ANY
	case ^ast.Array_Assign_Target:
		if t == nil {
			return ct.TYPE_NONE
		}
		n := len(t.elements) + (1 if t.rest != nil else 0)
		if n == 0 {
			return eval_tuple_type(c, nil, nil, nil, false)
		}
		et_stack: [8]ct.Type_Id = ---
		et_buf, et_heap := _stack_or_heap_alloc(ct.Type_Id, et_stack[:], n, c.heap_alloc)
		defer if et_heap {
			delete(et_buf, c.heap_alloc)
		}
		ef_stack: [8]ct.Tuple_Elem_Flags = ---
		ef_buf, ef_heap := _stack_or_heap_alloc(ct.Tuple_Elem_Flags, ef_stack[:], n, c.heap_alloc)
		defer if ef_heap {
			delete(ef_buf, c.heap_alloc)
		}
		for raw_el, i in t.elements {
			el_ctx := ct.TYPE_ANY
			switch el in raw_el {
			case ^ast.Elision:
				el_ctx = ct.TYPE_ANY
			case ^ast.Assign_Target_With_Default:
				if el != nil {
					if pt := _peek_destructuring_contextual_type(c, file_id, el.binding, depth + 1); pt != ct.TYPE_NONE {
						el_ctx = pt
					}
				}
			case ast.Assign_Target:
				if pt := _peek_destructuring_contextual_type(c, file_id, el, depth + 1); pt != ct.TYPE_NONE {
					el_ctx = pt
				}
			}
			et_buf[i] = el_ctx
			ef_buf[i] = {.Required}
		}
		if t.rest != nil {
			et_buf[len(t.elements)] = ct.TYPE_ANY
			ef_buf[len(t.elements)] = {.Rest}
		}
		return eval_tuple_type(c, et_buf, ef_buf, nil, false)
	}
	return ct.TYPE_NONE
}

@(private = "package")
_check_destructuring_assign_target :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	target: ast.Assign_Target,
	rhs_t: ct.Type_Id,
) {
	if target == nil {
		return
	}
	switch t in target {
	case ^ast.Invalid_Expr:
		return

	case ^ast.Array_Assign_Target:
		if t == nil {
			return
		}
		if c.opts.strict_null_checks && ct.is_nullable_type(&c.store, rhs_t) {
			emit_diag(c, file_id, t.span, diag.DIAG_T_POSSIBLY_NULLISH, "destructure_nullish", "iterable", type_string(c, rhs_t))
		}
		eff_rhs, _ := ct.get_non_nullable_type(&c.store, rhs_t)
		if !c.opts.strict_null_checks && eff_rhs == ct.TYPE_NEVER && rhs_t != ct.TYPE_NEVER {
			eff_rhs = rhs_t
		}
		iter_elem := ct.TYPE_ANY
		is_iter := false
		if eff_rhs == ct.TYPE_ANY || eff_rhs == ct.TYPE_ERROR {
			iter_elem = eff_rhs
			is_iter = true
		} else if rhs_t == ct.TYPE_NEVER || rhs_t == ct.TYPE_SILENT_NEVER {
			// TS2488: `never` is not iterable in array destructuring assignment.
			is_iter = false
		} else if eff_rhs == ct.TYPE_NEVER || eff_rhs == ct.TYPE_SILENT_NEVER {
			// Already reported `destructure_nullish` for pure `null`/`undefined`.
			iter_elem = ct.TYPE_ERROR
			is_iter = true
		} else if el, ok := get_iterable_element_type(c, eff_rhs); ok {
			iter_elem = el
			is_iter = true
		} else if el2, ok2 := _get_symbol_iterator_element_type(c, eff_rhs, false); ok2 {
			iter_elem = el2
			is_iter = true
		}
		if !is_iter {
			emit_diag(c, file_id, t.span, diag.DIAG_T_NOT_ITERABLE, "destructure_not_iterable", "Iterable", type_string(c, eff_rhs))
			iter_elem = ct.TYPE_ERROR
		} else {
			_check_iterator_next_assignable(c, file_id, t.span, eff_rhs, ct.TYPE_UNDEFINED, false)
		}

		tup_src := _unwrap_destructure_tuple_source(c, eff_rhs)
		is_tup := ct.store_kind(&c.store, tup_src) == .Tuple
		is_union_with_tuple := _type_is_union_with_tuple(c, tup_src)
		for raw_el, idx in t.elements {
			switch el in raw_el {
			case ^ast.Elision:
				continue
			case ^ast.Assign_Target_With_Default:
				if el == nil {
					continue
				}
				el_t := iter_elem
				if is_tup {
					if cur_tup := ct.store_tuple(&c.store, tup_src); cur_tup != nil {
						if te, _, ok := _tuple_elem_type_at_index(c, cur_tup, idx); ok {
							el_t = te
						} else {
							emit_diag(c, file_id, el.span, diag.DIAG_T_INVALID_INDEX, "tuple_destructure_oob", type_string(c, eff_rhs), "")
							el_t = ct.TYPE_UNDEFINED
						}
					}
				} else if is_union_with_tuple {
					union_el, all_oob := _union_tuple_elem_type_at_index(c, tup_src, idx)
					if all_oob {
						emit_diag(c, file_id, el.span, diag.DIAG_T_INVALID_INDEX, "tuple_destructure_oob", type_string(c, eff_rhs), "")
						el_t = ct.TYPE_UNDEFINED
					} else {
						el_t = union_el
					}
				} else {
					el_t = _include_undefined_for_unchecked_index(c, iter_elem)
				}
				def_t := check_expr(c, file_id, el.init)
				eff_el := _combine_destructure_default(c, el_t, def_t)
				_check_destructuring_assign_target(c, file_id, el.binding, eff_el)
			case ast.Assign_Target:
				el_t := iter_elem
				if is_tup {
					if cur_tup := ct.store_tuple(&c.store, tup_src); cur_tup != nil {
						if te, _, ok := _tuple_elem_type_at_index(c, cur_tup, idx); ok {
							el_t = te
						} else {
							emit_diag(c, file_id, ast.assign_target_span(el), diag.DIAG_T_INVALID_INDEX, "tuple_destructure_oob", type_string(c, eff_rhs), "")
							el_t = ct.TYPE_UNDEFINED
						}
					}
				} else if is_union_with_tuple {
					union_el, all_oob := _union_tuple_elem_type_at_index(c, tup_src, idx)
					if all_oob {
						emit_diag(c, file_id, ast.assign_target_span(el), diag.DIAG_T_INVALID_INDEX, "tuple_destructure_oob", type_string(c, eff_rhs), "")
						el_t = ct.TYPE_UNDEFINED
					} else {
						el_t = union_el
					}
				} else {
					el_t = _include_undefined_for_unchecked_index(c, iter_elem)
				}
				_check_destructuring_assign_target(c, file_id, el, el_t)
			}
		}

		if t.rest != nil {
			rest_t := _build_assign_tuple_or_array_rest_type(c, eff_rhs, iter_elem, len(t.elements))
			_check_destructuring_assign_target(c, file_id, t.rest.target, rest_t)
		}

	case ^ast.Object_Assign_Target:
		if t == nil {
			return
		}
		eff_rhs, _ := ct.get_non_nullable_type(&c.store, rhs_t)
		is_rest_only_nullable_union := len(t.properties) == 0 && t.rest != nil && eff_rhs != ct.TYPE_NEVER
		if c.opts.strict_null_checks && ct.is_nullable_type(&c.store, rhs_t) && !is_rest_only_nullable_union {
			emit_diag(c, file_id, t.span, diag.DIAG_T_POSSIBLY_NULLISH, "destructure_nullish", "non-nullish object", type_string(c, rhs_t))
		}
		if !c.opts.strict_null_checks && eff_rhs == ct.TYPE_NEVER && rhs_t != ct.TYPE_NEVER {
			eff_rhs = rhs_t
		}

		omitted_keys, _ := make([dynamic]str.Atom, 0, len(t.properties), c.heap_alloc)
		defer delete(omitted_keys)

		for prop in t.properties {
			switch p in prop {
			case ^ast.Assign_Target_Property_Ident:
				if p == nil || p.binding == nil {
					continue
				}
				key_atom := intern_str(c, p.binding.name)
				_, _ = append(&omitted_keys, key_atom)
				prop_t := _lookup_destructure_obj_prop(c, file_id, p.span, p.id, eff_rhs, key_atom, p.binding.name, p.init != nil)
				eff_prop_t := prop_t
				if p.init != nil {
					def_t := check_expr(c, file_id, p.init)
					eff_prop_t = _combine_destructure_default(c, prop_t, def_t)
				}
				lhs_t := _check_assign_ident_ref(c, file_id, p.binding, true)
				_ = check_type_assignable_to(c, eff_prop_t, lhs_t, file_id, p.span)

			case ^ast.Assign_Target_Property_Property:
				if p == nil {
					continue
				}
				key_atom, key_ok := _property_key_atom(c, file_id, p.name, p.computed)
				has_default := false
				if _, is_wd := p.binding.(^ast.Assign_Target_With_Default); is_wd {
					has_default = true
				}
				prop_t := ct.TYPE_ANY
				if key_ok {
					_, _ = append(&omitted_keys, key_atom)
					prop_t = _lookup_destructure_obj_prop(c, file_id, p.span, p.id, eff_rhs, key_atom, atom_str(c, key_atom), has_default)
				} else if p.computed {
					if key_expr, is_kexpr := ast.property_key_as_expr(p.name); is_kexpr && key_expr != nil {
						kt := _get_cached_node_type(c, file_id, ast.expr_id(key_expr))
						if kt == ct.TYPE_NONE {
							kt = check_expr(c, file_id, key_expr)
						}
						// TS2537 applies unconditionally in destructuring (even when `noImplicitAny: false`).
						save_nia := c.opts.no_implicit_any
						c.opts.no_implicit_any = true
						prop_t = _lookup_element_access(c, file_id, p.span, eff_rhs, kt, key_expr, p.id)
						c.opts.no_implicit_any = save_nia
					}
				}
				switch b in p.binding {
				case ^ast.Assign_Target_With_Default:
					if b != nil {
						def_t := check_expr(c, file_id, b.init)
						eff_prop_t := _combine_destructure_default(c, prop_t, def_t)
						_check_destructuring_assign_target(c, file_id, b.binding, eff_prop_t)
					}
				case ast.Assign_Target:
					_check_destructuring_assign_target(c, file_id, b, prop_t)
				}
			}
		}

		if t.rest != nil {
			rest_t := _build_assign_object_rest_type(c, eff_rhs, omitted_keys[:])
			_check_destructuring_assign_target(c, file_id, t.rest.target, rest_t)
		}

	case ^ast.Ident_Ref, ^ast.Static_Member_Expr, ^ast.Computed_Member_Expr,
	     ^ast.Private_Field_Expr, ^ast.Ts_As_Expr, ^ast.Ts_Satisfies_Expr,
	     ^ast.Ts_Non_Null_Expr, ^ast.Ts_Type_Assertion:
		lhs_t := _check_assign_target(c, file_id, target, true)
		_ = check_type_assignable_to(c, rhs_t, lhs_t, file_id, ast.assign_target_span(target))
	}
}

@(private = "file", require_results)
_combine_destructure_default :: proc(c: ^Checker, src_t, def_t: ct.Type_Id) -> ct.Type_Id {
	if src_t == ct.TYPE_ANY || src_t == ct.TYPE_ERROR {
		return src_t
	}
	if src_t == ct.TYPE_UNDEFINED {
		return def_t
	}
	nu_src := _strip_undefined_for_default(c, src_t)
	if nu_src == ct.TYPE_NEVER {
		return def_t
	}
	if is_type_assignable_to(c, def_t, nu_src) {
		return nu_src
	}
	res, _ := ct.make_union2(&c.store, nu_src, def_t)
	return res
}

@(private = "file", require_results)
_lookup_destructure_obj_prop :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	span: sp.Span,
	access_node: syntax.Node_Id,
	eff_rhs: ct.Type_Id,
	key_atom: str.Atom,
	key_str: string,
	has_default: bool,
) -> ct.Type_Id {
	if eff_rhs == ct.TYPE_ANY || eff_rhs == ct.TYPE_ERROR {
		return eff_rhs
	}
	if pi, found := get_property_of_type(c, eff_rhs, key_atom); found {
		_check_member_accessibility(c, file_id, span, eff_rhs, pi, key_str, access_node)
		pt := pi.type_id
		if (.Optional in pi.flags) && c.opts.strict_null_checks {
			pt, _ = ct.make_union2(&c.store, pt, ct.TYPE_UNDEFINED)
		}
		return pt
	}
	if _expr_is_numeric_prop_name(key_str) {
		if idx_v, has_idx := get_index_value_of_type(c, eff_rhs, ct.TYPE_NUMBER); has_idx {
			return _include_undefined_for_unchecked_index(c, idx_v)
		}
	}
	if idx_v, has_idx := get_index_value_of_type(c, eff_rhs, ct.TYPE_STRING); has_idx {
		return _include_undefined_for_unchecked_index(c, idx_v)
	}
	if has_default {
		if h := ct.store_header(&c.store, eff_rhs); h != nil && h.kind == .Object && (.Object_Literal in h.object_flags) {
			return ct.TYPE_UNDEFINED
		}
	}
	emit_diag(c, file_id, span, diag.DIAG_T_PROPERTY_NOT_EXIST, "property_not_exist", type_string(c, eff_rhs), key_str)
	return ct.TYPE_ERROR
}

@(private = "package", require_results)
_is_syntactic_null_or_undefined :: proc(c: ^Checker, file_id: binder.File_Id, expr: ast.Expr) -> bool {
	if expr == nil {
		return false
	}
	cur := ast.expr_without_parens(expr)
	#partial switch e in cur {
	case ^ast.Null_Literal:
		return true
	case ^ast.Ident_Ref:
		if e != nil && e.name == "undefined" {
			if atom, in_pb := lookup_pb_atom(c, e.name); !in_pb ||
				binder.resolve_name(c.pb, file_id, e.id, atom, binder.SYMBOL_VALUE_MASK | {.Alias}) == binder.SYMBOL_ID_NONE {
				return true
			}
		}
	}
	return false
}

@(private = "package", require_results)
_expr_is_numeric_prop_name :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 {
		return false
	}
	for i in 0 ..< len(s) {
		if s[i] < '0' || s[i] > '9' {
			return false
		}
	}
	return true
}

@(private = "file", require_results)
_build_assign_tuple_or_array_rest_type :: proc(
	c: ^Checker,
	eff_src: ct.Type_Id,
	iter_elem: ct.Type_Id,
	start_idx: int,
) -> ct.Type_Id {
	if ct.store_kind(&c.store, eff_src) != .Tuple {
		return make_array_type(c, iter_elem, false)
	}
	tup := ct.store_tuple(&c.store, eff_src)
	if tup == nil {
		return make_array_type(c, iter_elem, false)
	}
	if start_idx >= len(tup.elem_types) {
		for fl, i in tup.elem_flags {
			if .Rest in fl {
				return make_array_type(c, tup.elem_types[i], false)
			}
		}
		return eval_tuple_type(c, nil, nil, nil, false)
	}
	return eval_tuple_type(c, tup.elem_types[start_idx:], tup.elem_flags[start_idx:], nil, false)
}

@(private = "file", require_results)
_build_assign_object_rest_type :: proc(
	c: ^Checker,
	src_type: ct.Type_Id,
	omitted: []str.Atom,
) -> ct.Type_Id {
	if src_type == ct.TYPE_ANY || src_type == ct.TYPE_ERROR {
		return src_type
	}
	if ct.store_kind(&c.store, src_type) != .Object {
		return ct.TYPE_EMPTY_OBJECT
	}
	ensure_object_members_resolved(c, src_type)
	sobj := ct.store_object(&c.store, src_type)
	if sobj == nil {
		return ct.TYPE_EMPTY_OBJECT
	}
	out_id, err := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	if err != nil {
		return ct.TYPE_EMPTY_OBJECT
	}
	mb_mark := member_builder_push(c)
	defer member_builder_pop(c, mb_mark)
	props_stack: [16]ct.Prop_Info = ---
	props_snap, props_heap := _stack_or_heap_copy(ct.object_props(&c.store, sobj), props_stack[:], c.heap_alloc)
	defer if props_heap {
		delete(props_snap, c.heap_alloc)
	}
	for p in props_snap {
		if (.Private in p.flags) || (.Protected in p.flags) {
			continue
		}
		is_omitted := false
		for ok_atom in omitted {
			if p.name == ok_atom {
				is_omitted = true
				break
			}
		}
		if !is_omitted {
			_ = member_builder_add_prop(c, mb_mark, p)
		}
	}
	member_builder_freeze(c, out_id, mb_mark)
	return out_id
}

// Look up `prop_atom` on a `super` base object type while substituting the base class's
// polymorphic `this_type` with the derived class's `c.cur_this_type` (instead of collapsing
// `this` to `SomeBaseClass`, fixing `superPropertyAccessNoError.ts`!).
@(private = "file", require_results)
_super_prop_with_derived_this :: proc(
	c: ^Checker,
	obj_t: ct.Type_Id,
	prop_atom: str.Atom,
) -> (ct.Prop_Info, bool) {
	if c.cur_this_type == ct.TYPE_NONE || ct.store_kind(&c.store, obj_t) != .Object {
		return {}, false
	}
	h := ct.store_header(&c.store, obj_t)
	if h == nil {
		return {}, false
	}
	if .Reference in h.object_flags {
		ref_obj := ct.store_object(&c.store, obj_t)
		if ref_obj == nil || ref_obj.target == ct.TYPE_NONE {
			return {}, false
		}
		target := ref_obj.target
		ensure_object_members_resolved(c, target)
		tobj := ct.store_object(&c.store, target)
		if tobj == nil || tobj.this_type == ct.TYPE_NONE {
			return {}, false
		}
		raw_p, ok := ct.object_find_prop(&c.store, tobj, prop_atom)
		if !ok {
			return {}, false
		}
		prop := raw_p^
		tparams := ct.object_type_params(&c.store, tobj)
		targs := ct.object_type_args(&c.store, ref_obj)
		n := min(len(tparams), len(targs))
		src_stack: [16]ct.Type_Id = ---
		dst_stack: [16]ct.Type_Id = ---
		src_buf, src_heap := _stack_or_heap_alloc(ct.Type_Id, src_stack[:], n + 1, c.heap_alloc)
		dst_buf, dst_heap := _stack_or_heap_alloc(ct.Type_Id, dst_stack[:], n + 1, c.heap_alloc)
		defer {
			if src_heap { delete(src_buf, c.heap_alloc) }
			if dst_heap { delete(dst_buf, c.heap_alloc) }
		}
		for i in 0 ..< n {
			src_buf[i] = tparams[i]
			dst_buf[i] = targs[i]
		}
		src_buf[n] = tobj.this_type
		dst_buf[n] = c.cur_this_type
		if mapper, merr := ct.make_array_mapper(&c.store, src_buf[:n + 1], dst_buf[:n + 1]); merr == nil {
			prop.type_id = instantiate_type(c, prop.type_id, mapper)
			if prop.write_type_id != ct.TYPE_NONE {
				prop.write_type_id = instantiate_type(c, prop.write_type_id, mapper)
			}
		}
		return prop, true
	}

	ensure_object_members_resolved(c, obj_t)
	obj := ct.store_object(&c.store, obj_t)
	if obj == nil || obj.this_type == ct.TYPE_NONE {
		return {}, false
	}
	raw_p, ok := ct.object_find_prop(&c.store, obj, prop_atom)
	if !ok {
		return {}, false
	}
	prop := raw_p^
	src_one := [1]ct.Type_Id{obj.this_type}
	dst_one := [1]ct.Type_Id{c.cur_this_type}
	if mapper, merr := ct.make_array_mapper(&c.store, src_one[:], dst_one[:]); merr == nil {
		prop.type_id = instantiate_type(c, prop.type_id, mapper)
		if prop.write_type_id != ct.TYPE_NONE {
			prop.write_type_id = instantiate_type(c, prop.write_type_id, mapper)
		}
	}
	return prop, true
}

// TS2855 / TS2340: Instance class fields (not methods or accessors) defined by a parent class
// cannot be accessed via `super.x` (they live on the instance, not `Base.prototype`).
@(private = "file")
_check_super_instance_field_access :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	span: sp.Span,
	obj_t: ct.Type_Id,
	prop: ct.Prop_Info,
	prop_str: string,
) {
	if c.diags == nil || (.Is_Class_Instance not_in ct.store_object_flags(&c.store, obj_t)) {
		return
	}
	if (.Method in prop.flags) || (.Get_Accessor in prop.flags) || (.Set_Accessor in prop.flags) {
		return
	}
	if prop.decl.file == binder.FILE_ID_NONE || prop.decl.node == syntax.NODE_ID_NONE {
		return
	}
	df := binder.get_file(c.pb, prop.decl.file)
	if df == nil || int(prop.decl.node) >= len(df.nodes) {
		return
	}
	#partial switch dn in df.nodes[prop.decl.node] {
	case ^ast.Property_Definition:
		if dn != nil && (.Static not_in dn.flags) {
			emit_diag(c, file_id, span, diag.DIAG_S_INVALID_SUPER, "super_property_field_access", "method or accessor", prop_str)
		}
	case ^ast.Formal_Parameter:
		if dn != nil {
			emit_diag(c, file_id, span, diag.DIAG_S_INVALID_SUPER, "super_property_field_access", "method or accessor", prop_str)
		}
	}
}

// TS2540 on `globalThis.globalThis = ...` and `globalThis.<const_global> = ...`.
@(private = "file")
_check_global_this_readonly_assign :: proc(c: ^Checker, file_id: binder.File_Id, e: ^ast.Static_Member_Expr) {
	ref, is_ref := ast.expr_without_parens(e.object).(^ast.Ident_Ref)
	if !is_ref || ref == nil || ref.name != "globalThis" {
		return
	}
	if e.property.name == "globalThis" {
		emit_diag(c, file_id, e.property.span, diag.DIAG_T_READONLY_ASSIGN, "readonly_property_assign", "writable property", e.property.name)
		return
	}
	if prop_atom, in_pb := lookup_pb_atom(c, e.property.name); in_pb {
		if gsym_id, ok := binder.symbol_table_pool_get(&c.pb.tables, c.pb.globals, prop_atom); ok {
			if gsym := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, gsym_id)); gsym != nil && (.Const_Variable in gsym.flags) {
				emit_diag(c, file_id, e.property.span, diag.DIAG_T_READONLY_ASSIGN, "readonly_property_assign", "writable property", e.property.name)
			}
		}
	}
}

// Check if any ancestor class of `cls_sym` declares `prop_atom`.
@(private = "package", require_results)
_class_ancestor_has_prop :: proc(c: ^Checker, cls_sym: binder.Symbol_Id, prop_atom: str.Atom) -> bool {
	inst := get_declared_type_of_symbol(c, cls_sym)
	ensure_object_members_resolved(c, inst)
	obj := ct.store_object(&c.store, inst)
	if obj == nil {
		return false
	}
	for bt in ct.object_base_types(&c.store, obj) {
		if _, found := get_property_of_type(c, bt, prop_atom); found {
			return true
		}
	}
	return false
}

// Syntactic non-nullish literal check for TS2869 (`false ?? true`, `"" ?? x`, `{} ?? x`, etc.).
@(private = "package", require_results)
_is_always_non_nullish_syntax :: proc "contextless" (expr: ast.Expr) -> bool {
	if expr == nil {
		return false
	}
	cur := ast.expr_without_parens(expr)
	#partial switch _ in cur {
	case ^ast.Boolean_Literal, ^ast.Numeric_Literal, ^ast.BigInt_Literal, ^ast.String_Literal,
	     ^ast.RegExp_Literal, ^ast.Template_Literal, ^ast.Object_Expr, ^ast.Array_Expr,
	     ^ast.Function_Node, ^ast.Arrow_Function_Expr, ^ast.Class_Node:
		return true
	}
	return false
}

