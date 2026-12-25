#+vet explicit-allocators
package lint_type_aware

import "core:fmt"
import "core:math"
import "core:strings"
import "mimir:ast"
import "mimir:str"
import binder "mimir_check:binder"
import checker "mimir_check:checker"
import ct "mimir_check:types"

// Maximum recursion depth when walking composite/wrapper types.
@(private = "file")
MAX_TYPE_WALK_DEPTH :: 12

// =============================================================================
// Expression & Type-Node Query Wrappers
// =============================================================================

// Query the resolved type of `expr` in `file_id` without emitting checker diagnostics.
@(require_results)
query_expr_type :: proc(
	c: ^checker.Checker,
	file_id: binder.File_Id,
	expr: ast.Expr,
) -> ct.Type_Id {
	if c == nil || expr == nil {
		return ct.TYPE_NONE
	}
	save_diags := c.diags
	c.diags = nil
	defer c.diags = save_diags

	nid := ast.expr_id(expr)
	tid := checker.get_type_at_node(c, file_id, nid)
	if tid == ct.TYPE_NONE {
		tid = checker.check_expr(c, file_id, expr)
	}
	return tid
}

// Query the resolved type of a TypeScript type annotation node without emitting diagnostics.
@(require_results)
query_type_node :: proc(
	c: ^checker.Checker,
	file_id: binder.File_Id,
	tn: ast.Ts_Type,
) -> ct.Type_Id {
	if c == nil || tn == nil {
		return ct.TYPE_NONE
	}
	save_diags := c.diags
	c.diags = nil
	defer c.diags = save_diags

	return checker.get_type_from_type_node(c, file_id, tn)
}

// Unwrap transparent algebra/substitution wrappers while leaving `Type_Parameter` intact
// so callers can apply generic FP guards cleanly.
@(require_results)
unwrap_query_type :: proc(c: ^checker.Checker, tid: ct.Type_Id, depth: int = 0) -> ct.Type_Id {
	if c == nil || tid == ct.TYPE_NONE || depth >= MAX_TYPE_WALK_DEPTH {
		return tid
	}
	ta := &c.store
	h := ct.store_header(ta, tid)
	if h == nil {
		return tid
	}
	#partial switch h.kind {
	case .Substitution:
		if sub := ct.store_substitution(ta, tid); sub != nil && sub.base_type != ct.TYPE_NONE {
			return unwrap_query_type(c, sub.base_type, depth + 1)
		}
	case .Mapped:
		resolved := checker.resolve_mapped_type(c, tid)
		if resolved != ct.TYPE_NONE && resolved != tid {
			return unwrap_query_type(c, resolved, depth + 1)
		}
	case .Conditional:
		resolved := checker.evaluate_conditional_type(c, tid)
		if resolved != ct.TYPE_NONE && resolved != tid {
			return unwrap_query_type(c, resolved, depth + 1)
		}
	case .Indexed_Access:
		if ia := ct.store_indexed_access(ta, tid); ia != nil {
			if ia.simplified_for_reading != ct.TYPE_NONE && ia.simplified_for_reading != tid {
				return unwrap_query_type(c, ia.simplified_for_reading, depth + 1)
			}
		}
	}
	return tid
}

// =============================================================================
// Core FP Guards: Any / Unknown / Error / Opaque / Unresolved
// =============================================================================

// Return true iff `tid` is `any`, `unknown`, `error`, `TYPE_NONE`, or an invalid handle.
// CRITICAL FP guard: rules must never emit false positives on unresolved/any/unknown types.
@(require_results)
is_any_or_unknown_or_error :: proc "contextless" (ta: ^ct.Type_Store, tid: ct.Type_Id) -> bool {
	if ta == nil || tid == ct.TYPE_NONE || tid == ct.TYPE_ERROR || tid == ct.TYPE_ANY || tid == ct.TYPE_UNKNOWN || tid == ct.TYPE_AUTO || tid == ct.TYPE_WILDCARD {
		return true
	}
	h := ct.store_header(ta, tid)
	if h == nil {
		return true
	}
	return (h.flags & ct.Type_Flags{.Any, .Unknown, .Error_Flag}) != {}
}

// Return true iff `tid` is `any`, `error`, `TYPE_NONE`, `TYPE_AUTO`, `TYPE_WILDCARD`, or
// recursively contains `any` or `error` inside unions, intersections, tuples, or generic type args.
// Used by `ts/no-unnecessary-type-assertion` so `any[] as UnresolvedType[]` (`any[]` vs `error[]`)
// is never misclassified as redundant.
@(require_results)
contains_any_or_error :: proc "contextless" (ta: ^ct.Type_Store, tid: ct.Type_Id, depth: int = 0) -> bool {
	if ta == nil || depth >= MAX_TYPE_WALK_DEPTH {
		return true
	}
	if tid == ct.TYPE_NONE || tid == ct.TYPE_ERROR || tid == ct.TYPE_ANY || tid == ct.TYPE_AUTO || tid == ct.TYPE_WILDCARD {
		return true
	}
	h := ct.store_header(ta, tid)
	if h == nil {
		return true
	}
	if (h.flags & ct.Type_Flags{.Any, .Error_Flag}) != {} {
		return true
	}
	#partial switch h.kind {
	case .Union:
		u := ct.store_union(ta, tid)
		if u == nil {
			return false
		}
		for m in u.types {
			if contains_any_or_error(ta, m, depth + 1) {
				return true
			}
		}
	case .Intersection:
		inter := ct.store_intersection(ta, tid)
		if inter == nil {
			return false
		}
		for m in inter.types {
			if contains_any_or_error(ta, m, depth + 1) {
				return true
			}
		}
	case .Tuple:
		tup := ct.store_tuple(ta, tid)
		if tup == nil {
			return false
		}
		for m in tup.elem_types {
			if contains_any_or_error(ta, m, depth + 1) {
				return true
			}
		}
	case .Object:
		obj := ct.store_object(ta, tid)
		if obj == nil {
			return false
		}
		for arg in ct.object_type_args(ta, obj) {
			if contains_any_or_error(ta, arg, depth + 1) {
				return true
			}
		}
	}
	return false
}

