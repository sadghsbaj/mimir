#+vet explicit-allocators
#+private
package parser

import "base:intrinsics"
import "mimir:arena"
import "mimir:ast"
import "mimir:diag"
import "mimir:lexer"
import sp "mimir:span"

// Expect `=>`, reporting DIAG_P_ILLEGAL_NEWLINE if `=>` is preceded by a line terminator.
expect_arrow :: proc(p: ^Parser) -> bool {
	if at(p, .Arrow) {
		if lexer.token_is_on_new_line(p.cur_tok) {
			_ = error_at(
				p,
				diag.DIAG_P_ILLEGAL_NEWLINE,
				lexer.token_span(p.cur_tok),
				"arrow_after_newline",
				hint = "place_arrow_on_same_line",
			)
		}
		bump_any(p)
		return true
	}
	return expect(p, .Arrow)
}

// Parse a single-identifier arrow function (`x => body` or `async x => body`).
@(require_results)
parse_simple_arrow_function :: proc(
	p: ^Parser,
	start: u32,
	ident_name: string,
	ident_span: sp.Span,
	is_async: bool,
	pure := false,
) -> ^ast.Arrow_Function_Expr {
	if is_async && ident_name == "await" {
		_ = error_at(
			p,
			diag.DIAG_P_INVALID_AWAIT,
			ident_span,
			"await_as_arrow_param",
			expected = "identifier",
			found = "await",
		)
	}

	binding := alloc_binding_ident(p, ident_span, ident_name)
	param := alloc_node(
		p,
		ast.Formal_Parameter{
			span    = ident_span,
			pattern = binding,
		},
		.Formal_Parameter,
	)
	items, err := arena.alloc_slice_1(p.a, param)
	if intrinsics.unlikely(err != nil) {
		handle_oom(p)
		items = nil
	}
	params := alloc_node(
		p,
		ast.Formal_Parameters{
			span  = ident_span,
			kind  = .Arrow_Formal,
			items = items,
		},
		.Formal_Parameters,
	)
	return parse_arrow_function_rest(p, start, params, is_async, pure)
}

// Parse `=> body` for an arrow function whose Formal_Parameters have already been parsed.
@(require_results)
parse_arrow_function_rest :: proc(
	p: ^Parser,
	start: u32,
	params: ^ast.Formal_Parameters,
	is_async: bool,
	pure := false,
) -> ^ast.Arrow_Function_Expr {
	return parse_arrow_function_rest_ts(p, start, nil, params, nil, is_async, pure)
}

// Parse `=> body` for an arrow function with optional TS type parameters and return type annotation.
@(require_results)
parse_arrow_function_rest_ts :: proc(
	p: ^Parser,
	start: u32,
	type_params: ^ast.Ts_Type_Parameter_Declaration,
	params: ^ast.Formal_Parameters,
	return_type: ^ast.Ts_Type_Annotation,
	is_async: bool,
	pure := false,
) -> ^ast.Arrow_Function_Expr {
	_ = expect_arrow(p)
	body, is_expr := parse_arrow_function_body(p, is_async)
	return finish_arrow_function_expr(p, start, type_params, params, return_type, body, is_expr, is_async, pure)
}

@(require_results)
finish_arrow_function_expr :: proc(
	p: ^Parser,
	start: u32,
	type_params: ^ast.Ts_Type_Parameter_Declaration,
	params: ^ast.Formal_Parameters,
	return_type: ^ast.Ts_Type_Annotation,
	body: ast.Arrow_Function_Body,
	is_expr: bool,
	is_async: bool,
	pure := false,
) -> ^ast.Arrow_Function_Expr {
	flags: ast.Arrow_Flags
	if is_expr {
		flags += {.Expression}
	}
	if is_async {
		flags += {.Async}
	}
	if pure {
		flags += {.Pure}
	}

	span := span_enclosing(end_span(p, start), params.span, ast.arrow_body_span(body))
	if type_params != nil {
		span = enclose_span(span, type_params.span)
	}
	if return_type != nil {
		span = enclose_span(span, return_type.span)
	}
	return alloc_node(
		p,
		ast.Arrow_Function_Expr{
			span            = span,
			type_parameters = type_params,
			params          = params,
			return_type     = return_type,
			body            = body,
			flags           = flags,
		},
		.Arrow_Function_Expr,
	)
}

