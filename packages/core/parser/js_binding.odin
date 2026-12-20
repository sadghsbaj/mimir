#+vet explicit-allocators
#+private
package parser

import "base:intrinsics"
import "mimir:ast"
import "mimir:diag"
import "mimir:lexer"
import sp "mimir:span"

// Parse a BindingPattern: Object_Pattern, Array_Pattern, or Binding_Ident.
@(require_results)
parse_binding_pattern :: proc "contextless" (p: ^Parser) -> ast.Binding_Pattern {
	tok := p.cur_tok
	if intrinsics.likely(tok.kind == .Ident && !lexer.token_is_escaped(tok)) {
		if intrinsics.unlikely(p.depth >= p.max_depth) {
			return _binding_pattern_depth_error(p)
		}
		tok_span := lexer.token_span(tok)
		name := lexer.token_raw_unchecked(&p.lex, tok)
		bump_any(p)
		return alloc_binding_ident(p, tok_span, name)
	}
	return _parse_binding_pattern_slow(p)
}

@(private = "file", cold, require_results)
_binding_pattern_depth_error :: #force_no_inline proc "contextless" (p: ^Parser) -> ast.Binding_Pattern {
	_ = enter_depth(p)
	return make_invalid_binding(p, lexer.token_span(p.cur_tok), 0)
}

@(private = "file", require_results)
_parse_binding_pattern_slow :: #force_no_inline proc "contextless" (p: ^Parser) -> ast.Binding_Pattern {
	if !enter_depth(p) {
		return make_invalid_binding(p, lexer.token_span(p.cur_tok), 0)
	}
	defer exit_depth(p)

	#partial switch cur_kind(p) {
	case .L_Curly:
		return parse_object_pattern(p)
	case .L_Brack:
		return parse_array_pattern(p)
	case:
		if is_binding_identifier(p, cur_kind(p)) || lexer.kind_is_identifier_name(cur_kind(p)) {
			return _parse_binding_identifier_slow(p)
		}
		return _binding_pattern_expected_error(p)
	}
}

@(private = "file", cold, require_results)
_binding_pattern_expected_error :: #force_no_inline proc "contextless" (p: ^Parser) -> ast.Binding_Pattern {
	tok_span := lexer.token_span(p.cur_tok)
	idx := _fail_or_error(
		p,
		diag.Diagnostic{
			span     = tok_span,
			code     = diag.DIAG_P_EXPECTED_TOKEN,
			severity = .Error,
			tag      = "expected_binding_pattern",
			expected = "binding_pattern",
			found    = token_display_name(p, p.cur_tok),
		},
	)
	return make_invalid_binding(p, tok_span, idx)
}

// Parse a BindingPattern with an optional `= AssignmentExpression` default initializer
// (used inside Object_Pattern and Array_Pattern, producing Assignment_Pattern).
@(require_results)
parse_binding_pattern_with_default :: proc "contextless" (p: ^Parser) -> ast.Binding_Pattern {
	start := cur_start(p)
	pat := parse_binding_pattern(p)
	if has_fatal_error(p) {
		return pat
	}
	if eat(p, .Eq) {
		right := parse_assignment_expression_or_higher(p)
		span := span_enclosing(end_span(p, start), ast.pattern_span(pat), ast.expr_span(right))
		return alloc_node(
			p,
			ast.Assignment_Pattern{
				span  = span,
				left  = pat,
				right = right,
			},
			.Assignment_Pattern,
		)
	}
	return pat
}

// Parse a BindingIdentifier, validating contextual await/yield and escaped reserved keywords.
@(require_results)
parse_binding_identifier :: proc "contextless" (p: ^Parser) -> ^ast.Binding_Ident {
	tok := p.cur_tok
	if intrinsics.likely(tok.kind == .Ident && !lexer.token_is_escaped(tok)) {
		tok_span := lexer.token_span(tok)
		name := lexer.token_raw_unchecked(&p.lex, tok)
		bump_any(p)
		return alloc_binding_ident(p, tok_span, name)
	}
	return _parse_binding_identifier_slow(p)
}

@(private = "file", require_results)
_parse_binding_identifier_slow :: #force_no_inline proc "contextless" (p: ^Parser) -> ^ast.Binding_Ident {
	tok := p.cur_tok
	tok_span := lexer.token_span(tok)

	if !is_binding_identifier(p, tok.kind) {
		if !_validate_invalid_binding_identifier_token(p, tok, tok_span) {
			return alloc_binding_ident(p, sp.empty_at(tok.start), "")
		}
	}

	if intrinsics.unlikely(tok.kind == .Await) && !ctx_has_await(p.ctx) {
		p.state.mentions_await = true
		p.state.encountered_await_identifier = true
	}

	name := cur_plain_ident_str(p)
	bump_any(p)
	return alloc_binding_ident(p, tok_span, name)
}

