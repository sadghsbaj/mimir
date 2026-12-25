#+vet explicit-allocators
package lint_type_aware

import "core:math"
import "core:strings"
import "mimir:arena"
import "mimir:ast"
import "mimir:diag"
import sp "mimir:span"
import "mimir:str"
import binder "mimir_check:binder"
import checker "mimir_check:checker"
import ct "mimir_check:types"

// =============================================================================
// Rule 4: ts/no-unnecessary-condition (X15004)
// =============================================================================

@(private = "file")
_Cond_Fact :: enum u8 {
	Can_Be_Truthy,
	Can_Be_Falsy,
	Can_Be_Nullish,
	Can_Be_Non_Nullish,
	Can_Be_Falsy_Non_Nullish,
	Is_Never,
	Opaque,
}

@(private = "file")
_Cond_Facts :: bit_set[_Cond_Fact]

@(private = "file", require_results)
_facts_from_type :: proc(ta: ^ct.Type_Store, chk: ^checker.Checker, tid: ct.Type_Id) -> _Cond_Facts {
	cur := unwrap_query_type(chk, tid)
	if is_opaque_or_unresolved(ta, cur) {
		return {.Opaque}
	}
	if cur == ct.TYPE_NEVER || cur == ct.TYPE_SILENT_NEVER {
		return {.Can_Be_Falsy, .Is_Never}
	}
	facts: _Cond_Facts
	if !is_always_falsy(ta, cur) {
		facts += {.Can_Be_Truthy}
	}
	if !is_always_truthy(ta, chk, cur) {
		facts += {.Can_Be_Falsy}
	}
	if contains_nullish(ta, cur) {
		facts += {.Can_Be_Nullish}
	}
	if !is_nullish(ta, cur) {
		facts += {.Can_Be_Non_Nullish}
	}
	if can_be_falsy_non_nullish(ta, chk, cur) {
		facts += {.Can_Be_Falsy_Non_Nullish}
	}
	return facts
}

// Compute the un-narrowed type of an expression rooted in closure-mutated variables or
// closure-mutated property roots (for member accesses & optional chains like `item?.name`
// or `state.open`). Returns `changed = false` when no closure-mutated symbol participates.
@(private = "file", require_results)
_eval_unnarrowed_member_type :: proc(
	ctx: ^_Lint_Ctx,
	raw_expr: ast.Expr,
	depth: int = 0,
) -> (
	tid: ct.Type_Id,
	has_optional_undef: bool,
	changed: bool,
) {
	if raw_expr == nil || depth >= 16 {
		return ct.TYPE_NONE, false, false
	}
	inner := ast.expr_without_parens(raw_expr)
	if inner == nil {
		return ct.TYPE_NONE, false, false
	}

	#partial switch e in inner {
	case ^ast.Ident_Ref:
		canon := _resolve_ident_canon_sym(ctx, e)
		if _is_closure_mutated_sym(ctx, canon) || _is_annotated_nullable_sym(ctx, canon) {
			decl_t := unwrap_query_type(ctx.chk, checker.get_type_of_symbol(ctx.chk, canon))
			if decl_t == ct.TYPE_NONE || decl_t == ct.TYPE_ERROR {
				return ct.TYPE_UNKNOWN, false, true
			}
			return decl_t, false, true
		}
		return unwrap_query_type(ctx.chk, query_expr_type(ctx.chk, ctx.file_id, e)), false, false

	case ^ast.Chain_Expr:
		if e == nil {
			return ct.TYPE_NONE, false, false
		}
		#partial switch ce in e.expression {
		case ^ast.Static_Member_Expr:
			return _eval_unnarrowed_static_member(ctx, ce, depth + 1)
		case ^ast.Computed_Member_Expr:
			if ce != nil {
				_, opt_u, obj_changed := _eval_unnarrowed_member_type(ctx, ce.object, depth + 1)
				if obj_changed || ce.optional && _base_is_closure_mutated_prop_root(ctx, ce.object) {
					return ct.TYPE_UNKNOWN, opt_u || ce.optional, true
				}
			}
		case ^ast.Private_Field_Expr:
			if ce != nil {
				_, opt_u, obj_changed := _eval_unnarrowed_member_type(ctx, ce.object, depth + 1)
				if obj_changed || _base_is_closure_mutated_prop_root(ctx, ce.object) {
					return ct.TYPE_UNKNOWN, opt_u || ce.optional, true
				}
			}
		case ^ast.Call_Expr:
			if ce != nil {
				_, opt_u, callee_changed := _eval_unnarrowed_member_type(ctx, ce.callee, depth + 1)
				if callee_changed || (ce.optional && _base_is_closure_mutated_prop_root(ctx, ce.callee)) {
					return ct.TYPE_UNKNOWN, opt_u || ce.optional, true
				}
			}
		case ^ast.Ts_Non_Null_Expr:
			if ce != nil {
				return _eval_unnarrowed_member_type(ctx, ce.expression, depth + 1)
			}
		}

	case ^ast.Static_Member_Expr:
		return _eval_unnarrowed_static_member(ctx, e, depth + 1)

	case ^ast.Computed_Member_Expr:
		if e != nil {
			_, opt_u, obj_changed := _eval_unnarrowed_member_type(ctx, e.object, depth + 1)
			if obj_changed || _in_async_after_await(ctx) || _base_is_closure_mutated_prop_root(ctx, e.object) {
				return ct.TYPE_UNKNOWN, opt_u || e.optional, true
			}
		}

	case ^ast.Private_Field_Expr:
		if e != nil {
			_, opt_u, obj_changed := _eval_unnarrowed_member_type(ctx, e.object, depth + 1)
			if obj_changed || _in_async_after_await(ctx) || _base_is_closure_mutated_prop_root(ctx, e.object) {
				return ct.TYPE_UNKNOWN, opt_u || e.optional, true
			}
		}

	case ^ast.Ts_Non_Null_Expr:
		if e != nil {
			inner_t, _, inner_changed := _eval_unnarrowed_member_type(ctx, e.expression, depth + 1)
			if inner_changed {
				if is_opaque_or_unresolved(&ctx.chk.store, inner_t) {
					return ct.TYPE_UNKNOWN, false, true
				}
				nn, _ := ct.get_non_nullable_type(&ctx.chk.store, inner_t)
				return nn, false, true
			}
		}
	}

	return unwrap_query_type(ctx.chk, query_expr_type(ctx.chk, ctx.file_id, inner)), false, false
}

@(private = "file", require_results)
_base_is_closure_mutated_prop_root :: proc(ctx: ^_Lint_Ctx, expr: ast.Expr) -> bool {
	if len(ctx.closure_mutated_this_spans) > 0 && _expr_member_root_is_this(expr) {
		expr_pos := ast.expr_span(expr).start
		for this_sp in ctx.closure_mutated_this_spans {
			if expr_pos >= this_sp.start && expr_pos <= this_sp.end {
				return true
			}
		}
	}
	if len(ctx.closure_mutated_prop_roots) == 0 {
		return false
	}
	root := _expr_member_root_ident(expr)
	if root == nil {
		return false
	}
	return _is_closure_mutated_prop_root_sym(ctx, _resolve_ident_canon_sym(ctx, root))
}

@(private = "file", require_results)
_eval_unnarrowed_static_member :: proc(
	ctx: ^_Lint_Ctx,
	e: ^ast.Static_Member_Expr,
	depth: int,
) -> (
	tid: ct.Type_Id,
	has_optional_undef: bool,
	changed: bool,
) {
	if e == nil {
		return ct.TYPE_NONE, false, false
	}
	obj_t, opt_u, obj_changed := _eval_unnarrowed_member_type(ctx, e.object, depth + 1)
	prop_mut := _in_async_after_await(ctx) || _base_is_closure_mutated_prop_root(ctx, e.object)
	if !obj_changed && !prop_mut {
		return unwrap_query_type(ctx.chk, query_expr_type(ctx.chk, ctx.file_id, e)), false, false
	}

	ta := &ctx.chk.store
	if is_opaque_or_unresolved(ta, obj_t) {
		return ct.TYPE_UNKNOWN, opt_u || e.optional, true
	}

	eff_opt_u := opt_u || (e.optional && contains_nullish(ta, obj_t))
	prop_atom, ok_atom := _lookup_atom(ctx.chk, e.property.name)
	if !ok_atom {
		return ct.TYPE_UNKNOWN, eff_opt_u, true
	}

	// Look up the un-narrowed declared property type across non-nullish constituent(s) of `obj_t`.
	h := ct.store_header(ta, obj_t)
	if h == nil {
		return ct.TYPE_UNKNOWN, eff_opt_u, true
	}
	if h.kind == .Union {
		u := ct.store_union(ta, obj_t)
		if u == nil {
			return ct.TYPE_UNKNOWN, eff_opt_u, true
		}
		u_types := u.types
		found_t := ct.TYPE_NONE
		found_count := 0
		for m in u_types {
			if is_nullish(ta, m) {
				continue
			}
			prop, found := checker.get_property_of_type(ctx.chk, m, prop_atom)
			if !found || prop.type_id == ct.TYPE_NONE {
				return ct.TYPE_UNKNOWN, eff_opt_u, true
			}
			pt := unwrap_query_type(ctx.chk, prop.type_id)
			if (.Optional in prop.flags) && ctx.chk.opts.strict_null_checks {
				pt, _ = ct.make_union2(ta, pt, ct.TYPE_UNDEFINED)
			}
			if found_count == 0 {
				found_t = pt
			} else if pt != found_t {
				// Distinct property types across union members -> combine via union.
				u2, _ := ct.make_union2(ta, found_t, pt)
				found_t = u2
			}
			found_count += 1
		}
		if found_count == 0 {
			return ct.TYPE_UNDEFINED if eff_opt_u else ct.TYPE_UNKNOWN, eff_opt_u, true
		}
		return found_t, eff_opt_u, true
	}

	if is_nullish(ta, obj_t) {
		return ct.TYPE_UNDEFINED if eff_opt_u else obj_t, eff_opt_u, true
	}
	prop, found := checker.get_property_of_type(ctx.chk, obj_t, prop_atom)
	if !found || prop.type_id == ct.TYPE_NONE {
		return ct.TYPE_UNKNOWN, eff_opt_u, true
	}
	pt := unwrap_query_type(ctx.chk, prop.type_id)
	if (.Optional in prop.flags) && ctx.chk.opts.strict_null_checks {
		pt, _ = ct.make_union2(ta, pt, ct.TYPE_UNDEFINED)
	}
	return pt, eff_opt_u, true
}

