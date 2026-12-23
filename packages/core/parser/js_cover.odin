#+vet explicit-allocators
#+private
package parser

import "base:intrinsics"
import "mimir:ast"
import "mimir:diag"
import "mimir:lexer"
import sp "mimir:span"

@(private = "file", require_results)
_can_start_ts_arrow_param :: #force_inline proc "contextless" (k: lexer.Token_Kind) -> bool {
	if lexer.kind_is_identifier(k) {
		return true
	}
	#partial switch k {
	case .L_Curly, .L_Brack, .Dot3, .This, .At, .Await, .Yield, .Const, .In, .Default, .Export:
		return true
	}
	return false
}

@(private = "file")
_clear_cover_parenthesized_if_outer :: #force_inline proc "contextless" (p: ^Parser) {
	if p.state.cover_depth == 0 {
		p.state.cover_parenthesized.len = 0
	}
}

@(private = "file", require_results)
_cover_list_hit_error :: #force_inline proc "contextless" (p: ^Parser, cp: Parser_Checkpoint) -> bool {
	return has_fatal_error(p) || (p.bag != nil && len(p.bag.items) > cp.lex_cp.diag_len)
}

@(private = "file", require_results)
_finish_paren_single_expr :: #force_inline proc "contextless" (
	p: ^Parser,
	start: u32,
	paren_end: u32,
	inner: ast.Expr,
) -> ast.Expr {
	inner_span := ast.expr_span(inner)
	paren_span := span_enclosing(sp.from_bounds(start, max(start, paren_end)), inner_span)

	if p.state.cover_depth > 0 {
		state_add_cover_parenthesized(p, inner_span.start)
	} else {
		p.state.cover_parenthesized.len = 0
	}

	if !p.opts.omit_parens {
		return alloc_node(
			p,
			ast.Paren_Expr{
				span       = paren_span,
				expression = inner,
			},
			.Paren_Expr,
		)
	}

	#partial switch _ in inner {
	case ^ast.Array_Expr, ^ast.Object_Expr:
		state_add_parenthesized_target(&p.state, inner_span.start, paren_span)
	}
	return inner
}

