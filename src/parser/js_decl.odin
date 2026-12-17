#+vet explicit-allocators
#+private
package parser

import "mimir:ast"
import "mimir:lexer"

// Stubs for Track 3 (JS declarations). Replaced in Track 3 implementation.

@(require_results)
parse_variable_statement :: proc(
	p: ^Parser,
	stmt_ctx: Statement_Context,
) -> ^ast.Variable_Declaration {
	return alloc_node(p, ast.Variable_Declaration{
		span = lexer.token_span(p.cur_tok),
	}, .Variable_Declaration)
}

@(require_results)
parse_variable_declaration :: proc(
	p: ^Parser,
	kind: ast.Variable_Decl_Kind,
	is_for: bool,
) -> ^ast.Variable_Declaration {
	return alloc_node(p, ast.Variable_Declaration{
		span = lexer.token_span(p.cur_tok),
		kind = kind,
	}, .Variable_Declaration)
}

@(require_results)
parse_declaration :: proc(p: ^Parser, decorators: []^ast.Decorator) -> ast.Decl {
	return alloc_node(p, ast.Variable_Declaration{
		span = lexer.token_span(p.cur_tok),
	}, .Variable_Declaration)
}

@(require_results)
is_let_declaration :: proc(p: ^Parser, stmt_ctx: Statement_Context) -> bool {
	return false
}

@(require_results)
is_using_declaration :: proc(p: ^Parser) -> bool {
	return false
}

@(require_results)
is_await_using_declaration :: proc(p: ^Parser) -> bool {
	return false
}
