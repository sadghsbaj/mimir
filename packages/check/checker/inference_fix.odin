#+vet explicit-allocators
// Candidate resolution, inference classification helpers, alias origin propagation, and type-var predicates.
package checker

import "mimir:ast"
import sp "mimir:span"
import "mimir:syntax"
import binder "mimir_check:binder"
import ct "mimir_check:types"

// =============================================================================
// Candidate Resolution (Covariant Supertype/Union vs Contravariant Subtype/Intersection)
// =============================================================================

@(private = "package", require_results)
_info_has_candidates :: #force_inline proc "contextless" (info: ^Inference_Info) -> bool {
	return len(info.candidates) > 0 || len(info.contra_candidates) > 0
}

@(private = "package", require_results)
_resolve_inference_info_with_fallback :: proc(
	c: ^Checker,
	info: ^Inference_Info,
	sig: ^ct.Signature,
	all_infos: []Inference_Info,
) -> (inferred_t: ct.Type_Id, fallback_t: ct.Type_Id) {
	cov_t := ct.TYPE_NONE
	if len(info.candidates) > 0 {
		cov_t = _get_covariant_inference(c, info, sig)
	}
	contra_t := ct.TYPE_NONE
	if len(info.contra_candidates) > 0 {
		contra_t = _get_contravariant_inference(c, info)
	}

	if cov_t == ct.TYPE_NONE {
		return contra_t, ct.TYPE_NONE
	}
	if contra_t == ct.TYPE_NONE {
		return cov_t, ct.TYPE_NONE
	}

	// Both co- and contra-variant candidates exist (matching `tsgo` `inference.go:1338-1350`):
	// prefer covariant ONLY if it is not `never`/`any`, is assignable to at least one contra candidate,
	// ALL of this param's own covariant candidates are assignable to it (no conflicting candidates),
	// AND every other type parameter constrained to this type parameter has all its candidates
	// assignable to it! Otherwise prefer the contravariant inference (with covariant as fallback).
	cov_f := ct.store_flags(&c.store, cov_t)
	prefer_cov := false
	if (cov_f & ct.Type_Flags{.Never, .Any}) == {} {
		matches_contra := false
		for cc in info.contra_candidates {
			if is_type_assignable_to(c, cov_t, cc) {
				matches_contra = true
				break
			}
		}
		if matches_contra {
			all_compat := true
			for &other in all_infos {
				is_self := other.type_param == info.type_param
				is_constrained_to_self := !is_self && get_type_param_constraint(c, other.type_param) == info.type_param
				if is_self || is_constrained_to_self {
					for cand in other.candidates {
						if !is_type_assignable_to(c, ct.get_regular_type(&c.store, cand), cov_t) {
							all_compat = false
							break
						}
					}
					if !all_compat {
						break
					}
				}
			}
			prefer_cov = all_compat
		}
	}
	if prefer_cov {
		return cov_t, contra_t
	}
	return contra_t, cov_t
}

@(private = "package", require_results)
_resolve_inference_info :: proc(
	c: ^Checker,
	info: ^Inference_Info,
	sig: ^ct.Signature,
	all_infos: []Inference_Info,
) -> ct.Type_Id {
	res, _ := _resolve_inference_info_with_fallback(c, info, sig, all_infos)
	return res
}

@(private = "file", require_results)
_get_covariant_inference :: proc(
	c: ^Checker,
	info: ^Inference_Info,
	sig: ^ct.Signature,
) -> ct.Type_Id {
	n := len(info.candidates)
	if n == 0 {
		return ct.TYPE_NONE
	}
	preserve_lit := info.is_const_param || info.prefer_literal
	keep_fresh := info.top_level && !info.is_fixed && sig != nil &&
		_is_type_param_top_level_in_return(c, sig, info.type_param)
	widen_lit := !preserve_lit && !keep_fresh

	if n == 1 {
		cand := info.candidates[0]
		if preserve_lit {
			return ct.get_regular_type(&c.store, cand)
		}
		if widen_lit {
			return widen_fresh_type(c, cand)
		}
		return cand
	}

	norm_stack: [8]ct.Type_Id = ---
	normalized, norm_heap := _stack_or_heap_alloc(ct.Type_Id, norm_stack[:], n, c.heap_alloc)
	if len(normalized) != n {
		return info.candidates[0]
	}
	defer if norm_heap {
		delete(normalized, c.heap_alloc)
	}

	for cand, i in info.candidates {
		if preserve_lit {
			normalized[i] = ct.get_regular_type(&c.store, cand)
		} else if widen_lit {
			// Under `strictNullChecks: false`, keep bare `null`/`undefined` unwidened during
			// common-supertype selection so `[undefined, "def"]` resolves to `string` instead of `any`!
			if !c.opts.strict_null_checks && (cand == ct.TYPE_NULL || cand == ct.TYPE_UNDEFINED) {
				normalized[i] = cand
			} else {
				normalized[i] = widen_fresh_type(c, cand)
			}
		} else {
			// Preserve non-widened literals / enum-literal candidates (e.g. `E.A` in `f<T>(x: T): NonNullable<T>`).
			normalized[i] = cand
		}
	}

	// Match tsgo `getCovariantInference`:
	// 1. Priorities that imply combination (`Return_Type`, `Mapped_Type_Constraint`, `Literal_Keyof`)
	//    always produce a union of all candidates.
	PRIORITY_IMPLIES_COMBINATION :: u16(Inference_Priority.Return_Type) |
		u16(Inference_Priority.Mapped_Type_Constraint) |
		u16(Inference_Priority.Literal_Keyof)
	if (info.priority & PRIORITY_IMPLIES_COMBINATION) != 0 {
		u, _ := ct.make_union(&c.store, normalized)
		return u
	}

	// 2. Union fresh object literal candidates together (`unionObjectAndArrayLiteralCandidates`)
	//    before finding the common supertype, so `foo({ a: 1 }, { b: 2 })` yields `{ a: number } | { b: number }`.
	combined, c_err := make([dynamic]ct.Type_Id, 0, n, c.heap_alloc)
	if c_err != nil {
		u, _ := ct.make_union(&c.store, normalized)
		return u
	}
	defer delete(combined)

	fresh_lits, f_err := make([dynamic]ct.Type_Id, 0, n, c.heap_alloc)
	if f_err == nil {
		defer delete(fresh_lits)
		for cand, i in normalized {
			orig := info.candidates[i]
			orig_h := ct.store_header(&c.store, orig)
			// Union fresh object/tuple literals (matching `tsgo` `unionObjectAndArrayLiteralCandidates`)
			// and un-widened fresh literal candidates (when `widen_lit == false`, i.e. top-level return
			// type param), while widened primitive literals (`1`, `""` -> `number`, `string`) go to
			// `_find_common_supertype` instead of forming an unsound `number | string` union!
			is_fresh_obj_or_tup := orig_h != nil &&
				(((orig_h.kind == .Object || orig_h.kind == .Tuple) && (.Fresh_Literal in orig_h.object_flags)) ||
					(!widen_lit && (.Fresh_Literal in orig_h.object_flags)))
			if is_fresh_obj_or_tup {
				_, _ = append(&fresh_lits, cand)
			} else {
				_, _ = append(&combined, cand)
			}
		}
		if len(fresh_lits) > 0 {
			lit_u := fresh_lits[0]
			if len(fresh_lits) > 1 {
				// If every fresh literal candidate is mutually subtype-equivalent to the leftmost
				// candidate (e.g. `{ x: number[] }` and `{ x: any[] }` under `strictNullChecks: false`),
				// keep the leftmost candidate instead of forming an unreduced union that widens to `any`.
				all_mutual := true
				for fi in 1 ..< len(fresh_lits) {
					fc := fresh_lits[fi]
					if fc != lit_u && !(is_type_assignable_to(c, lit_u, fc) && is_type_assignable_to(c, fc, lit_u)) {
						all_mutual = false
						break
					}
				}
				if !all_mutual {
					lit_u, _ = ct.make_union(&c.store, fresh_lits[:])
				}
			}
			_, _ = append(&combined, lit_u)
		}
	} else {
		for cand in normalized {
			_, _ = append(&combined, cand)
		}
	}

	if len(combined) == 1 {
		return combined[0]
	}

	// 3. Separate null/undefined (when strictNullChecks) — including from nullable union candidates
	//    like `undefined | D` paired with `B` (`inferenceOfNullableObjectTypesWithCommonBase.ts`) —
	//    so `[undefined | D, B]` finds common supertype `B` and re-attaches `| undefined` -> `B | undefined`!
	primary, p_err := make([dynamic]ct.Type_Id, 0, len(combined), c.heap_alloc)
	if p_err != nil {
		return combined[0]
	}
	defer delete(primary)
	has_null := false
	has_undef := false
	for cand in combined {
		if cand == ct.TYPE_NULL {
			has_null = true
		} else if cand == ct.TYPE_UNDEFINED {
			has_undef = true
		} else if c.opts.strict_null_checks && ct.store_kind(&c.store, cand) == .Union {
			if u := ct.store_union(&c.store, cand); u != nil && len(u.types) > 1 {
				cand_has_null := false
				cand_has_undef := false
				for m in u.types {
					if m == ct.TYPE_NULL {
						cand_has_null = true
					} else if m == ct.TYPE_UNDEFINED {
						cand_has_undef = true
					}
				}
				if cand_has_null || cand_has_undef {
					if cand_has_null {
						has_null = true
					}
					if cand_has_undef {
						has_undef = true
					}
					if nn, nn_err := ct.get_non_nullable_type(&c.store, cand); nn_err == nil && nn != ct.TYPE_NEVER && nn != ct.TYPE_NONE {
						_, _ = append(&primary, nn)
					}
					continue
				}
			}
			_, _ = append(&primary, cand)
		} else {
			_, _ = append(&primary, cand)
		}
	}
	if len(primary) == 0 {
		if !c.opts.strict_null_checks && widen_lit {
			return ct.TYPE_ANY
		}
		u, _ := ct.make_union(&c.store, combined[:])
		return u
	}

	super := primary[0]
	if len(primary) > 1 {
		if _literal_types_with_same_base_type(c, primary[:]) {
			super, _ = ct.make_union(&c.store, primary[:])
		} else {
			super = _find_common_supertype(c, primary[:])
		}
	}
	if c.opts.strict_null_checks {
		if has_null {
			super, _ = ct.make_union2(&c.store, super, ct.TYPE_NULL)
		}
		if has_undef {
			super, _ = ct.make_union2(&c.store, super, ct.TYPE_UNDEFINED)
		}
	}
	return super
}

@(private = "file", require_results)
_literal_type_base_check :: proc(
	c: ^Checker,
	t: ct.Type_Id,
	common_base: ^ct.Type_Id,
	is_enum_base: ^bool,
	depth: int,
) -> bool {
	if depth >= 4 || t == ct.TYPE_NEVER {
		return true
	}
	h := ct.store_header(&c.store, t)
	if h == nil {
		return false
	}
	if h.kind == .Union {
		u := ct.store_union(&c.store, t)
		if u == nil || len(u.types) == 0 {
			return false
		}
		m_stack: [16]ct.Type_Id = ---
		members, m_heap := _stack_or_heap_copy(u.types, m_stack[:], c.heap_alloc)
		defer if m_heap {
			delete(members, c.heap_alloc)
		}
		if len(members) != len(u.types) {
			return false
		}
		for m in members {
			if !_literal_type_base_check(c, m, common_base, is_enum_base, depth + 1) {
				return false
			}
		}
		return true
	}
	if .Enum_Literal in h.flags {
		if h.symbol == binder.SYMBOL_ID_NONE {
			return false
		}
		enum_base := _enum_member_parent_type(c, t)
		if enum_base == ct.TYPE_NONE {
			return false
		}
		if common_base^ == ct.TYPE_NONE {
			common_base^ = enum_base
			is_enum_base^ = true
		} else if !is_enum_base^ || common_base^ != enum_base {
			return false
		}
		return true
	}
	base := ct.TYPE_NONE
	if .String_Literal in h.flags {
		base = ct.TYPE_STRING
	} else if .Number_Literal in h.flags {
		base = ct.TYPE_NUMBER
	} else if .Boolean_Literal in h.flags {
		base = ct.TYPE_BOOLEAN
	} else if .BigInt_Literal in h.flags {
		base = ct.TYPE_BIGINT
	} else {
		return false
	}
	if common_base^ == ct.TYPE_NONE {
		common_base^ = base
	} else if is_enum_base^ || common_base^ != base {
		return false
	}
	return true
}

@(private = "file", require_results)
_literal_types_with_same_base_type :: proc(c: ^Checker, types: []ct.Type_Id) -> bool {
	common_base := ct.TYPE_NONE
	is_enum_base := false
	for t in types {
		if !_literal_type_base_check(c, t, &common_base, &is_enum_base, 0) {
			return false
		}
	}
	return common_base != ct.TYPE_NONE
}

@(private = "file", require_results)
_enum_member_parent_type :: proc(c: ^Checker, lit_id: ct.Type_Id) -> ct.Type_Id {
	if lit := ct.store_literal(&c.store, lit_id); lit != nil && lit.enum_parent != binder.SYMBOL_ID_NONE {
		return get_declared_type_of_symbol(c, lit.enum_parent)
	}
	h := ct.store_header(&c.store, lit_id)
	if h == nil || h.symbol == binder.SYMBOL_ID_NONE {
		return ct.TYPE_NONE
	}
	sym := binder.get_symbol(c.pb, h.symbol)
	if sym == nil || sym.parent == binder.SYMBOL_ID_NONE {
		return ct.TYPE_NONE
	}
	return get_declared_type_of_symbol(c, sym.parent)
}

@(private = "file", require_results)
_find_common_supertype :: proc(c: ^Checker, types: []ct.Type_Id) -> ct.Type_Id {
	// Match tsgo `getSingleCommonSupertype` / `findLeftmostType`:
	// Return the leftmost type for which no type to its right is a supertype.
	cand := types[0]
	for i in 1 ..< len(types) {
		t := types[i]
		if t != cand && is_type_subtype_of(c, cand, t) && !is_type_subtype_of(c, t, cand) {
			cand = t
		}
	}
	// If `cand` is a supertype of all types, return it immediately.
	all_sub := true
	for t in types {
		if t != cand && !is_type_subtype_of(c, t, cand) {
			all_sub = false
			break
		}
	}
	if all_sub {
		return cand
	}
	// Fallback: leftmost type for which no type to the right is assignable-supertype (matching `isTypeSubtypeOf`).
	return cand
}

@(private = "package", require_results)
_direct_iterable_type_arg :: proc(c: ^Checker, id: ct.Type_Id) -> (ct.Type_Id, bool) {
	h := ct.store_header(&c.store, id)
	if h == nil || h.kind != .Object || (.Reference not_in h.object_flags) {
		return ct.TYPE_NONE, false
	}
	obj := ct.store_object(&c.store, id)
	if obj == nil || obj.target == ct.TYPE_NONE {
		return ct.TYPE_NONE, false
	}
	args := ct.object_type_args(&c.store, obj)
	if len(args) == 0 {
		return ct.TYPE_NONE, false
	}
	th := ct.store_header(&c.store, obj.target)
	if th == nil || th.symbol == binder.SYMBOL_ID_NONE {
		return ct.TYPE_NONE, false
	}
	if !c.globals_cached {
		_ensure_globals_cached(c)
	}
	if c.global_iterable_sym != binder.SYMBOL_ID_NONE &&
		(th.symbol == c.global_iterable_sym || binder.get_canonical_symbol(c.pb, th.symbol) == c.global_iterable_sym) {
		return args[0], true
	}
	return ct.TYPE_NONE, false
}

@(private = "file", require_results)
_get_contravariant_inference :: proc(
	c: ^Checker,
	info: ^Inference_Info,
) -> ct.Type_Id {
	n := len(info.contra_candidates)
	if n == 0 {
		return ct.TYPE_NONE
	}
	if n == 1 {
		return info.contra_candidates[0]
	}

	// Check if one candidate is a common subtype of every other candidate (e.g. `[Base, Sub]` -> `Sub`).
	for cand in info.contra_candidates {
		is_sub_of_all := true
		for other in info.contra_candidates {
			if other != cand && !is_type_subtype_of(c, cand, other) {
				is_sub_of_all = false
				break
			}
		}
		if is_sub_of_all {
			return cand
		}
	}

	// Pure contravariant positions with unrelated candidates -> form canonical intersection!
	inter, _ := ct.make_intersection(&c.store, info.contra_candidates[:])
	return inter
}

// =============================================================================
// Shared Inference Classification Helpers
// =============================================================================

@(private = "package", require_results)
_is_no_infer_type :: proc "contextless" (c: ^Checker, id: ct.Type_Id) -> bool {
	if ct.store_kind(&c.store, id) != .Substitution {
		return false
	}
	sub := ct.store_substitution(&c.store, id)
	return sub != nil && sub.is_no_infer
}

@(private = "package", require_results)
_collect_first_intersection_construct_sigs :: proc(
	c: ^Checker,
	type_id: ct.Type_Id,
	out: ^_Sig_Buf,
) -> bool {
	if ct.store_kind(&c.store, type_id) == .Intersection {
		inter := ct.store_intersection(&c.store, type_id)
		if inter == nil {
			return false
		}
		m_stack: [16]ct.Type_Id = ---
		members, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
		defer if m_heap {
			delete(members, c.heap_alloc)
		}
		for m in members {
			if _collect_first_intersection_construct_sigs(c, m, out) {
				return true
			}
		}
		return false
	}
	before := out.len if !out.is_heap else len(out.heap)
	_collect_signatures_buf(c, type_id, true, out)
	after := out.len if !out.is_heap else len(out.heap)
	return after > before
}

@(private = "package", require_results)
_type_prefers_literal_from_return :: proc(c: ^Checker, id: ct.Type_Id) -> bool {
	if id == ct.TYPE_NONE {
		return false
	}
	f := ct.store_flags(&c.store, id)
	if (f & (ct.TYPE_FLAGS_LITERAL | ct.Type_Flags{.Unique_ES_Symbol, .Template_Literal})) != {} {
		return true
	}
	if ct.store_kind(&c.store, id) == .Union {
		if u := ct.store_union(&c.store, id); u != nil {
			for m in u.types {
				if _type_prefers_literal_from_return(c, m) {
					return true
				}
			}
		}
	}
	return false
}

