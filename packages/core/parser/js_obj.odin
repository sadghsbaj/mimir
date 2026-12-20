#+vet explicit-allocators
#+private
package parser

import "base:intrinsics"
import "mimir:ast"
import "mimir:diag"
import "mimir:lexer"
import sp "mimir:span"

// Parse an ObjectLiteral `{ a: 1, b, c = 2, [k]: v, m() {}, *g() {}, async f() {}, get x() {}, set x(v) {}, ...s }`.
// Records CoverInitializedName (`{ c = 2 }`) and trailing comma after spread (`{ ...s, }`) in p.state
// for deferred destructuring / cover-grammar validation.
@(require_results)
parse_object_expression :: #force_no_inline proc(p: ^Parser) -> ^ast.Object_Expr {
	start := cur_start(p)
	open_span := lexer.token_span(p.cur_tok)
	if intrinsics.unlikely(p.depth >= p.max_depth) {
		return _object_expr_depth_error(p, open_span)
	}

	if intrinsics.likely(expect(p, .L_Curly)) && at(p, .R_Curly) {
		bump_any(p)
		return alloc_node(p, ast.Object_Expr{span = end_span(p, start)}, .Object_Expr)
	}

	return _parse_object_expression_non_empty(p, start, open_span)
}

@(private = "file", cold, require_results)
_object_expr_depth_error :: #force_no_inline proc(p: ^Parser, open_span: sp.Span) -> ^ast.Object_Expr {
	_ = enter_depth(p)
	return alloc_node(p, ast.Object_Expr{span = open_span}, .Object_Expr)
}

@(private = "file", require_results)
_parse_object_expression_non_empty :: #force_no_inline proc(
	p: ^Parser,
	start: u32,
	open_span: sp.Span,
) -> ^ast.Object_Expr {
	p.depth += 1
	defer exit_depth(p)

	prev_ctx := ctx_with(p, {.In}, {.Decorator, .Disallow_Arrow_Return_Type, .Disallow_As_Expr})
	defer ctx_restore(p, prev_ctx)

	props: Small_Buf(ast.Object_Property_Kind, 4) = ---
	small_buf_init(&props)

	for !at(p, .R_Curly) && !at(p, .Eof) && !at(p, .Host_Stop) && !has_fatal_error(p) {
		tok := p.cur_tok
		// Hot path (~85-90%): plain unescaped identifier property `key: value` or shorthand `{ key }`.
		// Plain `.Ident` cannot be `.Dot3`, `.Star`, `.Async`, `.Get`, `.Set`, keyword, or escaped.
		if intrinsics.likely(tok.kind == .Ident && !lexer.token_is_escaped(tok)) {
			prop_start := tok.start
			key_span := lexer.token_span(tok)
			key_name := lexer.token_raw_unchecked(&p.lex, tok)
			bump_any(p)
			key_node := alloc_ident_name(p, key_span, {}, key_name)

			if intrinsics.likely(eat(p, .Colon)) {
				val := parse_assignment_expression_or_higher(p)
				prop_span := end_span(p, prop_start)
				if intrinsics.unlikely(has_any_error(p)) {
					prop_span = span_enclosing(prop_span, key_span, ast.expr_span(val))
				}
				prop := alloc_node(
					p,
					ast.Object_Property{
						span  = prop_span,
						kind  = .Init,
						key   = key_node,
						value = val,
					},
					.Object_Property,
				)
				small_buf_push(&props, ast.Object_Property_Kind(prop), p.a)
			} else if at(p, .Comma) || at(p, .R_Curly) {
				val_ref := alloc_ident_ref(p, key_span, key_name)
				prop := alloc_node(
					p,
					ast.Object_Property{
						span  = key_span,
						kind  = .Init,
						flags = {.Shorthand},
						key   = key_node,
						value = val_ref,
					},
					.Object_Property,
				)
				small_buf_push(&props, ast.Object_Property_Kind(prop), p.a)
			} else {
				prop := _parse_object_ident_property_rest(p, prop_start, key_node)
				small_buf_push(&props, prop, p.a)
			}

			if !eat(p, .Comma) {
				break
			}
			continue
		}

		if tok.kind == .Dot3 {
			spread, should_continue := _parse_object_spread(p, start)
			small_buf_push(&props, ast.Object_Property_Kind(spread), p.a)
			if !should_continue {
				break
			}
			continue
		}

		prop := _parse_object_property_slow(p)
		small_buf_push(&props, prop, p.a)

		if !eat(p, .Comma) {
			break
		}
	}

	_ = expect_closing(p, .R_Curly, open_span)
	prop_slice := small_buf_finish(p, &props)
	obj_span := end_span(p, start)
	if intrinsics.unlikely(has_any_error(p)) && len(prop_slice) > 0 {
		obj_span = span_enclosing(obj_span, ast.object_property_kind_span(prop_slice[len(prop_slice) - 1]))
	}
	return alloc_node(
		p,
		ast.Object_Expr{
			span       = obj_span,
			properties = prop_slice,
		},
		.Object_Expr,
	)
}