// Compositionally evaluate sound truthiness & nullishness facts for `raw_expr`, substituting
// declared (un-narrowed) types for closure-mutated variables, closure-mutated property roots,
// and Svelte `$derived(expr)` bindings so compound expressions like `air && shot`, `flag || air`,
// `item?.name ?? "x"`, and `state.open && state.ready` never suffer unsound CFA false positives,
// while genuine always-truthy / always-falsy / never-nullish conditions still trigger X15004.
@(private = "file", require_results)
_eval_cond_facts :: proc(ctx: ^_Lint_Ctx, raw_expr: ast.Expr, depth: int = 0) -> _Cond_Facts {
	if raw_expr == nil || depth >= 16 {
		return {.Opaque}
	}
	inner := ast.expr_without_parens(raw_expr)
	if inner == nil {
		return {.Opaque}
	}

	// Without `noUncheckedIndexedAccess`, indexed reads (`arr[i]`, `rec[k]`, `hits[0]?.point.x`) can be undefined at runtime.
	if !ctx.chk.opts.no_unchecked_indexed_access &&
		_expr_is_unchecked_index_read(ctx.chk, ctx.file_id, inner, ctx.unchecked_index_syms[:]) {
		return {.Opaque}
	}

	ta := &ctx.chk.store

	#partial switch e in inner {
	case ^ast.Ident_Ref:
		canon := _resolve_ident_canon_sym(ctx, e)
		if _is_closure_mutated_sym(ctx, canon) || _is_annotated_nullable_sym(ctx, canon) {
			decl_t := unwrap_query_type(ctx.chk, checker.get_type_of_symbol(ctx.chk, canon))
			if decl_t == ct.TYPE_NONE || decl_t == ct.TYPE_ERROR {
				return {.Opaque}
			}
			return _facts_from_type(ta, ctx.chk, decl_t)
		}
		if derived_expr, is_derived := _lookup_svelte_derived_expr(ctx, canon); is_derived {
			return _eval_cond_facts(ctx, derived_expr, depth + 1)
		}
		return _facts_from_type(ta, ctx.chk, query_expr_type(ctx.chk, ctx.file_id, e))

	case ^ast.Logical_Expr:
		if e == nil {
			return {.Opaque}
		}
		lf := _eval_cond_facts(ctx, e.left, depth + 1)
		if .Opaque in lf {
			return {.Opaque}
		}
		switch e.op {
		case .And:
			if .Can_Be_Truthy not_in lf {
				return lf
			}
			rf := _eval_cond_facts(ctx, e.right, depth + 1)
			if .Can_Be_Falsy not_in lf {
				return rf
			}
			if .Opaque in rf {
				return {.Opaque}
			}
			out := _Cond_Facts{.Can_Be_Falsy}
			if .Can_Be_Truthy in rf {
				out += {.Can_Be_Truthy}
			}
			if (.Can_Be_Nullish in lf) || (.Can_Be_Nullish in rf) {
				out += {.Can_Be_Nullish}
			}
			if (.Can_Be_Falsy_Non_Nullish in lf) || (.Can_Be_Non_Nullish in rf) {
				out += {.Can_Be_Non_Nullish}
			}
			if (.Can_Be_Falsy_Non_Nullish in lf) || (.Can_Be_Falsy_Non_Nullish in rf) {
				out += {.Can_Be_Falsy_Non_Nullish}
			}
			return out

		case .Or:
			if .Can_Be_Falsy not_in lf {
				return lf
			}
			rf := _eval_cond_facts(ctx, e.right, depth + 1)
			if .Can_Be_Truthy not_in lf {
				return rf
			}
			if .Opaque in rf {
				return {.Opaque}
			}
			out := _Cond_Facts{.Can_Be_Truthy, .Can_Be_Non_Nullish}
			if .Can_Be_Falsy in rf {
				out += {.Can_Be_Falsy}
			}
			if .Can_Be_Nullish in rf {
				out += {.Can_Be_Nullish}
			}
			if .Can_Be_Falsy_Non_Nullish in rf {
				out += {.Can_Be_Falsy_Non_Nullish}
			}
			return out

		case .Coalesce:
			if .Can_Be_Non_Nullish not_in lf {
				return _eval_cond_facts(ctx, e.right, depth + 1)
			}
			if .Can_Be_Nullish not_in lf {
				return lf
			}
			rf := _eval_cond_facts(ctx, e.right, depth + 1)
			if .Opaque in rf {
				return {.Opaque}
			}
			out := _Cond_Facts{.Can_Be_Non_Nullish}
			if (.Can_Be_Truthy in lf) || (.Can_Be_Truthy in rf) {
				out += {.Can_Be_Truthy}
			}
			if (.Can_Be_Falsy_Non_Nullish in lf) || (.Can_Be_Falsy in rf) {
				out += {.Can_Be_Falsy}
			}
			if .Can_Be_Nullish in rf {
				out += {.Can_Be_Nullish}
			}
			if (.Can_Be_Falsy_Non_Nullish in lf) || (.Can_Be_Falsy_Non_Nullish in rf) {
				out += {.Can_Be_Falsy_Non_Nullish}
			}
			return out
		}

	case ^ast.Conditional_Expr:
		if e == nil {
			return {.Opaque}
		}
		cf := _eval_cond_facts(ctx, e.test, depth + 1)
		if .Opaque not_in cf {
			if .Can_Be_Truthy not_in cf {
				return _eval_cond_facts(ctx, e.alternate, depth + 1)
			}
			if .Can_Be_Falsy not_in cf {
				return _eval_cond_facts(ctx, e.consequent, depth + 1)
			}
		}
		af := _eval_cond_facts(ctx, e.consequent, depth + 1)
		bf := _eval_cond_facts(ctx, e.alternate, depth + 1)
		if (.Opaque in af) || (.Opaque in bf) {
			return {.Opaque}
		}
		return (af | bf) - {.Is_Never}

	case ^ast.Sequence_Expr:
		if e != nil && len(e.expressions) > 0 {
			return _eval_cond_facts(ctx, e.expressions[len(e.expressions) - 1], depth + 1)
		}

	case ^ast.Ts_Satisfies_Expr:
		if e != nil {
			return _eval_cond_facts(ctx, e.expression, depth + 1)
		}

	case ^ast.Ts_Non_Null_Expr:
		if e != nil {
			f := _eval_cond_facts(ctx, e.expression, depth + 1)
			if .Opaque in f {
				return {.Opaque}
			}
			out := f - {.Can_Be_Nullish}
			if .Can_Be_Falsy_Non_Nullish not_in out {
				out -= {.Can_Be_Falsy}
			}
			return out
		}

	case ^ast.Unary_Expr:
		if e != nil && e.op == .Logical_Not {
			arg_f := _eval_cond_facts(ctx, e.argument, depth + 1)
			if .Opaque in arg_f {
				return {.Opaque}
			}
			out := _Cond_Facts{.Can_Be_Non_Nullish}
			if .Can_Be_Falsy in arg_f {
				out += {.Can_Be_Truthy}
			}
			if .Can_Be_Truthy in arg_f {
				out += {.Can_Be_Falsy, .Can_Be_Falsy_Non_Nullish}
			}
			return out
		}

	case ^ast.Chain_Expr, ^ast.Static_Member_Expr, ^ast.Computed_Member_Expr, ^ast.Private_Field_Expr:
		if len(ctx.closure_mutated_syms) > 0 || len(ctx.closure_mutated_prop_roots) > 0 || len(ctx.annotated_nullable_syms) > 0 || len(ctx.closure_mutated_this_spans) > 0 || _in_async_after_await(ctx) {
			mt, opt_u, changed := _eval_unnarrowed_member_type(ctx, inner, depth + 1)
			if changed {
				facts := _facts_from_type(ta, ctx.chk, mt)
				if .Opaque in facts {
					return {.Opaque}
				}
				if opt_u {
					facts += {.Can_Be_Falsy, .Can_Be_Nullish}
					facts -= {.Is_Never}
				}
				return facts
			}
		}
	}

	return _facts_from_type(ta, ctx.chk, query_expr_type(ctx.chk, ctx.file_id, inner))
}

@(private = "package")
_check_unnecessary_cond_expr :: proc(ctx: ^_Lint_Ctx, cond: ast.Expr, is_loop_test: bool, is_logical_lhs: bool = false) {
	if cond == nil || !ctx.chk.opts.strict_null_checks {
		return
	}

	inner := ast.expr_without_parens(cond)
	if inner == nil {
		return
	}

	// FP GUARD: Never flag `while (true)` / `for (; true; )` / `do {} while (true)`.
	if is_loop_test {
		if bl, is_bool := inner.(^ast.Boolean_Literal); is_bool && bl != nil && bl.value {
			return
		}
	}

	// DEDUP GUARD: Avoid emitting duplicate W[X15004] alongside E[X10003] (`no-constant-condition`)
	// on trivial constant literals (`if (true)`, `if (false)`, `if (!true)`, `if (0)`, `if ("a")`,
	// `if (null)`, `if (undefined)`) when `no-constant-condition` is active.
	if !is_logical_lhs && ctx.en_no_constant_cond && _is_trivial_constant_literal_cond(inner) {
		return
	}

	// FP GUARD: Avoid cascading duplicate diagnostics on `if (a && b)` / `if (a || b)`
	// (and negated `if (!(a && b))`) when `left` itself is already always-truthy or always-falsy
	// (already reported on `left` during the `Logical_Expr` visit).
	dedup_e := inner
	for _ in 0 ..< 16 {
		if u, is_u := dedup_e.(^ast.Unary_Expr); is_u && u != nil && u.op == .Logical_Not {
			dedup_e = ast.expr_without_parens(u.argument)
			continue
		}
		break
	}
	if log_e, is_log := dedup_e.(^ast.Logical_Expr); is_log && log_e != nil {
		if log_e.op == .And || log_e.op == .Or {
			left_f := _eval_cond_facts(ctx, log_e.left)
			if .Opaque not_in left_f && ((.Can_Be_Truthy not_in left_f) || (.Can_Be_Falsy not_in left_f)) {
				return
			}
		}
	}

	// FP GUARD: Without `noUncheckedIndexedAccess`, TS types `arr[i]` / `record[k]` / `hits[0]?.point` as `T` even
	// though runtime lookup may yield `undefined`.
	if !ctx.chk.opts.no_unchecked_indexed_access &&
		_expr_is_unchecked_index_read(ctx.chk, ctx.file_id, inner, ctx.unchecked_index_syms[:]) {
		return
	}

	// Avoid duplicate noise on `if (promise)` / `if (!promise)` when `ts/no-misused-promises` already reports it.
	if ctx.en_misused_promises {
		ta := &ctx.chk.store
		check_e := inner
		for _ in 0 ..< 16 {
			if u, is_u := check_e.(^ast.Unary_Expr); is_u && u != nil && u.op == .Logical_Not {
				check_e = ast.expr_without_parens(u.argument)
				continue
			}
			break
		}
		if check_e != nil {
			raw_cur := unwrap_query_type(ctx.chk, query_expr_type(ctx.chk, ctx.file_id, check_e))
			if !is_opaque_or_unresolved(ta, raw_cur) && is_promise_like_all(ta, ctx.chk, raw_cur) {
				return
			}
		}
	}

	facts := _eval_cond_facts(ctx, inner)
	if .Opaque in facts {
		return
	}

	if .Can_Be_Truthy not_in facts {
		_emit_rule_diag(
			ctx,
			.Ts_No_Unnecessary_Condition,
			ast.expr_span(cond),
			"condition that can be truthy or falsy",
			"always falsy condition",
			"expression type is always falsy; condition is redundant or dead code",
		)
		return
	}

	if .Can_Be_Falsy not_in facts {
		_emit_rule_diag(
			ctx,
			.Ts_No_Unnecessary_Condition,
			ast.expr_span(cond),
			"condition that can be truthy or falsy",
			"always truthy condition",
			"expression type is always truthy; condition is unnecessary",
		)
	}
}

