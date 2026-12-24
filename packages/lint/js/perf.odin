#+vet explicit-allocators
package lint_js

import "mimir:ast"
import sp "mimir:span"

// =============================================================================
// Rule 34: `perf/no-await-in-loop` (X13001)
// =============================================================================

@(private = "package")
_check_await_in_loop :: proc(l: ^_Linter, aw: ^ast.Await_Expr) {
	if !(.Perf_No_Await_In_Loop in l.enabled) || aw == nil {
		return
	}
	if _in_loop(l) {
		_emit_diag(
			l,
			.Perf_No_Await_In_Loop,
			aw.span,
			expected = "Promise.all() outside loop",
			found    = "await in loop",
			hint     = "await inside a loop serializes async iterations; consider Promise.all()",
		)
	}
}

// =============================================================================
// Rule 35: `perf/no-accumulating-spread` (X13002)
// =============================================================================

// Check whether `call` is `*.reduce((acc, ...) => ...)` / `*.reduceRight(...)` and return
// the accumulator binding name if so.
@(private = "package", require_results)
_detect_reduce_acc_name :: proc "contextless" (call: ^ast.Call_Expr) -> (string, bool) {
	if call == nil || len(call.arguments) == 0 {
		return "", false
	}
	sm, ok := ast.expr_without_parens(call.callee).(^ast.Static_Member_Expr)
	if !ok || sm == nil {
		return "", false
	}
	if sm.property.name != "reduce" && sm.property.name != "reduceRight" {
		return "", false
	}
	arg0, is_expr := ast.argument_as_expr(call.arguments[0])
	if !is_expr {
		return "", false
	}
	cb := ast.expr_without_parens(arg0)
	params: ^ast.Formal_Parameters = nil
	#partial switch f in cb {
	case ^ast.Arrow_Function_Expr:
		if f != nil {
			params = f.params
		}
	case ^ast.Function_Node:
		if f != nil {
			params = f.params
		}
	}
	if params == nil || len(params.items) == 0 {
		return "", false
	}
	if id, is_id := params.items[0].pattern.(^ast.Binding_Ident); is_id && id != nil && len(id.name) > 0 {
		return id.name, true
	}
	return "", false
}

// Flag `...acc` inside an object or array literal within `.reduce((acc, x) => ({ ...acc, ... }))`.
@(private = "package")
_check_reduce_accumulating_spread :: proc(l: ^_Linter, spread: ^ast.Spread_Element) {
	if l.reduce_len == 0 || !(.Perf_No_Accumulating_Spread in l.enabled) || spread == nil {
		return
	}
	id, ok := ast.expr_without_parens(spread.argument).(^ast.Ident_Ref)
	if !ok || id == nil {
		return
	}
	for i := l.reduce_len - 1; i >= 0; i -= 1 {
		if l.reduce_stack[i].acc_name == id.name {
			_emit_diag(
				l,
				.Perf_No_Accumulating_Spread,
				spread.span,
				expected = "in-place mutation or push inside reduce",
				found    = id.name,
				hint     = "spreading reduce accumulator creates O(n^2) copies",
			)
			return
		}
	}
}

// Flag `arr = [...arr, x]` or `obj = { ...obj, [k]: v }` inside a loop.
@(private = "package")
_check_loop_accumulating_spread :: proc(l: ^_Linter, assign: ^ast.Assignment_Expr) {
	if !(.Perf_No_Accumulating_Spread in l.enabled) || assign == nil || assign.op != .Assign {
		return
	}
	if !_in_loop(l) {
		return
	}

	lhs_id, is_id := assign.left.(^ast.Ident_Ref)
	if !is_id || lhs_id == nil {
		return
	}

	rhs := ast.expr_without_parens(assign.right)
	#partial switch r in rhs {
	case ^ast.Array_Expr:
		if r == nil {
			return
		}
		for elem in r.elements {
			sp_el, ok := elem.(^ast.Spread_Element)
			if !ok || sp_el == nil {
				continue
			}
			if arg_id, arg_ok := ast.expr_without_parens(sp_el.argument).(^ast.Ident_Ref); arg_ok && arg_id != nil && arg_id.name == lhs_id.name {
				_emit_diag(
					l,
					.Perf_No_Accumulating_Spread,
					sp_el.span,
					expected = "push() instead of array spread in loop",
					found    = lhs_id.name,
					hint     = "spreading an array into itself inside a loop is O(n^2)",
				)
				return
			}
		}
	case ^ast.Object_Expr:
		if r == nil {
			return
		}
		for prop in r.properties {
			sp_el, ok := prop.(^ast.Spread_Element)
			if !ok || sp_el == nil {
				continue
			}
			if arg_id, arg_ok := ast.expr_without_parens(sp_el.argument).(^ast.Ident_Ref); arg_ok && arg_id != nil && arg_id.name == lhs_id.name {
				_emit_diag(
					l,
					.Perf_No_Accumulating_Spread,
					sp_el.span,
					expected = "direct property assignment instead of object spread in loop",
					found    = lhs_id.name,
					hint     = "spreading an object into itself inside a loop is O(n^2)",
				)
				return
			}
		}
	}
}