@(private = "package", require_results)
_type_param_prefers_literal :: proc(c: ^Checker, tp_id: ct.Type_Id) -> bool {
	tp := ct.store_type_param(&c.store, tp_id)
	if tp == nil {
		return false
	}
	if tp.is_const {
		return true
	}
	con := get_type_param_constraint(c, tp_id)
	if con == ct.TYPE_NONE {
		return false
	}
	return _constraint_prefers_lit(c, con)
}

@(private = "file", require_results)
_constraint_prefers_lit :: proc(c: ^Checker, con: ct.Type_Id, depth: int = 0) -> bool {
	if con == ct.TYPE_NONE || depth >= 4 {
		return false
	}
	f := ct.store_flags(&c.store, con)
	lit_mask := ct.TYPE_FLAGS_STRING_LIKE | ct.TYPE_FLAGS_NUMBER_LIKE | ct.TYPE_FLAGS_BIGINT_LIKE |
		ct.TYPE_FLAGS_BOOLEAN_LIKE | ct.TYPE_FLAGS_ES_SYMBOL_LIKE | ct.TYPE_FLAGS_LITERAL |
		ct.Type_Flags{.Enum_Literal, .Unique_ES_Symbol}
	if (f & lit_mask) != {} {
		return true
	}
	#partial switch ct.store_kind(&c.store, con) {
	case .Index:
		return true
	case .Union:
		if u := ct.store_union(&c.store, con); u != nil {
			for m in u.types {
				if _constraint_prefers_lit(c, m, depth + 1) {
					return true
				}
			}
		}
	case .Intersection:
		if inter := ct.store_intersection(&c.store, con); inter != nil {
			for m in inter.types {
				if _constraint_prefers_lit(c, m, depth + 1) {
					return true
				}
			}
		}
	case .Conditional:
		if t_br := get_conditional_true_type(c, con); t_br != ct.TYPE_NONE && t_br != con {
			if _constraint_prefers_lit(c, t_br, depth + 1) {
				return true
			}
		}
		if f_br := get_conditional_false_type(c, con); f_br != ct.TYPE_NONE && f_br != con {
			if _constraint_prefers_lit(c, f_br, depth + 1) {
				return true
			}
		}
	case .Indexed_Access, .Type_Parameter, .Substitution:
		if base := get_base_constraint_type(c, con); base != ct.TYPE_NONE && base != con {
			return _constraint_prefers_lit(c, base, depth + 1)
		}
	case .Object:
		if elem, _, is_arr := get_array_element_type(c, con); is_arr {
			return _constraint_prefers_lit(c, elem, depth + 1)
		}
	case .Tuple:
		if tup := ct.store_tuple(&c.store, con); tup != nil {
			for el in tup.elem_types {
				if _constraint_prefers_lit(c, el, depth + 1) {
					return true
				}
			}
		}
	}
	return false
}

@(private = "package", require_results)
_expr_is_fn_like :: proc "contextless" (expr: ast.Expr) -> bool {
	if expr == nil {
		return false
	}
	inner := ast.expr_without_parens(expr)
	#partial switch _ in inner {
	case ^ast.Arrow_Function_Expr, ^ast.Function_Node:
		return true
	}
	return false
}

@(private = "package", require_results)
_expr_is_unparameterized_call_or_new :: proc "contextless" (expr: ast.Expr, depth: int = 0) -> bool {
	if expr == nil || depth >= 4 {
		return false
	}
	inner := ast.expr_without_parens(expr)
	#partial switch e in inner {
	case ^ast.Call_Expr:
		return e != nil && (e.type_arguments == nil || len(e.type_arguments.params) == 0)
	case ^ast.New_Expr:
		return e != nil && (e.type_arguments == nil || len(e.type_arguments.params) == 0)
	case ^ast.Await_Expr:
		return e != nil && _expr_is_unparameterized_call_or_new(e.argument, depth + 1)
	case ^ast.Conditional_Expr:
		return e != nil && (_expr_is_unparameterized_call_or_new(e.consequent, depth + 1) || _expr_is_unparameterized_call_or_new(e.alternate, depth + 1))
	case ^ast.Logical_Expr:
		return e != nil && (_expr_is_unparameterized_call_or_new(e.left, depth + 1) || _expr_is_unparameterized_call_or_new(e.right, depth + 1))
	}
	return false
}

@(private = "package", require_results)
_expr_is_call_with_contextual_arg :: proc "contextless" (expr: ast.Expr, depth: int = 0) -> bool {
	if expr == nil || depth >= 4 {
		return false
	}
	inner := ast.expr_without_parens(expr)
	#partial switch e in inner {
	case ^ast.Await_Expr:
		return e != nil && _expr_is_call_with_contextual_arg(e.argument, depth + 1)
	case ^ast.Call_Expr:
		if e == nil {
			return false
		}
		for arg in e.arguments {
			if sub, ok := ast.argument_as_expr(arg); ok && sub != nil {
				if _is_context_sensitive_expr(sub) || _expr_is_fn_like(sub) || _expr_is_compound_literal(sub) ||
					_expr_is_call_with_contextual_arg(sub, depth + 1) {
					return true
				}
			}
		}
	}
	return false
}

@(private = "package", require_results)
_expr_is_compound_literal :: proc "contextless" (expr: ast.Expr) -> bool {
	if expr == nil {
		return false
	}
	inner := ast.expr_without_parens(expr)
	#partial switch e in inner {
	case ^ast.Object_Expr, ^ast.Array_Expr:
		return true
	case ^ast.Conditional_Expr:
		return e != nil && (_expr_is_compound_literal(e.consequent) || _expr_is_compound_literal(e.alternate))
	case ^ast.Logical_Expr:
		return e != nil && (_expr_is_compound_literal(e.left) || _expr_is_compound_literal(e.right))
	}
	return false
}

@(private = "package", require_results)
_expr_is_empty_compound_literal :: proc "contextless" (expr: ast.Expr) -> bool {
	if expr == nil {
		return false
	}
	inner := ast.expr_without_parens(expr)
	#partial switch e in inner {
	case ^ast.Array_Expr:
		return e != nil && len(e.elements) == 0
	case ^ast.Object_Expr:
		return e != nil && len(e.properties) == 0
	}
	return false
}

@(private = "package", require_results)
_expr_is_empty_object_literal :: proc "contextless" (expr: ast.Expr) -> bool {
	if expr == nil {
		return false
	}
	inner := ast.expr_without_parens(expr)
	if obj, ok := inner.(^ast.Object_Expr); ok && obj != nil {
		return len(obj.properties) == 0
	}
	return false
}

@(private = "package", require_results)
_type_mentions_target_tp :: proc(c: ^Checker, id, target_tp: ct.Type_Id, depth: int) -> bool {
	if depth >= 6 || id < ct.TYPE_FIRST_DYNAMIC || target_tp == ct.TYPE_NONE {
		return false
	}
	if id == target_tp {
		return true
	}
	if depth == 0 && !could_contain_type_variables(c, id) {
		return false
	}
	#partial switch ct.store_kind(&c.store, id) {
	case .Union:
		if u := ct.store_union(&c.store, id); u != nil {
			for m in u.types {
				if _type_mentions_target_tp(c, m, target_tp, depth + 1) {
					return true
				}
			}
		}
	case .Intersection:
		if inter := ct.store_intersection(&c.store, id); inter != nil {
			for m in inter.types {
				if _type_mentions_target_tp(c, m, target_tp, depth + 1) {
					return true
				}
			}
		}
	case .Tuple:
		if tup := ct.store_tuple(&c.store, id); tup != nil {
			for el in tup.elem_types {
				if _type_mentions_target_tp(c, el, target_tp, depth + 1) {
					return true
				}
			}
		}
	case .Object:
		if obj := ct.store_object(&c.store, id); obj != nil {
			for ta in ct.object_type_args(&c.store, obj) {
				if _type_mentions_target_tp(c, ta, target_tp, depth + 1) {
					return true
				}
			}
			if h := ct.store_header(&c.store, id); h != nil && (.Reference not_in h.object_flags) {
				if (.Instantiated in h.object_flags) && (.Members_Resolved not_in h.object_flags) && obj.target != ct.TYPE_NONE {
					target := obj.target
					ensure_object_members_resolved(c, target)
					if tobj := ct.store_object(&c.store, target); tobj != nil && len(ct.object_call_sigs(&c.store, tobj)) > 0 {
						ensure_object_members_resolved(c, id)
						obj = ct.store_object(&c.store, id)
					}
				}
				if obj != nil {
					for sid in ct.object_call_sigs(&c.store, obj) {
						if sig := ct.store_signature(&c.store, sid); sig != nil {
							if _type_mentions_target_tp(c, sig.return_type, target_tp, depth + 1) {
								return true
							}
							for prm in sig.params {
								if _type_mentions_target_tp(c, prm.type_id, target_tp, depth + 1) {
									return true
								}
							}
						}
					}
				}
			}
		}
	case .Substitution:
		if sub := ct.store_substitution(&c.store, id); sub != nil {
			return _type_mentions_target_tp(c, sub.base_type, target_tp, depth + 1) ||
				_type_mentions_target_tp(c, sub.constraint, target_tp, depth + 1)
		}
	case .Index:
		if idx := ct.store_index_type(&c.store, id); idx != nil {
			return _type_mentions_target_tp(c, idx.target, target_tp, depth + 1)
		}
	case .Indexed_Access:
		if ia := ct.store_indexed_access(&c.store, id); ia != nil {
			return _type_mentions_target_tp(c, ia.object_type, target_tp, depth + 1) ||
				_type_mentions_target_tp(c, ia.index_type, target_tp, depth + 1)
		}
	case .Mapped:
		if md := ct.store_mapped(&c.store, id); md != nil {
			if md.resolved_object != ct.TYPE_NONE && md.resolved_object != id {
				return _type_mentions_target_tp(c, md.resolved_object, target_tp, depth + 1)
			}
			if _type_mentions_target_tp(c, md.constraint_type, target_tp, depth + 1) ||
				_type_mentions_target_tp(c, md.name_type, target_tp, depth + 1) ||
				_type_mentions_target_tp(c, md.template_type, target_tp, depth + 1) {
				return true
			}
			if md.mapper != ct.MAPPER_ID_NONE && _mapper_targets_mention_tp(c, md.mapper, target_tp, depth + 1) {
				return true
			}
		}
	case .Conditional:
		if cd := ct.store_conditional(&c.store, id); cd != nil {
			if _type_mentions_target_tp(c, cd.check_type, target_tp, depth + 1) ||
				_type_mentions_target_tp(c, cd.extends_type, target_tp, depth + 1) ||
				_type_mentions_target_tp(c, cd.true_type, target_tp, depth + 1) ||
				_type_mentions_target_tp(c, cd.false_type, target_tp, depth + 1) {
				return true
			}
			if cd.mapper != ct.MAPPER_ID_NONE && _mapper_targets_mention_tp(c, cd.mapper, target_tp, depth + 1) {
				return true
			}
		}
	}
	return false
}

@(private = "file", require_results)
_mapper_targets_mention_tp :: proc(c: ^Checker, mapper_id: ct.Mapper_Id, target_tp: ct.Type_Id, depth: int) -> bool {
	if depth >= 6 || mapper_id == ct.MAPPER_ID_NONE || target_tp == ct.TYPE_NONE {
		return false
	}
	m := ct.store_mapper(&c.store, mapper_id)
	if m == nil {
		return false
	}
	switch m.kind {
	case .Identity:
		return false
	case .Simple:
		return _type_mentions_target_tp(c, ct.Type_Id(m.b), target_tp, depth + 1)
	case .Array:
		targets := ct.store_type_list(&c.store, ct.Type_List_Id(m.b))
		for t in targets {
			if _type_mentions_target_tp(c, t, target_tp, depth + 1) {
				return true
			}
		}
		return false
	case .Merged, .Composite:
		return _mapper_targets_mention_tp(c, ct.Mapper_Id(m.a), target_tp, depth + 1) ||
			_mapper_targets_mention_tp(c, ct.Mapper_Id(m.b), target_tp, depth + 1)
	}
	return false
}

@(private = "package", require_results)
_return_context_has_literal_or_tuple :: proc(c: ^Checker, id: ct.Type_Id, depth: int) -> bool {
	if id == ct.TYPE_NONE || depth >= 6 {
		return false
	}
	f := ct.store_flags(&c.store, id)
	if (.Enum_Literal not_in f) &&
		(f & (ct.TYPE_FLAGS_LITERAL | ct.Type_Flags{.Unique_ES_Symbol, .Template_Literal, .String_Mapping})) != {} {
		return true
	}
	#partial switch ct.store_kind(&c.store, id) {
	case .Tuple:
		return true
	case .Mapped:
		if md_ptr := ct.store_mapped(&c.store, id); md_ptr != nil {
			md := md_ptr^
			if md.resolved_object != ct.TYPE_NONE && md.resolved_object != id {
				return _return_context_has_literal_or_tuple(c, md.resolved_object, depth + 1)
			}
			// Unwrap lazy/deferred mapped types (`Readonly<{...}>`, `Omit<...>`, `Partial<...>`)
			// so contextual return literals inside homomorphic targets or templates are preserved.
			checked_any := false
			if idx := ct.store_index_type(&c.store, md.constraint_type); idx != nil {
				tgt := instantiate_type(c, idx.target, md.mapper) if md.mapper != ct.MAPPER_ID_NONE else idx.target
				if tgt != ct.TYPE_NONE && tgt != id {
					checked_any = true
					if _return_context_has_literal_or_tuple(c, tgt, depth + 1) {
						return true
					}
				}
			}
			if md.template_type != ct.TYPE_NONE {
				tpl := instantiate_type(c, md.template_type, md.mapper) if md.mapper != ct.MAPPER_ID_NONE else md.template_type
				if tpl != ct.TYPE_NONE && tpl != id {
					checked_any = true
					if _return_context_has_literal_or_tuple(c, tpl, depth + 1) {
						return true
					}
				}
			}
			return !checked_any
		}
		return true
	case .Indexed_Access, .Type_Parameter, .Substitution:
		base := get_base_constraint_type(c, id)
		if base != ct.TYPE_NONE && base != id {
			return _return_context_has_literal_or_tuple(c, base, depth + 1)
		}
	case .Conditional:
		if t_br := get_conditional_true_type(c, id); t_br != ct.TYPE_NONE && t_br != id {
			if _return_context_has_literal_or_tuple(c, t_br, depth + 1) {
				return true
			}
		}
		if f_br := get_conditional_false_type(c, id); f_br != ct.TYPE_NONE && f_br != id {
			if _return_context_has_literal_or_tuple(c, f_br, depth + 1) {
				return true
			}
		}
	case .Object:
		if elem, _, is_arr := get_array_element_type(c, id); is_arr {
			return _return_context_has_literal_or_tuple(c, elem, depth + 1)
		}
		if h := ct.store_header(&c.store, id); h != nil && (.Reference in h.object_flags) {
			if obj_r := ct.store_object(&c.store, id); obj_r != nil {
				ta_n := len(ct.object_type_args(&c.store, obj_r))
				for i in 0 ..< ta_n {
					ta := ct.object_type_args(&c.store, ct.store_object(&c.store, id))[i]
					if _return_context_has_literal_or_tuple(c, ta, depth + 1) {
						return true
					}
				}
			}
		}
		ensure_object_members_resolved(c, id)
		obj := ct.store_object(&c.store, id)
		if obj == nil {
			return false
		}
		prop_n := len(ct.object_props(&c.store, obj))
		if prop_n > 32 {
			prop_n = 32
		}
		for i in 0 ..< prop_n {
			pt := ct.object_props(&c.store, ct.store_object(&c.store, id))[i].type_id
			if _return_context_has_literal_or_tuple(c, pt, depth + 1) {
				return true
			}
		}
		idx_n := len(ct.object_index_infos(&c.store, ct.store_object(&c.store, id)))
		for i in 0 ..< idx_n {
			vt := ct.object_index_infos(&c.store, ct.store_object(&c.store, id))[i].value_type
			if _return_context_has_literal_or_tuple(c, vt, depth + 1) {
				return true
			}
		}
	case .Union:
		u := ct.store_union(&c.store, id)
		if u == nil {
			return false
		}
		n := len(u.types)
		for i in 0 ..< n {
			m := ct.store_union(&c.store, id).types[i]
			if _return_context_has_literal_or_tuple(c, m, depth + 1) {
				return true
			}
		}
	case .Intersection:
		inter := ct.store_intersection(&c.store, id)
		if inter == nil {
			return false
		}
		n := len(inter.types)
		for i in 0 ..< n {
			m := ct.store_intersection(&c.store, id).types[i]
			if _return_context_has_literal_or_tuple(c, m, depth + 1) {
				return true
			}
		}
	}
	return false
}

@(private = "file", require_results)
_type_has_tuple_constituent :: proc(c: ^Checker, id: ct.Type_Id) -> bool {
	k := ct.store_kind(&c.store, id)
	if k == .Tuple {
		return true
	}
	if k == .Union {
		if u := ct.store_union(&c.store, id); u != nil {
			for m in u.types {
				if ct.store_kind(&c.store, m) == .Tuple {
					return true
				}
			}
		}
	}
	return false
}