// Speculatively parse a TypeScript generic arrow function `<T>(...)[: R] => body` (or `async <T>(...)[: R] => body`).
// Returns (expr, true) on match, or rewinds cleanly and returns (nil, false).
@(require_results)
try_parse_generic_arrow_function :: #force_no_inline proc(
	p: ^Parser,
	start: u32,
	is_async: bool,
	pure := false,
) -> (
	ast.Expr,
	bool,
) {
	if !at(p, .L_Angle) {
		return nil, false
	}

	cp := checkpoint(p)
	type_params, has_trailing_comma := parse_ts_type_parameters_with_trailing_comma(p, false, true)
	if type_params == nil || has_fatal_error(p) || !at(p, .L_Paren) {
		rewind(p, cp)
		return nil, false
	}

	// In JSX/TSX or host-markup expressions, `<T>(x) => x` without trailing comma or constraint/default is a tag, not a generic arrow.
	if (is_jsx(p) || p.opts.host_primary_expr_hook != nil) && !has_trailing_comma && len(type_params.params) == 1 {
		tp0 := type_params.params[0]
		if tp0 != nil && tp0.constraint == nil && tp0.default_type == nil {
			rewind(p, cp)
			return nil, false
		}
	}

	param_add := Context{.In}
	param_rem := Context{.Yield, .Decorator, .Disallow_Yield_Expr, .Disallow_Arrow_Return_Type, .Disallow_As_Expr}
	if is_async {
		param_add += {.Await, .Disallow_Await_Expr}
	} else {
		param_rem += {.Await, .Disallow_Await_Expr}
	}
	prev_ctx := ctx_with(p, param_add, param_rem)
	this_param, params := parse_formal_parameters_with_this(p, .Arrow_Formal, false)
	ctx_restore(p, prev_ctx)

	if has_fatal_error(p) {
		rewind(p, cp)
		return nil, false
	}

	return_type: ^ast.Ts_Type_Annotation
	if at(p, .Colon) {
		return_type = parse_ts_return_type_annotation(p)
	}

	if has_fatal_error(p) || !at(p, .Arrow) || lexer.token_is_on_new_line(p.cur_tok) {
		rewind(p, cp)
		return nil, false
	}

	if return_type != nil && ctx_has_disallow_arrow_return_type(p.ctx) {
		_ = expect_arrow(p)
		body, is_expr := parse_arrow_function_body(p, is_async)
		if has_fatal_error(p) || !at(p, .Colon) {
			rewind(p, cp)
			return nil, false
		}
		if this_param != nil {
			_ = error_at(p, diag.DIAG_T_INVALID_THIS_PARAM, this_param.span, "arrow_function_this_param")
		}
		return finish_arrow_function_expr(p, start, type_params, params, return_type, body, is_expr, is_async, pure), true
	}

	if this_param != nil {
		_ = error_at(p, diag.DIAG_T_INVALID_THIS_PARAM, this_param.span, "arrow_function_this_param")
	}

	return parse_arrow_function_rest_ts(p, start, type_params, params, return_type, is_async, pure), true
}

// Parse a generic arrow function `<T, ...>(...)[: R] => body` once committed (TSX disambiguation)
// when `<` has already been consumed.
@(require_results)
parse_committed_generic_arrow_after_l_angle :: #force_no_inline proc(
	p: ^Parser,
	start: u32,
	open_span: sp.Span,
	is_async: bool,
	pure := false,
) -> ast.Expr {
	type_params, _ := parse_ts_type_parameters_after_l_angle(p, start, open_span, false, true)
	return _finish_committed_generic_arrow(p, start, type_params, is_async, pure)
}

