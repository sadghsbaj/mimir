#+vet explicit-allocators
#+private
package parser

import "mimir:ast"

// Stubs for Track 3 (JS classes). Replaced in Track 3 implementation.

@(require_results)
parse_class_declaration :: proc(
	p: ^Parser,
	start: u32,
	decorators: []^ast.Decorator,
) -> ^ast.Class_Node {
	return alloc_node(p, ast.Class_Node{
		span       = end_span(p, start),
		kind       = .Declaration,
		decorators = decorators,
	}, .Class_Node)
}

@(require_results)
parse_class_expression :: proc(
	p: ^Parser,
	start: u32,
	decorators: []^ast.Decorator,
) -> ^ast.Class_Node {
	return alloc_node(p, ast.Class_Node{
		span       = end_span(p, start),
		kind       = .Expression,
		decorators = decorators,
	}, .Class_Node)
}