// Parse a PropertyName: `[AssignmentExpression]`, StringLiteral, NumericLiteral, BigIntLiteral,
// PrivateIdentifier (for class members; callers reject in object literals), or IdentifierName.
@(require_results)
parse_property_key :: proc(p: ^Parser) -> (key: ast.Property_Key, computed: bool) {
	tok := p.cur_tok
	if intrinsics.likely(lexer.kind_is_identifier_name(tok.kind) && !lexer.token_is_escaped(tok)) {
		span := lexer.token_span(tok)
		name := lexer.token_raw_unchecked(&p.lex, tok)
		bump_any(p)
		return alloc_ident_name(p, span, {}, name), false
	}
	return _parse_property_key_slow(p)
}

@(private = "file", require_results)
_parse_property_key_slow :: #force_no_inline proc(p: ^Parser) -> (key: ast.Property_Key, computed: bool) {
	#partial switch cur_kind(p) {
	case .Str:
		return parse_string_literal(p), false
	case .L_Brack:
		open_span := lexer.token_span(p.cur_tok)
		bump_any(p)
		prev_ctx := ctx_with(p, {.In}, {.Decorator, .Disallow_Arrow_Return_Type, .Disallow_As_Expr})
		expr := parse_assignment_expression_or_higher(p)
		ctx_restore(p, prev_ctx)
		_ = expect_closing(p, .R_Brack, open_span)
		return ast.expr_to_property_key(expr), true
	case .Decimal, .Float, .Binary, .Octal, .Hex, .Pos_Exp, .Neg_Exp:
		return parse_numeric_literal(p), false
	case .Decimal_BigInt, .Binary_BigInt, .Octal_BigInt, .Hex_BigInt:
		return parse_bigint_literal(p), false
	case .Private_Ident:
		return parse_private_identifier(p), false
	case:
		if lexer.kind_is_identifier_name(cur_kind(p)) {
			return parse_identifier_name(p), false
		}
		return _property_key_expected_error(p), false
	}
}

@(private = "file", cold, require_results)
_property_key_expected_error :: #force_no_inline proc(p: ^Parser) -> ast.Property_Key {
	tok_span := lexer.token_span(p.cur_tok)
	idx := _fail_or_error(
		p,
		diag.Diagnostic{
			span     = tok_span,
			code     = diag.DIAG_P_EXPECTED_TOKEN,
			severity = .Error,
			tag      = "expected_property_key",
			expected = "property_key",
			found    = token_display_name(p, p.cur_tok),
		},
	)
	return ast.expr_to_property_key(make_invalid_expr(p, tok_span, idx))
}

// --- File-private helpers ---