// Parse a generic arrow function `<T, ...>(...)[: R] => body` once committed (TSX disambiguation)
// when `<` and the first type parameter identifier `T` have already been consumed (cursor at `,`, `=`, or `extends`).
@(require_results)
parse_committed_generic_arrow_after_first_param :: #force_no_inline proc(
	p: ^Parser,
	start: u32,
	open_span: sp.Span,
	first_kind: lexer.Token_Kind,
	first_span: sp.Span,
	first_name: string,
	is_async: bool,
	pure := false,
) -> ast.Expr {
	type_params := parse_ts_type_parameters_after_first_param(p, start, open_span, first_kind, first_span, first_name)
	return _finish_committed_generic_arrow(p, start, type_params, is_async, pure)
}

@(private = "file", require_results)
_finish_committed_generic_arrow :: proc(
	p: ^Parser,
	start: u32,
	type_params: ^ast.Ts_Type_Parameter_Declaration,
	is_async: bool,
	pure: bool,
) -> ast.Expr {
	if has_fatal_error(p) {
		return make_invalid_expr(p, end_span(p, start), last_diag_idx(p))
	}

	param_add := Context{.In}
	param_rem := Context{.Yield, .Decorator, .Disallow_Yield_Expr, .Disallow_Arrow_Return_Type, .Disallow_As_Expr}
	if is_async {
		param_add += {.Await, .Disallow_Await_Expr}
	} else {
		param_rem += {.Await, .Disallow_Await_Expr}
	}
	prev_ctx := ctx_with(p, param_add, param_rem)
	this_param, params := parse_formal_parameters_with_this(p, .Arrow_Formal, false)
	ctx_restore(p, prev_ctx)

	if has_fatal_error(p) {
		return make_invalid_expr(p, end_span(p, start), last_diag_idx(p))
	}

	return_type: ^ast.Ts_Type_Annotation
	if at(p, .Colon) {
		return_type = parse_ts_return_type_annotation(p)
	}

	if this_param != nil {
		_ = error_at(p, diag.DIAG_T_INVALID_THIS_PARAM, this_param.span, "arrow_function_this_param")
	}

	return parse_arrow_function_rest_ts(p, start, type_params, params, return_type, is_async, pure)
}

// Speculatively parse a parenthesized TypeScript typed arrow function `(a: T, b?: U)[: R] => body`
// or `async (a: T)[: R] => body`, memoizing failures in `not_parenthesized_arrow`.
@(require_results)
try_parse_ts_typed_arrow_function :: #force_no_inline proc(
	p: ^Parser,
	start: u32,
	is_async: bool,
	pure := false,
) -> (
	ast.Expr,
	bool,
) {
	if _, not_arrow := p.state.not_parenthesized_arrow[start]; not_arrow {
		return nil, false
	}
	if !at(p, .L_Paren) {
		return nil, false
	}

	cp := checkpoint(p)
	open_span := lexer.token_span(p.cur_tok)
	bump_any(p) // consume `(`
	if expr, ok := _try_parse_ts_typed_arrow_after_lparen_impl(p, start, open_span, is_async, pure); ok {
		return expr, true
	}
	p.state.not_parenthesized_arrow[start] = {}
	rewind(p, cp)
	return nil, false
}

// Same as `try_parse_ts_typed_arrow_function` when `(` has already been consumed.
@(require_results)
try_parse_ts_typed_arrow_function_after_lparen :: #force_no_inline proc(
	p: ^Parser,
	start: u32,
	open_span: sp.Span,
	is_async: bool,
	pure := false,
) -> (
	ast.Expr,
	bool,
) {
	if _, not_arrow := p.state.not_parenthesized_arrow[start]; not_arrow {
		return nil, false
	}
	cp := checkpoint(p)
	if expr, ok := _try_parse_ts_typed_arrow_after_lparen_impl(p, start, open_span, is_async, pure); ok {
		return expr, true
	}
	p.state.not_parenthesized_arrow[start] = {}
	rewind(p, cp)
	return nil, false
}

