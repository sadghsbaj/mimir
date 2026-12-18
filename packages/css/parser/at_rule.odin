#+vet explicit-allocators
package css_parser

import sp "mimir:span"
import css_ast "mimir_css:ast"
import css_syntax "mimir_css:syntax"

// Central extensible dispatch for all CSS `@`-rules.
// Track 2A provides generic lossless Unknown_At_Rule parsing and exposes block/value/selector helpers;
// Track 2B wires dedicated structured parsers into the At_Rule_Kind switch below.
@(private, require_results)
parse_at_rule :: proc(p: ^Parser) -> css_ast.Block_Item {
	if !at(p, .At_Keyword) {
		return nil
	}

	tok := p.cur_tok
	raw := token_raw(p, tok)
	name_raw := raw[1:] if len(raw) > 1 else ""
	name := decode_ident_slice(p, name_raw, .Escaped in tok.flags)
	at_kind := css_syntax.lookup_at_rule(name)

	#partial switch at_kind {
	case:
		return parse_unknown_at_rule(p, tok, name)
	}
}

// Parse any generic/unknown/forward-compatible `@name <prelude> ( ; | { <items> } )` losslessly.
@(private, require_results)
parse_unknown_at_rule :: proc(
	p: ^Parser,
	at_tok: css_syntax.Token,
	name: string,
) -> ^css_ast.Unknown_At_Rule {
	start := at_tok.start
	name_span := css_syntax.token_span(at_tok)
	flags: css_ast.At_Rule_Flags
	if .Escaped in at_tok.flags {
		flags += {.Name_Escaped}
	}
	if len(name) > 0 && name[0] == '-' {
		flags += {.Vendor_Prefixed}
	}

	advance(p) // consume @name

	prelude := parse_component_value_list(
		p,
		{.Semicolon, .R_Curly},
		stop_at_curly = true,
		decl_hints = nil,
	)

	has_block := false
	block_span := sp.SPAN_NONE
	items: []css_ast.Block_Item

	if at(p, .L_Curly) {
		has_block = true
		flags += {.Has_Block}
		items, block_span = parse_declaration_or_rule_block(p, in_style_rule = false)
	} else if eat(p, .Semicolon) {
		flags += {.Has_Semicolon}
	}

	return alloc_node(p, css_ast.Unknown_At_Rule{
		span       = end_span(p, start),
		flags      = flags,
		has_block  = has_block,
		name_span  = name_span,
		block_span = block_span,
		name       = name,
		prelude    = prelude,
		items      = items,
		raw_block  = nil,
	}, .Unknown_At_Rule)
}