@(private = "file", cold, require_results)
_validate_invalid_binding_identifier_token :: #force_no_inline proc "contextless" (
	p: ^Parser,
	tok: lexer.Token,
	tok_span: sp.Span,
) -> bool {
	if tok.kind == .Await && ctx_has_await(p.ctx) {
		_ = error_at(
			p,
			diag.DIAG_P_INVALID_AWAIT,
			tok_span,
			"await_as_binding_identifier",
			expected = "identifier",
			found = "await",
		)
		return true
	}
	if tok.kind == .Yield && ctx_has_yield(p.ctx) {
		_ = error_at(
			p,
			diag.DIAG_P_INVALID_YIELD,
			tok_span,
			"yield_as_binding_identifier",
			expected = "identifier",
			found = "yield",
		)
		return true
	}
	if lexer.token_is_escaped(tok) && lexer.kind_is_reserved_keyword(tok.kind) {
		_ = error_at(
			p,
			diag.DIAG_P_ESCAPED_KEYWORD,
			tok_span,
			"escaped_keyword_as_binding",
			expected = "identifier",
			found = token_display_name(p, tok),
		)
		return true
	}
	if lexer.kind_is_identifier_name(tok.kind) {
		_ = error_at(
			p,
			diag.DIAG_P_UNEXPECTED_IDENTIFIER,
			tok_span,
			"reserved_keyword_as_binding",
			expected = "identifier",
			found = token_display_name(p, tok),
		)
		return true
	}
	_ = _fail_or_error(
		p,
		diag.Diagnostic{
			span     = tok_span,
			code     = diag.DIAG_P_UNEXPECTED_IDENTIFIER,
			severity = .Error,
			tag      = "expected_binding_identifier",
			expected = "identifier",
			found    = token_display_name(p, tok),
		},
	)
	return false
}

// Parse an ObjectBindingPattern `{ a, b = 1, c: d, [e]: f = 2, ...rest }`.
@(require_results)
parse_object_pattern :: #force_no_inline proc "contextless" (p: ^Parser) -> ^ast.Object_Pattern {
	start := cur_start(p)
	open_span := lexer.token_span(p.cur_tok)
	if intrinsics.likely(expect(p, .L_Curly)) {
		tok := p.cur_tok
		if tok.kind == .R_Curly {
			bump_any(p)
			return alloc_node(p, ast.Object_Pattern{span = end_span(p, start)}, .Object_Pattern)
		}
		// Fast path for single-property shorthand `{ a }` / `{ a, }` (e.g. `for (const { to } of targets)`):
		// allocates a 1-element slice directly with zero Small_Buf stack copy or ctx save/restore.
		if intrinsics.likely(tok.kind == .Ident && !lexer.token_is_escaped(tok)) {
			key_span := lexer.token_span(tok)
			key_name := lexer.token_raw_unchecked(&p.lex, tok)
			bump_any(p)
			if at(p, .R_Curly) {
				bump_any(p)
				binding := alloc_binding_ident(p, key_span, key_name)
				props := alloc_uninit_slice_1(p, ast.Binding_Property)
				init_binding_property_ident_slot(p, &props[0], key_span, true, key_span, {}, key_name, binding)
				return alloc_node(
					p,
					ast.Object_Pattern{
						span       = end_span(p, start),
						properties = props,
					},
					.Object_Pattern,
				)
			}
			if eat(p, .Comma) {
				if at(p, .R_Curly) {
					bump_any(p)
					binding := alloc_binding_ident(p, key_span, key_name)
					props := alloc_uninit_slice_1(p, ast.Binding_Property)
					init_binding_property_ident_slot(p, &props[0], key_span, true, key_span, {}, key_name, binding)
					return alloc_node(
						p,
						ast.Object_Pattern{
							span       = end_span(p, start),
							properties = props,
						},
						.Object_Pattern,
					)
				}
				return _parse_object_pattern_multi(p, start, open_span, key_span, key_name, true, false)
			}
			return _parse_object_pattern_multi(p, start, open_span, key_span, key_name, true, true)
		}
	}
	return _parse_object_pattern_multi(p, start, open_span, {}, "", false, false)
}

@(private = "file", require_results)
_parse_object_pattern_rest :: #force_no_inline proc "contextless" (
	p: ^Parser,
) -> (
	rest: ^ast.Binding_Rest_Element,
	should_continue: bool,
) {
	rest_start := cur_start(p)
	bump_any(p) // consume `...`

	arg: ast.Binding_Pattern
	if at(p, .L_Curly) || at(p, .L_Brack) {
		bad := parse_binding_pattern(p)
		_ = error_at(
			p,
			diag.DIAG_P_INVALID_REST_TARGET,
			ast.pattern_span(bad),
			"object_rest_must_be_identifier",
			expected = "identifier",
		)
		arg = bad
	} else {
		arg = parse_binding_pattern(p)
	}

	if at(p, .Eq) {
		_ = error_at(
			p,
			diag.DIAG_P_INVALID_REST_TARGET,
			lexer.token_span(p.cur_tok),
			"rest_element_initializer",
			hint = "remove_default_value",
		)
		bump_any(p)
		_ = parse_assignment_expression_or_higher(p)
	}

	rest_span := span_enclosing(end_span(p, rest_start), ast.pattern_span(arg))
	rest = alloc_node(
		p,
		ast.Binding_Rest_Element{span = rest_span, argument = arg},
		.Binding_Rest_Element,
	)

	if at(p, .Comma) {
		comma_span := lexer.token_span(p.cur_tok)
		bump_any(p)
		if at(p, .R_Curly) {
			_ = error_at(
				p,
				diag.DIAG_P_REST_TRAILING_COMMA,
				comma_span,
				"rest_trailing_comma",
				hint = "remove_trailing_comma",
			)
			return rest, false
		}
		_ = error_at(
			p,
			diag.DIAG_P_SPREAD_LAST_ELEMENT,
			rest.span,
			"rest_must_be_last",
		)
		return rest, true
	}
	return rest, false
}