@(private = "file", require_results)
_try_parse_ts_typed_arrow_after_lparen_impl :: proc(
	p: ^Parser,
	start: u32,
	open_span: sp.Span,
	is_async: bool,
	pure: bool,
) -> (
	ast.Expr,
	bool,
) {
	param_add := Context{.In}
	param_rem := Context{.Yield, .Decorator, .Disallow_Yield_Expr, .Disallow_Arrow_Return_Type, .Disallow_As_Expr}
	if is_async {
		param_add += {.Await, .Disallow_Await_Expr}
	} else {
		param_rem += {.Await, .Disallow_Await_Expr}
	}
	prev_ctx := ctx_with(p, param_add, param_rem)
	this_param, params := parse_formal_parameters_with_this_after_lparen(p, open_span.start, open_span, .Arrow_Formal, false)
	ctx_restore(p, prev_ctx)

	if has_fatal_error(p) {
		return nil, false
	}

	return_type: ^ast.Ts_Type_Annotation
	if at(p, .Colon) {
		return_type = parse_ts_return_type_annotation(p)
	}

	if has_fatal_error(p) || !at(p, .Arrow) || lexer.token_is_on_new_line(p.cur_tok) {
		return nil, false
	}

	if this_param != nil {
		_ = error_at(p, diag.DIAG_T_INVALID_THIS_PARAM, this_param.span, "arrow_function_this_param")
	}

	return parse_arrow_function_rest_ts(p, start, nil, params, return_type, is_async, pure), true
}

// Speculatively parse a TS typed arrow function `(ident: T, ...)[: R] => body` or
// `(ident?: T, ...)[: R] => body` after `(` and the first `.Ident` have already been consumed.
// Takes a checkpoint only at `:` / `?` and rewinds back there cleanly on failure.
@(require_results)
try_parse_ts_typed_arrow_after_first_ident :: #force_no_inline proc(
	p: ^Parser,
	start: u32,
	open_span: sp.Span,
	ident_span: sp.Span,
	ident_name: string,
	pure := false,
) -> (
	ast.Expr,
	bool,
) {
	if _, not_arrow := p.state.not_parenthesized_arrow[start]; not_arrow {
		return nil, false
	}

	cp := checkpoint(p)
	param_add := Context{.In}
	param_rem := Context{.Await, .Yield, .Decorator, .Disallow_Await_Expr, .Disallow_Yield_Expr, .Disallow_Arrow_Return_Type, .Disallow_As_Expr}
	prev_ctx := ctx_with(p, param_add, param_rem)

	bi := alloc_binding_ident(p, ident_span, ident_name)
	param_flags: ast.Param_Flags
	if eat(p, .Question) {
		param_flags += {.Optional}
	}
	type_ann := parse_ts_type_annotation(p)
	init: ast.Expr = nil
	if !has_fatal_error(p) && eat(p, .Eq) {
		if .Optional in param_flags {
			_ = error_at(
				p,
				diag.DIAG_T_INVALID_OPTIONAL_OR_DEFINITE,
				ident_span,
				"param_optional_and_initializer",
			)
		}
		init = parse_assignment_expression_or_higher(p)
	}

	param_span := end_span(p, ident_span.start)
	if intrinsics.unlikely(has_any_error(p)) {
		param_span = span_enclosing(param_span, ident_span)
		if type_ann != nil {
			param_span = span_enclosing(param_span, type_ann.span)
		}
		if init != nil {
			param_span = span_enclosing(param_span, ast.expr_span(init))
		}
	}
	first_param := alloc_node(
		p,
		ast.Formal_Parameter{
			span            = param_span,
			flags           = param_flags,
			pattern         = bi,
			type_annotation = type_ann,
			initializer     = init,
		},
		.Formal_Parameter,
	)

	params: ^ast.Formal_Parameters
	if !has_fatal_error(p) && eat(p, .Comma) {
		_, params = parse_formal_parameters_with_this_after_lparen(
			p,
			open_span.start,
			open_span,
			.Arrow_Formal,
			false,
			false,
			first_param,
		)
	} else {
		_ = expect_closing(p, .R_Paren, open_span)
		items, err := arena.alloc_slice_1(p.a, first_param)
		if intrinsics.unlikely(err != nil) {
			handle_oom(p)
			items = nil
		}
		params_span := end_span(p, open_span.start)
		if intrinsics.unlikely(has_any_error(p)) {
			params_span = span_enclosing(params_span, first_param.span)
		}
		params = alloc_node(
			p,
			ast.Formal_Parameters{
				span  = params_span,
				kind  = .Arrow_Formal,
				items = items,
			},
			.Formal_Parameters,
		)
	}
	ctx_restore(p, prev_ctx)

	if has_fatal_error(p) {
		p.state.not_parenthesized_arrow[start] = {}
		rewind(p, cp)
		return nil, false
	}

	return_type: ^ast.Ts_Type_Annotation
	if at(p, .Colon) {
		return_type = parse_ts_return_type_annotation(p)
	}

	if has_fatal_error(p) || !at(p, .Arrow) || lexer.token_is_on_new_line(p.cur_tok) {
		p.state.not_parenthesized_arrow[start] = {}
		rewind(p, cp)
		return nil, false
	}

	return parse_arrow_function_rest_ts(p, start, nil, params, return_type, false, pure), true
}

