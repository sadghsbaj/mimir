#+vet explicit-allocators
#+private
package parser

import "mimir:ast"
import "mimir:lexer"

// Stubs for Track 3 (JS functions & methods). Replaced in Track 3 implementation.

@(require_results)
parse_function :: proc(
	p: ^Parser,
	start: u32,
	kind: ast.Function_Kind,
	is_async: bool,
) -> ^ast.Function_Node {
	flags: ast.Function_Flags
	if is_async {
		flags += {.Async}
	}
	return alloc_node(p, ast.Function_Node{
		span  = end_span(p, start),
		kind  = kind,
		flags = flags,
	}, .Function_Node)
}

@(require_results)
parse_function_body :: proc(p: ^Parser) -> ^ast.Function_Body {
	return alloc_node(p, ast.Function_Body{span = lexer.token_span(p.cur_tok)}, .Function_Body)
}

@(require_results)
parse_method :: proc(
	p: ^Parser,
	is_async: bool,
	is_generator: bool,
	is_getter: bool,
	is_setter: bool,
) -> ^ast.Function_Node {
	flags: ast.Function_Flags
	if is_async {
		flags += {.Async}
	}
	if is_generator {
		flags += {.Generator}
	}
	return alloc_node(p, ast.Function_Node{
		span  = lexer.token_span(p.cur_tok),
		kind  = .Expression,
		flags = flags,
	}, .Function_Node)
}
