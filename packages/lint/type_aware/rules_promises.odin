#+vet explicit-allocators
package lint_type_aware

import "core:strings"
import "mimir:ast"
import "mimir:diag"
import sp "mimir:span"
import "mimir:str"
import "mimir:syntax"
import binder "mimir_check:binder"
import checker "mimir_check:checker"
import program "mimir_check:program"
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

@(private = "package")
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
	if _is_handled_promise_expr(ctx, expr) {
		return
	}

	tid := query_expr_type(ctx.chk, ctx.file_id, raw_expr)
	ta := &ctx.chk.store
	if is_any_or_unknown_or_error(ta, tid) {
		return
	}
	if !contains_thenable(ta, ctx.chk, tid) {
		// Special case: `maybeFetch() && void 0` has overall type `null | undefined` (no thenable!),
		// yet the newly-created LHS Promise is silently discarded when truthy!
		if log_e, is_log := expr.(^ast.Logical_Expr); is_log && log_e != nil && log_e.op == .And {
			if !_is_pure_guard_expr(log_e.left) && !_is_handled_promise_expr(ctx, log_e.left) {
				_check_floating_expr(ctx, log_e.left)
			}
		}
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

// Return true iff `raw_expr` is a simple variable/property guard (e.g. `p && p.catch(err)`).
@(private = "file", require_results)
_is_pure_guard_expr :: proc "contextless" (raw_expr: ast.Expr) -> bool {
	inner := ast.expr_without_parens(raw_expr)
	#partial switch e in inner {
	case ^ast.Ident_Ref, ^ast.Static_Member_Expr, ^ast.Computed_Member_Expr, ^ast.Private_Field_Expr:
		return e != nil
	}
	return false
}