// Parse CoverParenthesizedExpressionAndArrowParameterList starting at `(`.
// Disambiguates single-pass into Arrow_Function_Expr (when followed by `=>` on same line)
// or Paren_Expr / Sequence_Expr (unwrapping Paren_Expr when opts.omit_parens is true).
@(require_results)
parse_cover_paren_or_arrow :: #force_no_inline proc "contextless" (p: ^Parser, pure := false) -> ast.Expr {
	start := cur_start(p)
	open_span := lexer.token_span(p.cur_tok)
	if !enter_depth(p) {
		return make_invalid_expr(p, open_span, 0)
	}
	defer exit_depth(p)

	ts := is_ts(p)
	bump_any(p) // consume `(`

	// Fast path for `()`.
	if at(p, .R_Paren) {
		bump_any(p)
		if at(p, .Arrow) {
			params := alloc_node(
				p,
				ast.Formal_Parameters{
					span = end_span(p, start),
					kind = .Arrow_Formal,
				},
				.Formal_Parameters,
			)
			return parse_arrow_function_rest(p, start, params, false, pure)
		}
		if ts && at(p, .Colon) {
			ret_cp := checkpoint(p)
			ret_type := parse_ts_return_type_annotation(p)
			if !has_fatal_error(p) && at(p, .Arrow) && !lexer.token_is_on_new_line(p.cur_tok) {
				params := alloc_node(
					p,
					ast.Formal_Parameters{
						span = sp.from_bounds(start, ret_cp.prev_token_end),
						kind = .Arrow_Formal,
					},
					.Formal_Parameters,
				)
				return parse_arrow_function_rest_ts(p, start, nil, params, ret_type, false, pure)
			}
			rewind(p, ret_cp)
		}
		err_span := end_span(p, start)
		idx := error_at(
			p,
			diag.DIAG_P_EMPTY_PARENTHESIZED_EXPR,
			err_span,
			"empty_parenthesized_expr",
			expected = "expression",
		)
		return make_invalid_expr(p, err_span, idx)
	}

	// Zero-checkpoint fast paths for `(ident ...)`: covers `(a)`, `(a) =>`, `(a.b)`, `(a + b)`,
	// `(a())`, `(a: T) =>`, `(a?: T) =>`, `(a = 1)` without taking a 176-byte Parser_Checkpoint!
	base := p.state.cover_elements.len
	has_trailing_comma := false
	trailing_comma_span := sp.SPAN_NONE
	has_spread := false

	if p.cur_tok.kind == .Ident {
		tok := p.cur_tok
		pure_start, pure_end, has_pure := peek_pure_comment(p)
		nse_start, nse_end, has_nse := peek_no_side_effects_comment(p)
		ident_span := lexer.token_span(tok)
		name := cur_ident_str(p)
		escaped := lexer.token_is_escaped(tok)
		bump_any(p)

		next_k := cur_kind(p)
		if next_k == .R_Paren {
			bump_any(p) // consume `)`
			paren_end := p.prev_token_end
			if at(p, .Arrow) && !lexer.token_is_on_new_line(p.cur_tok) {
				bi := alloc_binding_ident(p, ident_span, name)
				items := alloc_uninit_slice_1(p, ast.Formal_Parameter)
				init_formal_parameter_slot(p, &items[0], ident_span, .None, {}, nil, bi, nil, nil)
				params := alloc_node(
					p,
					ast.Formal_Parameters{
						span  = sp.from_bounds(start, max(start, paren_end)),
						kind  = .Arrow_Formal,
						items = items,
					},
					.Formal_Parameters,
				)
				_clear_cover_parenthesized_if_outer(p)
				return parse_arrow_function_rest(p, start, params, false, pure)
			}
			if ts && at(p, .Colon) && !has_fatal_error(p) {
				ret_cp := checkpoint(p)
				ret_type := parse_ts_return_type_annotation(p)
				if !has_fatal_error(p) && at(p, .Arrow) && !lexer.token_is_on_new_line(p.cur_tok) {
					if ctx_has_disallow_arrow_return_type(p.ctx) {
						_ = expect_arrow(p)
						body, is_expr := parse_arrow_function_body(p, false)
						if !has_fatal_error(p) && at(p, .Colon) {
							bi := alloc_binding_ident(p, ident_span, name)
							items := alloc_uninit_slice_1(p, ast.Formal_Parameter)
							init_formal_parameter_slot(p, &items[0], ident_span, .None, {}, nil, bi, nil, nil)
							params := alloc_node(p, ast.Formal_Parameters{
								span  = sp.from_bounds(start, max(start, paren_end)),
								kind  = .Arrow_Formal,
								items = items,
							}, .Formal_Parameters)
							_clear_cover_parenthesized_if_outer(p)
							return finish_arrow_function_expr(p, start, nil, params, ret_type, body, is_expr, false, pure)
						}
						rewind(p, ret_cp)
					} else {
						bi := alloc_binding_ident(p, ident_span, name)
						items := alloc_uninit_slice_1(p, ast.Formal_Parameter)
						init_formal_parameter_slot(p, &items[0], ident_span, .None, {}, nil, bi, nil, nil)
						params := alloc_node(p, ast.Formal_Parameters{
							span  = sp.from_bounds(start, max(start, paren_end)),
							kind  = .Arrow_Formal,
							items = items,
						}, .Formal_Parameters)
						_clear_cover_parenthesized_if_outer(p)
						return parse_arrow_function_rest_ts(p, start, nil, params, ret_type, false, pure)
					}
				} else {
					rewind(p, ret_cp)
				}
			}
			inner := alloc_ident_ref(p, ident_span, name)
			return _finish_paren_single_expr(p, start, paren_end, inner)
		}

		if ts && next_k == .Colon {
			if arrow, ok := try_parse_ts_typed_arrow_after_first_ident(p, start, open_span, ident_span, name, pure); ok {
				return arrow
			}
			_ = expect_closing(p, .R_Paren, open_span)
			return _finish_paren_single_expr(p, start, p.prev_token_end, alloc_ident_ref(p, ident_span, name))
		}

		if ts && next_k == .Question {
			after_q := peek_token(p).kind
			if after_q == .Colon || after_q == .Comma || after_q == .R_Paren || after_q == .Eq {
				if arrow, ok := try_parse_ts_typed_arrow_after_first_ident(p, start, open_span, ident_span, name, pure); ok {
					return arrow
				}
			}
		}

		if next_k != .Comma && next_k != .Eq {
			// Expression-only continuation: `(a.b)`, `(a + b)`, `(fn())`, `(a ? b : c)`, etc.
			// Zero checkpoint and zero Cover_Scratch in the 99% single-expression case.
			p.state.cover_depth += 1
			prev_ctx := ctx_with(p, {.In}, {.Decorator, .Disallow_Arrow_Return_Type, .Disallow_As_Expr})
			if intrinsics.unlikely(has_pure) {
				lexer.trivia_mark_pure_comments_applied(&p.lex.trivia, pure_start, pure_end)
			}
			ident := alloc_ident_ref(p, ident_span, name)
			lhs := parse_lhs_expression_rest(p, ident, ident_span.start, false, has_pure)
			lhs = parse_update_expression_postfix(p, lhs, ident_span.start)
			lhs = parse_binary_expression_rest(p, lhs, ident_span.start, false, .Lowest)
			first := parse_assignment_after_binary(p, lhs, ident_span.start, false, has_nse, nse_start, nse_end)

			if intrinsics.likely(at(p, .R_Paren)) {
				ctx_restore(p, prev_ctx)
				bump_any(p) // consume `)`
				paren_end := p.prev_token_end
				p.state.cover_depth -= 1
				if intrinsics.unlikely(at(p, .Arrow) && !lexer.token_is_on_new_line(p.cur_tok)) {
					elem := [1]Cover_Element{{kind = .Expr, span = ast.expr_span(first), expr = first}}
					params := _cover_elements_to_formal_params(p, start, paren_end, elem[:], false, sp.SPAN_NONE, false)
					_clear_cover_parenthesized_if_outer(p)
					return parse_arrow_function_rest(p, start, params, false, pure)
				}
				return _finish_paren_single_expr(p, start, paren_end, first)
			}

			// Comma sequence `(a + b, c)` or missing `)` error: continue via shared cover list path.
			cover_scratch_push(p, Cover_Element{
				kind = .Expr,
				span = ast.expr_span(first),
				expr = first,
			})
			if at(p, .Comma) {
				comma_span := lexer.token_span(p.cur_tok)
				bump_any(p)
				if at(p, .R_Paren) {
					has_trailing_comma = true
					trailing_comma_span = comma_span
				} else {
					has_trailing_comma, trailing_comma_span, has_spread = _parse_cover_list(p)
				}
			}
			ctx_restore(p, prev_ctx)
		} else {
			// `(a, ...)` or `(a = init[, ...])`: zero checkpoint for `(a = 1)` and `(a,)`,
			// checkpoint only at 2nd param when `ts` and another param follows `,`.
			p.state.cover_depth += 1
			prev_ctx := ctx_with(p, {.In}, {.Decorator, .Disallow_Arrow_Return_Type, .Disallow_As_Expr})
			first_elem: Cover_Element
			if next_k == .Eq {
				bump_any(p) // consume `=`
				init := parse_assignment_expression_or_higher(p)
				first_elem = Cover_Element{
					kind          = .Ident_With_Init,
					span          = span_enclosing(end_span(p, ident_span.start), ident_span, ast.expr_span(init)),
					ident_span    = ident_span,
					ident_name    = name,
					ident_escaped = escaped,
					init          = init,
				}
			} else {
				first_elem = Cover_Element{
					kind          = .Ident,
					span          = ident_span,
					ident_span    = ident_span,
					ident_name    = name,
					ident_escaped = escaped,
				}
			}
			cover_scratch_push(p, first_elem)

			if at(p, .Comma) {
				comma_span := lexer.token_span(p.cur_tok)
				bump_any(p)
				if at(p, .R_Paren) {
					has_trailing_comma = true
					trailing_comma_span = comma_span
					ctx_restore(p, prev_ctx)
				} else {
					have_ts_cp := false
					ts_cp: Parser_Checkpoint = ---
					if ts {
						ts_cp = checkpoint(p)
						have_ts_cp = true
					}
					has_trailing_comma, trailing_comma_span, has_spread = _parse_cover_list(p, have_ts_cp)
					ctx_restore(p, prev_ctx)

					if have_ts_cp && (!at(p, .R_Paren) || _cover_list_hit_error(p, ts_cp)) {
						if !state_is_not_parenthesized_arrow(&p.state, start) {
							cover_scratch_truncate(&p.state.cover_elements, base)
							p.state.cover_depth -= 1
							_clear_cover_parenthesized_if_outer(p)
							rewind(p, ts_cp)
							bi := alloc_binding_ident(p, first_elem.ident_span, first_elem.ident_name)
							first_param: ast.Formal_Parameter = ---
							init_formal_parameter_slot(
								p,
								&first_param,
								first_elem.span,
								.None,
								{},
								nil,
								bi,
								nil,
								first_elem.init if first_elem.kind == .Ident_With_Init else nil,
							)
							if arrow, ok := try_parse_ts_typed_arrow_with_first_param(p, start, open_span, &first_param, pure); ok {
								return arrow
							}
							base = p.state.cover_elements.len
							p.state.cover_depth += 1
							cover_scratch_push(p, first_elem)
							prev_ctx = ctx_with(p, {.In}, {.Decorator})
							has_trailing_comma, trailing_comma_span, has_spread = _parse_cover_list(p)
							ctx_restore(p, prev_ctx)
						}
					}
				}
			} else {
				ctx_restore(p, prev_ctx)
			}
		}
	} else if !_can_start_ts_arrow_param(cur_kind(p)) {
		// Unambiguous non-arrow parenthesized expression (e.g. `return (<div />)`, `(!x)`, `(1 + 2)`, `(("a"))`).
		// Skips Cover_Scratch, 104B Cover_Element, and arrow disambiguation completely.
		prev_ctx := ctx_with(p, {.In}, {.Decorator, .Disallow_Arrow_Return_Type, .Disallow_As_Expr})
		expr_start := cur_start(p)
		first := parse_assignment_expression_or_higher(p)
		inner := first
		if intrinsics.unlikely(at(p, .Comma) && !has_fatal_error(p)) {
			inner = parse_sequence_expr_rest(p, expr_start, first)
		}
		ctx_restore(p, prev_ctx)
		_ = expect_closing(p, .R_Paren, open_span)
		return _finish_paren_single_expr(p, start, p.prev_token_end, inner)
	} else {
		have_ts_cp := false
		ts_cp: Parser_Checkpoint = ---
		if ts && _can_start_ts_arrow_param(cur_kind(p)) {
			ts_cp = checkpoint(p)
			have_ts_cp = true
		}

		p.state.cover_depth += 1
		prev_ctx := ctx_with(p, {.In}, {.Decorator, .Disallow_Arrow_Return_Type, .Disallow_As_Expr})
		has_trailing_comma, trailing_comma_span, has_spread = _parse_cover_list(p, have_ts_cp)
		ctx_restore(p, prev_ctx)

		// In TypeScript, if cover parsing hit a parameter-only construct (`({x}: T)`, `(...a: T[])`, `(this: T)`),
		// rewind and try parsing as a typed arrow function.
		if have_ts_cp && (!at(p, .R_Paren) || _cover_list_hit_error(p, ts_cp)) {
			if !state_is_not_parenthesized_arrow(&p.state, start) {
				cover_scratch_truncate(&p.state.cover_elements, base)
				p.state.cover_depth -= 1
				_clear_cover_parenthesized_if_outer(p)
				rewind(p, ts_cp)
				if arrow, ok := try_parse_ts_typed_arrow_function_after_lparen(p, start, open_span, false, pure); ok {
					return arrow
				}
				// Not a typed arrow; fall through and re-parse once as normal parenthesized expression for real error reporting.
				base = p.state.cover_elements.len
				p.state.cover_depth += 1
				prev_ctx = ctx_with(p, {.In}, {.Decorator})
				has_trailing_comma, trailing_comma_span, has_spread = _parse_cover_list(p)
				ctx_restore(p, prev_ctx)
			}
		}
	}

	_ = expect_closing(p, .R_Paren, open_span)
	paren_end := p.prev_token_end

	// Arrow function iff followed by `=>` on the same line (or TS `: ReturnType =>` on the same line).
	if at(p, .Arrow) && !lexer.token_is_on_new_line(p.cur_tok) {
		elems := cover_scratch_slice(&p.state.cover_elements, base, p.state.cover_elements.len)
		params := _cover_elements_to_formal_params(
			p,
			start,
			paren_end,
			elems,
			has_trailing_comma,
			trailing_comma_span,
			false,
		)
		cover_scratch_truncate(&p.state.cover_elements, base)
		p.state.cover_depth -= 1
		_clear_cover_parenthesized_if_outer(p)
		return parse_arrow_function_rest(p, start, params, false, pure)
	}

	if ts && at(p, .Colon) && !has_fatal_error(p) && _is_cover_param_list(p, cover_scratch_slice(&p.state.cover_elements, base, p.state.cover_elements.len)) {
		ret_cp := checkpoint(p)
		cover_end := p.state.cover_elements.len
		ret_type := parse_ts_return_type_annotation(p)
		if !has_fatal_error(p) && at(p, .Arrow) && !lexer.token_is_on_new_line(p.cur_tok) {
			if ctx_has_disallow_arrow_return_type(p.ctx) {
				_ = expect_arrow(p)
				body, is_expr := parse_arrow_function_body(p, false)
				if !has_fatal_error(p) && at(p, .Colon) {
					elems := cover_scratch_slice(&p.state.cover_elements, base, cover_end)
					params := _cover_elements_to_formal_params(
						p,
						start,
						paren_end,
						elems,
						has_trailing_comma,
						trailing_comma_span,
						false,
					)
					cover_scratch_truncate(&p.state.cover_elements, base)
					p.state.cover_depth -= 1
					_clear_cover_parenthesized_if_outer(p)
					return finish_arrow_function_expr(p, start, nil, params, ret_type, body, is_expr, false, pure)
				}
				cover_scratch_truncate(&p.state.cover_elements, cover_end)
				rewind(p, ret_cp)
			} else {
				elems := cover_scratch_slice(&p.state.cover_elements, base, p.state.cover_elements.len)
				params := _cover_elements_to_formal_params(
					p,
					start,
					paren_end,
					elems,
					has_trailing_comma,
					trailing_comma_span,
					false,
				)
				cover_scratch_truncate(&p.state.cover_elements, base)
				p.state.cover_depth -= 1
				_clear_cover_parenthesized_if_outer(p)
				return parse_arrow_function_rest_ts(p, start, nil, params, ret_type, false, pure)
			}
		} else {
			rewind(p, ret_cp)
		}
	}

	// Parenthesized expression (not an arrow function).
	elems := cover_scratch_slice(&p.state.cover_elements, base, p.state.cover_elements.len)
	if has_spread {
		for elem in elems {
			if elem.kind == .Spread {
				_ = error_at(
					p,
					diag.DIAG_P_UNEXPECTED_TOKEN,
					elem.spread_span,
					"spread_in_parenthesized_expr",
					found = "...",
				)
			}
		}
	}
	if has_trailing_comma {
		_ = error_at(
			p,
			diag.DIAG_P_UNEXPECTED_TOKEN,
			trailing_comma_span,
			"trailing_comma_in_parenthesized_expr",
			found = ",",
			hint = "trailing_comma_only_in_params",
		)
	}

	inner: ast.Expr
	if len(elems) == 0 {
		err_span := sp.from_bounds(start, max(start, paren_end))
		idx := error_at(
			p,
			diag.DIAG_P_EMPTY_PARENTHESIZED_EXPR,
			err_span,
			"empty_parenthesized_expr",
		)
		inner = make_invalid_expr(p, err_span, idx)
	} else if len(elems) == 1 {
		inner = _cover_element_to_expr(p, elems[0])
	} else {
		expr_buf: Small_Buf(ast.Expr, 4) = ---
		small_buf_init(&expr_buf)
		for elem in elems {
			small_buf_push(&expr_buf, _cover_element_to_expr(p, elem), p)
		}
		expr_slice := small_buf_finish(p, &expr_buf)
		seq_span := sp.from_bounds(start, max(start, paren_end))
		if intrinsics.likely(len(expr_slice) > 0) {
			seq_span = span_enclosing(
				ast.expr_span(expr_slice[0]),
				ast.expr_span(expr_slice[len(expr_slice) - 1]),
			)
		}
		inner = alloc_node(
			p,
			ast.Sequence_Expr{
				span        = seq_span,
				expressions = expr_slice,
			},
			.Sequence_Expr,
		)
	}

	cover_scratch_truncate(&p.state.cover_elements, base)
	p.state.cover_depth -= 1

	return _finish_paren_single_expr(p, start, paren_end, inner)
}

