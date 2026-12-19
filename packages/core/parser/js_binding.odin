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
parse_binding_pattern :: proc(p: ^Parser) -> ast.Binding_Pattern {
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
			return parse_binding_identifier(p)
		}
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
}

// Parse a BindingPattern with an optional `= AssignmentExpression` default initializer
// (used inside Object_Pattern and Array_Pattern, producing Assignment_Pattern).
@(require_results)
parse_binding_pattern_with_default :: proc(p: ^Parser) -> ast.Binding_Pattern {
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
parse_binding_identifier :: proc(p: ^Parser) -> ^ast.Binding_Ident {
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

	name := cur_ident_str(p)
	bump_any(p)
	return alloc_binding_ident(p, tok_span, name)
}

@(private = "file", require_results)
_validate_invalid_binding_identifier_token :: proc(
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
parse_object_pattern :: proc(p: ^Parser) -> ^ast.Object_Pattern {
	start := cur_start(p)
	open_span := lexer.token_span(p.cur_tok)
	_ = expect(p, .L_Curly)

	prev_ctx := ctx_with(p, {.In}, {.Decorator, .Disallow_Arrow_Return_Type, .Disallow_As_Expr})
	defer ctx_restore(p, prev_ctx)

	props: Small_Buf(^ast.Binding_Property, 4) = ---
	small_buf_init(&props)
	rest: ^ast.Binding_Rest_Element = nil

	for !at(p, .R_Curly) && !at(p, .Eof) && !at(p, .Host_Stop) && !has_fatal_error(p) {
		if at(p, .Dot3) {
			rest_start := cur_start(p)
			bump_any(p)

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

		prop := _parse_binding_property(p)
		small_buf_push(&props, prop, p.a)

		if !eat(p, .Comma) {
			break
		}
	}

	_ = expect_closing(p, .R_Curly, open_span)
	pat_span := end_span(p, start)
	prop_slice := small_buf_finish(p, &props)
	if len(prop_slice) > 0 {
		pat_span = span_enclosing(pat_span, prop_slice[len(prop_slice) - 1].span)
	}
	if rest != nil {
		pat_span = span_enclosing(pat_span, rest.span)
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
parse_array_pattern :: proc(p: ^Parser) -> ^ast.Array_Pattern {
	start := cur_start(p)
	open_span := lexer.token_span(p.cur_tok)
	_ = expect(p, .L_Brack)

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
parse_formal_parameters :: proc(p: ^Parser, kind: ast.Formal_Param_Kind) -> ^ast.Formal_Parameters {
	_, params := parse_formal_parameters_with_this(p, kind, false)
	return params
}

// Parse a FormalParameters list with optional TS leading `this: T` parameter, parameter properties,
// parameter decorators, optional `?`, and `: Type` annotations.
@(require_results)
parse_formal_parameters_with_this :: proc(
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
parse_formal_parameters_with_this_after_lparen :: proc(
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

	prev_ctx := ctx_with(p, {.In}, {.Decorator, .Disallow_Arrow_Return_Type, .Disallow_As_Expr})
	defer ctx_restore(p, prev_ctx)

	items: Small_Buf(^ast.Formal_Parameter, 4) = ---
	small_buf_init(&items)
	if pre_parsed_first != nil {
		small_buf_push(&items, pre_parsed_first, p.a)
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
		if ts && at(p, .At) {
			dec_ctx := ctx_with(p, {}, {.Disallow_Await_Expr, .Disallow_Yield_Expr, .Disallow_Arrow_Return_Type})
			param_decs = parse_decorators(p)
			ctx_restore(p, dec_ctx)
			if !allow_param_decs {
				for dec in param_decs {
					if dec != nil {
						_ = error_at(p, diag.DIAG_T_INVALID_DECORATOR_TARGET, dec.span, "decorator_only_on_class_method_param")
					}
				}
			}
		}

		if at(p, .Dot3) {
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

		accessibility := ast.Ts_Accessibility.None
		param_flags: ast.Param_Flags
		has_param_prop_mods := false

		if ts {
			mods := parse_modifiers(p, false, false)
			if mods.kinds != {} {
				has_param_prop_mods = true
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
					verify_modifiers(p, &mods, allowed_param_mods, "invalid_param_property_modifier")
					if !ctx_has_ambient(p.ctx) {
						p.program_flags += {.Has_Non_Erasable_Ts}
					}
				}
				accessibility = modifiers_accessibility(&mods)
				if modifiers_contains(&mods, .Readonly) {
					param_flags += {.Readonly}
				}
				if modifiers_contains(&mods, .Override) {
					param_flags += {.Override}
				}
			}
		}

		pat := parse_binding_pattern(p)
		if ts && allow_param_props && has_param_prop_mods {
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

		param_span := span_enclosing(end_span(p, param_start), ast.pattern_span(pat))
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
		param := alloc_node(
			p,
			ast.Formal_Parameter{
				span            = param_span,
				accessibility   = accessibility,
				flags           = param_flags,
				decorators      = param_decs,
				pattern         = pat,
				type_annotation = type_ann,
				initializer     = init,
			},
			.Formal_Parameter,
		)
		small_buf_push(&items, param, p.a)

		if !eat(p, .Comma) {
			break
		}
	}

	_ = expect_closing(p, .R_Paren, open_span)
	params_span := end_span(p, start)
	item_slice := small_buf_finish(p, &items)
	if len(item_slice) > 0 {
		params_span = span_enclosing(params_span, item_slice[len(item_slice) - 1].span)
	}
	if rest != nil {
		params_span = span_enclosing(params_span, rest.span)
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

// --- File-private helpers ---

@(private = "file", require_results)
_parse_binding_property :: proc(p: ^Parser) -> ^ast.Binding_Property {
	prop_start := cur_start(p)
	key_tok := p.cur_tok

	// Zero-lookahead fast path for identifier keys: consume once and inspect `:` vs `,`/`}`/`=`.
	if lexer.kind_is_identifier_name(key_tok.kind) {
		ident_flags: ast.Ident_Flags
		if lexer.token_is_escaped(key_tok) {
			ident_flags += {.Has_Escapes}
		}
		key_span := lexer.token_span(key_tok)
		key_name := cur_ident_str(p)
		bump_any(p)

		key_node := alloc_node(
			p,
			ast.Ident_Name{
				span  = key_span,
				flags = ident_flags,
				name  = key_name,
			},
			.Ident_Name,
		)

		if eat(p, .Colon) {
			val := parse_binding_pattern_with_default(p)
			prop_span := span_enclosing(end_span(p, prop_start), key_node.span, ast.pattern_span(val))
			return alloc_node(
				p,
				ast.Binding_Property{
					span      = prop_span,
					shorthand = false,
					computed  = false,
					key       = key_node,
					value     = val,
				},
				.Binding_Property,
			)
		}

		if at(p, .Comma) || at(p, .R_Curly) || at(p, .Eq) {
			if !is_binding_identifier(p, key_tok.kind) {
				_ = _validate_invalid_binding_identifier_token(p, key_tok, key_span)
			}
			if key_tok.kind == .Await && !ctx_has_await(p.ctx) {
				p.state.mentions_await = true
				p.state.encountered_await_identifier = true
			}
			binding := alloc_node(p, ast.Binding_Ident{span = key_span, name = key_name}, .Binding_Ident)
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
			prop_span := span_enclosing(end_span(p, prop_start), key_node.span, ast.pattern_span(val))
			return alloc_node(
				p,
				ast.Binding_Property{
					span      = prop_span,
					shorthand = true,
					computed  = false,
					key       = key_node,
					value     = val,
				},
				.Binding_Property,
			)
		}

		_ = expect(p, .Colon)
		val := parse_binding_pattern_with_default(p)
		prop_span := span_enclosing(end_span(p, prop_start), key_node.span, ast.pattern_span(val))
		return alloc_node(
			p,
			ast.Binding_Property{
				span      = prop_span,
				shorthand = false,
				computed  = false,
				key       = key_node,
				value     = val,
			},
			.Binding_Property,
		)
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
	return alloc_node(
		p,
		ast.Binding_Property{
			span      = prop_span,
			shorthand = false,
			computed  = computed,
			key       = key,
			value     = val,
		},
		.Binding_Property,
	)
}