@(private = "package")
_check_unnecessary_nullish_coalesce :: proc(ctx: ^_Lint_Ctx, expr: ^ast.Logical_Expr) {
	if expr == nil || expr.left == nil || !ctx.chk.opts.strict_null_checks {
		return
	}

	inner := ast.expr_without_parens(expr.left)
	if inner == nil {
		return
	}
	if !ctx.chk.opts.no_unchecked_indexed_access &&
		_expr_is_unchecked_index_read(ctx.chk, ctx.file_id, inner, ctx.unchecked_index_syms[:]) {
		return
	}

	facts := _eval_cond_facts(ctx, inner)
	if .Opaque in facts || .Is_Never in facts {
		return
	}

	if .Can_Be_Non_Nullish not_in facts {
		_emit_rule_diag(
			ctx,
			.Ts_No_Unnecessary_Condition,
			ast.expr_span(expr.left),
			"nullable expression on left-hand side of '??'",
			"always nullish expression",
			"left-hand side of '??' is always nullish; fallback is always taken",
		)
		return
	}

	if .Can_Be_Nullish not_in facts {
		_emit_rule_diag(
			ctx,
			.Ts_No_Unnecessary_Condition,
			ast.expr_span(expr.left),
			"nullable expression on left-hand side of '??'",
			"never nullish expression",
			"left-hand side of '??' is never null or undefined; right-hand fallback is unreachable",
		)
	}
}

@(private = "package")
_check_unnecessary_optional_chain :: proc(ctx: ^_Lint_Ctx, base: ast.Expr, chain_span: sp.Span) {
	if base == nil || !ctx.chk.opts.strict_null_checks {
		return
	}

	inner := ast.expr_without_parens(base)
	if inner == nil {
		return
	}
	if !ctx.chk.opts.no_unchecked_indexed_access &&
		(_expr_is_unchecked_index_read(ctx.chk, ctx.file_id, inner, ctx.unchecked_index_syms[:]) ||
			_chain_short_circuits_unchecked_index(ctx.chk, ctx.file_id, ctx.unchecked_index_syms[:], base)) {
		return
	}

	facts := _eval_cond_facts(ctx, inner)
	if .Opaque in facts || .Is_Never in facts {
		return
	}

	if .Can_Be_Nullish not_in facts {
		_emit_rule_diag(
			ctx,
			.Ts_No_Unnecessary_Condition,
			chain_span,
			"nullable receiver for optional chaining '?.'",
			"non-nullish receiver",
			"optional chaining '?.' is unnecessary because the receiver is never null or undefined",
		)
	}
}

@(private = "file")
_Nullish_Lit_Kind :: enum u8 {
	None,
	Null,
	Undefined,
}

@(private = "file", require_results)
_classify_nullish_literal :: proc "contextless" (raw_expr: ast.Expr) -> _Nullish_Lit_Kind {
	inner := ast.expr_without_parens(raw_expr)
	if inner == nil {
		return .None
	}
	#partial switch e in inner {
	case ^ast.Null_Literal:
		if e != nil {
			return .Null
		}
	case ^ast.Ident_Ref:
		if e != nil && e.name == "undefined" {
			return .Undefined
		}
	case ^ast.Unary_Expr:
		if e != nil && e.op == .Void {
			return .Undefined
		}
	}
	return .None
}

@(private = "file", require_results)
_type_can_be_null :: proc "contextless" (ta: ^ct.Type_Store, tid: ct.Type_Id, depth: int = 0) -> bool {
	if ta == nil || depth >= 12 {
		return true
	}
	h := ct.store_header(ta, tid)
	if h == nil {
		return true
	}
	if .Null in h.flags {
		return true
	}
	if h.kind == .Union {
		u := ct.store_union(ta, tid)
		if u == nil {
			return true
		}
		for m in u.types {
			if _type_can_be_null(ta, m, depth + 1) {
				return true
			}
		}
	}
	return false
}

@(private = "file", require_results)
_type_can_be_undefined :: proc "contextless" (ta: ^ct.Type_Store, tid: ct.Type_Id, depth: int = 0) -> bool {
	if ta == nil || depth >= 12 {
		return true
	}
	h := ct.store_header(ta, tid)
	if h == nil {
		return true
	}
	if (h.flags & ct.Type_Flags{.Undefined, .Void}) != {} {
		return true
	}
	if h.kind == .Union {
		u := ct.store_union(ta, tid)
		if u == nil {
			return true
		}
		for m in u.types {
			if _type_can_be_undefined(ta, m, depth + 1) {
				return true
			}
		}
	}
	return false
}

@(private = "file", require_results)
_type_is_only_null :: proc "contextless" (ta: ^ct.Type_Store, tid: ct.Type_Id, depth: int = 0) -> bool {
	if ta == nil || depth >= 12 || is_any_or_unknown_or_error(ta, tid) {
		return false
	}
	h := ct.store_header(ta, tid)
	if h == nil {
		return false
	}
	if .Null in h.flags {
		return true
	}
	if h.kind == .Union {
		u := ct.store_union(ta, tid)
		if u == nil || len(u.types) == 0 {
			return false
		}
		for m in u.types {
			if !_type_is_only_null(ta, m, depth + 1) {
				return false
			}
		}
		return true
	}
	return false
}

@(private = "file", require_results)
_type_is_only_undefined :: proc "contextless" (ta: ^ct.Type_Store, tid: ct.Type_Id, depth: int = 0) -> bool {
	if ta == nil || depth >= 12 || is_any_or_unknown_or_error(ta, tid) {
		return false
	}
	h := ct.store_header(ta, tid)
	if h == nil {
		return false
	}
	if .Undefined in h.flags {
		return true
	}
	if h.kind == .Union {
		u := ct.store_union(ta, tid)
		if u == nil || len(u.types) == 0 {
			return false
		}
		for m in u.types {
			if !_type_is_only_undefined(ta, m, depth + 1) {
				return false
			}
		}
		return true
	}
	return false
}

@(private = "file", require_results)
_type_is_strictly_null_or_undefined :: proc "contextless" (ta: ^ct.Type_Store, tid: ct.Type_Id, depth: int = 0) -> bool {
	if ta == nil || depth >= 12 || is_any_or_unknown_or_error(ta, tid) {
		return false
	}
	h := ct.store_header(ta, tid)
	if h == nil {
		return false
	}
	if (h.flags & ct.Type_Flags{.Null, .Undefined}) != {} {
		return true
	}
	if h.kind == .Union {
		u := ct.store_union(ta, tid)
		if u == nil || len(u.types) == 0 {
			return false
		}
		for m in u.types {
			if !_type_is_strictly_null_or_undefined(ta, m, depth + 1) {
				return false
			}
		}
		return true
	}
	return false
}

	// Resolve the un-narrowed type of an operand in a `===`/`!==`/`==`/`!=` nullish comparison,
	// honoring closure-mutated variables, closure-mutated property roots, explicitly nullable
	// annotated variables, unchecked indexed reads, and Svelte `$derived`.
@(private = "file", require_results)
_resolve_nullish_cmp_operand_type :: proc(ctx: ^_Lint_Ctx, raw_expr: ast.Expr) -> ct.Type_Id {
	inner := ast.expr_without_parens(raw_expr)
	if inner == nil {
		return ct.TYPE_UNKNOWN
	}
	ta := &ctx.chk.store
	#partial switch e in inner {
	case ^ast.Ident_Ref:
		canon := _resolve_ident_canon_sym(ctx, e)
		if _is_unchecked_index_sym(ctx, canon) {
			return ct.TYPE_UNKNOWN
		}
		if _is_closure_mutated_sym(ctx, canon) || _is_annotated_nullable_sym(ctx, canon) {
			decl_t := unwrap_query_type(ctx.chk, checker.get_type_of_symbol(ctx.chk, canon))
			if decl_t == ct.TYPE_NONE || decl_t == ct.TYPE_ERROR {
				return ct.TYPE_UNKNOWN
			}
			return decl_t
		}
		if derived_expr, is_derived := _lookup_svelte_derived_expr(ctx, canon); is_derived {
			// Be conservative when `$derived(...)` may reactively change nullability.
			df := _eval_cond_facts(ctx, derived_expr)
			if .Opaque in df || ((.Can_Be_Nullish in df) && (.Can_Be_Non_Nullish in df)) {
				return ct.TYPE_UNKNOWN
			}
		}
	case ^ast.Chain_Expr, ^ast.Static_Member_Expr, ^ast.Computed_Member_Expr, ^ast.Private_Field_Expr:
		if len(ctx.closure_mutated_syms) > 0 || len(ctx.closure_mutated_prop_roots) > 0 || len(ctx.annotated_nullable_syms) > 0 || len(ctx.closure_mutated_this_spans) > 0 || _in_async_after_await(ctx) {
			mt, opt_u, changed := _eval_unnarrowed_member_type(ctx, inner)
			if changed {
				if is_opaque_or_unresolved(ta, mt) {
					return ct.TYPE_UNKNOWN
				}
				if opt_u {
					u, _ := ct.make_union2(ta, mt, ct.TYPE_UNDEFINED)
					return u
				}
				return mt
			}
		}
	}
	return unwrap_query_type(ctx.chk, query_expr_type(ctx.chk, ctx.file_id, inner))
}

// Parse a canonical JS non-negative array index string (`"0"` or `[1-9][0-9]*` <= 1_000_000).
@(private = "file", require_results)
_parse_nonneg_int_str :: proc "contextless" (s: string) -> (int, bool) {
	if len(s) == 0 || len(s) > 7 {
		return 0, false
	}
	if len(s) > 1 && s[0] == '0' {
		return 0, false
	}
	val := 0
	for i in 0 ..< len(s) {
		b := s[i]
		if b < '0' || b > '9' {
			return 0, false
		}
		val = val * 10 + int(b - '0')
	}
	if val > 1_000_000 {
		return 0, false
	}
	return val, true
}

