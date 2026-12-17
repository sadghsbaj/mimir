#+vet explicit-allocators
#+private
package parser

import "mimir:ast"
import "mimir:lexer"

// Stubs for Track 2 (JS object literals & property keys). Replaced in Track 2 implementation.

@(require_results)
parse_object_expression :: proc(p: ^Parser) -> ^ast.Object_Expr {
	return alloc_node(p, ast.Object_Expr{span = lexer.token_span(p.cur_tok)}, .Object_Expr)
}

@(require_results)
parse_property_key :: proc(p: ^Parser) -> (key: ast.Property_Key, computed: bool) {
	return parse_identifier_name(p), false
}