// =============================================================================
// Rule 36: `perf/no-regex-in-loop` (X13003)
// =============================================================================

@(private = "package")
_check_regex_in_loop :: proc(l: ^_Linter, callee: ast.Expr, args: []ast.Argument, report_span: sp.Span) {
	if !(.Perf_No_Regex_In_Loop in l.enabled) || len(args) == 0 || len(args) > 2 {
		return
	}
	if !_in_loop(l) {
		return
	}
	if !_is_regexp_callee(callee) {
		return
	}
	// Only flag when ALL arguments are static literals (can be hoisted outside loop).
	for arg in args {
		expr, ok := ast.argument_as_expr(arg)
		if !ok {
			return
		}
		if _, is_str := _static_string_expr(expr); is_str {
			continue
		}
		if _, is_rx := ast.expr_without_parens(expr).(^ast.RegExp_Literal); is_rx {
			continue
		}
		return
	}

	_emit_diag(
		l,
		.Perf_No_Regex_In_Loop,
		report_span,
		expected = "hoisted RegExp constant outside loop",
		found    = "new RegExp() in loop",
		hint     = "hoist static RegExp construction outside the loop",
	)
}

@(private = "package", require_results)
_is_regexp_callee :: proc "contextless" (callee: ast.Expr) -> bool {
	c := ast.expr_without_parens(callee)
	#partial switch v in c {
	case ^ast.Ident_Ref:
		return v != nil && v.name == "RegExp"
	case ^ast.Static_Member_Expr:
		return v != nil && v.property.name == "RegExp" && _is_global_object_expr(v.object)
	}
	return false
}

// =============================================================================
// Rule 37: `perf/no-delete` (X13004)
// =============================================================================

@(private = "package")
_check_no_delete :: proc(l: ^_Linter, u: ^ast.Unary_Expr, is_stmt_expr: bool) {
	if !(.Perf_No_Delete in l.enabled) || u == nil || u.op != .Delete {
		return
	}
	// FP GUARD: `delete el.dataset.foo` / `delete el.dataset[k]` is the standard DOM API for
	// removing `data-*` attributes on `DOMStringMap` (setting `= undefined` writes literal `"undefined"`).
	if _is_dataset_member_expr(u.argument) {
		return
	}
	has_fix := false
	repl := ""
	if is_stmt_expr && _is_safe_delete_assign_target(u.argument) && !_delete_span_has_comment(l, u.span) {
		if arg_src, ok := _src_slice(l, ast.expr_span(u.argument)); ok && len(arg_src) > 0 {
			if built, b_ok := _scratch_concat3(l, arg_src, " = undefined", ""); b_ok {
				has_fix = true
				repl = built
			}
		}
	}
	_emit_diag(
		l,
		.Perf_No_Delete,
		u.span,
		expected        = "Map.delete() or setting property to undefined",
		found           = "delete",
		hint            = "delete deoptimizes object hidden classes to dictionary mode",
		has_fix         = has_fix,
		fix_span        = u.span,
		fix_replacement = repl,
		fix_safety      = .Suggestion,
	)
}

@(private = "file", require_results)
_is_dataset_member_expr :: proc "contextless" (raw_expr: ast.Expr) -> bool {
	u := ast.expr_without_parens(raw_expr)
	if ch, is_ch := u.(^ast.Chain_Expr); is_ch && ch != nil {
		#partial switch ce in ch.expression {
		case ^ast.Static_Member_Expr:
			u = ce
		case ^ast.Computed_Member_Expr:
			u = ce
		}
	}
	obj: ast.Expr = nil
	#partial switch m in u {
	case ^ast.Static_Member_Expr:
		if m != nil {
			obj = m.object
		}
	case ^ast.Computed_Member_Expr:
		if m != nil {
			obj = m.object
		}
	case:
		return false
	}

	cur := obj
	for depth := 0; cur != nil && depth < 16; depth += 1 {
		cur = ast.expr_without_parens(cur)
		#partial switch v in cur {
		case ^ast.Chain_Expr:
			if v == nil {
				return false
			}
			#partial switch ce in v.expression {
			case ^ast.Static_Member_Expr:
				cur = ce
			case ^ast.Computed_Member_Expr:
				cur = ce
			case ^ast.Ts_Non_Null_Expr:
				cur = ce.expression if ce != nil else nil
			case:
				return false
			}
		case ^ast.Ts_Non_Null_Expr:
			cur = v.expression if v != nil else nil
		case ^ast.Ts_As_Expr:
			cur = v.expression if v != nil else nil
		case ^ast.Ts_Satisfies_Expr:
			cur = v.expression if v != nil else nil
		case ^ast.Static_Member_Expr:
			return v != nil && v.property.name == "dataset"
		case ^ast.Computed_Member_Expr:
			if v == nil {
				return false
			}
			s, ok := _static_string_expr(v.expression)
			return ok && s == "dataset"
		case ^ast.Ident_Ref:
			return v != nil && v.name == "dataset"
		case:
			return false
		}
	}
	return false
}

