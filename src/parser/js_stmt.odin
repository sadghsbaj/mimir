#+vet explicit-allocators
#+private
package parser

import "mimir:ast"
import "mimir:lexer"

// Stubs for Track 3 (JS statements). Replaced in Track 3 implementation.

@(require_results)
parse_program_body :: proc(p: ^Parser) -> ([]^ast.Directive, []ast.Stmt) {
	return nil, nil
}

@(require_results)
parse_statement_list_item :: proc(p: ^Parser, stmt_ctx: Statement_Context) -> ast.Stmt {
	return make_invalid_stmt(p, lexer.token_span(p.cur_tok), 0)
}

@(require_results)
parse_statement :: proc(p: ^Parser, stmt_ctx: Statement_Context) -> ast.Stmt {
	return make_invalid_stmt(p, lexer.token_span(p.cur_tok), 0)
}

@(require_results)
parse_block_statement :: proc(p: ^Parser) -> ^ast.Block_Stmt {
	return alloc_node(p, ast.Block_Stmt{span = lexer.token_span(p.cur_tok)}, .Block_Stmt)
}

@(require_results)
parse_directives_and_statements :: proc(
	p: ^Parser,
	is_top_level: bool,
) -> (
	[]^ast.Directive,
	[]ast.Stmt,
) {
	return nil, nil
}