// Parse CoverCallExpressionAndAsyncArrowHead after `async` has been consumed and cur_tok is `(`.
// Returns (expr, is_arrow=true) for `async (...) => ...`, or (Call_Expr, is_arrow=false) for `async(...)`.
@(require_results)
parse_cover_async_call_or_arrow :: #force_no_inline proc "contextless" (
	p: ^Parser,
	start: u32,
	async_span: sp.Span,
	call_pure := false,
	arrow_pure := false,
) -> (
	ast.Expr,
	bool,
) {
	open_span := lexer.token_span(p.cur_tok)
	if !enter_depth(p) {
		return make_invalid_expr(p, end_span(p, start), 0), false
	}
	defer exit_depth(p)

	ts := is_ts(p)
	cp := checkpoint(p)
	prev_mentions_await := p.state.mentions_await
	p.state.mentions_await = false

	lparen_start := cur_start(p)
	bump_any(p) // consume `(`

	// Fast path for `async()`.
	if at(p, .R_Paren) {
		bump_any(p)
		p.state.mentions_await = prev_mentions_await
		if at(p, .Arrow) && !lexer.token_is_on_new_line(p.cur_tok) {
			params := alloc_node(
				p,
				ast.Formal_Parameters{
					span = sp.from_bounds(lparen_start, max(lparen_start, p.prev_token_end)),
					kind = .Arrow_Formal,
				},
				.Formal_Parameters,
			)
			return parse_arrow_function_rest(p, start, params, true, arrow_pure), true
		}
		if ts && at(p, .Colon) {
			ret_cp := checkpoint(p)
			ret_type := parse_ts_return_type_annotation(p)
			if !has_fatal_error(p) && at(p, .Arrow) && !lexer.token_is_on_new_line(p.cur_tok) {
				if ctx_has_disallow_arrow_return_type(p.ctx) {
					_ = expect_arrow(p)
					body, is_expr := parse_arrow_function_body(p, true)
					if !has_fatal_error(p) && at(p, .Colon) {
						params := alloc_node(
							p,
							ast.Formal_Parameters{
								span = sp.from_bounds(lparen_start, max(lparen_start, ret_cp.prev_token_end)),
								kind = .Arrow_Formal,
							},
							.Formal_Parameters,
						)
						return finish_arrow_function_expr(p, start, nil, params, ret_type, body, is_expr, true, arrow_pure), true
					}
					rewind(p, ret_cp)
				} else {
					params := alloc_node(
						p,
						ast.Formal_Parameters{
							span = sp.from_bounds(lparen_start, max(lparen_start, ret_cp.prev_token_end)),
							kind = .Arrow_Formal,
						},
						.Formal_Parameters,
					)
					return parse_arrow_function_rest_ts(p, start, nil, params, ret_type, true, arrow_pure), true
				}
			} else {
				rewind(p, ret_cp)
			}
		}
		callee := alloc_ident_ref(p, async_span, "async")
		return alloc_call_expr(p, end_span(p, start), false, call_pure, callee, nil, nil), false
	}

	base := p.state.cover_elements.len
	p.state.cover_depth += 1

	prev_ctx := ctx_with(p, {.In}, {.Decorator, .Disallow_Arrow_Return_Type, .Disallow_As_Expr})
	has_trailing_comma, trailing_comma_span, _ := _parse_cover_list(p, ts)
	ctx_restore(p, prev_ctx)

	if ts && (!at(p, .R_Paren) || _cover_list_hit_error(p, cp)) {
		if !state_is_not_parenthesized_arrow(&p.state, start) {
			cover_scratch_truncate(&p.state.cover_elements, base)
			p.state.cover_depth -= 1
			_clear_cover_parenthesized_if_outer(p)
			p.state.mentions_await = prev_mentions_await
			rewind(p, cp)
			if arrow, ok := try_parse_ts_typed_arrow_function(p, start, true, arrow_pure); ok {
				return arrow, true
			}
			bump_any(p) // consume `(`
			base = p.state.cover_elements.len
			p.state.cover_depth += 1
			prev_ctx = ctx_with(p, {.In}, {.Decorator})
			has_trailing_comma, trailing_comma_span, _ = _parse_cover_list(p)
			ctx_restore(p, prev_ctx)
		}
	}

	_ = expect_closing(p, .R_Paren, open_span)
	paren_end := p.prev_token_end

	// Async arrow function iff followed by `=>` on the same line (or TS `: ReturnType =>`).
	ts_ret_type: ast.Ts_Type
	is_async_arrow := at(p, .Arrow) && !lexer.token_is_on_new_line(p.cur_tok)
	if !is_async_arrow && ts && at(p, .Colon) && !has_fatal_error(p) && _is_cover_param_list(p, cover_scratch_slice(&p.state.cover_elements, base, p.state.cover_elements.len)) {
		ret_cp := checkpoint(p)
		cover_end := p.state.cover_elements.len
		rt := parse_ts_return_type_annotation(p)
		if !has_fatal_error(p) && at(p, .Arrow) && !lexer.token_is_on_new_line(p.cur_tok) {
			if ctx_has_disallow_arrow_return_type(p.ctx) {
				_ = expect_arrow(p)
				body, is_expr := parse_arrow_function_body(p, true)
				if !has_fatal_error(p) && at(p, .Colon) {
					saw_await := p.state.mentions_await
					p.state.mentions_await = prev_mentions_await || saw_await
					elems := cover_scratch_slice(&p.state.cover_elements, base, cover_end)
					params := _cover_elements_to_formal_params(
						p,
						lparen_start,
						paren_end,
						elems,
						has_trailing_comma,
						trailing_comma_span,
						true,
					)
					cover_scratch_truncate(&p.state.cover_elements, base)
					p.state.cover_depth -= 1
					_clear_cover_parenthesized_if_outer(p)
					return finish_arrow_function_expr(p, start, nil, params, rt, body, is_expr, true, arrow_pure), true
				}
				cover_scratch_truncate(&p.state.cover_elements, cover_end)
				rewind(p, ret_cp)
			} else {
				ts_ret_type = rt
				is_async_arrow = true
			}
		} else {
			rewind(p, ret_cp)
		}
	}

	if is_async_arrow {
		saw_await := p.state.mentions_await
		p.state.mentions_await = prev_mentions_await || saw_await

		params: ^ast.Formal_Parameters
		if saw_await {
			// Rewind and reparse formal parameters under `+.Await, +.Disallow_Await_Expr` so `await`
			// is rejected both as an identifier and as an AwaitExpression in async arrow params.
			cover_scratch_truncate(&p.state.cover_elements, base)
			p.state.cover_depth -= 1
			_clear_cover_parenthesized_if_outer(p)
			rewind(p, cp)
			await_ctx := ctx_with(p, {.Await, .In, .Disallow_Await_Expr}, {.Yield, .Decorator, .Disallow_Yield_Expr})
			params = parse_formal_parameters(p, .Arrow_Formal)
			ctx_restore(p, await_ctx)
			if ts && at(p, .Colon) {
				ts_ret_type = parse_ts_return_type_annotation(p)
			}
		} else {
			elems := cover_scratch_slice(&p.state.cover_elements, base, p.state.cover_elements.len)
			params = _cover_elements_to_formal_params(
				p,
				lparen_start,
				paren_end,
				elems,
				has_trailing_comma,
				trailing_comma_span,
				true,
			)
			cover_scratch_truncate(&p.state.cover_elements, base)
			p.state.cover_depth -= 1
			_clear_cover_parenthesized_if_outer(p)
		}

		return parse_arrow_function_rest_ts(p, start, nil, params, ts_ret_type, true, arrow_pure), true
	}

	// Not followed by `=>`: resolve as Call_Expr `async(...)`.
	p.state.mentions_await = prev_mentions_await || p.state.mentions_await

	elems := cover_scratch_slice(&p.state.cover_elements, base, p.state.cover_elements.len)
	arg_buf: Small_Buf(ast.Argument, 4) = ---
	small_buf_init(&arg_buf)
	for elem in elems {
		if elem.kind == .Spread {
			spread := alloc_node(
				p,
				ast.Spread_Element{
					span     = elem.span,
					argument = elem.expr,
				},
				.Spread_Element,
			)
			small_buf_push(&arg_buf, ast.Argument(spread), p)
		} else {
			small_buf_push(&arg_buf, ast.expr_to_argument(_cover_element_to_expr(p, elem)), p)
		}
	}
	args := small_buf_finish(p, &arg_buf)

	cover_scratch_truncate(&p.state.cover_elements, base)
	p.state.cover_depth -= 1
	_clear_cover_parenthesized_if_outer(p)

	callee := alloc_ident_ref(p, async_span, "async")
	call_span := sp.from_bounds(start, max(start, paren_end))
	return alloc_call_expr(p, call_span, false, call_pure, callee, nil, args), false
}