@(private = "file", require_results)
_object_has_unit_literal_prop :: proc(c: ^Checker, id: ct.Type_Id) -> bool {
	h := ct.store_header(&c.store, id)
	if h == nil || h.kind != .Object || (.Members_Resolved not_in h.object_flags) {
		return false
	}
	obj := ct.store_object(&c.store, id)
	if obj == nil {
		return false
	}
	for p in ct.object_props(&c.store, obj) {
		if (.Optional not_in p.flags) && (ct.store_flags(&c.store, p.type_id) & ct.TYPE_FLAGS_UNIT) != {} {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_callable_has_literal_preferring_return :: proc(c: ^Checker, pt: ct.Type_Id, tparams: []ct.Type_Id) -> bool {
	h := ct.store_header(&c.store, pt)
	if h == nil || h.kind != .Object {
		return false
	}
	if (.Reference in h.object_flags) && (.Members_Resolved not_in h.object_flags) {
		if ref_obj := ct.store_object(&c.store, pt); ref_obj != nil && ref_obj.target != ct.TYPE_NONE {
			ensure_object_members_resolved(c, ref_obj.target)
			if tobj := ct.store_object(&c.store, ref_obj.target); tobj != nil && len(ct.object_call_sigs(&c.store, tobj)) == 0 {
				return false
			}
		}
	}
	ensure_object_members_resolved(c, pt)
	obj := ct.store_object(&c.store, pt)
	obj_calls := ct.object_call_sigs(&c.store, obj)
	if obj == nil || len(obj_calls) == 0 {
		return false
	}
	sigs_stack: [8]ct.Sig_Id = ---
	call_sigs, sigs_heap := _stack_or_heap_copy(obj_calls, sigs_stack[:], c.heap_alloc)
	defer if sigs_heap {
		delete(call_sigs, c.heap_alloc)
	}
	for sid in call_sigs {
		sig := ct.store_signature(&c.store, sid)
		if sig == nil || sig.return_type == ct.TYPE_NONE {
			continue
		}
		rt := sig.return_type
		if _context_prefers_literal(c, rt) || _type_has_tuple_constituent(c, rt) {
			return true
		}
		if ct.store_kind(&c.store, rt) == .Type_Parameter {
			if con := get_type_param_constraint(c, rt); con != ct.TYPE_NONE && _type_has_tuple_constituent(c, con) {
				return true
			}
		}
		for tp in tparams {
			if rt == tp && _type_param_prefers_literal(c, tp) {
				return true
			}
		}
	}
	return false
}

// Determine contextual type passed to `check_expr` in Pass 1:
//   - If `pt` is a Tuple (e.g. `[...T]`) or union containing a Tuple, or a Type_Parameter
//     constrained to a Tuple / union containing a Tuple (e.g. `Promise.all<T extends readonly unknown[] | []>`),
//     pass the tuple hint so array literals like `[1, 2]` evaluate as tuples instead of arrays!
//   - If `pt` is or directly wraps a literal-preferring type parameter (or Template_Literal),
//     or is a callable whose return type prefers literals, pass `pt`!
@(private = "file", require_results)
_extract_lit_array_constituent :: proc(c: ^Checker, id: ct.Type_Id, depth: int = 0) -> ct.Type_Id {
	if id == ct.TYPE_NONE || depth >= 4 {
		return ct.TYPE_NONE
	}
	if elem, _, is_arr := get_array_element_type(c, id); is_arr {
		if _constraint_prefers_lit(c, elem, 0) {
			return id
		}
		return ct.TYPE_NONE
	}
	if ct.store_kind(&c.store, id) == .Union {
		if u := ct.store_union(&c.store, id); u != nil {
			for m in u.types {
				if arr := _extract_lit_array_constituent(c, m, depth + 1); arr != ct.TYPE_NONE {
					return arr
				}
			}
		}
	}
	return ct.TYPE_NONE
}

@(private = "package", require_results)
_pass1_arg_context :: proc(c: ^Checker, pt: ct.Type_Id, tparams: []ct.Type_Id, arg_expr: ast.Expr = nil) -> ct.Type_Id {
	if pt == ct.TYPE_NONE {
		return ct.TYPE_NONE
	}
	inner_arg: ast.Expr = nil
	if arg_expr != nil {
		inner_arg = ast.expr_without_parens(arg_expr)
		#partial switch _ in inner_arg {
		case ^ast.Ident_Ref, ^ast.Static_Member_Expr, ^ast.This_Expr, ^ast.Binary_Expr:
			return ct.TYPE_NONE
		}
	}
	k := ct.store_kind(&c.store, pt)
	if k == .Tuple || k == .Template_Literal || k == .String_Mapping {
		return pt
	}
	if elem, _, is_arr := get_array_element_type(c, pt); is_arr && _type_has_tuple_constituent(c, elem) {
		return pt
	}
	if iter_el, is_iter := _direct_iterable_type_arg(c, pt); is_iter && _type_has_tuple_constituent(c, iter_el) {
		return pt
	}
	if k == .Type_Parameter {
		if con := get_type_param_constraint(c, pt); con != ct.TYPE_NONE {
			if _type_has_tuple_constituent(c, con) {
				return con
			}
			// For an array literal passed to `TE extends TableExpression | readonly TableExpression[]`,
			// return the array constituent directly so `check_array_expr` extracts the array element
			// contextual type (rather than stopping on string literal `[number]: string`) and preserves
			// string/template/object literals inside the array!
			if inner_arg != nil {
				if _, is_arr_lit := inner_arg.(^ast.Array_Expr); is_arr_lit {
					if arr_con := _extract_lit_array_constituent(c, con); arr_con != ct.TYPE_NONE {
						return arr_con
					}
				}
			}
			// E.g. `Object.freeze<T extends { [idx: string]: U | ... }, U extends string | number | ...>(o: T)`
			// or `test1<T extends { str: ("a" | "b")[] } & { [k: string]: any[] }>(arg: T)`:
			// flow `con` so object literal values get contextual literal typing!
			if inner_arg != nil {
				if _, is_obj_lit := inner_arg.(^ast.Object_Expr); is_obj_lit {
					if _type_contains_lit_preferring_tparam(c, con, tparams, 0) ||
						_return_context_has_literal_or_tuple(c, con, 0) {
						return con
					}
				}
			}
		}
	}
	has_lit_tp := false
	for tp in tparams {
		if _type_param_prefers_literal(c, tp) {
			has_lit_tp = true
			if pt == tp {
				return pt
			}
			if elem, _, is_arr := get_array_element_type(c, pt); is_arr && elem == tp {
				return pt
			}
		}
	}
	if has_lit_tp && _type_contains_lit_preferring_tparam(c, pt, tparams, 0) {
		if !_is_call_expr_with_non_lit_tparam_ctx(c, inner_arg, pt, tparams) {
			return pt
		}
	}
	if k == .Object && _callable_has_literal_preferring_return(c, pt, tparams) {
		return pt
	}
	if k == .Union {
		if u := ct.store_union(&c.store, pt); u != nil {
			check_discrim := arg_expr == nil
			if !check_discrim && inner_arg != nil {
				#partial switch _ in inner_arg {
				case ^ast.Object_Expr, ^ast.Conditional_Expr, ^ast.Logical_Expr, ^ast.Paren_Expr:
					check_discrim = true
				}
			}
			has_discrim_obj := 0
			for m in u.types {
				mk := ct.store_kind(&c.store, m)
				if mk == .Tuple || mk == .Template_Literal || (mk == .Object && _callable_has_literal_preferring_return(c, m, tparams)) {
					return pt
				}
				if elem, _, is_arr := get_array_element_type(c, m); is_arr && _type_has_tuple_constituent(c, elem) {
					return pt
				}
				if iter_el, is_iter := _direct_iterable_type_arg(c, m); is_iter && _type_has_tuple_constituent(c, iter_el) {
					return pt
				}
				if check_discrim && mk == .Object && _object_has_unit_literal_prop(c, m) {
					has_discrim_obj += 1
				}
			}
			// Discriminated union parameter (e.g. `{ kind: 'a', data: T } | { kind: 'b', data: T[] }`):
			// flow `pt` into Pass 1 so object literal discriminant properties keep literal types
			// instead of widening to `string`!
			if has_discrim_obj >= 2 {
				return pt
			}
		}
	}
	// Flow `pt` into compound arguments containing a `<const T>` type parameter (e.g. `{ tag: T; items: number[] }`
	// or `T[]`) so `check_expr` activates `in_const_context` ONLY on the exact sub-expressions whose contextual
	// type is `const T`, without over-propagating `readonly` onto sibling mutable arrays/objects!
	for tp in tparams {
		if tpd := ct.store_type_param(&c.store, tp); tpd != nil && tpd.is_const {
			if _type_contains_const_tparam(c, pt, tparams, 0) {
				return pt
			}
			break
		}
	}
	return ct.TYPE_NONE
}

@(private = "file", require_results)
_is_call_expr_with_non_lit_tparam_ctx :: proc(
	c: ^Checker,
	inner_arg: ast.Expr,
	pt: ct.Type_Id,
	tparams: []ct.Type_Id,
) -> bool {
	if inner_arg == nil {
		return false
	}
	#partial switch _ in inner_arg {
	case ^ast.Call_Expr, ^ast.New_Expr:
	case:
		return false
	}
	// Never flow an outer parameter type containing an unconstrained/non-literal-preferring
	// formal type parameter (e.g. `StateCreator<T, [], Mos>`) into a nested call argument in Pass 1:
	// the inner call's Pass 0 would capture the outer formal `T` and permanently cache it!
	for tp in tparams {
		if !_type_param_prefers_literal(c, tp) && _type_mentions_target_tp(c, pt, tp, 0) {
			return true
		}
	}
	return false
}

@(private = "package", require_results)
_try_infer_from_same_alias_origin :: proc(
	c: ^Checker,
	state: ^Inference_State,
	source, target: ct.Type_Id,
) -> bool {
	s_asym, s_aargs, s_aok := _alias_origin_get(&c.variance_cache, source)
	if !s_aok || len(s_aargs) == 0 {
		return false
	}
	t_asym, t_aargs, t_aok := _alias_origin_get(&c.variance_cache, target)
	if !t_aok || s_asym != t_asym || len(s_aargs) != len(t_aargs) {
		return false
	}
	n := len(s_aargs)
	s_stack: [8]ct.Type_Id = ---
	t_stack: [8]ct.Type_Id = ---
	s_args, s_heap := _stack_or_heap_copy(s_aargs, s_stack[:], c.heap_alloc)
	t_args, t_heap := _stack_or_heap_copy(t_aargs, t_stack[:], c.heap_alloc)
	defer {
		if s_heap {
			delete(s_args, c.heap_alloc)
		}
		if t_heap {
			delete(t_args, c.heap_alloc)
		}
	}
	if len(s_args) != n || len(t_args) != n {
		return false
	}

	needed_mask: u64 = 0
	for i in 0 ..< n {
		if could_contain_type_variables(c, t_args[i]) {
			if i < 64 {
				needed_mask |= (u64(1) << uint(i))
			} else {
				needed_mask = ~u64(0)
			}
		}
	}
	if needed_mask == 0 {
		return false
	}

	variances, _ := _get_alias_type_param_variances_ex(c, t_asym, needed_mask)
	if len(variances) < n {
		return false
	}

	skipped_unknown := false
	inferred_any := false
	for i in 0 ..< n {
		if i < 64 && (needed_mask & (u64(1) << uint(i))) == 0 {
			continue
		}
		if s_args[i] == ct.TYPE_UNKNOWN {
			skipped_unknown = true
			continue
		}
		vf := variances[i]
		is_unreliable := (.Unmeasurable in vf) || (.Unreliable in vf)
		base_v := vf & VARIANCE_MASK_BASE
		save_c := state.contravariant
		save_b := state.bivariant
		if !is_unreliable {
			if base_v == {.Contravariant} {
				state.contravariant = !state.contravariant
			} else if base_v == {} {
				state.bivariant = true
			}
		}
		_infer_from_types(c, state, s_args[i], t_args[i])
		state.contravariant = save_c
		state.bivariant = save_b
		inferred_any = true
	}
	return inferred_any
}

// =============================================================================
// Generic Type-Alias Origin Propagation (Supports Intersection/Union/Tuple Aliases)
// =============================================================================
//
// `variance.odin`'s global `alias_origins` intentionally skips `.Intersection`/`.Union`/`.Tuple`
// structurally interned singletons to avoid cross-file aliasing. For call-site top-down Pass 0
// contextual return inference and bottom-up Pass 1 argument inference on generic type aliases
// (e.g. `StateCreator<T, Mis, Mos, U> = ((...) => U) & { $$storeMutators?: Mos }`), we resolve
// alias type arguments directly from the signature/declaration AST using zero-allocation
// thread-local call-scoped stacks/rings keyed by `(file_id, span)`.

@(private = "file")
_ALIAS_ORIGIN_MAX_ARGS :: 8
@(private = "file")
_CTX_ALIAS_STACK_CAP :: 32
@(private = "file")
_RET_ALIAS_RING_CAP :: 32

@(private = "package")
_Call_Alias_Entry :: struct {
	checker:   ^Checker,
	file_id:   binder.File_Id,
	span:      sp.Span,
	ret_type:  ct.Type_Id,
	alias_sym: binder.Symbol_Id,
	args:      [_ALIAS_ORIGIN_MAX_ARGS]ct.Type_Id,
	arg_count: u8,
}

@(thread_local)
_ctx_alias_stack: [_CTX_ALIAS_STACK_CAP]_Call_Alias_Entry
@(thread_local)
_ctx_alias_depth: int

@(thread_local)
_ret_alias_ring: [_RET_ALIAS_RING_CAP]_Call_Alias_Entry
@(thread_local)
_ret_alias_ring_next: int

@(private = "package", require_results)
_ctx_alias_find :: proc "contextless" (c: ^Checker, file_id: binder.File_Id, span: sp.Span) -> (_Call_Alias_Entry, bool) {
	if _ctx_alias_depth <= 0 || span.end == 0 {
		return {}, false
	}
	for i := _ctx_alias_depth - 1; i >= 0; i -= 1 {
		e := _ctx_alias_stack[i]
		if e.checker == c && e.file_id == file_id && e.span == span {
			return e, true
		}
	}
	return {}, false
}

@(private = "package")
_ctx_alias_pop :: proc "contextless" () {
	if _ctx_alias_depth > 0 {
		_ctx_alias_depth -= 1
	}
}

@(private = "package", require_results)
_ret_alias_find :: proc "contextless" (c: ^Checker, file_id: binder.File_Id, span: sp.Span, ret_type: ct.Type_Id) -> (_Call_Alias_Entry, bool) {
	if span.end == 0 || ret_type == ct.TYPE_NONE {
		return {}, false
	}
	for i in 0 ..< _RET_ALIAS_RING_CAP {
		idx := (_ret_alias_ring_next - 1 - i + _RET_ALIAS_RING_CAP * 2) % _RET_ALIAS_RING_CAP
		e := _ret_alias_ring[idx]
		if e.alias_sym == binder.SYMBOL_ID_NONE {
			break
		}
		if e.checker == c && e.file_id == file_id && e.span == span && e.ret_type == ret_type {
			return e, true
		}
	}
	return {}, false
}

@(private = "package")
_record_call_return_alias_origin :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	call_span: sp.Span,
	ret_type: ct.Type_Id,
	orig_sig: ^ct.Signature,
	inst_mapper: ct.Mapper_Id,
) {
	if c == nil || c.pb == nil || orig_sig == nil || orig_sig.decl == binder.NODE_REF_NONE ||
		call_span.end == 0 || ret_type < ct.TYPE_FIRST_DYNAMIC {
		return
	}
	_, decl_ret, decl_file := _sig_decl_param_and_ret_ast(c, orig_sig.decl)
	if decl_ret == nil || !_ast_is_generic_type_ref(decl_ret) {
		return
	}
	eff_mapper := _build_sig_decl_mapper(c, orig_sig, inst_mapper)
	asym, args, n, ok := _resolve_type_ref_alias_args_buf(c, decl_file, decl_ret, eff_mapper)
	if !ok || n == 0 {
		return
	}
	_ret_alias_ring[_ret_alias_ring_next] = _Call_Alias_Entry{
		checker   = c,
		file_id   = file_id,
		span      = call_span,
		ret_type  = ret_type,
		alias_sym = asym,
		args      = args,
		arg_count = u8(n),
	}
	_ret_alias_ring_next = (_ret_alias_ring_next + 1) % _RET_ALIAS_RING_CAP
}

@(private = "file", require_results)
_sig_decl_param_and_ret_ast :: proc(
	c: ^Checker,
	decl: binder.Node_Ref,
) -> (decl_params: ^ast.Formal_Parameters, decl_ret: ast.Ts_Type, decl_file: binder.File_Id) {
	if c == nil || c.pb == nil || decl == binder.NODE_REF_NONE {
		return nil, nil, binder.FILE_ID_NONE
	}
	decl_file = decl.file
	f := binder.get_file(c.pb, decl_file)
	if f == nil || int(decl.node) >= len(f.nodes) {
		return nil, nil, binder.FILE_ID_NONE
	}
	#partial switch n in f.nodes[decl.node] {
	case ^ast.Ts_Call_Signature_Declaration:
		if n != nil {
			return n.params, n.return_type, decl_file
		}
	case ^ast.Ts_Function_Type:
		if n != nil {
			return n.params, n.return_type, decl_file
		}
	case ^ast.Ts_Method_Signature:
		if n != nil {
			return n.params, n.return_type, decl_file
		}
	case ^ast.Function_Node:
		if n != nil {
			return n.params, n.return_type, decl_file
		}
	}
	return nil, nil, binder.FILE_ID_NONE
}

@(private = "file", require_results)
_sig_decl_type_params_ast :: proc(
	c: ^Checker,
	decl: binder.Node_Ref,
) -> (tp_list: ^ast.Ts_Type_Parameter_Declaration, decl_file: binder.File_Id) {
	if c == nil || c.pb == nil || decl == binder.NODE_REF_NONE {
		return nil, binder.FILE_ID_NONE
	}
	decl_file = decl.file
	f := binder.get_file(c.pb, decl_file)
	if f == nil || int(decl.node) >= len(f.nodes) {
		return nil, binder.FILE_ID_NONE
	}
	#partial switch n in f.nodes[decl.node] {
	case ^ast.Ts_Call_Signature_Declaration:
		if n != nil {
			return n.type_parameters, decl_file
		}
	case ^ast.Ts_Function_Type:
		if n != nil {
			return n.type_parameters, decl_file
		}
	case ^ast.Ts_Method_Signature:
		if n != nil {
			return n.type_parameters, decl_file
		}
	case ^ast.Function_Node:
		if n != nil {
			return n.type_parameters, decl_file
		}
	}
	return nil, binder.FILE_ID_NONE
}