// Return true iff `expr` syntactically awaits, discards (`void`), stores (assignment), or
// attaches a rejection handler (`.catch(fn)` / `.then(onFulfilled, onRejected)`).
@(private = "file", require_results)
_is_handled_promise_expr :: proc(ctx: ^_Lint_Ctx, raw_expr: ast.Expr) -> bool {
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
		// Ensure a promise-like LHS is NOT silently returned/dropped unhandled:
		// - For `||` and `??`: short-circuit returns `e.left` directly (`maybeFetch() ?? void 0`,
		//   `maybeFetch() || fetchData().catch(...)` leave `maybeFetch()` unhandled!).
		// - For `&&`: a non-guard call LHS (`maybeFetch() && fetchData().catch(...)`) discards the
		//   LHS Promise when truthy, while `cond && fetchData().catch(...)` and `p && p.catch(...)`
		//   remain clean!
		if !_is_handled_promise_expr(ctx, e.left) {
			if e.op == .Or || e.op == .Coalesce || !_is_pure_guard_expr(e.left) {
				left_t := query_expr_type(ctx.chk, ctx.file_id, e.left)
				if !is_any_or_unknown_or_error(&ctx.chk.store, left_t) && contains_thenable(&ctx.chk.store, ctx.chk, left_t) {
					return false
				}
			}
		}
		return _is_handled_promise_expr(ctx, e.right)

	case ^ast.Conditional_Expr:
		if e == nil {
			return true
		}
		return _is_handled_promise_expr(ctx, e.consequent) && _is_handled_promise_expr(ctx, e.alternate)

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
_is_rejection_handled_call :: proc "contextless" (call: ^ast.Call_Expr, depth: int = 0) -> bool {
	if call == nil || depth >= 32 {
		return false
	}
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
	if prop == "finally" {
		// `.finally(...)` preserves rejection handling from its receiver chain
		// (e.g. `p.then(ok).catch(err).finally(cleanup)`).
		obj := ast.expr_without_parens(sm.object)
		if chain, is_chain := obj.(^ast.Chain_Expr); is_chain && chain != nil {
			if inner_call, ok := chain.expression.(^ast.Call_Expr); ok {
				return _is_rejection_handled_call(inner_call, depth + 1)
			}
			return false
		}
		if inner_call, ok := obj.(^ast.Call_Expr); ok {
			return _is_rejection_handled_call(inner_call, depth + 1)
		}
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
_check_misused_promise_cond :: proc(ctx: ^_Lint_Ctx, cond: ast.Expr, depth: int = 0) {
	if cond == nil || depth >= 16 {
		return
	}
	inner := ast.expr_without_parens(cond)
	if inner == nil {
		return
	}
	// In conditional (truthiness) positions, `a && b` and `a || b` also evaluate `b` for truthiness
	// (e.g. `if (cond && fetchData())`, `if (cond || fetchData())`). `a` is already checked by the
	// `Logical_Expr` visitor, while `b` is only checked when inside a conditional position.
	if log_e, is_log := inner.(^ast.Logical_Expr); is_log && log_e != nil {
		if log_e.op == .And || log_e.op == .Or {
			_check_misused_promise_cond(ctx, log_e.right, depth + 1)
			return
		}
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

// Part (b): Async / Promise-returning callback (or object literal containing void-expected
// callbacks) passed to a `(...) => void` parameter.
@(private = "package")
_check_misused_promise_call_args :: proc(ctx: ^_Lint_Ctx, call: ^ast.Call_Expr) {
	if call == nil || len(call.arguments) == 0 {
		return
	}

	// Quick pre-scan: skip resolving callee signatures if no argument is a candidate.
	has_candidate := false
	for arg in call.arguments {
		e, ok := ast.argument_as_expr(arg)
		if !ok {
			continue
		}
		if _arg_might_return_promise(ctx, e) || _expr_might_contain_promise_callback_obj(ctx, e) {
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

		// Object literal argument (`register({ onDone: async () => {}, async onSave() {} })`):
		// check properties against EVERY matching overload's parameter type at index `i`.
		if obj, is_obj := ast.expr_without_parens(e).(^ast.Object_Expr); is_obj && obj != nil {
			if _object_might_contain_promise_callback(ctx, obj) {
				_check_misused_promise_object_against_call_sigs(ctx, obj, sigs[:], arg_count, i, 0)
			}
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
_arg_might_return_promise :: proc(ctx: ^_Lint_Ctx, raw_expr: ast.Expr, depth: int = 0) -> bool {
	if depth >= 8 {
		return false
	}
	inner := ast.expr_without_parens(raw_expr)
	if inner == nil {
		return false
	}
	#partial switch e in inner {
	case ^ast.Arrow_Function_Expr:
		return e != nil
	case ^ast.Function_Node:
		return e != nil
	case ^ast.Conditional_Expr:
		return e != nil && (_arg_might_return_promise(ctx, e.consequent, depth + 1) || _arg_might_return_promise(ctx, e.alternate, depth + 1))
	case ^ast.Logical_Expr:
		return e != nil && (_arg_might_return_promise(ctx, e.left, depth + 1) || _arg_might_return_promise(ctx, e.right, depth + 1))
	case ^ast.Ident_Ref, ^ast.Static_Member_Expr, ^ast.Computed_Member_Expr, ^ast.Private_Field_Expr, ^ast.Call_Expr, ^ast.Chain_Expr:
		t := query_expr_type(ctx.chk, ctx.file_id, raw_expr)
		return function_returns_thenable(&ctx.chk.store, ctx.chk, t)
	}
	return false
}

@(private = "file", require_results)
_arg_returns_promise :: proc(ctx: ^_Lint_Ctx, raw_expr: ast.Expr, depth: int = 0) -> bool {
	if depth >= 8 {
		return false
	}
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
	case ^ast.Conditional_Expr:
		if e != nil {
			return _arg_returns_promise(ctx, e.consequent, depth + 1) || _arg_returns_promise(ctx, e.alternate, depth + 1)
		}
	case ^ast.Logical_Expr:
		if e != nil {
			if e.op == .And {
				return _arg_returns_promise(ctx, e.right, depth + 1)
			}
			return _arg_returns_promise(ctx, e.left, depth + 1) || _arg_returns_promise(ctx, e.right, depth + 1)
		}
	}
	t := query_expr_type(ctx.chk, ctx.file_id, raw_expr)
	return function_returns_thenable(&ctx.chk.store, ctx.chk, t)
}

@(private = "file", require_results)
_fn_node_returns_promise :: proc(ctx: ^_Lint_Ctx, fn: ^ast.Function_Node) -> bool {
	if fn == nil {
		return false
	}
	if .Async in fn.flags {
		return true
	}
	ta := &ctx.chk.store
	if fn.return_type != nil {
		ret_t := query_type_node(ctx.chk, ctx.file_id, fn.return_type)
		if !is_any_or_unknown_or_error(ta, ret_t) && contains_thenable(ta, ctx.chk, ret_t) {
			return true
		}
	}
	fn_t := query_expr_type(ctx.chk, ctx.file_id, fn)
	return function_returns_thenable(ta, ctx.chk, fn_t)
}

@(private = "file", require_results)
_prop_key_name_str :: proc "contextless" (key: ast.Property_Key, computed: bool) -> string {
	if computed || key == nil {
		return ""
	}
	#partial switch k in key {
	case ^ast.Ident_Name:
		if k != nil {
			return k.name
		}
	case ^ast.String_Literal:
		if k != nil && (.Has_Lone_Surrogate not_in k.flags) {
			if s, ok := str.js_str_as_utf8(k.value); ok {
				return s
			}
		}
	}
	return ""
}

@(private = "file", require_results)
_expr_might_contain_promise_callback_obj :: proc(ctx: ^_Lint_Ctx, raw_expr: ast.Expr, depth: int = 0) -> bool {
	if depth >= 4 {
		return false
	}
	obj, is_obj := ast.expr_without_parens(raw_expr).(^ast.Object_Expr)
	if !is_obj || obj == nil {
		return false
	}
	return _object_might_contain_promise_callback(ctx, obj, depth + 1)
}

@(private = "file", require_results)
_object_might_contain_promise_callback :: proc(ctx: ^_Lint_Ctx, obj: ^ast.Object_Expr, depth: int = 0) -> bool {
	if obj == nil || depth >= 4 {
		return false
	}
	for pk in obj.properties {
		switch p in pk {
		case ^ast.Object_Property:
			if p != nil && p.value != nil {
				if _arg_might_return_promise(ctx, p.value) || _expr_might_contain_promise_callback_obj(ctx, p.value, depth + 1) {
					return true
				}
			}
		case ^ast.Object_Method_Property:
			if p != nil && p.kind == .Init && p.value != nil {
				return true
			}
		case ^ast.Spread_Element:
		}
	}
	return false
}

// Look up the expected property type for `prop_name` on `target_t`, conservatively respecting
// union object types (returns `TYPE_NONE` if any union member has a conflicting non-void handler
// or opaque index signature).
@(private = "file", require_results)
_lookup_void_callback_prop_type :: proc(
	c: ^checker.Checker,
	target_t: ct.Type_Id,
	prop_name: string,
	depth: int = 0,
) -> (ct.Type_Id, bool) {
	if c == nil || len(prop_name) == 0 || depth >= 6 {
		return ct.TYPE_NONE, false
	}
	ta := &c.store
	cur := unwrap_query_type(c, target_t)
	if is_any_or_unknown_or_error(ta, cur) {
		return ct.TYPE_NONE, false
	}
	h := ct.store_header(ta, cur)
	if h == nil {
		return ct.TYPE_NONE, false
	}
	if h.kind == .Union {
		u := ct.store_union(ta, cur)
		if u == nil || len(u.types) == 0 {
			return ct.TYPE_NONE, false
		}
		found_t := ct.TYPE_NONE
		found_any := false
		for m in u.types {
			if is_nullish(ta, m) {
				continue
			}
			if is_any_or_unknown_or_error(ta, m) {
				return ct.TYPE_NONE, false
			}
			mt := _lookup_jsx_prop_type(c, m, prop_name)
			if mt == ct.TYPE_NONE {
				continue
			}
			if !is_void_returning_callback_param(ta, c, mt) {
				return ct.TYPE_NONE, false
			}
			found_t = mt
			found_any = true
		}
		return found_t, found_any
	}
	pt := _lookup_jsx_prop_type(c, cur, prop_name)
	if pt == ct.TYPE_NONE {
		return ct.TYPE_NONE, false
	}
	return pt, true
}

@(private = "file")
_check_misused_promise_against_target :: proc(
	ctx: ^_Lint_Ctx,
	expr: ast.Expr,
	target_t: ct.Type_Id,
	depth: int = 0,
) {
	if expr == nil || depth >= 6 {
		return
	}
	ta := &ctx.chk.store
	if is_any_or_unknown_or_error(ta, target_t) {
		return
	}
	inner := ast.expr_without_parens(expr)
	if inner == nil {
		return
	}
	if obj, is_obj := inner.(^ast.Object_Expr); is_obj && obj != nil {
		for pk in obj.properties {
			switch p in pk {
			case ^ast.Object_Property:
				if p == nil || p.value == nil {
					continue
				}
				prop_name := p.ident_key.name if p.key == nil else _prop_key_name_str(p.key, .Computed in p.flags)
				if len(prop_name) == 0 {
					continue
				}
				if prop_t, ok := _lookup_void_callback_prop_type(ctx.chk, target_t, prop_name); ok {
					_check_misused_promise_against_target(ctx, p.value, prop_t, depth + 1)
				}
			case ^ast.Object_Method_Property:
				if p == nil || p.kind != .Init || p.value == nil {
					continue
				}
				prop_name := _prop_key_name_str(p.key, .Computed in p.flags)
				if len(prop_name) == 0 {
					continue
				}
				if !_fn_node_returns_promise(ctx, p.value) {
					continue
				}
				if prop_t, ok := _lookup_void_callback_prop_type(ctx.chk, target_t, prop_name); ok {
					if is_void_returning_callback_param(ta, ctx.chk, prop_t) {
						_emit_rule_diag(
							ctx,
							.Ts_No_Misused_Promises,
							p.span,
							"void-returning method",
							"Promise-returning method",
							"avoid using a Promise-returning method where a void return is expected; handle rejections inside the method",
						)
					}
				}
			case ^ast.Spread_Element:
			}
		}
		return
	}

	if !_arg_might_return_promise(ctx, expr) {
		return
	}
	if !_arg_returns_promise(ctx, expr) {
		return
	}
	if is_void_returning_callback_param(ta, ctx.chk, target_t) {
		_emit_rule_diag(
			ctx,
			.Ts_No_Misused_Promises,
			ast.expr_span(expr),
			"void-returning function",
			"Promise-returning function",
			"avoid assigning a Promise-returning function where a void return is expected; handle rejections inside the function",
		)
	}
}

@(private = "file")
_check_misused_promise_object_against_call_sigs :: proc(
	ctx: ^_Lint_Ctx,
	obj: ^ast.Object_Expr,
	sigs: []ct.Sig_Id,
	arg_count: int,
	arg_idx: int,
	depth: int,
) {
	if obj == nil || depth >= 4 {
		return
	}
	ta := &ctx.chk.store
	for pk in obj.properties {
		switch p in pk {
		case ^ast.Object_Property:
			if p == nil || p.value == nil {
				continue
			}
			prop_name := p.ident_key.name if p.key == nil else _prop_key_name_str(p.key, .Computed in p.flags)
			if len(prop_name) == 0 {
				continue
			}
			if !_arg_might_return_promise(ctx, p.value) || !_arg_returns_promise(ctx, p.value) {
				continue
			}
			matched_any := false
			all_expect_void := true
			for sid in sigs {
				sig := ct.store_signature(ta, sid)
				if sig == nil || arg_count < int(sig.min_arg_count) || (!sig.has_rest && arg_count > len(sig.params)) {
					continue
				}
				param_t, has_param := signature_param_type_at(ctx.chk, sig, arg_idx)
				if !has_param {
					continue
				}
				matched_any = true
				prop_t, has_prop := _lookup_void_callback_prop_type(ctx.chk, param_t, prop_name)
				if !has_prop || !is_void_returning_callback_param(ta, ctx.chk, prop_t) {
					all_expect_void = false
					break
				}
			}
			if matched_any && all_expect_void {
				_emit_rule_diag(
					ctx,
					.Ts_No_Misused_Promises,
					ast.expr_span(p.value),
					"void-returning callback",
					"Promise-returning callback",
					"avoid passing a Promise-returning function where a void return is expected; handle rejections inside the callback",
				)
			}

		case ^ast.Object_Method_Property:
			if p == nil || p.kind != .Init || p.value == nil {
				continue
			}
			prop_name := _prop_key_name_str(p.key, .Computed in p.flags)
			if len(prop_name) == 0 || !_fn_node_returns_promise(ctx, p.value) {
				continue
			}
			matched_any := false
			all_expect_void := true
			for sid in sigs {
				sig := ct.store_signature(ta, sid)
				if sig == nil || arg_count < int(sig.min_arg_count) || (!sig.has_rest && arg_count > len(sig.params)) {
					continue
				}
				param_t, has_param := signature_param_type_at(ctx.chk, sig, arg_idx)
				if !has_param {
					continue
				}
				matched_any = true
				prop_t, has_prop := _lookup_void_callback_prop_type(ctx.chk, param_t, prop_name)
				if !has_prop || !is_void_returning_callback_param(ta, ctx.chk, prop_t) {
					all_expect_void = false
					break
				}
			}
			if matched_any && all_expect_void {
				_emit_rule_diag(
					ctx,
					.Ts_No_Misused_Promises,
					p.span,
					"void-returning callback",
					"Promise-returning callback",
					"avoid passing a Promise-returning method where a void return is expected; handle rejections inside the method",
				)
			}

		case ^ast.Spread_Element:
		}
	}
}

// Part (c): Promise-returning function or callback-object assigned in variable declaration
// (`const h: () => void = async () => {}`, `const cbs: VoidCbs = { async onDone() {} }`).
@(private = "package")
_check_misused_promise_var_decl :: proc(ctx: ^_Lint_Ctx, decl: ^ast.Variable_Declaration) {
	if decl == nil || decl.declare {
		return
	}
	for &vd in decl.declarations {
		if vd.type_annotation == nil || vd.init == nil {
			continue
		}
		if !_arg_might_return_promise(ctx, vd.init) && !_expr_might_contain_promise_callback_obj(ctx, vd.init) {
			continue
		}
		target_t := query_type_node(ctx.chk, ctx.file_id, vd.type_annotation)
		_check_misused_promise_against_target(ctx, vd.init, target_t)
	}
}

// Part (d): Promise-returning function or callback-object assigned via `=`
// (`handler = async () => {}`, `obj.onClick = async () => {}`, `cbs = { onDone: async () => {} }`).
@(private = "package")
_check_misused_promise_assign :: proc(ctx: ^_Lint_Ctx, assign: ^ast.Assignment_Expr) {
	if assign == nil || assign.op != .Assign || assign.right == nil {
		return
	}
	if !_arg_might_return_promise(ctx, assign.right) && !_expr_might_contain_promise_callback_obj(ctx, assign.right) {
		return
	}
	target_t := _resolve_assign_target_declared_type(ctx, assign.left)
	_check_misused_promise_against_target(ctx, assign.right, target_t)
}

// Part (e): Class property initializer (`class C { onClick: () => void = async () => {}; }`).
@(private = "package")
_check_misused_promise_prop_def :: proc(ctx: ^_Lint_Ctx, prop: ^ast.Property_Definition) {
	if prop == nil || prop.type_annotation == nil || prop.value == nil {
		return
	}
	if !_arg_might_return_promise(ctx, prop.value) && !_expr_might_contain_promise_callback_obj(ctx, prop.value) {
		return
	}
	target_t := query_type_node(ctx.chk, ctx.file_id, prop.type_annotation)
	_check_misused_promise_against_target(ctx, prop.value, target_t)
}

// Part (g): `Return_Stmt` returning a Promise-returning function (or callback object) where
// enclosing function declares a `() => void` (or `VoidCbs`) return type.
@(private = "package")
_check_misused_promise_return :: proc(ctx: ^_Lint_Ctx, ret: ^ast.Return_Stmt) {
	if ret == nil || ret.argument == nil {
		return
	}
	top, has_top := _fn_top(ctx)
	if !has_top || top.return_type_node == nil {
		return
	}
	if !_arg_might_return_promise(ctx, ret.argument) && !_expr_might_contain_promise_callback_obj(ctx, ret.argument) {
		return
	}
	target_t := query_type_node(ctx.chk, ctx.file_id, top.return_type_node)
	ta := &ctx.chk.store
	if is_any_or_unknown_or_error(ta, target_t) {
		return
	}
	// If the enclosing function is `async`, its return annotation is `Promise<Inner>`.
	if top.is_async {
		cur := unwrap_query_type(ctx.chk, target_t)
		if h := ct.store_header(ta, cur); h != nil && h.kind == .Object && (.Reference in h.object_flags) {
			if obj := ct.store_object(ta, cur); obj != nil && _is_promise_symbol(ctx.chk, h.symbol) {
				if targs := ct.object_type_args(ta, obj); len(targs) == 1 {
					target_t = targs[0]
				}
			}
		}
	}
	_check_misused_promise_against_target(ctx, ret.argument, target_t)
}

// Part (h): `expr satisfies VoidCbs` / `(async () => {}) satisfies () => void`.
@(private = "package")
_check_misused_promise_satisfies :: proc(ctx: ^_Lint_Ctx, sat: ^ast.Ts_Satisfies_Expr) {
	if sat == nil || sat.expression == nil || sat.type_annotation == nil {
		return
	}
	if !_arg_might_return_promise(ctx, sat.expression) && !_expr_might_contain_promise_callback_obj(ctx, sat.expression) {
		return
	}
	target_t := query_type_node(ctx.chk, ctx.file_id, sat.type_annotation)
	_check_misused_promise_against_target(ctx, sat.expression, target_t)
}

// Part (i): `class D implements VoidCbs { async onDone() {} }` where interface expects `() => void`.
@(private = "package")
_check_misused_promise_class_implements :: proc(ctx: ^_Lint_Ctx, cls: ^ast.Class_Node) {
	if cls == nil || cls.body == nil || len(cls.implements) == 0 || len(cls.body.body) == 0 {
		return
	}
	// Quick pre-scan: skip resolving `implements` types if class has no candidate methods/props.
	has_candidate := false
	for elem in cls.body.body {
		#partial switch m in elem {
		case ^ast.Method_Definition:
			if m != nil && m.kind == .Method && (.Static not_in m.flags) && m.value != nil && m.value.body != nil {
				if _fn_node_returns_promise(ctx, m.value) {
					has_candidate = true
					break
				}
			}
		case ^ast.Property_Definition:
			if m != nil && (.Static not_in m.flags) && m.type_annotation == nil && m.value != nil {
				if _arg_might_return_promise(ctx, m.value) || _expr_might_contain_promise_callback_obj(ctx, m.value) {
					has_candidate = true
					break
				}
			}
		}
		if has_candidate {
			break
		}
	}
	if !has_candidate {
		return
	}

	ta := &ctx.chk.store
	impl_types, it_err := make([dynamic]ct.Type_Id, 0, len(cls.implements), ctx.work_alloc)
	if it_err != .None {
		return
	}
	defer delete(impl_types)

	for impl in cls.implements {
		if impl == nil {
			continue
		}
		tref := ast.Ts_Type_Reference{
			span           = impl.span,
			id             = impl.id,
			type_arguments = impl.type_arguments,
		}
		#partial switch tn in impl.expression {
		case ^ast.Ident_Ref:
			if tn != nil {
				tref.ident = tn^
			}
		case ^ast.Ts_Qualified_Name:
			tref.qualified = tn
		}
		impl_t := query_type_node(ctx.chk, ctx.file_id, &tref)
		if !is_any_or_unknown_or_error(ta, impl_t) {
			_, _ = append(&impl_types, impl_t)
		}
	}
	if len(impl_types) == 0 {
		return
	}

	for elem in cls.body.body {
		#partial switch m in elem {
		case ^ast.Method_Definition:
			if m == nil || m.kind != .Method || (.Static in m.flags) || m.value == nil || m.value.body == nil {
				continue
			}
			method_name := _prop_key_name_str(m.key, .Computed in m.flags)
			if len(method_name) == 0 || !_fn_node_returns_promise(ctx, m.value) {
				continue
			}
			for impl_t in impl_types {
				if prop_t, ok := _lookup_void_callback_prop_type(ctx.chk, impl_t, method_name); ok {
					if is_void_returning_callback_param(ta, ctx.chk, prop_t) {
						_emit_rule_diag(
							ctx,
							.Ts_No_Misused_Promises,
							m.span,
							"void-returning method",
							"Promise-returning method",
							"avoid implementing a void-returning interface method with a Promise-returning method; handle rejections inside the method",
						)
						break
					}
				}
			}

		case ^ast.Property_Definition:
			if m == nil || (.Static in m.flags) || m.type_annotation != nil || m.value == nil {
				continue
			}
			prop_name := _prop_key_name_str(m.key, .Computed in m.flags)
			if len(prop_name) == 0 {
				continue
			}
			if !_arg_might_return_promise(ctx, m.value) && !_expr_might_contain_promise_callback_obj(ctx, m.value) {
				continue
			}
			for impl_t in impl_types {
				if prop_t, ok := _lookup_void_callback_prop_type(ctx.chk, impl_t, prop_name); ok {
					_check_misused_promise_against_target(ctx, m.value, prop_t)
					break
				}
			}
		}
	}
}

// Part (j): `{ ...promise }` spread of a Promise/thenable inside an object literal.
@(private = "package")
_check_misused_promise_object_spreads :: proc(ctx: ^_Lint_Ctx, obj: ^ast.Object_Expr) {
	if obj == nil || len(obj.properties) == 0 {
		return
	}
	ta := &ctx.chk.store
	for pk in obj.properties {
		sp_el, is_spread := pk.(^ast.Spread_Element)
		if !is_spread || sp_el == nil || sp_el.argument == nil {
			continue
		}
		arg_t := query_expr_type(ctx.chk, ctx.file_id, sp_el.argument)
		if is_any_or_unknown_or_error(ta, arg_t) {
			continue
		}
		if contains_thenable(ta, ctx.chk, arg_t) {
			_emit_rule_diag(
				ctx,
				.Ts_No_Misused_Promises,
				sp_el.span,
				"non-Promise object",
				"Promise spread into object literal",
				"await the Promise before spreading it into an object literal",
			)
		}
	}
}

// Part (f): Promise-returning function passed to a void-returning JSX attribute prop
// (e.g. `<button onClick={async () => { await save(); }}>`).
@(private = "package")
_check_misused_promise_jsx_element :: proc(ctx: ^_Lint_Ctx, elem: ^ast.Jsx_Element) {
	if elem == nil || len(elem.opening_element.attributes) == 0 {
		return
	}

	// Quick pre-scan: skip resolving JSX props if no expression attribute might return a Promise.
	has_candidate := false
	for &attr in elem.opening_element.attributes {
		if attr.kind != .Expr || attr.is_namespaced || attr.value.expr == nil {
			continue
		}
		if _arg_might_return_promise(ctx, attr.value.expr) {
			has_candidate = true
			break
		}
	}
	if !has_candidate {
		return
	}

	ta := &ctx.chk.store
	props_t := _resolve_jsx_element_props_type(ctx, elem)
	if is_any_or_unknown_or_error(ta, props_t) {
		return
	}

	for &attr in elem.opening_element.attributes {
		if attr.kind != .Expr || attr.is_namespaced || attr.value.expr == nil {
			continue
		}
		prop_name := attr.name.ident
		if len(prop_name) == 0 {
			continue
		}
		if !_arg_returns_promise(ctx, attr.value.expr) {
			continue
		}
		prop_t := _lookup_jsx_prop_type(ctx.chk, props_t, prop_name)
		if is_void_returning_callback_param(ta, ctx.chk, prop_t) {
			_emit_rule_diag(
				ctx,
				.Ts_No_Misused_Promises,
				ast.expr_span(attr.value.expr),
				"void-returning callback",
				"Promise-returning callback",
				"avoid passing a Promise-returning function to a JSX prop expecting void; handle rejections inside the handler",
			)
		}
	}
}

@(private = "file", require_results)
_resolve_assign_target_declared_type :: proc(ctx: ^_Lint_Ctx, target: ast.Assign_Target) -> ct.Type_Id {
	#partial switch t in target {
	case ^ast.Ident_Ref:
		if t == nil {
			return ct.TYPE_NONE
		}
		if canon := _resolve_ident_canon_sym(ctx, t); canon != binder.SYMBOL_ID_NONE {
			return checker.get_type_of_symbol(ctx.chk, canon)
		}
		return query_expr_type(ctx.chk, ctx.file_id, t)
	case ^ast.Static_Member_Expr:
		if t == nil {
			return ct.TYPE_NONE
		}
		obj_t := query_expr_type(ctx.chk, ctx.file_id, t.object)
		if atom, ok := _lookup_atom(ctx.chk, t.property.name); ok {
			if prop, found := checker.get_property_of_type(ctx.chk, obj_t, atom); found && prop.type_id != ct.TYPE_NONE {
				return prop.type_id
			}
		}
		return query_expr_type(ctx.chk, ctx.file_id, t)
	case ^ast.Computed_Member_Expr:
		if t != nil {
			return query_expr_type(ctx.chk, ctx.file_id, t)
		}
	case ^ast.Private_Field_Expr:
		if t != nil {
			return query_expr_type(ctx.chk, ctx.file_id, t)
		}
	}
	return ct.TYPE_NONE
}

@(private = "file", require_results)
_lookup_jsx_prop_type :: proc(c: ^checker.Checker, props_t: ct.Type_Id, prop_name: string) -> ct.Type_Id {
	if c == nil || len(prop_name) == 0 {
		return ct.TYPE_NONE
	}
	if atom, ok := _lookup_atom(c, prop_name); ok {
		if prop, found := checker.get_property_of_type(c, props_t, atom); found && prop.type_id != ct.TYPE_NONE {
			return prop.type_id
		}
	}
	if idx_t, ok := checker.get_index_value_of_type(c, props_t, ct.TYPE_STRING); ok {
		return idx_t
	}
	return ct.TYPE_NONE
}

@(private = "file", require_results)
_is_intrinsic_jsx_tag :: proc "contextless" (name: ast.Jsx_Element_Name) -> (tag_name: string, is_intrinsic: bool) {
	switch n in name {
	case ast.Jsx_Identifier:
		if len(n.name) > 0 && n.name[0] >= 'a' && n.name[0] <= 'z' {
			return n.name, true
		}
	case ^ast.Ident_Ref:
		if n != nil && len(n.name) > 0 && n.name[0] >= 'a' && n.name[0] <= 'z' {
			return n.name, true
		}
	case ^ast.Jsx_Namespaced_Name:
		if n != nil {
			return n.name.name, true
		}
	case ^ast.Jsx_Member_Expression, ^ast.This_Expr:
		return "", false
	}
	return "", false
}

@(private = "file", require_results)
_resolve_jsx_element_props_type :: proc(ctx: ^_Lint_Ctx, elem: ^ast.Jsx_Element) -> ct.Type_Id {
	c := ctx.chk
	ta := &c.store
	open := &elem.opening_element

	if tag_name, is_intr := _is_intrinsic_jsx_tag(open.name); is_intr {
		ns_sym := _resolve_lint_jsx_namespace(ctx, elem.id)
		if ns_sym == binder.SYMBOL_ID_NONE {
			return ct.TYPE_NONE
		}
		intr_sym := _lookup_lint_jsx_export(c, ns_sym, "IntrinsicElements", binder.SYMBOL_TYPE_MASK | {.Alias})
		if intr_sym == binder.SYMBOL_ID_NONE {
			return ct.TYPE_NONE
		}
		intr_t := checker.get_declared_type_of_symbol(c, intr_sym)
		if is_any_or_unknown_or_error(ta, intr_t) {
			return ct.TYPE_NONE
		}
		return _lookup_jsx_prop_type(c, intr_t, tag_name)
	}

	// Value component (`<MyButton onClick={...} />`, `<UI.Button onClick={...} />`).
	tag_t := _resolve_jsx_component_tag_type(ctx, open.name)
	if is_any_or_unknown_or_error(ta, tag_t) {
		return ct.TYPE_NONE
	}
	apparent := checker.get_apparent_type(c, tag_t)
	if is_any_or_unknown_or_error(ta, apparent) {
		return ct.TYPE_NONE
	}
	sigs, s_err := make([dynamic]ct.Sig_Id, 0, 4, ctx.work_alloc)
	if s_err != .None {
		return ct.TYPE_NONE
	}
	defer delete(sigs)

	collect_callee_signatures(c, apparent, &sigs)
	if len(sigs) == 1 {
		if sig := ct.store_signature(ta, sigs[0]); sig != nil && len(sig.params) >= 1 {
			return sig.params[0].type_id
		}
	}
	if len(sigs) == 0 {
		// Class component (`class Btn extends Component<Props> {}` / `class Btn { constructor(props: Props) {} }`):
		// inspect construct signatures (prefer instance `.props` property, falling back to ctor param 0).
		collect_construct_signatures(c, apparent, &sigs)
		if len(sigs) == 1 {
			if sig := ct.store_signature(ta, sigs[0]); sig != nil {
				if !is_any_or_unknown_or_error(ta, sig.return_type) {
					if props_atom, ok := _lookup_atom(c, "props"); ok {
						if prop, found := checker.get_property_of_type(c, sig.return_type, props_atom); found && prop.type_id != ct.TYPE_NONE {
							if !is_any_or_unknown_or_error(ta, prop.type_id) {
								return prop.type_id
							}
						}
					}
				}
				if len(sig.params) >= 1 {
					return sig.params[0].type_id
				}
			}
		}
	}
	return ct.TYPE_NONE
}

@(private = "file", require_results)
_resolve_jsx_component_tag_type :: proc(ctx: ^_Lint_Ctx, name: ast.Jsx_Element_Name) -> ct.Type_Id {
	#partial switch n in name {
	case ^ast.Ident_Ref:
		return query_expr_type(ctx.chk, ctx.file_id, n)
	case ^ast.This_Expr:
		return query_expr_type(ctx.chk, ctx.file_id, n)
	case ^ast.Jsx_Member_Expression:
		return _resolve_jsx_member_type(ctx, n)
	}
	return ct.TYPE_NONE
}

@(private = "file", require_results)
_resolve_jsx_member_type :: proc(ctx: ^_Lint_Ctx, mem: ^ast.Jsx_Member_Expression, depth: int = 0) -> ct.Type_Id {
	if mem == nil || depth >= 16 {
		return ct.TYPE_NONE
	}
	obj_t := ct.TYPE_NONE
	switch obj in mem.object {
	case ^ast.Ident_Ref:
		obj_t = query_expr_type(ctx.chk, ctx.file_id, obj)
	case ^ast.This_Expr:
		obj_t = query_expr_type(ctx.chk, ctx.file_id, obj)
	case ^ast.Jsx_Member_Expression:
		obj_t = _resolve_jsx_member_type(ctx, obj, depth + 1)
	}
	if is_any_or_unknown_or_error(&ctx.chk.store, obj_t) {
		return ct.TYPE_NONE
	}
	return _lookup_jsx_prop_type(ctx.chk, obj_t, mem.property.name)
}

@(private = "file", require_results)
_resolve_lint_jsx_namespace :: proc(ctx: ^_Lint_Ctx, node_id: syntax.Node_Id) -> binder.Symbol_Id {
	c := ctx.chk
	if c == nil || c.pb == nil {
		return binder.SYMBOL_ID_NONE
	}
	idx := int(ctx.file_id)
	meta: ^program.Program_File_Meta = nil
	if c.prog != nil && idx >= 0 && idx < len(c.prog.files) {
		meta = &c.prog.files[idx]
	}

	// 1. Implicit automatic `jsx-runtime` / `jsx-dev-runtime` module's exported `JSX` namespace.
	if meta != nil {
		if meta.jsx_runtime_file_id != binder.FILE_ID_NONE {
			if jsx_atom, has_jsx := str.interner_lookup(&c.pb.interner, "JSX"); has_jsx {
				if exp_sym, amb := binder.resolve_module_export(c.pb, meta.jsx_runtime_file_id, jsx_atom, emit_diag = false); !amb && exp_sym != binder.SYMBOL_ID_NONE {
					canon := binder.get_canonical_symbol(c.pb, exp_sym)
					if ms := binder.get_symbol(c.pb, canon); ms != nil && (ms.flags & (binder.SYMBOL_NAMESPACE_MASK | {.Alias})) != {} {
						return canon
					}
				}
			}
		}
		if len(meta.jsx_runtime_spec) > 0 {
			amb_mod := binder.get_ambient_module(c.pb, meta.jsx_runtime_spec)
			if amb_mod == binder.SYMBOL_ID_NONE && c.prog != nil {
				if _, matched_sym, ok := program.program_match_ambient_module(c.prog, meta.jsx_runtime_spec); ok {
					amb_mod = matched_sym
				}
			}
			if amb_mod != binder.SYMBOL_ID_NONE {
				if jsx_ns := _lookup_lint_jsx_export(c, amb_mod, "JSX", binder.SYMBOL_NAMESPACE_MASK | {.Alias}); jsx_ns != binder.SYMBOL_ID_NONE {
					return jsx_ns
				}
			}
		}
	}

	// 2. Factory root namespace (e.g. `React.JSX`).
	factory_root := "React"
	if meta != nil && len(meta.jsx_pragmas.jsx_factory) > 0 {
		factory_root = meta.jsx_pragmas.jsx_factory
	} else if len(c.opts.jsx_factory) > 0 {
		factory_root = c.opts.jsx_factory
	}
	if dot := strings.index_byte(factory_root, '.'); dot > 0 {
		factory_root = factory_root[:dot]
	}
	if root_atom, ok := str.interner_lookup(&c.pb.interner, factory_root); ok {
		root_sym := binder.resolve_name(
			c.pb,
			ctx.file_id,
			node_id,
			root_atom,
			binder.SYMBOL_NAMESPACE_MASK | binder.SYMBOL_VALUE_MASK | {.Alias},
		)
		if root_sym != binder.SYMBOL_ID_NONE {
			if jsx_ns := _lookup_lint_jsx_export(c, root_sym, "JSX", binder.SYMBOL_NAMESPACE_MASK | {.Alias}); jsx_ns != binder.SYMBOL_ID_NONE {
				return jsx_ns
			}
		}
	}

	// 3. Global `JSX` namespace fallback.
	if jsx_atom, ok := str.interner_lookup(&c.pb.interner, "JSX"); ok {
		if gsym, found := binder.symbol_table_pool_get(&c.pb.tables, c.pb.globals, jsx_atom); found {
			return binder.get_canonical_symbol(c.pb, gsym)
		}
	}

	// 4. Local file `JSX` import/namespace fallback (e.g. `import type { JSX } from "../src/jsx-runtime"`).
	if jsx_atom, ok := str.interner_lookup(&c.pb.interner, "JSX"); ok {
		local_jsx := binder.resolve_name(c.pb, ctx.file_id, node_id, jsx_atom, binder.SYMBOL_NAMESPACE_MASK | {.Alias})
		if local_jsx != binder.SYMBOL_ID_NONE {
			return binder.get_canonical_symbol(c.pb, local_jsx)
		}
	}

	return binder.SYMBOL_ID_NONE
}

@(private = "file", require_results)
_lookup_lint_jsx_export :: proc(
	c: ^checker.Checker,
	container_sym_in: binder.Symbol_Id,
	name: string,
	allowed_flags: binder.Check_Symbol_Flags,
) -> binder.Symbol_Id {
	if c == nil || c.pb == nil || container_sym_in == binder.SYMBOL_ID_NONE {
		return binder.SYMBOL_ID_NONE
	}
	container_sym := _follow_lint_alias(c, container_sym_in)
	cs := binder.get_symbol(c.pb, container_sym)
	if cs == nil || cs.exports == binder.SYMBOL_TABLE_ID_NONE {
		return binder.SYMBOL_ID_NONE
	}
	pb_atom, ok := str.interner_lookup(&c.pb.interner, name)
	if !ok {
		return binder.SYMBOL_ID_NONE
	}
	if mem_id, found := binder.symbol_table_pool_get(&c.pb.tables, cs.exports, pb_atom); found {
		mem_canon := _follow_lint_alias(c, mem_id)
		if ms := binder.get_symbol(c.pb, mem_canon); ms != nil && (ms.flags & allowed_flags) != {} {
			return mem_canon
		}
	}
	return binder.SYMBOL_ID_NONE
}

@(private = "file", require_results)
_follow_lint_alias :: proc(c: ^checker.Checker, sym_in: binder.Symbol_Id) -> binder.Symbol_Id {
	cur := binder.get_canonical_symbol(c.pb, sym_in)
	allow_synth := c.opts.es_module_interop || c.opts.allow_synthetic_default_imports
	if target, ok := binder.resolve_alias(c.pb, cur, allow_synth); ok && target != binder.SYMBOL_ID_NONE {
		return binder.get_canonical_symbol(c.pb, target)
	}
	return cur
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
	if contains_thenable(ta, ctx.chk, arg_t) || _is_awaitable_thenable(ctx, ta, arg_t) {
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
			need_asi := ctx.sf != nil && _prefix_deletion_needs_asi_semi(wctx, ctx.sf.text, aw, aw.span.start, '(')
			open_repl := ";(" if need_asi else "("
			edits := [2]diag.Fix_Edit{
				{span = sp.from_bounds(aw.span.start, arg_span.start), replacement = open_repl},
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

	repl := ""
	if has_fix && ctx.sf != nil {
		if int(arg_span.start) < len(ctx.sf.text) &&
			_prefix_deletion_needs_asi_semi(wctx, ctx.sf.text, aw, aw.span.start, ctx.sf.text[arg_span.start]) {
			repl = ";"
		} else {
			repl = _deletion_replacement(ctx.sf.text, aw.span.start, arg_span.start)
		}
	}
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

@(private = "file")
_AWAIT_THENABLE_MAX_DEPTH :: 12

@(private = "file", require_results)
_is_promise_symbol :: proc "contextless" (c: ^checker.Checker, sym_id: binder.Symbol_Id) -> bool {
	if c == nil || sym_id == binder.SYMBOL_ID_NONE {
		return false
	}
	if (c.global_promise_sym != binder.SYMBOL_ID_NONE && sym_id == c.global_promise_sym) ||
		(c.global_promise_like_sym != binder.SYMBOL_ID_NONE && sym_id == c.global_promise_like_sym) {
		return true
	}
	name := _symbol_name_str(c, sym_id)
	return name == "Promise" || name == "PromiseLike"
}

// Recognize interfaces/classes extending `Promise<T>` or `PromiseLike<T>` (including instantiated
// generic references like `Task<V> extends Promise<V>`) and structural `PromiseLike<T>` types
// having a callable `.then` property.
@(private = "file", require_results)
_is_awaitable_thenable :: proc(
	ctx: ^_Lint_Ctx,
	ta: ^ct.Type_Store,
	tid: ct.Type_Id,
	depth: int = 0,
) -> bool {
	if ctx == nil || ta == nil || depth >= _AWAIT_THENABLE_MAX_DEPTH || is_any_or_unknown_or_error(ta, tid) {
		return false
	}
	c := ctx.chk
	cur := unwrap_query_type(c, tid)
	if is_any_or_unknown_or_error(ta, cur) {
		return false
	}
	h := ct.store_header(ta, cur)
	if h == nil {
		return false
	}

	#partial switch h.kind {
	case .Union:
		u := ct.store_union(ta, cur)
		if u == nil {
			return false
		}
		u_types := u.types
		for m in u_types {
			if _is_awaitable_thenable(ctx, ta, m, depth + 1) {
				return true
			}
		}
		return false

	case .Intersection:
		inter := ct.store_intersection(ta, cur)
		if inter == nil {
			return false
		}
		inter_types := inter.types
		for m in inter_types {
			if _is_awaitable_thenable(ctx, ta, m, depth + 1) {
				return true
			}
		}
		return false

	case .Type_Parameter:
		con := checker.get_type_param_constraint(c, cur)
		if con != ct.TYPE_NONE && con != cur {
			return _is_awaitable_thenable(ctx, ta, con, depth + 1)
		}
		return false

	case .Object:
		if _is_promise_symbol(c, h.symbol) {
			return true
		}

		// Generic type references (`Task<number>`): check target (`Task<V>`) and its heritage chain.
		obj := ct.store_object(ta, cur)
		if obj != nil && obj.target != ct.TYPE_NONE && obj.target != cur {
			if _is_awaitable_thenable(ctx, ta, obj.target, depth + 1) {
				return true
			}
		}

		// Resolve members & explicit base types (`interface Task<V> extends Promise<V>`,
		// `interface CustomThenable extends PromiseLike<T>`, `class Sub extends Promise<T>`).
		checker.ensure_object_members_resolved(c, cur)
		obj = ct.store_object(ta, cur)
		if obj != nil {
			bases := ct.object_base_types(ta, obj)
			for base in bases {
				if base != ct.TYPE_NONE && base != cur {
					if _is_awaitable_thenable(ctx, ta, base, depth + 1) {
						return true
					}
				}
			}
		}

		// Structural `PromiseLike<T>`: callable `.then` property.
		if prop, ok := checker.get_property_of_type(c, cur, c.atom_then); ok {
			if _then_prop_is_callable(ctx, ta, prop.type_id) {
				return true
			}
		}
		return false
	}
	return false
}

@(private = "file", require_results)
_then_prop_is_callable :: proc(
	ctx: ^_Lint_Ctx,
	ta: ^ct.Type_Store,
	prop_t: ct.Type_Id,
	depth: int = 0,
) -> bool {
	if ctx == nil || ta == nil || prop_t == ct.TYPE_NONE || depth >= 6 {
		return false
	}
	if prop_t == ct.TYPE_UNDEFINED || prop_t == ct.TYPE_NULL {
		return false
	}
	c := ctx.chk
	cur := unwrap_query_type(c, prop_t)
	if is_any_or_unknown_or_error(ta, cur) {
		return true
	}
	h := ct.store_header(ta, cur)
	if h == nil {
		return false
	}
	if h.kind == .Object && _symbol_name_str(c, h.symbol) == "Function" {
		return true
	}
	sigs, serr := make([dynamic]ct.Sig_Id, 0, 4, ctx.work_alloc)
	if serr != .None {
		return false
	}
	defer delete(sigs)

	collect_callee_signatures(c, cur, &sigs)
	for sid in sigs {
		sig := ct.store_signature(ta, sid)
		if sig == nil {
			continue
		}
		if len(sig.params) == 0 {
			return true
		}
		p0 := sig.params[0].type_id
		if is_any_or_unknown_or_error(ta, p0) || _then_param_is_callable(c, ta, p0, 0) {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_then_param_is_callable :: proc(
	c: ^checker.Checker,
	ta: ^ct.Type_Store,
	tid: ct.Type_Id,
	depth: int,
) -> bool {
	if c == nil || ta == nil || tid == ct.TYPE_NONE || depth >= 6 {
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
	case .Type_Parameter:
		return true
	case .Union:
		u := ct.store_union(ta, cur)
		if u == nil {
			return false
		}
		u_types := u.types
		for m in u_types {
			if _then_param_is_callable(c, ta, m, depth + 1) {
				return true
			}
		}
	case .Intersection:
		inter := ct.store_intersection(ta, cur)
		if inter == nil {
			return false
		}
		inter_types := inter.types
		for m in inter_types {
			if _then_param_is_callable(c, ta, m, depth + 1) {
				return true
			}
		}
	case .Object:
		if _symbol_name_str(c, h.symbol) == "Function" {
			return true
		}
		checker.ensure_object_members_resolved(c, cur)
		obj := ct.store_object(ta, cur)
		if obj != nil {
			if len(ct.object_call_sigs(ta, obj)) > 0 {
				return true
			}
			if obj.target != ct.TYPE_NONE && obj.target != cur {
				return _then_param_is_callable(c, ta, obj.target, depth + 1)
			}
		}
	}
	return false
}

// =============================================================================
// Rule 7: ts/return-await (X15007)
// =============================================================================

@(private = "file", require_results)
_is_using_decl :: proc "contextless" (decl: ^ast.Variable_Declaration) -> bool {
	return decl != nil && (decl.kind == .Using || decl.kind == .Await_Using)
}

// Return true iff any enclosing lexical block/switch/for scope within the current function has an
// active `using` or `await using` declaration preceding `ret` (which desugars to `try/finally`
// disposal, so stripping `return await` would cause use-after-dispose!).
@(private = "file", require_results)
_has_active_using_in_fn :: proc "contextless" (wctx: ^ast.Walk_Ctx, ret: ^ast.Return_Stmt) -> bool {
	if wctx == nil || ret == nil {
		return false
	}
	ret_pos := ret.span.start
	for depth in 0 ..< 64 {
		anc, ok := ast.walk_ctx_ancestor(wctx, depth)
		if !ok {
			return false
		}
		#partial switch a in anc {
		case ^ast.Function_Node, ^ast.Arrow_Function_Expr, ^ast.Program:
			return false
		case ^ast.Function_Body:
			if a != nil {
				for st in a.statements {
					if vd, is_vd := st.(^ast.Variable_Declaration); is_vd && _is_using_decl(vd) {
						if vd.span.start < ret_pos {
							return true
						}
					}
				}
			}
		case ^ast.Block_Stmt:
			if a != nil {
				for st in a.body {
					if vd, is_vd := st.(^ast.Variable_Declaration); is_vd && _is_using_decl(vd) {
						if vd.span.start < ret_pos {
							return true
						}
					}
				}
			}
		case ^ast.Switch_Case:
			if a != nil {
				for st in a.consequent {
					if vd, is_vd := st.(^ast.Variable_Declaration); is_vd && _is_using_decl(vd) {
						if vd.span.start < ret_pos {
							return true
						}
					}
				}
			}
		case ^ast.For_Of_Stmt:
			if a != nil {
				if vd, is_vd := a.left.(^ast.Variable_Declaration); is_vd && _is_using_decl(vd) {
					return true
				}
			}
		case ^ast.For_Stmt:
			if a != nil {
				if vd, is_vd := a.init.(^ast.Variable_Declaration); is_vd && _is_using_decl(vd) {
					return true
				}
			}
		}
	}
	return false
}

@(private = "file", require_results)
_await_arg_is_known_non_thenable :: proc(ctx: ^_Lint_Ctx, aw: ^ast.Await_Expr) -> bool {
	if aw == nil || aw.argument == nil {
		return false
	}
	arg_t := query_expr_type(ctx.chk, ctx.file_id, aw.argument)
	ta := &ctx.chk.store
	if is_opaque_or_unresolved(ta, arg_t) || arg_t == ct.TYPE_NEVER || arg_t == ct.TYPE_SILENT_NEVER {
		return false
	}
	return !contains_thenable(ta, ctx.chk, arg_t) && !_is_awaitable_thenable(ctx, ta, arg_t)
}

// Check expression-bodied async arrows (`async () => await p()`).
@(private = "package")
_check_return_await_arrow_expr :: proc(ctx: ^_Lint_Ctx, body_e: ast.Expr) {
	if body_e == nil {
		return
	}
	inner := ast.expr_without_parens(body_e)
	aw, is_await := inner.(^ast.Await_Expr)
	if !is_await || aw == nil || aw.argument == nil {
		return
	}
	// Skip concrete non-thenables (owned by E[X15003] `ts/await-thenable`).
	if _await_arg_is_known_non_thenable(ctx, aw) {
		return
	}

	arg_span := ast.expr_span(aw.argument)
	has_fix := sp.is_valid(aw.span) && sp.is_valid(arg_span) && aw.span.start < arg_span.start
	if has_fix && ctx.sf != nil && _has_comment_in_range(ctx.sf.text, aw.span.start, arg_span.start) {
		has_fix = false
	}

	// If `body_e` is directly `aw` (not already parenthesized) and `aw.argument` starts with `{...}`,
	// removing `await ` would turn the expression body into a block body — wrap in `(` ... `)`.
	_, body_is_direct_await := body_e.(^ast.Await_Expr)
	if has_fix && body_is_direct_await && _expr_starts_with_object_literal(aw.argument) {
		if arg_span.start < aw.span.end {
			edits := [2]diag.Fix_Edit{
				{span = sp.from_bounds(aw.span.start, arg_span.start), replacement = "("},
				{span = sp.empty_at(aw.span.end), replacement = ")"},
			}
			_emit_rule_diag_multi(
				ctx,
				.Ts_Return_Await,
				aw.span,
				"return <expr> without redundant await",
				"redundant 'return await' outside try block",
				"remove redundant 'await' in async arrow expression body",
				edits[:],
				.Safe,
			)
		} else {
			_emit_rule_diag(
				ctx,
				.Ts_Return_Await,
				aw.span,
				"return <expr> without redundant await",
				"redundant 'return await' outside try block",
				"remove redundant 'await' in async arrow expression body",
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
		.Ts_Return_Await,
		aw.span,
		"return <expr> without redundant await",
		"redundant 'return await' outside try block",
		"remove redundant 'await' in async arrow expression body",
		has_fix = has_fix,
		fix_edit = fix_edit,
		fix_safety = .Safe,
	)
}

@(private = "package")
_check_return_await :: proc(ctx: ^_Lint_Ctx, wctx: ^ast.Walk_Ctx, ret: ^ast.Return_Stmt) {
	if ret == nil || ret.argument == nil {
		return
	}
	if !_in_async_fn(ctx) {
		return
	}

	in_try := _try_depth(ctx) > 0 || _has_active_using_in_fn(wctx, ret)
	inner := ast.expr_without_parens(ret.argument)
	if inner == nil {
		return
	}

	if aw, is_await := inner.(^ast.Await_Expr); is_await && aw != nil {
		// Inside try/catch/finally or active `using` / `await using` scope: `return await expr` is REQUIRED & VALID!
		if in_try {
			return
		}
		// Skip concrete non-thenables (already owned by E[X15003] `ts/await-thenable`).
		if _await_arg_is_known_non_thenable(ctx, aw) {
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
