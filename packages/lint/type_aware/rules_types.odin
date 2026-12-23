#+vet explicit-allocators
package lint_type_aware

import "core:strings"
import "mimir:ast"
import "mimir:diag"
import sp "mimir:span"
import checker "mimir_check:checker"
import ct "mimir_check:types"

// =============================================================================
// Rule 4: ts/no-unnecessary-condition (X15004)
// =============================================================================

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

	// FP GUARD: Avoid cascading duplicate diagnostics on `if (a && b)` / `a || b || c` when
	// `left` itself already triggers `_check_unnecessary_cond_expr` inside the `Logical_Expr` visit.
	if log_e, is_log := inner.(^ast.Logical_Expr); is_log && log_e != nil {
		if log_e.op == .And || log_e.op == .Or {
			left_t := unwrap_query_type(ctx.chk, query_expr_type(ctx.chk, ctx.file_id, log_e.left))
			if !is_opaque_or_unresolved(&ctx.chk.store, left_t) {
				if log_e.op == .And && is_always_falsy(&ctx.chk.store, left_t) {
					return
				}
				if log_e.op == .Or && is_always_truthy(&ctx.chk.store, ctx.chk, left_t) {
					return
				}
			}
		}
	}

	// FP GUARD: Without `noUncheckedIndexedAccess`, TS types `arr[i]` / `record[k]` as `T` even
	// though runtime lookup may yield `undefined`.
	if !ctx.chk.opts.no_unchecked_indexed_access && _is_indexed_access_expr(inner) {
		return
	}

	tid := query_expr_type(ctx.chk, ctx.file_id, cond)
	ta := &ctx.chk.store
	cur := unwrap_query_type(ctx.chk, tid)

	// CRITICAL FP GUARDS: never flag `any`, `unknown`, `error`, generic/opaque types.
	if is_opaque_or_unresolved(ta, cur) {
		return
	}

	// FP GUARD: Mutable `let`/`var` variables mutated inside nested closures/callbacks (e.g.,
	// `let found = false; items.forEach(() => { found = true; }); if (found)`, or `let mask = 0;`,
	// or `let item: T | undefined = undefined;`) have unsound intraprocedural CFA narrowings.
	if id, is_id := inner.(^ast.Ident_Ref); is_id && _is_closure_mutated_ident(ctx, id) {
		return
	}

	// Avoid duplicate noise on `if (promise)` when `ts/no-misused-promises` already reports it.
	if ctx.en_misused_promises && is_promise_like_all(ta, ctx.chk, cur) {
		return
	}

	if is_always_falsy(ta, cur) {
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

	if is_always_truthy(ta, ctx.chk, cur) {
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
	if !ctx.chk.opts.no_unchecked_indexed_access && _is_indexed_access_expr(inner) {
		return
	}
	if id, is_id := inner.(^ast.Ident_Ref); is_id && _is_closure_mutated_ident(ctx, id) {
		return
	}

	tid := query_expr_type(ctx.chk, ctx.file_id, expr.left)
	ta := &ctx.chk.store
	cur := unwrap_query_type(ctx.chk, tid)
	if is_opaque_or_unresolved(ta, cur) || cur == ct.TYPE_NEVER || cur == ct.TYPE_SILENT_NEVER {
		return
	}

	if is_nullish(ta, cur) {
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

	if !contains_nullish(ta, cur) {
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
	if !ctx.chk.opts.no_unchecked_indexed_access && _is_indexed_access_expr(inner) {
		return
	}
	if id, is_id := inner.(^ast.Ident_Ref); is_id && _is_closure_mutated_ident(ctx, id) {
		return
	}

	tid := query_expr_type(ctx.chk, ctx.file_id, base)
	ta := &ctx.chk.store
	cur := unwrap_query_type(ctx.chk, tid)
	if is_opaque_or_unresolved(ta, cur) || cur == ct.TYPE_NEVER || cur == ct.TYPE_SILENT_NEVER {
		return
	}

	if !contains_nullish(ta, cur) {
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

@(private = "file", require_results)
_is_indexed_access_expr :: proc "contextless" (raw_expr: ast.Expr, depth: int = 0) -> bool {
	if depth >= 16 {
		return false
	}
	inner := ast.expr_without_parens(raw_expr)
	if inner == nil {
		return false
	}
	#partial switch e in inner {
	case ^ast.Computed_Member_Expr:
		return true
	case ^ast.Chain_Expr:
		if e != nil {
			_, is_comp := e.expression.(^ast.Computed_Member_Expr)
			return is_comp
		}
	case ^ast.Logical_Expr:
		if e != nil {
			if e.op == .Coalesce || e.op == .Or {
				// Chained indexed fallbacks like `match[1] ?? match[2] ?? match[3]` can still yield undefined.
				return _is_indexed_access_expr(e.left, depth + 1) && _is_indexed_access_expr(e.right, depth + 1)
			}
			if e.op == .And {
				return _is_indexed_access_expr(e.right, depth + 1)
			}
		}
	case ^ast.Conditional_Expr:
		if e != nil {
			return _is_indexed_access_expr(e.consequent, depth + 1) || _is_indexed_access_expr(e.alternate, depth + 1)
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

// Resolve a `case <expr>:` literal type, including unary `-<number>` literals.
@(private = "file", require_results)
_resolve_switch_case_type :: proc(ctx: ^_Lint_Ctx, test: ast.Expr) -> ct.Type_Id {
	inner := ast.expr_without_parens(test)
	if u, is_unary := inner.(^ast.Unary_Expr); is_unary && u != nil && u.op == .Unary_Negation {
		if num, is_num := ast.expr_without_parens(u.argument).(^ast.Numeric_Literal); is_num && num != nil {
			lit, _ := ct.make_number_literal(&ctx.chk.store, -num.value)
			return lit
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
	if !ctx.chk.opts.no_unchecked_indexed_access && _is_indexed_access_expr(e.expression) {
		return
	}
	inner_t := query_expr_type(ctx.chk, ctx.file_id, e.expression)
	ta := &ctx.chk.store
	cur := unwrap_query_type(ctx.chk, inner_t)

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
			edits := [2]diag.Fix_Edit{
				{span = sp.from_bounds(e.span.start, inner_span.start), replacement = "("},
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

	// Prevent token/operator pasting on `return<number>n` -> `return n`, `a-<number>-x` -> `a -x`, etc.
	repl := _deletion_replacement(ctx.sf.text, e.span.start, inner_span.start) if (has_fix && ctx.sf != nil) else ""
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

	expr_t := query_expr_type(ctx.chk, ctx.file_id, expr)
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

	// FP GUARD: Never treat types containing `any` or `error` (e.g., `any[] as Unresolved[]` -> `any[]` vs `error[]`)
	// as redundant assertions.
	if contains_any_or_error(ta, expr_reg) || contains_any_or_error(ta, target_reg) {
		return false
	}

	// FP GUARD: Structural mutual assignability (`is_type_identical_to`) considers `{}` and
	// `Record<string, unknown>` (`{ [key: string]: unknown }`) mutually assignable, yet removing
	// `as Record<string, unknown>` breaks element indexing `[k]`! Require index-signature parity
	// and never equate `TYPE_EMPTY_OBJECT` (`{}`) with a non-empty object/index-signature target.
	if expr_reg != target_reg {
		eh := ct.store_header(ta, expr_reg)
		th := ct.store_header(ta, target_reg)
		if eh != nil && th != nil && eh.kind == .Object && th.kind == .Object {
			checker.ensure_object_members_resolved(ctx.chk, expr_reg)
			checker.ensure_object_members_resolved(ctx.chk, target_reg)
			eobj := ct.store_object(ta, expr_reg)
			tobj := ct.store_object(ta, target_reg)
			if eobj != nil && tobj != nil {
				if (len(ct.object_index_infos(ta, eobj)) == 0) != (len(ct.object_index_infos(ta, tobj)) == 0) {
					return false
				}
				if expr_reg == ct.TYPE_EMPTY_OBJECT && (len(ct.object_props(ta, tobj)) > 0 || len(ct.object_index_infos(ta, tobj)) > 0 || len(ct.object_call_sigs(ta, tobj)) > 0) {
					return false
				}
			}
		}
	}

	save_diags := ctx.chk.diags
	ctx.chk.diags = nil
	defer ctx.chk.diags = save_diags

	return checker.is_type_identical_to(ctx.chk, expr_reg, target_reg)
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
