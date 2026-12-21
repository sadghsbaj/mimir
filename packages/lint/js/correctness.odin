#+vet explicit-allocators
package lint_js

import "core:math"
import "mimir:ast"
import "mimir:ecmascript"
import "mimir:semantic"
import sp "mimir:span"
import "mimir:syntax"

// =============================================================================
// Rule 1: `no-undef` (X10001)
// =============================================================================

@(private = "package")
_check_no_undef :: proc(l: ^_Linter, ident: ^ast.Ident_Ref, is_typeof_operand: bool) {
	if !(.No_Undef in l.enabled) || ident == nil || l.sem == nil {
		return
	}
	if is_typeof_operand || l.ambient_depth > 0 || l.type_ctx_depth > 0 || l.is_dts {
		return
	}
	ref_id := ident.reference_id
	if syntax.reference_id_is_none(ref_id) {
		return
	}
	if !syntax.symbol_id_is_none(semantic.scoping_reference_symbol(&l.sem.scoping, ref_id)) {
		return
	}

	// Skip type-only / value-as-type / namespace references.
	ref_flags := semantic.scoping_reference_flags(&l.sem.scoping, ref_id)
	if !(.Read in ref_flags || .Write in ref_flags) {
		return
	}

	name := ident.name
	if len(name) == 0 {
		return
	}
	if is_builtin_global(name) {
		return
	}
	if l.is_jsx && name == "React" {
		return
	}
	if _slice_contains_str(l.opts.extra_globals, name) {
		return
	}
	if _slice_contains_str(l.declared_globs[:], name) {
		return
	}
	// FP GUARD: Svelte `$store` auto-subscription when `store` is bound in root/module/instance scope.
	if l.opts.is_svelte_component && len(name) > 1 && name[0] == '$' && name[1] != '$' {
		if _is_svelte_store_bound(l, name[1:]) {
			return
		}
	}

	_emit_diag(
		l,
		.No_Undef,
		ident.span,
		expected = "declared identifier",
		found    = name,
		hint     = "identifier is not defined in scope",
	)
}

@(private = "file", require_results)
_is_svelte_store_bound :: proc(l: ^_Linter, store_name: string) -> bool {
	sc := &l.sem.scoping
	top_scope := l.opts.scope_start
	if syntax.scope_id_is_none(top_scope) {
		top_scope = syntax.SCOPE_ID_ROOT
	}
	if sym_id, ok := semantic.find_binding_str(sc, top_scope, store_name); ok {
		flags := semantic.scoping_symbol_flags(sc, sym_id)
		if (flags & (syntax.SYMBOL_FLAGS_VALUE | {.Import})) != {} {
			return true
		}
	}
	if top_scope != syntax.SCOPE_ID_ROOT {
		if sym_id, ok := semantic.find_binding_str(sc, syntax.SCOPE_ID_ROOT, store_name); ok {
			flags := semantic.scoping_symbol_flags(sc, sym_id)
			if (flags & (syntax.SYMBOL_FLAGS_VALUE | {.Import})) != {} {
				return true
			}
		}
	}
	return false
}

// =============================================================================
// Rule 2: `no-unreachable` (X10002)
// =============================================================================

@(private = "package")
_check_unreachable_stmt_list :: proc(l: ^_Linter, stmts: []ast.Stmt) {
	if !(.No_Unreachable in l.enabled) || len(stmts) <= 1 {
		return
	}
	terminated := false
	reported := false
	for stmt in stmts {
		if terminated {
			if !reported && !_is_hoisted_or_type_only_stmt(stmt) {
				_emit_diag(
					l,
					.No_Unreachable,
					ast.stmt_span(stmt),
					hint = "statement is unreachable after terminating control flow",
				)
				reported = true
			}
			continue
		}
		if _stmt_terminates(stmt) {
			terminated = true
		}
	}
}

@(private = "file", require_results)
_is_hoisted_or_type_only_stmt :: proc "contextless" (stmt: ast.Stmt) -> bool {
	#partial switch s in stmt {
	case ^ast.Invalid_Stmt, ^ast.Empty_Stmt:
		return true
	case ^ast.Expr_Stmt:
		if s == nil {
			return true
		}
		_, is_inv := s.expression.(^ast.Invalid_Expr)
		return is_inv
	case ^ast.Function_Node:
		return true
	case ^ast.Variable_Declaration:
		if s == nil {
			return true
		}
		if s.declare {
			return true
		}
		if s.kind == .Var {
			for &vd in s.declarations {
				if vd.init != nil {
					return false
				}
			}
			return true
		}
		return false
	case ^ast.Ts_Type_Alias_Declaration, ^ast.Ts_Interface_Declaration:
		return true
	case ^ast.Ts_Enum_Declaration:
		return s == nil || s.declare
	case ^ast.Ts_Module_Declaration:
		return s == nil || s.declare
	case ^ast.Class_Node:
		return s == nil || (.Declare in s.flags)
	case ^ast.Export_Declaration:
		if s == nil {
			return true
		}
		#partial switch d in s.declaration {
		case ^ast.Ts_Type_Alias_Declaration, ^ast.Ts_Interface_Declaration:
			return true
		case ^ast.Function_Node:
			return true
		}
	}
	return false
}

// Conservative check: returns true only when normal completion cannot pass through `stmt`.
@(private = "package", require_results)
_stmt_terminates :: proc "contextless" (stmt: ast.Stmt) -> bool {
	#partial switch s in stmt {
	case ^ast.Return_Stmt, ^ast.Throw_Stmt, ^ast.Break_Stmt, ^ast.Continue_Stmt:
		return s != nil
	case ^ast.Block_Stmt:
		if s == nil {
			return false
		}
		return _stmt_list_terminates(s.body)
	case ^ast.If_Stmt:
		if s == nil || s.alternate == nil {
			return false
		}
		return _stmt_terminates(s.consequent) && _stmt_terminates(s.alternate)
	case ^ast.Try_Stmt:
		if s == nil {
			return false
		}
		if s.finalizer != nil && _stmt_list_terminates(s.finalizer.body) {
			return true
		}
		try_term := s.block != nil && _stmt_list_terminates(s.block.body)
		if !try_term {
			return false
		}
		if s.handler == nil {
			return true
		}
		return s.handler.body != nil && _stmt_list_terminates(s.handler.body.body)
	case ^ast.Switch_Stmt:
		if s == nil || len(s.cases) == 0 {
			return false
		}
		has_default := false
		for c in s.cases {
			if c == nil {
				continue
			}
			if c.test == nil {
				has_default = true
			}
		}
		if !has_default {
			return false
		}
		// Every non-empty case must end in return/throw (not a local break).
		for c, idx in s.cases {
			if c == nil {
				continue
			}
			if len(c.consequent) == 0 {
				if idx == len(s.cases) - 1 {
					return false
				}
				continue
			}
			if !_stmt_list_always_returns_or_throws(c.consequent) {
				return false
			}
		}
		return true
	}
	return false
}