@(private = "file", require_results)
_parse_object_pattern_multi :: #force_no_inline proc "contextless" (
	p: ^Parser,
	start: u32,
	open_span: sp.Span,
	first_key_span: sp.Span,
	first_key_name: string,
	has_first: bool,
	first_needs_finish: bool,
) -> ^ast.Object_Pattern {
	prev_ctx := ctx_with(p, {.In}, {.Decorator, .Disallow_Arrow_Return_Type, .Disallow_As_Expr})
	defer ctx_restore(p, prev_ctx)

	props: Small_Buf(ast.Binding_Property, 6) = ---
	small_buf_init(&props)
	rest: ^ast.Binding_Rest_Element = nil
	continue_loop := true

	if has_first {
		if slot0 := small_buf_push_slot(&props, p.a); intrinsics.likely(slot0 != nil) {
			if first_needs_finish {
				if at(p, .Eq) && intrinsics.likely(!has_fatal_error(p)) {
					bump_any(p) // consume `=`
					binding := alloc_binding_ident(p, first_key_span, first_key_name)
					right := parse_assignment_expression_or_higher(p)
					prop_span := end_span(p, first_key_span.start)
					if intrinsics.unlikely(has_any_error(p)) {
						prop_span = span_enclosing(prop_span, first_key_span, ast.expr_span(right))
					}
					asgn := alloc_node(
						p,
						ast.Assignment_Pattern{
							span  = prop_span,
							left  = binding,
							right = right,
						},
						.Assignment_Pattern,
					)
					init_binding_property_ident_slot(p, slot0, prop_span, true, first_key_span, {}, first_key_name, asgn)
				} else {
					_finish_plain_ident_binding_property_slow_into(p, slot0, first_key_span, first_key_name)
				}
				continue_loop = eat(p, .Comma)
			} else {
				binding := alloc_binding_ident(p, first_key_span, first_key_name)
				init_binding_property_ident_slot(p, slot0, first_key_span, true, first_key_span, {}, first_key_name, binding)
			}
		} else {
			handle_oom(p)
			continue_loop = false
		}
	}

	for continue_loop && !has_fatal_error(p) {
		tok := p.cur_tok
		k := tok.kind
		// Fast path for unescaped plain identifier properties (`{ title, items, disabled = false }`):
		// avoids `_parse_binding_property_slow_into`, `parse_property_key`, and redundant comma re-checks.
		if intrinsics.likely(k == .Ident && !lexer.token_is_escaped(tok)) {
			key_span := lexer.token_span(tok)
			key_name := lexer.token_raw_unchecked(&p.lex, tok)
			bump_any(p)
			slot := small_buf_push_slot(&props, p.a)
			if intrinsics.unlikely(slot == nil) {
				handle_oom(p)
				break
			}
			next_k := cur_kind(p)
			if next_k == .Comma {
				bump_any(p) // consume `,`
				binding := alloc_binding_ident(p, key_span, key_name)
				init_binding_property_ident_slot(p, slot, key_span, true, key_span, {}, key_name, binding)
				continue
			}
			if next_k == .R_Curly {
				binding := alloc_binding_ident(p, key_span, key_name)
				init_binding_property_ident_slot(p, slot, key_span, true, key_span, {}, key_name, binding)
				break
			}
			if next_k == .Eq {
				bump_any(p) // consume `=`
				binding := alloc_binding_ident(p, key_span, key_name)
				right := parse_assignment_expression_or_higher(p)
				prop_span := end_span(p, key_span.start)
				if intrinsics.unlikely(has_any_error(p)) {
					prop_span = span_enclosing(prop_span, key_span, ast.expr_span(right))
				}
				asgn := alloc_node(
					p,
					ast.Assignment_Pattern{
						span  = prop_span,
						left  = binding,
						right = right,
					},
					.Assignment_Pattern,
				)
				init_binding_property_ident_slot(p, slot, prop_span, true, key_span, {}, key_name, asgn)
				if !eat(p, .Comma) {
					break
				}
				continue
			}
			_finish_plain_ident_binding_property_slow_into(p, slot, key_span, key_name)
			if !eat(p, .Comma) {
				break
			}
			continue
		}

		if k == .R_Curly || k == .Eof || k == .Host_Stop {
			break
		}
		if k == .Dot3 {
			should_continue: bool
			rest, should_continue = _parse_object_pattern_rest(p)
			if should_continue {
				continue
			}
			break
		}

		slot := small_buf_push_slot(&props, p.a)
		if intrinsics.unlikely(slot == nil) {
			handle_oom(p)
			break
		}
		_parse_binding_property_slow_into(p, slot)

		if !eat(p, .Comma) {
			break
		}
	}

	_ = expect_closing(p, .R_Curly, open_span)
	pat_span := end_span(p, start)
	prop_slice := small_buf_finish(p, &props)
	if intrinsics.unlikely(has_any_error(p)) {
		if len(prop_slice) > 0 {
			pat_span = span_enclosing(pat_span, prop_slice[len(prop_slice) - 1].span)
		}
		if rest != nil {
			pat_span = span_enclosing(pat_span, rest.span)
		}
	}
	return alloc_node(
		p,
		ast.Object_Pattern{
			span       = pat_span,
			properties = prop_slice,
			rest       = rest,
		},
		.Object_Pattern,
	)
}

