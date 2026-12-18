#+vet explicit-allocators
package css_parser

import sp "mimir:span"
import css_ast "mimir_css:ast"
import css_syntax "mimir_css:syntax"

// =============================================================================
// Dialect & Legacy At-Rules:
// CSS Modules `@value`, Tailwind v4 (all 10 at-rules), deprecated `@nest`
// =============================================================================

// Parse CSS Modules `@value <prelude>;` (requires `.Css_Modules` dialect; recovers cleanly when disabled).
@(private, require_results)
parse_css_module_value_rule :: proc(
	p: ^Parser,
	at_tok: css_syntax.Token,
	name: string,
) -> css_ast.Block_Item {
	start := at_tok.start
	flags := at_rule_base_flags(at_tok, name)

	if !has_dialect(p, .Css_Modules) {
		_ = emit_error(
			p,
			css_syntax.DIAG_C_DIALECT_DISABLED,
			css_syntax.token_span(at_tok),
			"css_modules_value_disabled",
			found = "@value",
			hint = "enable_css_modules_dialect",
		)
	}

	advance(p) // consume @value

	prelude := parse_component_value_list(
		p,
		{.Semicolon, .R_Curly},
		stop_at_curly = true,
		decl_hints = nil,
	)

	if eat(p, .Semicolon) {
		flags += {.Has_Semicolon}
	} else if !at(p, .R_Curly) && !at_eof(p) {
		_ = emit_error(
			p,
			css_syntax.DIAG_C_EXPECTED_TOKEN,
			cur_span(p),
			"expected_value_semicolon",
			expected = ";",
			found = css_syntax.token_kind_name(p.cur_tok.kind),
		)
		_ = recover_rule(p, stop_at_r_curly = p.depth > 0)
	}

	return alloc_node(p, css_ast.Css_Module_Value_Rule{
		span    = end_span(p, start),
		flags   = flags,
		prelude = prelude,
	}, .Css_Module_Value_Rule)
}

