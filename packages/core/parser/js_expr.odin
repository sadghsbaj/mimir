#+vet explicit-allocators
#+private
package parser

import "base:intrinsics"
import "base:runtime"
import "mimir:ast"
import "mimir:diag"
import "mimir:lexer"
import "mimir:regex"
import sp "mimir:span"
import "mimir:str"
import "mimir:syntax"

// Push `d` as fatal in Fail_Fast mode or non-fatal in Sync_Statements mode, returning its diag index.
_fail_or_error :: proc "contextless" (p: ^Parser, d: diag.Diagnostic) -> u32 {
	if p.opts.recovery_mode == .Fail_Fast {
		set_fatal_error(p, d)
		return u32(p.fatal_diag_pos)
	}
	return error_push(p, d)
}

// =============================================================================
// Top-level Expression & Assignment Grammar
// =============================================================================

// Parse an ECMAScript Expression (AssignmentExpression or comma-separated Sequence_Expr).
// Clears `.Decorator` context on entry.
@(require_results)
parse_expr :: proc "contextless" (p: ^Parser) -> ast.Expr {
	prev_ctx := ctx_with(p, {}, {.Decorator, .Disallow_Arrow_Return_Type, .Disallow_As_Expr})
	defer ctx_restore(p, prev_ctx)

	start := cur_start(p)
	first := parse_assignment_expression_or_higher(p)
	if !at(p, .Comma) || has_fatal_error(p) {
		return first
	}
	return parse_sequence_expr_rest(p, start, first)
}

@(require_results)
parse_sequence_expr_rest :: #force_no_inline proc "contextless" (p: ^Parser, start: u32, first: ast.Expr) -> ast.Expr {
	exprs: Small_Buf(ast.Expr, 4) = ---
	small_buf_init(&exprs)
	small_buf_push(&exprs, first, p)

	for eat(p, .Comma) && !has_fatal_error(p) {
		small_buf_push(&exprs, parse_assignment_expression_or_higher(p), p)
	}

	slice := small_buf_finish(p, &exprs)
	last_span := ast.expr_span(slice[len(slice) - 1])
	seq_span := span_enclosing(end_span(p, start), ast.expr_span(first), last_span)
	return alloc_node(
		p,
		ast.Sequence_Expr{
			span        = seq_span,
			expressions = slice,
		},
		.Sequence_Expr,
	)
}

// Compile-time 256-byte LUT classifying leading tokens of AssignmentExpression fast paths.
@(private = "file")
_Assign_Start_Kind :: enum u8 {
	Slow = 0,
	Str  = 1,
	Num  = 2,
	This = 3,
	Bool = 4,
	Null = 5,
}

@(private = "file", rodata)
_ASSIGN_START_LUT := [256]_Assign_Start_Kind{
	u8(lexer.Token_Kind.Str)     = .Str,
	u8(lexer.Token_Kind.Decimal) = .Num,
	u8(lexer.Token_Kind.Float)   = .Num,
	u8(lexer.Token_Kind.Binary)  = .Num,
	u8(lexer.Token_Kind.Octal)   = .Num,
	u8(lexer.Token_Kind.Hex)     = .Num,
	u8(lexer.Token_Kind.Pos_Exp) = .Num,
	u8(lexer.Token_Kind.Neg_Exp) = .Num,
	u8(lexer.Token_Kind.This)    = .This,
	u8(lexer.Token_Kind.True)    = .Bool,
	u8(lexer.Token_Kind.False)   = .Bool,
	u8(lexer.Token_Kind.Null)    = .Null,
}

// Compile-time 256-byte LUT for tokens that continue after a binary expression (`=>`, `?`, assignment ops).
@(private = "file", rodata)
_AFTER_BINARY_LUT := [256]bool{
	u8(lexer.Token_Kind.Arrow)           = true,
	u8(lexer.Token_Kind.Question)        = true,
	u8(lexer.Token_Kind.Eq)              = true,
	u8(lexer.Token_Kind.Plus_Eq)         = true,
	u8(lexer.Token_Kind.Minus_Eq)        = true,
	u8(lexer.Token_Kind.Star_Eq)         = true,
	u8(lexer.Token_Kind.Slash_Eq)        = true,
	u8(lexer.Token_Kind.Percent_Eq)      = true,
	u8(lexer.Token_Kind.Star2_Eq)        = true,
	u8(lexer.Token_Kind.Shift_Left_Eq)   = true,
	u8(lexer.Token_Kind.Shift_Right_Eq)  = true,
	u8(lexer.Token_Kind.Shift_Right3_Eq) = true,
	u8(lexer.Token_Kind.Pipe_Eq)         = true,
	u8(lexer.Token_Kind.Caret_Eq)        = true,
	u8(lexer.Token_Kind.Amp_Eq)          = true,
	u8(lexer.Token_Kind.Pipe2_Eq)        = true,
	u8(lexer.Token_Kind.Amp2_Eq)         = true,
	u8(lexer.Token_Kind.Question2_Eq)    = true,
}

@(private = "file", cold, require_results)
_enclose_expr_span_cold :: #force_no_inline proc "contextless" (base: sp.Span, e: ast.Expr) -> sp.Span {
	return span_enclosing(base, ast.expr_span(e))
}

@(private = "file", cold, require_results)
_enclose_binary_span_cold :: #force_no_inline proc "contextless" (base: sp.Span, lhs, rhs: ast.Expr) -> sp.Span {
	return span_enclosing(base, ast.expr_span(lhs), ast.expr_span(rhs))
}

// Compile-time LUT of follow tokens that guarantee a primary leaf expression cannot continue
// into member/call/template/postfix/binary/conditional/arrow/assignment expressions.
@(private = "file", rodata)
_LEAF_EXPR_STOP_LUT := [256]bool{
	u8(lexer.Token_Kind.Comma)     = true,
	u8(lexer.Token_Kind.R_Paren)   = true,
	u8(lexer.Token_Kind.R_Brack)   = true,
	u8(lexer.Token_Kind.R_Curly)   = true,
	u8(lexer.Token_Kind.Semicolon) = true,
	u8(lexer.Token_Kind.Colon)     = true,
	u8(lexer.Token_Kind.Eof)       = true,
	u8(lexer.Token_Kind.Host_Stop) = true,
}

// Dense LeftHandSideExpression continuation action tags (0 = Exit, 1..=5 = JS/TS, 6..=7 = TS-only).
@(private = "file")
_Lhs_Action :: enum u8 {
	Exit         = 0,
	Dot          = 1,
	L_Paren      = 2,
	L_Brack      = 3,
	Question_Dot = 4,
	Template     = 5,
	Bang         = 6,
	L_Angle      = 7,
}

// Compile-time 256-byte LUT mapping follow Token_Kind to dense _Lhs_Action (replaces both
// pre-check LUT and 74-wide sparse switch in `parse_lhs_expression_rest`).
@(private = "file", rodata)
_LHS_ACTION_LUT := [256]_Lhs_Action{
	u8(lexer.Token_Kind.Dot)             = .Dot,
	u8(lexer.Token_Kind.L_Paren)         = .L_Paren,
	u8(lexer.Token_Kind.L_Brack)         = .L_Brack,
	u8(lexer.Token_Kind.Question_Dot)    = .Question_Dot,
	u8(lexer.Token_Kind.No_Sub_Template) = .Template,
	u8(lexer.Token_Kind.Template_Head)   = .Template,
	u8(lexer.Token_Kind.Bang)            = .Bang,
	u8(lexer.Token_Kind.L_Angle)         = .L_Angle,
	u8(lexer.Token_Kind.Shift_Left)      = .L_Angle,
}

#assert(u8(syntax.Precedence.Nullish_Coalescing) == 6)
#assert(u8(syntax.Precedence.Logical_Or) == 7)
#assert(u8(syntax.Precedence.Logical_And) == 8)

// Branchless 3-byte LUT mapping logical precedence (6..=8) to syntax.Logical_Op.
@(private = "file", rodata)
_PREC_TO_LOGICAL_OP := [3]syntax.Logical_Op{
	0 = .Coalesce, // Precedence.Nullish_Coalescing (6)
	1 = .Or,       // Precedence.Logical_Or (7)
	2 = .And,      // Precedence.Logical_And (8)
}

// Direct in-place uninit constructor for Logical_Expr (matches alloc_binary_expr).
@(private = "file", require_results)
_alloc_logical_expr :: #force_inline proc "contextless" (
	p: ^Parser,
	span: sp.Span,
	op: syntax.Logical_Op,
	left, right: ast.Expr,
) -> ^ast.Logical_Expr #no_bounds_check {
	#assert(size_of(ast.Logical_Expr) == 48)
	node := &alloc_uninit_slice_1(p, ast.Logical_Expr)[0]
	node.span = span
	node.id = next_id(p)
	node.op = op
	node._pad = {}
	node.left = left
	node.right = right
	p.present_kinds += {.Logical_Expr}
	return node
}

// Compile-time 256-byte LUT mapping binary operator Token_Kind (prec > .Logical_And) to syntax.Binary_Op.
@(private = "file", rodata)
_BINARY_OP_LUT := [256]syntax.Binary_Op{
	u8(lexer.Token_Kind.Eq2)          = .Equality,
	u8(lexer.Token_Kind.Neq)          = .Inequality,
	u8(lexer.Token_Kind.Eq3)          = .Strict_Equality,
	u8(lexer.Token_Kind.Neq2)         = .Strict_Inequality,
	u8(lexer.Token_Kind.L_Angle)      = .Less_Than,
	u8(lexer.Token_Kind.Lt_Eq)        = .Less_Equal_Than,
	u8(lexer.Token_Kind.R_Angle)      = .Greater_Than,
	u8(lexer.Token_Kind.Gt_Eq)        = .Greater_Equal_Than,
	u8(lexer.Token_Kind.Plus)         = .Addition,
	u8(lexer.Token_Kind.Minus)        = .Subtraction,
	u8(lexer.Token_Kind.Star)         = .Multiplication,
	u8(lexer.Token_Kind.Slash)        = .Division,
	u8(lexer.Token_Kind.Percent)      = .Remainder,
	u8(lexer.Token_Kind.Star2)        = .Exponential,
	u8(lexer.Token_Kind.Shift_Left)   = .Shift_Left,
	u8(lexer.Token_Kind.Shift_Right)  = .Shift_Right,
	u8(lexer.Token_Kind.Shift_Right3) = .Shift_Right_Zero_Fill,
	u8(lexer.Token_Kind.Pipe)         = .Bitwise_Or,
	u8(lexer.Token_Kind.Caret)        = .Bitwise_Xor,
	u8(lexer.Token_Kind.Amp)          = .Bitwise_And,
	u8(lexer.Token_Kind.In)           = .In,
	u8(lexer.Token_Kind.Instanceof)   = .Instanceof,
}

@(private = "file", require_results)
_finish_simple_assign :: #force_no_inline proc "contextless" (
	p: ^Parser,
	left: ast.Assign_Target,
	start: u32,
) -> ast.Expr {
	if intrinsics.unlikely(has_fatal_error(p)) {
		#partial switch v in left {
		case ^ast.Ident_Ref:
			return v
		case ^ast.Static_Member_Expr:
			return v
		case ^ast.Private_Field_Expr:
			return v
		}
		return make_invalid_expr(p, end_span(p, start), 0)
	}
	if !enter_depth(p) {
		return make_invalid_expr(p, lexer.token_span(p.cur_tok), 0)
	}
	defer exit_depth(p)

	bump_any(p) // consume `=`
	right := parse_assignment_expression_or_higher(p)
	span := end_span(p, start)
	if intrinsics.unlikely(has_any_error(p)) {
		span = span_enclosing(span, ast.assign_target_span(left), ast.expr_span(right))
	}
	return alloc_node(
		p,
		ast.Assignment_Expr{
			span  = span,
			op    = .Assign,
			left  = left,
			right = right,
		},
		.Assignment_Expr,
	)
}

@(private = "file", require_results)
_parse_simple_ident_arrow :: #force_no_inline proc "contextless" (
	p: ^Parser,
	start: u32,
	name: string,
	ident_span: sp.Span,
) -> ast.Expr {
	if !enter_depth(p) {
		return make_invalid_expr(p, lexer.token_span(p.cur_tok), 0)
	}
	defer exit_depth(p)
	return parse_simple_arrow_function(p, start, name, ident_span, false, false)
}

// Dedicated direct-call continuation for `foo(args)` and `obj.method(args)`:
// keeps `_finish_dot_member_chain` and `_finish_assignment_from_primary` compact with zero
// `.L_Paren` branch misprediction, and tail-chains back into `_finish_dot_member_chain` for
// fluent `.map(...).filter(...).reduce(...)` calls in O(1) stack space.
@(private = "file", require_results)
_finish_direct_call :: #force_no_inline proc "contextless" (
	p: ^Parser,
	callee: ast.Expr,
	start: u32,
) -> ast.Expr #no_bounds_check {
	if intrinsics.unlikely(has_fatal_error(p)) {
		return callee
	}
	if !enter_depth(p) {
		return make_invalid_expr(p, lexer.token_span(p.cur_tok), 0)
	}
	call_pure := take_pure_comment(p)
	args := parse_call_arguments(p)
	exit_depth(p)
	call_span := end_span(p, start)
	if intrinsics.unlikely(has_any_error(p)) {
		call_span = _enclose_expr_span_cold(call_span, callee)
	}
	call := ast.Expr(alloc_call_expr(p, call_span, false, call_pure, callee, nil, args))
	k := cur_kind(p)
	if intrinsics.likely(_LEAF_EXPR_STOP_LUT[u8(k)]) {
		return call
	}
	if k == .Dot && intrinsics.likely(!has_fatal_error(p)) {
		return _finish_dot_member_chain(p, call, start)
	}
	return _finish_assignment_from_primary(p, call, start)
}