// Extract a statically known non-negative integer index and/or string literal key from `raw_expr`.
@(private = "file", require_results)
_extract_const_index_key :: proc(
	c: ^checker.Checker,
	file_id: binder.File_Id,
	raw_expr: ast.Expr,
) -> (
	has_int: bool,
	int_idx: int,
	has_str: bool,
	str_key: string,
) {
	inner := ast.expr_without_parens(raw_expr)
	if inner == nil {
		return false, 0, false, ""
	}
	#partial switch e in inner {
	case ^ast.Numeric_Literal:
		if e != nil {
			v := e.value
			if v >= 0 && !math.is_nan(v) && !math.is_inf(v, 0) && v == math.trunc(v) && v <= 1_000_000 {
				return true, int(v), false, ""
			}
		}
	case ^ast.String_Literal:
		if e != nil && (.Has_Lone_Surrogate not_in e.flags) {
			if s, ok := str.js_str_as_utf8(e.value); ok {
				if parsed, p_ok := _parse_nonneg_int_str(s); p_ok {
					return true, parsed, true, s
				}
				return false, 0, true, s
			}
		}
	}
	if c != nil {
		tid := unwrap_query_type(c, query_expr_type(c, file_id, inner))
		if h := ct.store_header(&c.store, tid); h != nil && h.kind == .Literal {
			if lit := ct.store_literal(&c.store, tid); lit != nil {
				#partial switch lit.kind {
				case .Number:
					v := lit.num_val
					if v >= 0 && !math.is_nan(v) && !math.is_inf(v, 0) && v == math.trunc(v) && v <= 1_000_000 {
						return true, int(v), false, ""
					}
				case .String:
					if parsed, p_ok := _parse_nonneg_int_str(lit.raw_text); p_ok {
						return true, parsed, true, lit.raw_text
					}
					return false, 0, true, lit.raw_text
				}
			}
		}
	}
	return false, 0, false, ""
}

// Return true ONLY when `tid` statically guarantees the indexed slot is present at runtime:
// - Fixed-length tuple with a known in-bounds required literal index (`pair[0]` on `[Touch, Touch]`).
// - Object/interface with a known required named property (`obj["point"]` on `{ point: Point }`).
// Arrays (`T[]`), `Record<K, V>` index signatures, out-of-bounds/optional/rest tuple slots,
// and dynamic indices return false (meaning the access is unchecked when `!noUncheckedIndexedAccess`).
@(private = "package", require_results)
_type_guarantees_index_present :: proc(
	c: ^checker.Checker,
	tid: ct.Type_Id,
	has_int: bool,
	int_idx: int,
	has_str: bool,
	str_key: string,
	depth: int = 0,
) -> bool {
	if c == nil || depth >= 12 {
		return false
	}
	cur := unwrap_query_type(c, tid)
	ta := &c.store
	if is_opaque_or_unresolved(ta, cur) {
		return false
	}
	h := ct.store_header(ta, cur)
	if h == nil {
		return false
	}
	#partial switch h.kind {
	case .Tuple:
		tup := ct.store_tuple(ta, cur)
		if tup == nil {
			return false
		}
		if has_int && int_idx >= 0 && u32(int_idx) < tup.fixed_length && int_idx < len(tup.elem_flags) {
			return .Required in tup.elem_flags[int_idx]
		}
		if has_str && !has_int {
			if atom, ok_atom := _lookup_atom(c, str_key); ok_atom {
				if prop, found := checker.get_property_of_type(c, cur, atom); found && (.Optional not_in prop.flags) {
					return true
				}
			}
		}
		return false

	case .Object:
		if has_str {
			if atom, ok_atom := _lookup_atom(c, str_key); ok_atom {
				if prop, found := checker.get_property_of_type(c, cur, atom); found && (.Optional not_in prop.flags) {
					return true
				}
			}
		}
		return false

	case .Union:
		u := ct.store_union(ta, cur)
		if u == nil || len(u.types) == 0 {
			return false
		}
		for m in u.types {
			if !_type_guarantees_index_present(c, m, has_int, int_idx, has_str, str_key, depth + 1) {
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
			if _type_guarantees_index_present(c, m, has_int, int_idx, has_str, str_key, depth + 1) {
				return true
			}
		}
		return false
	}
	return false
}

@(private = "file", require_results)
_computed_member_is_unchecked_index :: proc(
	c: ^checker.Checker,
	file_id: binder.File_Id,
	cm: ^ast.Computed_Member_Expr,
) -> bool {
	if c == nil || cm == nil || cm.object == nil {
		return false
	}
	obj_t := unwrap_query_type(c, query_expr_type(c, file_id, cm.object))
	has_int, int_idx, has_str, str_key := _extract_const_index_key(c, file_id, cm.expression)
	if _type_guarantees_index_present(c, obj_t, has_int, int_idx, has_str, str_key) {
		return false
	}
	return true
}

@(private = "file", require_results)
_static_member_is_index_sig_read :: proc(
	c: ^checker.Checker,
	file_id: binder.File_Id,
	sm: ^ast.Static_Member_Expr,
) -> bool {
	if c == nil || sm == nil || sm.object == nil {
		return false
	}
	ta := &c.store
	obj_t := unwrap_query_type(c, query_expr_type(c, file_id, sm.object))
	if is_opaque_or_unresolved(ta, obj_t) {
		return false
	}
	return _type_static_prop_via_index_sig(c, obj_t, sm.property.name, 0)
}

@(private = "package", require_results)
_type_static_prop_via_index_sig :: proc(
	c: ^checker.Checker,
	tid: ct.Type_Id,
	prop_name: string,
	depth: int,
) -> bool {
	if c == nil || depth >= 8 {
		return false
	}
	ta := &c.store
	cur := unwrap_query_type(c, tid)
	if is_opaque_or_unresolved(ta, cur) {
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
			if _type_static_prop_via_index_sig(c, m, prop_name, depth + 1) {
				return true
			}
		}
		return false
	}
	if h.kind == .Object {
		checker.ensure_object_members_resolved(c, cur)
		if obj := ct.store_object(ta, cur); obj != nil && len(ct.object_index_infos(ta, obj)) > 0 {
			if atom, ok := _lookup_atom(c, prop_name); ok {
				if _, has_named := checker.get_property_of_type(c, cur, atom); !has_named {
					return true
				}
			} else {
				return true
			}
		}
	}
	return false
}

@(private = "file", require_results)
_ident_is_unchecked_index_sym :: proc(
	c: ^checker.Checker,
	file_id: binder.File_Id,
	unchecked_syms: []binder.Symbol_Id,
	id: ^ast.Ident_Ref,
) -> bool {
	if len(unchecked_syms) == 0 || c == nil || c.pb == nil || id == nil || len(id.name) == 0 {
		return false
	}
	atom, ok := _lookup_atom(c, id.name)
	if !ok {
		return false
	}
	sym_id := binder.resolve_name(c.pb, file_id, id.id, atom, binder.SYMBOL_VALUE_MASK)
	if sym_id == binder.SYMBOL_ID_NONE {
		return false
	}
	canon := binder.get_canonical_symbol(c.pb, sym_id)
	for m in unchecked_syms {
		if m == canon {
			return true
		}
	}
	return false
}

// Return true iff `raw_expr` sits inside an unparenthesized optional chain whose optional step
// short-circuits on an unchecked index read (e.g. `hits[0]?.point.x`, `rec[k]?.point.sub`,
// `hits[0]?.getPoint().x`). Does NOT unwrap `Paren_Expr` because parentheses end JS chain
// short-circuiting (`(a?.b).c` does not short-circuit `.c`).
@(private = "file", require_results)
_chain_short_circuits_unchecked_index :: proc(
	c: ^checker.Checker,
	file_id: binder.File_Id,
	unchecked_syms: []binder.Symbol_Id,
	raw_expr: ast.Expr,
	depth: int = 0,
) -> bool {
	if raw_expr == nil || c == nil || depth >= 16 {
		return false
	}
	#partial switch e in raw_expr {
	case ^ast.Static_Member_Expr:
		if e == nil {
			return false
		}
		if e.optional && _expr_is_unchecked_index_read(c, file_id, e.object, unchecked_syms, depth + 1) {
			return true
		}
		return _chain_short_circuits_unchecked_index(c, file_id, unchecked_syms, e.object, depth + 1)
	case ^ast.Computed_Member_Expr:
		if e == nil {
			return false
		}
		if e.optional && _expr_is_unchecked_index_read(c, file_id, e.object, unchecked_syms, depth + 1) {
			return true
		}
		return _chain_short_circuits_unchecked_index(c, file_id, unchecked_syms, e.object, depth + 1)
	case ^ast.Private_Field_Expr:
		if e == nil {
			return false
		}
		if e.optional && _expr_is_unchecked_index_read(c, file_id, e.object, unchecked_syms, depth + 1) {
			return true
		}
		return _chain_short_circuits_unchecked_index(c, file_id, unchecked_syms, e.object, depth + 1)
	case ^ast.Call_Expr:
		if e == nil {
			return false
		}
		if e.optional && _expr_is_unchecked_index_read(c, file_id, e.callee, unchecked_syms, depth + 1) {
			return true
		}
		return _chain_short_circuits_unchecked_index(c, file_id, unchecked_syms, e.callee, depth + 1)
	case ^ast.Ts_Non_Null_Expr:
		if e == nil {
			return false
		}
		return _chain_short_circuits_unchecked_index(c, file_id, unchecked_syms, e.expression, depth + 1)
	}
	return false
}

@(private = "file", require_results)
_chain_elem_is_unchecked_index :: proc(
	c: ^checker.Checker,
	file_id: binder.File_Id,
	unchecked_syms: []binder.Symbol_Id,
	elem: ast.Chain_Elem,
	depth: int,
) -> bool {
	if c == nil || depth >= 16 {
		return false
	}
	switch e in elem {
	case ^ast.Static_Member_Expr:
		if e == nil {
			return false
		}
		if _static_member_is_index_sig_read(c, file_id, e) {
			return true
		}
		if e.optional && _expr_is_unchecked_index_read(c, file_id, e.object, unchecked_syms, depth + 1) {
			return true
		}
		return _chain_short_circuits_unchecked_index(c, file_id, unchecked_syms, e.object, depth + 1)
	case ^ast.Computed_Member_Expr:
		if e == nil {
			return false
		}
		if _computed_member_is_unchecked_index(c, file_id, e) {
			return true
		}
		if e.optional && _expr_is_unchecked_index_read(c, file_id, e.object, unchecked_syms, depth + 1) {
			return true
		}
		return _chain_short_circuits_unchecked_index(c, file_id, unchecked_syms, e.object, depth + 1)
	case ^ast.Private_Field_Expr:
		if e == nil {
			return false
		}
		if e.optional && _expr_is_unchecked_index_read(c, file_id, e.object, unchecked_syms, depth + 1) {
			return true
		}
		return _chain_short_circuits_unchecked_index(c, file_id, unchecked_syms, e.object, depth + 1)
	case ^ast.Call_Expr:
		if e == nil {
			return false
		}
		if e.optional && _expr_is_unchecked_index_read(c, file_id, e.callee, unchecked_syms, depth + 1) {
			return true
		}
		return _chain_short_circuits_unchecked_index(c, file_id, unchecked_syms, e.callee, depth + 1)
	case ^ast.Ts_Non_Null_Expr:
		if e == nil {
			return false
		}
		return _chain_short_circuits_unchecked_index(c, file_id, unchecked_syms, e.expression, depth + 1)
	}
	return false
}