// Parse an ArrayBindingPattern `[a, , b = 1, ...rest]`.
@(require_results)
parse_array_pattern :: #force_no_inline proc "contextless" (p: ^Parser) -> ^ast.Array_Pattern {
	start := cur_start(p)
	open_span := lexer.token_span(p.cur_tok)
	if intrinsics.likely(expect(p, .L_Brack)) && at(p, .R_Brack) {
		bump_any(p)
		return alloc_node(p, ast.Array_Pattern{span = end_span(p, start)}, .Array_Pattern)
	}

	prev_ctx := ctx_with(p, {.In}, {.Decorator, .Disallow_Arrow_Return_Type, .Disallow_As_Expr})
	defer ctx_restore(p, prev_ctx)

	elems: Small_Buf(ast.Array_Pattern_Elem, 4) = ---
	small_buf_init(&elems)
	rest: ^ast.Binding_Rest_Element = nil

	for !at(p, .R_Brack) && !at(p, .Eof) && !at(p, .Host_Stop) && !has_fatal_error(p) {
		if at(p, .Comma) {
			elision_span := sp.empty_at(cur_start(p))
			bump_any(p)
			el := alloc_node(p, ast.Elision{span = elision_span}, .Elision)
			small_buf_push(&elems, ast.Array_Pattern_Elem(el), p.a)
			continue
		}

		if at(p, .Dot3) {
			rest_start := cur_start(p)
			bump_any(p)
			arg := parse_binding_pattern(p)

			if at(p, .Eq) {
				_ = error_at(
					p,
					diag.DIAG_P_INVALID_REST_TARGET,
					lexer.token_span(p.cur_tok),
					"rest_element_initializer",
					hint = "remove_default_value",
				)
				bump_any(p)
				_ = parse_assignment_expression_or_higher(p)
			}

			rest_span := span_enclosing(end_span(p, rest_start), ast.pattern_span(arg))
			rest = alloc_node(
				p,
				ast.Binding_Rest_Element{span = rest_span, argument = arg},
				.Binding_Rest_Element,
			)

			if at(p, .Comma) {
				comma_span := lexer.token_span(p.cur_tok)
				bump_any(p)
				if at(p, .R_Brack) {
					_ = error_at(
						p,
						diag.DIAG_P_REST_TRAILING_COMMA,
						comma_span,
						"rest_trailing_comma",
						hint = "remove_trailing_comma",
					)
					break
				}
				_ = error_at(
					p,
					diag.DIAG_P_SPREAD_LAST_ELEMENT,
					rest.span,
					"rest_must_be_last",
				)
				continue
			}
			break
		}

		elem := parse_binding_pattern_with_default(p)
		small_buf_push(&elems, ast.Array_Pattern_Elem(elem), p.a)

		if !eat(p, .Comma) {
			break
		}
	}

	_ = expect_closing(p, .R_Brack, open_span)
	pat_span := end_span(p, start)
	elem_slice := small_buf_finish(p, &elems)
	if len(elem_slice) > 0 {
		pat_span = span_enclosing(pat_span, ast.array_pattern_elem_span(elem_slice[len(elem_slice) - 1]))
	}
	if rest != nil {
		pat_span = span_enclosing(pat_span, rest.span)
	}
	return alloc_node(
		p,
		ast.Array_Pattern{
			span     = pat_span,
			elements = elem_slice,
			rest     = rest,
		},
		.Array_Pattern,
	)
}

// Parse a FormalParameters list `(a, b = 1, { c } = obj, ...rest)`.
// Top-level parameter default initializers populate Formal_Parameter.initializer (not Assignment_Pattern).
@(require_results)
parse_formal_parameters :: proc "contextless" (p: ^Parser, kind: ast.Formal_Param_Kind) -> ^ast.Formal_Parameters {
	_, params := parse_formal_parameters_with_this(p, kind, false)
	return params
}

// Parse a FormalParameters list with optional TS leading `this: T` parameter, parameter properties,
// parameter decorators, optional `?`, and `: Type` annotations.
@(require_results)
parse_formal_parameters_with_this :: proc "contextless" (
	p: ^Parser,
	kind: ast.Formal_Param_Kind,
	allow_param_props: bool,
	allow_param_decs := false,
) -> (
	this_param: ^ast.Ts_This_Parameter,
	params: ^ast.Formal_Parameters,
) {
	start := cur_start(p)
	open_span := lexer.token_span(p.cur_tok)
	_ = expect(p, .L_Paren)
	return parse_formal_parameters_with_this_after_lparen(p, start, open_span, kind, allow_param_props, allow_param_decs)
}