// Parse all 10 Tailwind v4 at-rules:
// `@theme`, `@utility`, `@variant`, `@custom-variant`, `@apply`, `@source`, `@reference`,
// `@config`, `@plugin`, `@slot`.
// Emits `DIAG_C_DIALECT_DISABLED` when `.Tailwind_V4` is disabled while still recovering losslessly.
@(private, require_results)
parse_tailwind_at_rule :: proc(
	p: ^Parser,
	at_tok: css_syntax.Token,
	name: string,
	at_kind: css_syntax.At_Rule_Kind,
) -> css_ast.Block_Item {
	start := at_tok.start
	name_span := css_syntax.token_span(at_tok)
	flags := at_rule_base_flags(at_tok, name)

	if !has_dialect(p, .Tailwind_V4) {
		_ = emit_error(
			p,
			css_syntax.DIAG_C_DIALECT_DISABLED,
			name_span,
			"tailwind_v4_at_rule_disabled",
			found = name,
			hint = "enable_tailwind_v4_dialect",
		)
	}

	prelude: []css_ast.Component_Value

	#partial switch at_kind {
	case .Apply:
		// `@apply bg-[#fff]/50 hover:text-sm;` uses `.Tailwind_Utility` contextual lexing.
		advance_in(p, .Tailwind_Utility)
		buf: Small_Buf(css_ast.Component_Value, 8) = ---
		small_buf_init(&buf)
		for !at_eof(p) && !at(p, .Semicolon) && !at(p, .R_Curly) && !at(p, .L_Curly) {
			prev_start := p.cur_tok.start
			tok := p.cur_tok
			cv := _tailwind_token_to_cv(p, tok)
			small_buf_push(p, &buf, cv)
			advance_in(p, .Tailwind_Utility)
			if !at_eof(p) && p.cur_tok.start <= prev_start {
				advance(p)
				break
			}
		}
		prelude = small_buf_finish(p, &buf)

	case .Utility, .Variant, .Custom_Variant:
		// Utility/variant names allow leading digits (`2xl`), slashes (`w/2`), and `@xl`.
		advance_in(p, .Tailwind_Utility_Name)
		buf: Small_Buf(css_ast.Component_Value, 8) = ---
		small_buf_init(&buf)
		if !at_eof(p) && !at(p, .Semicolon) && !at(p, .R_Curly) && !at(p, .L_Curly) {
			first_cv := parse_component_value(p, stop_at_curly = true, decl_hints = nil)
			small_buf_push(p, &buf, first_cv)
		}
		// Remaining prelude tokens (e.g. `-*`, `(&::before)`, `(&:where(...))`) in `.Regular` mode.
		for !at_eof(p) && !at(p, .Semicolon) && !at(p, .R_Curly) && !at(p, .L_Curly) {
			prev_start := p.cur_tok.start
			cv := parse_component_value(p, stop_at_curly = true, decl_hints = nil)
			small_buf_push(p, &buf, cv)
			if !at_eof(p) && p.cur_tok.start <= prev_start {
				advance(p)
			}
		}
		prelude = small_buf_finish(p, &buf)

	case:
		// `@theme`, `@source`, `@reference`, `@config`, `@plugin`, `@slot`.
		advance(p)
		prelude = parse_component_value_list(
			p,
			{.Semicolon, .R_Curly},
			stop_at_curly = true,
			decl_hints = nil,
		)
	}

	has_block := false
	block_span := sp.SPAN_NONE
	items: []css_ast.Block_Item

	if at(p, .L_Curly) {
		has_block = true
		flags += {.Has_Block}
		in_style := at_kind == .Utility || at_kind == .Variant || at_kind == .Custom_Variant || p.depth > 0
		items, block_span = parse_declaration_or_rule_block(p, in_style_rule = in_style)
	} else if eat(p, .Semicolon) {
		flags += {.Has_Semicolon}
	} else if !at(p, .R_Curly) && !at_eof(p) {
		// Expected `;` or `{` depending on the Tailwind directive.
		if at_kind == .Theme || at_kind == .Utility || at_kind == .Variant {
			_ = emit_error(
				p,
				css_syntax.DIAG_C_EXPECTED_TOKEN,
				cur_span(p),
				"expected_tailwind_block",
				expected = "{",
				found = css_syntax.token_kind_name(p.cur_tok.kind),
			)
		} else {
			_ = emit_error(
				p,
				css_syntax.DIAG_C_EXPECTED_TOKEN,
				cur_span(p),
				"expected_tailwind_semicolon",
				expected = ";",
				found = css_syntax.token_kind_name(p.cur_tok.kind),
			)
		}
		_ = recover_rule(p, stop_at_r_curly = p.depth > 0)
	}

	return alloc_node(p, css_ast.Tailwind_At_Rule{
		span       = end_span(p, start),
		kind       = at_kind,
		flags      = flags,
		has_block  = has_block,
		name_span  = name_span,
		block_span = block_span,
		name       = name,
		prelude    = prelude,
		items      = items,
	}, .Tailwind_At_Rule)
}

// Parse deprecated `@nest <selector> { <items> }` cleanly into Unknown_At_Rule with mixed block recovery.
@(private, require_results)
parse_nest_rule :: proc(
	p: ^Parser,
	at_tok: css_syntax.Token,
	name: string,
) -> css_ast.Block_Item {
	start := at_tok.start
	name_span := css_syntax.token_span(at_tok)
	flags := at_rule_base_flags(at_tok, name)
	advance(p) // consume @nest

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
		items, block_span = parse_declaration_or_rule_block(p, in_style_rule = true)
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
	}, .Unknown_At_Rule)
}

@(private = "file", require_results)
_tailwind_token_to_cv :: proc(p: ^Parser, tok: css_syntax.Token) -> css_ast.Component_Value {
	span := css_syntax.token_span(tok)
	flags: css_ast.Value_Flags
	if .Preceding_Whitespace in tok.flags {
		flags += {.Preceding_Whitespace}
	}
	if .Escaped in tok.flags {
		flags += {.Escaped}
	}
	cv := css_ast.Component_Value{
		span  = span,
		kind  = .Ident,
		flags = flags,
	}
	if .Escaped in tok.flags {
		cv.payload.decoded = alloc_decoded_string(p, span, token_raw(p, tok))
	}
	return cv
}