// Return true iff `tid` (or any union/intersection constituent) is `any`, `unknown`, `error`,
// or an unresolved/instantiable generic type (`Type_Parameter`, `Indexed_Access`, `Conditional`,
// `Index`, `Mapped`, `Substitution`).
@(require_results)
is_opaque_or_unresolved :: proc "contextless" (ta: ^ct.Type_Store, tid: ct.Type_Id, depth: int = 0) -> bool {
	if depth >= MAX_TYPE_WALK_DEPTH || is_any_or_unknown_or_error(ta, tid) {
		return true
	}
	h := ct.store_header(ta, tid)
	if h == nil {
		return true
	}
	if (h.flags & ct.TYPE_FLAGS_INSTANTIABLE) != {} {
		return true
	}
	#partial switch h.kind {
	case .Type_Parameter, .Index, .Indexed_Access, .Conditional, .Mapped, .Substitution:
		return true
	case .Union:
		u := ct.store_union(ta, tid)
		if u == nil || len(u.types) == 0 {
			return true
		}
		for m in u.types {
			if is_opaque_or_unresolved(ta, m, depth + 1) {
				return true
			}
		}
	case .Intersection:
		inter := ct.store_intersection(ta, tid)
		if inter == nil || len(inter.types) == 0 {
			return true
		}
		for m in inter.types {
			if is_opaque_or_unresolved(ta, m, depth + 1) {
				return true
			}
		}
	}
	return false
}

// =============================================================================
// Promise / Thenable Queries
// =============================================================================

// Return true iff `tid` is strictly a Promise or Thenable (for unions, ALL members must be
// thenables; e.g. `Promise<void> | undefined` returns false!).
@(require_results)
is_thenable :: proc(ta: ^ct.Type_Store, c: ^checker.Checker, tid: ct.Type_Id) -> bool {
	return is_promise_like_all(ta, c, tid)
}

// Return true iff every constituent of `tid` is a Promise/PromiseLike/structural thenable.
@(require_results)
is_promise_like_all :: proc(ta: ^ct.Type_Store, c: ^checker.Checker, tid: ct.Type_Id, depth: int = 0) -> bool {
	if ta == nil || c == nil || depth >= MAX_TYPE_WALK_DEPTH || is_any_or_unknown_or_error(ta, tid) {
		return false
	}
	cur := unwrap_query_type(c, tid)
	if is_any_or_unknown_or_error(ta, cur) {
		return false
	}
	h := ct.store_header(ta, cur)
	if h == nil {
		return false
	}
	if h.kind == .Union {
		u := ct.store_union(ta, cur)
		if u == nil || len(u.types) == 0 {
			return false
		}
		for m in u.types {
			if !is_promise_like_all(ta, c, m, depth + 1) {
				return false
			}
		}
		return true
	}
	return _is_single_thenable(ta, c, cur, depth)
}

// Return true iff `tid` is a thenable or a union containing at least one thenable
// (e.g., `Promise<void> | undefined` or `Promise<number> | number`).
@(require_results)
contains_thenable :: proc(ta: ^ct.Type_Store, c: ^checker.Checker, tid: ct.Type_Id, depth: int = 0) -> bool {
	if ta == nil || c == nil || depth >= MAX_TYPE_WALK_DEPTH || is_any_or_unknown_or_error(ta, tid) {
		return false
	}
	cur := unwrap_query_type(c, tid)
	if is_any_or_unknown_or_error(ta, cur) {
		return false
	}
	h := ct.store_header(ta, cur)
	if h == nil {
		return false
	}
	if h.kind == .Union {
		u := ct.store_union(ta, cur)
		if u == nil {
			return false
		}
		for m in u.types {
			if contains_thenable(ta, c, m, depth + 1) {
				return true
			}
		}
		return false
	}
	return _is_single_thenable(ta, c, cur, depth)
}

@(private = "file", require_results)
_is_single_thenable :: proc(ta: ^ct.Type_Store, c: ^checker.Checker, tid: ct.Type_Id, depth: int) -> bool {
	if depth >= MAX_TYPE_WALK_DEPTH || is_any_or_unknown_or_error(ta, tid) {
		return false
	}
	h := ct.store_header(ta, tid)
	if h == nil {
		return false
	}
	#partial switch h.kind {
	case .Intersection:
		inter := ct.store_intersection(ta, tid)
		if inter == nil {
			return false
		}
		for m in inter.types {
			if _is_single_thenable(ta, c, m, depth + 1) {
				return true
			}
		}
		return false

	case .Type_Parameter:
		con := checker.get_type_param_constraint(c, tid)
		if con != ct.TYPE_NONE && con != tid {
			return is_promise_like_all(ta, c, con, depth + 1)
		}
		return false

	case .Object:
		if _symbol_is_promise(c, h.symbol) {
			return true
		}
		obj := ct.store_object(ta, tid)
		if obj != nil && obj.target != ct.TYPE_NONE {
			if th := ct.store_header(ta, obj.target); th != nil && _symbol_is_promise(c, th.symbol) {
				return true
			}
		}
		// Structural thenable: object/interface with a callable `.then` property.
		if prop, ok := checker.get_property_of_type(c, tid, c.atom_then); ok {
			if _is_callable_then_method(ta, c, prop.type_id) {
				return true
			}
		}
		return false
	}
	return false
}

@(private = "file", require_results)
_symbol_is_promise :: proc "contextless" (c: ^checker.Checker, sym_id: binder.Symbol_Id) -> bool {
	if sym_id == binder.SYMBOL_ID_NONE {
		return false
	}
	if (c.global_promise_sym != binder.SYMBOL_ID_NONE && sym_id == c.global_promise_sym) ||
		(c.global_promise_like_sym != binder.SYMBOL_ID_NONE && sym_id == c.global_promise_like_sym) {
		return true
	}
	name := _symbol_name_str(c, sym_id)
	return name == "Promise" || name == "PromiseLike"
}