@(private = "file", require_results)
_finish_assignment_from_primary :: #force_no_inline proc "contextless" (
	p: ^Parser,
	lhs_in: ast.Expr,
	start: u32,
) -> ast.Expr #no_bounds_check {
	if !enter_depth(p) {
		return make_invalid_expr(p, lexer.token_span(p.cur_tok), 0)
	}
	defer exit_depth(p)

	lhs := lhs_in
	k := cur_kind(p)
	lhs_action := _LHS_ACTION_LUT[u8(k)]
	if lhs_action != .Exit && (lhs_action <= .Template || is_ts(p)) {
		lhs = parse_lhs_expression_rest(p, lhs, start, false, false)
	}
	lhs = parse_update_expression_postfix(p, lhs, start)
	k = cur_kind(p)
	prec := token_precedence(k)
	if prec != .Lowest || (is_ts(p) && (k == .As || k == .Satisfies)) {
		lhs = parse_binary_expression_rest(p, lhs, start, false, .Lowest)
		k = cur_kind(p)
	}
	if !_AFTER_BINARY_LUT[u8(k)] {
		return lhs
	}
	return parse_assignment_after_binary(p, lhs, start, false)
}

@(private = "file", cold, require_results)
_finish_dot_escaped_member :: #force_no_inline proc "contextless" (
	p: ^Parser,
	lhs: ast.Expr,
	start: u32,
) -> ast.Expr {
	tok := p.cur_tok
	p_span := lexer.token_span(tok)
	p_name := cur_ident_str(p)
	out := alloc_static_member_expr(p, sp.from_bounds(start, p_span.end), false, lhs, p_span, {.Has_Escapes}, p_name)
	bump_any(p)
	return out
}

@(private = "file", cold, require_results)
_finish_dot_member_slow :: #force_no_inline proc "contextless" (
	p: ^Parser,
	lhs: ast.Expr,
) -> ast.Expr {
	err_span := lexer.token_span(p.cur_tok)
	_ = _fail_or_error(
		p,
		diag.Diagnostic{
			span     = err_span,
			code     = diag.DIAG_P_EXPECTED_TOKEN,
			severity = .Error,
			tag      = "expected_member_property",
			expected = "identifier",
			found    = token_display_name(p, p.cur_tok),
		},
	)
	return lhs
}

@(private = "file", require_results)
_finish_dot_member_chain :: #force_no_inline proc "contextless" (
	p: ^Parser,
	lhs_in: ast.Expr,
	start: u32,
) -> ast.Expr #no_bounds_check {
	lhs := lhs_in
	for {
		advance_ident_name(p)
		tok := p.cur_tok
		k := tok.kind
		if intrinsics.likely(lexer.kind_is_identifier_name(k)) {
			if intrinsics.unlikely(lexer.token_is_escaped(tok)) {
				lhs = _finish_dot_escaped_member(p, lhs, start)
			} else {
				p_span := lexer.token_span(tok)
				p_name := lexer.token_raw_unchecked(&p.lex, tok)
				lhs = alloc_static_member_expr(p, sp.from_bounds(start, p_span.end), false, lhs, p_span, {}, p_name)
				bump_any(p)
			}
		} else if intrinsics.likely(k == .Private_Ident) {
			field := parse_private_identifier(p)
			lhs = alloc_node(
				p,
				ast.Private_Field_Expr{
					span     = sp.from_bounds(start, field.span.end),
					optional = false,
					object   = lhs,
					field    = field,
				},
				.Private_Field_Expr,
			)
		} else {
			return _finish_dot_member_slow(p, lhs)
		}
		if cur_kind(p) != .Dot {
			break
		}
	}
	after_k := cur_kind(p)
	if _LEAF_EXPR_STOP_LUT[u8(after_k)] {
		return lhs
	}
	if after_k == .L_Paren {
		return _finish_direct_call(p, lhs, start)
	}
	if after_k == .Eq {
		if m, ok := lhs.(^ast.Static_Member_Expr); ok {
			return _finish_simple_assign(p, m, start)
		}
		if pf, ok := lhs.(^ast.Private_Field_Expr); ok {
			return _finish_simple_assign(p, pf, start)
		}
	}
	return _finish_assignment_from_primary(p, lhs, start)
}

// Parse AssignmentExpression (arrows, async arrows/calls, yield, conditional, binary, assignment).
@(require_results)
parse_assignment_expression_or_higher :: proc "contextless" (p: ^Parser) -> ast.Expr #no_bounds_check {
	tok := p.cur_tok
	start := tok.start

	// 1-frame Leaf Ident/Literal/Member + Delimiter/Assign Early-Exit BEFORE enter_depth (leaves never recurse!).
	if intrinsics.likely(!(.Has_Annotations in p.lex.fast_flags)) {
		if tok.kind == .Ident {
			ident_span := lexer.token_span(tok)
			name := cur_plain_ident_str(p)
			bump_any(p)
			next_k := cur_kind(p)
			if _LEAF_EXPR_STOP_LUT[u8(next_k)] {
				return alloc_ident_ref(p, ident_span, name)
			}
			if intrinsics.unlikely(next_k == .Arrow) && !lexer.token_is_on_new_line(p.cur_tok) {
				return _parse_simple_ident_arrow(p, start, name, ident_span)
			}
			ref := alloc_ident_ref(p, ident_span, name)
			if next_k == .Dot {
				return _finish_dot_member_chain(p, ref, start)
			}
			if next_k == .L_Paren {
				return _finish_direct_call(p, ref, start)
			}
			if next_k == .Eq {
				return _finish_simple_assign(p, ref, start)
			}
			return _finish_assignment_from_primary(p, ref, start)
		}

		start_kind := _ASSIGN_START_LUT[u8(tok.kind)]
		if intrinsics.likely(start_kind == .Slow) {
			return _parse_assignment_expression_slow(p, start)
		}
		switch start_kind {
		case .Slow:
			unreachable()
		case .Str:
			lit := parse_string_literal(p)
			if intrinsics.likely(_LEAF_EXPR_STOP_LUT[u8(cur_kind(p))]) {
				return lit
			}
			return _finish_assignment_from_primary(p, lit, start)

		case .Num:
			lit := parse_numeric_literal(p)
			if intrinsics.likely(_LEAF_EXPR_STOP_LUT[u8(cur_kind(p))]) {
				return lit
			}
			return _finish_assignment_from_primary(p, lit, start)

		case .This:
			reject_escaped_keyword(p, tok)
			bump_any(p)
			node := ast.Expr(alloc_node(p, ast.This_Expr{span = lexer.token_span(tok)}, .This_Expr))
			next_k := cur_kind(p)
			if next_k == .Dot {
				return _finish_dot_member_chain(p, node, start)
			}
			if _LEAF_EXPR_STOP_LUT[u8(next_k)] {
				return node
			}
			return _finish_assignment_from_primary(p, node, start)

		case .Bool:
			reject_escaped_keyword(p, tok)
			bump_any(p)
			node := alloc_node(
				p,
				ast.Boolean_Literal{span = lexer.token_span(tok), value = tok.kind == .True},
				.Boolean_Literal,
			)
			if intrinsics.likely(_LEAF_EXPR_STOP_LUT[u8(cur_kind(p))]) {
				return node
			}
			return _finish_assignment_from_primary(p, node, start)

		case .Null:
			reject_escaped_keyword(p, tok)
			bump_any(p)
			node := alloc_node(p, ast.Null_Literal{span = lexer.token_span(tok)}, .Null_Literal)
			if intrinsics.likely(_LEAF_EXPR_STOP_LUT[u8(cur_kind(p))]) {
				return node
			}
			return _finish_assignment_from_primary(p, node, start)
		}
	}

	return _parse_assignment_expression_slow(p, start)
}

@(private = "file", require_results)
_parse_assignment_expression_slow :: #force_no_inline proc "contextless" (p: ^Parser, start: u32) -> ast.Expr {
	if !enter_depth(p) {
		return make_invalid_expr(p, lexer.token_span(p.cur_tok), 0)
	}
	defer exit_depth(p)

	// Parenthesized expression or arrow function starting at `(`.
	// Handle at AssignmentExpression level so an Arrow_Function_Expr is never consumed as
	// the callee/operand of a subsequent postfix/call/binary token (e.g. `() => {}\n() => {}`).
	if at(p, .L_Paren) {
		leading_pure := take_pure_comment(p)
		arrow_pure := take_no_side_effects_comment(p)
		expr := parse_cover_paren_or_arrow(p, arrow_pure)
		if _, is_arrow := expr.(^ast.Arrow_Function_Expr); is_arrow {
			return expr
		}
		lhs := expr
		action := _LHS_ACTION_LUT[u8(cur_kind(p))]
		if action != .Exit && (action <= .Template || is_ts(p)) {
			lhs = parse_lhs_expression_rest(p, lhs, start, false, leading_pure)
		}
		lhs = parse_update_expression_postfix(p, lhs, start)
		k := cur_kind(p)
		prec := token_precedence(k)
		if prec != .Lowest || (is_ts(p) && (k == .As || k == .Satisfies)) {
			lhs_paren := _is_expr_parenthesized(lhs, start)
			lhs = parse_binary_expression_rest(p, lhs, start, lhs_paren, .Lowest)
		}
		if !_AFTER_BINARY_LUT[u8(cur_kind(p))] {
			return lhs
		}
		lhs_parenthesized := _is_expr_parenthesized(lhs, start)
		return parse_assignment_after_binary(p, lhs, start, lhs_parenthesized)
	}

	// Async arrow or async(...) call disambiguation.
	if intrinsics.unlikely(at(p, .Async)) && !lexer.token_is_escaped(p.cur_tok) {
		if expr, handled := try_parse_async_arrow_or_call(p, start); handled {
			return expr
		}
	}

	// JSX/TSX element, fragment, or TypeScript generic arrow function at `<`.
	if intrinsics.unlikely(at(p, .L_Angle)) {
		if is_jsx(p) {
			if is_ts(p) {
				nse_start, nse_end, has_nse := peek_no_side_effects_comment(p)
				expr, is_arrow := parse_jsx_expression_or_generic_arrow_function(p, start, has_nse, nse_start, nse_end)
				if is_arrow {
					return expr
				}
				lhs := parse_binary_expression_rest(p, expr, start, false, .Lowest)
				if !_AFTER_BINARY_LUT[u8(cur_kind(p))] {
					return lhs
				}
				return parse_assignment_after_binary(p, lhs, start, false)
			}
			// Pure JSX (non-TS): `<` starts a JSX PrimaryExpression operand (allows member/call suffixes).
			lhs := parse_jsx_operand(p)
			lhs = parse_update_expression_postfix(p, lhs, start)
			lhs = parse_binary_expression_rest(p, lhs, start, false, .Lowest)
			if !_AFTER_BINARY_LUT[u8(cur_kind(p))] {
				return lhs
			}
			return parse_assignment_after_binary(p, lhs, start, false)
		}

		// TypeScript generic arrow function `<T>(...) => ...` (takes precedence over `<T>expr` type assertion).
		if is_ts(p) {
			nse_start, nse_end, has_nse := peek_no_side_effects_comment(p)
			if arrow, ok := try_parse_generic_arrow_function(p, start, false, has_nse); ok {
				if intrinsics.unlikely(has_nse) {
					lexer.trivia_mark_no_side_effects_comments_applied(&p.lex.trivia, nse_start, nse_end)
				}
				return arrow
			}
		}
	}

	// Yield expression (in generator context or unambiguous yield outside generator).
	if intrinsics.unlikely(at(p, .Yield)) && _is_yield_expression(p) {
		return _parse_yield_expression(p)
	}

	nse_start, nse_end, has_nse := peek_no_side_effects_comment(p)
	lhs := parse_binary_expression_or_higher(p, .Lowest)
	if !_AFTER_BINARY_LUT[u8(cur_kind(p))] {
		return lhs
	}
	lhs_parenthesized := _is_expr_parenthesized(lhs, start)
	return parse_assignment_after_binary(p, lhs, start, lhs_parenthesized, has_nse, nse_start, nse_end)
}

@(require_results)
try_parse_async_arrow_or_call :: #force_no_inline proc "contextless" (p: ^Parser, start: u32) -> (ast.Expr, bool) {
	next := peek_token(p)
	if lexer.token_is_on_new_line(next) {
		return nil, false
	}

	if next.kind == .L_Paren {
		call_pure := take_pure_comment(p)
		arrow_pure := take_no_side_effects_comment(p)
		async_span := lexer.token_span(p.cur_tok)
		bump_any(p) // consume `async`
		expr, is_arrow := parse_cover_async_call_or_arrow(p, start, async_span, call_pure, arrow_pure)
		if is_arrow {
			return expr, true
		}
		lhs := parse_lhs_expression_rest(p, expr, start, false, false)
		lhs = parse_update_expression_postfix(p, lhs, start)
		lhs = parse_binary_expression_rest(p, lhs, start, false, .Lowest)
		return parse_assignment_after_binary(p, lhs, start, false), true
	}

	if next.kind == .L_Angle && is_ts(p) {
		cp := checkpoint(p)
		arrow_pure := take_no_side_effects_comment(p)
		bump_any(p) // consume `async`
		if arrow, ok := try_parse_generic_arrow_function(p, start, true, arrow_pure); ok {
			return arrow, true
		}
		rewind(p, cp)
	}

	if lexer.kind_is_identifier(next.kind) || next.kind == .Await || next.kind == .Yield {
		cp := checkpoint(p)
		pure := take_no_side_effects_comment(p)
		bump_any(p) // consume `async`
		ident_tok := p.cur_tok
		after_ident := peek_token(p)
		if after_ident.kind == .Arrow && !lexer.token_is_on_new_line(after_ident) {
			ident_span := lexer.token_span(ident_tok)
			ident_name := cur_ident_str(p)
			if ident_tok.kind == .Yield && ctx_has_yield(p.ctx) {
				_ = error_at(
					p,
					diag.DIAG_P_INVALID_YIELD,
					ident_span,
					"yield_as_arrow_param",
					found = "yield",
				)
			}
			bump_any(p) // consume ident
			return parse_simple_arrow_function(p, start, ident_name, ident_span, true, pure), true
		}
		rewind(p, cp)
	}
	return nil, false
}

