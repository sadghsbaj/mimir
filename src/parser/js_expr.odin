#+vet explicit-allocators
#+private
package parser

import "mimir:ast"
import "mimir:lexer"

// Stubs for Track 2 (JS expressions). Replaced in Track 2 implementation.

@(require_results)
parse_expr :: proc(p: ^Parser) -> ast.Expr {
	return make_invalid_expr(p, lexer.token_span(p.cur_tok), 0)
}

@(require_results)
parse_assignment_expression_or_higher :: proc(p: ^Parser) -> ast.Expr {
	return make_invalid_expr(p, lexer.token_span(p.cur_tok), 0)
}

@(require_results)
parse_lhs_expression_or_higher :: proc(p: ^Parser) -> ast.Expr {
	return make_invalid_expr(p, lexer.token_span(p.cur_tok), 0)
}

@(require_results)
parse_primary_expression :: proc(p: ^Parser) -> ast.Expr {
	return make_invalid_expr(p, lexer.token_span(p.cur_tok), 0)
}

@(require_results)
parse_identifier_name :: proc(p: ^Parser) -> ^ast.Ident_Name {
	span := lexer.token_span(p.cur_tok)
	name := cur_ident_str(p)
	bump_any(p)
	return alloc_node(p, ast.Ident_Name{span = span, name = name}, .Ident_Name)
}

@(require_results)
parse_identifier_reference :: proc(p: ^Parser) -> ^ast.Ident_Ref {
	span := lexer.token_span(p.cur_tok)
	name := cur_ident_str(p)
	bump_any(p)
	return alloc_node(p, ast.Ident_Ref{span = span, name = name}, .Ident_Ref)
}

@(require_results)
parse_private_identifier :: proc(p: ^Parser) -> ^ast.Private_Ident {
	span := lexer.token_span(p.cur_tok)
	name := cur_ident_str(p)
	bump_any(p)
	return alloc_node(p, ast.Private_Ident{span = span, name = name}, .Private_Ident)
}

@(require_results)
parse_string_literal :: proc(p: ^Parser) -> ^ast.String_Literal {
	span := lexer.token_span(p.cur_tok)
	raw := cur_src(p)
	val := cur_string_val(p)
	bump_any(p)
	return alloc_node(p, ast.String_Literal{span = span, value = val, raw = raw}, .String_Literal)
}

@(require_results)
parse_decorators :: proc(p: ^Parser) -> []^ast.Decorator {
	return nil
}

@(require_results)
parse_import_expression :: proc(p: ^Parser, start: u32, phase: ast.Import_Phase) -> ast.Expr {
	return make_invalid_expr(p, end_span(p, start), 0)
}