@(private = "file", require_results)
_recover_enclosing_alias_mapper :: proc(
	c: ^Checker,
	sig: ^ct.Signature,
	sm_local: ct.Mapper_Id,
) -> ct.Mapper_Id {
	if c == nil || c.pb == nil || sig == nil || sig.decl == binder.NODE_REF_NONE {
		return ct.MAPPER_ID_NONE
	}
	f := binder.get_file(c.pb, sig.decl.file)
	if f == nil || int(sig.decl.node) >= len(f.parents) {
		return ct.MAPPER_ID_NONE
	}
	ta_decl: ^ast.Ts_Type_Alias_Declaration = nil
	cur := f.parents[sig.decl.node]
	for step := 0; cur != syntax.NODE_ID_NONE && int(cur) < len(f.nodes) && step < 8; step += 1 {
		if ta, is_ta := f.nodes[cur].(^ast.Ts_Type_Alias_Declaration); is_ta && ta != nil {
			ta_decl = ta
			break
		}
		if int(cur) >= len(f.parents) {
			break
		}
		cur = f.parents[cur]
	}
	if ta_decl == nil || ta_decl.type_parameters == nil || len(ta_decl.type_parameters.params) == 0 {
		return ct.MAPPER_ID_NONE
	}

	saved_diags := c.diags
	c.diags = nil
	defer c.diags = saved_diags

	tp_stack: [8]ct.Type_Id = ---
	outer_tps, tp_heap := _resolve_type_param_list_buf(c, sig.decl.file, ta_decl.type_parameters, tp_stack[:])
	if len(outer_tps) == 0 {
		if tp_heap {
			delete(outer_tps, c.heap_alloc)
		}
		return ct.MAPPER_ID_NONE
	}
	defer if tp_heap {
		delete(outer_tps, c.heap_alloc)
	}

	infos_stack: [8]Inference_Info
	infos: []Inference_Info
	infos_heap := false
	if len(outer_tps) <= len(infos_stack) {
		infos = infos_stack[:len(outer_tps)]
	} else if buf, err := make([]Inference_Info, len(outer_tps), c.heap_alloc); err == nil {
		infos = buf
		infos_heap = true
	} else {
		return ct.MAPPER_ID_NONE
	}
	defer {
		for &info in infos {
			if info.candidates.allocator.procedure != nil {
				delete(info.candidates)
			}
			if info.contra_candidates.allocator.procedure != nil {
				delete(info.contra_candidates)
			}
		}
		if infos_heap {
			delete(infos, c.heap_alloc)
		}
	}
	for tp, i in outer_tps {
		infos[i] = Inference_Info{
			type_param = tp,
			priority   = INFERENCE_PRIORITY_MAX,
			top_level  = true,
		}
	}

	if decl_tp_ast, decl_file := _sig_decl_type_params_ast(c, sig.decl); decl_tp_ast != nil {
		n_local := min(len(sig.type_params), len(decl_tp_ast.params))
		for i in 0 ..< n_local {
			tpd := ct.store_type_param(&c.store, sig.type_params[i])
			if tpd == nil {
				continue
			}
			ast_tp := decl_tp_ast.params[i]
			if ast_tp.default_type != nil && tpd.default_type != ct.TYPE_NONE {
				raw_def := get_type_from_type_node(c, decl_file, ast_tp.default_type)
				if sm_local != ct.MAPPER_ID_NONE {
					raw_def = instantiate_type(c, raw_def, sm_local)
				}
				_infer_types_entry(c, infos, tpd.default_type, raw_def, u16(Inference_Priority.Direct), false)
			}
			if ast_tp.constraint != nil && tpd.constraint != ct.TYPE_NONE {
				raw_con := get_type_from_type_node(c, decl_file, ast_tp.constraint)
				if sm_local != ct.MAPPER_ID_NONE {
					raw_con = instantiate_type(c, raw_con, sm_local)
				}
				_infer_types_entry(c, infos, tpd.constraint, raw_con, u16(Inference_Priority.Direct), false)
			}
		}
	}
	decl_params, decl_ret, decl_file := _sig_decl_param_and_ret_ast(c, sig.decl)
	if decl_ret != nil && sig.return_type != ct.TYPE_NONE {
		raw_ret := get_type_from_type_node(c, decl_file, decl_ret)
		if sm_local != ct.MAPPER_ID_NONE {
			raw_ret = instantiate_type(c, raw_ret, sm_local)
		}
		_infer_types_entry(c, infos, sig.return_type, raw_ret, u16(Inference_Priority.Direct), false)
	}
	if decl_params != nil {
		n_p := min(len(sig.params), len(decl_params.items))
		for i in 0 ..< n_p {
			if decl_params.items[i].type_annotation != nil && sig.params[i].type_id != ct.TYPE_NONE {
				raw_pt := get_type_from_type_node(c, decl_file, decl_params.items[i].type_annotation)
				if sm_local != ct.MAPPER_ID_NONE {
					raw_pt = instantiate_type(c, raw_pt, sm_local)
				}
				_infer_types_entry(c, infos, sig.params[i].type_id, raw_pt, u16(Inference_Priority.Direct), false)
			}
		}
	}

	vals_stack: [8]ct.Type_Id = ---
	vals, v_heap := _stack_or_heap_alloc(ct.Type_Id, vals_stack[:], len(outer_tps), c.heap_alloc)
	if len(vals) != len(outer_tps) {
		return ct.MAPPER_ID_NONE
	}
	defer if v_heap {
		delete(vals, c.heap_alloc)
	}
	any_found := false
	for &info, i in infos {
		if _info_has_candidates(&info) {
			vals[i] = _resolve_inference_info(c, &info, nil, infos)
			any_found = true
		} else {
			vals[i] = outer_tps[i]
		}
	}
	if !any_found {
		return ct.MAPPER_ID_NONE
	}
	m, _ := ct.make_array_mapper(&c.store, outer_tps, vals)
	return m
}

@(private = "file", require_results)
_build_sig_decl_mapper :: proc(
	c: ^Checker,
	sig: ^ct.Signature,
	extra_mapper: ct.Mapper_Id = ct.MAPPER_ID_NONE,
) -> ct.Mapper_Id {
	sm_local := ct.MAPPER_ID_NONE
	if len(sig.type_params) > 0 {
		orig_tps: []ct.Type_Id
		orig_tp_stack: [8]ct.Type_Id = ---
		orig_tp_heap := false
		defer if orig_tp_heap {
			delete(orig_tps, c.heap_alloc)
		}
		if sig.target != ct.SIG_ID_NONE {
			orig_sig := ct.store_signature(&c.store, sig.target)
			for step := 0; orig_sig != nil && orig_sig.target != ct.SIG_ID_NONE && step < 8; step += 1 {
				orig_sig = ct.store_signature(&c.store, orig_sig.target)
			}
			if orig_sig != nil && len(orig_sig.type_params) == len(sig.type_params) {
				orig_tps = orig_sig.type_params
			}
		}
		if len(orig_tps) == 0 {
			if tp_ast, decl_file := _sig_decl_type_params_ast(c, sig.decl); tp_ast != nil && len(tp_ast.params) == len(sig.type_params) {
				saved_diags := c.diags
				c.diags = nil
				orig_tps, orig_tp_heap = _resolve_type_param_list_buf(c, decl_file, tp_ast, orig_tp_stack[:])
				c.diags = saved_diags
			}
		}
		if len(orig_tps) == len(sig.type_params) {
			any_diff := false
			for i in 0 ..< len(sig.type_params) {
				if orig_tps[i] != sig.type_params[i] {
					any_diff = true
					break
				}
			}
			if any_diff {
				sm_local, _ = ct.make_shadow_array_mapper(&c.store, orig_tps, sig.type_params)
			}
		}
	}

	eff := extra_mapper
	if sm_local != ct.MAPPER_ID_NONE {
		if eff != ct.MAPPER_ID_NONE {
			eff, _ = ct.combine_mappers(&c.store, sm_local, eff)
		} else {
			eff = sm_local
		}
	}
	outer_m := sig.mapper
	if outer_m == ct.MAPPER_ID_NONE && extra_mapper != ct.MAPPER_ID_NONE {
		outer_m = _recover_enclosing_alias_mapper(c, sig, sm_local)
	}
	if outer_m != ct.MAPPER_ID_NONE {
		if eff != ct.MAPPER_ID_NONE {
			eff, _ = ct.merge_mappers(&c.store, eff, outer_m)
		} else {
			eff = outer_m
		}
	}
	return eff
}

@(private = "package", require_results)
_sig_param_ast_is_generic_type_ref :: proc(
	c: ^Checker,
	sig: ^ct.Signature,
	param_idx: int,
) -> bool {
	if sig == nil || param_idx < 0 || sig.decl == binder.NODE_REF_NONE {
		return false
	}
	decl_params, _, _ := _sig_decl_param_and_ret_ast(c, sig.decl)
	if decl_params == nil || param_idx >= len(decl_params.items) {
		return false
	}
	ann := decl_params.items[param_idx].type_annotation
	return ann != nil && _ast_is_generic_type_ref(ann)
}

@(private = "file", require_results)
_ast_is_generic_type_ref :: proc "contextless" (tn: ast.Ts_Type) -> bool {
	cur := tn
	for cur != nil {
		if p, is_p := cur.(^ast.Ts_Parenthesized_Type); is_p && p != nil {
			cur = p.type_annotation
			continue
		}
		break
	}
	ref, is_ref := cur.(^ast.Ts_Type_Reference)
	return is_ref && ref != nil && ref.type_arguments != nil && len(ref.type_arguments.params) > 0
}

@(private = "file", require_results)
_resolve_type_ref_alias_args_buf :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	type_ast: ast.Ts_Type,
	mapper: ct.Mapper_Id,
) -> (alias_sym: binder.Symbol_Id, out_args: [_ALIAS_ORIGIN_MAX_ARGS]ct.Type_Id, out_n: int, ok: bool) {
	cur := type_ast
	for cur != nil {
		if p, is_p := cur.(^ast.Ts_Parenthesized_Type); is_p && p != nil {
			cur = p.type_annotation
			continue
		}
		break
	}
	ref, is_ref := cur.(^ast.Ts_Type_Reference)
	if !is_ref || ref == nil || ref.type_arguments == nil || len(ref.type_arguments.params) == 0 {
		return binder.SYMBOL_ID_NONE, {}, 0, false
	}

	sym_id := binder.SYMBOL_ID_NONE
	if ref.qualified != nil {
		resolved, rok := _resolve_type_name(c, file_id, ref.id, ref.qualified)
		if !rok {
			return binder.SYMBOL_ID_NONE, {}, 0, false
		}
		sym_id = resolved
	} else {
		atom, aok := lookup_pb_atom(c, ref.ident.name)
		if !aok {
			return binder.SYMBOL_ID_NONE, {}, 0, false
		}
		sym_id = binder.resolve_name(
			c.pb,
			file_id,
			ref.id,
			atom,
			binder.SYMBOL_TYPE_MASK | binder.SYMBOL_NAMESPACE_MASK | {.Alias},
		)
	}
	if sym_id == binder.SYMBOL_ID_NONE {
		return binder.SYMBOL_ID_NONE, {}, 0, false
	}
	sym_id = binder.get_canonical_symbol(c.pb, sym_id)
	sym := binder.get_symbol(c.pb, sym_id)
	if sym != nil && (.Alias in sym.flags) && (sym.flags & binder.SYMBOL_TYPE_MASK) == {} {
		if target_sym, tok := _resolve_alias(c, sym_id); tok {
			sym_id = binder.get_canonical_symbol(c.pb, target_sym)
			sym = binder.get_symbol(c.pb, sym_id)
		}
	}
	if sym == nil || (.Type_Alias not_in sym.flags) {
		return binder.SYMBOL_ID_NONE, {}, 0, false
	}

	decl_node, decl_file := _find_type_alias_decl(c, sym)
	if decl_node == nil || decl_node.type_parameters == nil || len(decl_node.type_parameters.params) == 0 {
		return binder.SYMBOL_ID_NONE, {}, 0, false
	}
	if len(decl_node.type_parameters.params) > _ALIAS_ORIGIN_MAX_ARGS {
		return binder.SYMBOL_ID_NONE, {}, 0, false
	}

	saved_diags := c.diags
	c.diags = nil
	defer c.diags = saved_diags

	tp_stack: [_ALIAS_ORIGIN_MAX_ARGS]ct.Type_Id = ---
	tparams, tp_heap := _resolve_type_param_list_buf(c, decl_file, decl_node.type_parameters, tp_stack[:])
	if len(tparams) == 0 || len(tparams) > _ALIAS_ORIGIN_MAX_ARGS {
		if tp_heap {
			delete(tparams, c.heap_alloc)
		}
		return binder.SYMBOL_ID_NONE, {}, 0, false
	}
	defer if tp_heap {
		delete(tparams, c.heap_alloc)
	}

	args_stack: [_ALIAS_ORIGIN_MAX_ARGS]ct.Type_Id = ---
	args, args_heap, args_ok := _resolve_and_check_type_args_buf(c, file_id, ref.span, tparams, ref.type_arguments, args_stack[:], false)
	defer if args_heap {
		delete(args, c.heap_alloc)
	}
	if !args_ok || len(args) == 0 || len(args) > _ALIAS_ORIGIN_MAX_ARGS {
		return binder.SYMBOL_ID_NONE, {}, 0, false
	}
	for a, i in args {
		out_args[i] = instantiate_type(c, a, mapper) if mapper != ct.MAPPER_ID_NONE else a
	}
	return sym.id, out_args, len(args), true
}

@(private = "package", require_results)
_try_push_ctx_alias_for_param :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	arg_span: sp.Span,
	sig: ^ct.Signature,
	param_idx: int,
	tparams: []ct.Type_Id,
	infos: []Inference_Info,
) -> bool {
	if _ctx_alias_depth >= _CTX_ALIAS_STACK_CAP || arg_span.end == 0 || sig == nil || param_idx < 0 {
		return false
	}
	decl_params, _, decl_file := _sig_decl_param_and_ret_ast(c, sig.decl)
	if decl_params == nil || param_idx >= len(decl_params.items) {
		return false
	}
	ann := decl_params.items[param_idx].type_annotation
	if ann == nil || !_ast_is_generic_type_ref(ann) {
		return false
	}

	// Build mapper mapping Pass 0/1 inferred params to their current resolution, and uninferred
	// outer call type parameters to `unknown` so they never leak into the inner call!
	pa_stack: [8]ct.Type_Id = ---
	partial_args, pa_heap := _stack_or_heap_alloc(ct.Type_Id, pa_stack[:], len(tparams), c.heap_alloc)
	if len(partial_args) != len(tparams) {
		return false
	}
	defer if pa_heap {
		delete(partial_args, c.heap_alloc)
	}
	for _, i in tparams {
		if infos[i].inferred_type != ct.TYPE_NONE {
			partial_args[i] = infos[i].inferred_type
		} else if _info_has_candidates(&infos[i]) {
			partial_args[i] = _resolve_inference_info(c, &infos[i], sig, infos)
		} else {
			partial_args[i] = ct.TYPE_UNKNOWN
		}
	}
	extra_m, _ := ct.make_array_mapper(&c.store, tparams, partial_args)
	eff_mapper := _build_sig_decl_mapper(c, sig, extra_m)
	asym, args, n, ok := _resolve_type_ref_alias_args_buf(c, decl_file, ann, eff_mapper)
	if !ok || n == 0 {
		return false
	}
	has_concrete := false
	for i in 0 ..< n {
		if args[i] != ct.TYPE_NONE && args[i] != ct.TYPE_UNKNOWN && args[i] != ct.TYPE_ERROR && args[i] != ct.TYPE_ANY {
			if _type_contains_unmapped_decl_tparam(c, args[i], sig.decl) {
				args[i] = ct.TYPE_UNKNOWN
			} else {
				has_concrete = true
			}
		}
	}
	if !has_concrete {
		return false
	}
	_ctx_alias_stack[_ctx_alias_depth] = _Call_Alias_Entry{
		checker   = c,
		file_id   = file_id,
		span      = arg_span,
		alias_sym = asym,
		args      = args,
		arg_count = u8(n),
	}
	_ctx_alias_depth += 1
	return true
}

@(private = "package", require_results)
_try_push_ctx_alias_for_inst_param :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	arg_expr: ast.Expr,
	orig_sig: ^ct.Signature,
	inst_mapper: ct.Mapper_Id,
	param_idx: int,
) -> bool {
	if _ctx_alias_depth >= _CTX_ALIAS_STACK_CAP || arg_expr == nil || orig_sig == nil || param_idx < 0 ||
		!_expr_is_unparameterized_call_or_new(arg_expr) {
		return false
	}
	arg_span := ast.expr_span(arg_expr)
	if arg_span.end == 0 {
		return false
	}
	decl_params, _, decl_file := _sig_decl_param_and_ret_ast(c, orig_sig.decl)
	if decl_params == nil || param_idx >= len(decl_params.items) {
		return false
	}
	ann := decl_params.items[param_idx].type_annotation
	if ann == nil || !_ast_is_generic_type_ref(ann) {
		return false
	}
	eff_mapper := _build_sig_decl_mapper(c, orig_sig, inst_mapper)
	asym, args, n, ok := _resolve_type_ref_alias_args_buf(c, decl_file, ann, eff_mapper)
	if !ok || n == 0 {
		return false
	}
	has_concrete := false
	for i in 0 ..< n {
		if args[i] != ct.TYPE_NONE && args[i] != ct.TYPE_UNKNOWN && args[i] != ct.TYPE_ERROR && args[i] != ct.TYPE_ANY {
			if _type_contains_unmapped_decl_tparam(c, args[i], orig_sig.decl) {
				args[i] = ct.TYPE_UNKNOWN
			} else {
				has_concrete = true
			}
		}
	}
	if !has_concrete {
		return false
	}
	_ctx_alias_stack[_ctx_alias_depth] = _Call_Alias_Entry{
		checker   = c,
		file_id   = file_id,
		span      = arg_span,
		alias_sym = asym,
		args      = args,
		arg_count = u8(n),
	}
	_ctx_alias_depth += 1
	return true
}

