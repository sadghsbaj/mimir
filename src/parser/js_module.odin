#+vet explicit-allocators
#+private
package parser

import "mimir:ast"
import "mimir:lexer"

// Stubs for Track 3 (JS ES modules). Replaced in Track 3 implementation.

@(require_results)
parse_import_declaration :: proc(p: ^Parser) -> ^ast.Import_Declaration {
	return alloc_node(p, ast.Import_Declaration{
		span = lexer.token_span(p.cur_tok),
	}, .Import_Declaration)
}

@(require_results)
parse_export_declaration :: proc(p: ^Parser, decorators: []^ast.Decorator) -> ast.Stmt {
	return make_invalid_stmt(p, lexer.token_span(p.cur_tok), 0)
}