@(private = "file", require_results)
_is_callable_then_method :: proc(ta: ^ct.Type_Store, c: ^checker.Checker, tid: ct.Type_Id, depth: int = 0) -> bool {
	if tid == ct.TYPE_NONE || depth >= 6 {
		return false
	}
	// Strip null/undefined in case `.then` is optional (`then?(...)`).
	if tid == ct.TYPE_UNDEFINED || tid == ct.TYPE_NULL {
		return false
	}
	h := ct.store_header(ta, tid)
	if h == nil {
		return false
	}
	sym := h.symbol
	#partial switch h.kind {
	case .Union:
		u := ct.store_union(ta, tid)
		if u == nil {
			return false
		}
		u_types := u.types
		for m in u_types {
			if _is_callable_then_method(ta, c, m, depth + 1) {
				return true
			}
		}
		return false
	case .Intersection:
		inter := ct.store_intersection(ta, tid)
		if inter == nil {
			return false
		}
		inter_types := inter.types
		for m in inter_types {
			if _is_callable_then_method(ta, c, m, depth + 1) {
				return true
			}
		}
		return false
	case .Object:
		checker.ensure_object_members_resolved(c, tid)
		obj := ct.store_object(ta, tid)
		if obj == nil {
			return false
		}
		call_sigs := ct.object_call_sigs(ta, obj)
		if len(call_sigs) > 0 {
			// Verify at least one call signature can be invoked as a thenable callback method.
			for sid in call_sigs {
				sig := ct.store_signature(ta, sid)
				if sig == nil {
					continue
				}
				if len(sig.params) == 0 {
					return true
				}
				p0 := sig.params[0].type_id
				if is_any_or_unknown_or_error(ta, p0) || _type_can_be_callable(ta, c, p0, 0) {
					return true
				}
			}
			return false
		}
		if _symbol_name_str(c, sym) == "Function" {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_type_can_be_callable :: proc(ta: ^ct.Type_Store, c: ^checker.Checker, tid: ct.Type_Id, depth: int) -> bool {
	if tid == ct.TYPE_NONE || depth >= 6 {
		return false
	}
	if is_any_or_unknown_or_error(ta, tid) {
		return true
	}
	h := ct.store_header(ta, tid)
	if h == nil {
		return false
	}
	sym := h.symbol
	#partial switch h.kind {
	case .Type_Parameter:
		return true
	case .Union:
		u := ct.store_union(ta, tid)
		if u == nil {
			return false
		}
		u_types := u.types
		for m in u_types {
			if _type_can_be_callable(ta, c, m, depth + 1) {
				return true
			}
		}
	case .Intersection:
		inter := ct.store_intersection(ta, tid)
		if inter == nil {
			return false
		}
		inter_types := inter.types
		for m in inter_types {
			if _type_can_be_callable(ta, c, m, depth + 1) {
				return true
			}
		}
	case .Object:
		checker.ensure_object_members_resolved(c, tid)
		obj := ct.store_object(ta, tid)
		if obj != nil && len(ct.object_call_sigs(ta, obj)) > 0 {
			return true
		}
		if _symbol_name_str(c, sym) == "Function" {
			return true
		}
	}
	return false
}

// =============================================================================
// Truthiness / Falsiness / Nullishness Queries
// =============================================================================

// Return true iff `tid` is strictly `null`, `undefined`, `void`, or a union of only nullish types.
@(require_results)
is_nullish :: proc "contextless" (ta: ^ct.Type_Store, tid: ct.Type_Id, depth: int = 0) -> bool {
	if ta == nil || depth >= MAX_TYPE_WALK_DEPTH || is_any_or_unknown_or_error(ta, tid) {
		return false
	}
	h := ct.store_header(ta, tid)
	if h == nil {
		return false
	}
	if (h.flags & ct.Type_Flags{.Null, .Undefined, .Void}) != {} {
		return true
	}
	if h.kind == .Union {
		u := ct.store_union(ta, tid)
		if u == nil || len(u.types) == 0 {
			return false
		}
		for m in u.types {
			if !is_nullish(ta, m, depth + 1) {
				return false
			}
		}
		return true
	}
	return false
}

// Return true iff `tid` is `null`, `undefined`, or `void`, or a union containing any of them.
@(require_results)
contains_nullish :: proc "contextless" (ta: ^ct.Type_Store, tid: ct.Type_Id, depth: int = 0) -> bool {
	if ta == nil || depth >= MAX_TYPE_WALK_DEPTH {
		return false
	}
	h := ct.store_header(ta, tid)
	if h == nil {
		return false
	}
	if (h.flags & ct.Type_Flags{.Null, .Undefined, .Void}) != {} {
		return true
	}
	if h.kind == .Union {
		u := ct.store_union(ta, tid)
		if u == nil {
			return false
		}
		for m in u.types {
			if contains_nullish(ta, m, depth + 1) {
				return true
			}
		}
	}
	return false
}

// Return true iff every runtime value of `tid` is guaranteed falsy (`null`, `undefined`, `void`,
// `never`, `false`, `0`, `NaN`, `""`, `0n`, or a union of only always-falsy types).
@(require_results)
is_always_falsy :: proc "contextless" (ta: ^ct.Type_Store, tid: ct.Type_Id, depth: int = 0) -> bool {
	if ta == nil || depth >= MAX_TYPE_WALK_DEPTH || is_any_or_unknown_or_error(ta, tid) {
		return false
	}
	h := ct.store_header(ta, tid)
	if h == nil {
		return false
	}
	if (h.flags & ct.Type_Flags{.Undefined, .Null, .Void, .Never}) != {} {
		return true
	}
	if h.kind == .Literal {
		lit := ct.store_literal(ta, tid)
		if lit == nil {
			return false
		}
		switch lit.kind {
		case .Boolean:
			return !lit.bool_val
		case .String:
			return len(lit.raw_text) == 0
		case .Number:
			return lit.num_val == 0 || math.is_nan(lit.num_val)
		case .BigInt:
			return lit.raw_text == "0" || lit.raw_text == "-0"
		}
	}
	if h.kind == .Union {
		u := ct.store_union(ta, tid)
		if u == nil || len(u.types) == 0 {
			return false
		}
		for m in u.types {
			if !is_always_falsy(ta, m, depth + 1) {
				return false
			}
		}
		return true
	}
	return false
}

// Return true iff every runtime value of `tid` is guaranteed truthy (non-empty objects, functions,
// tuples, symbols, `true`, non-empty string literals, non-zero numeric/bigint literals, or a union
// of only always-truthy types).
// FP GUARDS: returns false for `{}` (`TYPE_EMPTY_OBJECT` / empty anonymous interfaces), branded
// primitives (`string & { __tag: 1 }`), `any`, `unknown`, `error`, and instantiable types.
@(require_results)
is_always_truthy :: proc(ta: ^ct.Type_Store, c: ^checker.Checker, tid: ct.Type_Id, depth: int = 0) -> bool {
	if ta == nil || depth >= MAX_TYPE_WALK_DEPTH || is_opaque_or_unresolved(ta, tid) {
		return false
	}
	h := ct.store_header(ta, tid)
	if h == nil {
		return false
	}
	#partial switch h.kind {
	case .Intrinsic:
		// `object` (Non_Primitive) and `symbol` (ES_Symbol) are always truthy.
		return (h.flags & ct.Type_Flags{.Non_Primitive, .ES_Symbol}) != {}

	case .Unique_Symbol, .Tuple:
		return true

	case .Literal:
		lit := ct.store_literal(ta, tid)
		if lit == nil {
			return false
		}
		switch lit.kind {
		case .Boolean:
			return lit.bool_val
		case .String:
			return len(lit.raw_text) > 0
		case .Number:
			return lit.num_val != 0 && !math.is_nan(lit.num_val)
		case .BigInt:
			return lit.raw_text != "0" && lit.raw_text != "-0"
		}

	case .Object:
		if tid == ct.TYPE_EMPTY_OBJECT {
			return false
		}
		// Empty interfaces / `{}` (including empty generic interfaces `interface Empty<T> {}`)
		// can hold falsy primitives in TS (`const x: Empty<string> = 0`).
		if c != nil {
			checker.ensure_object_members_resolved(c, tid)
		}
		h = ct.store_header(ta, tid)
		obj := ct.store_object(ta, tid)
		if h == nil || obj == nil {
			return false
		}
		// `Object` interface itself accepts primitives in TS.
		if c != nil && c.global_object_sym != binder.SYMBOL_ID_NONE && h.symbol == c.global_object_sym {
			return false
		}
		if (.Class in h.object_flags) ||
			(.Is_Class_Instance in h.object_flags) ||
			(.Object_Literal in h.object_flags) ||
			(.Array_Literal in h.object_flags) ||
			len(ct.object_props(ta, obj)) > 0 ||
			len(ct.object_call_sigs(ta, obj)) > 0 ||
			len(ct.object_construct_sigs(ta, obj)) > 0 ||
			len(ct.object_index_infos(ta, obj)) > 0 {
			return true
		}
		if (.Reference in h.object_flags) && obj.target != ct.TYPE_NONE && obj.target != tid {
			if is_always_truthy(ta, c, obj.target, depth + 1) {
				return true
			}
		}
		for base in ct.object_base_types(ta, obj) {
			if base != ct.TYPE_NONE && base != tid && is_always_truthy(ta, c, base, depth + 1) {
				return true
			}
		}
		return false

	case .Union:
		u := ct.store_union(ta, tid)
		if u == nil || len(u.types) == 0 {
			return false
		}
		for m in u.types {
			if !is_always_truthy(ta, c, m, depth + 1) {
				return false
			}
		}
		return true

	case .Intersection:
		inter := ct.store_intersection(ta, tid)
		if inter == nil || len(inter.types) == 0 {
			return false
		}
		// Branded primitives like `string & { __brand: true }` can be falsy (`""`) at runtime!
		has_truthy := false
		for m in inter.types {
			mh := ct.store_header(ta, m)
			if mh == nil {
				return false
			}
			if (mh.flags & ct.Type_Flags{.String, .Number, .BigInt, .Boolean, .Undefined, .Null, .Void, .Any, .Unknown, .Error_Flag}) != {} {
				return false
			}
			if is_always_falsy(ta, m, depth + 1) {
				return false
			}
			if is_always_truthy(ta, c, m, depth + 1) {
				has_truthy = true
			}
		}
		return has_truthy
	}
	return false
}