@(private = "file", cold, require_results)
_convert_assign_target_slow :: #force_no_inline proc "contextless" (
	p: ^Parser,
	lhs: ast.Expr,
	op: syntax.Assignment_Op,
	lhs_parenthesized: bool,
) -> ast.Assign_Target {
	if !lhs_parenthesized {
		#partial switch _ in lhs {
		case ^ast.Ts_As_Expr, ^ast.Ts_Satisfies_Expr, ^ast.Ts_Type_Assertion:
			_ = error_at(
				p,
				diag.DIAG_P_INVALID_ASSIGN_TARGET,
				ast.expr_span(lhs),
				"invalid_assign_target",
			)
		}
	}
	if op != .Assign {
		#partial switch _ in lhs {
		case ^ast.Array_Expr, ^ast.Object_Expr:
			_ = error_at(
				p,
				diag.DIAG_P_INVALID_ASSIGN_TARGET,
				ast.expr_span(lhs),
				"compound_assign_destructuring",
			)
		}
	}
	return expr_to_assign_target(p, lhs)
}

@(require_results)
parse_assignment_after_binary :: proc "contextless" (
	p: ^Parser,
	lhs: ast.Expr,
	lhs_start: u32,
	lhs_parenthesized: bool,
	has_nse := false,
	nse_start: u32 = 0,
	nse_end: u32 = 0,
) -> ast.Expr {
	if intrinsics.unlikely(has_fatal_error(p)) {
		return lhs
	}

	k := cur_kind(p)

	// Conditional expression (`test ? consequent : alternate`).
	if k == .Question {
		return parse_conditional_expression_rest(p, lhs, lhs_start)
	}

	// Single-identifier arrow (`x =>`, `of =>`, `let =>`, `get =>`, `async =>`, etc.).
	if k == .Arrow && !lexer.token_is_on_new_line(p.cur_tok) && !lhs_parenthesized {
		if ident, is_ident := lhs.(^ast.Ident_Ref); is_ident && ident != nil {
			if intrinsics.unlikely(has_nse) {
				lexer.trivia_mark_no_side_effects_comments_applied(&p.lex.trivia, nse_start, nse_end)
			}
			return parse_simple_arrow_function(p, lhs_start, ident.name, ident.span, false, has_nse)
		}
	}

	// Assignment operators (`=`, `+=`, `-=`, ..., `??=`).
	if op, is_assign := token_to_assignment_op(k); is_assign {
		left: ast.Assign_Target
		if intrinsics.likely(len(p.state.parenthesized_targets) == 0) {
			#partial switch v in lhs {
			case ^ast.Ident_Ref:
				left = v
			case ^ast.Static_Member_Expr:
				left = v
			case ^ast.Computed_Member_Expr:
				left = v
			case ^ast.Private_Field_Expr:
				left = v
			}
		}
		if intrinsics.unlikely(left == nil) {
			left = _convert_assign_target_slow(p, lhs, op, lhs_parenthesized)
		}
		bump_any(p) // consume assignment operator
		right := parse_assignment_expression_or_higher(p)
		span := end_span(p, lhs_start)
		if intrinsics.unlikely(has_any_error(p)) {
			span = span_enclosing(span, ast.assign_target_span(left), ast.expr_span(right))
		}
		return alloc_node(
			p,
			ast.Assignment_Expr{
				span  = span,
				op    = op,
				left  = left,
				right = right,
			},
			.Assignment_Expr,
		)
	}

	return lhs
}

// Parse the `? consequent : alternate` tail of a ConditionalExpression if `?` is present.
@(require_results)
parse_conditional_expression_rest :: #force_no_inline proc "contextless" (p: ^Parser, lhs: ast.Expr, lhs_start: u32) -> ast.Expr {
	if !eat(p, .Question) {
		return lhs
	}

	prev_ctx := ctx_with(p, {.In, .Disallow_Arrow_Return_Type}, {.Decorator})
	consequent := parse_assignment_expression_or_higher(p)
	ctx_restore(p, prev_ctx)

	_ = expect(p, .Colon)
	alternate := parse_assignment_expression_or_higher(p)
	span := end_span(p, lhs_start)
	if intrinsics.unlikely(has_any_error(p)) {
		span = span_enclosing(
			span,
			ast.expr_span(lhs),
			ast.expr_span(consequent),
			ast.expr_span(alternate),
		)
	}
	return alloc_node(
		p,
		ast.Conditional_Expr{
			span       = span,
			test       = lhs,
			consequent = consequent,
			alternate  = alternate,
		},
		.Conditional_Expr,
	)
}

// =============================================================================
// Pratt Binary & Logical Expressions
// =============================================================================

@(require_results)
parse_binary_expression_or_higher :: proc "contextless" (
	p: ^Parser,
	min_prec: syntax.Precedence,
) -> ast.Expr {
	start := cur_start(p)

	// Private field brand check `#id in expr`.
	if intrinsics.unlikely(at(p, .Private_Ident)) && ctx_has_in(p.ctx) {
		if min_prec >= .Compare {
			_ = error_at(
				p,
				diag.DIAG_P_INVALID_PRIVATE_IDENT,
				lexer.token_span(p.cur_tok),
				"private_in_precedence",
			)
		}
		left := parse_private_identifier(p)
		_ = expect(p, .In)
		right := parse_binary_expression_or_higher(p, .Compare)
		priv_in := alloc_node(
			p,
			ast.Private_In_Expr{
				span  = span_enclosing(end_span(p, start), left.span, ast.expr_span(right)),
				left  = left,
				right = right,
			},
			.Private_In_Expr,
		)
		return parse_binary_expression_rest(p, priv_in, start, false, min_prec)
	}

	lhs := parse_unary_expression_or_higher(p)
	k := cur_kind(p)
	prec := token_precedence(k)
	if prec == .Lowest {
		if intrinsics.likely(!is_ts(p) || (k != .As && k != .Satisfies)) {
			return lhs
		}
	} else if prec <= min_prec && k != .Star2 && k != .R_Angle {
		return lhs
	}
	lhs_paren := false
	if intrinsics.unlikely(k == .Star2 || k == .Question2 || (is_ts(p) && (k == .As || k == .Satisfies))) {
		if k != .Question2 {
			lhs_paren = _is_expr_parenthesized(lhs, start)
		} else if _, is_log := lhs.(^ast.Logical_Expr); is_log {
			lhs_paren = _is_expr_parenthesized(lhs, start)
		}
	}
	return parse_binary_expression_rest(p, lhs, start, lhs_paren, min_prec)
}

// Fast RHS operand parser called only from `parse_binary_expression_rest`:
// handles plain identifier and decimal literal leaves without walking unary -> lhs -> primary.
@(private = "file", require_results)
_parse_binary_rhs :: #force_no_inline proc "contextless" (
	p: ^Parser,
	min_prec: syntax.Precedence,
) -> ast.Expr #no_bounds_check {
	tok := p.cur_tok
	if intrinsics.likely(!(.Has_Annotations in p.lex.fast_flags)) {
		lhs: ast.Expr
		if tok.kind == .Ident {
			lhs = alloc_ident_ref(p, lexer.token_span(tok), cur_plain_ident_str(p))
			bump_any(p)
		} else if tok.kind == .Decimal {
			lhs = parse_numeric_literal(p)
		} else if tok.kind == .Str {
			lhs = parse_string_literal(p)
		}
		if lhs != nil {
			k := cur_kind(p)
			if _LEAF_EXPR_STOP_LUT[u8(k)] {
				return lhs
			}
			start := tok.start
			lhs_action := _LHS_ACTION_LUT[u8(k)]
			if lhs_action != .Exit && (lhs_action <= .Template || is_ts(p)) {
				lhs = parse_lhs_expression_rest(p, lhs, start, false, false)
			}
			lhs = parse_update_expression_postfix(p, lhs, start)
			k = cur_kind(p)
			prec := token_precedence(k)
			if prec == .Lowest {
				if intrinsics.likely(!is_ts(p) || (k != .As && k != .Satisfies)) {
					return lhs
				}
			} else if prec <= min_prec && k != .Star2 && k != .R_Angle {
				return lhs
			}
			return parse_binary_expression_rest(p, lhs, start, false, min_prec)
		}
	}
	return parse_binary_expression_or_higher(p, min_prec)
}

@(private = "file", require_results)
_parse_binary_ts_as_or_satisfies :: #force_no_inline proc "contextless" (
	p: ^Parser,
	lhs_in: ast.Expr,
	lhs_start: u32,
	kind: lexer.Token_Kind,
	min_prec: syntax.Precedence,
	last_operand_prec: syntax.Precedence,
) -> (
	ast.Expr,
	bool,
) {
	if (kind == .As && ctx_has_disallow_as_expr(p.ctx)) ||
		lexer.token_is_on_new_line(p.cur_tok) ||
		lexer.token_is_escaped(p.cur_tok) {
		return lhs_in, false
	}
	if syntax.Precedence.Compare <= min_prec {
		return lhs_in, false
	}
	is_as := kind == .As
	bump_any(p) // consume `as` or `satisfies`
	ty := parse_ts_type(p)
	node_span := end_span(p, lhs_start)
	if intrinsics.unlikely(has_any_error(p)) {
		node_span = span_enclosing(node_span, ast.expr_span(lhs_in), ast.ts_type_span(ty))
	}
	lhs: ast.Expr
	if is_as {
		lhs = alloc_node(p, ast.Ts_As_Expr{
			span            = node_span,
			expression      = lhs_in,
			type_annotation = ty,
		}, .Ts_As_Expr)
	} else {
		lhs = alloc_node(p, ast.Ts_Satisfies_Expr{
			span            = node_span,
			expression      = lhs_in,
			type_annotation = ty,
		}, .Ts_Satisfies_Expr)
	}
	// Erasable assertions must not alter surrounding operator binding.
	if last_operand_prec != .Lowest {
		next_kind := cur_kind(p)
		if next_kind == .R_Angle {
			next_kind = re_lex_right_angle(p)
		}
		next_prec := token_precedence(next_kind)
		if next_prec != .Lowest &&
			(next_prec > last_operand_prec ||
				(next_kind == .Star2 && next_prec == last_operand_prec)) {
			return lhs, false
		}
	}
	return lhs, true
}

@(private = "file", cold, require_results)
_check_escaped_binary_keyword :: #force_no_inline proc "contextless" (p: ^Parser) -> bool {
	if lexer.token_is_on_new_line(p.cur_tok) {
		return false
	}
	_ = error_at(
		p,
		diag.DIAG_P_ESCAPED_KEYWORD,
		lexer.token_span(p.cur_tok),
		"escaped_keyword_operator",
		found = token_display_name(p, p.cur_tok),
	)
	return true
}

@(private = "file", cold)
_check_unary_exponentiation_lhs :: #force_no_inline proc "contextless" (p: ^Parser, lhs: ast.Expr) {
	operand := lhs
	for {
		#partial switch e in operand {
		case ^ast.Ts_As_Expr:
			if e != nil { operand = e.expression; continue }
		case ^ast.Ts_Satisfies_Expr:
			if e != nil { operand = e.expression; continue }
		}
		break
	}
	#partial switch _ in operand {
	case ^ast.Unary_Expr, ^ast.Await_Expr, ^ast.Ts_Type_Assertion:
		_ = error_at(
			p,
			diag.DIAG_P_UNARY_EXPONENTIATION,
			ast.expr_span(operand),
			"unary_exponentiation",
			hint = "wrap_base_in_parentheses",
		)
	}
}

@(private = "file", cold)
_check_mixed_coalesce_logical :: #force_no_inline proc "contextless" (
	p: ^Parser,
	node_span: sp.Span,
	lhs: ast.Expr,
	rhs: ast.Expr,
	lhs_paren: bool,
	rhs_start: u32,
) {
	if !lhs_paren {
		if l_log, ok := lhs.(^ast.Logical_Expr); ok && l_log != nil && (l_log.op == .Or || l_log.op == .And) {
			_ = error_at(
				p,
				diag.DIAG_P_MIXED_COALESCE,
				node_span,
				"mixed_coalesce_logical",
				hint = "add_parentheses",
			)
		}
	}
	if r_log, ok := rhs.(^ast.Logical_Expr); ok && r_log != nil && (r_log.op == .Or || r_log.op == .And) {
		if !_is_expr_parenthesized(rhs, rhs_start) {
			_ = error_at(
				p,
				diag.DIAG_P_MIXED_COALESCE,
				node_span,
				"mixed_coalesce_logical",
				hint = "add_parentheses",
			)
		}
	}
}

@(require_results)
parse_binary_expression_rest :: proc "contextless" (
	p: ^Parser,
	lhs_in: ast.Expr,
	lhs_start: u32,
	lhs_paren_in: bool,
	min_prec: syntax.Precedence,
) -> ast.Expr #no_bounds_check {
	lhs := lhs_in
	lhs_paren := lhs_paren_in
	last_operand_prec := syntax.Precedence.Lowest

	for !has_fatal_error(p) {
		kind := cur_kind(p)
		if intrinsics.unlikely(kind == .R_Angle) {
			kind = re_lex_right_angle(p)
		}

		prec := token_precedence(kind)
		if prec == .Lowest {
			if intrinsics.unlikely(is_ts(p) && (kind == .As || kind == .Satisfies)) {
				cont: bool
				lhs, cont = _parse_binary_ts_as_or_satisfies(p, lhs, lhs_start, kind, min_prec, last_operand_prec)
				if cont {
					continue
				}
			}
			break
		}

		// Right-associative `**` stops at prec < min_prec; left-associative ops stop at prec <= min_prec.
		if prec <= min_prec {
			if intrinsics.likely(kind != .Star2 || prec < min_prec) {
				break
			}
		}

		if intrinsics.unlikely(kind == .In || kind == .Instanceof) {
			if kind == .In && !ctx_has_in(p.ctx) {
				break
			}
			if intrinsics.unlikely(lexer.token_is_escaped(p.cur_tok)) {
				if !_check_escaped_binary_keyword(p) {
					break
				}
			}
		}

		// Exponentiation unary LHS restriction (`-a ** b`, `await a ** b`, `<T>a ** b`, `-a as T ** b` require parens).
		if intrinsics.unlikely(kind == .Star2 && !lhs_paren) {
			_check_unary_exponentiation_lhs(p, lhs)
		}

		bump_any(p) // consume operator

		rhs_start := cur_start(p)
		rhs := _parse_binary_rhs(p, prec)
		node_span := end_span(p, lhs_start)
		if intrinsics.unlikely(has_any_error(p)) {
			node_span = _enclose_binary_span_cold(node_span, lhs, rhs)
		}

		if intrinsics.likely(prec > .Logical_And) {
			bin_op := _BINARY_OP_LUT[u8(kind)]
			lhs = alloc_binary_expr(p, node_span, bin_op, lhs, rhs)
		} else {
			log_op := _PREC_TO_LOGICAL_OP[u8(prec) - u8(syntax.Precedence.Nullish_Coalescing)]
			if intrinsics.unlikely(prec == .Nullish_Coalescing) {
				_, l_is_log := lhs.(^ast.Logical_Expr)
				_, r_is_log := rhs.(^ast.Logical_Expr)
				if intrinsics.unlikely(l_is_log || r_is_log) {
					_check_mixed_coalesce_logical(p, node_span, lhs, rhs, lhs_paren, rhs_start)
				}
			}
			lhs = _alloc_logical_expr(p, node_span, log_op, lhs, rhs)
		}

		lhs_paren = false
		last_operand_prec = prec
	}

	return lhs
}