// Convert a parsed expression into an AssignmentTarget (destructuring Array/Object or Simple_Assign_Target).
@(require_results)
expr_to_assign_target :: proc "contextless" (p: ^Parser, expr: ast.Expr) -> ast.Assign_Target {
	if intrinsics.unlikely(p.oom_hit) {
		return alloc_node(p, ast.Invalid_Expr{}, .Invalid_Expr)
	}
	if !enter_depth(p) {
		return alloc_node(p, ast.Invalid_Expr{span = ast.expr_span(expr)}, .Invalid_Expr)
	}
	defer exit_depth(p)

	expr_sp := ast.expr_span(expr)
	if err_span, was_paren_target := state_pop_parenthesized_target_error(&p.state, expr_sp.start); was_paren_target {
		_ = error_at(
			p,
			diag.DIAG_P_INVALID_ASSIGN_TARGET,
			err_span,
			"parenthesized_destructuring_target",
		)
	}

	#partial switch e in expr {
	case ^ast.Array_Expr:
		if e != nil {
			return _array_expr_to_assign_target(p, e)
		}
	case ^ast.Object_Expr:
		if e != nil {
			return _object_expr_to_assign_target(p, e)
		}
	}
	return simple_assign_target_to_assign_target(expr_to_simple_assign_target(p, expr))
}

// Convert a parsed expression into a Simple_Assign_Target (identifier, member access, or TS cast),
// unwrapping Paren_Expr while rejecting parenthesized destructuring or Chain_Expr.
@(require_results)
expr_to_simple_assign_target :: proc "contextless" (p: ^Parser, expr: ast.Expr) -> ast.Simple_Assign_Target {
	if intrinsics.unlikely(p.oom_hit) {
		return alloc_node(p, ast.Invalid_Expr{}, .Invalid_Expr)
	}
	outer_span := ast.expr_span(expr)
	cur := expr
	was_paren := false

	for {
		paren, is_paren := cur.(^ast.Paren_Expr)
		if !is_paren || paren == nil {
			break
		}
		was_paren = true
		cur = paren.expression
	}

	#partial switch e in cur {
	case ^ast.Invalid_Expr:
		if e != nil {
			return e
		}
	case ^ast.Ident_Ref:
		if e != nil {
			return e
		}
	case ^ast.Computed_Member_Expr:
		if e != nil {
			return e
		}
	case ^ast.Static_Member_Expr:
		if e != nil {
			return e
		}
	case ^ast.Private_Field_Expr:
		if e != nil {
			return e
		}
	case ^ast.Ts_As_Expr:
		if e != nil && _is_valid_ts_assign_inner(e.expression) {
			return e
		}
	case ^ast.Ts_Satisfies_Expr:
		if e != nil && _is_valid_ts_assign_inner(e.expression) {
			return e
		}
	case ^ast.Ts_Non_Null_Expr:
		if e != nil && _is_valid_ts_assign_inner(e.expression) {
			return e
		}
	case ^ast.Ts_Type_Assertion:
		if e != nil && _is_valid_ts_assign_inner(e.expression) {
			return e
		}
	}

	err_span := outer_span if was_paren else ast.expr_span(cur)
	idx := error_at(
		p,
		diag.DIAG_P_INVALID_ASSIGN_TARGET,
		err_span,
		"invalid_assign_target",
	)
	return alloc_node(p, ast.Invalid_Expr{span = err_span, diag_index = idx}, .Invalid_Expr)
}

@(private = "file", require_results)
_is_valid_ts_assign_inner :: proc "contextless" (expr: ast.Expr) -> bool {
	cur := expr
	for {
		#partial switch e in cur {
		case ^ast.Paren_Expr:
			if e == nil { return false }
			cur = e.expression
		case ^ast.Ts_As_Expr:
			if e == nil { return false }
			cur = e.expression
		case ^ast.Ts_Satisfies_Expr:
			if e == nil { return false }
			cur = e.expression
		case ^ast.Ts_Non_Null_Expr:
			if e == nil { return false }
			cur = e.expression
		case ^ast.Ts_Type_Assertion:
			if e == nil { return false }
			cur = e.expression
		case ^ast.Ident_Ref, ^ast.Static_Member_Expr, ^ast.Computed_Member_Expr, ^ast.Private_Field_Expr:
			return true
		case:
			return false
		}
	}
}