@(private = "file", require_results)
_delete_span_has_comment :: proc "contextless" (l: ^_Linter, s: sp.Span) -> bool {
	local, ok := sp.unshift(s, l.prog_base)
	if !ok || !sp.is_valid(local) {
		return false
	}
	return _has_comment_in_range(l.src, local.start, local.end)
}

@(private = "file", require_results)
_is_safe_delete_assign_target :: proc "contextless" (expr: ast.Expr) -> bool {
	if _starts_with_unsafe_stmt_expr(expr) {
		return false
	}
	u := ast.expr_without_parens(expr)
	#partial switch m in u {
	case ^ast.Static_Member_Expr:
		if m == nil || m.optional {
			return false
		}
		return !_expr_chain_has_optional(m.object)
	case ^ast.Computed_Member_Expr:
		if m == nil || m.optional {
			return false
		}
		return !_expr_chain_has_optional(m.object)
	}
	return false
}

// Reject unparenthesized Object_Expr / Function_Node / Class_Node at statement start
// (`delete { a: 1 }.a;` -> `{ a: 1 }.a = undefined;` is invalid JS syntax!).
@(private = "file", require_results)
_starts_with_unsafe_stmt_expr :: proc "contextless" (expr: ast.Expr) -> bool {
	cur := expr
	for depth := 0; cur != nil && depth < 64; depth += 1 {
		#partial switch v in cur {
		case ^ast.Object_Expr, ^ast.Function_Node, ^ast.Class_Node:
			return true
		case ^ast.Static_Member_Expr:
			cur = v.object if v != nil else nil
		case ^ast.Computed_Member_Expr:
			cur = v.object if v != nil else nil
		case ^ast.Call_Expr:
			cur = v.callee if v != nil else nil
		case ^ast.Ts_As_Expr:
			cur = v.expression if v != nil else nil
		case ^ast.Ts_Satisfies_Expr:
			cur = v.expression if v != nil else nil
		case ^ast.Ts_Non_Null_Expr:
			cur = v.expression if v != nil else nil
		case:
			return false
		}
	}
	return false
}

@(private = "file", require_results)
_expr_chain_has_optional :: proc "contextless" (expr: ast.Expr) -> bool {
	cur := expr
	for depth := 0; cur != nil && depth < 64; depth += 1 {
		u := ast.expr_without_parens(cur)
		#partial switch v in u {
		case ^ast.Chain_Expr:
			return true
		case ^ast.Static_Member_Expr:
			if v == nil || v.optional {
				return true
			}
			cur = v.object
		case ^ast.Computed_Member_Expr:
			if v == nil || v.optional {
				return true
			}
			cur = v.object
		case ^ast.Call_Expr:
			if v == nil || v.optional {
				return true
			}
			cur = v.callee
		case:
			return false
		}
	}
	return false
}

// =============================================================================
// Rule 38: `perf/no-sync-fs-in-async` (X13005)
// =============================================================================

@(private = "package")
_check_sync_fs_in_async :: proc(l: ^_Linter, call: ^ast.Call_Expr) {
	if !(.Perf_No_Sync_Fs_In_Async in l.enabled) || call == nil {
		return
	}
	if !_in_async_fn(l) {
		return
	}

	name := ""
	callee := ast.expr_without_parens(call.callee)
	#partial switch c in callee {
	case ^ast.Ident_Ref:
		if c != nil {
			name = c.name
		}
	case ^ast.Static_Member_Expr:
		if c != nil {
			name = c.property.name
		}
	}

	if len(name) > 0 && is_sync_fs_method(name) {
		_emit_diag(
			l,
			.Perf_No_Sync_Fs_In_Async,
			call.span,
			expected = "async fs/promises API",
			found    = name,
			hint     = "avoid blocking synchronous FS/crypto calls inside async functions",
		)
	}
}
