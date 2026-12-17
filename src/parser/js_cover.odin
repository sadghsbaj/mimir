#+vet explicit-allocators
#+private
package parser

import "mimir:ast"

// Stubs for Track 2 (JS cover grammar conversions). Replaced in Track 2 implementation.

@(require_results)
expr_to_assign_target :: proc(p: ^Parser, expr: ast.Expr) -> ast.Assign_Target {
	return alloc_node(p, ast.Invalid_Expr{span = ast.expr_span(expr)}, .Invalid_Expr)
}

@(require_results)
expr_to_simple_assign_target :: proc(p: ^Parser, expr: ast.Expr) -> ast.Simple_Assign_Target {
	return alloc_node(p, ast.Invalid_Expr{span = ast.expr_span(expr)}, .Invalid_Expr)
}

@(require_results)
cover_expr_to_binding_pattern :: proc(p: ^Parser, expr: ast.Expr) -> ast.Binding_Pattern {
	return make_invalid_binding(p, ast.expr_span(expr), 0)
}