@(private = "package", require_results)
_stmt_list_terminates :: proc "contextless" (stmts: []ast.Stmt) -> bool {
	for s in stmts {
		if _stmt_terminates(s) {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_stmt_list_always_returns_or_throws :: proc "contextless" (stmts: []ast.Stmt) -> bool {
	for s in stmts {
		#partial switch v in s {
		case ^ast.Return_Stmt, ^ast.Throw_Stmt:
			if v != nil {
				return true
			}
		case ^ast.Block_Stmt:
			if v != nil && _stmt_list_always_returns_or_throws(v.body) {
				return true
			}
		case ^ast.If_Stmt:
			if v != nil && v.alternate != nil {
				c_arr := [1]ast.Stmt{v.consequent}
				a_arr := [1]ast.Stmt{v.alternate}
				if _stmt_list_always_returns_or_throws(c_arr[:]) && _stmt_list_always_returns_or_throws(a_arr[:]) {
					return true
				}
			}
		}
	}
	return false
}

// =============================================================================
// Rule 3: `no-constant-condition` (X10003)
// =============================================================================

@(private = "package")
_check_constant_condition :: proc(l: ^_Linter, test: ast.Expr, is_loop: bool, loop_body: ast.Stmt) {
	if !(.No_Constant_Condition in l.enabled) || test == nil {
		return
	}
	truthy, is_const := _eval_constant_truthiness(test)
	if !is_const {
		return
	}
	// FP GUARD: Allow `while (true)` / `for (; true; )` / `do { ... } while (true)` when loop body has break/return/throw/yield.
	if is_loop && truthy && loop_body != nil && _stmt_has_loop_exit(loop_body) {
		return
	}
	_emit_diag(
		l,
		.No_Constant_Condition,
		ast.expr_span(test),
		expected = "dynamic condition",
		found    = "always-truthy constant" if truthy else "always-falsy constant",
		hint     = "condition is always constant",
	)
}

@(private = "file", require_results)
_eval_constant_truthiness :: proc "contextless" (expr: ast.Expr) -> (truthy: bool, is_const: bool) {
	e := ast.expr_without_parens(expr)
	#partial switch v in e {
	case ^ast.Boolean_Literal:
		if v != nil {
			return v.value, true
		}
	case ^ast.Null_Literal:
		if v != nil {
			return false, true
		}
	case ^ast.Numeric_Literal:
		if v != nil {
			return v.value != 0 && !math.is_nan(v.value), true
		}
	case ^ast.BigInt_Literal:
		if v != nil {
			raw := v.value if len(v.value) > 0 else v.raw
			return ecmascript.constant_to_boolean(ecmascript.Constant_BigInt{raw = raw})
		}
	case ^ast.String_Literal:
		if v != nil {
			if s, ok := _string_lit_value(v); ok {
				return len(s) > 0, true
			}
			return len(v.raw) > 2, true
		}
	case ^ast.RegExp_Literal, ^ast.Object_Expr, ^ast.Array_Expr, ^ast.Function_Node, ^ast.Arrow_Function_Expr, ^ast.Class_Node:
		return v != nil, v != nil
	case ^ast.Template_Literal:
		if v == nil {
			return false, false
		}
		if len(v.expressions) == 0 {
			if len(v.quasis) == 1 {
				return len(v.quasis[0].raw) > 0, true
			}
			return false, true
		}
		// Any non-empty static quasi makes the resulting string always truthy.
		for &q in v.quasis {
			if len(q.raw) > 0 {
				return true, true
			}
		}
		return false, false
	case ^ast.Ident_Ref:
		if v != nil && v.name == "undefined" {
			return false, true
		}
	case ^ast.Unary_Expr:
		if v == nil {
			return false, false
		}
		switch v.op {
		case .Logical_Not:
			inner, ok := _eval_constant_truthiness(v.argument)
			if ok {
				return !inner, true
			}
		case .Void:
			if _, ok := _eval_constant_truthiness(v.argument); ok {
				return false, true
			}
		case .Typeof:
			if _, ok := _eval_constant_truthiness(v.argument); ok {
				return true, true
			}
		case .Unary_Plus, .Unary_Negation, .Bitwise_Not:
			if num, ok := _eval_const_number(v); ok {
				return num != 0 && !math.is_nan(num), true
			}
		case .Delete:
			return false, false
		}
	case ^ast.Binary_Expr:
		if v == nil {
			return false, false
		}
		if res, ok := _eval_const_binary_truthiness(v); ok {
			return res, true
		}
		return false, false
	case ^ast.Logical_Expr:
		if v == nil {
			return false, false
		}
		lt, l_ok := _eval_constant_truthiness(v.left)
		rt, r_ok := _eval_constant_truthiness(v.right)
		switch v.op {
		case .Or:
			if (l_ok && lt) || (r_ok && rt) {
				return true, true
			}
			if l_ok && r_ok {
				return lt || rt, true
			}
		case .And:
			if (l_ok && !lt) || (r_ok && !rt) {
				return false, true
			}
			if l_ok && r_ok {
				return lt && rt, true
			}
		case .Coalesce:
			if l_ok && r_ok {
				return lt || rt, true
			}
		}
	case ^ast.Sequence_Expr:
		if v != nil && len(v.expressions) > 0 {
			return _eval_constant_truthiness(v.expressions[len(v.expressions) - 1])
		}
	}
	return false, false
}

@(private = "file", require_results)
_eval_const_binary_truthiness :: proc "contextless" (v: ^ast.Binary_Expr) -> (truthy: bool, is_const: bool) {
	// Evaluate numeric comparisons & arithmetic cleanly so `1 === 2` is falsy (not falsely truthy!).
	if ln, l_ok := _eval_const_number(v.left); l_ok {
		if rn, r_ok := _eval_const_number(v.right); r_ok {
			#partial switch v.op {
			case .Strict_Equality, .Equality:
				return ln == rn, true
			case .Strict_Inequality, .Inequality:
				return ln != rn, true
			case .Less_Than:
				return ln < rn, true
			case .Less_Equal_Than:
				return ln <= rn, true
			case .Greater_Than:
				return ln > rn, true
			case .Greater_Equal_Than:
				return ln >= rn, true
			case .Addition:
				sum := ln + rn
				return sum != 0 && !math.is_nan(sum), true
			case .Subtraction:
				diff := ln - rn
				return diff != 0 && !math.is_nan(diff), true
			case .Multiplication:
				prod := ln * rn
				return prod != 0 && !math.is_nan(prod), true
			case .Division:
				if rn == 0 {
					return ln != 0, true
				}
				q := ln / rn
				return q != 0 && !math.is_nan(q), true
			}
		}
	}
	// Evaluate static string comparisons and concatenation.
	if ls, l_ok := _static_string_expr(v.left); l_ok {
		if rs, r_ok := _static_string_expr(v.right); r_ok {
			#partial switch v.op {
			case .Strict_Equality, .Equality:
				return ls == rs, true
			case .Strict_Inequality, .Inequality:
				return ls != rs, true
			case .Addition:
				return len(ls) + len(rs) > 0, true
			}
		}
	}
	// Evaluate boolean literal equality.
	if lb, l_ok := ast.expr_without_parens(v.left).(^ast.Boolean_Literal); l_ok && lb != nil {
		if rb, r_ok := ast.expr_without_parens(v.right).(^ast.Boolean_Literal); r_ok && rb != nil {
			#partial switch v.op {
			case .Strict_Equality, .Equality:
				return lb.value == rb.value, true
			case .Strict_Inequality, .Inequality:
				return lb.value != rb.value, true
			}
		}
	}
	return false, false
}