// =============================================================================
// Unary, Await & Update Expressions
// =============================================================================

@(require_results)
parse_unary_expression_or_higher :: proc "contextless" (p: ^Parser) -> ast.Expr {
	start := cur_start(p)
	k := cur_kind(p)

	if intrinsics.unlikely(k == .L_Angle) && !is_jsx(p) && p.opts.host_primary_expr_hook == nil {
		if is_ts(p) {
			if !enter_depth(p) {
				return make_invalid_expr(p, lexer.token_span(p.cur_tok), 0)
			}
			defer exit_depth(p)
			return parse_ts_type_assertion(p)
		}
		tok_span := lexer.token_span(p.cur_tok)
		idx := _fail_or_error(
			p,
			diag.Diagnostic{
				span     = tok_span,
				code     = diag.DIAG_P_JSX_IN_NON_JSX,
				severity = .Error,
				tag      = "jsx_in_non_jsx",
				hint     = "enable_jsx_dialect",
			},
		)
		return make_invalid_expr(p, tok_span, idx)
	}

	if un_op, is_un := token_to_unary_op(k); is_un {
		if !enter_depth(p) {
			return make_invalid_expr(p, lexer.token_span(p.cur_tok), 0)
		}
		defer exit_depth(p)

		if syntax.unary_op_is_keyword(un_op) && lexer.token_is_escaped(p.cur_tok) {
			_ = error_at(
				p,
				diag.DIAG_P_ESCAPED_KEYWORD,
				lexer.token_span(p.cur_tok),
				"escaped_keyword_operator",
				found = token_display_name(p, p.cur_tok),
			)
		}
		bump_any(p)
		arg := parse_unary_expression_or_higher(p)
		return alloc_node(
			p,
			ast.Unary_Expr{
				span     = span_enclosing(end_span(p, start), ast.expr_span(arg)),
				op       = un_op,
				argument = arg,
			},
			.Unary_Expr,
		)
	}

	if intrinsics.unlikely(k == .Await) && !lexer.token_is_escaped(p.cur_tok) {
		if expr, handled := _parse_await_expression(p, start); handled {
			return expr
		}
	}

	if upd_op, is_upd := token_to_update_op(k); is_upd {
		if !enter_depth(p) {
			return make_invalid_expr(p, lexer.token_span(p.cur_tok), 0)
		}
		defer exit_depth(p)

		bump_any(p)
		arg_expr := parse_unary_expression_or_higher(p)
		target := expr_to_simple_assign_target(p, arg_expr)
		return alloc_node(
			p,
			ast.Update_Expr{
				span     = span_enclosing(end_span(p, start), ast.simple_assign_target_span(target)),
				op       = upd_op,
				prefix   = true,
				argument = target,
			},
			.Update_Expr,
		)
	}

	return parse_update_expression(p)
}

@(require_results)
parse_update_expression :: #force_inline proc "contextless" (p: ^Parser) -> ast.Expr {
	if intrinsics.unlikely(at(p, .L_Angle)) && is_jsx(p) {
		return parse_jsx_operand(p)
	}
	start := cur_start(p)
	lhs := parse_lhs_expression_or_higher(p)
	return parse_update_expression_postfix(p, lhs, start)
}

@(require_results)
parse_update_expression_postfix :: #force_inline proc "contextless" (p: ^Parser, lhs: ast.Expr, start: u32) -> ast.Expr {
	k := cur_kind(p)
	if intrinsics.unlikely(k == .Plus2 || k == .Minus2) {
		return _parse_update_expression_postfix_slow(p, lhs, start)
	}
	return lhs
}

@(private = "file", require_results)
_parse_update_expression_postfix_slow :: proc "contextless" (p: ^Parser, lhs: ast.Expr, start: u32) -> ast.Expr {
	if has_fatal_error(p) {
		return lhs
	}
	if upd_op, is_upd := token_to_update_op(cur_kind(p)); is_upd && !lexer.token_is_on_new_line(p.cur_tok) {
		bump_any(p)
		target := expr_to_simple_assign_target(p, lhs)
		return alloc_node(
			p,
			ast.Update_Expr{
				span     = span_enclosing(end_span(p, start), ast.simple_assign_target_span(target)),
				op       = upd_op,
				prefix   = false,
				argument = target,
			},
			.Update_Expr,
		)
	}
	return lhs
}

// =============================================================================
// Left-Hand-Side, New, Member, Call & Optional Chaining Expressions
// =============================================================================

@(require_results)
parse_lhs_expression_or_higher :: proc "contextless" (p: ^Parser) -> ast.Expr #no_bounds_check {
	start := cur_start(p)
	leading_pure := take_pure_comment(p)

	if intrinsics.unlikely(at(p, .New)) && !lexer.token_is_escaped(p.cur_tok) {
		lhs := _parse_new_or_new_target(p, start, leading_pure)
		return parse_lhs_expression_rest(p, lhs, start, false, false)
	}

	lhs := parse_primary_expression(p)
	action := _LHS_ACTION_LUT[u8(cur_kind(p))]
	if action == .Exit || (action > .Template && !is_ts(p)) {
		return lhs
	}
	return parse_lhs_expression_rest(p, lhs, start, false, leading_pure)
}

@(private = "file", require_results)
_parse_lhs_dot_slow :: #force_no_inline proc "contextless" (
	p: ^Parser,
	lhs: ast.Expr,
	lhs_start: u32,
) -> (
	ast.Expr,
	bool,
) {
	if at(p, .Private_Ident) {
		if _, is_super := lhs.(^ast.Super_Expr); is_super {
			_ = error_at(
				p,
				diag.DIAG_P_INVALID_SUPER,
				lexer.token_span(p.cur_tok),
				"super_private_field",
			)
		}
		field := parse_private_identifier(p)
		return alloc_node(
			p,
			ast.Private_Field_Expr{
				span     = span_enclosing(end_span(p, lhs_start), ast.expr_span(lhs), field.span),
				optional = false,
				object   = lhs,
				field    = field,
			},
			.Private_Field_Expr,
		), true
	}
	err_span := lexer.token_span(p.cur_tok)
	_ = _fail_or_error(
		p,
		diag.Diagnostic{
			span     = err_span,
			code     = diag.DIAG_P_EXPECTED_TOKEN,
			severity = .Error,
			tag      = "expected_property_name",
			expected = "identifier",
			found    = token_display_name(p, p.cur_tok),
		},
	)
	prop_span := sp.empty_at(err_span.start)
	return alloc_static_member_expr(
		p,
		span_enclosing(end_span(p, lhs_start), ast.expr_span(lhs), prop_span),
		false,
		lhs,
		prop_span,
		{},
		"",
	), false
}

@(private = "file", require_results)
_parse_lhs_optional_chain :: #force_no_inline proc "contextless" (
	p: ^Parser,
	lhs_in: ast.Expr,
	lhs_start: u32,
	leading_pure_in: bool,
) -> (
	lhs: ast.Expr,
	in_optional: bool,
	leading_pure: bool,
	cont: bool,
) {
	lhs = lhs_in
	in_optional = true
	leading_pure = leading_pure_in

	if ctx_has_decorator(p.ctx) && !is_ts(p) {
		_ = error_at(
			p,
			diag.DIAG_P_INVALID_DECORATOR,
			lexer.token_span(p.cur_tok),
			"decorator_optional_chain",
		)
	}
	if _, is_super := lhs.(^ast.Super_Expr); is_super {
		_ = error_at(
			p,
			diag.DIAG_P_INVALID_SUPER,
			lexer.token_span(p.cur_tok),
			"super_optional_chain",
		)
	}
	advance_ident_name(p) // consume `?.`

	if at(p, .L_Paren) {
		call_pure := leading_pure || take_pure_comment(p)
		leading_pure = false
		args := parse_call_arguments(p)
		lhs = alloc_call_expr(
			p,
			span_enclosing(end_span(p, lhs_start), ast.expr_span(lhs)),
			true,
			call_pure,
			lhs,
			nil,
			args,
		)
		return lhs, true, leading_pure, true
	}
	if at(p, .L_Brack) {
		open_span := lexer.token_span(p.cur_tok)
		bump_any(p)
		prev_ctx := ctx_with(p, {.In}, {.Decorator})
		expr := parse_expr(p)
		ctx_restore(p, prev_ctx)
		_ = expect_closing(p, .R_Brack, open_span)
		lhs = alloc_node(
			p,
			ast.Computed_Member_Expr{
				span       = span_enclosing(end_span(p, lhs_start), ast.expr_span(lhs), ast.expr_span(expr)),
				optional   = true,
				object     = lhs,
				expression = expr,
			},
			.Computed_Member_Expr,
		)
		return lhs, true, leading_pure, true
	}
	if at(p, .Private_Ident) {
		field := parse_private_identifier(p)
		lhs = alloc_node(
			p,
			ast.Private_Field_Expr{
				span     = span_enclosing(end_span(p, lhs_start), ast.expr_span(lhs), field.span),
				optional = true,
				object   = lhs,
				field    = field,
			},
			.Private_Field_Expr,
		)
		return lhs, true, leading_pure, true
	}
	if lexer.kind_is_identifier_name(cur_kind(p)) {
		prop_span, prop_flags, prop_name := parse_identifier_name_parts(p)
		lhs = alloc_static_member_expr(
			p,
			span_enclosing(end_span(p, lhs_start), ast.expr_span(lhs), prop_span),
			true,
			lhs,
			prop_span,
			prop_flags,
			prop_name,
		)
		return lhs, true, leading_pure, true
	}
	if is_ts(p) && (at(p, .L_Angle) || at(p, .Shift_Left)) {
		type_args := try_parse_type_arguments_in_expression(p)
		if type_args != nil && at(p, .L_Paren) {
			call_pure := leading_pure || take_pure_comment(p)
			leading_pure = false
			args := parse_call_arguments(p)
			lhs = alloc_call_expr(
				p,
				span_enclosing(end_span(p, lhs_start), ast.expr_span(lhs), type_args.span),
				true,
				call_pure,
				lhs,
				type_args,
				args,
			)
			return lhs, true, leading_pure, true
		}
		if type_args != nil && (at(p, .No_Sub_Template) || at(p, .Template_Head)) {
			_ = error_at(
				p,
				diag.DIAG_P_INVALID_OPTIONAL_CHAIN,
				lexer.token_span(p.cur_tok),
				"tagged_template_in_optional_chain",
			)
			lhs = _finish_optional_chain(p, lhs, true)
			quasi := parse_template_literal(p, true)
			lhs = alloc_node(
				p,
				ast.Tagged_Template_Expr{
					span           = span_enclosing(end_span(p, lhs_start), ast.expr_span(lhs), type_args.span, quasi.span),
					tag            = lhs,
					type_arguments = type_args,
					quasi          = quasi,
				},
				.Tagged_Template_Expr,
			)
			return lhs, false, leading_pure, true
		}
		err_span := lexer.token_span(p.cur_tok)
		_ = _fail_or_error(
			p,
			diag.Diagnostic{
				span     = err_span,
				code     = diag.DIAG_P_EXPECTED_TOKEN,
				severity = .Error,
				tag      = "expected_optional_chain_member",
				expected = "identifier or (",
				found    = token_display_name(p, p.cur_tok),
			},
		)
		return lhs, true, leading_pure, false
	}
	err_span := lexer.token_span(p.cur_tok)
	_ = _fail_or_error(
		p,
		diag.Diagnostic{
			span     = err_span,
			code     = diag.DIAG_P_EXPECTED_TOKEN,
			severity = .Error,
			tag      = "expected_optional_chain_member",
			expected = "identifier",
			found    = token_display_name(p, p.cur_tok),
		},
	)
	return lhs, true, leading_pure, false
}

@(private = "file", require_results)
_parse_lhs_tagged_template :: #force_no_inline proc "contextless" (
	p: ^Parser,
	lhs_in: ast.Expr,
	lhs_start: u32,
	in_optional: bool,
) -> ast.Expr {
	lhs := lhs_in
	if in_optional {
		_ = error_at(
			p,
			diag.DIAG_P_INVALID_OPTIONAL_CHAIN,
			lexer.token_span(p.cur_tok),
			"tagged_template_in_optional_chain",
		)
		lhs = _finish_optional_chain(p, lhs, true)
	}
	quasi := parse_template_literal(p, true)
	return alloc_node(
		p,
		ast.Tagged_Template_Expr{
			span  = span_enclosing(end_span(p, lhs_start), ast.expr_span(lhs), quasi.span),
			tag   = lhs,
			quasi = quasi,
		},
		.Tagged_Template_Expr,
	)
}