// Return true iff `raw_expr` may evaluate to `undefined` at runtime when `noUncheckedIndexedAccess`
// is disabled:
// - Array / record / index-signature / out-of-bounds tuple indexed reads (`hits[0]`, `rec[k]`, `rec.foo`),
//   EXCLUDING fixed-length tuples with known in-bounds required literal indices (`pair[0]` on `[A, B]`)
//   and objects indexed with a known required named property (`obj["prop"]`).
// - Optional chains rooted in an unchecked index read (`hits[0]?.point.x`, `rec[k]?.point.x`).
// - Local bindings previously initialized from an unchecked index read (`unchecked_syms`).
// - Chained fallback expressions (`m[1] ?? m[2]`, `cond ? hits[0] : other`).
@(private = "package", require_results)
_expr_is_unchecked_index_read :: proc(
	c: ^checker.Checker,
	file_id: binder.File_Id,
	raw_expr: ast.Expr,
	unchecked_syms: []binder.Symbol_Id = nil,
	depth: int = 0,
) -> bool {
	if raw_expr == nil || c == nil || depth >= 16 {
		return false
	}
	inner := ast.expr_without_parens(raw_expr)
	if inner == nil {
		return false
	}
	#partial switch e in inner {
	case ^ast.Ident_Ref:
		return _ident_is_unchecked_index_sym(c, file_id, unchecked_syms, e)
	case ^ast.Computed_Member_Expr:
		if e == nil {
			return false
		}
		if e.optional &&
			(_expr_is_unchecked_index_read(c, file_id, e.object, unchecked_syms, depth + 1) ||
				_chain_short_circuits_unchecked_index(c, file_id, unchecked_syms, e.object, depth + 1)) {
			return true
		}
		return _computed_member_is_unchecked_index(c, file_id, e)
	case ^ast.Static_Member_Expr:
		if e == nil {
			return false
		}
		if _static_member_is_index_sig_read(c, file_id, e) {
			return true
		}
		if e.optional &&
			(_expr_is_unchecked_index_read(c, file_id, e.object, unchecked_syms, depth + 1) ||
				_chain_short_circuits_unchecked_index(c, file_id, unchecked_syms, e.object, depth + 1)) {
			return true
		}
		return false
	case ^ast.Private_Field_Expr:
		if e == nil {
			return false
		}
		if e.optional &&
			(_expr_is_unchecked_index_read(c, file_id, e.object, unchecked_syms, depth + 1) ||
				_chain_short_circuits_unchecked_index(c, file_id, unchecked_syms, e.object, depth + 1)) {
			return true
		}
		return false
	case ^ast.Call_Expr:
		if e == nil {
			return false
		}
		if e.optional &&
			(_expr_is_unchecked_index_read(c, file_id, e.callee, unchecked_syms, depth + 1) ||
				_chain_short_circuits_unchecked_index(c, file_id, unchecked_syms, e.callee, depth + 1)) {
			return true
		}
		return false
	case ^ast.Chain_Expr:
		if e == nil {
			return false
		}
		return _chain_elem_is_unchecked_index(c, file_id, unchecked_syms, e.expression, depth + 1)
	case ^ast.Logical_Expr:
		if e != nil {
			if e.op == .Coalesce || e.op == .Or {
				// Chained indexed fallbacks like `match[1] ?? match[2] ?? match[3]` or
				// `hits[0]?.point.x ?? hits[1]?.point.x` can still yield undefined.
				return _expr_is_unchecked_index_read(c, file_id, e.left, unchecked_syms, depth + 1) &&
					_expr_is_unchecked_index_read(c, file_id, e.right, unchecked_syms, depth + 1)
			}
			if e.op == .And {
				return _expr_is_unchecked_index_read(c, file_id, e.right, unchecked_syms, depth + 1)
			}
		}
	case ^ast.Conditional_Expr:
		if e != nil {
			return _expr_is_unchecked_index_read(c, file_id, e.consequent, unchecked_syms, depth + 1) ||
				_expr_is_unchecked_index_read(c, file_id, e.alternate, unchecked_syms, depth + 1)
		}
	case ^ast.Ts_Satisfies_Expr:
		if e != nil {
			return _expr_is_unchecked_index_read(c, file_id, e.expression, unchecked_syms, depth + 1)
		}
	}
	return false
}

// Flag always-true / always-false nullish comparisons (`x !== null`, `x === undefined`, `x != null`)
// against non-nullable (or strictly nullish) types.
@(private = "package")
_check_unnecessary_binary_nullish_cmp :: proc(ctx: ^_Lint_Ctx, bin: ^ast.Binary_Expr) {
	if bin == nil || !ctx.chk.opts.strict_null_checks {
		return
	}
	is_strict := false
	is_negated := false
	#partial switch bin.op {
	case .Strict_Equality:
		is_strict = true
		is_negated = false
	case .Strict_Inequality:
		is_strict = true
		is_negated = true
	case .Equality:
		is_strict = false
		is_negated = false
	case .Inequality:
		is_strict = false
		is_negated = true
	case:
		return
	}

	left_lit := _classify_nullish_literal(bin.left)
	right_lit := _classify_nullish_literal(bin.right)
	if (left_lit == .None) == (right_lit == .None) {
		// Neither side is null/undefined, OR both sides are null/undefined literals (handled by other rules).
		return
	}

	lit_kind := right_lit if right_lit != .None else left_lit
	other := bin.left if right_lit != .None else bin.right
	other_inner := ast.expr_without_parens(other)
	if other_inner == nil {
		return
	}

	// Skip trivial constant-literal comparisons (`"a" !== null`, `0 === undefined`) handled by `no-constant-condition`.
	if _is_trivial_constant_literal_cond(other_inner) {
		return
	}
	// FP GUARD: Without `noUncheckedIndexedAccess`, indexed reads (`arr[i] !== undefined`, `rec.k !== undefined`,
	// `hits[0]?.point.x !== undefined`) may be undefined at runtime.
	if !ctx.chk.opts.no_unchecked_indexed_access &&
		_expr_is_unchecked_index_read(ctx.chk, ctx.file_id, other_inner, ctx.unchecked_index_syms[:]) {
		return
	}

	ta := &ctx.chk.store
	other_t := _resolve_nullish_cmp_operand_type(ctx, other_inner)
	if is_opaque_or_unresolved(ta, other_t) || other_t == ct.TYPE_NEVER || other_t == ct.TYPE_SILENT_NEVER {
		return
	}

	can_match := false
	must_match := false
	if is_strict {
		if lit_kind == .Null {
			can_match = _type_can_be_null(ta, other_t)
			must_match = _type_is_only_null(ta, other_t)
		} else {
			can_match = _type_can_be_undefined(ta, other_t)
			must_match = _type_is_only_undefined(ta, other_t)
		}
	} else {
		can_match = _type_can_be_null(ta, other_t) || _type_can_be_undefined(ta, other_t)
		must_match = _type_is_strictly_null_or_undefined(ta, other_t)
	}

	if can_match && !must_match {
		return
	}

	always_true := (!can_match && is_negated) || (must_match && !is_negated)
	if always_true {
		_emit_rule_diag(
			ctx,
			.Ts_No_Unnecessary_Condition,
			bin.span,
			"condition that can be truthy or falsy",
			"always truthy condition",
			"comparison is always true given the operand's type; condition is unnecessary",
		)
	} else {
		_emit_rule_diag(
			ctx,
			.Ts_No_Unnecessary_Condition,
			bin.span,
			"condition that can be truthy or falsy",
			"always falsy condition",
			"comparison is always false given the operand's type; condition is redundant or dead code",
		)
	}
}

@(private = "file", require_results)
_is_trivial_constant_literal_cond :: proc "contextless" (raw_expr: ast.Expr, depth: int = 0) -> bool {
	if depth >= 8 {
		return false
	}
	inner := ast.expr_without_parens(raw_expr)
	if inner == nil {
		return false
	}
	#partial switch e in inner {
	case ^ast.Boolean_Literal, ^ast.Null_Literal, ^ast.Numeric_Literal, ^ast.BigInt_Literal, ^ast.String_Literal:
		return e != nil
	case ^ast.Ident_Ref:
		return e != nil && e.name == "undefined"
	case ^ast.Unary_Expr:
		if e == nil {
			return false
		}
		if e.op == .Logical_Not {
			return _is_trivial_constant_literal_cond(e.argument, depth + 1)
		}
		if e.op == .Unary_Negation || e.op == .Unary_Plus {
			if num, is_num := ast.expr_without_parens(e.argument).(^ast.Numeric_Literal); is_num && num != nil {
				return true
			}
		}
	}
	return false
}

// =============================================================================
// Rule 5: ts/switch-exhaustiveness (X15005)
// =============================================================================