// Convert a cover-grammar expression into a Binding_Pattern (used for arrow parameters).
@(require_results)
cover_expr_to_binding_pattern :: proc "contextless" (p: ^Parser, expr: ast.Expr) -> ast.Binding_Pattern {
	if intrinsics.unlikely(p.oom_hit) {
		return make_invalid_binding(p, sp.SPAN_NONE, 0)
	}
	if !enter_depth(p) {
		return make_invalid_binding(p, ast.expr_span(expr), 0)
	}
	defer exit_depth(p)

	expr_sp := ast.expr_span(expr)
	if state_is_cover_parenthesized(&p.state, expr_sp.start) {
		idx := error_at(
			p,
			diag.DIAG_P_INVALID_DESTRUCTURING,
			expr_sp,
			"parenthesized_binding_pattern",
		)
		return make_invalid_binding(p, expr_sp, idx)
	}

	#partial switch e in expr {
	case ^ast.Ident_Ref:
		if e != nil {
			return alloc_node(p, ast.Binding_Ident{span = e.span, name = e.name}, .Binding_Ident)
		}
	case ^ast.Assignment_Expr:
		if e != nil {
			if e.op != .Assign {
				_ = error_at(
					p,
					diag.DIAG_P_INVALID_DESTRUCTURING,
					e.span,
					"compound_assign_in_binding",
				)
			}
			left := cover_assign_target_to_binding_pattern(p, e.left)
			return alloc_node(
				p,
				ast.Assignment_Pattern{
					span  = e.span,
					left  = left,
					right = e.right,
				},
				.Assignment_Pattern,
			)
		}
	case ^ast.Array_Expr:
		if e != nil {
			return _array_expr_to_binding_pattern(p, e)
		}
	case ^ast.Object_Expr:
		if e != nil {
			return _object_expr_to_binding_pattern(p, e)
		}
	case ^ast.Paren_Expr:
		if e != nil {
			idx := error_at(
				p,
				diag.DIAG_P_INVALID_DESTRUCTURING,
				e.span,
				"parenthesized_binding_pattern",
			)
			return make_invalid_binding(p, e.span, idx)
		}
	case ^ast.Invalid_Expr:
		if e != nil {
			return make_invalid_binding(p, e.span, e.diag_index)
		}
	}

	idx := error_at(
		p,
		diag.DIAG_P_INVALID_DESTRUCTURING,
		expr_sp,
		"invalid_binding_pattern",
	)
	return make_invalid_binding(p, expr_sp, idx)
}

// Convert an already-converted Assign_Target (e.g. LHS of `[a] = 1` inside arrow params) into a Binding_Pattern.
@(require_results)
cover_assign_target_to_binding_pattern :: proc "contextless" (
	p: ^Parser,
	target: ast.Assign_Target,
) -> ast.Binding_Pattern {
	if intrinsics.unlikely(p.oom_hit) {
		return make_invalid_binding(p, sp.SPAN_NONE, 0)
	}
	if !enter_depth(p) {
		return make_invalid_binding(p, ast.assign_target_span(target), 0)
	}
	defer exit_depth(p)

	target_sp := ast.assign_target_span(target)
	if state_is_cover_parenthesized(&p.state, target_sp.start) {
		idx := error_at(
			p,
			diag.DIAG_P_INVALID_DESTRUCTURING,
			target_sp,
			"parenthesized_binding_pattern",
		)
		return make_invalid_binding(p, target_sp, idx)
	}

	#partial switch t in target {
	case ^ast.Ident_Ref:
		if t != nil {
			return alloc_node(p, ast.Binding_Ident{span = t.span, name = t.name}, .Binding_Ident)
		}
	case ^ast.Array_Assign_Target:
		if t != nil {
			t_span := t.span
			t_rest := t.rest
			elems: Small_Buf(ast.Array_Pattern_Elem, 4) = ---
			small_buf_init(&elems)
			for el in t.elements {
				if intrinsics.unlikely(p.oom_hit) {
					return make_invalid_binding(p, t_span, 0)
				}
				switch v in el {
				case ^ast.Elision:
					small_buf_push(&elems, ast.Array_Pattern_Elem(v), p)
				case ^ast.Assign_Target_With_Default:
					v_span := v.span
					v_init := v.init
					left := cover_assign_target_to_binding_pattern(p, v.binding)
					if intrinsics.unlikely(p.oom_hit) {
						return make_invalid_binding(p, t_span, 0)
					}
					ap := alloc_node(
						p,
						ast.Assignment_Pattern{
							span  = v_span,
							left  = left,
							right = v_init,
						},
						.Assignment_Pattern,
					)
					small_buf_push(&elems, ast.Array_Pattern_Elem(ast.Binding_Pattern(ap)), p)
				case ast.Assign_Target:
					bp := cover_assign_target_to_binding_pattern(p, v)
					small_buf_push(&elems, ast.Array_Pattern_Elem(bp), p)
				}
			}
			if intrinsics.unlikely(p.oom_hit) {
				return make_invalid_binding(p, t_span, 0)
			}
			rest: ^ast.Binding_Rest_Element = nil
			if t_rest != nil {
				rest_span := t_rest.span
				arg := cover_assign_target_to_binding_pattern(p, t_rest.target)
				if intrinsics.unlikely(p.oom_hit) {
					return make_invalid_binding(p, t_span, 0)
				}
				rest = alloc_node(
					p,
					ast.Binding_Rest_Element{span = rest_span, argument = arg},
					.Binding_Rest_Element,
				)
			}
			return alloc_node(
				p,
				ast.Array_Pattern{
					span     = t_span,
					elements = small_buf_finish(p, &elems),
					rest     = rest,
				},
				.Array_Pattern,
			)
		}
	case ^ast.Object_Assign_Target:
		if t != nil {
			t_span := t.span
			t_rest := t.rest
			props: Small_Buf(ast.Binding_Property, 4) = ---
			small_buf_init(&props)
			for prop in t.properties {
				if intrinsics.unlikely(p.oom_hit) {
					return make_invalid_binding(p, t_span, 0)
				}
				switch v in prop {
				case ^ast.Assign_Target_Property_Ident:
					v_span := v.span
					v_init := v.init
					b_span := v.binding.span
					b_name := v.binding.name
					bi := alloc_binding_ident(p, b_span, b_name)
					val: ast.Binding_Pattern = bi
					if v_init != nil {
						val = alloc_node(
							p,
							ast.Assignment_Pattern{
								span  = v_span,
								left  = bi,
								right = v_init,
							},
							.Assignment_Pattern,
						)
					}
					if slot := small_buf_push_slot(&props, p); intrinsics.likely(slot != nil) {
						init_binding_property_ident_slot(p, slot, v_span, true, b_span, {}, b_name, val)
					}
				case ^ast.Assign_Target_Property_Property:
					v_span := v.span
					v_computed := v.computed
					v_name := v.name
					val: ast.Binding_Pattern
					switch b in v.binding {
					case ^ast.Assign_Target_With_Default:
						b_span := b.span
						b_init := b.init
						left := cover_assign_target_to_binding_pattern(p, b.binding)
						if intrinsics.unlikely(p.oom_hit) {
							return make_invalid_binding(p, t_span, 0)
						}
						val = alloc_node(
							p,
							ast.Assignment_Pattern{
								span  = b_span,
								left  = left,
								right = b_init,
							},
							.Assignment_Pattern,
						)
					case ast.Assign_Target:
						val = cover_assign_target_to_binding_pattern(p, b)
					}
					if intrinsics.unlikely(p.oom_hit) {
						return make_invalid_binding(p, t_span, 0)
					}
					if slot := small_buf_push_slot(&props, p); intrinsics.likely(slot != nil) {
						init_binding_property_key_slot(p, slot, v_span, false, v_computed, v_name, val)
					}
				}
			}
			if intrinsics.unlikely(p.oom_hit) {
				return make_invalid_binding(p, t_span, 0)
			}
			rest: ^ast.Binding_Rest_Element = nil
			if t_rest != nil {
				rest_span := t_rest.span
				if _, is_ident := t_rest.target.(^ast.Ident_Ref); !is_ident {
					_ = error_at(
						p,
						diag.DIAG_P_INVALID_REST_TARGET,
						rest_span,
						"object_rest_must_be_identifier",
						expected = "identifier",
					)
				}
				arg := cover_assign_target_to_binding_pattern(p, t_rest.target)
				if intrinsics.unlikely(p.oom_hit) {
					return make_invalid_binding(p, t_span, 0)
				}
				rest = alloc_node(
					p,
					ast.Binding_Rest_Element{span = rest_span, argument = arg},
					.Binding_Rest_Element,
				)
			}
			return alloc_node(
				p,
				ast.Object_Pattern{
					span       = t_span,
					properties = small_buf_finish(p, &props),
					rest       = rest,
				},
				.Object_Pattern,
			)
		}
	case ^ast.Invalid_Expr:
		if t != nil {
			return make_invalid_binding(p, t.span, t.diag_index)
		}
	}

	idx := error_at(
		p,
		diag.DIAG_P_INVALID_DESTRUCTURING,
		target_sp,
		"invalid_binding_pattern",
	)
	return make_invalid_binding(p, target_sp, idx)
}