@(private = "file", require_results)
_parse_lhs_ts_type_args :: #force_no_inline proc "contextless" (
	p: ^Parser,
	lhs_in: ast.Expr,
	lhs_start: u32,
	in_optional_in: bool,
	leading_pure_in: bool,
) -> (
	lhs: ast.Expr,
	in_optional: bool,
	leading_pure: bool,
	cont: bool,
) {
	lhs = lhs_in
	in_optional = in_optional_in
	leading_pure = leading_pure_in

	type_args := try_parse_type_arguments_in_expression(p)
	if type_args == nil {
		return lhs, in_optional, leading_pure, false
	}
	if at(p, .L_Paren) {
		call_pure := leading_pure || take_pure_comment(p)
		leading_pure = false
		args := parse_call_arguments(p)
		lhs = alloc_call_expr(
			p,
			span_enclosing(end_span(p, lhs_start), ast.expr_span(lhs), type_args.span),
			false,
			call_pure,
			lhs,
			type_args,
			args,
		)
		return lhs, in_optional, leading_pure, true
	}
	if at(p, .No_Sub_Template) || at(p, .Template_Head) {
		if in_optional {
			_ = error_at(
				p,
				diag.DIAG_P_INVALID_OPTIONAL_CHAIN,
				lexer.token_span(p.cur_tok),
				"tagged_template_in_optional_chain",
			)
			lhs = _finish_optional_chain(p, lhs, true)
			in_optional = false
		}
		quasi := parse_template_literal(p, true)
		lhs = alloc_node(
			p,
			ast.Tagged_Template_Expr{
				span           = span_enclosing(end_span(p, lhs_start), ast.expr_span(lhs), type_args.span, quasi.span),
				tag            = lhs,
				type_arguments = type_args,
				quasi          = quasi,
			},
			.Tagged_Template_Expr,
		)
		return lhs, in_optional, leading_pure, true
	}
	lhs = alloc_node(
		p,
		ast.Ts_Instantiation_Expr{
			span           = span_enclosing(end_span(p, lhs_start), ast.expr_span(lhs), type_args.span),
			expression     = lhs,
			type_arguments = type_args,
		},
		.Ts_Instantiation_Expr,
	)
	return lhs, in_optional, leading_pure, true
}

@(require_results)
parse_lhs_expression_rest :: proc "contextless" (
	p: ^Parser,
	lhs_in: ast.Expr,
	lhs_start: u32,
	in_optional_in: bool,
	leading_pure_in: bool,
) -> ast.Expr #no_bounds_check {
	lhs := lhs_in
	in_optional := in_optional_in
	leading_pure := leading_pure_in

	lhs_loop: for !has_fatal_error(p) {
		action := _LHS_ACTION_LUT[u8(cur_kind(p))]
		if action == .Exit {
			break lhs_loop
		}
		switch action {
		case .Exit:
			unreachable()
		case .Dot:
			advance_ident_name(p)
			if intrinsics.likely(lexer.kind_is_identifier_name(cur_kind(p))) {
				prop_span, prop_flags, prop_name := parse_identifier_name_parts(p)
				mem_span := end_span(p, lhs_start)
				if intrinsics.unlikely(has_any_error(p)) {
					mem_span = span_enclosing(mem_span, ast.expr_span(lhs), prop_span)
				}
				lhs = alloc_static_member_expr(p, mem_span, false, lhs, prop_span, prop_flags, prop_name)
			} else {
				cont: bool
				lhs, cont = _parse_lhs_dot_slow(p, lhs, lhs_start)
				if !cont {
					break lhs_loop
				}
			}

		case .L_Paren:
			call_pure := leading_pure || take_pure_comment(p)
			leading_pure = false
			args := parse_call_arguments(p)
			call_span := end_span(p, lhs_start)
			if intrinsics.unlikely(has_any_error(p)) {
				call_span = span_enclosing(call_span, ast.expr_span(lhs))
			}
			lhs = alloc_call_expr(p, call_span, false, call_pure, lhs, nil, args)

		case .L_Brack:
			if intrinsics.unlikely(ctx_has_decorator(p.ctx)) {
				// Stage 3 decorators do not permit computed member access; `[` begins
				// a computed class element name (e.g. `@dec [key]() {}`).
				break lhs_loop
			}
			open_span := lexer.token_span(p.cur_tok)
			bump_any(p)
			prev_ctx := ctx_with(p, {.In}, {.Decorator})
			expr := parse_expr(p)
			ctx_restore(p, prev_ctx)
			_ = expect_closing(p, .R_Brack, open_span)
			comp_span := end_span(p, lhs_start)
			if intrinsics.unlikely(has_any_error(p)) {
				comp_span = span_enclosing(comp_span, ast.expr_span(lhs), ast.expr_span(expr))
			}
			lhs = alloc_node(
				p,
				ast.Computed_Member_Expr{
					span       = comp_span,
					optional   = false,
					object     = lhs,
					expression = expr,
				},
				.Computed_Member_Expr,
			)

		case .Question_Dot:
			cont: bool
			lhs, in_optional, leading_pure, cont = _parse_lhs_optional_chain(p, lhs, lhs_start, leading_pure)
			if !cont {
				break lhs_loop
			}

		case .Template:
			lhs = _parse_lhs_tagged_template(p, lhs, lhs_start, in_optional)
			in_optional = false

		case .Bang:
			if !is_ts(p) || lexer.token_is_on_new_line(p.cur_tok) {
				break lhs_loop
			}
			bump_any(p) // consume `!`
			nn_span := end_span(p, lhs_start)
			if intrinsics.unlikely(has_any_error(p)) {
				nn_span = enclose_span(nn_span, ast.expr_span(lhs))
			}
			lhs = alloc_node(
				p,
				ast.Ts_Non_Null_Expr{
					span       = nn_span,
					expression = lhs,
				},
				.Ts_Non_Null_Expr,
			)

		case .L_Angle:
			if !is_ts(p) {
				break lhs_loop
			}
			cont: bool
			lhs, in_optional, leading_pure, cont = _parse_lhs_ts_type_args(p, lhs, lhs_start, in_optional, leading_pure)
			if !cont {
				break lhs_loop
			}
		}
	}

	return _finish_optional_chain(p, lhs, in_optional) if intrinsics.unlikely(in_optional) else lhs
}

@(require_results)
parse_call_arguments :: proc "contextless" (p: ^Parser) -> []ast.Argument {
	open_span := lexer.token_span(p.cur_tok)
	_ = expect(p, .L_Paren)

	// 0-arg fast path: zero ctx touch, zero Small_Buf init, zero arena allocation.
	if at(p, .R_Paren) {
		bump_any(p)
		return nil
	}

	if intrinsics.unlikely(at(p, .Eof) || at(p, .Host_Stop) || has_fatal_error(p)) {
		_ = expect_closing(p, .R_Paren, open_span)
		return nil
	}

	prev_ctx := ctx_with(p, {.In}, {.Decorator, .Disallow_Arrow_Return_Type, .Disallow_As_Expr})
	if intrinsics.unlikely(at(p, .Dot3)) {
		return _parse_call_arguments_rest(p, open_span, prev_ctx, nil, false)
	}

	first := ast.expr_to_argument(parse_assignment_expression_or_higher(p))

	// 1-arg direct arena fast path: zero Small_Buf stack init or copy.
	if intrinsics.likely(at(p, .R_Paren)) {
		ctx_restore(p, prev_ctx)
		bump_any(p)
		slot := alloc_uninit_slice_1(p, ast.Argument)
		#no_bounds_check slot[0] = first
		return slot
	}

	return _parse_call_arguments_rest(p, open_span, prev_ctx, first, true)
}

@(private = "file", require_results)
_parse_call_arguments_rest :: #force_no_inline proc "contextless" (
	p: ^Parser,
	open_span: sp.Span,
	prev_ctx: Context,
	first: ast.Argument,
	has_first: bool,
) -> []ast.Argument {
	defer ctx_restore(p, prev_ctx)

	args: Small_Buf(ast.Argument, 4) = ---
	small_buf_init(&args)

	if has_first {
		small_buf_push(&args, first, p)
		if !eat(p, .Comma) {
			_ = expect_closing(p, .R_Paren, open_span)
			return small_buf_finish(p, &args)
		}
	}

	for !at(p, .R_Paren) && !at(p, .Eof) && !at(p, .Host_Stop) && !has_fatal_error(p) {
		if intrinsics.unlikely(at(p, .Dot3)) {
			sp_start := cur_start(p)
			bump_any(p)
			arg := parse_assignment_expression_or_higher(p)
			spread := alloc_node(
				p,
				ast.Spread_Element{
					span     = span_enclosing(end_span(p, sp_start), ast.expr_span(arg)),
					argument = arg,
				},
				.Spread_Element,
			)
			small_buf_push(&args, ast.Argument(spread), p)
		} else {
			arg := parse_assignment_expression_or_higher(p)
			small_buf_push(&args, ast.expr_to_argument(arg), p)
		}

		if !eat(p, .Comma) {
			break
		}
	}

	_ = expect_closing(p, .R_Paren, open_span)
	return small_buf_finish(p, &args)
}

// =============================================================================
// Primary Expressions & Literals
// =============================================================================

@(private = "file", require_results)
_parse_primary_super :: #force_no_inline proc "contextless" (p: ^Parser, tok: lexer.Token) -> ast.Expr {
	reject_escaped_keyword(p, tok)
	bump_any(p)
	sup_span := lexer.token_span(tok)
	next_k := cur_kind(p)
	if next_k != .Dot && next_k != .L_Brack && next_k != .L_Paren && next_k != .Question_Dot {
		_ = error_at(
			p,
			diag.DIAG_P_INVALID_SUPER,
			sup_span,
			"invalid_super_usage",
			expected = ". or [ or (",
			found = token_display_name(p, p.cur_tok),
		)
	}
	return alloc_node(p, ast.Super_Expr{span = sup_span}, .Super_Expr)
}

@(private = "file", require_results)
_parse_primary_async :: #force_no_inline proc "contextless" (p: ^Parser, start: u32, tok: lexer.Token) -> ast.Expr {
	if !lexer.token_is_escaped(tok) {
		lex_cp := lex_checkpoint(p)
		next := lex_next_token(p)
		if next.kind == .Function && !lexer.token_is_on_new_line(next) {
			advance_to(p, next)
			return parse_function(p, start, .Expression, true)
		}
		lex_rewind(p, lex_cp)
	}
	return parse_identifier_reference(p)
}

@(private = "file", require_results)
_parse_primary_l_angle :: #force_no_inline proc "contextless" (p: ^Parser, tok: lexer.Token) -> ast.Expr {
	if is_jsx(p) && !is_ts(p) {
		return parse_jsx_expression(p)
	}
	if p.opts.host_primary_expr_hook != nil {
		if host_expr, ok := _invoke_host_primary_expr_hook_ctx(p, tok); ok {
			return host_expr
		}
	}
	return _parse_primary_fallback(p, tok)
}

@(private = "file", cold, require_results)
_invoke_host_primary_expr_hook_ctx :: #force_no_inline proc "contextless" (
	p: ^Parser,
	tok: lexer.Token,
) -> (
	ast.Expr,
	bool,
) {
	host_lt_offset := lexer.token_span(tok).start
	end_off: u32
	payload: rawptr
	ok: bool
	{
		context = runtime.default_context()
		end_off, payload, ok = p.opts.host_primary_expr_hook(
			p.opts.host_primary_expr_user_data,
			host_lt_offset,
		)
	}
	if ok && end_off > host_lt_offset {
		max_host_end := p.base_offset + u32(len(p.lex.bytes))
		clamped_end := min(end_off, max_host_end)
		local_end := clamped_end - p.base_offset
		lexer.seek_offset(&p.lex, local_end)
		p.lex.trivia.previous_token = {}
		p.prev_token_end = clamped_end
		p.cur_tok = lex_next_token(p)
		return alloc_node(
			p,
			ast.Host_Expr{
				span    = sp.from_bounds(host_lt_offset, clamped_end),
				payload = payload,
			},
			.Host_Expr,
		), true
	}
	return nil, false
}

@(private = "file", cold, require_results)
_parse_primary_fallback :: #force_no_inline proc "contextless" (p: ^Parser, tok: lexer.Token) -> ast.Expr {
	if tok.kind == .Host_Stop {
		// Preserve cur_tok at Host_Stop so embedded host scanners (Svelte/Vue/JSX) resume cleanly.
		tok_span := lexer.token_span(tok)
		idx := error_at(
			p,
			diag.DIAG_P_UNEXPECTED_TOKEN,
			tok_span,
			"unexpected_host_stop",
			expected = "expression",
			found = "host_stop",
		)
		return make_invalid_expr(p, tok_span, idx)
	}

	if is_identifier_reference(p, tok.kind) {
		return parse_identifier_reference(p)
	}

	if lexer.token_is_escaped(tok) && lexer.kind_is_reserved_keyword(tok.kind) {
		tok_span := lexer.token_span(tok)
		idx := error_at(
			p,
			diag.DIAG_P_ESCAPED_KEYWORD,
			tok_span,
			"escaped_reserved_keyword",
			found = token_display_name(p, tok),
		)
		bump_any(p)
		return make_invalid_expr(p, tok_span, idx)
	}

	tok_span := lexer.token_span(tok)
	unexpected(p)
	diag_idx := u32(len(p.bag.items) - 1) if (p.bag != nil && len(p.bag.items) > 0) else 0
	return make_invalid_expr(p, tok_span, diag_idx)
}