@(private = "package")
_check_switch_exhaustiveness :: proc(ctx: ^_Lint_Ctx, sw: ^ast.Switch_Stmt) {
	if sw == nil || sw.discriminant == nil {
		return
	}

	// FP GUARD: Any `default:` clause makes the switch exhaustive.
	for sc in sw.cases {
		if sc != nil && sc.test == nil {
			return
		}
	}

	disc_t := query_expr_type(ctx.chk, ctx.file_id, sw.discriminant)
	ta := &ctx.chk.store
	if is_opaque_or_unresolved(ta, disc_t) {
		return
	}
	// FP GUARD: `switch (true)` / `switch (false)` is an idiomatic condition-dispatch table,
	// not an incomplete union match.
	disc_reg := ct.get_regular_type(ta, unwrap_query_type(ctx.chk, disc_t))
	if disc_reg == ct.TYPE_TRUE || disc_reg == ct.TYPE_FALSE {
		return
	}

	members, m_err := make([dynamic]ct.Type_Id, 0, 8, ctx.work_alloc)
	if m_err != .None {
		return
	}
	defer delete(members)

	if !get_finite_union_members(ta, ctx.chk, disc_t, &members) || len(members) == 0 {
		return
	}

	covered, c_err := make([]bool, len(members), ctx.work_alloc)
	if c_err != .None {
		return
	}
	defer delete(covered, ctx.work_alloc)

	for sc in sw.cases {
		if sc == nil || sc.test == nil {
			continue
		}
		case_t := _resolve_switch_case_type(ctx, sc.test)
		if case_t == ct.TYPE_NONE || is_opaque_or_unresolved(ta, case_t) {
			continue
		}
		for m, idx in members {
			if !covered[idx] && finite_member_matches(ta, m, case_t) {
				covered[idx] = true
			}
		}
	}

	missing_count := 0
	for is_cov in covered {
		if !is_cov {
			missing_count += 1
		}
	}
	if missing_count == 0 {
		return
	}

	// Build exact comma-separated list of missing union members.
	list_b: strings.Builder
	strings.builder_init(&list_b, 0, 64, ctx.work_alloc)
	defer strings.builder_destroy(&list_b)

	first := true
	for m, idx in members {
		if covered[idx] {
			continue
		}
		if !first {
			strings.write_string(&list_b, ", ")
		}
		first = false
		write_finite_member(&list_b, ctx.chk, m)
	}
	missing_list := strings.to_string(list_b)

	hint_b: strings.Builder
	strings.builder_init(&hint_b, 0, len(missing_list) + 40, ctx.work_alloc)
	defer strings.builder_destroy(&hint_b)
	strings.write_string(&hint_b, "non-exhaustive switch: missing cases ")
	strings.write_string(&hint_b, missing_list)

	_emit_rule_diag(
		ctx,
		.Ts_Switch_Exhaustiveness,
		ast.expr_span(sw.discriminant),
		missing_list,
		"non-exhaustive switch",
		strings.to_string(hint_b),
	)
}

// Resolve a `case <expr>:` literal type, including unary `-<number>` and `-<bigint>` literals.
@(private = "file", require_results)
_resolve_switch_case_type :: proc(ctx: ^_Lint_Ctx, test: ast.Expr) -> ct.Type_Id {
	inner := ast.expr_without_parens(test)
	if u, is_unary := inner.(^ast.Unary_Expr); is_unary && u != nil && u.op == .Unary_Negation {
		arg_inner := ast.expr_without_parens(u.argument)
		if num, is_num := arg_inner.(^ast.Numeric_Literal); is_num && num != nil {
			lit, _ := ct.make_number_literal(&ctx.chk.store, -num.value)
			return lit
		}
		if bi, is_bi := arg_inner.(^ast.BigInt_Literal); is_bi && bi != nil {
			raw := bi.value
			if raw != "0" {
				b, err := strings.builder_make(0, len(raw) + 1, arena.allocator(&ctx.chk.arena))
				if err == nil {
					strings.write_byte(&b, '-')
					strings.write_string(&b, raw)
					raw = strings.to_string(b)
				}
			}
			atom, ok := _lookup_atom(ctx.chk, raw)
			if !ok {
				if local_a, i_err := str.interner_intern_slice(&ctx.chk.interner, raw); i_err == nil {
					atom = str.Atom(ctx.chk.pb_atom_count + u32(local_a))
					ok = true
				}
			}
			if ok {
				lit, _ := ct.make_bigint_literal(&ctx.chk.store, atom, raw)
				return lit
			}
		}
	}
	return query_expr_type(ctx.chk, ctx.file_id, test)
}

// =============================================================================
// Rule 6: ts/no-base-to-string (X15006)
// =============================================================================

@(private = "package")
_check_base_to_string_template :: proc(ctx: ^_Lint_Ctx, tl: ^ast.Template_Literal) {
	if tl == nil {
		return
	}
	for e in tl.expressions {
		_check_base_to_string_expr(ctx, e)
	}
}

@(private = "package")
_check_base_to_string_call :: proc(ctx: ^_Lint_Ctx, call: ^ast.Call_Expr) {
	if call == nil {
		return
	}
	callee := ast.expr_without_parens(call.callee)
	if id, is_id := callee.(^ast.Ident_Ref); is_id && id != nil && id.name == "String" {
		// FP GUARD: Do not flag calls to a locally shadowed `String` parameter/variable/function.
		if ctx.chk != nil && ctx.chk.pb != nil {
			if atom, ok := _lookup_atom(ctx.chk, "String"); ok {
				sym_id := binder.resolve_name(ctx.chk.pb, ctx.file_id, id.id, atom, binder.SYMBOL_VALUE_MASK)
				if sym_id != binder.SYMBOL_ID_NONE {
					canon := binder.get_canonical_symbol(ctx.chk.pb, sym_id)
					if gsym, has_g := binder.symbol_table_pool_get(&ctx.chk.pb.tables, ctx.chk.pb.globals, atom); has_g {
						if canon != binder.get_canonical_symbol(ctx.chk.pb, gsym) {
							return
						}
					} else {
						return
					}
				}
			}
		}
		if len(call.arguments) >= 1 {
			if arg_e, ok := ast.argument_as_expr(call.arguments[0]); ok {
				_check_base_to_string_expr(ctx, arg_e)
			}
		}
		return
	}
	if sm, is_sm := callee.(^ast.Static_Member_Expr); is_sm && sm != nil && sm.property.name == "toString" {
		if len(call.arguments) == 0 {
			_check_base_to_string_expr(ctx, sm.object)
		}
	}
}

@(private = "package")
_check_base_to_string_binary :: proc(ctx: ^_Lint_Ctx, bin: ^ast.Binary_Expr) {
	if bin == nil || bin.op != .Addition {
		return
	}
	ta := &ctx.chk.store
	left_t := query_expr_type(ctx.chk, ctx.file_id, bin.left)
	right_t := query_expr_type(ctx.chk, ctx.file_id, bin.right)

	left_is_str := _is_string_like_type(ta, left_t)
	right_is_str := _is_string_like_type(ta, right_t)

	if left_is_str && !right_is_str {
		_check_base_to_string_expr(ctx, bin.right)
	} else if right_is_str && !left_is_str {
		_check_base_to_string_expr(ctx, bin.left)
	}
}

@(private = "package")
_check_base_to_string_assign :: proc(ctx: ^_Lint_Ctx, assign: ^ast.Assignment_Expr) {
	if assign == nil || assign.op != .Addition {
		return
	}
	left_expr, ok := _assign_target_as_expr(assign.left)
	if !ok {
		return
	}
	left_t := query_expr_type(ctx.chk, ctx.file_id, left_expr)
	if _is_string_like_type(&ctx.chk.store, left_t) {
		_check_base_to_string_expr(ctx, assign.right)
	}
}

@(private = "file")
_check_base_to_string_expr :: proc(ctx: ^_Lint_Ctx, expr: ast.Expr) {
	if expr == nil {
		return
	}
	tid := query_expr_type(ctx.chk, ctx.file_id, expr)
	ta := &ctx.chk.store
	if has_custom_to_string(ta, ctx.chk, tid) {
		return
	}
	found_str := checker.type_string(ctx.chk, tid)
	_emit_rule_diag(
		ctx,
		.Ts_No_Base_To_String,
		ast.expr_span(expr),
		"primitive or object with custom toString()",
		found_str,
		"object inherits Object.prototype.toString() and will evaluate to '[object Object]'",
	)
}

@(private = "file", require_results)
_is_string_like_type :: proc "contextless" (ta: ^ct.Type_Store, tid: ct.Type_Id) -> bool {
	if is_any_or_unknown_or_error(ta, tid) {
		return false
	}
	return (ct.store_flags(ta, tid) & ct.TYPE_FLAGS_STRING_LIKE) != {}
}

@(private = "file", require_results)
_assign_target_as_expr :: proc "contextless" (target: ast.Assign_Target) -> (ast.Expr, bool) {
	#partial switch t in target {
	case ^ast.Ident_Ref:
		return t, true
	case ^ast.Static_Member_Expr:
		return t, true
	case ^ast.Computed_Member_Expr:
		return t, true
	case ^ast.Private_Field_Expr:
		return t, true
	}
	return nil, false
}

// =============================================================================
// Rule 8: ts/no-unnecessary-type-assertion (X15008)
// =============================================================================

// Part (a): Non-null assertion `expr!` when `expr` is already non-nullish.
@(private = "package")
_check_unnecessary_non_null :: proc(ctx: ^_Lint_Ctx, e: ^ast.Ts_Non_Null_Expr) {
	if e == nil || e.expression == nil || !ctx.chk.opts.strict_null_checks {
		return
	}
	// FP GUARD: Without `noUncheckedIndexedAccess`, `arr[i]!` asserts the lookup is defined at runtime.
	if !ctx.chk.opts.no_unchecked_indexed_access &&
		_expr_is_unchecked_index_read(ctx.chk, ctx.file_id, e.expression, ctx.unchecked_index_syms[:]) {
		return
	}
	// FP GUARD: Definite assignment assertion on uninitialized `let`/`var` (e.g. assigned inside a
	// callback or conditional branch); removing `!` triggers TS2454.
	if id, is_id := ast.expr_without_parens(e.expression).(^ast.Ident_Ref); is_id && id != nil {
		canon := _resolve_ident_canon_sym(ctx, id)
		if _is_definitely_unassigned_at(ctx, canon, e.span.start) {
			return
		}
	}
	// Resolve un-narrowed type when operand is closure-mutated or explicitly annotated nullable.
	cur := _resolve_nullish_cmp_operand_type(ctx, e.expression)
	ta := &ctx.chk.store

	// FP GUARDS: never flag `any`, `unknown`, `error`, `never`, or unresolved/generic types.
	if is_opaque_or_unresolved(ta, cur) || cur == ct.TYPE_NEVER || cur == ct.TYPE_SILENT_NEVER {
		return
	}
	if contains_nullish(ta, cur) {
		return
	}

	inner_span := ast.expr_span(e.expression)
	_, is_num_lit := ast.expr_without_parens(e.expression).(^ast.Numeric_Literal)
	has_fix := !is_num_lit && sp.is_valid(e.span) && sp.is_valid(inner_span) && inner_span.end < e.span.end
	if has_fix && ctx.sf != nil && _has_comment_in_range(ctx.sf.text, inner_span.end, e.span.end) {
		has_fix = false
	}
	repl := _deletion_replacement(ctx.sf.text, inner_span.end, e.span.end) if (has_fix && ctx.sf != nil) else ""
	fix_edit := diag.Fix_Edit{
		span        = sp.from_bounds(inner_span.end, e.span.end),
		replacement = repl,
	}
	_emit_rule_diag(
		ctx,
		.Ts_No_Unnecessary_Type_Assertion,
		e.span,
		"non-nullish expression without '!'",
		"unnecessary non-null assertion '!'",
		"expression is already non-nullish; remove '!'",
		has_fix = has_fix,
		fix_edit = fix_edit,
		fix_safety = .Safe,
	)
}

