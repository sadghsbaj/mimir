#+vet explicit-allocators
package lint_type_aware

import "mimir:ast"
import "mimir:diag"
import sp "mimir:span"
import checker "mimir_check:checker"
import ct "mimir_check:types"

// =============================================================================
// Rule 1: ts/no-floating-promises (X15001)
// =============================================================================

@(private = "package")
_check_floating_promises :: proc(ctx: ^_Lint_Ctx, stmt: ^ast.Expr_Stmt) {
	if stmt == nil || stmt.expression == nil {
		return
	}
	_check_floating_expr(ctx, stmt.expression)
}

@(private = "file")
_check_floating_expr :: proc(ctx: ^_Lint_Ctx, raw_expr: ast.Expr) {
	expr := ast.expr_without_parens(raw_expr)
	if expr == nil {
		return
	}

	// Sequence expressions `(a, b)`: check each sub-expression individually.
	if seq, is_seq := expr.(^ast.Sequence_Expr); is_seq && seq != nil {
		for sub in seq.expressions {
			_check_floating_expr(ctx, sub)
		}
		return
	}

	// Syntactic FP guards: explicitly handled/discarded/stored Promises.
	if _is_handled_promise_expr(expr) {
		return
	}

	tid := query_expr_type(ctx.chk, ctx.file_id, raw_expr)
	ta := &ctx.chk.store
	if is_any_or_unknown_or_error(ta, tid) {
		return
	}
	if !contains_thenable(ta, ctx.chk, tid) {
		return
	}

	expr_span := ast.expr_span(raw_expr)
	in_async := _in_async_fn(ctx)
	hint := "add 'await ' or 'void ' before the Promise expression, or attach '.catch()'" if in_async else "add 'void ' before the Promise expression, or attach '.catch()'"
	need_lead_space :=
		ctx.sf != nil &&
		sp.is_valid(expr_span) &&
		expr_span.start > 0 &&
		int(expr_span.start) <= len(ctx.sf.text) &&
		_is_word_byte(ctx.sf.text[expr_span.start - 1])

	if _needs_unary_parens(raw_expr) {
		open_repl: string
		if in_async {
			open_repl = " await (" if need_lead_space else "await ("
		} else {
			open_repl = " void (" if need_lead_space else "void ("
		}
		if sp.is_valid(expr_span) && expr_span.start < expr_span.end {
			edits := [2]diag.Fix_Edit{
				{span = sp.empty_at(expr_span.start), replacement = open_repl},
				{span = sp.empty_at(expr_span.end), replacement = ")"},
			}
			_emit_rule_diag_multi(
				ctx,
				.Ts_No_Floating_Promises,
				expr_span,
				"awaited, returned, or void-marked Promise",
				"floating Promise",
				hint,
				edits[:],
				.Suggestion,
			)
		} else {
			_emit_rule_diag(
				ctx,
				.Ts_No_Floating_Promises,
				expr_span,
				"awaited, returned, or void-marked Promise",
				"floating Promise",
				hint,
			)
		}
		return
	}

	fix_text: string
	if in_async {
		fix_text = " await " if need_lead_space else "await "
	} else {
		fix_text = " void " if need_lead_space else "void "
	}
	_emit_rule_diag(
		ctx,
		.Ts_No_Floating_Promises,
		expr_span,
		"awaited, returned, or void-marked Promise",
		"floating Promise",
		hint,
		has_fix = sp.is_valid(expr_span),
		fix_edit = diag.Fix_Edit{span = sp.empty_at(expr_span.start), replacement = fix_text},
		fix_safety = .Suggestion,
	)
}

// Return true iff prefixing `raw_expr` with a unary operator (`await` / `void`) would alter
// operator precedence or produce invalid syntax without wrapping parentheses.
@(private = "file", require_results)
_needs_unary_parens :: proc "contextless" (raw_expr: ast.Expr) -> bool {
	if raw_expr == nil {
		return false
	}
	if _, is_paren := raw_expr.(^ast.Paren_Expr); is_paren {
		return false
	}
	#partial switch _ in raw_expr {
	case ^ast.Logical_Expr,
	     ^ast.Conditional_Expr,
	     ^ast.Binary_Expr,
	     ^ast.Private_In_Expr,
	     ^ast.Assignment_Expr,
	     ^ast.Sequence_Expr,
	     ^ast.Yield_Expr,
	     ^ast.Arrow_Function_Expr,
	     ^ast.Ts_As_Expr,
	     ^ast.Ts_Satisfies_Expr:
		return true
	}
	return false
}