@(private = "file", require_results)
_eval_const_number :: proc "contextless" (expr: ast.Expr) -> (f64, bool) {
	e := ast.expr_without_parens(expr)
	#partial switch v in e {
	case ^ast.Numeric_Literal:
		if v != nil {
			return v.value, true
		}
	case ^ast.Unary_Expr:
		if v == nil {
			return 0, false
		}
		if inner, ok := _eval_const_number(v.argument); ok {
			#partial switch v.op {
			case .Unary_Plus:
				return inner, true
			case .Unary_Negation:
				return -inner, true
			case .Bitwise_Not:
				return f64(~i32(inner)), true
			}
		}
	}
	return 0, false
}

// Return true iff stmt contains break, return, throw, or yield without crossing into a nested function.
@(private = "file", require_results)
_stmt_has_loop_exit :: proc "contextless" (stmt: ast.Stmt) -> bool {
	#partial switch s in stmt {
	case ^ast.Break_Stmt, ^ast.Return_Stmt, ^ast.Throw_Stmt:
		return s != nil
	case ^ast.Block_Stmt:
		if s == nil {
			return false
		}
		for child in s.body {
			if _stmt_has_loop_exit(child) {
				return true
			}
		}
	case ^ast.If_Stmt:
		if s == nil {
			return false
		}
		if _expr_has_yield(s.test) || _stmt_has_loop_exit(s.consequent) {
			return true
		}
		return s.alternate != nil && _stmt_has_loop_exit(s.alternate)
	case ^ast.Switch_Stmt:
		if s == nil {
			return false
		}
		if _expr_has_yield(s.discriminant) {
			return true
		}
		for c in s.cases {
			if c == nil {
				continue
			}
			for cs in c.consequent {
				// Unlabeled break inside switch exits the switch, not the enclosing loop.
				if br, is_br := cs.(^ast.Break_Stmt); is_br && br != nil && br.label == nil {
					continue
				}
				if _stmt_has_loop_exit(cs) {
					return true
				}
			}
		}
	case ^ast.Try_Stmt:
		if s == nil {
			return false
		}
		if s.block != nil && _stmt_has_loop_exit(s.block) {
			return true
		}
		if s.handler != nil && s.handler.body != nil && _stmt_has_loop_exit(s.handler.body) {
			return true
		}
		if s.finalizer != nil && _stmt_has_loop_exit(s.finalizer) {
			return true
		}
	case ^ast.Labeled_Stmt:
		return s != nil && _stmt_has_loop_exit(s.body)
	case ^ast.With_Stmt:
		return s != nil && _stmt_has_loop_exit(s.body)
	case ^ast.While_Stmt:
		return s != nil && (_expr_has_yield(s.test) || _inner_loop_has_outer_exit(s.body))
	case ^ast.Do_While_Stmt:
		return s != nil && (_expr_has_yield(s.test) || _inner_loop_has_outer_exit(s.body))
	case ^ast.For_Stmt:
		return s != nil && _inner_loop_has_outer_exit(s.body)
	case ^ast.For_In_Stmt:
		return s != nil && _inner_loop_has_outer_exit(s.body)
	case ^ast.For_Of_Stmt:
		return s != nil && _inner_loop_has_outer_exit(s.body)
	case ^ast.Expr_Stmt:
		return s != nil && _expr_has_yield(s.expression)
	case ^ast.Variable_Declaration:
		if s != nil {
			for &vd in s.declarations {
				if vd.init != nil && _expr_has_yield(vd.init) {
					return true
				}
			}
		}
	}
	return false
}

@(private = "file", require_results)
_inner_loop_has_outer_exit :: proc "contextless" (stmt: ast.Stmt) -> bool {
	#partial switch s in stmt {
	case ^ast.Return_Stmt, ^ast.Throw_Stmt:
		return s != nil
	case ^ast.Break_Stmt:
		return s != nil && s.label != nil
	case ^ast.Block_Stmt:
		if s != nil {
			for child in s.body {
				if _inner_loop_has_outer_exit(child) {
					return true
				}
			}
		}
	case ^ast.If_Stmt:
		if s != nil {
			return _inner_loop_has_outer_exit(s.consequent) || (s.alternate != nil && _inner_loop_has_outer_exit(s.alternate))
		}
	case ^ast.Try_Stmt:
		if s != nil {
			if s.block != nil && _inner_loop_has_outer_exit(s.block) {
				return true
			}
			if s.handler != nil && s.handler.body != nil && _inner_loop_has_outer_exit(s.handler.body) {
				return true
			}
			if s.finalizer != nil && _inner_loop_has_outer_exit(s.finalizer) {
				return true
			}
		}
	case ^ast.Expr_Stmt:
		return s != nil && _expr_has_yield(s.expression)
	}
	return false
}

@(private = "file", require_results)
_expr_has_yield :: proc "contextless" (expr: ast.Expr) -> bool {
	#partial switch e in expr {
	case ^ast.Yield_Expr:
		return e != nil
	case ^ast.Paren_Expr:
		return e != nil && _expr_has_yield(e.expression)
	case ^ast.Assignment_Expr:
		return e != nil && _expr_has_yield(e.right)
	case ^ast.Unary_Expr:
		return e != nil && _expr_has_yield(e.argument)
	case ^ast.Await_Expr:
		return e != nil && _expr_has_yield(e.argument)
	case ^ast.Binary_Expr:
		return e != nil && (_expr_has_yield(e.left) || _expr_has_yield(e.right))
	case ^ast.Logical_Expr:
		return e != nil && (_expr_has_yield(e.left) || _expr_has_yield(e.right))
	case ^ast.Conditional_Expr:
		return e != nil && (_expr_has_yield(e.test) || _expr_has_yield(e.consequent) || _expr_has_yield(e.alternate))
	case ^ast.Sequence_Expr:
		if e != nil {
			for child in e.expressions {
				if _expr_has_yield(child) {
					return true
				}
			}
		}
	case ^ast.Call_Expr:
		if e != nil {
			if _expr_has_yield(e.callee) {
				return true
			}
			for arg in e.arguments {
				if ae, ok := ast.argument_as_expr(arg); ok && _expr_has_yield(ae) {
					return true
				}
			}
		}
	}
	return false
}

// =============================================================================
// Rule 4: `no-compare-neg-zero` (X10004)
// Rule 5: `use-isnan` (X10005)
// Rule 6: `valid-typeof` (X10006)
// Rule 8: `no-self-compare` (X10008)
// Rule 13: `no-unsafe-negation` (X10013)
// =============================================================================