// 1-byte classification LUT for zero-checkpoint object method modifier (`async`, `get`, `set`) lookahead:
// +1: definitely starts a same-line property key (`a..z`, `A..Z`, `0..9`, `_`, `$`, `[`, `"`, `'`).
// -1: definitely NOT a property key start or `*` (`:`, `,`, `}`, `(`, `<`, `=`).
// -2: newline (`\n`, `\r`) — rejects `async` modifier; falls back to checkpoint for `get`/`set`.
//  0: ambiguous (`*`, `/`, `#`, `\`, etc.) — fall back to lexer checkpoint.
@(private = "file", rodata)
_OBJ_MOD_PEEK_LUT := [128]i8{
	'a' ..= 'z' = 1,
	'A' ..= 'Z' = 1,
	'0' ..= '9' = 1,
	'_'         = 1,
	'$'         = 1,
	'['         = 1,
	'"'         = 1,
	'\''        = 1,
	':'         = -1,
	','         = -1,
	'}'         = -1,
	'('         = -1,
	'<'         = -1,
	'='         = -1,
	'\n'        = -2,
	'\r'        = -2,
}

@(private = "file", require_results)
_parse_object_spread :: #force_no_inline proc(
	p: ^Parser,
	obj_start: u32,
) -> (
	spread: ^ast.Spread_Element,
	should_continue: bool,
) {
	spread_start := cur_start(p)
	bump_any(p)
	arg := parse_assignment_expression_or_higher(p)
	spread = alloc_node(
		p,
		ast.Spread_Element{
			span     = span_enclosing(end_span(p, spread_start), ast.expr_span(arg)),
			argument = arg,
		},
		.Spread_Element,
	)
	if at(p, .Comma) {
		comma_span := lexer.token_span(p.cur_tok)
		bump_any(p)
		if at(p, .R_Curly) {
			p.state.trailing_commas[obj_start] = comma_span
			return spread, false
		}
		return spread, true
	}
	return spread, false
}

// Handle remaining forms after a plain unescaped `.Ident` property key when the next token
// is not `:`, `,`, or `}`: method shorthand `foo() {}`, TS `foo<T>() {}`, or CoverInitializedName `foo = expr`.
@(private = "file", require_results)
_parse_object_ident_property_rest :: #force_no_inline proc(
	p: ^Parser,
	prop_start: u32,
	key_node: ^ast.Ident_Name,
) -> ast.Object_Property_Kind {
	if at(p, .L_Paren) || (is_ts(p) && at(p, .L_Angle)) {
		fn := parse_method(p, false, false, false, false)
		return alloc_node(
			p,
			ast.Object_Method_Property{
				span  = span_enclosing(end_span(p, prop_start), key_node.span, fn.span),
				kind  = .Init,
				flags = {.Method},
				key   = key_node,
				value = fn,
			},
			.Object_Method_Property,
		)
	}

	val_ref := alloc_ident_ref(p, key_node.span, key_node.name)
	prop_span := key_node.span
	if at(p, .Eq) {
		eq_span := lexer.token_span(p.cur_tok)
		bump_any(p)
		init_expr := parse_assignment_expression_or_higher(p)
		p.state.cover_initialized_name[prop_start] = Cover_Initialized_Name{
			span        = eq_span,
			initializer = init_expr,
		}
		prop_span = span_enclosing(end_span(p, prop_start), key_node.span, ast.expr_span(init_expr))
	}

	return alloc_node(
		p,
		ast.Object_Property{
			span  = prop_span,
			kind  = .Init,
			flags = {.Shorthand},
			key   = key_node,
			value = val_ref,
		},
		.Object_Property,
	)
}

@(private = "file", require_results)
_is_property_key_start :: #force_inline proc "contextless" (k: lexer.Token_Kind) -> bool {
	return(
		k == .L_Brack ||
		k == .Str ||
		lexer.kind_is_identifier_name(k) ||
		lexer.kind_is_number(k) \
	)
}