// Return true iff `tid` can hold a runtime value that is falsy AND non-nullish
// (`false`, `0`, `NaN`, `""`, `0n`, `{}`/`Object`, branded primitives, or a union containing one).
@(require_results)
can_be_falsy_non_nullish :: proc(ta: ^ct.Type_Store, c: ^checker.Checker, tid: ct.Type_Id, depth: int = 0) -> bool {
	if ta == nil || depth >= MAX_TYPE_WALK_DEPTH || is_opaque_or_unresolved(ta, tid) {
		return true
	}
	h := ct.store_header(ta, tid)
	if h == nil {
		return true
	}
	if (h.flags & ct.Type_Flags{.Undefined, .Null, .Void, .Never}) != {} {
		return false
	}
	if (h.flags & ct.Type_Flags{.Boolean, .Number, .String, .BigInt, .Template_Literal, .String_Mapping}) != {} {
		return true
	}
	#partial switch h.kind {
	case .Literal:
		return is_always_falsy(ta, tid, depth + 1)
	case .Object:
		return !is_always_truthy(ta, c, tid, depth + 1)
	case .Union:
		u := ct.store_union(ta, tid)
		if u == nil {
			return false
		}
		for m in u.types {
			if can_be_falsy_non_nullish(ta, c, m, depth + 1) {
				return true
			}
		}
		return false
	case .Intersection:
		return !is_always_truthy(ta, c, tid, depth + 1)
	}
	return false
}

// =============================================================================
// Finite Union Enumeration (for `ts/switch-exhaustiveness`)
// =============================================================================