@(private = "package")
_check_binary_correctness :: proc(l: ^_Linter, bin: ^ast.Binary_Expr) {
	if bin == nil {
		return
	}
	op := bin.op
	is_eq := syntax.binary_op_is_equality(op)
	is_cmp := syntax.binary_op_is_compare(op)

	if is_eq || is_cmp {
		// Rule 4: `no-compare-neg-zero`
		if .No_Compare_Neg_Zero in l.enabled {
			left_neg0 := _is_neg_zero(bin.left)
			right_neg0 := _is_neg_zero(bin.right)
			if left_neg0 || right_neg0 {
				other := bin.right if left_neg0 else bin.left
				has_fix := false
				repl := ""
				if (op == .Strict_Equality || op == .Strict_Inequality) && !_has_comment_in_span(l, bin.span) {
					if other_src, ok := _src_slice(l, ast.expr_span(other)); ok && len(other_src) > 0 {
						need_sp := _needs_leading_space_before(l, bin.span)
						prefix := (" Object.is(" if need_sp else "Object.is(") if op == .Strict_Equality else (" !Object.is(" if need_sp else "!Object.is(")
						if built, b_ok := _scratch_concat3(l, prefix, other_src, ", -0)"); b_ok {
							has_fix = true
							repl = built
						}
					}
				}
				_emit_diag(
					l,
					.No_Compare_Neg_Zero,
					bin.span,
					expected        = "Object.is(x, -0)",
					found           = "comparison with -0",
					hint            = "do not use comparison operators to compare against -0",
					has_fix         = has_fix,
					fix_span        = bin.span,
					fix_replacement = repl,
					fix_safety      = .Suggestion,
				)
			}
		}

		// Rule 5: `use-isnan`
		if .Use_Isnan in l.enabled {
			left_nan := _is_nan_expr(bin.left)
			right_nan := _is_nan_expr(bin.right)
			if left_nan || right_nan {
				other := bin.right if left_nan else bin.left
				has_fix := false
				repl := ""
				// Skip autofix when BOTH sides are NaN (`NaN === NaN` is false while `Number.isNaN(NaN)` is true!)
				// or when a comment lies inside the replaced expression.
				if (op == .Strict_Equality || op == .Strict_Inequality) &&
					!(left_nan && right_nan) &&
					!_has_comment_in_span(l, bin.span) {
					if other_src, ok := _src_slice(l, ast.expr_span(other)); ok && len(other_src) > 0 {
						need_sp := _needs_leading_space_before(l, bin.span)
						prefix := (" Number.isNaN(" if need_sp else "Number.isNaN(") if op == .Strict_Equality else (" !Number.isNaN(" if need_sp else "!Number.isNaN(")
						if built, b_ok := _scratch_concat3(l, prefix, other_src, ")"); b_ok {
							has_fix = true
							repl = built
						}
					}
				}
				_emit_diag(
					l,
					.Use_Isnan,
					bin.span,
					expected        = "Number.isNaN()",
					found           = "comparison with NaN",
					hint            = "use Number.isNaN() instead of comparing with NaN",
					has_fix         = has_fix,
					fix_span        = bin.span,
					fix_replacement = repl,
					fix_safety      = .Suggestion,
				)
			}
		}

		// Rule 8: `no-self-compare`
		if .No_Self_Compare in l.enabled {
			if _exprs_structurally_equal(bin.left, bin.right) {
				hint_str := "comparing a value to itself is always constant"
				if op == .Strict_Inequality || op == .Inequality {
					hint_str = "comparing a value to itself; use Number.isNaN() to check for NaN"
				}
				_emit_diag(
					l,
					.No_Self_Compare,
					bin.span,
					expected = "distinct operands",
					found    = "identical operands",
					hint     = hint_str,
				)
			}
		}
	}

	// Rule 6: `valid-typeof`
	if is_eq && (.Valid_Typeof in l.enabled) {
		_check_valid_typeof(l, bin)
	}

	// Rule 13: `no-unsafe-negation`
	if (op == .In || op == .Instanceof) && (.No_Unsafe_Negation in l.enabled) {
		// Check bin.left WITHOUT unwrapping parens so `(!a) in b` is allowed!
		if u, ok := bin.left.(^ast.Unary_Expr); ok && u != nil && u.op == .Logical_Not {
			has_fix := false
			repl := ""
			arg_src, a_ok := _src_slice(l, ast.expr_span(u.argument))
			rhs_src, r_ok := _src_slice(l, ast.expr_span(bin.right))
			if a_ok && r_ok && len(arg_src) > 0 && len(rhs_src) > 0 {
				op_mid := " in " if op == .In else " instanceof "
				if mid_rhs, m_ok := _scratch_concat3(l, op_mid, rhs_src, ")"); m_ok {
					if built, b_ok := _scratch_concat3(l, "!(", arg_src, mid_rhs); b_ok {
						has_fix = true
						repl = built
					}
				}
			}
			_emit_diag(
				l,
				.No_Unsafe_Negation,
				bin.span,
				expected        = "!(a in b)" if op == .In else "!(a instanceof B)",
				found           = "!a in b" if op == .In else "!a instanceof B",
				hint            = "unexpected negation of left operand; wrap the full relational expression in !(...)",
				has_fix         = has_fix,
				fix_span        = bin.span,
				fix_replacement = repl,
				fix_safety      = .Suggestion,
			)
		}
	}
}

@(private = "file")
_check_valid_typeof :: proc(l: ^_Linter, bin: ^ast.Binary_Expr) {
	left_u := ast.expr_without_parens(bin.left)
	right_u := ast.expr_without_parens(bin.right)

	lit_expr: ast.Expr = nil
	if u, ok := left_u.(^ast.Unary_Expr); ok && u != nil && u.op == .Typeof {
		lit_expr = right_u
	} else if u2, ok2 := right_u.(^ast.Unary_Expr); ok2 && u2 != nil && u2.op == .Typeof {
		lit_expr = left_u
	} else {
		return
	}

	str_val, is_str := _static_string_expr(lit_expr)
	if !is_str {
		return
	}
	if !is_valid_typeof_str(str_val) {
		_emit_diag(
			l,
			.Valid_Typeof,
			ast.expr_span(lit_expr),
			expected = "valid typeof string",
			found    = str_val,
			hint     = "invalid typeof comparison value",
		)
	}
}

@(private = "file", require_results)
_is_neg_zero :: proc "contextless" (expr: ast.Expr) -> bool {
	u, ok := ast.expr_without_parens(expr).(^ast.Unary_Expr)
	if !ok || u == nil || u.op != .Unary_Negation {
		return false
	}
	num, is_num := ast.expr_without_parens(u.argument).(^ast.Numeric_Literal)
	if !is_num || num == nil {
		return false
	}
	return num.value == 0 && !math.is_nan(num.value)
}

@(private = "package", require_results)
_is_nan_expr :: proc "contextless" (expr: ast.Expr) -> bool {
	e := ast.expr_without_parens(expr)
	#partial switch v in e {
	case ^ast.Ident_Ref:
		return v != nil && v.name == "NaN"
	case ^ast.Static_Member_Expr:
		if v == nil || v.property.name != "NaN" {
			return false
		}
		if obj, ok := ast.expr_without_parens(v.object).(^ast.Ident_Ref); ok && obj != nil {
			return obj.name == "Number"
		}
	}
	return false
}

// =============================================================================
// Rule 7: `no-self-assign` (X10007)
// =============================================================================

