#+vet explicit-allocators
#+private
package parser

import "mimir:ast"
import "mimir:lexer"

// Stubs for Track 2 (JS arrow functions). Replaced in Track 2 implementation.

@(require_results)
parse_arrow_function_body :: proc(p: ^Parser, is_async: bool) -> (ast.Arrow_Function_Body, bool) {
	return make_invalid_expr(p, lexer.token_span(p.cur_tok), 0), true
}