// Collect all finite enumerable members of `tid` (string/number/bigint/boolean/enum literals,
// `boolean`, `null`, `undefined`, `unique symbol`, and unions thereof) into `out`.
// Returns false if `tid` is non-finite (e.g., `string`, `number`, `any`, `unknown`, `object`, `T`).
@(require_results)
get_finite_union_members :: proc(
	ta: ^ct.Type_Store,
	c: ^checker.Checker,
	tid: ct.Type_Id,
	out: ^[dynamic]ct.Type_Id,
	depth: int = 0,
) -> bool {
	if ta == nil || c == nil || out == nil || depth >= MAX_TYPE_WALK_DEPTH {
		return false
	}
	cur := unwrap_query_type(c, tid)
	if is_opaque_or_unresolved(ta, cur) {
		return false
	}
	h := ct.store_header(ta, cur)
	if h == nil {
		return false
	}
	if cur == ct.TYPE_NEVER || cur == ct.TYPE_SILENT_NEVER {
		return true
	}
	if cur == ct.TYPE_BOOLEAN {
		_append_unique_member(ta, out, ct.TYPE_TRUE)
		_append_unique_member(ta, out, ct.TYPE_FALSE)
		return true
	}
	if cur == ct.TYPE_NULL || cur == ct.TYPE_UNDEFINED {
		_append_unique_member(ta, out, cur)
		return true
	}
	if h.kind == .Literal || h.kind == .Unique_Symbol {
		_append_unique_member(ta, out, ct.get_regular_type(ta, cur))
		return true
	}
	if h.kind == .Union {
		u := ct.store_union(ta, cur)
		if u == nil || len(u.types) == 0 {
			return false
		}
		for m in u.types {
			if !get_finite_union_members(ta, c, m, out, depth + 1) {
				return false
			}
		}
		return len(out^) > 0
	}
	return false
}

@(private = "file")
_append_unique_member :: proc(ta: ^ct.Type_Store, out: ^[dynamic]ct.Type_Id, tid: ct.Type_Id) {
	for existing in out^ {
		if finite_member_matches(ta, existing, tid) {
			return
		}
	}
	_, _ = append(out, tid)
}

// Compare two finite switch union members (normalizing fresh literals and enum member literals).
@(require_results)
finite_member_matches :: proc "contextless" (ta: ^ct.Type_Store, expected, found: ct.Type_Id) -> bool {
	if ta == nil || expected == ct.TYPE_NONE || found == ct.TYPE_NONE {
		return false
	}
	a := ct.get_regular_type(ta, expected)
	b := ct.get_regular_type(ta, found)
	if a == b {
		return true
	}
	ha := ct.store_header(ta, a)
	hb := ct.store_header(ta, b)
	if ha == nil || hb == nil {
		return false
	}
	if ha.kind == .Literal && hb.kind == .Literal {
		la := ct.store_literal(ta, a)
		lb := ct.store_literal(ta, b)
		if la == nil || lb == nil || la.kind != lb.kind {
			return false
		}
		switch la.kind {
		case .Boolean:
			return la.bool_val == lb.bool_val
		case .String:
			return la.raw_text == lb.raw_text
		case .Number:
			return la.num_val == lb.num_val
		case .BigInt:
			return la.raw_text == lb.raw_text
		}
	}
	return false
}

// Append a formatted finite switch union member directly into `b` (`"pending"`, `Color.Blue`, `42`, `true`)
// without intermediate heap allocations.
write_finite_member :: proc(b: ^strings.Builder, c: ^checker.Checker, tid: ct.Type_Id) {
	ta := &c.store
	reg := ct.get_regular_type(ta, tid)
	if reg == ct.TYPE_TRUE {
		strings.write_string(b, "true")
		return
	}
	if reg == ct.TYPE_FALSE {
		strings.write_string(b, "false")
		return
	}
	if reg == ct.TYPE_NULL {
		strings.write_string(b, "null")
		return
	}
	if reg == ct.TYPE_UNDEFINED {
		strings.write_string(b, "undefined")
		return
	}
	h := ct.store_header(ta, reg)
	if h != nil && h.kind == .Literal {
		lit := ct.store_literal(ta, reg)
		if lit != nil {
			if .Enum_Literal in h.flags && lit.enum_symbol != binder.SYMBOL_ID_NONE {
				if sym := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, lit.enum_symbol)); sym != nil {
					member_name := _symbol_name_str(c, sym.id)
					if sym.parent != binder.SYMBOL_ID_NONE {
						parent_name := _symbol_name_str(c, sym.parent)
						if len(parent_name) > 0 && len(member_name) > 0 {
							strings.write_string(b, parent_name)
							strings.write_byte(b, '.')
							strings.write_string(b, member_name)
							return
						}
					}
					if len(member_name) > 0 {
						strings.write_string(b, member_name)
						return
					}
				}
			}
			switch lit.kind {
			case .String:
				strings.write_byte(b, '"')
				strings.write_string(b, lit.raw_text)
				strings.write_byte(b, '"')
				return
			case .Number:
				if lit.num_val == math.trunc(lit.num_val) && math.abs(lit.num_val) < 1e15 {
					fmt.sbprintf(b, "%d", i64(lit.num_val))
				} else {
					fmt.sbprintf(b, "%g", lit.num_val)
				}
				return
			case .BigInt:
				strings.write_string(b, lit.raw_text)
				strings.write_byte(b, 'n')
				return
			case .Boolean:
				strings.write_string(b, "true" if lit.bool_val else "false")
				return
			}
		}
	}
	strings.write_string(b, checker.type_string(c, reg))
}

// =============================================================================
// Custom `toString()` Detection (for `ts/no-base-to-string`)
// =============================================================================