@(private = "file", require_results)
_type_contains_unmapped_decl_tparam :: proc(
	c: ^Checker,
	id: ct.Type_Id,
	decl: binder.Node_Ref,
) -> bool {
	if !could_contain_type_variables(c, id) || decl == binder.NODE_REF_NONE {
		return false
	}
	if tp_ast, decl_file := _sig_decl_type_params_ast(c, decl); tp_ast != nil && len(tp_ast.params) > 0 {
		saved_diags := c.diags
		c.diags = nil
		tp_stack: [8]ct.Type_Id = ---
		tps, tp_heap := _resolve_type_param_list_buf(c, decl_file, tp_ast, tp_stack[:])
		c.diags = saved_diags
		defer if tp_heap {
			delete(tps, c.heap_alloc)
		}
		for tp in tps {
			if _type_mentions_target_tp(c, id, tp, 0) {
				return true
			}
		}
	}
	f := binder.get_file(c.pb, decl.file)
	if f != nil && int(decl.node) < len(f.parents) {
		cur := f.parents[decl.node]
		for step := 0; cur != syntax.NODE_ID_NONE && int(cur) < len(f.nodes) && step < 8; step += 1 {
			if ta, is_ta := f.nodes[cur].(^ast.Ts_Type_Alias_Declaration); is_ta && ta != nil && ta.type_parameters != nil {
				saved_diags := c.diags
				c.diags = nil
				tp_stack: [8]ct.Type_Id = ---
				tps, tp_heap := _resolve_type_param_list_buf(c, decl.file, ta.type_parameters, tp_stack[:])
				c.diags = saved_diags
				defer if tp_heap {
					delete(tps, c.heap_alloc)
				}
				for tp in tps {
					if _type_mentions_target_tp(c, id, tp, 0) {
						return true
					}
				}
				break
			}
			if int(cur) >= len(f.parents) {
				break
			}
			cur = f.parents[cur]
		}
	}
	return false
}

@(private = "file", require_results)
_infer_from_alias_arg_pairs :: proc(
	c: ^Checker,
	infos: []Inference_Info,
	alias_sym: binder.Symbol_Id,
	s_args: []ct.Type_Id,
	t_args: []ct.Type_Id,
	priority: u16,
	any_tainted: ^bool,
) -> (inferred_any: bool, skipped_unknown: bool) {
	n := min(len(s_args), len(t_args))
	if n == 0 {
		return false, false
	}
	needed_mask: u64 = 0
	for i in 0 ..< n {
		if could_contain_type_variables(c, t_args[i]) {
			if i < 64 {
				needed_mask |= (u64(1) << uint(i))
			} else {
				needed_mask = ~u64(0)
			}
		}
	}
	if needed_mask == 0 {
		return false, false
	}
	variances, _ := _get_alias_type_param_variances_ex(c, alias_sym, needed_mask)

	for i in 0 ..< n {
		if i < 64 && (needed_mask & (u64(1) << uint(i))) == 0 {
			continue
		}
		if s_args[i] == ct.TYPE_UNKNOWN || s_args[i] == ct.TYPE_NONE {
			skipped_unknown = true
			continue
		}
		contra := false
		biv := false
		if i < len(variances) {
			vf := variances[i]
			is_unreliable := (.Unmeasurable in vf) || (.Unreliable in vf)
			base_v := vf & VARIANCE_MASK_BASE
			if !is_unreliable {
				if base_v == {.Contravariant} {
					contra = true
				} else if base_v == {} {
					biv = true
				}
			}
		}
		_infer_types_entry(c, infos, s_args[i], t_args[i], priority, contra, false, biv, any_tainted)
		inferred_any = true
	}
	return inferred_any, skipped_unknown
}

@(private = "package", require_results)
_try_infer_pass0_from_ctx_alias :: proc(
	c: ^Checker,
	infos: []Inference_Info,
	sig: ^ct.Signature,
	entry: ^_Call_Alias_Entry,
	any_tainted: ^bool,
) -> bool {
	if sig == nil || entry == nil || entry.alias_sym == binder.SYMBOL_ID_NONE {
		return false
	}
	_, decl_ret, decl_file := _sig_decl_param_and_ret_ast(c, sig.decl)
	if decl_ret == nil || !_ast_is_generic_type_ref(decl_ret) {
		return false
	}
	eff_mapper := _build_sig_decl_mapper(c, sig)
	ret_sym, ret_args, ret_n, ok := _resolve_type_ref_alias_args_buf(c, decl_file, decl_ret, eff_mapper)
	if !ok || ret_sym != entry.alias_sym || ret_n != int(entry.arg_count) {
		return false
	}
	inferred_any, _ := _infer_from_alias_arg_pairs(
		c,
		infos,
		ret_sym,
		entry.args[:entry.arg_count],
		ret_args[:ret_n],
		u16(Inference_Priority.Return_Type),
		any_tainted,
	)
	return inferred_any
}

@(private = "package", require_results)
_try_infer_pass1_arg_from_alias_origin :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	arg_expr: ast.Expr,
	arg_type: ct.Type_Id,
	sig: ^ct.Signature,
	param_idx: int,
	infos: []Inference_Info,
	any_tainted: ^bool,
) -> bool {
	if sig == nil || param_idx < 0 || arg_expr == nil || arg_type < ct.TYPE_FIRST_DYNAMIC {
		return false
	}
	decl_params, _, decl_file := _sig_decl_param_and_ret_ast(c, sig.decl)
	if decl_params == nil || param_idx >= len(decl_params.items) {
		return false
	}
	p_ann := decl_params.items[param_idx].type_annotation
	if p_ann == nil || !_ast_is_generic_type_ref(p_ann) {
		return false
	}
	eff_mapper := _build_sig_decl_mapper(c, sig)
	p_sym, p_args, p_n, p_ok := _resolve_type_ref_alias_args_buf(c, decl_file, p_ann, eff_mapper)
	if !p_ok || p_n == 0 {
		return false
	}

	// Source alias args from (1) recent Call_Expr return ring, (2) Ident_Ref declaration annotation,
	// or (3) global `alias_origins` for non-intersection aliases.
	s_sym := binder.SYMBOL_ID_NONE
	s_args: [_ALIAS_ORIGIN_MAX_ARGS]ct.Type_Id
	s_n := 0
	if ret_e, found := _ret_alias_find(c, file_id, ast.expr_span(arg_expr), arg_type); found {
		s_sym = ret_e.alias_sym
		s_args = ret_e.args
		s_n = int(ret_e.arg_count)
	} else if ident, is_id := ast.expr_without_parens(arg_expr).(^ast.Ident_Ref); is_id && ident != nil {
		if id_sym, id_args, id_n, id_ok := _resolve_ident_decl_alias_args(c, file_id, ident); id_ok {
			s_sym = id_sym
			s_args = id_args
			s_n = id_n
		}
	} else if ga_sym, ga_args, ga_ok := _alias_origin_get(&c.variance_cache, arg_type); ga_ok && len(ga_args) > 0 && len(ga_args) <= _ALIAS_ORIGIN_MAX_ARGS {
		s_sym = ga_sym
		for a, i in ga_args {
			s_args[i] = a
		}
		s_n = len(ga_args)
	}
	if s_sym != p_sym || s_n != p_n {
		return false
	}
	inferred_any, _ := _infer_from_alias_arg_pairs(
		c,
		infos,
		p_sym,
		s_args[:s_n],
		p_args[:p_n],
		u16(Inference_Priority.Direct),
		any_tainted,
	)
	return inferred_any
}

@(private = "file", require_results)
_resolve_ident_decl_alias_args :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	ident: ^ast.Ident_Ref,
) -> (alias_sym: binder.Symbol_Id, out_args: [_ALIAS_ORIGIN_MAX_ARGS]ct.Type_Id, out_n: int, ok: bool) {
	if c == nil || c.pb == nil || ident == nil {
		return binder.SYMBOL_ID_NONE, {}, 0, false
	}
	atom, aok := lookup_pb_atom(c, ident.name)
	if !aok {
		return binder.SYMBOL_ID_NONE, {}, 0, false
	}
	sym_id := binder.resolve_name(c.pb, file_id, ident.id, atom, binder.SYMBOL_VALUE_MASK | {.Alias})
	if sym_id == binder.SYMBOL_ID_NONE {
		return binder.SYMBOL_ID_NONE, {}, 0, false
	}
	sym_id = binder.get_canonical_symbol(c.pb, sym_id)
	sym := binder.get_symbol(c.pb, sym_id)
	if sym == nil {
		return binder.SYMBOL_ID_NONE, {}, 0, false
	}
	decl_ref := sym.value_declaration
	if decl_ref == binder.NODE_REF_NONE {
		decl_ref = binder.symbol_first_decl(sym)
	}
	if decl_ref == binder.NODE_REF_NONE {
		return binder.SYMBOL_ID_NONE, {}, 0, false
	}
	df := binder.get_file(c.pb, decl_ref.file)
	if df == nil || int(decl_ref.node) >= len(df.nodes) {
		return binder.SYMBOL_ID_NONE, {}, 0, false
	}
	ann: ast.Ts_Type = nil
	#partial switch n in df.nodes[decl_ref.node] {
	case ^ast.Variable_Declarator:
		if n != nil {
			ann = n.type_annotation
		}
	case ^ast.Formal_Parameter:
		if n != nil {
			ann = n.type_annotation
		}
	}
	if ann == nil || !_ast_is_generic_type_ref(ann) {
		return binder.SYMBOL_ID_NONE, {}, 0, false
	}
	return _resolve_type_ref_alias_args_buf(c, decl_ref.file, ann, ct.MAPPER_ID_NONE)
}

@(private = "package", require_results)
_type_contains_lit_preferring_tparam :: proc(
	c: ^Checker,
	id: ct.Type_Id,
	tparams: []ct.Type_Id,
	depth: int,
) -> bool {
	if depth >= 4 || id < ct.TYPE_FIRST_DYNAMIC || _is_no_infer_type(c, id) {
		return false
	}
	for tp in tparams {
		if id == tp {
			return _type_param_prefers_literal(c, tp)
		}
	}
	if !could_contain_type_variables(c, id) {
		return false
	}
	h := ct.store_header(&c.store, id)
	if h == nil {
		return false
	}
	#partial switch h.kind {
	case .Union:
		if u := ct.store_union(&c.store, id); u != nil {
			for m in u.types {
				if _type_contains_lit_preferring_tparam(c, m, tparams, depth + 1) {
					return true
				}
			}
		}
	case .Intersection:
		if inter := ct.store_intersection(&c.store, id); inter != nil {
			for m in inter.types {
				if _type_contains_lit_preferring_tparam(c, m, tparams, depth + 1) {
					return true
				}
			}
		}
	case .Tuple:
		if tup := ct.store_tuple(&c.store, id); tup != nil {
			for el in tup.elem_types {
				if _type_contains_lit_preferring_tparam(c, el, tparams, depth + 1) {
					return true
				}
			}
		}
	case .Object:
		if elem, _, is_arr := get_array_element_type(c, id); is_arr {
			return _type_contains_lit_preferring_tparam(c, elem, tparams, depth + 1)
		}
		if obj := ct.store_object(&c.store, id); obj != nil {
			for a in ct.object_type_args(&c.store, obj) {
				if _type_contains_lit_preferring_tparam(c, a, tparams, depth + 1) {
					return true
				}
			}
			if .Reference not_in h.object_flags {
				if (.Instantiated in h.object_flags) && (.Members_Resolved not_in h.object_flags) && obj.target != ct.TYPE_NONE {
					if _type_contains_lit_preferring_tparam(c, obj.target, tparams, depth + 1) ||
						_mapper_contains_lit_preferring_tparam(c, obj.mapper, tparams, depth + 1) {
						return true
					}
					return false
				}
				props := ct.object_props(&c.store, obj)
				limit := min(len(props), 32)
				for i in 0 ..< limit {
					if _type_contains_lit_preferring_tparam(c, props[i].type_id, tparams, depth + 1) {
						return true
					}
				}
				for ii in ct.object_index_infos(&c.store, obj) {
					if _type_contains_lit_preferring_tparam(c, ii.value_type, tparams, depth + 1) {
						return true
					}
				}
			}
		}
	}
	return false
}

@(private = "file", require_results)
_mapper_contains_lit_preferring_tparam :: proc(
	c: ^Checker,
	mapper_id: ct.Mapper_Id,
	tparams: []ct.Type_Id,
	depth: int,
) -> bool {
	if mapper_id == ct.MAPPER_ID_NONE || depth >= 10 {
		return false
	}
	m := ct.store_mapper(&c.store, mapper_id)
	if m == nil {
		return false
	}
	switch m.kind {
	case .Identity:
		return false
	case .Simple:
		return _type_contains_lit_preferring_tparam(c, ct.Type_Id(m.b), tparams, depth + 1)
	case .Array:
		for tgt in ct.store_type_list(&c.store, ct.Type_List_Id(m.b)) {
			if _type_contains_lit_preferring_tparam(c, tgt, tparams, depth + 1) {
				return true
			}
		}
		return false
	case .Composite, .Merged:
		return _mapper_contains_lit_preferring_tparam(c, ct.Mapper_Id(m.a), tparams, depth + 1) ||
			_mapper_contains_lit_preferring_tparam(c, ct.Mapper_Id(m.b), tparams, depth + 1)
	}
	return false
}

@(private = "package", require_results)
_sig_arg_is_const_context :: proc(c: ^Checker, sig: ^ct.Signature, arg_idx: int) -> bool {
	if sig == nil || len(sig.type_params) == 0 {
		return false
	}
	has_const := false
	for tp in sig.type_params {
		if tpd := ct.store_type_param(&c.store, tp); tpd != nil && tpd.is_const {
			has_const = true
			break
		}
	}
	if !has_const {
		return false
	}
	pt, has_p := _sig_param_type_at(c, sig, arg_idx)
	if !has_p {
		return false
	}
	return _type_mentions_const_tparam(c, pt, sig.type_params, 0)
}

@(private = "package")
_Type_Visit_Set :: struct {
	buf: [128]ct.Type_Id,
	len: int,
}

@(private = "package", require_results)
_type_visit_contains :: proc "contextless" (v: ^_Type_Visit_Set, id: ct.Type_Id) -> bool {
	if v == nil {
		return false
	}
	for i in 0 ..< v.len {
		if v.buf[i] == id {
			return true
		}
	}
	return false
}

@(private = "package", require_results)
_type_visit_enter :: proc "contextless" (v: ^_Type_Visit_Set, id: ct.Type_Id) -> bool {
	if v == nil {
		return true
	}
	for i in 0 ..< v.len {
		if v.buf[i] == id {
			return false
		}
	}
	if v.len >= len(v.buf) {
		return false
	}
	v.buf[v.len] = id
	v.len += 1
	return true
}

@(private = "file")
_Type_Var_Check_State :: struct {
	visited:        _Type_Visit_Set,
	saw_unresolved: bool,
	overflow:       bool,
}

@(private = "package", require_results)
_id_in_slice :: proc "contextless" (xs: []ct.Type_Id, id: ct.Type_Id) -> bool {
	for x in xs {
		if x == id {
			return true
		}
	}
	return false
}

// O(1)-cached check returning whether `id` can transitively contain any free type variable
// (Type_Parameter, generic operator, or reverse-mapped placeholder).
// Non-generic nominal classes/interfaces immediately return `false` without walking members;
// anonymous/structural object graphs are walked cycle-safely with generic method type params bound.
@(private = "package", require_results)
could_contain_type_variables :: proc(c: ^Checker, id: ct.Type_Id) -> bool {
	if id < ct.TYPE_FIRST_DYNAMIC {
		return false
	}
	h := ct.store_header(&c.store, id)
	if h == nil {
		return false
	}
	if .Contains_Type_Variables_Computed in h.object_flags {
		return .Contains_Type_Variables in h.object_flags
	}
	state: _Type_Var_Check_State = ---
	state.visited.len = 0
	state.saw_unresolved = false
	state.overflow = false
	res := _could_contain_type_vars_walk(c, id, &state, nil, nil, 0)
	if res {
		if !state.overflow && !state.saw_unresolved {
			if h2 := ct.store_header(&c.store, id); h2 != nil {
				h2.object_flags += {.Contains_Type_Variables_Computed, .Contains_Type_Variables}
			}
		}
		return true
	}
	if !state.overflow && !state.saw_unresolved {
		for i in 0 ..< state.visited.len {
			vid := state.visited.buf[i]
			if vh := ct.store_header(&c.store, vid); vh != nil {
				if vh.kind != .Object ||
					(.Members_Resolved in vh.object_flags) ||
					(.Reference in vh.object_flags) ||
					(.Instantiated in vh.object_flags) ||
					(.Class in vh.object_flags) ||
					(.Interface in vh.object_flags) {
					vh.object_flags += {.Contains_Type_Variables_Computed}
				}
			}
		}
	}
	return false
}