// Speculatively parse a TS typed arrow function `(first, rest...)[: R] => body` after `first,` has
// already been parsed into `first_param` and cursor sits on the second parameter.
@(require_results)
try_parse_ts_typed_arrow_with_first_param :: #force_no_inline proc(
	p: ^Parser,
	start: u32,
	open_span: sp.Span,
	first_param: ^ast.Formal_Parameter,
	pure := false,
) -> (
	ast.Expr,
	bool,
) {
	if _, not_arrow := p.state.not_parenthesized_arrow[start]; not_arrow {
		return nil, false
	}
	cp := checkpoint(p)
	param_add := Context{.In}
	param_rem := Context{.Await, .Yield, .Decorator, .Disallow_Await_Expr, .Disallow_Yield_Expr, .Disallow_Arrow_Return_Type, .Disallow_As_Expr}
	prev_ctx := ctx_with(p, param_add, param_rem)
	_, params := parse_formal_parameters_with_this_after_lparen(
		p,
		open_span.start,
		open_span,
		.Arrow_Formal,
		false,
		false,
		first_param,
	)
	ctx_restore(p, prev_ctx)

	if has_fatal_error(p) {
		p.state.not_parenthesized_arrow[start] = {}
		rewind(p, cp)
		return nil, false
	}

	return_type: ^ast.Ts_Type_Annotation
	if at(p, .Colon) {
		return_type = parse_ts_return_type_annotation(p)
	}

	if has_fatal_error(p) || !at(p, .Arrow) || lexer.token_is_on_new_line(p.cur_tok) {
		p.state.not_parenthesized_arrow[start] = {}
		rewind(p, cp)
		return nil, false
	}

	return parse_arrow_function_rest_ts(p, start, nil, params, return_type, false, pure), true
}

// Parse the concise body of an arrow function: either a block Function_Body (`expression = false`)
// or an AssignmentExpression (`expression = true`, preserving caller's `[In]` context).
@(require_results)
parse_arrow_function_body :: proc(p: ^Parser, is_async: bool) -> (ast.Arrow_Function_Body, bool) {
	if !enter_depth(p) {
		return make_invalid_expr(p, lexer.token_span(p.cur_tok), 0), true
	}
	defer exit_depth(p)

	if at(p, .L_Curly) {
		add := Context{.In, .Return}
		rem := Context{.Yield, .Top_Level, .Decorator, .Disallow_Await_Expr, .Disallow_Yield_Expr, .Disallow_Arrow_Return_Type, .Disallow_As_Expr}
		if is_async {
			add += {.Await}
		} else {
			rem += {.Await}
		}
		prev_ctx := ctx_with(p, add, rem)
		defer ctx_restore(p, prev_ctx)

		body := parse_function_body(p)
		return body, false
	}

	add: Context
	rem := Context{.Yield, .Top_Level, .Decorator, .Disallow_Await_Expr, .Disallow_Yield_Expr}
	if is_async {
		add += {.Await}
	} else {
		rem += {.Await}
	}
	prev_ctx := ctx_with(p, add, rem)
	defer ctx_restore(p, prev_ctx)

	expr := parse_assignment_expression_or_higher(p)
	return expr, true
}