// Same as `parse_formal_parameters_with_this` when `(` has already been consumed.
@(require_results)
parse_formal_parameters_with_this_after_lparen :: proc "contextless" (
	p: ^Parser,
	start: u32,
	open_span: sp.Span,
	kind: ast.Formal_Param_Kind,
	allow_param_props: bool,
	allow_param_decs := false,
	pre_parsed_first: ^ast.Formal_Parameter = nil,
) -> (
	this_param: ^ast.Ts_This_Parameter,
	params: ^ast.Formal_Parameters,
) {
	if pre_parsed_first == nil {
		// 0-parameter fast path `()`: zero Small_Buf init, zero context save/restore.
		if at(p, .R_Paren) {
			bump_any(p)
			return nil, alloc_node(
				p,
				ast.Formal_Parameters{
					span = end_span(p, start),
					kind = kind,
				},
				.Formal_Parameters,
			)
		}

		// Plain leading identifier fast path `(x)`, `(x: T)`, `(x = init)`, `(x, ...)`:
		// An unescaped `.Ident` cannot be `...rest`, `@decorator`, TS `this`, or a TS modifier.
		tok := p.cur_tok
		if intrinsics.likely(tok.kind == .Ident && !lexer.token_is_escaped(tok) && p.depth < p.max_depth && !has_fatal_error(p)) {
			pat_span := lexer.token_span(tok)
			name := lexer.token_raw_unchecked(&p.lex, tok)
			bump_any(p)
			pat := alloc_binding_ident(p, pat_span, name)

			// 1-parameter direct-arena fast path `(x)`: zero Small_Buf, zero context save/restore.
			if at(p, .R_Paren) {
				bump_any(p)
				items := alloc_uninit_slice_1(p, ast.Formal_Parameter)
				init_formal_parameter_slot(p, &items[0], pat_span, .None, {}, nil, pat, nil, nil)
				return nil, alloc_node(
					p,
					ast.Formal_Parameters{
						span  = end_span(p, start),
						kind  = kind,
						items = items,
					},
					.Formal_Parameters,
				)
			}

			return _parse_formal_parameters_after_ident(
				p,
				start,
				open_span,
				kind,
				allow_param_props,
				allow_param_decs,
				pat,
			)
		}
	}

	return _parse_formal_parameters_multi(
		p,
		start,
		open_span,
		kind,
		allow_param_props,
		allow_param_decs,
		pre_parsed_first,
	)
}

// Continue formal parameter list after a plain leading Binding_Ident `pat` when the next token is not `)`.
// Handles 1-param `(x: T)` / `(x = init)` / `(x,)` directly in the arena (zero Small_Buf),
// and transitions cleanly into `_parse_formal_parameters_multi` when a 2nd parameter follows.
@(private = "file", require_results)
_parse_formal_parameters_after_ident :: #force_no_inline proc "contextless" (
	p: ^Parser,
	start: u32,
	open_span: sp.Span,
	kind: ast.Formal_Param_Kind,
	allow_param_props: bool,
	allow_param_decs: bool,
	pat: ^ast.Binding_Ident,
) -> (
	this_param: ^ast.Ts_This_Parameter,
	params: ^ast.Formal_Parameters,
) {
	param_start := pat.span.start
	param_flags: ast.Param_Flags
	type_ann: ast.Ts_Type
	init: ast.Expr
	ts := is_ts(p)

	need_ctx := (ts && (at(p, .Question) || at(p, .Colon))) || at(p, .Eq)
	prev_ctx: Context
	if need_ctx {
		prev_ctx = ctx_with(p, {.In}, {.Decorator, .Disallow_Arrow_Return_Type, .Disallow_As_Expr})
		if ts {
			if eat(p, .Question) {
				param_flags += {.Optional}
			}
			type_ann = parse_ts_type_annotation(p)
		}
		if !has_fatal_error(p) && eat(p, .Eq) {
			if .Optional in param_flags {
				_ = error_at(
					p,
					diag.DIAG_T_INVALID_OPTIONAL_OR_DEFINITE,
					pat.span,
					"param_optional_and_initializer",
				)
			}
			init = parse_assignment_expression_or_higher(p)
		}
		ctx_restore(p, prev_ctx)
	}

	param_span := end_span(p, param_start)
	if intrinsics.unlikely(has_any_error(p)) {
		param_span = span_enclosing(param_span, pat.span)
		if type_ann != nil {
			param_span = span_enclosing(param_span, ast.ts_type_span(type_ann))
		}
		if init != nil {
			param_span = span_enclosing(param_span, ast.expr_span(init))
		}
	}

	// Single parameter followed by `)` or `,)` or missing `)`: direct 1-element arena slice.
	if at(p, .R_Paren) {
		bump_any(p)
		items := alloc_uninit_slice_1(p, ast.Formal_Parameter)
		init_formal_parameter_slot(p, &items[0], param_span, .None, param_flags, nil, pat, type_ann, init)
		params_span := end_span(p, start)
		if intrinsics.unlikely(has_any_error(p)) {
			params_span = span_enclosing(params_span, param_span)
		}
		return nil, alloc_node(
			p,
			ast.Formal_Parameters{
				span  = params_span,
				kind  = kind,
				items = items,
			},
			.Formal_Parameters,
		)
	}

	if eat(p, .Comma) {
		if at(p, .R_Paren) {
			bump_any(p)
			items := alloc_uninit_slice_1(p, ast.Formal_Parameter)
			init_formal_parameter_slot(p, &items[0], param_span, .None, param_flags, nil, pat, type_ann, init)
			params_span := end_span(p, start)
			if intrinsics.unlikely(has_any_error(p)) {
				params_span = span_enclosing(params_span, param_span)
			}
			return nil, alloc_node(
				p,
				ast.Formal_Parameters{
					span  = params_span,
					kind  = kind,
					items = items,
				},
				.Formal_Parameters,
			)
		}
		// 2+ parameters: initialize first parameter slot (preserving exact Node_Id ordering) and continue.
		first_param: ast.Formal_Parameter = ---
		init_formal_parameter_slot(p, &first_param, param_span, .None, param_flags, nil, pat, type_ann, init)
		return _parse_formal_parameters_multi(
			p,
			start,
			open_span,
			kind,
			allow_param_props,
			allow_param_decs,
			&first_param,
		)
	}

	// Missing `)` after single parameter.
	_ = expect_closing(p, .R_Paren, open_span)
	items := alloc_uninit_slice_1(p, ast.Formal_Parameter)
	init_formal_parameter_slot(p, &items[0], param_span, .None, param_flags, nil, pat, type_ann, init)
	params_span := span_enclosing(end_span(p, start), param_span)
	return nil, alloc_node(
		p,
		ast.Formal_Parameters{
			span  = params_span,
			kind  = kind,
			items = items,
		},
		.Formal_Parameters,
	)
}