@(private = "package")
_check_no_self_assign :: proc(l: ^_Linter, assign: ^ast.Assignment_Expr) {
	if !(.No_Self_Assign in l.enabled) || assign == nil || assign.op != .Assign {
		return
	}
	_check_self_assign_pair(l, assign.left, assign.right, assign.span)
}

@(private = "file")
_check_self_assign_pair :: proc(l: ^_Linter, target: ast.Assign_Target, right: ast.Expr, report_span: sp.Span) {
	rhs := ast.expr_without_parens(right)
	#partial switch t in target {
	case ^ast.Ident_Ref:
		if t != nil {
			if r_id, ok := rhs.(^ast.Ident_Ref); ok && r_id != nil && t.name == r_id.name {
				_emit_diag(
					l,
					.No_Self_Assign,
					report_span,
					found = t.name,
					hint  = "self-assignment has no effect",
				)
			}
		}
	case ^ast.Static_Member_Expr:
		if t != nil && _static_member_equal_expr(t, rhs) {
			_emit_diag(
				l,
				.No_Self_Assign,
				report_span,
				hint = "self-assignment of property has no effect",
			)
		}
	case ^ast.Computed_Member_Expr:
		if t != nil {
			if r_cm, ok := rhs.(^ast.Computed_Member_Expr); ok && r_cm != nil {
				if _is_pure_literal_key(t.expression) &&
					_exprs_structurally_equal(t.object, r_cm.object) &&
					_exprs_structurally_equal(t.expression, r_cm.expression) {
					_emit_diag(
						l,
						.No_Self_Assign,
						report_span,
						hint = "self-assignment of computed property has no effect",
					)
				}
			}
		}
	case ^ast.Array_Assign_Target:
		if t == nil {
			return
		}
		r_arr, ok := rhs.(^ast.Array_Expr)
		if !ok || r_arr == nil {
			return
		}
		n := min(len(t.elements), len(r_arr.elements))
		for i in 0 ..< n {
			// Skip if RHS has a spread before or at i.
			if _, is_spread := r_arr.elements[i].(^ast.Spread_Element); is_spread {
				break
			}
			r_elem_expr, is_expr := ast.array_elem_as_expr(r_arr.elements[i])
			if !is_expr {
				continue
			}
			if lhs_target, is_t := t.elements[i].(ast.Assign_Target); is_t {
				_check_self_assign_pair(l, lhs_target, r_elem_expr, ast.assign_target_span(lhs_target))
			}
		}
	case ^ast.Object_Assign_Target:
		if t == nil {
			return
		}
		r_obj, ok := rhs.(^ast.Object_Expr)
		if !ok || r_obj == nil {
			return
		}
		for prop in t.properties {
			switch p in prop {
			case ^ast.Assign_Target_Property_Ident:
				if p == nil || p.binding == nil || p.init != nil {
					continue
				}
				if val, found := _find_object_prop_value(r_obj, p.binding.name); found {
					_check_self_assign_pair(l, p.binding, val, p.span)
				}
			case ^ast.Assign_Target_Property_Property:
				if p == nil {
					continue
				}
				key_name, k_ok := ecmascript.prop_name(p.name, p.computed)
				if !k_ok {
					continue
				}
				if val, found := _find_object_prop_value(r_obj, key_name); found {
					if lhs_target, is_t := p.binding.(ast.Assign_Target); is_t {
						_check_self_assign_pair(l, lhs_target, val, p.span)
					}
				}
			}
		}
	}
}

@(private = "file", require_results)
_find_object_prop_value :: proc "contextless" (obj: ^ast.Object_Expr, key_name: string) -> (ast.Expr, bool) {
	// Walk backwards to get last definition; stop at spread since spread could override.
	for i := len(obj.properties) - 1; i >= 0; i -= 1 {
		switch p in obj.properties[i] {
		case ^ast.Spread_Element:
			return nil, false
		case ^ast.Object_Property:
			if p == nil || p.kind != .Init {
				continue
			}
			k, ok := ecmascript.prop_name(ast.object_property_key(p), .Computed in p.flags)
			if ok && k == key_name {
				return p.value, true
			}
		case ^ast.Object_Method_Property:
			if p == nil {
				continue
			}
			k, ok := ecmascript.prop_name(p.key, .Computed in p.flags)
			if ok && k == key_name {
				return nil, false
			}
		}
	}
	return nil, false
}

@(private = "file", require_results)
_is_pure_literal_key :: proc "contextless" (e: ast.Expr) -> bool {
	#partial switch _ in ast.expr_without_parens(e) {
	case ^ast.String_Literal, ^ast.Numeric_Literal, ^ast.BigInt_Literal, ^ast.Boolean_Literal:
		return true
	}
	return false
}

@(private = "file", require_results)
_static_member_equal_expr :: proc "contextless" (lhs: ^ast.Static_Member_Expr, rhs: ast.Expr) -> bool {
	r_sm, ok := ast.expr_without_parens(rhs).(^ast.Static_Member_Expr)
	if !ok || r_sm == nil {
		return false
	}
	if lhs.property.name != r_sm.property.name {
		return false
	}
	return _is_pure_member_base_equal(lhs.object, r_sm.object)
}

@(private = "file", require_results)
_is_pure_member_base_equal :: proc "contextless" (a, b: ast.Expr) -> bool {
	au := ast.expr_without_parens(a)
	bu := ast.expr_without_parens(b)
	#partial switch va in au {
	case ^ast.Ident_Ref:
		if vb, ok := bu.(^ast.Ident_Ref); ok && va != nil && vb != nil {
			return va.name == vb.name
		}
	case ^ast.This_Expr:
		_, ok := bu.(^ast.This_Expr)
		return ok
	case ^ast.Static_Member_Expr:
		if vb, ok := bu.(^ast.Static_Member_Expr); ok && va != nil && vb != nil {
			return va.property.name == vb.property.name && _is_pure_member_base_equal(va.object, vb.object)
		}
	}
	return false
}

