#+vet explicit-allocators
#+private
package parser

import "mimir:ast"
import "mimir:lexer"

// Stubs for Track 2 (JS binding patterns & formal parameters). Replaced in Track 2 implementation.

@(require_results)
parse_binding_pattern :: proc(p: ^Parser) -> ast.Binding_Pattern {
	return make_invalid_binding(p, lexer.token_span(p.cur_tok), 0)
}

@(require_results)
parse_binding_identifier :: proc(p: ^Parser) -> ^ast.Binding_Ident {
	span := lexer.token_span(p.cur_tok)
	name := cur_ident_str(p)
	bump_any(p)
	return alloc_node(p, ast.Binding_Ident{span = span, name = name}, .Binding_Ident)
}

@(require_results)
parse_formal_parameters :: proc(p: ^Parser, kind: ast.Formal_Param_Kind) -> ^ast.Formal_Parameters {
	return alloc_node(p, ast.Formal_Parameters{
		span = lexer.token_span(p.cur_tok),
		kind = kind,
	}, .Formal_Parameters)
}