@(private = "file", require_results)
_could_contain_type_vars_sig :: proc(
	c: ^Checker,
	sid: ct.Sig_Id,
	state: ^_Type_Var_Check_State,
	bound_visited: ^_Type_Visit_Set,
	bound_tparams: []ct.Type_Id,
	depth: int,
) -> bool {
	sig := ct.store_signature(&c.store, sid)
	if sig == nil {
		return false
	}
	next_bound := bound_tparams
	next_bv := bound_visited
	local_bv: _Type_Visit_Set = ---
	bound_stack: [32]ct.Type_Id = ---
	if len(sig.type_params) > 0 {
		bn := 0
		for bp in bound_tparams {
			if bn < len(bound_stack) {
				bound_stack[bn] = bp
				bn += 1
			}
		}
		for tp in sig.type_params {
			if bn < len(bound_stack) {
				bound_stack[bn] = tp
				bn += 1
			}
		}
		next_bound = bound_stack[:bn]
		if bound_visited != nil {
			local_bv.len = bound_visited.len
			for i in 0 ..< bound_visited.len {
				local_bv.buf[i] = bound_visited.buf[i]
			}
		} else {
			local_bv.len = 0
		}
		next_bv = &local_bv
		// Check type-parameter constraints and defaults under `next_bound` so a generic signature
		// whose own type-parameter bounds reference an outer free type variable (e.g.
		// `<TConfig extends MachineConfig<ToProvidedActor<TActors>>>(config: TConfig) => void`)
		// is recognized as containing type variables and properly instantiated!
		for tp_id in sig.type_params {
			if tp := ct.store_type_param(&c.store, tp_id); tp != nil {
				con := tp.constraint
				if con == ct.TYPE_NONE && tp.target != ct.TYPE_NONE {
					con = get_type_param_constraint(c, tp_id)
				}
				if con != ct.TYPE_NONE &&
					_could_contain_type_vars_walk(c, con, state, next_bv, next_bound, depth + 1) {
					return true
				}
				if tp.default_type != ct.TYPE_NONE &&
					_could_contain_type_vars_walk(c, tp.default_type, state, next_bv, next_bound, depth + 1) {
					return true
				}
			}
		}
	}
	if sig.return_type == ct.TYPE_NONE {
		state.saw_unresolved = true
	} else if _could_contain_type_vars_walk(c, sig.return_type, state, next_bv, next_bound, depth + 1) {
		return true
	}
	if sig.this_param != ct.TYPE_NONE &&
		_could_contain_type_vars_walk(c, sig.this_param, state, next_bv, next_bound, depth + 1) {
		return true
	}
	if sig.predicate.type_id != ct.TYPE_NONE &&
		_could_contain_type_vars_walk(c, sig.predicate.type_id, state, next_bv, next_bound, depth + 1) {
		return true
	}
	for p in sig.params {
		if _could_contain_type_vars_walk(c, p.type_id, state, next_bv, next_bound, depth + 1) {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_could_contain_type_vars_walk :: proc(
	c: ^Checker,
	id: ct.Type_Id,
	state: ^_Type_Var_Check_State,
	bound_visited: ^_Type_Visit_Set,
	bound_tparams: []ct.Type_Id,
	depth: int,
) -> bool {
	if id < ct.TYPE_FIRST_DYNAMIC {
		return false
	}
	if depth >= 16 {
		state.overflow = true
		return true
	}
	h := ct.store_header(&c.store, id)
	if h == nil {
		return false
	}
	if .Contains_Type_Variables_Computed in h.object_flags {
		if .Contains_Type_Variables not_in h.object_flags {
			return false
		}
		if len(bound_tparams) == 0 {
			return true
		}
	}

	if len(bound_tparams) == 0 {
		if _type_visit_contains(&state.visited, id) {
			return false
		}
		if !_type_visit_enter(&state.visited, id) {
			state.overflow = true
			return true
		}
	} else {
		if _type_visit_contains(&state.visited, id) || _type_visit_contains(bound_visited, id) {
			return false
		}
		if bound_visited != nil && !_type_visit_enter(bound_visited, id) {
			state.overflow = true
			return true
		}
	}

	switch h.kind {
	case .Intrinsic, .Literal, .Unique_Symbol:
		return false
	case .Type_Parameter:
		return !_id_in_slice(bound_tparams, id)
	case .Conditional:
		return true
	case .Mapped:
		md := ct.store_mapped(&c.store, id)
		if md == nil {
			return false
		}
		if md.resolved_object != ct.TYPE_NONE && md.resolved_object != id {
			return _could_contain_type_vars_walk(c, md.resolved_object, state, bound_visited, bound_tparams, depth + 1)
		}
		// Walk mapper target types with current `bound_tparams` (free outer variables substituted into this mapped type).
		if md.mapper != ct.MAPPER_ID_NONE {
			if _could_contain_type_vars_mapper(c, md.mapper, state, bound_visited, bound_tparams, depth + 1) {
				return true
			}
		}
		// Bind mapper source parameters for `constraint_type`, and additionally `md.type_param` for `name_type` & `template_type`.
		next_bound_stack: [16]ct.Type_Id = ---
		next_bound_len := 0
		for bp in bound_tparams {
			if next_bound_len < len(next_bound_stack) {
				next_bound_stack[next_bound_len] = bp
				next_bound_len += 1
			} else {
				state.overflow = true
				return true
			}
		}
		if md.mapper != ct.MAPPER_ID_NONE {
			if !_collect_mapper_source_params(c, md.mapper, next_bound_stack[:], &next_bound_len, 0) {
				state.overflow = true
				return true
			}
		}
		con_bound_len := next_bound_len
		if md.type_param != ct.TYPE_NONE {
			if next_bound_len < len(next_bound_stack) {
				next_bound_stack[next_bound_len] = md.type_param
				next_bound_len += 1
			} else {
				state.overflow = true
				return true
			}
		}
		local_bv: _Type_Visit_Set
		con_bv := &local_bv if con_bound_len > len(bound_tparams) else bound_visited
		if _could_contain_type_vars_walk(c, md.constraint_type, state, con_bv, next_bound_stack[:con_bound_len], depth + 1) {
			return true
		}
		body_bv := bound_visited
		local_body_bv: _Type_Visit_Set
		if next_bound_len > len(bound_tparams) {
			body_bv = &local_body_bv
		}
		if md.name_type != ct.TYPE_NONE &&
			_could_contain_type_vars_walk(c, md.name_type, state, body_bv, next_bound_stack[:next_bound_len], depth + 1) {
			return true
		}
		if md.template_type != ct.TYPE_NONE &&
			_could_contain_type_vars_walk(c, md.template_type, state, body_bv, next_bound_stack[:next_bound_len], depth + 1) {
			return true
		}
		return false
	case .Index:
		if ix := ct.store_index_type(&c.store, id); ix != nil {
			return _could_contain_type_vars_walk(c, ix.target, state, bound_visited, bound_tparams, depth + 1)
		}
		return false
	case .Indexed_Access:
		if ia := ct.store_indexed_access(&c.store, id); ia != nil {
			return _could_contain_type_vars_walk(c, ia.object_type, state, bound_visited, bound_tparams, depth + 1) ||
				_could_contain_type_vars_walk(c, ia.index_type, state, bound_visited, bound_tparams, depth + 1)
		}
		return false
	case .Substitution:
		if sub := ct.store_substitution(&c.store, id); sub != nil {
			return _could_contain_type_vars_walk(c, sub.base_type, state, bound_visited, bound_tparams, depth + 1) ||
				_could_contain_type_vars_walk(c, sub.constraint, state, bound_visited, bound_tparams, depth + 1)
		}
		return false
	case .String_Mapping:
		if sm := ct.store_string_mapping(&c.store, id); sm != nil {
			return _could_contain_type_vars_walk(c, sm.target, state, bound_visited, bound_tparams, depth + 1)
		}
		return false
	case .Template_Literal:
		if tpl := ct.store_template_literal(&c.store, id); tpl != nil {
			for t in tpl.types {
				if _could_contain_type_vars_walk(c, t, state, bound_visited, bound_tparams, depth + 1) {
					return true
				}
			}
		}
		return false
	case .Tuple:
		if tup := ct.store_tuple(&c.store, id); tup != nil {
			if len(tup.elem_types) == 0 && (len(c.pending_deferred_types) > 0 || c.draining_deferred_depth > 0) {
				if _is_pending_deferred_type(c, id) {
					state.saw_unresolved = true
					return true
				}
			}
			for el in tup.elem_types {
				if _could_contain_type_vars_walk(c, el, state, bound_visited, bound_tparams, depth + 1) {
					return true
				}
			}
		}
		return false
	case .Union:
		if u := ct.store_union(&c.store, id); u != nil {
			for m in u.types {
				if _could_contain_type_vars_walk(c, m, state, bound_visited, bound_tparams, depth + 1) {
					return true
				}
			}
		}
		return false
	case .Intersection:
		if inter := ct.store_intersection(&c.store, id); inter != nil {
			for m in inter.types {
				if _could_contain_type_vars_walk(c, m, state, bound_visited, bound_tparams, depth + 1) {
					return true
				}
			}
		}
		return false
	case .Object:
		if .Reverse_Mapped in h.object_flags {
			return true
		}
		obj := ct.store_object(&c.store, id)
		if obj == nil {
			return false
		}
		if .Reference in h.object_flags {
			for a in ct.object_type_args(&c.store, obj) {
				if a == ct.TYPE_NONE {
					state.saw_unresolved = true
					return true
				}
				if _could_contain_type_vars_walk(c, a, state, bound_visited, bound_tparams, depth + 1) {
					return true
				}
			}
			return false
		}
		if (.Interface in h.object_flags) {
			return len(ct.object_type_params(&c.store, obj)) > 0 || obj.outer_type_param_count > 0 || obj.mapper != ct.MAPPER_ID_NONE
		}
		if .Class in h.object_flags {
			if !_is_local_class_object(c, h) {
				return len(ct.object_type_params(&c.store, obj)) > 0 || obj.outer_type_param_count > 0 || obj.mapper != ct.MAPPER_ID_NONE
			}
		}
		// Non-local class constructor types (`typeof MyClass`) carry `h.symbol` with `.Class`
		// and never capture free outer type variables (static/construct signatures bind their own).
		if h.symbol != binder.SYMBOL_ID_NONE && (.Anonymous in h.object_flags) && (.Instantiated not_in h.object_flags) {
			if csym := binder.get_symbol(c.pb, h.symbol); csym != nil && (.Class in csym.flags) {
				if !_is_local_class_symbol(c, csym) {
					return obj.outer_type_param_count > 0 || obj.mapper != ct.MAPPER_ID_NONE
				}
			}
		}
		if .Members_Resolved not_in h.object_flags {
			if (.Instantiated in h.object_flags) && obj.target != ct.TYPE_NONE && obj.target != id && obj.mapper != ct.MAPPER_ID_NONE {
				if _could_contain_type_vars_mapper(c, obj.mapper, state, bound_visited, bound_tparams, depth + 1) {
					return true
				}
				next_bound_stack: [32]ct.Type_Id = ---
				next_bound_len := 0
				for bp in bound_tparams {
					if next_bound_len < len(next_bound_stack) {
						next_bound_stack[next_bound_len] = bp
						next_bound_len += 1
					} else {
						state.overflow = true
						return true
					}
				}
				if !_collect_mapper_source_params(c, obj.mapper, next_bound_stack[:], &next_bound_len, 0) {
					state.overflow = true
					return true
				}
				local_bv: _Type_Visit_Set = ---
				tgt_bv := bound_visited
				if next_bound_len > len(bound_tparams) {
					if bound_visited != nil {
						local_bv.len = bound_visited.len
						for i in 0 ..< bound_visited.len {
							local_bv.buf[i] = bound_visited.buf[i]
						}
					} else {
						local_bv.len = 0
					}
					tgt_bv = &local_bv
				}
				return _could_contain_type_vars_walk(c, obj.target, state, tgt_bv, next_bound_stack[:next_bound_len], depth + 1)
			}
			state.saw_unresolved = true
			return true
		}
		for a in ct.object_type_args(&c.store, obj) {
			if _could_contain_type_vars_walk(c, a, state, bound_visited, bound_tparams, depth + 1) {
				return true
			}
		}
		for p in ct.object_props(&c.store, obj) {
			if _could_contain_type_vars_walk(c, p.type_id, state, bound_visited, bound_tparams, depth + 1) {
				return true
			}
			if p.write_type_id != ct.TYPE_NONE &&
				_could_contain_type_vars_walk(c, p.write_type_id, state, bound_visited, bound_tparams, depth + 1) {
				return true
			}
		}
		for ii in ct.object_index_infos(&c.store, obj) {
			if _could_contain_type_vars_walk(c, ii.key_type, state, bound_visited, bound_tparams, depth + 1) ||
				_could_contain_type_vars_walk(c, ii.value_type, state, bound_visited, bound_tparams, depth + 1) {
				return true
			}
		}
		for sid in ct.object_call_sigs(&c.store, obj) {
			if _could_contain_type_vars_sig(c, sid, state, bound_visited, bound_tparams, depth) {
				return true
			}
		}
		for sid in ct.object_construct_sigs(&c.store, obj) {
			if _could_contain_type_vars_sig(c, sid, state, bound_visited, bound_tparams, depth) {
				return true
			}
		}
		return false
	}
	return false
}

// Matches `tsgo`'s `isConstTypeVariable`: returns true ONLY when `id` itself is a direct
// const type variable context (a `const` type param, union/intersection containing one,
// indexed access into one, conditional constrained to one, substitution of one, homomorphic
// mapped type over one, or variadic tuple `[...T]`). NEVER recurses into object properties,
// type reference arguments (`Array<T>`, `Box<T>`), or fixed tuple slots (`[T, number]`).
@(private = "file", require_results)
_type_mentions_const_tparam :: proc(
	c: ^Checker,
	id: ct.Type_Id,
	tparams: []ct.Type_Id,
	depth: int,
	visited: ^_Type_Visit_Set = nil,
) -> bool {
	if depth >= 5 || id < ct.TYPE_FIRST_DYNAMIC {
		return false
	}
	if _is_no_infer_type(c, id) {
		return false
	}
	for tp in tparams {
		if id == tp {
			tpd := ct.store_type_param(&c.store, tp)
			return tpd != nil && tpd.is_const
		}
	}
	if !could_contain_type_variables(c, id) {
		return false
	}
	local_v: _Type_Visit_Set = ---
	v := visited
	if v == nil {
		local_v.len = 0
		v = &local_v
	}
	if !_type_visit_enter(v, id) {
		return false
	}
	h := ct.store_header(&c.store, id)
	if h == nil {
		return false
	}
	#partial switch h.kind {
	case .Union:
		if u := ct.store_union(&c.store, id); u != nil {
			for m in u.types {
				if _type_mentions_const_tparam(c, m, tparams, depth, v) {
					return true
				}
			}
		}
	case .Intersection:
		if inter := ct.store_intersection(&c.store, id); inter != nil {
			for m in inter.types {
				if _type_mentions_const_tparam(c, m, tparams, depth, v) {
					return true
				}
			}
		}
	case .Indexed_Access:
		if ia := ct.store_indexed_access(&c.store, id); ia != nil {
			return _type_mentions_const_tparam(c, ia.object_type, tparams, depth + 1, v)
		}
	case .Conditional:
		if base := get_base_constraint_type(c, id); base != ct.TYPE_NONE && base != id {
			return _type_mentions_const_tparam(c, base, tparams, depth + 1, v)
		}
	case .Substitution:
		if sub := ct.store_substitution(&c.store, id); sub != nil && !sub.is_no_infer {
			return _type_mentions_const_tparam(c, sub.base_type, tparams, depth, v)
		}
	case .Tuple:
		if tup := ct.store_tuple(&c.store, id); tup != nil {
			for el, i in tup.elem_types {
				if i < len(tup.elem_flags) && (.Variadic in tup.elem_flags[i]) {
					if _type_mentions_const_tparam(c, el, tparams, depth, v) {
						return true
					}
				}
			}
		}
	case .Mapped:
		if md := ct.store_mapped(&c.store, id); md != nil && md.name_type == ct.TYPE_NONE {
			if idx := ct.store_index_type(&c.store, md.constraint_type); idx != nil {
				tgt := instantiate_type(c, idx.target, md.mapper) if md.mapper != ct.MAPPER_ID_NONE else idx.target
				return _type_mentions_const_tparam(c, tgt, tparams, depth, v)
			}
		}
	}
	return false
}

// Structural check used ONLY to decide whether Pass 1 should forward `pt` as contextual
// type so inner properties/elements whose own contextual type is `const T` receive it.
@(private = "file", require_results)
_type_contains_const_tparam :: proc(
	c: ^Checker,
	id: ct.Type_Id,
	tparams: []ct.Type_Id,
	depth: int,
	visited: ^_Type_Visit_Set = nil,
) -> bool {
	if depth >= 6 || id < ct.TYPE_FIRST_DYNAMIC || _is_no_infer_type(c, id) {
		return false
	}
	for tp in tparams {
		if id == tp {
			tpd := ct.store_type_param(&c.store, tp)
			return tpd != nil && tpd.is_const
		}
	}
	if !could_contain_type_variables(c, id) {
		return false
	}
	local_v: _Type_Visit_Set = ---
	v := visited
	if v == nil {
		local_v.len = 0
		v = &local_v
	}
	if !_type_visit_enter(v, id) {
		return false
	}
	h := ct.store_header(&c.store, id)
	if h == nil {
		return false
	}
	#partial switch h.kind {
	case .Union:
		if u := ct.store_union(&c.store, id); u != nil {
			for m in u.types {
				if _type_contains_const_tparam(c, m, tparams, depth + 1, v) {
					return true
				}
			}
		}
	case .Intersection:
		if inter := ct.store_intersection(&c.store, id); inter != nil {
			for m in inter.types {
				if _type_contains_const_tparam(c, m, tparams, depth + 1, v) {
					return true
				}
			}
		}
	case .Tuple:
		if tup := ct.store_tuple(&c.store, id); tup != nil {
			for el in tup.elem_types {
				if _type_contains_const_tparam(c, el, tparams, depth + 1, v) {
					return true
				}
			}
		}
	case .Object:
		if obj := ct.store_object(&c.store, id); obj != nil {
			for a in ct.object_type_args(&c.store, obj) {
				if _type_contains_const_tparam(c, a, tparams, depth + 1, v) {
					return true
				}
			}
			if .Reference not_in h.object_flags {
				if (.Instantiated in h.object_flags) && (.Members_Resolved not_in h.object_flags) && obj.target != ct.TYPE_NONE {
					if _type_contains_const_tparam(c, obj.target, tparams, depth + 1, v) ||
						_mapper_contains_const_tparam(c, obj.mapper, tparams, depth + 1, v) {
						return true
					}
					return false
				}
				for p in ct.object_props(&c.store, obj) {
					if _type_contains_const_tparam(c, p.type_id, tparams, depth + 1, v) {
						return true
					}
				}
			}
		}
	case .Mapped:
		if md := ct.store_mapped(&c.store, id); md != nil {
			if idx := ct.store_index_type(&c.store, md.constraint_type); idx != nil {
				tgt := instantiate_type(c, idx.target, md.mapper) if md.mapper != ct.MAPPER_ID_NONE else idx.target
				if _type_contains_const_tparam(c, tgt, tparams, depth + 1, v) {
					return true
				}
			}
			if _type_contains_const_tparam(c, md.template_type, tparams, depth + 1, v) {
				return true
			}
		}
	}
	return false
}

@(private = "package", require_results)
_param_references_const_param :: proc(
	c: ^Checker,
	id: ct.Type_Id,
	infos: []Inference_Info,
	depth: int,
	visited: ^_Type_Visit_Set = nil,
) -> bool {
	if depth >= 5 || id < ct.TYPE_FIRST_DYNAMIC || _is_no_infer_type(c, id) {
		return false
	}
	if info := _find_inference_info(infos, id); info != nil {
		return info.is_const_param
	}
	if !could_contain_type_variables(c, id) {
		return false
	}
	local_v: _Type_Visit_Set = ---
	v := visited
	if v == nil {
		local_v.len = 0
		v = &local_v
	}
	if !_type_visit_enter(v, id) {
		return false
	}
	h := ct.store_header(&c.store, id)
	if h == nil {
		return false
	}
	#partial switch h.kind {
	case .Union:
		if u := ct.store_union(&c.store, id); u != nil {
			for m in u.types {
				if _param_references_const_param(c, m, infos, depth, v) {
					return true
				}
			}
		}
	case .Intersection:
		if inter := ct.store_intersection(&c.store, id); inter != nil {
			for m in inter.types {
				if _param_references_const_param(c, m, infos, depth, v) {
					return true
				}
			}
		}
	case .Indexed_Access:
		if ia := ct.store_indexed_access(&c.store, id); ia != nil {
			return _param_references_const_param(c, ia.object_type, infos, depth + 1, v)
		}
	case .Conditional:
		if base := get_base_constraint_type(c, id); base != ct.TYPE_NONE && base != id {
			return _param_references_const_param(c, base, infos, depth + 1, v)
		}
	case .Substitution:
		if sub := ct.store_substitution(&c.store, id); sub != nil && !sub.is_no_infer {
			return _param_references_const_param(c, sub.base_type, infos, depth, v)
		}
	case .Tuple:
		if tup := ct.store_tuple(&c.store, id); tup != nil {
			for el, i in tup.elem_types {
				if i < len(tup.elem_flags) && (.Variadic in tup.elem_flags[i]) {
					if _param_references_const_param(c, el, infos, depth, v) {
						return true
					}
				}
			}
		}
	case .Mapped:
		if md := ct.store_mapped(&c.store, id); md != nil && md.name_type == ct.TYPE_NONE {
			if idx := ct.store_index_type(&c.store, md.constraint_type); idx != nil {
				tgt := instantiate_type(c, idx.target, md.mapper) if md.mapper != ct.MAPPER_ID_NONE else idx.target
				return _param_references_const_param(c, tgt, infos, depth, v)
			}
		}
	}
	return false
}