// Conservative pure structural equality for `no-self-compare`, `no-dupe-case`, and `no-self-assign`.
@(private = "package", require_results)
_exprs_structurally_equal :: proc "contextless" (a, b: ast.Expr) -> bool {
	au := ast.expr_without_parens(a)
	bu := ast.expr_without_parens(b)
	if au == nil || bu == nil {
		return false
	}
	#partial switch va in au {
	case ^ast.Ident_Ref:
		vb, ok := bu.(^ast.Ident_Ref)
		return ok && va != nil && vb != nil && va.name == vb.name
	case ^ast.This_Expr:
		_, ok := bu.(^ast.This_Expr)
		return ok
	case ^ast.Null_Literal:
		_, ok := bu.(^ast.Null_Literal)
		return ok
	case ^ast.Boolean_Literal:
		vb, ok := bu.(^ast.Boolean_Literal)
		return ok && va != nil && vb != nil && va.value == vb.value
	case ^ast.Numeric_Literal:
		vb, ok := bu.(^ast.Numeric_Literal)
		return ok && va != nil && vb != nil && va.value == vb.value && !math.is_nan(va.value)
	case ^ast.BigInt_Literal:
		vb, ok := bu.(^ast.BigInt_Literal)
		return ok && va != nil && vb != nil && va.raw == vb.raw
	case ^ast.String_Literal:
		vb, ok := bu.(^ast.String_Literal)
		if !ok || va == nil || vb == nil {
			return false
		}
		sa, oka := _string_lit_value(va)
		sb, okb := _string_lit_value(vb)
		if oka && okb {
			return sa == sb
		}
		return va.raw == vb.raw
	case ^ast.Template_Literal:
		vb, ok := bu.(^ast.Template_Literal)
		if !ok || va == nil || vb == nil || len(va.expressions) != 0 || len(vb.expressions) != 0 {
			return false
		}
		sa, oka := _static_string_expr(au)
		sb, okb := _static_string_expr(bu)
		return oka && okb && sa == sb
	case ^ast.Static_Member_Expr:
		vb, ok := bu.(^ast.Static_Member_Expr)
		return ok && va != nil && vb != nil && va.optional == vb.optional &&
			va.property.name == vb.property.name && _exprs_structurally_equal(va.object, vb.object)
	case ^ast.Computed_Member_Expr:
		vb, ok := bu.(^ast.Computed_Member_Expr)
		return ok && va != nil && vb != nil && va.optional == vb.optional &&
			_exprs_structurally_equal(va.object, vb.object) &&
			_exprs_structurally_equal(va.expression, vb.expression)
	case ^ast.Private_Field_Expr:
		vb, ok := bu.(^ast.Private_Field_Expr)
		return ok && va != nil && vb != nil && va.field != nil && vb.field != nil &&
			va.field.name == vb.field.name && _exprs_structurally_equal(va.object, vb.object)
	case ^ast.Unary_Expr:
		vb, ok := bu.(^ast.Unary_Expr)
		return ok && va != nil && vb != nil && va.op == vb.op && va.op != .Delete &&
			_exprs_structurally_equal(va.argument, vb.argument)
	case ^ast.Binary_Expr:
		vb, ok := bu.(^ast.Binary_Expr)
		return ok && va != nil && vb != nil && va.op == vb.op &&
			_exprs_structurally_equal(va.left, vb.left) && _exprs_structurally_equal(va.right, vb.right)
	}
	return false
}

// =============================================================================
// Rule 9: `no-dupe-keys` (X10009)
// =============================================================================

@(private = "file")
_Seen_Key :: struct {
	name: string,
	kind: ast.Property_Kind,
}

@(private = "package")
_check_no_dupe_keys :: proc(l: ^_Linter, obj: ^ast.Object_Expr) {
	if !(.No_Dupe_Keys in l.enabled) || obj == nil || len(obj.properties) < 2 {
		return
	}

	inline_seen: [16]_Seen_Key = ---
	inline_len := 0
	overflow_seen: [dynamic]_Seen_Key
	use_overflow := false

	for prop in obj.properties {
		key_name: string
		key_span: sp.Span
		prop_kind: ast.Property_Kind
		has_key := false

		switch p in prop {
		case ^ast.Object_Property:
			if p == nil {
				continue
			}
			k := ast.object_property_key(p)
			if kn, ok := ecmascript.prop_name(k, .Computed in p.flags); ok {
				key_name = kn
				key_span = ast.property_key_span(k)
				prop_kind = p.kind
				has_key = true
			}
		case ^ast.Object_Method_Property:
			if p == nil {
				continue
			}
			if kn, ok := ecmascript.prop_name(p.key, .Computed in p.flags); ok {
				key_name = kn
				key_span = ast.property_key_span(p.key)
				prop_kind = p.kind
				has_key = true
			}
		case ^ast.Spread_Element:
			continue
		}

		if !has_key {
			continue
		}

		seen_slice := overflow_seen[:] if use_overflow else inline_seen[:inline_len]
		is_dupe := false
		for entry in seen_slice {
			if entry.name != key_name {
				continue
			}
			// FP GUARD: Allow matching `get x()` + `set x(v)` pair.
			if (entry.kind == .Get && prop_kind == .Set) || (entry.kind == .Set && prop_kind == .Get) {
				continue
			}
			is_dupe = true
			break
		}

		if is_dupe {
			_emit_diag(
				l,
				.No_Dupe_Keys,
				key_span,
				expected = "unique property key",
				found    = key_name,
				hint     = "duplicate property key in object literal",
			)
		} else {
			entry := _Seen_Key{name = key_name, kind = prop_kind}
			if !use_overflow {
				if inline_len < len(inline_seen) {
					#no_bounds_check inline_seen[inline_len] = entry
					inline_len += 1
				} else {
					overflow_seen = make([dynamic]_Seen_Key, inline_len, max(len(obj.properties), 32), l.work_alloc)
					copy(overflow_seen[:], inline_seen[:inline_len])
					_, _ = append(&overflow_seen, entry)
					use_overflow = true
				}
			} else {
				_, _ = append(&overflow_seen, entry)
			}
		}
	}
}

// =============================================================================
// Rule 10: `no-dupe-case` (X10010)
// Rule 11: `no-fallthrough` (X10011)
// Also handles `use-isnan` for `switch (NaN)` / `case NaN:`
// =============================================================================

@(private = "package")
_check_switch_correctness :: proc(l: ^_Linter, sw: ^ast.Switch_Stmt) {
	if sw == nil {
		return
	}

	// Rule 5 (`use-isnan`): `switch (NaN)` and `case NaN:`
	if .Use_Isnan in l.enabled {
		if _is_nan_expr(sw.discriminant) {
			_emit_diag(
				l,
				.Use_Isnan,
				ast.expr_span(sw.discriminant),
				expected = "Number.isNaN()",
				found    = "switch (NaN)",
				hint     = "switch on NaN never matches any case; use Number.isNaN()",
			)
		}
		for c in sw.cases {
			if c != nil && c.test != nil && _is_nan_expr(c.test) {
				_emit_diag(
					l,
					.Use_Isnan,
					ast.expr_span(c.test),
					expected = "Number.isNaN()",
					found    = "case NaN",
					hint     = "case NaN will never match; use Number.isNaN()",
				)
			}
		}
	}

	// Rule 10: `no-dupe-case`
	if (.No_Dupe_Case in l.enabled) && len(sw.cases) >= 2 {
		for i in 1 ..< len(sw.cases) {
			ci := sw.cases[i]
			if ci == nil || ci.test == nil {
				continue
			}
			for j in 0 ..< i {
				cj := sw.cases[j]
				if cj == nil || cj.test == nil {
					continue
				}
				if _exprs_structurally_equal(cj.test, ci.test) {
					_emit_diag(
						l,
						.No_Dupe_Case,
						ast.expr_span(ci.test),
						expected = "unique switch case",
						found    = "duplicate case test",
						hint     = "duplicate case clause in switch statement",
					)
					break
				}
			}
		}
	}

	// Rule 11: `no-fallthrough`
	if (.No_Fallthrough in l.enabled) && len(sw.cases) >= 2 {
		for i in 0 ..< len(sw.cases) - 1 {
			cur := sw.cases[i]
			next := sw.cases[i + 1]
			if cur == nil || next == nil {
				continue
			}
			// FP GUARD: Empty stacked cases (`case 1: case 2: ...`) are ALWAYS allowed.
			if len(cur.consequent) == 0 {
				continue
			}
			if _stmt_list_terminates(cur.consequent) {
				continue
			}
			// Check for intentional fallthrough comment between last statement and next case.
			// If the case body is a Block_Stmt (`case 1: { doA(); // falls through }`), scan
			// starting from the last inner statement so comments inside the block are recognized.
			last_stmt := cur.consequent[len(cur.consequent) - 1]
			last_end := ast.stmt_span(last_stmt).end
			if blk, is_blk := last_stmt.(^ast.Block_Stmt); is_blk && blk != nil && len(blk.body) > 0 {
				last_end = ast.stmt_span(blk.body[len(blk.body) - 1]).end
			}
			if _has_fallthrough_comment(l, last_end, next.span.start) {
				continue
			}
			_emit_diag(
				l,
				.No_Fallthrough,
				next.span,
				expected = "break, return, throw, or fallthrough comment",
				found    = "switch case fallthrough",
				hint     = "unintentional fallthrough from previous switch case",
			)
		}
	}
}