@(private = "file", require_results)
_parse_formal_parameters_multi :: #force_no_inline proc "contextless" (
	p: ^Parser,
	start: u32,
	open_span: sp.Span,
	kind: ast.Formal_Param_Kind,
	allow_param_props: bool,
	allow_param_decs: bool,
	pre_parsed_first: ^ast.Formal_Parameter,
) -> (
	this_param: ^ast.Ts_This_Parameter,
	params: ^ast.Formal_Parameters,
) {
	prev_ctx := ctx_with(p, {.In}, {.Decorator, .Disallow_Arrow_Return_Type, .Disallow_As_Expr})
	defer ctx_restore(p, prev_ctx)

	items: Small_Buf(ast.Formal_Parameter, 4) = ---
	small_buf_init(&items)
	if pre_parsed_first != nil {
		if first_slot := small_buf_push_slot(&items, p.a); first_slot != nil {
			first_slot^ = pre_parsed_first^
		} else {
			handle_oom(p)
		}
	}
	rest: ^ast.Formal_Parameter_Rest = nil
	ts := is_ts(p)

	// Leading TypeScript `this[: Type]` parameter.
	if pre_parsed_first == nil && ts && at(p, .This) && !lexer.token_is_escaped(p.cur_tok) {
		this_param = parse_ts_this_parameter(p)
		if !eat(p, .Comma) {
			_ = expect_closing(p, .R_Paren, open_span)
			return this_param, alloc_node(
				p,
				ast.Formal_Parameters{
					span = end_span(p, start),
					kind = kind,
				},
				.Formal_Parameters,
			)
		}
	}

	for !at(p, .R_Paren) && !at(p, .Eof) && !at(p, .Host_Stop) && !has_fatal_error(p) {
		param_start := cur_start(p)
		param_decs: []^ast.Decorator
		if intrinsics.unlikely(ts && at(p, .At)) {
			param_decs = _parse_formal_param_decorators(p, allow_param_decs)
		}

		if intrinsics.unlikely(at(p, .Dot3)) {
			should_continue: bool
			rest, should_continue = _parse_formal_param_rest(p, param_start, param_decs, kind, ts)
			if should_continue {
				continue
			}
			break
		}

		accessibility := ast.Ts_Accessibility.None
		param_flags: ast.Param_Flags
		has_param_prop_mods := false

		if ts && is_modifier_token_kind(cur_kind(p)) {
			mods: Modifiers = ---
			parse_modifiers_into(p, &mods, false, false)
			if mods.kinds != {} {
				has_param_prop_mods = true
				accessibility, param_flags = _apply_formal_param_modifiers(p, &mods, allow_param_props)
			}
		}

		pat := parse_binding_pattern(p)
		if intrinsics.unlikely(ts && allow_param_props && has_param_prop_mods) {
			_validate_param_property_binding(p, pat)
		}

		type_ann: ast.Ts_Type
		if ts {
			if eat(p, .Question) {
				param_flags += {.Optional}
			}
			type_ann = parse_ts_type_annotation(p)
		}

		init: ast.Expr = nil
		if !has_fatal_error(p) && eat(p, .Eq) {
			if .Optional in param_flags {
				_ = error_at(
					p,
					diag.DIAG_T_INVALID_OPTIONAL_OR_DEFINITE,
					ast.pattern_span(pat),
					"param_optional_and_initializer",
				)
			}
			init = parse_assignment_expression_or_higher(p)
		}

		param_span := end_span(p, param_start)
		if intrinsics.unlikely(has_any_error(p) || len(param_decs) > 0) {
			param_span = span_enclosing(param_span, ast.pattern_span(pat))
			for dec in param_decs {
				if dec != nil {
					param_span = span_enclosing(param_span, dec.span)
				}
			}
			if type_ann != nil {
				param_span = span_enclosing(param_span, ast.ts_type_span(type_ann))
			}
			if init != nil {
				param_span = span_enclosing(param_span, ast.expr_span(init))
			}
		}

		if slot := small_buf_push_slot(&items, p.a); slot != nil {
			init_formal_parameter_slot(
				p,
				slot,
				param_span,
				accessibility,
				param_flags,
				param_decs,
				pat,
				type_ann,
				init,
			)
		} else {
			handle_oom(p)
		}

		if !eat(p, .Comma) {
			break
		}
	}

	_ = expect_closing(p, .R_Paren, open_span)
	params_span := end_span(p, start)
	item_slice := small_buf_finish(p, &items)
	if intrinsics.unlikely(has_any_error(p)) {
		if len(item_slice) > 0 {
			params_span = span_enclosing(params_span, item_slice[len(item_slice) - 1].span)
		}
		if rest != nil {
			params_span = span_enclosing(params_span, rest.span)
		}
	}
	return this_param, alloc_node(
		p,
		ast.Formal_Parameters{
			span  = params_span,
			kind  = kind,
			items = item_slice,
			rest  = rest,
		},
		.Formal_Parameters,
	)
}