// --- File-private helpers ---

@(private = "file", require_results)
_is_cover_param_list :: proc "contextless" (p: ^Parser, elems: []Cover_Element) -> bool {
	for elem, i in elems {
		switch elem.kind {
		case .Ident, .Ident_With_Init:
			// valid param or default param
		case .Lit_With_Init:
			return false
		case .Spread:
			if i != len(elems) - 1 {
				return false
			}
			#partial switch _ in elem.expr {
			case ^ast.Ident_Ref, ^ast.Array_Expr, ^ast.Object_Expr:
				// valid rest target
			case:
				return false
			}
		case .Expr:
			if state_is_cover_parenthesized(&p.state, elem.span.start) {
				return false
			}
			#partial switch e in elem.expr {
			case ^ast.Ident_Ref, ^ast.Array_Expr, ^ast.Object_Expr:
				// valid param pattern
			case ^ast.Assignment_Expr:
				if e == nil || e.op != .Assign {
					return false
				}
				#partial switch _ in e.left {
				case ^ast.Ident_Ref, ^ast.Array_Assign_Target, ^ast.Object_Assign_Target:
					// valid default param
				case:
					return false
				}
			case:
				return false
			}
		}
	}
	return true
}

@(private = "file", require_results)
_parse_cover_list :: proc "contextless" (
	p: ^Parser,
	stop_on_ts_param := false,
) -> (
	has_trailing_comma: bool,
	trailing_comma_span: sp.Span,
	has_spread: bool,
) {
	trailing_comma_span = sp.SPAN_NONE

	for !at(p, .R_Paren) && !at(p, .Eof) && !at(p, .Host_Stop) && !has_fatal_error(p) {
		if at(p, .Dot3) {
			has_spread = true
			spread_start := cur_start(p)
			spread_tok_span := lexer.token_span(p.cur_tok)
			bump_any(p)
			arg := parse_assignment_expression_or_higher(p)
			cover_scratch_push(
				p,
				Cover_Element{
					kind        = .Spread,
					span        = span_enclosing(end_span(p, spread_start), ast.expr_span(arg)),
					expr        = arg,
					spread_span = spread_tok_span,
				},
			)
		} else {
			elem := _parse_cover_element(p, stop_on_ts_param)
			cover_scratch_push(p, elem)
		}

		if at(p, .Comma) {
			comma_span := lexer.token_span(p.cur_tok)
			bump_any(p)
			if at(p, .R_Paren) {
				has_trailing_comma = true
				trailing_comma_span = comma_span
				break
			}
		} else {
			break
		}
	}

	return has_trailing_comma, trailing_comma_span, has_spread
}

@(private = "file", require_results)
_parse_cover_element :: proc "contextless" (p: ^Parser, stop_on_ts_param := false) -> Cover_Element {
	// Zero-lookahead fast path for identifiers: consume once and dispatch on the actual next token.
	tok := p.cur_tok
	if tok.kind == .Ident ||
		(is_identifier_reference(p, tok.kind) && tok.kind != .Async && tok.kind != .Yield && tok.kind != .Await) {
		pure_start, pure_end, has_pure := peek_pure_comment(p)
		nse_start, nse_end, has_nse := peek_no_side_effects_comment(p)
		elem_start := tok.start
		ident_span := lexer.token_span(tok)
		name := cur_ident_str(p)
		escaped := lexer.token_is_escaped(tok)
		bump_any(p)

		#partial switch cur_kind(p) {
		case .Comma, .R_Paren:
			return Cover_Element{
				kind          = .Ident,
				span          = ident_span,
				ident_span    = ident_span,
				ident_name    = name,
				ident_escaped = escaped,
			}
		case .Colon:
			if stop_on_ts_param {
				return Cover_Element{
					kind          = .Ident,
					span          = ident_span,
					ident_span    = ident_span,
					ident_name    = name,
					ident_escaped = escaped,
				}
			}
		case .Question:
			if stop_on_ts_param {
				after_q := peek_token(p).kind
				if after_q == .Colon || after_q == .Comma || after_q == .R_Paren || after_q == .Eq {
					return Cover_Element{
						kind          = .Ident,
						span          = ident_span,
						ident_span    = ident_span,
						ident_name    = name,
						ident_escaped = escaped,
					}
				}
			}
		case .Eq:
			bump_any(p) // consume `=`
			init := parse_assignment_expression_or_higher(p)
			return Cover_Element{
				kind          = .Ident_With_Init,
				span          = span_enclosing(end_span(p, elem_start), ident_span, ast.expr_span(init)),
				ident_span    = ident_span,
				ident_name    = name,
				ident_escaped = escaped,
				init          = init,
			}
		}

		if intrinsics.unlikely(has_pure) {
			lexer.trivia_mark_pure_comments_applied(&p.lex.trivia, pure_start, pure_end)
		}
		ident := alloc_ident_ref(p, ident_span, name)
		lhs := parse_lhs_expression_rest(p, ident, elem_start, false, has_pure)
		lhs = parse_update_expression_postfix(p, lhs, elem_start)
		lhs = parse_binary_expression_rest(p, lhs, elem_start, false, .Lowest)
		expr := parse_assignment_after_binary(p, lhs, elem_start, false, has_nse, nse_start, nse_end)
		return Cover_Element{
			kind = .Expr,
			span = ast.expr_span(expr),
			expr = expr,
		}
	}

	expr := parse_assignment_expression_or_higher(p)
	return Cover_Element{
		kind = .Expr,
		span = ast.expr_span(expr),
		expr = expr,
	}
}

@(private = "file", require_results)
_cover_element_to_expr :: proc "contextless" (p: ^Parser, elem: Cover_Element) -> ast.Expr {
	switch elem.kind {
	case .Ident:
		return alloc_ident_ref(p, elem.ident_span, elem.ident_name)
	case .Ident_With_Init:
		left := alloc_ident_ref(p, elem.ident_span, elem.ident_name)
		return alloc_node(
			p,
			ast.Assignment_Expr{
				span  = elem.span,
				op    = .Assign,
				left  = left,
				right = elem.init,
			},
			.Assignment_Expr,
		)
	case .Lit_With_Init, .Expr, .Spread:
		return elem.expr
	}
	return make_invalid_expr(p, elem.span, 0)
}