@(require_results)
parse_primary_expression :: proc "contextless" (p: ^Parser) -> ast.Expr {
	tok := p.cur_tok
	start := tok.start

	#partial switch tok.kind {
	case .Ident:
		return parse_identifier_reference(p)

	case .L_Paren:
		pure := take_no_side_effects_comment(p)
		return parse_cover_paren_or_arrow(p, pure)

	case .L_Curly:
		return parse_object_expression(p)

	case .L_Brack:
		return parse_array_expression(p)

	case .Str:
		return parse_string_literal(p)

	case .Decimal, .Float, .Binary, .Octal, .Hex, .Pos_Exp, .Neg_Exp:
		return parse_numeric_literal(p)

	case .This:
		reject_escaped_keyword(p, tok)
		node := alloc_node(p, ast.This_Expr{span = lexer.token_span(tok)}, .This_Expr)
		bump_any(p)
		return node

	case .True:
		reject_escaped_keyword(p, tok)
		node := alloc_node(p, ast.Boolean_Literal{span = lexer.token_span(tok), value = true}, .Boolean_Literal)
		bump_any(p)
		return node

	case .False:
		reject_escaped_keyword(p, tok)
		node := alloc_node(p, ast.Boolean_Literal{span = lexer.token_span(tok), value = false}, .Boolean_Literal)
		bump_any(p)
		return node

	case .Null:
		reject_escaped_keyword(p, tok)
		node := alloc_node(p, ast.Null_Literal{span = lexer.token_span(tok)}, .Null_Literal)
		bump_any(p)
		return node

	case .No_Sub_Template, .Template_Head:
		return parse_template_literal(p, false)

	case .Slash, .Slash_Eq:
		return parse_regexp_literal(p)

	case .Function:
		return parse_function(p, start, .Expression, false)

	case .Async:
		return _parse_primary_async(p, start, tok)

	case .Super:
		return _parse_primary_super(p, tok)

	case .Decimal_BigInt, .Binary_BigInt, .Octal_BigInt, .Hex_BigInt:
		return parse_bigint_literal(p)

	case .Class:
		return parse_class_expression(p, start, nil)

	case .At:
		decs := parse_decorators(p)
		return parse_class_expression(p, start, decs)

	case .Import:
		return _parse_import_meta_or_expr(p, start)

	case .Percent:
		if p.opts.allow_v8_intrinsics {
			return _parse_v8_intrinsic(p, start)
		}

	case .L_Angle:
		return _parse_primary_l_angle(p, tok)
	}

	return _parse_primary_fallback(p, tok)
}

@(require_results)
parse_identifier_name_parts :: #force_inline proc "contextless" (
	p: ^Parser,
) -> (
	span: sp.Span,
	flags: ast.Ident_Flags,
	name: string,
) {
	tok := p.cur_tok
	span = lexer.token_span(tok)
	name = cur_ident_str(p)
	if intrinsics.unlikely(lexer.token_is_escaped(tok)) {
		flags += {.Has_Escapes}
	}
	bump_any(p)
	return span, flags, name
}

@(require_results)
parse_identifier_name :: #force_inline proc "contextless" (p: ^Parser) -> ^ast.Ident_Name {
	span, flags, name := parse_identifier_name_parts(p)
	return alloc_ident_name(p, span, flags, name)
}

@(require_results)
parse_identifier_reference :: #force_inline proc "contextless" (p: ^Parser) -> ^ast.Ident_Ref {
	tok := p.cur_tok
	span := lexer.token_span(tok)
	name := cur_ident_str(p)
	if intrinsics.unlikely(tok.kind == .Await) && !ctx_has_await(p.ctx) {
		p.state.mentions_await = true
		p.state.encountered_await_identifier = true
	}
	bump_any(p)
	return alloc_ident_ref(p, span, name)
}

@(require_results)
parse_private_identifier :: proc "contextless" (p: ^Parser) -> ^ast.Private_Ident {
	tok := p.cur_tok
	span := lexer.token_span(tok)
	name := cur_ident_str(p)
	flags: ast.Ident_Flags
	if lexer.token_is_escaped(tok) {
		flags += {.Has_Escapes}
	}
	bump_any(p)
	return alloc_node(p, ast.Private_Ident{span = span, flags = flags, name = name}, .Private_Ident)
}

@(require_results)
parse_numeric_literal :: proc "contextless" (p: ^Parser) -> ^ast.Numeric_Literal #no_bounds_check {
	tok := p.cur_tok
	span := lexer.token_span(tok)
	raw := cur_src(p)
	has_sep := lexer.token_has_separator(tok)

	// Fast path: 1..=15 digit decimal integer without separators (exact in IEEE-754 f64; ~95% of numbers).
	if intrinsics.likely(tok.kind == .Decimal && !has_sep && len(raw) >= 1 && len(raw) <= 15) {
		bytes := raw_data(raw)
		n := len(raw)
		flags: ast.Numeric_Lit_Flags
		if intrinsics.unlikely(n > 1 && bytes[0] == '0') {
			flags += {.Has_Leading_Zero}
		}
		acc: u64 = 0
		for i in 0 ..< n {
			acc = acc * 10 + u64(bytes[i] - '0')
		}
		bump_any(p)
		return alloc_numeric_literal(p, span, .Decimal, flags, f64(acc), raw)
	}

	return _parse_numeric_literal_slow(p, tok, span, raw, has_sep)
}

@(private = "file", require_results)
_parse_numeric_literal_slow :: #force_no_inline proc "contextless" (
	p: ^Parser,
	tok: lexer.Token,
	span: sp.Span,
	raw: string,
	has_sep: bool,
) -> ^ast.Numeric_Literal {
	flags: ast.Numeric_Lit_Flags
	if has_sep {
		flags += {.Has_Separator}
	}

	base: ast.Numeric_Base
	val: f64

	#partial switch tok.kind {
	case .Binary:
		base = .Binary
		val, _ = lex_parse_int(raw, .Binary, has_sep)
	case .Octal:
		if len(raw) >= 2 && (raw[1] == 'o' || raw[1] == 'O') {
			base = .Octal
		} else {
			base = .Legacy_Octal
			flags += {.Has_Leading_Zero}
		}
		val, _ = lex_parse_int(raw, .Octal, has_sep)
	case .Hex:
		base = .Hex
		val, _ = lex_parse_int(raw, .Hex, has_sep)
	case .Decimal:
		base = .Decimal
		if len(raw) > 1 && raw[0] == '0' {
			flags += {.Has_Leading_Zero}
		}
		val, _ = lex_parse_int(raw, .Decimal, has_sep)
	case .Float:
		base = .Decimal_Float
		if len(raw) > 1 && raw[0] == '0' && raw[1] >= '0' && raw[1] <= '9' {
			flags += {.Has_Leading_Zero}
		}
		if lexer.token_has_exponent(tok) {
			flags += {.Has_Exponent}
		}
		val, _ = lex_parse_float(raw, has_sep, p.alloc)
	case .Pos_Exp, .Neg_Exp:
		base = .Decimal_Float
		flags += {.Has_Exponent}
		if len(raw) > 1 && raw[0] == '0' && raw[1] >= '0' && raw[1] <= '9' {
			flags += {.Has_Leading_Zero}
		}
		val, _ = lex_parse_float(raw, has_sep, p.alloc)
	}

	bump_any(p)
	return alloc_numeric_literal(p, span, base, flags, val, raw)
}

@(require_results)
parse_bigint_literal :: proc "contextless" (p: ^Parser) -> ^ast.BigInt_Literal {
	tok := p.cur_tok
	span := lexer.token_span(tok)
	raw := cur_src(p)

	flags: ast.BigInt_Lit_Flags
	if lexer.token_has_separator(tok) {
		flags += {.Has_Separator}
	}

	base := ast.Numeric_Base.Decimal
	#partial switch tok.kind {
	case .Binary_BigInt:
		base = .Binary
	case .Octal_BigInt:
		base = .Octal
	case .Hex_BigInt:
		base = .Hex
	}

	val, _ := lex_parse_bigint_canonical(raw, tok.kind, p.alloc)
	bump_any(p)
	return alloc_node(
		p,
		ast.BigInt_Literal{
			span  = span,
			base  = base,
			flags = flags,
			value = val,
			raw   = raw,
		},
		.BigInt_Literal,
	)
}

@(require_results)
parse_string_literal :: proc "contextless" (p: ^Parser) -> ^ast.String_Literal {
	tok := p.cur_tok
	span := lexer.token_span(tok)
	raw := cur_src(p)

	flags: ast.String_Lit_Flags
	if len(raw) > 0 && raw[0] == '\'' {
		flags += {.Single_Quote}
	}

	val: str.JS_String
	if intrinsics.likely(!lexer.token_is_escaped(tok)) {
		if intrinsics.likely(len(raw) >= 2) {
			#no_bounds_check val = str.JS_String(raw[1:len(raw) - 1])
		}
	} else {
		val = cur_string_val(p)
		flags += {.Has_Escapes}
		if lexer.token_has_lone_surrogate(tok) {
			flags += {.Has_Lone_Surrogate}
		}
		if lexer.token_has_legacy_octal(tok) {
			flags += {.Has_Legacy_Octal}
			error_on_module(p, diag.Diagnostic{
				span     = span,
				code     = diag.DIAG_L_LEGACY_OCTAL,
				severity = .Error,
				tag      = "legacy_octal_escape_in_module",
			})
		}
	}

	bump_any(p)
	return alloc_string_literal(p, span, flags, val, raw)
}

@(require_results)
parse_regexp_literal :: #force_no_inline proc "contextless" (p: ^Parser) -> ^ast.RegExp_Literal {
	diag_before := len(p.bag.items) if p.bag != nil else 0
	pattern, flags := read_regex(p)

	lit_flags: ast.RegExp_Lit_Flags
	if p.bag != nil {
		for i in diag_before ..< len(p.bag.items) {
			c := p.bag.items[i].code
			if c == diag.DIAG_R_INVALID_FLAGS {
				lit_flags += {.Has_Invalid_Flags}
			} else if c == diag.DIAG_L_UNTERMINATED_REGEX || (u16(c) >= 4002 && u16(c) <= 4999) {
				lit_flags += {.Has_Invalid_Pattern}
			}
		}
	}

	span := lexer.token_span(p.cur_tok)
	if .Unicode in flags && .Unicode_Sets in flags {
		lit_flags += {.Has_Invalid_Flags}
		_ = error_at(
			p,
			diag.DIAG_R_INVALID_FLAGS,
			span,
			"incompatible_regex_flags",
			found = "uv",
		)
	}

	if !p.opts.skip_regex_validation &&
		!(.Has_Invalid_Flags in lit_flags) &&
		!(.Has_Invalid_Pattern in lit_flags) {
		if !_validate_regex_pattern_ctx(p, pattern, flags, span.start + 1) {
			lit_flags += {.Has_Invalid_Pattern}
		}
	}

	raw := cur_src(p)
	bump_any(p)
	return alloc_node(
		p,
		ast.RegExp_Literal{
			span      = span,
			flags     = flags,
			lit_flags = lit_flags,
			pattern   = pattern,
			raw       = raw,
		},
		.RegExp_Literal,
	)
}

@(private = "file", cold, require_results)
_validate_regex_pattern_ctx :: #force_no_inline proc "contextless" (
	p: ^Parser,
	pattern: string,
	flags: ast.RegExp_Flags,
	pattern_base_offset: u32,
) -> bool {
	#assert(size_of(ast.RegExp_Flags) == size_of(regex.Flags))
	context = runtime.default_context()
	return regex.validate_pattern(
		p.a,
		pattern,
		transmute(regex.Flags)flags,
		regex.Parse_Options{
			pattern_base_offset = pattern_base_offset,
			source_id           = p.sf.id if p.sf != nil else sp.SOURCE_ID_NONE,
		},
		p.bag,
	)
}

@(require_results)
parse_template_literal :: #force_no_inline proc "contextless" (p: ^Parser, tagged: bool) -> ^ast.Template_Literal {
	start := cur_start(p)

	if at(p, .No_Sub_Template) {
		quasis := alloc_uninit_slice_1(p, ast.Template_Element)
		_make_template_element_into(p, &quasis[0], p.cur_tok, true, tagged)
		bump_any(p)
		tpl_span := end_span(p, start)
		if intrinsics.unlikely(has_any_error(p)) {
			tpl_span = span_enclosing(tpl_span, quasis[0].span)
		}
		return alloc_node(
			p,
			ast.Template_Literal{
				span   = tpl_span,
				quasis = quasis,
			},
			.Template_Literal,
		)
	}

	quasis: Small_Buf(ast.Template_Element, 4) = ---
	small_buf_init(&quasis)
	exprs: Small_Buf(ast.Expr, 4) = ---
	small_buf_init(&exprs)

	if head_slot := small_buf_push_slot(&quasis, p); head_slot != nil {
		_make_template_element_into(p, head_slot, p.cur_tok, false, tagged)
	} else {
		handle_oom(p)
	}
	bump_any(p) // consume Template_Head

	prev_ctx := ctx_with(p, {.In}, {.Decorator})
	defer ctx_restore(p, prev_ctx)

	for !has_fatal_error(p) {
		expr := parse_expr(p)
		small_buf_push(&exprs, expr, p)

		if intrinsics.unlikely(!at(p, .R_Curly)) {
			_ = expect(p, .R_Curly)
			if tail_slot := small_buf_push_slot(&quasis, p); tail_slot != nil {
				init_template_element_slot(p, tail_slot, sp.empty_at(p.prev_token_end), {.Tail}, "", "")
			} else {
				handle_oom(p)
			}
			break
		}

		re_lex_template_substitution_tail(p)
		k := cur_kind(p)
		if intrinsics.likely(k == .Template_Tail || k == .Template_Middle) {
			is_tail := k == .Template_Tail
			if slot := small_buf_push_slot(&quasis, p); slot != nil {
				_make_template_element_into(p, slot, p.cur_tok, is_tail, tagged)
			} else {
				handle_oom(p)
			}
			bump_any(p)
			if is_tail {
				break
			}
			continue
		}

		// Unterminated template literal (lexer already reported DIAG_L_UNTERMINATED_TEMPLATE).
		if tail_slot := small_buf_push_slot(&quasis, p); tail_slot != nil {
			init_template_element_slot(p, tail_slot, sp.empty_at(p.prev_token_end), {.Tail}, "", "")
		} else {
			handle_oom(p)
		}
		break
	}

	q_slice := small_buf_finish(p, &quasis)
	e_slice := small_buf_finish(p, &exprs)
	tpl_span := end_span(p, start)
	if intrinsics.unlikely(has_any_error(p)) {
		if len(q_slice) > 0 {
			tpl_span = span_enclosing(tpl_span, q_slice[len(q_slice) - 1].span)
		}
		if len(e_slice) > 0 {
			tpl_span = span_enclosing(tpl_span, ast.expr_span(e_slice[len(e_slice) - 1]))
		}
	}
	return alloc_node(
		p,
		ast.Template_Literal{
			span        = tpl_span,
			quasis      = q_slice,
			expressions = e_slice,
		},
		.Template_Literal,
	)
}