// Return true iff `expr` syntactically awaits, discards (`void`), stores (assignment), or
// attaches a rejection handler (`.catch(fn)` / `.then(onFulfilled, onRejected)`).
@(private = "file", require_results)
_is_handled_promise_expr :: proc "contextless" (raw_expr: ast.Expr) -> bool {
	expr := ast.expr_without_parens(raw_expr)
	if expr == nil {
		return true
	}

	#partial switch e in expr {
	case ^ast.Unary_Expr:
		return e != nil && e.op == .Void

	case ^ast.Await_Expr:
		return true

	case ^ast.Assignment_Expr:
		// Stored in a variable/property (not discarded).
		return true

	case ^ast.Logical_Expr:
		if e == nil {
			return true
		}
		// `cond && void fetch()` / `cond && fetch().catch(fn)` is handled.
		return _is_handled_promise_expr(e.right)

	case ^ast.Conditional_Expr:
		if e == nil {
			return true
		}
		return _is_handled_promise_expr(e.consequent) && _is_handled_promise_expr(e.alternate)

	case ^ast.Chain_Expr:
		if e == nil {
			return false
		}
		if call, is_call := e.expression.(^ast.Call_Expr); is_call && call != nil {
			return _is_rejection_handled_call(call)
		}
		return false

	case ^ast.Call_Expr:
		if e != nil {
			return _is_rejection_handled_call(e)
		}
	}
	return false
}

@(private = "file", require_results)
_is_rejection_handled_call :: proc "contextless" (call: ^ast.Call_Expr) -> bool {
	callee := ast.expr_without_parens(call.callee)
	if chain, is_chain := callee.(^ast.Chain_Expr); is_chain && chain != nil {
		if sm, ok := chain.expression.(^ast.Static_Member_Expr); ok {
			callee = sm
		}
	}
	sm, is_sm := callee.(^ast.Static_Member_Expr)
	if !is_sm || sm == nil {
		return false
	}
	prop := sm.property.name
	if prop == "catch" {
		return len(call.arguments) >= 1 && !_is_nullish_arg(call.arguments[0])
	}
	if prop == "then" {
		return len(call.arguments) >= 2 && !_is_nullish_arg(call.arguments[1])
	}
	return false
}

@(private = "file", require_results)
_is_nullish_arg :: proc "contextless" (arg: ast.Argument) -> bool {
	e, ok := ast.argument_as_expr(arg)
	if !ok {
		return false
	}
	inner := ast.expr_without_parens(e)
	#partial switch n in inner {
	case ^ast.Null_Literal:
		return true
	case ^ast.Ident_Ref:
		return n != nil && n.name == "undefined"
	}
	return false
}

// =============================================================================
// Rule 2: ts/no-misused-promises (X15002)
// =============================================================================

// Part (a): Promise/thenable used directly as a truthiness condition.
// FP GUARD: Only flags when EVERY constituent is a thenable (`is_promise_like_all`), so
// `Promise<T> | undefined` in `if (maybePromise)` is NOT flagged.
@(private = "package")
_check_misused_promise_cond :: proc(ctx: ^_Lint_Ctx, cond: ast.Expr) {
	if cond == nil {
		return
	}
	tid := query_expr_type(ctx.chk, ctx.file_id, cond)
	ta := &ctx.chk.store
	if is_any_or_unknown_or_error(ta, tid) {
		return
	}
	if !is_promise_like_all(ta, ctx.chk, tid) {
		return
	}
	_emit_rule_diag(
		ctx,
		.Ts_No_Misused_Promises,
		ast.expr_span(cond),
		"boolean or non-Promise condition",
		"Promise (always truthy)",
		"await the Promise before using it in a conditional expression",
	)
}

// Part (b): Async / Promise-returning callback passed to a `(...) => void` parameter.
@(private = "package")
_check_misused_promise_call_args :: proc(ctx: ^_Lint_Ctx, call: ^ast.Call_Expr) {
	if call == nil || len(call.arguments) == 0 {
		return
	}

	// Quick pre-scan: skip resolving callee signatures if no argument is async or a function.
	has_candidate := false
	for arg in call.arguments {
		e, ok := ast.argument_as_expr(arg)
		if !ok {
			continue
		}
		if _arg_might_return_promise(ctx, e) {
			has_candidate = true
			break
		}
	}
	if !has_candidate {
		return
	}

	callee_t := query_expr_type(ctx.chk, ctx.file_id, call.callee)
	ta := &ctx.chk.store
	if is_any_or_unknown_or_error(ta, callee_t) {
		return
	}

	sigs, s_err := make([dynamic]ct.Sig_Id, 0, 4, ctx.work_alloc)
	if s_err != .None {
		return
	}
	defer delete(sigs)

	collect_callee_signatures(ctx.chk, callee_t, &sigs)
	if len(sigs) == 0 {
		return
	}

	arg_count := len(call.arguments)
	for arg, i in call.arguments {
		e, ok := ast.argument_as_expr(arg)
		if !ok {
			continue
		}
		if !_arg_returns_promise(ctx, e) {
			continue
		}

		// Check across all matching overloads: flag ONLY if EVERY matching overload expects a
		// strictly void-returning callback at position `i` (overload FP guard).
		matched_any := false
		all_expect_void := true
		for sid in sigs {
			sig := ct.store_signature(ta, sid)
			if sig == nil {
				continue
			}
			if arg_count < int(sig.min_arg_count) {
				continue
			}
			if !sig.has_rest && arg_count > len(sig.params) {
				continue
			}
			param_t, has_param := signature_param_type_at(ctx.chk, sig, i)
			if !has_param {
				continue
			}
			matched_any = true
			if !is_void_returning_callback_param(ta, ctx.chk, param_t) {
				all_expect_void = false
				break
			}
		}

		if matched_any && all_expect_void {
			_emit_rule_diag(
				ctx,
				.Ts_No_Misused_Promises,
				ast.expr_span(e),
				"void-returning callback",
				"Promise-returning callback",
				"avoid passing a Promise-returning function where a void return is expected; handle rejections inside the callback",
			)
		}
	}
}