@(private = "file", require_results)
_collect_mapper_source_params :: proc(
	c: ^Checker,
	mapper_id: ct.Mapper_Id,
	buf: []ct.Type_Id,
	count: ^int,
	depth: int,
) -> bool {
	if mapper_id == ct.MAPPER_ID_NONE {
		return true
	}
	if depth >= 10 {
		return false
	}
	m := ct.store_mapper(&c.store, mapper_id)
	if m == nil {
		return true
	}
	switch m.kind {
	case .Identity:
		return true
	case .Simple:
		src := ct.Type_Id(m.a)
		if src != ct.TYPE_NONE && !_id_in_slice(buf[:count^], src) {
			if count^ >= len(buf) {
				return false
			}
			buf[count^] = src
			count^ += 1
		}
		return true
	case .Array:
		for src in ct.store_type_list(&c.store, ct.Type_List_Id(m.a)) {
			if src != ct.TYPE_NONE && !_id_in_slice(buf[:count^], src) {
				if count^ >= len(buf) {
					return false
				}
				buf[count^] = src
				count^ += 1
			}
		}
		return true
	case .Composite, .Merged:
		return _collect_mapper_source_params(c, ct.Mapper_Id(m.a), buf, count, depth + 1) &&
			_collect_mapper_source_params(c, ct.Mapper_Id(m.b), buf, count, depth + 1)
	}
	return true
}

@(private = "file", require_results)
_could_contain_type_vars_mapper :: proc(
	c: ^Checker,
	mapper_id: ct.Mapper_Id,
	state: ^_Type_Var_Check_State,
	bound_visited: ^_Type_Visit_Set,
	bound_tparams: []ct.Type_Id,
	depth: int,
) -> bool {
	if mapper_id == ct.MAPPER_ID_NONE {
		return false
	}
	if depth >= 16 {
		state.overflow = true
		return true
	}
	m := ct.store_mapper(&c.store, mapper_id)
	if m == nil {
		return false
	}
	switch m.kind {
	case .Identity:
		return false
	case .Simple:
		return _could_contain_type_vars_walk(c, ct.Type_Id(m.b), state, bound_visited, bound_tparams, depth + 1)
	case .Array:
		for tgt in ct.store_type_list(&c.store, ct.Type_List_Id(m.b)) {
			if _could_contain_type_vars_walk(c, tgt, state, bound_visited, bound_tparams, depth + 1) {
				return true
			}
		}
		return false
	case .Composite, .Merged:
		m_b := ct.Mapper_Id(m.b)
		if _could_contain_type_vars_mapper(c, m_b, state, bound_visited, bound_tparams, depth + 1) {
			return true
		}
		// `m.a`'s target types will subsequently be mapped by `m.b`, so `m.b`'s source params are bound when walking `m.a`!
		b_bound_stack: [16]ct.Type_Id = ---
		b_bound_len := 0
		for bp in bound_tparams {
			if b_bound_len < len(b_bound_stack) {
				b_bound_stack[b_bound_len] = bp
				b_bound_len += 1
			} else {
				state.overflow = true
				return true
			}
		}
		if !_collect_mapper_source_params(c, m_b, b_bound_stack[:], &b_bound_len, 0) {
			state.overflow = true
			return true
		}
		local_bv: _Type_Visit_Set
		next_bv := &local_bv if b_bound_len > len(bound_tparams) else bound_visited
		return _could_contain_type_vars_mapper(c, ct.Mapper_Id(m.a), state, next_bv, b_bound_stack[:b_bound_len], depth + 1)
	}
	return false
}

// Erase a generic source signature's type parameters to their base constraints (or `unknown` when
// unconstrained, matching `tsgo`'s `getBaseSignature` during `inferFromSignatures`).
@(private = "package", require_results)
_erase_sig_to_base_constraints :: proc(c: ^Checker, sig_id: ct.Sig_Id) -> ct.Sig_Id {
	sig := ct.store_signature(&c.store, sig_id)
	if sig == nil || len(sig.type_params) == 0 {
		return sig_id
	}
	tp_stack: [8]ct.Type_Id = ---
	tps, tp_heap := _stack_or_heap_copy(sig.type_params, tp_stack[:], c.heap_alloc)
	defer if tp_heap {
		delete(tps, c.heap_alloc)
	}
	if len(tps) == 0 {
		return sig_id
	}
	rep_stack: [8]ct.Type_Id = ---
	reps, rep_heap := _stack_or_heap_alloc(ct.Type_Id, rep_stack[:], len(tps), c.heap_alloc)
	defer if rep_heap {
		delete(reps, c.heap_alloc)
	}
	if len(reps) != len(tps) {
		return sig_id
	}
	any_mapper := ct.MAPPER_ID_NONE
	for tp, i in tps {
		con := get_type_param_constraint(c, tp)
		if con != ct.TYPE_NONE && con != tp {
			if i > 0 {
				pm, _ := ct.make_array_mapper(&c.store, tps[:i], reps[:i])
				con = instantiate_type(c, con, pm)
			}
			// Break F-bounded self-referential constraints (e.g. `<S extends Array<S>>(x: S) => T`
			// in `genericFunctionParameters.ts`): replace any remaining occurrence of `tps` inside
			// `con` with `any` so `Array<S>` erases cleanly to `Array<any>` without leaking `S`!
			mentions_local := false
			for local_tp in tps {
				if _type_mentions_target_tp(c, con, local_tp, 0) {
					mentions_local = true
					break
				}
			}
			if mentions_local {
				if any_mapper == ct.MAPPER_ID_NONE {
					anys_stack: [8]ct.Type_Id = ---
					anys, a_heap := _stack_or_heap_alloc(ct.Type_Id, anys_stack[:], len(tps), c.heap_alloc)
					if len(anys) == len(tps) {
						for j in 0 ..< len(anys) {
							anys[j] = ct.TYPE_ANY
						}
						any_mapper, _ = ct.make_array_mapper(&c.store, tps, anys)
					}
					if a_heap {
						delete(anys, c.heap_alloc)
					}
				}
				if any_mapper != ct.MAPPER_ID_NONE {
					con = instantiate_type(c, con, any_mapper)
				}
			}
			reps[i] = con
		} else {
			reps[i] = ct.TYPE_UNKNOWN
		}
	}
	mapper, m_err := ct.make_array_mapper(&c.store, tps, reps)
	if m_err != nil || mapper == ct.MAPPER_ID_NONE {
		return sig_id
	}
	return instantiate_signature(c, sig_id, mapper, true)
}

// Erase a generic target signature's local type parameters (that are not active inference targets)
// to `unknown`, matching `tsgo`'s `getErasedSignature` during `inferFromSignatures`.
@(private = "package", require_results)
_erase_sig_local_tparams :: proc(c: ^Checker, sig_id: ct.Sig_Id, infos: []Inference_Info) -> ct.Sig_Id {
	sig := ct.store_signature(&c.store, sig_id)
	if sig == nil || len(sig.type_params) == 0 {
		return sig_id
	}
	tp_stack: [8]ct.Type_Id = ---
	tps, tp_heap := _stack_or_heap_copy(sig.type_params, tp_stack[:], c.heap_alloc)
	defer if tp_heap {
		delete(tps, c.heap_alloc)
	}
	local_stack: [8]ct.Type_Id = ---
	rep_stack: [8]ct.Type_Id = ---
	locals, l_heap := _stack_or_heap_alloc(ct.Type_Id, local_stack[:], len(tps), c.heap_alloc)
	reps, r_heap := _stack_or_heap_alloc(ct.Type_Id, rep_stack[:], len(tps), c.heap_alloc)
	defer {
		if l_heap {
			delete(locals, c.heap_alloc)
		}
		if r_heap {
			delete(reps, c.heap_alloc)
		}
	}
	n := 0
	for tp in tps {
		if _find_inference_info(infos, tp) != nil {
			continue
		}
		if n < len(locals) {
			locals[n] = tp
			reps[n] = ct.TYPE_UNKNOWN
			n += 1
		}
	}
	if n == 0 {
		return sig_id
	}
	mapper, m_err := ct.make_array_mapper(&c.store, locals[:n], reps[:n])
	if m_err != nil || mapper == ct.MAPPER_ID_NONE {
		return sig_id
	}
	return instantiate_signature(c, sig_id, mapper, true)
}

@(private = "file", require_results)
_mapper_contains_const_tparam :: proc(
	c: ^Checker,
	mapper_id: ct.Mapper_Id,
	tparams: []ct.Type_Id,
	depth: int,
	visited: ^_Type_Visit_Set,
) -> bool {
	if mapper_id == ct.MAPPER_ID_NONE || depth >= 10 {
		return false
	}
	m := ct.store_mapper(&c.store, mapper_id)
	if m == nil {
		return false
	}
	switch m.kind {
	case .Identity:
		return false
	case .Simple:
		return _type_contains_const_tparam(c, ct.Type_Id(m.b), tparams, depth + 1, visited)
	case .Array:
		for tgt in ct.store_type_list(&c.store, ct.Type_List_Id(m.b)) {
			if _type_contains_const_tparam(c, tgt, tparams, depth + 1, visited) {
				return true
			}
		}
		return false
	case .Composite, .Merged:
		return _mapper_contains_const_tparam(c, ct.Mapper_Id(m.a), tparams, depth + 1, visited) ||
			_mapper_contains_const_tparam(c, ct.Mapper_Id(m.b), tparams, depth + 1, visited)
	}
	return false
}

@(private = "file", require_results)
_mapper_targets_mention_any_info :: proc(
	c: ^Checker,
	mapper_id: ct.Mapper_Id,
	infos: []Inference_Info,
	depth: int,
	visited: ^_Type_Visit_Set,
) -> bool {
	if mapper_id == ct.MAPPER_ID_NONE || depth >= 10 {
		return false
	}
	m := ct.store_mapper(&c.store, mapper_id)
	if m == nil {
		return false
	}
	switch m.kind {
	case .Identity:
		return false
	case .Simple:
		return _type_mentions_any_info(c, ct.Type_Id(m.b), infos, depth + 1, visited)
	case .Array:
		for tgt in ct.store_type_list(&c.store, ct.Type_List_Id(m.b)) {
			if _type_mentions_any_info(c, tgt, infos, depth + 1, visited) {
				return true
			}
		}
		return false
	case .Composite, .Merged:
		return _mapper_targets_mention_any_info(c, ct.Mapper_Id(m.a), infos, depth + 1, visited) ||
			_mapper_targets_mention_any_info(c, ct.Mapper_Id(m.b), infos, depth + 1, visited)
	}
	return false
}

// Returns true iff the conditional type's AST node `cond_decl` is lexically nested inside
// the declaring owner of at least one type parameter in `infos`.
// Only lexically nested conditionals can capture an unbound outer inference type parameter
// directly without going through `cd.mapper` (already inspected by `_mapper_targets_mention_any_info`).
@(private = "file", require_results)
_cond_decl_in_any_info_scope :: proc(
	c: ^Checker,
	cond_decl: binder.Node_Ref,
	infos: []Inference_Info,
) -> bool {
	if c == nil || c.pb == nil || cond_decl == binder.NODE_REF_NONE || len(infos) == 0 {
		return false
	}
	f := binder.get_file(c.pb, cond_decl.file)
	if f == nil || int(cond_decl.node) >= len(f.parents) {
		return false
	}
	for &info in infos {
		tp := ct.store_type_param(&c.store, info.type_param)
		if tp == nil || tp.decl == binder.NODE_REF_NONE || tp.decl.file != cond_decl.file {
			continue
		}
		if int(tp.decl.node) >= len(f.parents) {
			continue
		}
		owner := f.parents[tp.decl.node]
		if owner != syntax.NODE_ID_NONE && int(owner) < len(f.nodes) {
			if _, is_tpd := f.nodes[owner].(^ast.Ts_Type_Parameter_Declaration); is_tpd {
				if int(owner) < len(f.parents) {
					owner = f.parents[owner]
				}
			}
		}
		if owner == syntax.NODE_ID_NONE {
			continue
		}
		cur := cond_decl.node
		for step := 0; cur != syntax.NODE_ID_NONE && int(cur) < len(f.parents) && step < 64; step += 1 {
			if cur == owner {
				return true
			}
			cur = f.parents[cur]
		}
	}
	return false
}