// Return true iff `tid` produces a useful string representation (primitives, built-in types with
// custom `toString()` such as `Date`/`RegExp`/`URL`/`Error`/`Array`/functions, or objects/classes
// declaring their own `toString()` rather than inheriting `Object.prototype.toString`).
// Also returns true on `any`/`unknown`/`never`/opaque generic types to guarantee zero FPs.
@(require_results)
has_custom_to_string :: proc(
	ta: ^ct.Type_Store,
	c: ^checker.Checker,
	tid: ct.Type_Id,
	depth: int = 0,
) -> bool {
	if ta == nil || c == nil || depth >= MAX_TYPE_WALK_DEPTH {
		return true
	}
	cur := unwrap_query_type(c, tid)
	if is_opaque_or_unresolved(ta, cur) {
		return true
	}
	h := ct.store_header(ta, cur)
	if h == nil {
		return true
	}
	if (h.flags & (ct.TYPE_FLAGS_PRIMITIVE | ct.Type_Flags{.Never, .Template_Literal, .String_Mapping})) != {} {
		return true
	}

	#partial switch h.kind {
	case .Intrinsic:
		// `object` (`Non_Primitive`) has no custom `toString()` -> "[object Object]".
		if .Non_Primitive in h.flags {
			return false
		}
		return true

	case .Literal, .Unique_Symbol, .Template_Literal, .String_Mapping:
		return true

	case .Tuple:
		tup := ct.store_tuple(ta, cur)
		if tup == nil {
			return true
		}
		// `Tuple.prototype.toString()` delegates to `Array.prototype.join(",")`,
		// stringifying each element; flag if ANY element lacks a custom `toString()`.
		for elem in tup.elem_types {
			if !has_custom_to_string(ta, c, elem, depth + 1) {
				return false
			}
		}
		return true

	case .Union:
		u := ct.store_union(ta, cur)
		if u == nil || len(u.types) == 0 {
			return true
		}
		// If ANY union member stringifies to `[object Object]`, return false.
		for m in u.types {
			if !has_custom_to_string(ta, c, m, depth + 1) {
				return false
			}
		}
		return true

	case .Intersection:
		inter := ct.store_intersection(ta, cur)
		if inter == nil || len(inter.types) == 0 {
			return true
		}
		// If ANY intersection member provides a custom `toString()`, the intersection has one.
		for m in inter.types {
			if has_custom_to_string(ta, c, m, depth + 1) {
				return true
			}
		}
		return false

	case .Object:
		// FP GUARD: `TYPE_EMPTY_OBJECT` (`{}` from narrowing `unknown != null` or `{}` annotation)
		// represents ANY non-nullish value in TypeScript (including string/number/boolean), NOT
		// strictly a plain object. Actual object literals `{}` have `.Object_Literal` and a distinct Type_Id.
		if cur == ct.TYPE_EMPTY_OBJECT {
			return true
		}
		if c.global_object_sym != binder.SYMBOL_ID_NONE && h.symbol == c.global_object_sym {
			return false
		}
		// `Array<T>` / `ReadonlyArray<T>` stringify element-by-element via `join(",")`:
		// flag `Array<PlainObj>` while allowing `Array<number>`, `Array<Date>`, `Array<any>`.
		if elem_t, _, is_arr := checker.get_array_element_type(c, cur); is_arr {
			return has_custom_to_string(ta, c, elem_t, depth + 1)
		}
		if _symbol_has_builtin_to_string(c, h.symbol) {
			return true
		}
		obj := ct.store_object(ta, cur)
		if obj == nil {
			return false
		}
		// Functions and constructors inherit `Function.prototype.toString`.
		if len(ct.object_call_sigs(ta, obj)) > 0 || len(ct.object_construct_sigs(ta, obj)) > 0 {
			return true
		}
		// Generic type references (e.g., `CustomBox<T>`, `Map<K, V>`): check target.
		if (.Reference in h.object_flags) && obj.target != ct.TYPE_NONE {
			return has_custom_to_string(ta, c, obj.target, depth + 1)
		}

		checker.ensure_object_members_resolved(c, cur)
		obj = ct.store_object(ta, cur)
		if obj == nil {
			return false
		}
		if len(ct.object_call_sigs(ta, obj)) > 0 || len(ct.object_construct_sigs(ta, obj)) > 0 {
			return true
		}

		// Look up own/inherited `toString` directly on `obj` (NOT falling back to `Object`).
		// Require a non-optional, callable `toString` method/property.
		if to_str_atom, ok := _lookup_atom(c, "toString"); ok {
			if prop, found := ct.object_find_prop(ta, obj, to_str_atom); found {
				if !_prop_is_object_prototype(c, prop) && _is_valid_custom_to_string_prop(ta, c, prop) {
					return true
				}
			}
		}

		// Walk explicit base types (excluding `Object`).
		for base in ct.object_base_types(ta, obj) {
			if base == ct.TYPE_NONE || base == cur {
				continue
			}
			if bh := ct.store_header(ta, base); bh != nil && c.global_object_sym != binder.SYMBOL_ID_NONE && bh.symbol == c.global_object_sym {
				continue
			}
			if has_custom_to_string(ta, c, base, depth + 1) {
				return true
			}
		}
		return false
	}

	return true
}

@(private = "file", require_results)
_is_valid_custom_to_string_prop :: proc(ta: ^ct.Type_Store, c: ^checker.Checker, prop: ^ct.Prop_Info) -> bool {
	if prop == nil || (.Optional in prop.flags) {
		return false
	}
	return _type_is_callable_to_string(ta, c, prop.type_id, 0)
}

@(private = "file", require_results)
_type_is_callable_to_string :: proc(ta: ^ct.Type_Store, c: ^checker.Checker, tid: ct.Type_Id, depth: int) -> bool {
	if ta == nil || c == nil || depth >= 6 {
		return false
	}
	cur := unwrap_query_type(c, tid)
	if is_any_or_unknown_or_error(ta, cur) {
		return true
	}
	h := ct.store_header(ta, cur)
	if h == nil {
		return false
	}
	#partial switch h.kind {
	case .Union:
		u := ct.store_union(ta, cur)
		if u == nil || len(u.types) == 0 {
			return false
		}
		for m in u.types {
			if !_type_is_callable_to_string(ta, c, m, depth + 1) {
				return false
			}
		}
		return true
	case .Intersection:
		inter := ct.store_intersection(ta, cur)
		if inter == nil || len(inter.types) == 0 {
			return false
		}
		for m in inter.types {
			if _type_is_callable_to_string(ta, c, m, depth + 1) {
				return true
			}
		}
		return false
	case .Object:
		if _symbol_name_str(c, h.symbol) == "Function" {
			return true
		}
		checker.ensure_object_members_resolved(c, cur)
		obj := ct.store_object(ta, cur)
		if obj != nil && len(ct.object_call_sigs(ta, obj)) > 0 {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_prop_is_object_prototype :: proc "contextless" (c: ^checker.Checker, prop: ^ct.Prop_Info) -> bool {
	if c == nil || prop == nil || c.global_object_sym == binder.SYMBOL_ID_NONE {
		return false
	}
	if prop.symbol != binder.SYMBOL_ID_NONE {
		if sym := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, prop.symbol)); sym != nil {
			return sym.parent == c.global_object_sym
		}
	}
	return false
}