@(require_results)
parse_array_expression :: #force_no_inline proc "contextless" (p: ^Parser) -> ^ast.Array_Expr {
	start := cur_start(p)
	open_span := lexer.token_span(p.cur_tok)
	if !enter_depth(p) {
		return alloc_node(p, ast.Array_Expr{span = open_span}, .Array_Expr)
	}
	defer exit_depth(p)

	_ = expect(p, .L_Brack)

	prev_ctx := ctx_with(p, {.In}, {.Decorator, .Disallow_Arrow_Return_Type, .Disallow_As_Expr})
	defer ctx_restore(p, prev_ctx)

	elems: Small_Buf(ast.Array_Elem, 12) = ---
	small_buf_init(&elems)

	for !at(p, .R_Brack) && !at(p, .Eof) && !at(p, .Host_Stop) && !has_fatal_error(p) {
		if at(p, .Comma) {
			el_span := sp.empty_at(cur_start(p))
			bump_any(p)
			el := alloc_node(p, ast.Elision{span = el_span}, .Elision)
			small_buf_push(&elems, ast.Array_Elem(el), p)
			continue
		}

		if at(p, .Dot3) {
			sp_start := cur_start(p)
			bump_any(p)
			arg := parse_assignment_expression_or_higher(p)
			spread := alloc_node(
				p,
				ast.Spread_Element{
					span     = span_enclosing(end_span(p, sp_start), ast.expr_span(arg)),
					argument = arg,
				},
				.Spread_Element,
			)
			small_buf_push(&elems, ast.Array_Elem(spread), p)

			if at(p, .Comma) {
				comma_span := lexer.token_span(p.cur_tok)
				bump_any(p)
				if at(p, .R_Brack) {
					state_set_trailing_comma(&p.state, start, comma_span)
					break
				}
				continue
			}
			break
		}

		el := parse_assignment_expression_or_higher(p)
		small_buf_push(&elems, ast.expr_to_array_elem(el), p)

		if !eat(p, .Comma) {
			break
		}
	}

	_ = expect_closing(p, .R_Brack, open_span)
	elem_slice := small_buf_finish(p, &elems)
	arr_span := end_span(p, start)
	if len(elem_slice) > 0 {
		arr_span = span_enclosing(arr_span, ast.array_elem_span(elem_slice[len(elem_slice) - 1]))
	}
	return alloc_node(
		p,
		ast.Array_Expr{
			span     = arr_span,
			elements = elem_slice,
		},
		.Array_Expr,
	)
}

// =============================================================================
// Decorators & Dynamic Import
// =============================================================================

// Parse zero or more Stage 3 JS decorators (`@ident`, `@a.b`, `@a.b(args)`, `@(expr)`).
@(require_results)
parse_decorators :: #force_no_inline proc "contextless" (p: ^Parser) -> []^ast.Decorator {
	if !at(p, .At) {
		return nil
	}

	decs: Small_Buf(^ast.Decorator, 4) = ---
	small_buf_init(&decs)
	for at(p, .At) && !has_fatal_error(p) {
		dec_start := cur_start(p)
		bump_any(p) // consume `@`

		expr: ast.Expr
		if is_ts(p) {
			// TypeScript accepts any LeftHandSideExpression (excluding `[` computed member via `.Decorator`).
			dec_ctx := ctx_with(p, {.Decorator}, {.Disallow_Arrow_Return_Type, .Disallow_As_Expr})
			expr = parse_lhs_expression_or_higher(p)
			ctx_restore(p, dec_ctx)
		} else if at(p, .L_Paren) {
			p_start := cur_start(p)
			open_span := lexer.token_span(p.cur_tok)
			bump_any(p)
			inner_ctx := ctx_with(p, {.In}, {.Decorator, .Disallow_Arrow_Return_Type, .Disallow_As_Expr})
			inner := parse_expr(p)
			ctx_restore(p, inner_ctx)
			_ = expect_closing(p, .R_Paren, open_span)
			if !p.opts.omit_parens {
				expr = alloc_node(
					p,
					ast.Paren_Expr{
						span       = span_enclosing(end_span(p, p_start), ast.expr_span(inner)),
						expression = inner,
					},
					.Paren_Expr,
				)
			} else {
				expr = inner
			}
			// Reject `@(a)()`, `@(a).b`, `@(a)[b]`, `@(a)?.b`.
			if at(p, .Dot) ||
				at(p, .Question_Dot) ||
				(at(p, .L_Paren) && !lexer.token_is_on_new_line(p.cur_tok)) {
				_ = error_at(
					p,
					diag.DIAG_P_INVALID_DECORATOR,
					lexer.token_span(p.cur_tok),
					"invalid_decorator_postfix",
				)
				dec_ctx := ctx_with(p, {.Decorator})
				expr = parse_lhs_expression_rest(p, expr, p_start, false, false)
				ctx_restore(p, dec_ctx)
			}
		} else {
			dec_ctx := ctx_with(p, {.Decorator})
			expr = parse_lhs_expression_or_higher(p)
			ctx_restore(p, dec_ctx)
			_validate_decorator_expr(p, expr)
		}

		dec := alloc_node(
			p,
			ast.Decorator{
				span       = span_enclosing(end_span(p, dec_start), ast.expr_span(expr)),
				expression = expr,
			},
			.Decorator,
		)
		small_buf_push(&decs, dec, p)
	}

	return small_buf_finish(p, &decs)
}

// Parse dynamic `import(specifier, options?)`, `import.source(...)`, or `import.defer(...)`.
@(require_results)
parse_import_expression :: proc "contextless" (p: ^Parser, start: u32, phase: ast.Import_Phase) -> ast.Expr {
	open_span := lexer.token_span(p.cur_tok)
	_ = expect(p, .L_Paren)

	prev_ctx := ctx_with(p, {.In}, {.Decorator, .Disallow_Arrow_Return_Type, .Disallow_As_Expr})
	defer ctx_restore(p, prev_ctx)

	src: ast.Expr = nil
	opts_expr: ast.Expr = nil

	if at(p, .R_Paren) {
		idx := error_at(
			p,
			diag.DIAG_P_INVALID_DYNAMIC_IMPORT,
			end_span(p, start),
			"dynamic_import_missing_specifier",
			expected = "module_specifier",
		)
		src = make_invalid_expr(p, sp.empty_at(cur_start(p)), idx)
	} else {
		if at(p, .Dot3) {
			_ = error_at(
				p,
				diag.DIAG_P_INVALID_DYNAMIC_IMPORT,
				lexer.token_span(p.cur_tok),
				"dynamic_import_spread_not_allowed",
				found = "...",
			)
			bump_any(p)
		}
		src = parse_assignment_expression_or_higher(p)

		if eat(p, .Comma) && !at(p, .R_Paren) && !has_fatal_error(p) {
			if at(p, .Dot3) {
				_ = error_at(
					p,
					diag.DIAG_P_INVALID_DYNAMIC_IMPORT,
					lexer.token_span(p.cur_tok),
					"dynamic_import_spread_not_allowed",
					found = "...",
				)
				bump_any(p)
			}
			opts_expr = parse_assignment_expression_or_higher(p)

			if eat(p, .Comma) && !at(p, .R_Paren) && !has_fatal_error(p) {
				_ = error_at(
					p,
					diag.DIAG_P_INVALID_DYNAMIC_IMPORT,
					lexer.token_span(p.cur_tok),
					"dynamic_import_too_many_args",
				)
				for !at(p, .R_Paren) && !at(p, .Eof) && !at(p, .Host_Stop) && !has_fatal_error(p) {
					_ = parse_assignment_expression_or_higher(p)
					if !eat(p, .Comma) {
						break
					}
				}
			}
		}
	}

	_ = expect_closing(p, .R_Paren, open_span)

	ie_span := span_enclosing(end_span(p, start), ast.expr_span(src))
	if opts_expr != nil {
		ie_span = span_enclosing(ie_span, ast.expr_span(opts_expr))
	}
	ie := alloc_node(
		p,
		ast.Import_Expr{
			span    = ie_span,
			phase   = phase,
			source  = src,
			options = opts_expr,
		},
		.Import_Expr,
	)
	visit_import_expression(&p.module_builder, p, ie)
	return ie
}

// =============================================================================
// File-Private Helpers
// =============================================================================

@(private = "file", require_results)
_is_expr_parenthesized :: #force_inline proc "contextless" (expr: ast.Expr, expr_start: u32) -> bool {
	if _, is_paren := expr.(^ast.Paren_Expr); is_paren {
		return true
	}
	s := ast.expr_span(expr)
	return !sp.is_none(s) && expr_start < s.start
}

@(private = "file", require_results)
_is_cover_await_ident_delimiter :: #force_inline proc "contextless" (k: lexer.Token_Kind) -> bool {
	#partial switch k {
	case .R_Paren, .R_Brack, .R_Curly, .Comma, .Colon, .Eq:
		return true
	}
	return false
}

@(private = "file", require_results)
_is_yield_expression :: proc "contextless" (p: ^Parser) -> bool {
	if !at(p, .Yield) || lexer.token_is_escaped(p.cur_tok) {
		return false
	}
	if ctx_has_yield(p.ctx) {
		return true
	}
	next := peek_token(p)
	if lexer.token_is_on_new_line(next) {
		return false
	}
	return is_after_await_or_yield(next.kind) && (next.kind != .Of || ctx_has_in(p.ctx))
}

@(private = "file", require_results)
_is_yield_terminator :: #force_inline proc "contextless" (p: ^Parser) -> bool {
	#partial switch cur_kind(p) {
	case .Semicolon, .R_Curly, .R_Paren, .R_Brack, .Colon, .Comma, .Eof, .Host_Stop:
		return true
	case .In:
		return !ctx_has_in(p.ctx)
	}
	return false
}

@(private = "file", require_results)
_parse_await_expression :: #force_no_inline proc "contextless" (p: ^Parser, start: u32) -> (ast.Expr, bool) {
	if !enter_depth(p) {
		return make_invalid_expr(p, lexer.token_span(p.cur_tok), 0), true
	}
	defer exit_depth(p)

	if ctx_has_await(p.ctx) {
		// Inside cover_depth > 0, recover gracefully if `await` is followed by a delimiter
		// (e.g. `async (await) => {}` or `({ await })`).
		if p.state.cover_depth > 0 {
			next := peek_token(p)
			if _is_cover_await_ident_delimiter(next.kind) {
				_ = error_at(
					p,
					diag.DIAG_P_INVALID_AWAIT,
					lexer.token_span(p.cur_tok),
					"await_as_identifier",
					found = "await",
				)
				return parse_identifier_reference(p), true
			}
		}
		p.state.mentions_await = true
		if ctx_has_disallow_await_expr(p.ctx) {
			_ = error_at(
				p,
				diag.DIAG_P_INVALID_AWAIT,
				lexer.token_span(p.cur_tok),
				"await_in_disallowed_context",
				found = "await",
			)
		}
		bump_any(p)
		arg := parse_unary_expression_or_higher(p)
		return alloc_node(
			p,
			ast.Await_Expr{
				span     = span_enclosing(end_span(p, start), ast.expr_span(arg)),
				argument = arg,
			},
			.Await_Expr,
		), true
	}

	// Outside `.Await` context: check for unambiguous `await <expr>`.
	next := peek_token(p)
	is_unambiguous :=
		!lexer.token_is_on_new_line(next) &&
		next.kind != .Of &&
		next.kind != .Using &&
		(next.kind == .Tilde || (next.kind == .Bang && !is_ts(p)) || is_after_await_or_yield(next.kind))
	if is_unambiguous {
		p.state.mentions_await = true
		await_span := lexer.token_span(p.cur_tok)
		if ctx_has_top_level(p.ctx) {
			if p.sf == nil || p.sf.desc.module_kind == .Unambiguous {
				p.state.has_module_syntax = true
			}
			error_on_script(
				p,
				diag.Diagnostic{
					span     = await_span,
					code     = diag.DIAG_P_INVALID_AWAIT,
					severity = .Error,
					tag      = "top_level_await_in_script",
					hint     = "use_module_goal",
				},
			)
		} else {
			_ = error_at(p, diag.DIAG_P_INVALID_AWAIT, await_span, "await_outside_async")
		}
		bump_any(p)
		prev_ctx := ctx_with(p, {.Await})
		arg := parse_unary_expression_or_higher(p)
		ctx_restore(p, prev_ctx)
		return alloc_node(
			p,
			ast.Await_Expr{
				span     = span_enclosing(end_span(p, start), ast.expr_span(arg)),
				argument = arg,
			},
			.Await_Expr,
		), true
	}

	p.state.mentions_await = true
	return nil, false
}

@(private = "file", require_results)
_parse_v8_intrinsic :: #force_no_inline proc "contextless" (p: ^Parser, start: u32) -> ast.Expr {
	bump_any(p) // consume `%`
	name := parse_identifier_name(p)
	args := parse_call_arguments(p)
	return alloc_node(
		p,
		ast.V8_Intrinsic_Expr{
			span      = span_enclosing(end_span(p, start), name.span),
			name      = name,
			arguments = args,
		},
		.V8_Intrinsic_Expr,
	)
}

@(private = "file", require_results)
_parse_yield_expression :: #force_no_inline proc "contextless" (p: ^Parser) -> ^ast.Yield_Expr {
	start := cur_start(p)
	yield_span := lexer.token_span(p.cur_tok)
	if !ctx_has_yield(p.ctx) {
		_ = error_at(p, diag.DIAG_P_INVALID_YIELD, yield_span, "yield_outside_generator")
	} else if ctx_has_disallow_yield_expr(p.ctx) {
		_ = error_at(p, diag.DIAG_P_INVALID_YIELD, yield_span, "yield_in_formal_params")
	}
	bump_any(p) // consume `yield`

	delegate := false
	argument: ast.Expr = nil
	if !lexer.token_is_on_new_line(p.cur_tok) {
		delegate = eat(p, .Star)
		if delegate || !_is_yield_terminator(p) {
			prev_ctx := ctx_with(p, {.Yield})
			argument = parse_assignment_expression_or_higher(p)
			ctx_restore(p, prev_ctx)
		}
	}

	span := end_span(p, start)
	if argument != nil {
		span = span_enclosing(span, ast.expr_span(argument))
	}
	return alloc_node(
		p,
		ast.Yield_Expr{
			span     = span,
			delegate = delegate,
			argument = argument,
		},
		.Yield_Expr,
	)
}

