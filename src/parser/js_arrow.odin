#+vet explicit-allocators
#+private
package parser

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

	binding := alloc_node(p, ast.Binding_Ident{span = ident_span, name = ident_name}, .Binding_Ident)
	param := alloc_node(
		p,
		ast.Formal_Parameter{
			span    = ident_span,
			pattern = binding,
		},
		.Formal_Parameter,
	)
	items := [1]^ast.Formal_Parameter{param}
	params := alloc_node(
		p,
		ast.Formal_Parameters{
			span  = ident_span,
			kind  = .Arrow_Formal,
			items = alloc_slice_from_buf(p, items[:]),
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
	_ = expect_arrow(p)
	body, is_expr := parse_arrow_function_body(p, is_async)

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
	return alloc_node(
		p,
		ast.Arrow_Function_Expr{
			span   = span,
			params = params,
			body   = body,
			flags  = flags,
		},
		.Arrow_Function_Expr,
	)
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
		rem := Context{.Yield, .Top_Level, .Decorator, .Disallow_Await_Expr, .Disallow_Yield_Expr}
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