@(private = "file", require_results)
_symbol_has_builtin_to_string :: proc "contextless" (c: ^checker.Checker, sym_id: binder.Symbol_Id) -> bool {
	if sym_id == binder.SYMBOL_ID_NONE {
		return false
	}
	name := _symbol_name_str(c, sym_id)
	switch name {
	case "String", "Number", "Boolean", "BigInt", "Symbol",
		"Date", "RegExp", "URL", "URLSearchParams",
		"Error", "TypeError", "RangeError", "SyntaxError", "ReferenceError", "EvalError", "URIError", "AggregateError",
		"Function", "CallableFunction", "NewableFunction",
		"Int8Array", "Uint8Array", "Uint8ClampedArray", "Int16Array", "Uint16Array",
		"Int32Array", "Uint32Array", "Float32Array", "Float64Array", "BigInt64Array", "BigUint64Array":
		return true
	}
	return false
}

// =============================================================================
// Call Signature & Callback Return-Type Helpers (for `ts/no-misused-promises`)
// =============================================================================

// Return true iff `fn_t` is a callable type whose return type is a thenable (or union containing
// a thenable).
@(require_results)
function_returns_thenable :: proc(ta: ^ct.Type_Store, c: ^checker.Checker, fn_t: ct.Type_Id, depth: int = 0) -> bool {
	if ta == nil || c == nil || depth >= 6 || is_any_or_unknown_or_error(ta, fn_t) {
		return false
	}
	cur := unwrap_query_type(c, fn_t)
	h := ct.store_header(ta, cur)
	if h == nil {
		return false
	}
	#partial switch h.kind {
	case .Object:
		checker.ensure_object_members_resolved(c, cur)
		obj := ct.store_object(ta, cur)
		call_sigs := ct.object_call_sigs(ta, obj)
		if obj == nil || len(call_sigs) == 0 {
			return false
		}
		for sid in call_sigs {
			if sig := ct.store_signature(ta, sid); sig != nil {
				if contains_thenable(ta, c, sig.return_type) {
					return true
				}
			}
		}
	case .Union:
		u := ct.store_union(ta, cur)
		if u == nil {
			return false
		}
		for m in u.types {
			if function_returns_thenable(ta, c, m, depth + 1) {
				return true
			}
		}
	case .Intersection:
		inter := ct.store_intersection(ta, cur)
		if inter == nil {
			return false
		}
		for m in inter.types {
			if function_returns_thenable(ta, c, m, depth + 1) {
				return true
			}
		}
	}
	return false
}

// Return true iff `param_t` expects a callback whose return type is strictly `void`
// (ignoring non-callable union members such as `null`, `undefined`, or `EventListenerObject`
// in `EventListener | EventListenerObject | null`).
@(require_results)
is_void_returning_callback_param :: proc(ta: ^ct.Type_Store, c: ^checker.Checker, param_t: ct.Type_Id, depth: int = 0) -> bool {
	if ta == nil || c == nil || depth >= 6 || is_any_or_unknown_or_error(ta, param_t) {
		return false
	}
	cur := unwrap_query_type(c, param_t)
	h := ct.store_header(ta, cur)
	if h == nil {
		return false
	}
	#partial switch h.kind {
	case .Union:
		u := ct.store_union(ta, cur)
		if u == nil || len(u.types) == 0 {
			return false
		}
		found_void_cb := false
		for m in u.types {
			if is_nullish(ta, m) {
				continue
			}
			// If ANY non-nullish union member accepts a non-void callback or any/unknown, do not flag.
			if is_any_or_unknown_or_error(ta, m) {
				return false
			}
			if _is_non_callable_non_empty_member(ta, c, m) {
				continue
			}
			if !is_void_returning_callback_param(ta, c, m, depth + 1) {
				return false
			}
			found_void_cb = true
		}
		return found_void_cb

	case .Object:
		checker.ensure_object_members_resolved(c, cur)
		obj := ct.store_object(ta, cur)
		call_sigs := ct.object_call_sigs(ta, obj)
		if obj == nil || len(call_sigs) == 0 {
			return false
		}
		for sid in call_sigs {
			sig := ct.store_signature(ta, sid)
			if sig == nil || !_is_strictly_void_return(ta, sig.return_type) {
				return false
			}
		}
		return true
	}
	return false
}

// Return true iff a union member cannot accept a plain function value (e.g. primitives or
// non-callable objects with required properties such as `EventListenerObject`). Empty object
// `{}` and `Function`-like objects return false so we stay conservative and avoid false positives.
@(private = "file", require_results)
_is_non_callable_non_empty_member :: proc(ta: ^ct.Type_Store, c: ^checker.Checker, tid: ct.Type_Id) -> bool {
	cur := unwrap_query_type(c, tid)
	h := ct.store_header(ta, cur)
	if h == nil {
		return false
	}
	PRIMITIVE_FLAGS :: ct.Type_Flags{
		.String, .Number, .Boolean, .BigInt, .ES_Symbol, .Unique_ES_Symbol,
		.String_Literal, .Number_Literal, .BigInt_Literal, .Boolean_Literal,
		.Enum_Literal, .Enum, .Template_Literal,
	}
	if (h.flags & PRIMITIVE_FLAGS) != {} {
		return true
	}
	if h.kind == .Object {
		checker.ensure_object_members_resolved(c, cur)
		obj := ct.store_object(ta, cur)
		if obj == nil || len(ct.object_call_sigs(ta, obj)) > 0 || len(ct.object_construct_sigs(ta, obj)) > 0 {
			return false
		}
		// Require at least one non-optional property so `{}` / `object` stays conservative.
		for p in ct.object_props(ta, obj) {
			if .Optional not_in p.flags {
				return true
			}
		}
	}
	return false
}