@(private = "file", require_results)
_has_fallthrough_comment :: proc "contextless" (l: ^_Linter, start_host, end_host: u32) -> bool {
	local_s, ok1 := sp.unshift(sp.from_bounds(start_host, end_host), l.prog_base)
	if !ok1 || !sp.is_valid(local_s) || uint(local_s.end) > uint(len(l.src)) {
		return false
	}
	region := l.src[local_s.start:local_s.end]
	n := len(region)
	i := 0
	for i + 1 < n {
		if region[i] == '/' && region[i + 1] == '/' {
			c_start := i + 2
			i = c_start
			for i < n && region[i] != '\n' && region[i] != '\r' {
				i += 1
			}
			if _comment_is_fallthrough(region[c_start:i]) {
				return true
			}
		} else if region[i] == '/' && region[i + 1] == '*' {
			c_start := i + 2
			i = c_start
			for i + 1 < n && !(region[i] == '*' && region[i + 1] == '/') {
				i += 1
			}
			c_end := i
			if i + 1 < n {
				i += 2
			}
			if _comment_is_fallthrough(region[c_start:c_end]) {
				return true
			}
		} else {
			i += 1
		}
	}
	return false
}

// Match `falls through`, `fall through`, `fallthrough`, `falls-through`, `fall-through` (case-insensitive).
@(private = "file", require_results)
_comment_is_fallthrough :: proc "contextless" (text: string) -> bool {
	n := len(text)
	for i := 0; i + 4 <= n; i += 1 {
		if _ascii_lower_byte(text[i]) == 'f' &&
			_ascii_lower_byte(text[i + 1]) == 'a' &&
			_ascii_lower_byte(text[i + 2]) == 'l' &&
			_ascii_lower_byte(text[i + 3]) == 'l' {
			j := i + 4
			if j < n && _ascii_lower_byte(text[j]) == 's' {
				j += 1
			}
			for j < n && (text[j] == ' ' || text[j] == '\t' || text[j] == '-' || text[j] == '_') {
				j += 1
			}
			if j + 7 <= n &&
				_ascii_lower_byte(text[j]) == 't' &&
				_ascii_lower_byte(text[j + 1]) == 'h' &&
				_ascii_lower_byte(text[j + 2]) == 'r' &&
				_ascii_lower_byte(text[j + 3]) == 'o' &&
				_ascii_lower_byte(text[j + 4]) == 'u' &&
				_ascii_lower_byte(text[j + 5]) == 'g' &&
				_ascii_lower_byte(text[j + 6]) == 'h' {
				return true
			}
		}
	}
	return false
}

// =============================================================================
// Rule 12: `no-unsafe-finally` (X10012)
// =============================================================================

@(private = "package")
_check_unsafe_finally_return_or_throw :: proc(l: ^_Linter, span: sp.Span, kind_str: string) {
	if l.finally_depth == 0 || !(.No_Unsafe_Finally in l.enabled) {
		return
	}
	for i := l.ctrl_len - 1; i >= 0; i -= 1 {
		#partial switch l.ctrl_stack[i].kind {
		case .Function_Sync, .Function_Async:
			return
		case .Finally:
			_emit_diag(
				l,
				.No_Unsafe_Finally,
				span,
				found = kind_str,
				hint  = "unsafe control flow inside finally block overrides try/catch completion",
			)
			return
		}
	}
}

@(private = "package")
_check_unsafe_finally_break_or_continue :: proc(
	l: ^_Linter,
	span: sp.Span,
	label: ^ast.Label_Ident,
	is_break: bool,
) {
	if l.finally_depth == 0 || !(.No_Unsafe_Finally in l.enabled) {
		return
	}
	has_label := label != nil && len(label.name) > 0
	for i := l.ctrl_len - 1; i >= 0; i -= 1 {
		frame := &l.ctrl_stack[i]
		switch frame.kind {
		case .Function_Sync, .Function_Async:
			return
		case .Loop:
			if !has_label {
				return
			}
		case .Switch:
			if is_break && !has_label {
				return
			}
		case .Label:
			if has_label && frame.label_name == label.name {
				return
			}
		case .Finally:
			_emit_diag(
				l,
				.No_Unsafe_Finally,
				span,
				found = "break" if is_break else "continue",
				hint  = "unsafe jump targeting outside finally block",
			)
			return
		}
	}
}

// =============================================================================
// Rule 14: `no-async-promise-executor` (X10014)
// =============================================================================

@(private = "package")
_check_async_promise_executor :: proc(l: ^_Linter, new_expr: ^ast.New_Expr) {
	if !(.No_Async_Promise_Executor in l.enabled) || new_expr == nil || len(new_expr.arguments) == 0 {
		return
	}
	callee, ok := ast.expr_without_parens(new_expr.callee).(^ast.Ident_Ref)
	if !ok || callee == nil || callee.name != "Promise" {
		return
	}
	arg0, is_expr := ast.argument_as_expr(new_expr.arguments[0])
	if !is_expr {
		return
	}
	exec := ast.expr_without_parens(arg0)
	is_async := false
	exec_span := ast.expr_span(exec)
	#partial switch f in exec {
	case ^ast.Function_Node:
		is_async = f != nil && (.Async in f.flags)
	case ^ast.Arrow_Function_Expr:
		is_async = f != nil && (.Async in f.flags)
	}
	if is_async {
		_emit_diag(
			l,
			.No_Async_Promise_Executor,
			exec_span,
			expected = "synchronous Promise executor",
			found    = "async function",
			hint     = "Promise executor functions should not be async",
		)
	}
}

// =============================================================================
// Rule 15: `no-cond-assign` (X10015)
// =============================================================================