@(private = "package", require_results)
_type_mentions_any_info :: proc(
	c: ^Checker,
	id: ct.Type_Id,
	infos: []Inference_Info,
	depth: int,
	visited: ^_Type_Visit_Set = nil,
) -> bool {
	if depth >= 10 || id < ct.TYPE_FIRST_DYNAMIC || _is_no_infer_type(c, id) {
		return false
	}
	if _find_inference_info(infos, id) != nil {
		return true
	}
	if !could_contain_type_variables(c, id) {
		return false
	}
	local_v: _Type_Visit_Set = ---
	v := visited
	if v == nil {
		local_v.len = 0
		v = &local_v
	}
	if !_type_visit_enter(v, id) {
		return false
	}
	h := ct.store_header(&c.store, id)
	if h == nil {
		return false
	}
	#partial switch h.kind {
	case .Union:
		if u := ct.store_union(&c.store, id); u != nil {
			for m in u.types {
				if _type_mentions_any_info(c, m, infos, depth + 1, v) {
					return true
				}
			}
		}
	case .Intersection:
		if inter := ct.store_intersection(&c.store, id); inter != nil {
			for m in inter.types {
				if _type_mentions_any_info(c, m, infos, depth + 1, v) {
					return true
				}
			}
		}
	case .Tuple:
		if tup := ct.store_tuple(&c.store, id); tup != nil {
			for e in tup.elem_types {
				if _type_mentions_any_info(c, e, infos, depth + 1, v) {
					return true
				}
			}
		}
	case .Template_Literal:
		if tpl := ct.store_template_literal(&c.store, id); tpl != nil {
			for t in tpl.types {
				if _type_mentions_any_info(c, t, infos, depth + 1, v) {
					return true
				}
			}
		}
	case .String_Mapping:
		if sm := ct.store_string_mapping(&c.store, id); sm != nil {
			return _type_mentions_any_info(c, sm.target, infos, depth + 1, v)
		}
	case .Mapped:
		if md := ct.store_mapped(&c.store, id); md != nil {
			md_val := md^
			if md_val.mapper != ct.MAPPER_ID_NONE {
				if _mapper_targets_mention_any_info(c, md_val.mapper, infos, depth + 1, v) {
					return true
				}
				unbound_buf: [16]Inference_Info = ---
				unbound_len := 0
				for info in infos {
					if _, bound := ct.mapper_lookup(&c.store, md_val.mapper, info.type_param); !bound {
						if unbound_len < len(unbound_buf) {
							unbound_buf[unbound_len] = info
							unbound_len += 1
						}
					}
				}
				if unbound_len == 0 {
					return false
				}
				unbound := unbound_buf[:unbound_len]
				return _type_mentions_any_info(c, md_val.constraint_type, unbound, depth + 1, v) ||
					_type_mentions_any_info(c, md_val.template_type, unbound, depth + 1, v)
			}
			return _type_mentions_any_info(c, md_val.constraint_type, infos, depth + 1, v) ||
				_type_mentions_any_info(c, md_val.template_type, infos, depth + 1, v)
		}
	case .Index:
		if ix := ct.store_index_type(&c.store, id); ix != nil {
			return _type_mentions_any_info(c, ix.target, infos, depth + 1, v)
		}
	case .Indexed_Access:
		if ia := ct.store_indexed_access(&c.store, id); ia != nil {
			return _type_mentions_any_info(c, ia.object_type, infos, depth + 1, v) ||
				_type_mentions_any_info(c, ia.index_type, infos, depth + 1, v)
		}
	case .Substitution:
		if sub := ct.store_substitution(&c.store, id); sub != nil {
			if sub.is_no_infer {
				return false
			}
			return _type_mentions_any_info(c, sub.base_type, infos, depth + 1, v) ||
				_type_mentions_any_info(c, sub.constraint, infos, depth + 1, v)
		}
	case .Conditional:
		if cd := ct.store_conditional(&c.store, id); cd != nil {
			cd_val := cd^
			// Check already-instantiated branches and mapper targets against full `infos`.
			if _type_mentions_any_info(c, cd_val.resolved_true, infos, depth + 1, v) ||
				_type_mentions_any_info(c, cd_val.resolved_false, infos, depth + 1, v) ||
				_mapper_targets_mention_any_info(c, cd_val.mapper, infos, depth + 1, v) {
				return true
			}
			// Raw uninstantiated fields (`check_type`, `extends_type`, `true_type`, `false_type`)
			// must only be matched against `infos` NOT already shadowed/substituted by `cd_val.mapper`!
			raw_infos := infos
			unbound_buf: [16]Inference_Info = ---
			if cd_val.mapper != ct.MAPPER_ID_NONE {
				unbound_len := 0
				for info in infos {
					if _, bound := ct.mapper_lookup(&c.store, cd_val.mapper, info.type_param); !bound {
						if unbound_len < len(unbound_buf) {
							unbound_buf[unbound_len] = info
							unbound_len += 1
						}
					}
				}
				raw_infos = unbound_buf[:unbound_len]
			}
			if len(raw_infos) > 0 {
				if _type_mentions_any_info(c, cd_val.check_type, raw_infos, depth + 1, v) ||
					_type_mentions_any_info(c, cd_val.extends_type, raw_infos, depth + 1, v) ||
					_type_mentions_any_info(c, cd_val.true_type, raw_infos, depth + 1, v) ||
					_type_mentions_any_info(c, cd_val.false_type, raw_infos, depth + 1, v) {
					return true
				}
				// Lazy conditional branches (`true_type` / `false_type` unresolved) can only
				// lexically reference an unbound outer inference type parameter (without going
				// through `cd_val.mapper`, already checked above) when the conditional's AST node
				// is nested inside that type parameter's declaring owner scope.
				if depth < 6 && cd_val.decl != binder.NODE_REF_NONE &&
					(cd_val.true_type == ct.TYPE_NONE || cd_val.false_type == ct.TYPE_NONE) &&
					_cond_decl_in_any_info_scope(c, cd_val.decl, raw_infos) {
					saved_diags := c.diags
					c.diags = nil
					defer c.diags = saved_diags
					if cd_val.true_type == ct.TYPE_NONE && cd_val.resolved_true == ct.TYPE_NONE {
						if _type_mentions_any_info(c, get_conditional_true_type(c, id), infos, depth + 1, v) {
							return true
						}
					}
					if cd_val.false_type == ct.TYPE_NONE && cd_val.resolved_false == ct.TYPE_NONE {
						if _type_mentions_any_info(c, get_conditional_false_type(c, id), infos, depth + 1, v) {
							return true
						}
					}
				}
			}
		}
	case .Object:
		if obj := ct.store_object(&c.store, id); obj != nil {
			for a in ct.object_type_args(&c.store, obj) {
				if _type_mentions_any_info(c, a, infos, depth + 1, v) {
					return true
				}
			}
			if .Reference not_in h.object_flags {
				if (.Instantiated in h.object_flags) && (.Members_Resolved not_in h.object_flags) && obj.target != ct.TYPE_NONE {
					has_placeholder := false
					for &info in infos {
						if ct.store_kind(&c.store, info.type_param) != .Type_Parameter {
							has_placeholder = true
							break
						}
					}
					if has_placeholder {
						// Reverse-mapped inference looks for a synthesized `T[K]` `.Indexed_Access`
						// placeholder that only appears after applying `obj.mapper` to `obj.target`.
						ensure_object_members_resolved(c, id)
						obj = ct.store_object(&c.store, id)
						if obj == nil {
							return false
						}
					} else {
						if _type_mentions_any_info(c, obj.target, infos, depth + 1, v) ||
							_mapper_targets_mention_any_info(c, obj.mapper, infos, depth + 1, v) {
							return true
						}
						return false
					}
				}
				for p in ct.object_props(&c.store, obj) {
					if _type_mentions_any_info(c, p.type_id, infos, depth + 1, v) {
						return true
					}
				}
				for ii in ct.object_index_infos(&c.store, obj) {
					if _type_mentions_any_info(c, ii.key_type, infos, depth + 1, v) ||
						_type_mentions_any_info(c, ii.value_type, infos, depth + 1, v) {
						return true
					}
				}
				for sid in ct.object_call_sigs(&c.store, obj) {
					if sig := ct.store_signature(&c.store, sid); sig != nil {
						if _type_mentions_any_info(c, sig.return_type, infos, depth + 1, v) ||
							_type_mentions_any_info(c, sig.this_param, infos, depth + 1, v) ||
							_type_mentions_any_info(c, sig.predicate.type_id, infos, depth + 1, v) {
							return true
						}
						for prm in sig.params {
							if _type_mentions_any_info(c, prm.type_id, infos, depth + 1, v) {
								return true
							}
						}
					}
				}
				for sid in ct.object_construct_sigs(&c.store, obj) {
					if sig := ct.store_signature(&c.store, sid); sig != nil {
						if _type_mentions_any_info(c, sig.return_type, infos, depth + 1, v) ||
							_type_mentions_any_info(c, sig.this_param, infos, depth + 1, v) ||
							_type_mentions_any_info(c, sig.predicate.type_id, infos, depth + 1, v) {
							return true
						}
						for prm in sig.params {
							if _type_mentions_any_info(c, prm.type_id, infos, depth + 1, v) {
								return true
							}
						}
					}
				}
			}
		}
	}
	return false
}

@(private = "file", require_results)
_is_type_param_top_level_in_return :: proc(
	c: ^Checker,
	sig: ^ct.Signature,
	tp: ct.Type_Id,
) -> bool {
	if sig == nil {
		return false
	}
	if sig.predicate.kind != .None && sig.predicate.type_id != ct.TYPE_NONE {
		return _is_tp_top_level_in_type(c, sig.predicate.type_id, tp, 0)
	}
	return _is_tp_top_level_in_type(c, sig.return_type, tp, 0)
}

@(private = "file", require_results)
_is_tp_top_level_in_type :: proc(c: ^Checker, t, tp: ct.Type_Id, depth: int) -> bool {
	if depth >= 4 || t == ct.TYPE_NONE {
		return false
	}
	if t == tp {
		return true
	}
	k := ct.store_kind(&c.store, t)
	if k == .Union {
		if u := ct.store_union(&c.store, t); u != nil {
			for m in u.types {
				if _is_tp_top_level_in_type(c, m, tp, depth + 1) {
					return true
				}
			}
		}
	} else if k == .Intersection {
		if inter := ct.store_intersection(&c.store, t); inter != nil {
			for m in inter.types {
				if _is_tp_top_level_in_type(c, m, tp, depth + 1) {
					return true
				}
			}
		}
	} else if k == .Conditional {
		if cd := ct.store_conditional(&c.store, t); cd != nil {
			return _is_tp_top_level_in_type(c, cd.true_type, tp, depth + 1) ||
				_is_tp_top_level_in_type(c, cd.false_type, tp, depth + 1)
		}
	}
	return false
}

// Unwrap a single generic call signature on `contextual_return_type` (`<A...>(...) => ...`)
// into a non-generic signature with the same parameter/return types so Pass 0 infers
// outer type parameters to the rigid `<A...>` type parameters instead of erasing `<A...>` to `unknown`
// (matching tsgo `checker.go:9519-9524`, e.g. `const f: <A>(x: A) => A[] = wrap(x => [x])`).
@(private = "package", require_results)
_unwrap_generic_contextual_return_for_pass0 :: proc(
	c: ^Checker,
	ctx_ret: ct.Type_Id,
	sig_ret: ct.Type_Id,
) -> ct.Type_Id {
	if ctx_ret < ct.TYPE_FIRST_DYNAMIC || sig_ret < ct.TYPE_FIRST_DYNAMIC {
		return ctx_ret
	}
	if ct.store_kind(&c.store, ctx_ret) != .Object || ct.store_kind(&c.store, sig_ret) != .Object {
		return ctx_ret
	}
	ensure_object_members_resolved(c, ctx_ret)
	ensure_object_members_resolved(c, sig_ret)
	cobj := ct.store_object(&c.store, ctx_ret)
	sobj := ct.store_object(&c.store, sig_ret)
	if cobj == nil || sobj == nil {
		return ctx_ret
	}
	ccalls := ct.object_call_sigs(&c.store, cobj)
	scalls := ct.object_call_sigs(&c.store, sobj)
	if len(ccalls) != 1 || len(scalls) != 1 {
		return ctx_ret
	}
	csig_ptr := ct.store_signature(&c.store, ccalls[0])
	ssig_ptr := ct.store_signature(&c.store, scalls[0])
	if csig_ptr == nil || ssig_ptr == nil || len(csig_ptr.type_params) == 0 || len(ssig_ptr.type_params) > 0 {
		return ctx_ret
	}
	unwrapped := csig_ptr^
	unwrapped.type_params = nil
	unwrapped.target = ct.SIG_ID_NONE
	unwrapped.mapper = ct.MAPPER_ID_NONE
	sid, err := ct.store_add_signature(&c.store, unwrapped)
	if err != nil {
		return ctx_ret
	}
	obj_id, oerr := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	if oerr != nil {
		return ctx_ret
	}
	sigs := [1]ct.Sig_Id{sid}
	_ = ct.object_freeze_members(&c.store, obj_id, nil, sigs[:])
	return obj_id
}

// Return true iff `arg_t` is a single-signature generic function value passed against a
// single-signature non-generic callable `pt` whose parameter types reference at least one
// unfixed outer inference target in `infos` (so instantiating `arg_t` should be deferred until
// after Pass 1 + empty variadic rest inference finishes!).
@(private = "package", require_results)
_should_defer_generic_fn_arg :: proc(
	c: ^Checker,
	arg_t: ct.Type_Id,
	pt: ct.Type_Id,
	infos: []Inference_Info,
) -> bool {
	if arg_t < ct.TYPE_FIRST_DYNAMIC || pt < ct.TYPE_FIRST_DYNAMIC || len(infos) == 0 {
		return false
	}
	if ct.store_kind(&c.store, arg_t) != .Object || ct.store_kind(&c.store, pt) != .Object {
		return false
	}
	if !could_contain_type_variables(c, pt) {
		return false
	}
	// Preserve lazy member materialization on unmaterialized generic references.
	if ah := ct.store_header(&c.store, arg_t); ah != nil && (.Members_Resolved not_in ah.object_flags) &&
		((.Reference in ah.object_flags) || (.Instantiated in ah.object_flags)) {
		if raw_aobj := ct.store_object(&c.store, arg_t); raw_aobj != nil && raw_aobj.target != ct.TYPE_NONE {
			ensure_object_members_resolved(c, raw_aobj.target)
			if tobj := ct.store_object(&c.store, raw_aobj.target); tobj != nil {
				tcalls := ct.object_call_sigs(&c.store, tobj)
				if len(tcalls) != 1 {
					return false
				}
				if tsig := ct.store_signature(&c.store, tcalls[0]); tsig == nil || len(tsig.type_params) == 0 {
					return false
				}
			}
		}
	}
	ensure_object_members_resolved(c, arg_t)
	aobj := ct.store_object(&c.store, arg_t)
	if aobj == nil {
		return false
	}
	acalls := ct.object_call_sigs(&c.store, aobj)
	if len(acalls) != 1 {
		return false
	}
	asig := ct.store_signature(&c.store, acalls[0])
	if asig == nil || len(asig.type_params) == 0 {
		return false
	}
	ensure_object_members_resolved(c, pt)
	pobj := ct.store_object(&c.store, pt)
	if pobj == nil {
		return false
	}
	pcalls := ct.object_call_sigs(&c.store, pobj)
	if len(pcalls) != 1 {
		return false
	}
	psig := ct.store_signature(&c.store, pcalls[0])
	if psig == nil || len(psig.type_params) > 0 {
		return false
	}
	if psig.this_param != ct.TYPE_NONE && _type_mentions_any_info(c, psig.this_param, infos, 0) {
		return true
	}
	for p in psig.params {
		if _type_mentions_any_info(c, p.type_id, infos, 0) {
			return true
		}
	}
	return false
}

// When passing a generic function value (e.g. `list: <T>(a: T) => T[]`, `box`, `zip`) to a
// higher-order generic call whose Pass 0 / Pass 1 already supplied concrete/rigid types for
// the callback's parameter types (e.g. `compose(list, box)` under `<T>(x: T) => Box<T[]>`),
// instantiate the generic function argument against the partial contextual target signature!
@(private = "package", require_results)
_try_instantiate_generic_fn_arg_with_partial_ctx :: proc(
	c: ^Checker,
	arg_t: ct.Type_Id,
	pt: ct.Type_Id,
	tparams: []ct.Type_Id,
	infos: []Inference_Info,
	sig: ^ct.Signature,
) -> (ct.Type_Id, bool) {
	if arg_t < ct.TYPE_FIRST_DYNAMIC || pt < ct.TYPE_FIRST_DYNAMIC {
		return ct.TYPE_NONE, false
	}
	if ct.store_kind(&c.store, arg_t) != .Object || ct.store_kind(&c.store, pt) != .Object {
		return ct.TYPE_NONE, false
	}
	// Preserve lazy member materialization on unmaterialized generic references (e.g. 50-method
	// `BigCallable<number>`): inspect the generic `target` first so non-generic callables bail in O(1)!
	if ah := ct.store_header(&c.store, arg_t); ah != nil && (.Members_Resolved not_in ah.object_flags) &&
		((.Reference in ah.object_flags) || (.Instantiated in ah.object_flags)) {
		if raw_aobj := ct.store_object(&c.store, arg_t); raw_aobj != nil && raw_aobj.target != ct.TYPE_NONE {
			ensure_object_members_resolved(c, raw_aobj.target)
			if tobj := ct.store_object(&c.store, raw_aobj.target); tobj != nil {
				tcalls := ct.object_call_sigs(&c.store, tobj)
				if len(tcalls) != 1 {
					return ct.TYPE_NONE, false
				}
				if tsig := ct.store_signature(&c.store, tcalls[0]); tsig == nil || len(tsig.type_params) == 0 {
					return ct.TYPE_NONE, false
				}
			}
		}
	}
	ensure_object_members_resolved(c, arg_t)
	aobj := ct.store_object(&c.store, arg_t)
	if aobj == nil {
		return ct.TYPE_NONE, false
	}
	acalls := ct.object_call_sigs(&c.store, aobj)
	if len(acalls) != 1 {
		return ct.TYPE_NONE, false
	}
	asig := ct.store_signature(&c.store, acalls[0])
	if asig == nil || len(asig.type_params) == 0 {
		return ct.TYPE_NONE, false
	}
	pm := _build_partial_inference_mapper(c, tparams, infos, sig)
	inst_pt := instantiate_type(c, pt, pm) if pm != ct.MAPPER_ID_NONE else pt
	if inst_pt == ct.TYPE_NONE || ct.store_kind(&c.store, inst_pt) != .Object {
		return ct.TYPE_NONE, false
	}
	ensure_object_members_resolved(c, inst_pt)
	pobj := ct.store_object(&c.store, inst_pt)
	if pobj == nil {
		return ct.TYPE_NONE, false
	}
	pcalls := ct.object_call_sigs(&c.store, pobj)
	if len(pcalls) != 1 {
		return ct.TYPE_NONE, false
	}
	psig := ct.store_signature(&c.store, pcalls[0])
	if psig == nil || len(psig.type_params) > 0 || !_sig_has_concrete_non_any_param(c, psig) {
		return ct.TYPE_NONE, false
	}
	// Require all target params to be free of unfixed outer inference variables.
	if psig.this_param != ct.TYPE_NONE && _type_mentions_any_info(c, psig.this_param, infos, 0) {
		return ct.TYPE_NONE, false
	}
	for p in psig.params {
		if _type_mentions_any_info(c, p.type_id, infos, 0) {
			return ct.TYPE_NONE, false
		}
	}
	inst_sid, ok := instantiate_generic_sig_for_target(c, acalls[0], psig, false, false)
	if !ok {
		return ct.TYPE_NONE, false
	}
	new_obj, oerr := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	if oerr != nil {
		return ct.TYPE_NONE, false
	}
	sigs := [1]ct.Sig_Id{inst_sid}
	_ = ct.object_freeze_members(&c.store, new_obj, nil, sigs[:])
	return new_obj, true
}

@(private = "package", require_results)
_strip_undefined_for_infer :: proc(c: ^Checker, id: ct.Type_Id) -> ct.Type_Id {
	if ct.store_kind(&c.store, id) != .Union {
		return id
	}
	u := ct.store_union(&c.store, id)
	if u == nil {
		return id
	}
	kept, err := make([dynamic]ct.Type_Id, 0, len(u.types), c.heap_alloc)
	if err != nil {
		return id
	}
	defer delete(kept)
	for m in u.types {
		if m != ct.TYPE_UNDEFINED {
			_, _ = append(&kept, m)
		}
	}
	if len(kept) == 0 {
		return id
	}
	res, _ := ct.make_union(&c.store, kept[:])
	return res
}