// Part (b1): `expr as T` where `expr` already has type identical to `T`.
@(private = "package")
_check_unnecessary_as_expr :: proc(ctx: ^_Lint_Ctx, e: ^ast.Ts_As_Expr) {
	if e == nil || e.expression == nil || e.type_annotation == nil {
		return
	}
	if !_is_redundant_assertion_types(ctx, e.expression, e.type_annotation) {
		return
	}

	inner_span := ast.expr_span(e.expression)
	has_fix := sp.is_valid(e.span) && sp.is_valid(inner_span) && inner_span.end < e.span.end
	if has_fix && ctx.sf != nil && _has_comment_in_range(ctx.sf.text, inner_span.end, e.span.end) {
		has_fix = false
	}
	repl := _deletion_replacement(ctx.sf.text, inner_span.end, e.span.end) if (has_fix && ctx.sf != nil) else ""
	fix_edit := diag.Fix_Edit{
		span        = sp.from_bounds(inner_span.end, e.span.end),
		replacement = repl,
	}
	_emit_rule_diag(
		ctx,
		.Ts_No_Unnecessary_Type_Assertion,
		e.span,
		"expression without redundant type assertion",
		"redundant 'as' type assertion",
		"expression already has the asserted type; remove the 'as' assertion",
		has_fix = has_fix,
		fix_edit = fix_edit,
		fix_safety = .Safe,
	)
}

// Part (b2): `<T>expr` where `expr` already has type identical to `T`.
@(private = "package")
_check_unnecessary_type_assertion :: proc(ctx: ^_Lint_Ctx, wctx: ^ast.Walk_Ctx, e: ^ast.Ts_Type_Assertion) {
	if e == nil || e.expression == nil || e.type_annotation == nil {
		return
	}
	if !_is_redundant_assertion_types(ctx, e.expression, e.type_annotation) {
		return
	}

	inner_span := ast.expr_span(e.expression)
	has_fix := sp.is_valid(e.span) && sp.is_valid(inner_span) && e.span.start < inner_span.start
	if has_fix && ctx.sf != nil && _has_comment_in_range(ctx.sf.text, e.span.start, inner_span.start) {
		has_fix = false
	}

	// If removing `<T>` would expose `{...}` / `function` / `class` / `let[` at statement start
	// or `{...}` as an arrow body, wrap the inner expression in `(` ... `)` atomically.
	if has_fix && _prefix_deletion_needs_parens(wctx, e, e.expression) {
		if inner_span.start < e.span.end {
			need_asi := ctx.sf != nil && _prefix_deletion_needs_asi_semi(wctx, ctx.sf.text, e, e.span.start, '(')
			open_repl := ";(" if need_asi else "("
			edits := [2]diag.Fix_Edit{
				{span = sp.from_bounds(e.span.start, inner_span.start), replacement = open_repl},
				{span = sp.empty_at(e.span.end), replacement = ")"},
			}
			_emit_rule_diag_multi(
				ctx,
				.Ts_No_Unnecessary_Type_Assertion,
				e.span,
				"expression without redundant type assertion",
				"redundant angle-bracket type assertion",
				"expression already has the asserted type; remove the type assertion",
				edits[:],
				.Safe,
			)
		} else {
			_emit_rule_diag(
				ctx,
				.Ts_No_Unnecessary_Type_Assertion,
				e.span,
				"expression without redundant type assertion",
				"redundant angle-bracket type assertion",
				"expression already has the asserted type; remove the type assertion",
			)
		}
		return
	}

	// Prevent token/operator pasting and ASI token-joining on `<T>(n + 1)` after unterminated statements.
	repl := ""
	if has_fix && ctx.sf != nil {
		if int(inner_span.start) < len(ctx.sf.text) &&
			_prefix_deletion_needs_asi_semi(wctx, ctx.sf.text, e, e.span.start, ctx.sf.text[inner_span.start]) {
			repl = ";"
		} else {
			repl = _deletion_replacement(ctx.sf.text, e.span.start, inner_span.start)
		}
	}
	fix_edit := diag.Fix_Edit{
		span        = sp.from_bounds(e.span.start, inner_span.start),
		replacement = repl,
	}
	_emit_rule_diag(
		ctx,
		.Ts_No_Unnecessary_Type_Assertion,
		e.span,
		"expression without redundant type assertion",
		"redundant angle-bracket type assertion",
		"expression already has the asserted type; remove the type assertion",
		has_fix = has_fix,
		fix_edit = fix_edit,
		fix_safety = .Safe,
	)
}

@(private = "file", require_results)
_is_redundant_assertion_types :: proc(
	ctx: ^_Lint_Ctx,
	expr: ast.Expr,
	tn: ast.Ts_Type,
) -> bool {
	// FP GUARD: NEVER flag `as const` / `<const>`.
	if checker.is_const_type_reference(tn) {
		return false
	}

	ta := &ctx.chk.store
	target_t := query_type_node(ctx.chk, ctx.file_id, tn)
	// FP GUARD: NEVER flag `as any`, `as unknown`, or unresolved target types.
	if is_any_or_unknown_or_error(ta, target_t) {
		return false
	}

	expr_t := _resolve_assertion_expr_type(ctx, expr)
	if is_any_or_unknown_or_error(ta, expr_t) {
		return false
	}

	// FP GUARD: NEVER flag assertions on fresh literals (e.g., `"a" as "a"` prevents widening
	// in `let x = "a" as "a"`, and `"a" as string` widens a literal).
	if .Fresh_Literal in ct.store_object_flags(ta, expr_t) {
		return false
	}
	if _is_literal_expr(expr) {
		return false
	}

	expr_reg := ct.get_regular_type(ta, expr_t)
	target_reg := ct.get_regular_type(ta, target_t)

	// FP GUARD: NEVER flag expressions that receive contextual typing from `as T` / `<T>expr`
	// (e.g. `[] as string[]`, `["a", 1] as [string, number]`, `((x) => x) as (s: string) => string`,
	// `{ kind: "a" } as { kind: "a" | "b" }`), because the checker caches the contextually typed
	// result on the inner expression, and removing `as T` changes its inferred type or breaks TS.
	if _expr_is_contextually_typed_by_assertion(ctx, expr, target_reg, 0) {
		return false
	}

	// FP GUARD: Never treat types containing `any` or `error` (e.g., `any[] as Unresolved[]` -> `any[]` vs `error[]`)
	// as redundant assertions.
	if contains_any_or_error(ta, expr_reg) || contains_any_or_error(ta, target_reg) {
		return false
	}

	// FP GUARD: Structural identity in the checker can treat `{}` and `{ readonly minLength?: number }`
	// (or `{ a: number }` and `{ a: number; b?: string }`, or `{}` and `Record<string, unknown>`) as
	// mutually assignable because missing optional properties are satisfied structurally, yet deleting
	// `as { readonly minLength?: number }` breaks `opts.minLength` compilation! Require identical
	// visible property/signature surface recursively whenever `expr_reg != target_reg`.
	if expr_reg != target_reg {
		if !_types_have_identical_surface(ctx.chk, expr_reg, target_reg, 0) {
			return false
		}
	}

	save_diags := ctx.chk.diags
	ctx.chk.diags = nil
	defer ctx.chk.diags = save_diags

	return checker.is_type_identical_to(ctx.chk, expr_reg, target_reg)
}

@(private = "file", require_results)
_types_have_identical_surface :: proc(
	c: ^checker.Checker,
	a_in: ct.Type_Id,
	b_in: ct.Type_Id,
	depth: int,
) -> bool {
	if a_in == b_in {
		return true
	}
	if c == nil || depth >= 8 {
		return false
	}
	ta := &c.store
	a := ct.get_regular_type(ta, unwrap_query_type(c, a_in))
	b := ct.get_regular_type(ta, unwrap_query_type(c, b_in))
	if a == b {
		return true
	}
	ha := ct.store_header(ta, a)
	hb := ct.store_header(ta, b)
	if ha == nil || hb == nil {
		return false
	}
	if ha.kind != hb.kind {
		// Allow `boolean` vs `true | false`, otherwise reject cross-kind assertions
		// (e.g. `{ a: number } | {}` as `{ a?: number }` changes property access legality!).
		if (a == ct.TYPE_BOOLEAN && hb.kind == .Union) || (b == ct.TYPE_BOOLEAN && ha.kind == .Union) {
			return true
		}
		return false
	}

	#partial switch ha.kind {
	case .Object:
		checker.ensure_object_members_resolved(c, a)
		checker.ensure_object_members_resolved(c, b)
		ao := ct.store_object(ta, a)
		bo := ct.store_object(ta, b)
		if ao == nil || bo == nil {
			return false
		}

		// Compare generic type references (`Array<T>` vs `ReadonlyArray<T>`, `Map<K, V>` vs `Map<K, V>`).
		a_is_ref := .Reference in ha.object_flags
		b_is_ref := .Reference in hb.object_flags
		if a_is_ref && b_is_ref && ao.target != ct.TYPE_NONE && ao.target == bo.target {
			a_args := ct.object_type_args(ta, ao)
			b_args := ct.object_type_args(ta, bo)
			if len(a_args) != len(b_args) {
				return false
			}
			for i in 0 ..< len(a_args) {
				if !_types_have_identical_surface(c, a_args[i], b_args[i], depth + 1) {
					return false
				}
			}
		}

		// Compare exact property set: every property name, optionality, readonly modifier, and value surface must match!
		a_props := ct.object_props(ta, ao)
		b_props := ct.object_props(ta, bo)
		if len(a_props) != len(b_props) {
			return false
		}
		for &ap in a_props {
			bp, found := ct.object_find_prop(ta, bo, ap.name)
			if !found || bp == nil {
				return false
			}
			if (.Optional in ap.flags) != (.Optional in bp.flags) {
				return false
			}
			if (.Readonly in ap.flags) != (.Readonly in bp.flags) {
				return false
			}
			if !_types_have_identical_surface(c, ap.type_id, bp.type_id, depth + 1) {
				return false
			}
		}

		// Compare index signatures (presence, key type, readonly modifier, and value surface).
		a_idxs := ct.object_index_infos(ta, ao)
		b_idxs := ct.object_index_infos(ta, bo)
		if len(a_idxs) != len(b_idxs) {
			return false
		}
		for &ai in a_idxs {
			matched := false
			for &bi in b_idxs {
				if ai.key_type == bi.key_type {
					if ai.is_readonly != bi.is_readonly {
						return false
					}
					if !_types_have_identical_surface(c, ai.value_type, bi.value_type, depth + 1) {
						return false
					}
					matched = true
					break
				}
			}
			if !matched {
				return false
			}
		}

		// Compare call & construct signature counts.
		if len(ct.object_call_sigs(ta, ao)) != len(ct.object_call_sigs(ta, bo)) {
			return false
		}
		if len(ct.object_construct_sigs(ta, ao)) != len(ct.object_construct_sigs(ta, bo)) {
			return false
		}
		return true

	case .Union:
		au := ct.store_union(ta, a)
		bu := ct.store_union(ta, b)
		if au == nil || bu == nil || len(au.types) != len(bu.types) {
			return false
		}
		for am in au.types {
			matched := false
			for bm in bu.types {
				if _types_have_identical_surface(c, am, bm, depth + 1) {
					matched = true
					break
				}
			}
			if !matched {
				return false
			}
		}
		return true

	case .Tuple:
		at := ct.store_tuple(ta, a)
		bt := ct.store_tuple(ta, b)
		if at == nil || bt == nil || len(at.elem_types) != len(bt.elem_types) || at.is_readonly != bt.is_readonly {
			return false
		}
		for i in 0 ..< len(at.elem_types) {
			if !_types_have_identical_surface(c, at.elem_types[i], bt.elem_types[i], depth + 1) {
				return false
			}
		}
		return true

	case .Intersection:
		ai := ct.store_intersection(ta, a)
		bi := ct.store_intersection(ta, b)
		if ai == nil || bi == nil || len(ai.types) != len(bi.types) {
			return false
		}
		for am in ai.types {
			matched := false
			for bm in bi.types {
				if _types_have_identical_surface(c, am, bm, depth + 1) {
					matched = true
					break
				}
			}
			if !matched {
				return false
			}
		}
		return true
	}

	return true
}