@(private = "package")
_check_cond_assign :: proc(l: ^_Linter, test: ast.Expr, is_ternary: bool) {
	if !(.No_Cond_Assign in l.enabled) || test == nil {
		return
	}
	if assign, ok := test.(^ast.Assignment_Expr); ok && assign != nil {
		_emit_diag(
			l,
			.No_Cond_Assign,
			assign.span,
			expected = "comparison",
			found    = "assignment",
			hint     = "unexpected assignment in conditional; wrap in extra parens ((a = b)) if intentional",
		)
		return
	}
	// In ternary `(a = b) ? c : d`, a single pair of parens is syntactically required for `=`,
	// so flag single-paren while allowing double-paren `((a = b)) ? c : d`.
	if is_ternary {
		if p1, ok1 := test.(^ast.Paren_Expr); ok1 && p1 != nil {
			if assign, ok2 := p1.expression.(^ast.Assignment_Expr); ok2 && assign != nil {
				_emit_diag(
					l,
					.No_Cond_Assign,
					assign.span,
					expected = "comparison",
					found    = "assignment",
					hint     = "unexpected assignment in ternary condition; wrap in double parens ((a = b)) if intentional",
				)
			}
		}
	}
}

// =============================================================================
// Rule 16: `no-empty-character-class` (X10016)
// =============================================================================

@(private = "package")
_check_empty_char_class :: proc(l: ^_Linter, pattern: string, report_span: sp.Span) {
	if !(.No_Empty_Character_Class in l.enabled) || len(pattern) < 2 {
		return
	}
	if _pattern_has_empty_char_class(pattern) {
		_emit_diag(
			l,
			.No_Empty_Character_Class,
			report_span,
			expected = "non-empty character class",
			found    = "[]",
			hint     = "empty character class [] in regular expression never matches",
		)
	}
}

@(private = "file", require_results)
_pattern_has_empty_char_class :: proc "contextless" (pattern: string) -> bool {
	n := len(pattern)
	in_class := false
	class_len := 0
	i := 0
	for i < n {
		b := pattern[i]
		if b == '\\' {
			// Escaped character: skip next byte safely.
			if in_class {
				class_len += 1
			}
			i += 2
			continue
		}
		if !in_class {
			if b == '[' {
				in_class = true
				class_len = 0
			}
		} else {
			if b == ']' {
				if class_len == 0 {
					return true
				}
				in_class = false
			} else {
				class_len += 1
			}
		}
		i += 1
	}
	return false
}

// =============================================================================
// Rule 17: `no-invalid-remove-event-listener` (X10017)
// =============================================================================

@(private = "package")
_check_invalid_remove_event_listener :: proc(l: ^_Linter, call: ^ast.Call_Expr) {
	if !(.No_Invalid_Remove_Event_Listener in l.enabled) || call == nil || len(call.arguments) < 2 {
		return
	}
	callee := ast.expr_without_parens(call.callee)
	is_remove := false
	#partial switch c in callee {
	case ^ast.Static_Member_Expr:
		is_remove = c != nil && c.property.name == "removeEventListener"
	case ^ast.Computed_Member_Expr:
		if c != nil {
			if name, ok := _static_string_expr(c.expression); ok && name == "removeEventListener" {
				is_remove = true
			}
		}
	case ^ast.Ident_Ref:
		is_remove = c != nil && c.name == "removeEventListener"
	}
	if !is_remove {
		return
	}

	arg1, is_expr := ast.argument_as_expr(call.arguments[1])
	if !is_expr {
		return
	}
	cb := ast.expr_without_parens(arg1)
	found_desc := ""
	#partial switch f in cb {
	case ^ast.Arrow_Function_Expr:
		if f != nil {
			found_desc = "inline arrow function"
		}
	case ^ast.Function_Node:
		if f != nil {
			found_desc = "inline function expression"
		}
	case ^ast.Call_Expr:
		if f != nil && _is_bind_call(f) {
			found_desc = ".bind() call"
		}
	}
	if len(found_desc) == 0 {
		return
	}

	_emit_diag(
		l,
		.No_Invalid_Remove_Event_Listener,
		ast.expr_span(arg1),
		expected = "stored listener function reference",
		found    = found_desc,
		hint     = "removeEventListener() with a fresh function or .bind() reference never matches the registered listener",
	)
}

@(private = "file", require_results)
_is_bind_call :: proc "contextless" (call: ^ast.Call_Expr) -> bool {
	callee := ast.expr_without_parens(call.callee)
	#partial switch c in callee {
	case ^ast.Static_Member_Expr:
		return c != nil && c.property.name == "bind"
	case ^ast.Computed_Member_Expr:
		if c != nil {
			if name, ok := _static_string_expr(c.expression); ok {
				return name == "bind"
			}
		}
	}
	return false
}

// =============================================================================
// Rule 18: `throw-new-error` (X10018)
// =============================================================================

@(private = "package")
_check_throw_new_error :: proc(l: ^_Linter, stmt: ^ast.Throw_Stmt) {
	if !(.Throw_New_Error in l.enabled) || stmt == nil || stmt.argument == nil {
		return
	}
	arg := ast.expr_without_parens(stmt.argument)
	call, ok := arg.(^ast.Call_Expr)
	if !ok || call == nil || call.optional {
		return
	}

	ctor_name := ""
	callee_u := ast.expr_without_parens(call.callee)
	#partial switch c in callee_u {
	case ^ast.Ident_Ref:
		if c == nil || !is_builtin_error_ctor(c.name) {
			return
		}
		// FP GUARD: Skip if locally shadowed by a custom variable/function in scope (ignoring synthetic host globals).
		if _is_locally_bound_ident(l, c) {
			return
		}
		ctor_name = c.name
	case ^ast.Static_Member_Expr:
		if c == nil || c.optional || !is_builtin_error_ctor(c.property.name) {
			return
		}
		obj, is_id := ast.expr_without_parens(c.object).(^ast.Ident_Ref)
		if !is_id || obj == nil || obj.name != "globalThis" {
			return
		}
		ctor_name = c.property.name
	case:
		return
	}

	callee_span := ast.expr_span(call.callee)
	has_fix := sp.is_valid(callee_span)
	fix_span := sp.empty_at(callee_span.start) if has_fix else sp.SPAN_NONE
	fix_repl := " new " if (has_fix && _needs_leading_space_before(l, callee_span)) else "new "

	_emit_diag(
		l,
		.Throw_New_Error,
		call.span,
		expected        = "new Error(...)",
		found           = ctor_name,
		hint            = "use the new operator when throwing a built-in Error constructor",
		has_fix         = has_fix,
		fix_span        = fix_span,
		fix_replacement = fix_repl,
		fix_safety      = .Safe,
	)
}

@(private = "file", require_results)
_needs_leading_space_before :: proc "contextless" (l: ^_Linter, s: sp.Span) -> bool {
	local, ok := sp.unshift(s, l.prog_base)
	if !ok || local.start == 0 || uint(local.start) > uint(len(l.src)) {
		return false
	}
	b := l.src[local.start - 1]
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '_' || b == '$' || b >= 0x80
}

@(private = "file", require_results)
_has_comment_in_span :: proc "contextless" (l: ^_Linter, s: sp.Span) -> bool {
	local, ok := sp.unshift(s, l.prog_base)
	if !ok || !sp.is_valid(local) {
		return false
	}
	return _has_comment_in_range(l.src, local.start, local.end)
}