@(private = "file", require_results)
_cover_elements_to_formal_params :: proc "contextless" (
	p: ^Parser,
	start: u32,
	end: u32,
	elems: []Cover_Element,
	has_trailing_comma: bool,
	trailing_comma_span: sp.Span,
	is_async: bool,
) -> ^ast.Formal_Parameters {
	items: Small_Buf(ast.Formal_Parameter, 4) = ---
	small_buf_init(&items)
	rest: ^ast.Formal_Parameter_Rest = nil

	for elem, idx in elems {
		if intrinsics.unlikely(p.oom_hit) {
			break
		}
		switch elem.kind {
		case .Ident:
			if is_async && elem.ident_name == "await" {
				_ = error_at(
					p,
					diag.DIAG_P_INVALID_AWAIT,
					elem.ident_span,
					"await_as_arrow_param",
					expected = "identifier",
					found = "await",
				)
			}
			bi := alloc_binding_ident(p, elem.ident_span, elem.ident_name)
			if slot := small_buf_push_slot(&items, p); slot != nil {
				init_formal_parameter_slot(p, slot, elem.span, .None, {}, nil, bi, nil, nil)
			} else {
				handle_oom(p)
			}

		case .Ident_With_Init:
			if is_async && elem.ident_name == "await" {
				_ = error_at(
					p,
					diag.DIAG_P_INVALID_AWAIT,
					elem.ident_span,
					"await_as_arrow_param",
					expected = "identifier",
					found = "await",
				)
			}
			bi := alloc_binding_ident(p, elem.ident_span, elem.ident_name)
			if slot := small_buf_push_slot(&items, p); slot != nil {
				init_formal_parameter_slot(p, slot, elem.span, .None, {}, nil, bi, nil, elem.init)
			} else {
				handle_oom(p)
			}

		case .Lit_With_Init, .Expr:
			// Top-level parameter default `pat = init` populates Formal_Parameter.initializer!
			if asgn, is_asgn := elem.expr.(^ast.Assignment_Expr); is_asgn && asgn != nil &&
				!state_is_cover_parenthesized(&p.state, asgn.span.start) {
				if asgn.op != .Assign {
					_ = error_at(
						p,
						diag.DIAG_P_INVALID_DESTRUCTURING,
						asgn.span,
						"compound_assign_in_param",
					)
				}
				pat := cover_assign_target_to_binding_pattern(p, asgn.left)
				if slot := small_buf_push_slot(&items, p); slot != nil {
					init_formal_parameter_slot(p, slot, asgn.span, .None, {}, nil, pat, nil, asgn.right)
				} else {
					handle_oom(p)
				}
			} else {
				pat := cover_expr_to_binding_pattern(p, elem.expr)
				if slot := small_buf_push_slot(&items, p); slot != nil {
					init_formal_parameter_slot(p, slot, span_enclosing(elem.span, ast.pattern_span(pat)), .None, {}, nil, pat, nil, nil)
				} else {
					handle_oom(p)
				}
			}

		case .Spread:
			if idx != len(elems) - 1 {
				_ = error_at(
					p,
					diag.DIAG_P_SPREAD_LAST_ELEMENT,
					elem.span,
					"rest_must_be_last",
				)
			} else if has_trailing_comma {
				_ = error_at(
					p,
					diag.DIAG_P_REST_TRAILING_COMMA,
					trailing_comma_span,
					"rest_trailing_comma",
					hint = "remove_trailing_comma",
				)
			}
			if _, is_asgn := elem.expr.(^ast.Assignment_Expr); is_asgn {
				_ = error_at(
					p,
					diag.DIAG_P_INVALID_REST_TARGET,
					elem.span,
					"rest_param_initializer",
					hint = "remove_default_value",
				)
			}
			arg := cover_expr_to_binding_pattern(p, elem.expr)
			rest_span := span_enclosing(elem.span, ast.pattern_span(arg))
			bre := alloc_node(
				p,
				ast.Binding_Rest_Element{span = rest_span, argument = arg},
				.Binding_Rest_Element,
			)
			rest = alloc_node(
				p,
				ast.Formal_Parameter_Rest{span = rest_span, rest = bre},
				.Formal_Parameter_Rest,
			)
		}
	}

	params_span := sp.from_bounds(start, max(start, end))
	item_slice := small_buf_finish(p, &items)
	if len(item_slice) > 0 {
		params_span = span_enclosing(params_span, item_slice[len(item_slice) - 1].span)
	}
	if rest != nil {
		params_span = span_enclosing(params_span, rest.span)
	}
	return alloc_node(
		p,
		ast.Formal_Parameters{
			span  = params_span,
			kind  = .Arrow_Formal,
			items = item_slice,
			rest  = rest,
		},
		.Formal_Parameters,
	)
}

@(private = "file", require_results)
_array_expr_to_assign_target :: proc "contextless" (p: ^Parser, arr: ^ast.Array_Expr) -> ^ast.Array_Assign_Target {
	if intrinsics.unlikely(p.oom_hit) {
		return alloc_node(p, ast.Array_Assign_Target{}, .Array_Assign_Target)
	}
	arr_span := arr.span
	if comma_span, has_tc := state_pop_trailing_comma(&p.state, arr_span.start); has_tc {
		_ = error_at(
			p,
			diag.DIAG_P_REST_TRAILING_COMMA,
			comma_span,
			"rest_trailing_comma",
			hint = "remove_trailing_comma",
		)
	}

	elems: Small_Buf(ast.Array_Assign_Target_Elem, 4) = ---
	small_buf_init(&elems)
	rest: ^ast.Assign_Target_Rest = nil

	for el, idx in arr.elements {
		if intrinsics.unlikely(p.oom_hit) {
			break
		}
		if elision, is_el := el.(^ast.Elision); is_el {
			small_buf_push(&elems, ast.Array_Assign_Target_Elem(elision), p)
		} else if v, is_spread := el.(^ast.Spread_Element); is_spread {
			v_span := v.span
			if idx != len(arr.elements) - 1 {
				_ = error_at(
					p,
					diag.DIAG_P_SPREAD_LAST_ELEMENT,
					v_span,
					"rest_must_be_last",
				)
			}
			if _, is_asgn := v.argument.(^ast.Assignment_Expr); is_asgn {
				_ = error_at(
					p,
					diag.DIAG_P_INVALID_REST_TARGET,
					v_span,
					"rest_element_initializer",
					hint = "remove_default_value",
				)
			}
			target := expr_to_assign_target(p, v.argument)
			if intrinsics.unlikely(p.oom_hit) {
				break
			}
			rest = alloc_node(
				p,
				ast.Assign_Target_Rest{
					span   = span_enclosing(v_span, ast.assign_target_span(target)),
					target = target,
				},
				.Assign_Target_Rest,
			)
		} else if v, is_expr := ast.array_elem_as_expr(el); is_expr {
			small_buf_push(&elems, _expr_to_array_assign_target_elem(p, v), p)
		}
	}

	return alloc_node(
		p,
		ast.Array_Assign_Target{
			span     = arr_span,
			elements = small_buf_finish(p, &elems),
			rest     = rest,
		},
		.Array_Assign_Target,
	)
}

@(private = "file", require_results)
_expr_to_array_assign_target_elem :: proc "contextless" (p: ^Parser, expr: ast.Expr) -> ast.Array_Assign_Target_Elem {
	if asgn, is_asgn := expr.(^ast.Assignment_Expr); is_asgn && asgn != nil {
		if asgn.op != .Assign {
			_ = error_at(
				p,
				diag.DIAG_P_INVALID_ASSIGN_TARGET,
				asgn.span,
				"invalid_destructuring_default",
			)
		}
		return alloc_node(
			p,
			ast.Assign_Target_With_Default{
				span    = asgn.span,
				binding = asgn.left,
				init    = asgn.right,
			},
			.Assign_Target_With_Default,
		)
	}
	return expr_to_assign_target(p, expr)
}

@(private = "file", require_results)
_expr_to_assign_target_maybe_default :: proc "contextless" (p: ^Parser, expr: ast.Expr) -> ast.Assign_Target_Maybe_Default {
	if asgn, is_asgn := expr.(^ast.Assignment_Expr); is_asgn && asgn != nil {
		if asgn.op != .Assign {
			_ = error_at(
				p,
				diag.DIAG_P_INVALID_ASSIGN_TARGET,
				asgn.span,
				"invalid_destructuring_default",
			)
		}
		return alloc_node(
			p,
			ast.Assign_Target_With_Default{
				span    = asgn.span,
				binding = asgn.left,
				init    = asgn.right,
			},
			.Assign_Target_With_Default,
		)
	}
	return expr_to_assign_target(p, expr)
}