@(private = "file", require_results)
_parse_new_or_new_target :: #force_no_inline proc "contextless" (p: ^Parser, start: u32, pure: bool) -> ast.Expr {
	bump_any(p) // consume `new`

	if eat(p, .Dot) {
		if at(p, .Target) && !lexer.token_is_escaped(p.cur_tok) {
			bump_any(p)
			nt_span := end_span(p, start)
			if !ctx_has_new_target(p.ctx) {
				_ = error_at(
					p,
					diag.DIAG_P_INVALID_NEW_TARGET,
					nt_span,
					"new_target_outside_function",
				)
			}
			return alloc_node(p, ast.New_Target{span = nt_span}, .New_Target)
		}

		idx := _fail_or_error(
			p,
			diag.Diagnostic{
				span     = lexer.token_span(p.cur_tok),
				code     = diag.DIAG_P_INVALID_NEW_TARGET,
				severity = .Error,
				tag      = "invalid_new_meta_property",
				expected = "target",
				found    = token_display_name(p, p.cur_tok),
			},
		)
		if !has_fatal_error(p) && lexer.kind_is_identifier_name(cur_kind(p)) {
			bump_any(p)
		}
		return make_invalid_expr(p, end_span(p, start), idx)
	}

	callee_start := cur_start(p)
	callee, has_unparen_import := _parse_new_callee(p)
	if has_unparen_import {
		_ = error_at(
			p,
			diag.DIAG_P_INVALID_DYNAMIC_IMPORT,
			span_enclosing(end_span(p, start), ast.expr_span(callee)),
			"new_dynamic_import",
			hint = "wrap_import_in_parentheses",
		)
	}
	if _, is_super := callee.(^ast.Super_Expr); is_super {
		_ = error_at(
			p,
			diag.DIAG_P_INVALID_SUPER,
			ast.expr_span(callee),
			"new_super",
		)
	}

	type_args: ^ast.Ts_Type_Parameter_Instantiation
	if is_ts(p) {
		callee, type_args = split_unparenthesized_instantiation(callee, callee_start)
	}

	args: []ast.Argument = nil
	if !has_fatal_error(p) && at(p, .L_Paren) {
		args = parse_call_arguments(p)
	}

	new_span := span_enclosing(end_span(p, start), ast.expr_span(callee))
	if type_args != nil {
		new_span = enclose_span(new_span, type_args.span)
	}
	return alloc_node(
		p,
		ast.New_Expr{
			span           = new_span,
			pure           = pure,
			callee         = callee,
			type_arguments = type_args,
			arguments      = args,
		},
		.New_Expr,
	)
}

// Parse the MemberExpression / NewExpression callee of `new` (stops before `(`, disallows `?.`).
@(private = "file", require_results)
_parse_new_callee :: proc "contextless" (p: ^Parser) -> (callee: ast.Expr, has_unparen_import: bool) {
	if !enter_depth(p) {
		return make_invalid_expr(p, lexer.token_span(p.cur_tok), 0), false
	}
	defer exit_depth(p)

	start := cur_start(p)
	lhs: ast.Expr
	if at(p, .New) && !lexer.token_is_escaped(p.cur_tok) {
		pure := take_pure_comment(p)
		lhs = _parse_new_or_new_target(p, start, pure)
	} else {
		lhs = parse_primary_expression(p)
		if _, is_imp := lhs.(^ast.Import_Expr); is_imp && !_is_expr_parenthesized(lhs, start) {
			has_unparen_import = true
		}
	}

	for !has_fatal_error(p) {
		#partial switch cur_kind(p) {
		case .Dot:
			bump_any(p)
			if at(p, .Private_Ident) {
				if _, is_super := lhs.(^ast.Super_Expr); is_super {
					_ = error_at(
						p,
						diag.DIAG_P_INVALID_SUPER,
						lexer.token_span(p.cur_tok),
						"super_private_field",
					)
				}
				field := parse_private_identifier(p)
				lhs = alloc_node(
					p,
					ast.Private_Field_Expr{
						span   = span_enclosing(end_span(p, start), ast.expr_span(lhs), field.span),
						object = lhs,
						field  = field,
					},
					.Private_Field_Expr,
				)
			} else if lexer.kind_is_identifier_name(cur_kind(p)) {
				prop_span, prop_flags, prop_name := parse_identifier_name_parts(p)
				lhs = alloc_static_member_expr(
					p,
					span_enclosing(end_span(p, start), ast.expr_span(lhs), prop_span),
					false,
					lhs,
					prop_span,
					prop_flags,
					prop_name,
				)
			} else {
				err_span := lexer.token_span(p.cur_tok)
				_ = _fail_or_error(
					p,
					diag.Diagnostic{
						span     = err_span,
						code     = diag.DIAG_P_EXPECTED_TOKEN,
						severity = .Error,
						tag      = "expected_property_name",
						expected = "identifier",
						found    = token_display_name(p, p.cur_tok),
					},
				)
				return lhs, has_unparen_import
			}

		case .L_Brack:
			open_span := lexer.token_span(p.cur_tok)
			bump_any(p)
			prev_ctx := ctx_with(p, {.In}, {.Decorator})
			expr := parse_expr(p)
			ctx_restore(p, prev_ctx)
			_ = expect_closing(p, .R_Brack, open_span)
			lhs = alloc_node(
				p,
				ast.Computed_Member_Expr{
					span       = span_enclosing(end_span(p, start), ast.expr_span(lhs), ast.expr_span(expr)),
					object     = lhs,
					expression = expr,
				},
				.Computed_Member_Expr,
			)

		case .No_Sub_Template, .Template_Head:
			quasi := parse_template_literal(p, true)
			lhs = alloc_node(
				p,
				ast.Tagged_Template_Expr{
					span  = span_enclosing(end_span(p, start), ast.expr_span(lhs), quasi.span),
					tag   = lhs,
					quasi = quasi,
				},
				.Tagged_Template_Expr,
			)

		case .Question_Dot:
			// Optional chaining is forbidden inside `new` callee.
			_ = error_at(
				p,
				diag.DIAG_P_INVALID_OPTIONAL_CHAIN,
				lexer.token_span(p.cur_tok),
				"optional_chain_in_new",
			)
			lhs = parse_lhs_expression_rest(p, lhs, start, false, false)
			return lhs, has_unparen_import

		case .Bang:
			if !is_ts(p) || lexer.token_is_on_new_line(p.cur_tok) {
				return lhs, has_unparen_import
			}
			bump_any(p)
			lhs = alloc_node(
				p,
				ast.Ts_Non_Null_Expr{
					span       = enclose_span(end_span(p, start), ast.expr_span(lhs)),
					expression = lhs,
				},
				.Ts_Non_Null_Expr,
			)

		case .L_Angle, .Shift_Left:
			if !is_ts(p) {
				return lhs, has_unparen_import
			}
			type_args := try_parse_type_arguments_in_expression(p)
			if type_args == nil {
				return lhs, has_unparen_import
			}
			if at(p, .No_Sub_Template) || at(p, .Template_Head) {
				quasi := parse_template_literal(p, true)
				lhs = alloc_node(
					p,
					ast.Tagged_Template_Expr{
						span           = span_enclosing(end_span(p, start), ast.expr_span(lhs), type_args.span, quasi.span),
						tag            = lhs,
						type_arguments = type_args,
						quasi          = quasi,
					},
					.Tagged_Template_Expr,
				)
			} else {
				lhs = alloc_node(
					p,
					ast.Ts_Instantiation_Expr{
						span           = span_enclosing(end_span(p, start), ast.expr_span(lhs), type_args.span),
						expression     = lhs,
						type_arguments = type_args,
					},
					.Ts_Instantiation_Expr,
				)
			}

		case:
			return lhs, has_unparen_import
		}
	}

	return lhs, has_unparen_import
}

@(private = "file", require_results)
_finish_optional_chain :: proc "contextless" (p: ^Parser, expr: ast.Expr, in_optional: bool) -> ast.Expr {
	if !in_optional {
		return expr
	}
	chain_elem: ast.Chain_Elem
	#partial switch e in expr {
	case ^ast.Call_Expr:
		chain_elem = e
	case ^ast.Computed_Member_Expr:
		chain_elem = member_to_chain_elem(e)
	case ^ast.Static_Member_Expr:
		chain_elem = member_to_chain_elem(e)
	case ^ast.Private_Field_Expr:
		chain_elem = member_to_chain_elem(e)
	case ^ast.Ts_Non_Null_Expr:
		chain_elem = e
	case:
		return expr
	}
	return alloc_node(
		p,
		ast.Chain_Expr{
			span       = ast.expr_span(expr),
			expression = chain_elem,
		},
		.Chain_Expr,
	)
}

@(private = "file", require_results)
_parse_import_meta_or_expr :: #force_no_inline proc "contextless" (p: ^Parser, start: u32) -> ast.Expr {
	reject_escaped_keyword(p, p.cur_tok)
	bump_any(p) // consume `import`

	if eat(p, .Dot) {
		if at(p, .Meta) && !lexer.token_is_escaped(p.cur_tok) {
			bump_any(p)
			im_span := end_span(p, start)
			visit_import_meta(&p.module_builder, p, im_span)
			error_on_script(
				p,
				diag.Diagnostic{
					span     = im_span,
					code     = diag.DIAG_P_INVALID_IMPORT_META,
					severity = .Error,
					tag      = "import_meta_in_script",
					hint     = "use_module_goal",
				},
			)
			return alloc_node(p, ast.Import_Meta{span = im_span}, .Import_Meta)
		}
		if at(p, .Source) && !lexer.token_is_escaped(p.cur_tok) {
			bump_any(p)
			return parse_import_expression(p, start, .Source)
		}
		if at(p, .Defer) && !lexer.token_is_escaped(p.cur_tok) {
			bump_any(p)
			return parse_import_expression(p, start, .Defer)
		}

		err_span := lexer.token_span(p.cur_tok)
		idx := _fail_or_error(
			p,
			diag.Diagnostic{
				span     = err_span,
				code     = diag.DIAG_P_INVALID_IMPORT_META,
				severity = .Error,
				tag      = "invalid_import_meta_property",
				expected = "meta",
				found    = token_display_name(p, p.cur_tok),
			},
		)
		return make_invalid_expr(p, end_span(p, start), idx)
	}

	if at(p, .L_Paren) {
		return parse_import_expression(p, start, .None)
	}

	err_span := lexer.token_span(p.cur_tok)
	idx := _fail_or_error(
		p,
		diag.Diagnostic{
			span     = err_span,
			code     = diag.DIAG_P_INVALID_DYNAMIC_IMPORT,
			severity = .Error,
			tag      = "expected_import_call_or_meta",
			expected = "(",
			found    = token_display_name(p, p.cur_tok),
		},
	)
	return make_invalid_expr(p, end_span(p, start), idx)
}

@(private = "file")
_make_template_element_into :: #force_inline proc "contextless" (
	p: ^Parser,
	slot: ^ast.Template_Element,
	tok: lexer.Token,
	is_tail: bool,
	tagged: bool,
) #no_bounds_check {
	q_start := tok.start + 1
	end_trim := u32(2) - u32(is_tail)
	q_end := tok.end - end_trim if tok.end >= q_start + end_trim else q_start
	q_span := sp.from_bounds(q_start, q_end)
	flags := ast.Template_Element_Flags{.Tail} if is_tail else ast.Template_Element_Flags{}

	if intrinsics.likely(!lexer.token_is_escaped(tok)) {
		base := p.lex.base_offset
		raw_str := string(p.lex.bytes[q_start - base : q_end - base])
		init_template_element_slot(p, slot, q_span, flags, raw_str, str.JS_String(raw_str))
		return
	}

	_make_template_element_escaped(p, slot, tok, q_span, flags, tagged)
}

@(private = "file", cold)
_make_template_element_escaped :: #force_no_inline proc "contextless" (
	p: ^Parser,
	slot: ^ast.Template_Element,
	tok: lexer.Token,
	q_span: sp.Span,
	flags_in: ast.Template_Element_Flags,
	tagged: bool,
) {
	flags := flags_in + {.Has_Escapes}
	raw_str, _, _ := lex_template_raw(p, tok)
	cooked := lex_template_cooked(p, tok)
	if !cooked.valid {
		flags += {.Cooked_Invalid}
		if !tagged {
			_ = error_at(
				p,
				diag.DIAG_P_INVALID_TEMPLATE_ESCAPE,
				lexer.token_span(tok),
				"invalid_template_escape",
			)
		}
	}
	if cooked.has_lone_surrogate {
		flags += {.Has_Lone_Surrogate}
	}

	init_template_element_slot(
		p,
		slot,
		q_span,
		flags,
		raw_str,
		cooked.value if cooked.valid else str.JS_String(""),
	)
}

@(private = "file")
_validate_decorator_expr :: proc "contextless" (p: ^Parser, expr: ast.Expr) {
	#partial switch e in expr {
	case ^ast.Ident_Ref:
		return
	case ^ast.Static_Member_Expr:
		if e != nil && _is_valid_decorator_member_expr(e.object) {
			return
		}
	case ^ast.Private_Field_Expr:
		if e != nil && _is_valid_decorator_member_expr(e.object) {
			return
		}
	case ^ast.Call_Expr:
		if e != nil && _is_valid_decorator_member_expr(e.callee) {
			return
		}
	case ^ast.Computed_Member_Expr, ^ast.Chain_Expr, ^ast.Invalid_Expr:
		// Computed member and optional chain already emitted DIAG_P_INVALID_DECORATOR during LHS parsing.
		return
	}

	_ = error_at(
		p,
		diag.DIAG_P_INVALID_DECORATOR,
		ast.expr_span(expr),
		"invalid_decorator_expression",
	)
}

@(private = "file", require_results)
_is_valid_decorator_member_expr :: proc "contextless" (expr: ast.Expr) -> bool {
	cur := expr
	for {
		#partial switch e in cur {
		case ^ast.Ident_Ref:
			return e != nil
		case ^ast.Static_Member_Expr:
			if e == nil {
				return false
			}
			cur = e.object
		case ^ast.Private_Field_Expr:
			if e == nil {
				return false
			}
			cur = e.object
		case:
			return false
		}
	}
}