@(private = "file", cold, require_results)
_parse_formal_param_decorators :: #force_no_inline proc "contextless" (
	p: ^Parser,
	allow_param_decs: bool,
) -> []^ast.Decorator {
	dec_ctx := ctx_with(p, {}, {.Disallow_Await_Expr, .Disallow_Yield_Expr, .Disallow_Arrow_Return_Type})
	param_decs := parse_decorators(p)
	ctx_restore(p, dec_ctx)
	if !allow_param_decs {
		for dec in param_decs {
			if dec != nil {
				_ = error_at(p, diag.DIAG_T_INVALID_DECORATOR_TARGET, dec.span, "decorator_only_on_class_method_param")
			}
		}
	}
	return param_decs
}

@(private = "file", require_results)
_parse_formal_param_rest :: #force_no_inline proc "contextless" (
	p: ^Parser,
	param_start: u32,
	param_decs: []^ast.Decorator,
	kind: ast.Formal_Param_Kind,
	ts: bool,
) -> (
	rest: ^ast.Formal_Parameter_Rest,
	should_continue: bool,
) {
	rest_start := cur_start(p)
	bump_any(p)
	arg := parse_binding_pattern(p)

	if ts && at(p, .Question) {
		_ = error_at(
			p,
			diag.DIAG_T_INVALID_OPTIONAL_OR_DEFINITE,
			lexer.token_span(p.cur_tok),
			"rest_param_cannot_be_optional",
		)
		bump_any(p)
	}

	rest_type_ann: ast.Ts_Type
	if ts {
		rest_type_ann = parse_ts_type_annotation(p)
	}

	if at(p, .Eq) {
		_ = error_at(
			p,
			diag.DIAG_P_INVALID_REST_TARGET,
			lexer.token_span(p.cur_tok),
			"rest_param_initializer",
			hint = "remove_default_value",
		)
		bump_any(p)
		_ = parse_assignment_expression_or_higher(p)
	}

	bre_span := span_enclosing(end_span(p, rest_start), ast.pattern_span(arg))
	if rest_type_ann != nil {
		// Binding_Rest_Element covers `...arg`, Formal_Parameter_Rest encloses both `bre` and `type_annotation`.
		bre_span = span_enclosing(sp.from_bounds(rest_start, ast.pattern_span(arg).end), ast.pattern_span(arg))
	}
	bre := alloc_node(
		p,
		ast.Binding_Rest_Element{span = bre_span, argument = arg},
		.Binding_Rest_Element,
	)
	rest_span := span_enclosing(end_span(p, param_start), bre.span)
	for dec in param_decs {
		if dec != nil {
			rest_span = span_enclosing(rest_span, dec.span)
		}
	}
	if rest_type_ann != nil {
		rest_span = span_enclosing(rest_span, ast.ts_type_span(rest_type_ann))
	}
	rest = alloc_node(
		p,
		ast.Formal_Parameter_Rest{
			span            = rest_span,
			decorators      = param_decs,
			rest            = bre,
			type_annotation = rest_type_ann,
		},
		.Formal_Parameter_Rest,
	)

	if at(p, .Comma) {
		comma_span := lexer.token_span(p.cur_tok)
		bump_any(p)
		if at(p, .R_Paren) {
			// TypeScript allows trailing comma after `...rest` in ambient/signature contexts.
			if !(ts && (ctx_has_ambient(p.ctx) || kind == .Signature)) {
				_ = error_at(
					p,
					diag.DIAG_P_REST_TRAILING_COMMA,
					comma_span,
					"rest_trailing_comma",
					hint = "remove_trailing_comma",
				)
			}
			return rest, false
		}
		_ = error_at(
			p,
			diag.DIAG_P_SPREAD_LAST_ELEMENT,
			rest.span,
			"rest_must_be_last",
		)
		return rest, true
	}
	return rest, false
}

@(private = "file", cold, require_results)
_apply_formal_param_modifiers :: #force_no_inline proc "contextless" (
	p: ^Parser,
	mods: ^Modifiers,
	allow_param_props: bool,
) -> (
	accessibility: ast.Ts_Accessibility,
	param_flags: ast.Param_Flags,
) {
	allowed_param_mods := Modifier_Kinds{.Public, .Private, .Protected, .Readonly, .Override}
	if !allow_param_props {
		for mk in Modifier_Kind {
			if mk in mods.kinds {
				_ = error_at(
					p,
					diag.DIAG_T_INVALID_PARAM_PROPERTY,
					modifier_span(Modifier{start = mods.offsets[mk], kind = mk}),
					"param_property_only_in_constructor",
					found = MODIFIER_NAMES[mk],
				)
			}
		}
	} else {
		verify_modifiers(p, mods, allowed_param_mods, "invalid_param_property_modifier")
		if !ctx_has_ambient(p.ctx) {
			p.program_flags += {.Has_Non_Erasable_Ts}
		}
	}
	accessibility = modifiers_accessibility(mods)
	if modifiers_contains(mods, .Readonly) {
		param_flags += {.Readonly}
	}
	if modifiers_contains(mods, .Override) {
		param_flags += {.Override}
	}
	return accessibility, param_flags
}