@(private = "file", require_results)
_parse_object_property_slow :: #force_no_inline proc(p: ^Parser) -> ast.Object_Property_Kind #no_bounds_check {
	prop_start := cur_start(p)

	// Generator method: `*foo() {}` or `*[expr]() {}`
	if at(p, .Star) {
		bump_any(p)
		key, computed := parse_property_key(p)
		_reject_private_key_in_object(p, key, computed)
		fn := parse_method(p, false, true, false, false)
		flags := ast.Object_Property_Flags{.Method}
		if computed {
			flags += {.Computed}
		}
		return alloc_node(
			p,
			ast.Object_Method_Property{
				span  = span_enclosing(end_span(p, prop_start), ast.property_key_span(key), fn.span),
				kind  = .Init,
				flags = flags,
				key   = key,
				value = fn,
			},
			.Object_Method_Property,
		)
	}

	// Async method / async generator method: `async foo() {}` or `async *foo() {}`
	if at(p, .Async) && !lexer.token_is_escaped(p.cur_tok) {
		is_async_method := false
		handled := false
		if b, has_b := lexer.peek_next_non_hspace_ascii(&p.lex); has_b {
			cls := _OBJ_MOD_PEEK_LUT[b]
			if cls > 0 {
				bump_any(p)
				is_async_method = true
				handled = true
			} else if cls < 0 {
				handled = true
			}
		}
		if !handled {
			lex_cp := lex_checkpoint(p)
			next := lexer.next_token(&p.lex)
			if !lexer.token_is_on_new_line(next) && (next.kind == .Star || _is_property_key_start(next.kind)) {
				advance_to(p, next)
				is_async_method = true
			} else {
				lexer.rewind(&p.lex, lex_cp)
			}
		}
		if is_async_method {
			is_gen := eat(p, .Star)
			key, computed := parse_property_key(p)
			_reject_private_key_in_object(p, key, computed)
			fn := parse_method(p, true, is_gen, false, false)
			flags := ast.Object_Property_Flags{.Method}
			if computed {
				flags += {.Computed}
			}
			return alloc_node(
				p,
				ast.Object_Method_Property{
					span  = span_enclosing(end_span(p, prop_start), ast.property_key_span(key), fn.span),
					kind  = .Init,
					flags = flags,
					key   = key,
					value = fn,
				},
				.Object_Method_Property,
			)
		}
	}

	// Getter / Setter method: `get foo() {}`, `set foo(v) {}` (line terminator allowed after get/set).
	if (at(p, .Get) || at(p, .Set)) && !lexer.token_is_escaped(p.cur_tok) {
		is_get := at(p, .Get)
		is_accessor_method := false
		handled := false
		if b, has_b := lexer.peek_next_non_hspace_ascii(&p.lex); has_b {
			cls := _OBJ_MOD_PEEK_LUT[b]
			if cls > 0 {
				bump_any(p)
				is_accessor_method = true
				handled = true
			} else if cls == -1 {
				handled = true
			}
		}
		if !handled {
			lex_cp := lex_checkpoint(p)
			next := lexer.next_token(&p.lex)
			if _is_property_key_start(next.kind) {
				advance_to(p, next)
				is_accessor_method = true
			} else {
				lexer.rewind(&p.lex, lex_cp)
			}
		}
		if is_accessor_method {
			key, computed := parse_property_key(p)
			_reject_private_key_in_object(p, key, computed)
			fn := parse_method(p, false, false, is_get, !is_get)
			flags: ast.Object_Property_Flags
			if computed {
				flags += {.Computed}
			}
			return alloc_node(
				p,
				ast.Object_Method_Property{
					span  = span_enclosing(end_span(p, prop_start), ast.property_key_span(key), fn.span),
					kind  = .Get if is_get else .Set,
					flags = flags,
					key   = key,
					value = fn,
				},
				.Object_Method_Property,
			)
		}
	}

	key_tok := p.cur_tok
	key, computed := parse_property_key(p)
	_reject_private_key_in_object(p, key, computed)

	// Method shorthand: `foo() {}`, `foo<T>() {}`, `"a"() {}`, `[x]() {}`.
	if at(p, .L_Paren) || (is_ts(p) && at(p, .L_Angle)) {
		fn := parse_method(p, false, false, false, false)
		flags := ast.Object_Property_Flags{.Method}
		if computed {
			flags += {.Computed}
		}
		return alloc_node(
			p,
			ast.Object_Method_Property{
				span  = span_enclosing(end_span(p, prop_start), ast.property_key_span(key), fn.span),
				kind  = .Init,
				flags = flags,
				key   = key,
				value = fn,
			},
			.Object_Method_Property,
		)
	}

	// Standard `key: value`.
	if eat(p, .Colon) {
		val := parse_assignment_expression_or_higher(p)
		flags: ast.Object_Property_Flags
		if computed {
			flags += {.Computed}
		}
		return alloc_node(
			p,
			ast.Object_Property{
				span  = span_enclosing(end_span(p, prop_start), ast.property_key_span(key), ast.expr_span(val)),
				kind  = .Init,
				flags = flags,
				key   = key,
				value = val,
			},
			.Object_Property,
		)
	}

	// Shorthand `{ a }` or CoverInitializedName `{ a = expr }`.
	if !computed {
		if ident_key, is_ident := key.(^ast.Ident_Name); is_ident && ident_key != nil {
			if !is_identifier_reference(p, key_tok.kind) {
				if key_tok.kind == .Await && ctx_has_await(p.ctx) {
					_ = error_at(
						p,
						diag.DIAG_P_INVALID_AWAIT,
						ident_key.span,
						"await_as_shorthand_property",
						found = "await",
					)
				} else if key_tok.kind == .Yield && ctx_has_yield(p.ctx) {
					_ = error_at(
						p,
						diag.DIAG_P_INVALID_YIELD,
						ident_key.span,
						"yield_as_shorthand_property",
						found = "yield",
					)
				} else if lexer.token_is_escaped(key_tok) && lexer.kind_is_reserved_keyword(key_tok.kind) {
					_ = error_at(
						p,
						diag.DIAG_P_ESCAPED_KEYWORD,
						ident_key.span,
						"escaped_keyword_as_shorthand_property",
						found = token_display_name(p, key_tok),
					)
				} else {
					_ = error_at(
						p,
						diag.DIAG_P_UNEXPECTED_IDENTIFIER,
						ident_key.span,
						"reserved_keyword_as_shorthand_property",
						expected = ":",
						found = ident_key.name,
					)
				}
			}
			if key_tok.kind == .Await && !ctx_has_await(p.ctx) {
				p.state.mentions_await = true
				p.state.encountered_await_identifier = true
			}

			val_ref := alloc_ident_ref(p, ident_key.span, ident_key.name)

			prop_span := ident_key.span
			if at(p, .Eq) {
				eq_span := lexer.token_span(p.cur_tok)
				bump_any(p)
				init_expr := parse_assignment_expression_or_higher(p)
				p.state.cover_initialized_name[prop_start] = Cover_Initialized_Name{
					span        = eq_span,
					initializer = init_expr,
				}
				prop_span = span_enclosing(end_span(p, prop_start), ident_key.span, ast.expr_span(init_expr))
			}

			return alloc_node(
				p,
				ast.Object_Property{
					span  = prop_span,
					kind  = .Init,
					flags = {.Shorthand},
					key   = key,
					value = val_ref,
				},
				.Object_Property,
			)
		}
	}

	// Missing `:` after non-shorthand property key (e.g. `{ "a" }` or `{ [x] }`).
	_ = expect(p, .Colon)
	val: ast.Expr
	if has_fatal_error(p) {
		val = make_invalid_expr(p, sp.empty_at(cur_start(p)), 0)
	} else {
		val = parse_assignment_expression_or_higher(p)
	}
	flags: ast.Object_Property_Flags
	if computed {
		flags += {.Computed}
	}
	return alloc_node(
		p,
		ast.Object_Property{
			span  = span_enclosing(end_span(p, prop_start), ast.property_key_span(key), ast.expr_span(val)),
			kind  = .Init,
			flags = flags,
			key   = key,
			value = val,
		},
		.Object_Property,
	)
}

@(private = "file")
_reject_private_key_in_object :: proc(p: ^Parser, key: ast.Property_Key, computed: bool) {
	if !computed {
		if priv, is_priv := key.(^ast.Private_Ident); is_priv && priv != nil {
			_ = error_at(
				p,
				diag.DIAG_P_INVALID_PRIVATE_IDENT,
				priv.span,
				"private_ident_in_object_literal",
			)
		}
	}
}