@(private = "file", require_results)
_resolve_assertion_expr_type :: proc(ctx: ^_Lint_Ctx, raw_expr: ast.Expr) -> ct.Type_Id {
	inner := ast.expr_without_parens(raw_expr)
	if inner == nil {
		return ct.TYPE_NONE
	}
	ta := &ctx.chk.store
	#partial switch e in inner {
	case ^ast.Ident_Ref:
		canon := _resolve_ident_canon_sym(ctx, e)
		if _is_closure_mutated_sym(ctx, canon) || _is_annotated_nullable_sym(ctx, canon) {
			decl_t := unwrap_query_type(ctx.chk, checker.get_type_of_symbol(ctx.chk, canon))
			if decl_t == ct.TYPE_NONE || decl_t == ct.TYPE_ERROR {
				return ct.TYPE_UNKNOWN
			}
			return decl_t
		}
	case ^ast.Chain_Expr, ^ast.Static_Member_Expr, ^ast.Computed_Member_Expr, ^ast.Private_Field_Expr:
		if len(ctx.closure_mutated_syms) > 0 || len(ctx.closure_mutated_prop_roots) > 0 || len(ctx.annotated_nullable_syms) > 0 || len(ctx.closure_mutated_this_spans) > 0 || _in_async_after_await(ctx) {
			mt, opt_u, changed := _eval_unnarrowed_member_type(ctx, inner)
			if changed {
				if is_opaque_or_unresolved(ta, mt) {
					return ct.TYPE_UNKNOWN
				}
				if opt_u {
					u, _ := ct.make_union2(ta, mt, ct.TYPE_UNDEFINED)
					return u
				}
				return mt
			}
		}
	}
	return query_expr_type(ctx.chk, ctx.file_id, raw_expr)
}

@(private = "file", require_results)
_fn_params_or_return_need_contextual_type :: proc "contextless" (
	params: ^ast.Formal_Parameters,
	return_type: ast.Ts_Type,
) -> bool {
	if return_type == nil {
		return true
	}
	if params != nil {
		for &p in params.items {
			if p.type_annotation == nil {
				return true
			}
		}
		if params.rest != nil && params.rest.type_annotation == nil {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_type_is_or_contains_tuple :: proc "contextless" (ta: ^ct.Type_Store, tid: ct.Type_Id, depth: int = 0) -> bool {
	if ta == nil || depth >= 6 {
		return false
	}
	h := ct.store_header(ta, tid)
	if h == nil {
		return false
	}
	if h.kind == .Tuple {
		return true
	}
	if h.kind == .Union {
		u := ct.store_union(ta, tid)
		if u != nil {
			for m in u.types {
				if _type_is_or_contains_tuple(ta, m, depth + 1) {
					return true
				}
			}
		}
	}
	return false
}

@(private = "file", require_results)
_callee_has_generic_sig :: proc(ctx: ^_Lint_Ctx, callee: ast.Expr, is_construct: bool) -> bool {
	if ctx == nil || callee == nil {
		return false
	}
	ta := &ctx.chk.store
	callee_t := query_expr_type(ctx.chk, ctx.file_id, callee)
	if is_any_or_unknown_or_error(ta, callee_t) {
		return false
	}
	sigs, s_err := make([dynamic]ct.Sig_Id, 0, 4, ctx.work_alloc)
	if s_err != .None {
		return false
	}
	defer delete(sigs)

	if is_construct {
		collect_construct_signatures(ctx.chk, callee_t, &sigs)
	} else {
		collect_callee_signatures(ctx.chk, callee_t, &sigs)
	}
	for sid in sigs {
		if sig := ct.store_signature(ta, sid); sig != nil && len(sig.type_params) > 0 {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_call_args_have_contextual_expr :: proc(
	ctx: ^_Lint_Ctx,
	args: []ast.Argument,
	target_reg: ct.Type_Id,
	depth: int,
) -> bool {
	for arg in args {
		arg_e, ok := ast.argument_as_expr(arg)
		if !ok || arg_e == nil {
			continue
		}
		if _expr_is_contextually_typed_by_assertion(ctx, arg_e, target_reg, depth) {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_expr_is_contextually_typed_by_assertion :: proc(
	ctx: ^_Lint_Ctx,
	raw_expr: ast.Expr,
	target_reg: ct.Type_Id,
	depth: int,
) -> bool {
	if ctx == nil || raw_expr == nil || depth >= 8 {
		return false
	}
	ta := &ctx.chk.store
	inner := ast.expr_without_parens(raw_expr)
	if inner == nil {
		return false
	}
	#partial switch e in inner {
	case ^ast.Array_Expr:
		if e == nil {
			return false
		}
		// Empty array `[] as T[]` would infer `never[]` / implicit `any[]` without the assertion.
		if len(e.elements) == 0 {
			return true
		}
		// Tuple assertions `["a", 1] as [string, number]` change inferred `(string | number)[]` to tuple.
		if _type_is_or_contains_tuple(ta, target_reg) {
			return true
		}
		// Array literals with nested literals/objects/arrays/functions/spreads receive contextual element typing.
		for elem in e.elements {
			if el, is_expr := ast.array_elem_as_expr(elem); is_expr {
				if _is_literal_expr(el) || _expr_is_contextually_typed_by_assertion(ctx, el, target_reg, depth + 1) {
					return true
				}
			} else {
				// Elision or Spread_Element
				return true
			}
		}
		return false

	case ^ast.Object_Expr:
		// Object literals receive contextual typing for properties, literal discriminants, and method params.
		return e != nil

	case ^ast.Arrow_Function_Expr:
		if e == nil {
			return false
		}
		return _fn_params_or_return_need_contextual_type(e.params, e.return_type)

	case ^ast.Function_Node:
		if e == nil {
			return false
		}
		return _fn_params_or_return_need_contextual_type(e.params, e.return_type)

	case ^ast.Template_Literal:
		return e != nil

	case ^ast.Call_Expr:
		if e == nil {
			return false
		}
		// Generic call without explicit type args (`identity([]) as string[]`, `create() as string`,
		// `parse("x") as { id: number }`, `Promise.resolve([]) as Promise<string[]>`,
		// `[1, 2].map(() => []) as string[][]`) or call with contextually typed args receives
		// contextual return-type inference from the outer `as T` / `<T>` assertion!
		if e.type_arguments == nil {
			if _callee_has_generic_sig(ctx, e.callee, is_construct = false) {
				return true
			}
			if _call_args_have_contextual_expr(ctx, e.arguments, target_reg, depth + 1) {
				return true
			}
		}
		return false

	case ^ast.New_Expr:
		if e == nil {
			return false
		}
		// Generic constructor without explicit type args (`new Set() as Set<string>`) or
		// contextually typed constructor args receives contextual type inference from `as T`.
		if e.type_arguments == nil {
			if _callee_has_generic_sig(ctx, e.callee, is_construct = true) {
				return true
			}
			if _call_args_have_contextual_expr(ctx, e.arguments, target_reg, depth + 1) {
				return true
			}
		}
		return false

	case ^ast.Tagged_Template_Expr:
		if e == nil {
			return false
		}
		if e.type_arguments == nil {
			if _callee_has_generic_sig(ctx, e.tag, is_construct = false) {
				return true
			}
			if e.quasi != nil {
				for sub in e.quasi.expressions {
					if _expr_is_contextually_typed_by_assertion(ctx, sub, target_reg, depth + 1) {
						return true
					}
				}
			}
		}
		return false

	case ^ast.Await_Expr:
		if e == nil {
			return false
		}
		// `(await fetchJson()) as { name: string }`: checker pushes `Promise<T>` contextual type
		// into the awaited call expression!
		return _expr_is_contextually_typed_by_assertion(ctx, e.argument, target_reg, depth + 1)

	case ^ast.Chain_Expr:
		if e == nil {
			return false
		}
		if call, is_call := e.expression.(^ast.Call_Expr); is_call && call != nil {
			return _expr_is_contextually_typed_by_assertion(ctx, call, target_reg, depth + 1)
		}
		return false

	case ^ast.Conditional_Expr:
		if e == nil {
			return false
		}
		return _is_literal_expr(e.consequent) ||
			_is_literal_expr(e.alternate) ||
			_expr_is_contextually_typed_by_assertion(ctx, e.consequent, target_reg, depth + 1) ||
			_expr_is_contextually_typed_by_assertion(ctx, e.alternate, target_reg, depth + 1)

	case ^ast.Logical_Expr:
		if e == nil {
			return false
		}
		return _is_literal_expr(e.left) ||
			_is_literal_expr(e.right) ||
			_expr_is_contextually_typed_by_assertion(ctx, e.left, target_reg, depth + 1) ||
			_expr_is_contextually_typed_by_assertion(ctx, e.right, target_reg, depth + 1)
	}
	return false
}

@(private = "file", require_results)
_is_literal_expr :: proc "contextless" (raw_expr: ast.Expr) -> bool {
	inner := ast.expr_without_parens(raw_expr)
	#partial switch _ in inner {
	case ^ast.String_Literal, ^ast.Numeric_Literal, ^ast.Boolean_Literal, ^ast.BigInt_Literal, ^ast.Null_Literal:
		return true
	}
	return false
}