@(private = "file", require_results)
_object_expr_to_assign_target :: proc "contextless" (p: ^Parser, obj: ^ast.Object_Expr) -> ^ast.Object_Assign_Target {
	if intrinsics.unlikely(p.oom_hit) {
		return alloc_node(p, ast.Object_Assign_Target{}, .Object_Assign_Target)
	}
	obj_span := obj.span
	if comma_span, has_tc := state_pop_trailing_comma(&p.state, obj_span.start); has_tc {
		_ = error_at(
			p,
			diag.DIAG_P_REST_TRAILING_COMMA,
			comma_span,
			"rest_trailing_comma",
			hint = "remove_trailing_comma",
		)
	}

	props: Small_Buf(ast.Assign_Target_Property, 4) = ---
	small_buf_init(&props)
	rest: ^ast.Assign_Target_Rest = nil

	for prop, idx in obj.properties {
		if intrinsics.unlikely(p.oom_hit) {
			break
		}
		switch v in prop {
		case ^ast.Spread_Element:
			v_span := v.span
			if idx != len(obj.properties) - 1 {
				_ = error_at(
					p,
					diag.DIAG_P_SPREAD_LAST_ELEMENT,
					v_span,
					"rest_must_be_last",
				)
			}
			#partial switch _ in v.argument {
			case ^ast.Array_Expr, ^ast.Object_Expr, ^ast.Assignment_Expr:
				_ = error_at(
					p,
					diag.DIAG_P_INVALID_REST_TARGET,
					v_span,
					"invalid_object_rest_target",
				)
			}
			target := simple_assign_target_to_assign_target(expr_to_simple_assign_target(p, v.argument))
			if intrinsics.unlikely(p.oom_hit) {
				break
			}
			rest = alloc_node(
				p,
				ast.Assign_Target_Rest{
					span   = span_enclosing(v_span, ast.assign_target_span(target)),
					target = target,
				},
				.Assign_Target_Rest,
			)
		case ^ast.Object_Method_Property:
			_ = error_at(
				p,
				diag.DIAG_P_INVALID_ASSIGN_TARGET,
				v.span,
				"method_in_assign_target",
			)
		case ^ast.Object_Property:
			v_span := v.span
			if .Shorthand in v.flags {
				ident_ref, _ := v.value.(^ast.Ident_Ref)
				if ident_ref == nil {
					ident_ref = alloc_node(p, ast.Ident_Ref{span = v_span}, .Ident_Ref)
				}
				init: ast.Expr = nil
				if entry, has_init := state_pop_cover_initialized_name(&p.state, v_span.start); has_init {
					init = entry.initializer
				}
				node := alloc_node(
					p,
					ast.Assign_Target_Property_Ident{
						span    = v_span,
						binding = ident_ref,
						init    = init,
					},
					.Assign_Target_Property_Ident,
				)
				small_buf_push(&props, ast.Assign_Target_Property(node), p)
			} else {
				v_computed := .Computed in v.flags
				v_key := ast.object_property_key(v)
				binding := _expr_to_assign_target_maybe_default(p, v.value)
				if intrinsics.unlikely(p.oom_hit) {
					break
				}
				node := alloc_node(
					p,
					ast.Assign_Target_Property_Property{
						span     = v_span,
						computed = v_computed,
						name     = v_key,
						binding  = binding,
					},
					.Assign_Target_Property_Property,
				)
				small_buf_push(&props, ast.Assign_Target_Property(node), p)
			}
		}
	}

	return alloc_node(
		p,
		ast.Object_Assign_Target{
			span       = obj_span,
			properties = small_buf_finish(p, &props),
			rest       = rest,
		},
		.Object_Assign_Target,
	)
}

@(private = "file", require_results)
_array_expr_to_binding_pattern :: proc "contextless" (p: ^Parser, arr: ^ast.Array_Expr) -> ^ast.Array_Pattern {
	if intrinsics.unlikely(p.oom_hit) {
		return alloc_node(p, ast.Array_Pattern{}, .Array_Pattern)
	}
	arr_span := arr.span
	if comma_span, has_tc := state_pop_trailing_comma(&p.state, arr_span.start); has_tc {
		_ = error_at(
			p,
			diag.DIAG_P_REST_TRAILING_COMMA,
			comma_span,
			"rest_trailing_comma",
			hint = "remove_trailing_comma",
		)
	}

	elems: Small_Buf(ast.Array_Pattern_Elem, 4) = ---
	small_buf_init(&elems)
	rest: ^ast.Binding_Rest_Element = nil

	for el, idx in arr.elements {
		if intrinsics.unlikely(p.oom_hit) {
			break
		}
		if elision, is_el := el.(^ast.Elision); is_el {
			small_buf_push(&elems, ast.Array_Pattern_Elem(elision), p)
		} else if v, is_spread := el.(^ast.Spread_Element); is_spread {
			v_span := v.span
			if idx != len(arr.elements) - 1 {
				_ = error_at(
					p,
					diag.DIAG_P_SPREAD_LAST_ELEMENT,
					v_span,
					"rest_must_be_last",
				)
			}
			if _, is_asgn := v.argument.(^ast.Assignment_Expr); is_asgn {
				_ = error_at(
					p,
					diag.DIAG_P_INVALID_REST_TARGET,
					v_span,
					"rest_element_initializer",
					hint = "remove_default_value",
				)
			}
			arg := cover_expr_to_binding_pattern(p, v.argument)
			if intrinsics.unlikely(p.oom_hit) {
				break
			}
			rest = alloc_node(
				p,
				ast.Binding_Rest_Element{
					span     = span_enclosing(v_span, ast.pattern_span(arg)),
					argument = arg,
				},
				.Binding_Rest_Element,
			)
		} else if v, is_expr := ast.array_elem_as_expr(el); is_expr {
			bp := cover_expr_to_binding_pattern(p, v)
			small_buf_push(&elems, ast.Array_Pattern_Elem(bp), p)
		}
	}

	return alloc_node(
		p,
		ast.Array_Pattern{
			span     = arr_span,
			elements = small_buf_finish(p, &elems),
			rest     = rest,
		},
		.Array_Pattern,
	)
}

@(private = "file", require_results)
_object_expr_to_binding_pattern :: proc "contextless" (p: ^Parser, obj: ^ast.Object_Expr) -> ^ast.Object_Pattern {
	if intrinsics.unlikely(p.oom_hit) {
		return alloc_node(p, ast.Object_Pattern{}, .Object_Pattern)
	}
	obj_span := obj.span
	if comma_span, has_tc := state_pop_trailing_comma(&p.state, obj_span.start); has_tc {
		_ = error_at(
			p,
			diag.DIAG_P_REST_TRAILING_COMMA,
			comma_span,
			"rest_trailing_comma",
			hint = "remove_trailing_comma",
		)
	}

	props: Small_Buf(ast.Binding_Property, 4) = ---
	small_buf_init(&props)
	rest: ^ast.Binding_Rest_Element = nil

	for prop, idx in obj.properties {
		if intrinsics.unlikely(p.oom_hit) {
			break
		}
		switch v in prop {
		case ^ast.Spread_Element:
			v_span := v.span
			if idx != len(obj.properties) - 1 {
				_ = error_at(
					p,
					diag.DIAG_P_SPREAD_LAST_ELEMENT,
					v_span,
					"rest_must_be_last",
				)
			}
			if _, is_ident := v.argument.(^ast.Ident_Ref); !is_ident {
				_ = error_at(
					p,
					diag.DIAG_P_INVALID_REST_TARGET,
					v_span,
					"object_rest_must_be_identifier",
					expected = "identifier",
				)
			}
			arg := cover_expr_to_binding_pattern(p, v.argument)
			if intrinsics.unlikely(p.oom_hit) {
				break
			}
			rest = alloc_node(
				p,
				ast.Binding_Rest_Element{
					span     = span_enclosing(v_span, ast.pattern_span(arg)),
					argument = arg,
				},
				.Binding_Rest_Element,
			)
		case ^ast.Object_Method_Property:
			_ = error_at(
				p,
				diag.DIAG_P_INVALID_DESTRUCTURING,
				v.span,
				"method_in_binding_pattern",
			)
		case ^ast.Object_Property:
			v_span := v.span
			if .Shorthand in v.flags {
				ident_ref, _ := v.value.(^ast.Ident_Ref)
				bi_span := ident_ref.span if ident_ref != nil else v_span
				bi_name := ident_ref.name if ident_ref != nil else ""
				bi := alloc_binding_ident(p, bi_span, bi_name)
				val: ast.Binding_Pattern = bi
				if entry, has_init := state_pop_cover_initialized_name(&p.state, v_span.start); has_init {
					val = alloc_node(
						p,
						ast.Assignment_Pattern{
							span  = v_span,
							left  = bi,
							right = entry.initializer,
						},
						.Assignment_Pattern,
					)
				}
				if intrinsics.unlikely(p.oom_hit) {
					break
				}
				if slot := small_buf_push_slot(&props, p); intrinsics.likely(slot != nil) {
					init_binding_property_from_obj_prop_slot(p, slot, v_span, true, false, v, val)
				}
			} else {
				v_computed := .Computed in v.flags
				val := cover_expr_to_binding_pattern(p, v.value)
				if intrinsics.unlikely(p.oom_hit) {
					break
				}
				if slot := small_buf_push_slot(&props, p); intrinsics.likely(slot != nil) {
					init_binding_property_from_obj_prop_slot(p, slot, v_span, false, v_computed, v, val)
				}
			}
		}
	}

	return alloc_node(
		p,
		ast.Object_Pattern{
			span       = obj_span,
			properties = small_buf_finish(p, &props),
			rest       = rest,
		},
		.Object_Pattern,
	)
}