@(private = "file", require_results)
_arg_might_return_promise :: proc(ctx: ^_Lint_Ctx, raw_expr: ast.Expr) -> bool {
	inner := ast.expr_without_parens(raw_expr)
	if inner == nil {
		return false
	}
	#partial switch e in inner {
	case ^ast.Arrow_Function_Expr:
		return e != nil
	case ^ast.Function_Node:
		return e != nil
	case ^ast.Ident_Ref, ^ast.Static_Member_Expr, ^ast.Call_Expr:
		t := query_expr_type(ctx.chk, ctx.file_id, raw_expr)
		return function_returns_thenable(&ctx.chk.store, ctx.chk, t)
	}
	return false
}

@(private = "file", require_results)
_arg_returns_promise :: proc(ctx: ^_Lint_Ctx, raw_expr: ast.Expr) -> bool {
	inner := ast.expr_without_parens(raw_expr)
	if inner == nil {
		return false
	}
	#partial switch e in inner {
	case ^ast.Arrow_Function_Expr:
		if e != nil && (.Async in e.flags) {
			return true
		}
	case ^ast.Function_Node:
		if e != nil && (.Async in e.flags) {
			return true
		}
	}
	t := query_expr_type(ctx.chk, ctx.file_id, raw_expr)
	return function_returns_thenable(&ctx.chk.store, ctx.chk, t)
}

// =============================================================================
// Rule 3: ts/await-thenable (X15003)
// =============================================================================

@(private = "package")
_check_await_thenable :: proc(ctx: ^_Lint_Ctx, wctx: ^ast.Walk_Ctx, aw: ^ast.Await_Expr) {
	if aw == nil || aw.argument == nil {
		return
	}
	arg_t := query_expr_type(ctx.chk, ctx.file_id, aw.argument)
	ta := &ctx.chk.store

	// CRITICAL FP GUARDS: never flag `any`, `unknown`, `error`, `never`, type parameters `T`,
	// opaque generic/conditional types, or unions containing any thenable (`Promise<T> | T`).
	if is_opaque_or_unresolved(ta, arg_t) {
		return
	}
	if arg_t == ct.TYPE_NEVER || arg_t == ct.TYPE_SILENT_NEVER {
		return
	}
	if contains_thenable(ta, ctx.chk, arg_t) {
		return
	}

	found_str := checker.type_string(ctx.chk, arg_t)
	arg_span := ast.expr_span(aw.argument)
	has_fix := sp.is_valid(aw.span) && sp.is_valid(arg_span) && aw.span.start < arg_span.start
	if has_fix && ctx.sf != nil && _has_comment_in_range(ctx.sf.text, aw.span.start, arg_span.start) {
		has_fix = false
	}

	// If removing `await` would expose `{...}` / `function` / `class` / `let[` at statement start
	// or `{...}` as an arrow body, wrap the inner expression in `(` ... `)` atomically.
	if has_fix && _prefix_deletion_needs_parens(wctx, aw, aw.argument) {
		if arg_span.start < aw.span.end {
			edits := [2]diag.Fix_Edit{
				{span = sp.from_bounds(aw.span.start, arg_span.start), replacement = "("},
				{span = sp.empty_at(aw.span.end), replacement = ")"},
			}
			_emit_rule_diag_multi(
				ctx,
				.Ts_Await_Thenable,
				aw.span,
				"Promise or Thenable",
				found_str,
				"remove redundant 'await' on non-Thenable value",
				edits[:],
				.Suggestion,
			)
		} else {
			_emit_rule_diag(
				ctx,
				.Ts_Await_Thenable,
				aw.span,
				"Promise or Thenable",
				found_str,
				"remove redundant 'await' on non-Thenable value",
			)
		}
		return
	}

	repl := _deletion_replacement(ctx.sf.text, aw.span.start, arg_span.start) if (has_fix && ctx.sf != nil) else ""
	fix_edit := diag.Fix_Edit{
		span        = sp.from_bounds(aw.span.start, arg_span.start),
		replacement = repl,
	}

	_emit_rule_diag(
		ctx,
		.Ts_Await_Thenable,
		aw.span,
		"Promise or Thenable",
		found_str,
		"remove redundant 'await' on non-Thenable value",
		has_fix = has_fix,
		fix_edit = fix_edit,
		fix_safety = .Suggestion,
	)
}