@(private = "file", require_results)
_is_strictly_void_return :: proc "contextless" (ta: ^ct.Type_Store, ret_t: ct.Type_Id) -> bool {
	if ret_t == ct.TYPE_VOID {
		return true
	}
	h := ct.store_header(ta, ret_t)
	if h == nil {
		return false
	}
	if h.kind == .Union {
		u := ct.store_union(ta, ret_t)
		if u == nil || len(u.types) == 0 {
			return false
		}
		has_void := false
		for m in u.types {
			if m == ct.TYPE_VOID {
				has_void = true
			} else if m == ct.TYPE_UNDEFINED {
				continue
			} else {
				return false
			}
		}
		return has_void
	}
	return false
}

// Collect call signatures for `callee_t` into `out` (stripping nullish for optional calls).
collect_callee_signatures :: proc(
	c: ^checker.Checker,
	callee_t: ct.Type_Id,
	out: ^[dynamic]ct.Sig_Id,
	depth: int = 0,
) {
	if c == nil || callee_t == ct.TYPE_NONE || depth >= 6 {
		return
	}
	ta := &c.store
	cur := unwrap_query_type(c, callee_t)
	h := ct.store_header(ta, cur)
	if h == nil {
		return
	}
	#partial switch h.kind {
	case .Object:
		checker.ensure_object_members_resolved(c, cur)
		obj := ct.store_object(ta, cur)
		if obj == nil {
			return
		}
		for sid in ct.object_call_sigs(ta, obj) {
			_, _ = append(out, sid)
		}
	case .Union:
		u := ct.store_union(ta, cur)
		if u == nil {
			return
		}
		for m in u.types {
			if is_nullish(ta, m) {
				continue
			}
			collect_callee_signatures(c, m, out, depth + 1)
		}
	case .Intersection:
		inter := ct.store_intersection(ta, cur)
		if inter == nil {
			return
		}
		for m in inter.types {
			collect_callee_signatures(c, m, out, depth + 1)
		}
	case .Type_Parameter:
		if con := checker.get_type_param_constraint(c, cur); con != ct.TYPE_NONE && con != cur {
			collect_callee_signatures(c, con, out, depth + 1)
		}
	}
}

// Collect construct signatures for `ctor_t` into `out` (stripping nullish).
collect_construct_signatures :: proc(
	c: ^checker.Checker,
	ctor_t: ct.Type_Id,
	out: ^[dynamic]ct.Sig_Id,
	depth: int = 0,
) {
	if c == nil || ctor_t == ct.TYPE_NONE || depth >= 6 {
		return
	}
	ta := &c.store
	cur := unwrap_query_type(c, ctor_t)
	h := ct.store_header(ta, cur)
	if h == nil {
		return
	}
	#partial switch h.kind {
	case .Object:
		checker.ensure_object_members_resolved(c, cur)
		obj := ct.store_object(ta, cur)
		if obj == nil {
			return
		}
		for sid in ct.object_construct_sigs(ta, obj) {
			_, _ = append(out, sid)
		}
	case .Union:
		u := ct.store_union(ta, cur)
		if u == nil {
			return
		}
		for m in u.types {
			if is_nullish(ta, m) {
				continue
			}
			collect_construct_signatures(c, m, out, depth + 1)
		}
	case .Intersection:
		inter := ct.store_intersection(ta, cur)
		if inter == nil {
			return
		}
		for m in inter.types {
			collect_construct_signatures(c, m, out, depth + 1)
		}
	case .Type_Parameter:
		if con := checker.get_type_param_constraint(c, cur); con != ct.TYPE_NONE && con != cur {
			collect_construct_signatures(c, con, out, depth + 1)
		}
	}
}

// Look up the parameter type at `arg_idx` in `sig` (unwrapping rest-parameter array/tuple element type).
@(require_results)
signature_param_type_at :: proc(c: ^checker.Checker, sig: ^ct.Signature, arg_idx: int) -> (ct.Type_Id, bool) {
	if sig == nil || arg_idx < 0 || len(sig.params) == 0 {
		return ct.TYPE_NONE, false
	}
	if arg_idx < len(sig.params) {
		p := sig.params[arg_idx]
		if !p.is_rest {
			return p.type_id, true
		}
		if elem, _, ok := checker.get_array_element_type(c, p.type_id); ok {
			return elem, true
		}
		return ct.TYPE_NONE, false
	}
	last := sig.params[len(sig.params) - 1]
	if last.is_rest {
		if elem, _, ok := checker.get_array_element_type(c, last.type_id); ok {
			return elem, true
		}
	}
	return ct.TYPE_NONE, false
}

// =============================================================================
// Internal Interner / Symbol Helpers
// =============================================================================

@(private = "package", require_results)
_lookup_atom :: proc(c: ^checker.Checker, s: string) -> (str.Atom, bool) {
	if c == nil {
		return str.ATOM_NONE, false
	}
	if a, ok := str.interner_lookup(&c.pb.interner, s); ok {
		return a, true
	}
	if local_a, ok := str.interner_lookup(&c.interner, s); ok {
		return str.Atom(c.pb_atom_count + u32(local_a)), true
	}
	return str.ATOM_NONE, false
}

@(private = "package", require_results)
_symbol_name_str :: proc "contextless" (c: ^checker.Checker, sym_id: binder.Symbol_Id) -> string {
	if c == nil || c.pb == nil || sym_id == binder.SYMBOL_ID_NONE {
		return ""
	}
	sym := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, sym_id))
	if sym == nil || sym.name == str.ATOM_NONE {
		return ""
	}
	if u32(sym.name) < c.pb_atom_count {
		return str.interner_str(&c.pb.interner, sym.name)
	}
	return str.interner_str(&c.interner, str.Atom(u32(sym.name) - c.pb_atom_count))
}