@(private = "file", cold)
_validate_param_property_binding :: #force_no_inline proc "contextless" (p: ^Parser, pat: ast.Binding_Pattern) {
	if bi, is_bi := pat.(^ast.Binding_Ident); !is_bi || bi == nil {
		_ = error_at(
			p,
			diag.DIAG_T_INVALID_PARAM_PROPERTY,
			ast.pattern_span(pat),
			"param_property_cannot_be_binding_pattern",
		)
	} else if bi.name == "constructor" {
		_ = error_at(
			p,
			diag.DIAG_T_INVALID_PARAM_PROPERTY,
			bi.span,
			"constructor_cannot_be_param_property_name",
		)
	}
}

// --- File-private helpers ---

@(private = "file")
_finish_plain_ident_binding_property_slow_into :: #force_no_inline proc "contextless" (
	p: ^Parser,
	slot: ^ast.Binding_Property,
	key_span: sp.Span,
	key_name: string,
) {
	prop_start := key_span.start
	if eat(p, .Colon) {
		val := parse_binding_pattern_with_default(p)
		prop_span := span_enclosing(end_span(p, prop_start), key_span, ast.pattern_span(val))
		init_binding_property_ident_slot(p, slot, prop_span, false, key_span, {}, key_name, val)
		return
	}

	if at(p, .Eq) {
		binding := alloc_binding_ident(p, key_span, key_name)
		val: ast.Binding_Pattern = binding
		if !has_fatal_error(p) && eat(p, .Eq) {
			right := parse_assignment_expression_or_higher(p)
			asgn_span := span_enclosing(end_span(p, prop_start), binding.span, ast.expr_span(right))
			val = alloc_node(
				p,
				ast.Assignment_Pattern{
					span  = asgn_span,
					left  = binding,
					right = right,
				},
				.Assignment_Pattern,
			)
		}
		prop_span := span_enclosing(end_span(p, prop_start), key_span, ast.pattern_span(val))
		init_binding_property_ident_slot(p, slot, prop_span, true, key_span, {}, key_name, val)
		return
	}

	_ = expect(p, .Colon)
	val := parse_binding_pattern_with_default(p)
	prop_span := span_enclosing(end_span(p, prop_start), key_span, ast.pattern_span(val))
	init_binding_property_ident_slot(p, slot, prop_span, false, key_span, {}, key_name, val)
}

@(private = "file")
_parse_binding_property_slow_into :: #force_no_inline proc "contextless" (p: ^Parser, slot: ^ast.Binding_Property) {
	prop_start := cur_start(p)
	key_tok := p.cur_tok

	// Zero-lookahead fast path for identifier keys: consume once and inspect `:` vs `,`/`}`/`=`.
	if lexer.kind_is_identifier_name(key_tok.kind) {
		ident_flags: ast.Ident_Flags
		if lexer.token_is_escaped(key_tok) {
			ident_flags += {.Has_Escapes}
		}
		key_span := lexer.token_span(key_tok)
		key_name := cur_plain_ident_str(p)
		bump_any(p)

		if eat(p, .Colon) {
			val := parse_binding_pattern_with_default(p)
			prop_span := span_enclosing(end_span(p, prop_start), key_span, ast.pattern_span(val))
			init_binding_property_ident_slot(p, slot, prop_span, false, key_span, ident_flags, key_name, val)
			return
		}

		if at(p, .Comma) || at(p, .R_Curly) || at(p, .Eq) {
			if !is_binding_identifier(p, key_tok.kind) {
				_ = _validate_invalid_binding_identifier_token(p, key_tok, key_span)
			}
			if key_tok.kind == .Await && !ctx_has_await(p.ctx) {
				p.state.mentions_await = true
				p.state.encountered_await_identifier = true
			}
			binding := alloc_binding_ident(p, key_span, key_name)
			val: ast.Binding_Pattern = binding
			if !has_fatal_error(p) && eat(p, .Eq) {
				right := parse_assignment_expression_or_higher(p)
				asgn_span := span_enclosing(end_span(p, prop_start), binding.span, ast.expr_span(right))
				val = alloc_node(
					p,
					ast.Assignment_Pattern{
						span  = asgn_span,
						left  = binding,
						right = right,
					},
					.Assignment_Pattern,
				)
			}
			prop_span := span_enclosing(end_span(p, prop_start), key_span, ast.pattern_span(val))
			init_binding_property_ident_slot(p, slot, prop_span, true, key_span, ident_flags, key_name, val)
			return
		}

		_ = expect(p, .Colon)
		val := parse_binding_pattern_with_default(p)
		prop_span := span_enclosing(end_span(p, prop_start), key_span, ast.pattern_span(val))
		init_binding_property_ident_slot(p, slot, prop_span, false, key_span, ident_flags, key_name, val)
		return
	}

	key, computed := parse_property_key(p)
	if !computed {
		if priv, is_priv := key.(^ast.Private_Ident); is_priv && priv != nil {
			_ = error_at(
				p,
				diag.DIAG_P_INVALID_PRIVATE_IDENT,
				priv.span,
				"private_ident_in_object_pattern",
			)
		}
	}
	_ = expect(p, .Colon)
	val := parse_binding_pattern_with_default(p)
	prop_span := span_enclosing(end_span(p, prop_start), ast.property_key_span(key), ast.pattern_span(val))
	init_binding_property_key_slot(p, slot, prop_span, false, computed, key, val)
}