// =============================================================================
// Rule 7: ts/return-await (X15007)
// =============================================================================

@(private = "package")
_check_return_await :: proc(ctx: ^_Lint_Ctx, ret: ^ast.Return_Stmt) {
	if ret == nil || ret.argument == nil {
		return
	}
	if !_in_async_fn(ctx) {
		return
	}

	in_try := _try_depth(ctx) > 0
	inner := ast.expr_without_parens(ret.argument)
	if inner == nil {
		return
	}

	if aw, is_await := inner.(^ast.Await_Expr); is_await && aw != nil {
		// Inside try/catch/finally: `return await expr` is REQUIRED & VALID!
		if in_try {
			return
		}
		// Outside try: `return await expr` adds an unnecessary microtask tick.
		arg_span := ast.expr_span(aw.argument)
		has_fix := sp.is_valid(aw.span) && sp.is_valid(arg_span) && aw.span.start < arg_span.start
		if has_fix && ctx.sf != nil && _has_comment_in_range(ctx.sf.text, aw.span.start, arg_span.start) {
			has_fix = false
		}
		repl := _deletion_replacement(ctx.sf.text, aw.span.start, arg_span.start) if (has_fix && ctx.sf != nil) else ""
		fix_edit := diag.Fix_Edit{
			span        = sp.from_bounds(aw.span.start, arg_span.start),
			replacement = repl,
		}
		_emit_rule_diag(
			ctx,
			.Ts_Return_Await,
			aw.span,
			"return <expr> without redundant await",
			"redundant 'return await' outside try block",
			"remove redundant 'await' in async return statement outside try/catch",
			has_fix = has_fix,
			fix_edit = fix_edit,
			fix_safety = .Safe,
		)
		return
	}

	// Inside try/catch/finally: bare `return promiseExpr` skips the catch/finally handler!
	if !in_try {
		return
	}
	arg_t := query_expr_type(ctx.chk, ctx.file_id, ret.argument)
	ta := &ctx.chk.store
	if is_any_or_unknown_or_error(ta, arg_t) {
		return
	}
	if !contains_thenable(ta, ctx.chk, arg_t) {
		return
	}

	arg_span := ast.expr_span(ret.argument)
	need_lead_space :=
		ctx.sf != nil &&
		sp.is_valid(arg_span) &&
		arg_span.start > 0 &&
		int(arg_span.start) <= len(ctx.sf.text) &&
		_is_word_byte(ctx.sf.text[arg_span.start - 1])

	if _needs_unary_parens(ret.argument) {
		if sp.is_valid(arg_span) && arg_span.start < arg_span.end {
			open_repl := " await (" if need_lead_space else "await ("
			edits := [2]diag.Fix_Edit{
				{span = sp.empty_at(arg_span.start), replacement = open_repl},
				{span = sp.empty_at(arg_span.end), replacement = ")"},
			}
			_emit_rule_diag_multi(
				ctx,
				.Ts_Return_Await,
				ret.span,
				"return await <promise> inside try block",
				"bare return of Promise inside try block",
				"returning an unawaited Promise inside try skips catch/finally; add 'await '",
				edits[:],
				.Suggestion,
			)
		} else {
			_emit_rule_diag(
				ctx,
				.Ts_Return_Await,
				ret.span,
				"return await <promise> inside try block",
				"bare return of Promise inside try block",
				"returning an unawaited Promise inside try skips catch/finally; add 'await '",
			)
		}
		return
	}

	prefix_repl := " await " if need_lead_space else "await "
	_emit_rule_diag(
		ctx,
		.Ts_Return_Await,
		ret.span,
		"return await <promise> inside try block",
		"bare return of Promise inside try block",
		"returning an unawaited Promise inside try skips catch/finally; add 'await '",
		has_fix = sp.is_valid(arg_span),
		fix_edit = diag.Fix_Edit{span = sp.empty_at(arg_span.start), replacement = prefix_repl},
		fix_safety = .Suggestion,
	)
}
