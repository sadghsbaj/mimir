#+vet explicit-allocators
package css_parser

import sp "mimir:span"
import css_ast "mimir_css:ast"
import css_syntax "mimir_css:syntax"

// =============================================================================
// Font, Counter, Color-Profile, Page & Viewport At-Rules:
// `@font-face`, `@font-feature-values`, `@font-palette-values`,
// `@counter-style`, `@color-profile`, `@page` (+ 16 margin boxes), `@viewport`
// =============================================================================

// Parse `@font-face { <descriptors> }` with contextual `unicode-range` re-lexing.
@(private, require_results)
parse_font_face_rule :: proc(
	p: ^Parser,
	at_tok: css_syntax.Token,
	name: string,
) -> css_ast.Block_Item {
	start := at_tok.start
	flags := at_rule_base_flags(at_tok, name)
	advance(p) // consume @font-face

	if !at(p, .L_Curly) {
		diag_idx := emit_error(
			p,
			css_syntax.DIAG_C_INVALID_AT_RULE,
			cur_span(p),
			"unexpected_font_face_prelude",
			expected = "{",
			found = css_syntax.token_kind_name(p.cur_tok.kind),
		)
		_ = parse_component_value_list(p, {.Semicolon, .R_Curly}, stop_at_curly = true)
		if !at(p, .L_Curly) {
			return recover_bogus_at_rule(p, start, diag_idx)
		}
	}

	flags += {.Has_Block}
	decls, block_span := _parse_font_face_block(p)

	return alloc_node(p, css_ast.Font_Face_Rule{
		span         = end_span(p, start),
		flags        = flags,
		block_span   = block_span,
		declarations = decls,
	}, .Font_Face_Rule)
}

@(private = "file", require_results)
_parse_font_face_block :: proc(p: ^Parser) -> ([]^css_ast.Declaration, sp.Span) {
	block_start := p.cur_tok.start
	advance(p) // consume '{'

	if !enter_depth(p) {
		_ = recover_until_block_end(p)
		_ = eat(p, .R_Curly)
		return nil, end_span(p, block_start)
	}
	defer leave_depth(p)

	decls: Small_Buf(^css_ast.Declaration, 8) = ---
	small_buf_init(&decls)

	for !at_eof(p) && !at(p, .R_Curly) && !p.fatal_error_set {
		loop_start := p.cur_tok.start
		if eat(p, .Semicolon) {
			continue
		}

		// Handle `unicode-range: U+0025-00FF, U+4??;` using contextual `.Unicode_Range` re-lexing.
		if at(p, .Ident) && css_syntax.ascii_ieq(decode_ident(p, p.cur_tok), "unicode-range") && peek(p).kind == .Colon {
			decl := _parse_unicode_range_descriptor(p)
			if decl != nil {
				small_buf_push(p, &decls, decl)
			}
			continue
		}

		decl, ok := parse_declaration(p, allow_curly_stop = false)
		if ok && decl != nil {
			small_buf_push(p, &decls, decl)
		} else if !p.oom_hit && !p.fatal_error_set {
			if !check_recovery_budget(p) {
				break
			}
			_ = emit_error(
				p,
				css_syntax.DIAG_C_INVALID_DECLARATION,
				cur_span(p),
				"invalid_font_face_descriptor",
				found = css_syntax.token_kind_name(p.cur_tok.kind),
			)
			_ = recover_until_semicolon_or_block_end(p)
		}

		if !at_eof(p) && !at(p, .R_Curly) && !p.fatal_error_set && p.cur_tok.start <= loop_start {
			advance(p)
		}
	}

	if !eat(p, .R_Curly) && !p.oom_hit && !p.fatal_error_set {
		_ = emit_error(
			p,
			css_syntax.DIAG_C_UNCLOSED_BLOCK,
			cur_span(p),
			"unclosed_font_face_block",
			expected = "}",
			found = css_syntax.token_kind_name(p.cur_tok.kind),
		)
	}

	return small_buf_finish(p, &decls), end_span(p, block_start)
}

@(private = "file", require_results)
_parse_unicode_range_descriptor :: proc(p: ^Parser) -> ^css_ast.Declaration {
	start := p.cur_tok.start
	name_tok := p.cur_tok
	name_span := css_syntax.token_span(name_tok)
	name := decode_ident(p, name_tok)

	flags: css_ast.Decl_Flags
	if .Escaped in name_tok.flags {
		flags += {.Name_Escaped}
	}

	advance(p) // consume `unicode-range`
	_ = eat(p, .Colon)

	vals: Small_Buf(css_ast.Component_Value, 8) = ---
	small_buf_init(&vals)

	for !at_eof(p) && !at(p, .Semicolon) && !at(p, .R_Curly) {
		prev_start := p.cur_tok.start
		if at(p, .Ident) {
			raw := token_raw(p, p.cur_tok)
			if len(raw) == 1 && (raw[0] == 'U' || raw[0] == 'u') {
				relex_unicode_range(p)
			}
		}
		cv := parse_component_value(p, stop_at_curly = false, decl_hints = &flags)
		small_buf_push(p, &vals, cv)
		if !at_eof(p) && p.cur_tok.start <= prev_start {
			advance(p)
		}
	}

	if eat(p, .Semicolon) {
		flags += {.Has_Semicolon}
	}

	return alloc_node(p, css_ast.Declaration{
		span      = end_span(p, start),
		flags     = flags,
		name_span = name_span,
		name      = name,
		values    = small_buf_finish(p, &vals),
	}, .Declaration)
}

// Parse `@font-feature-values <family-name># { <feature-value-block>* }`.
@(private, require_results)
parse_font_feature_values_rule :: proc(
	p: ^Parser,
	at_tok: css_syntax.Token,
	name: string,
) -> css_ast.Block_Item {
	start := at_tok.start
	flags := at_rule_base_flags(at_tok, name)
	advance(p) // consume @font-feature-values

	families := parse_component_value_list(
		p,
		{.Semicolon, .R_Curly},
		stop_at_curly = true,
		decl_hints = nil,
	)
	prelude_span := component_values_span(families)

	if len(families) == 0 {
		_ = emit_error(
			p,
			css_syntax.DIAG_C_INVALID_AT_RULE,
			cur_span(p),
			"expected_font_feature_values_family",
			found = css_syntax.token_kind_name(p.cur_tok.kind),
		)
	}

	if !at(p, .L_Curly) {
		diag_idx := emit_error(
			p,
			css_syntax.DIAG_C_INVALID_AT_RULE,
			cur_span(p),
			"expected_font_feature_values_block",
			expected = "{",
			found = css_syntax.token_kind_name(p.cur_tok.kind),
		)
		return recover_bogus_at_rule(p, start, diag_idx)
	}

	flags += {.Has_Block}
	items, block_span := _parse_font_feature_values_block(p)

	return alloc_node(p, css_ast.Font_Feature_Values_Rule{
		span         = end_span(p, start),
		flags        = flags,
		prelude_span = prelude_span,
		block_span   = block_span,
		families     = families,
		items        = items,
	}, .Font_Feature_Values_Rule)
}

@(private = "file", require_results)
_parse_font_feature_values_block :: proc(p: ^Parser) -> ([]css_ast.Block_Item, sp.Span) {
	block_start := p.cur_tok.start
	advance(p) // consume '{'

	if !enter_depth(p) {
		_ = recover_until_block_end(p)
		_ = eat(p, .R_Curly)
		return nil, end_span(p, block_start)
	}
	defer leave_depth(p)

	items: Small_Buf(css_ast.Block_Item, 8) = ---
	small_buf_init(&items)

	for !at_eof(p) && !at(p, .R_Curly) && !p.fatal_error_set {
		loop_start := p.cur_tok.start
		if at(p, .Semicolon) {
			stmt := alloc_node(p, css_ast.Empty_Stmt{span = cur_span(p)}, .Empty_Stmt)
			advance(p)
			small_buf_push(p, &items, stmt)
			continue
		}

		if at(p, .At_Keyword) {
			sub_tok := p.cur_tok
			raw := token_raw(p, sub_tok)
			sub_raw := raw[1:] if len(raw) > 1 else ""
			sub_name := decode_ident_slice(p, sub_raw, .Escaped in sub_tok.flags)
			sub_kind := css_syntax.lookup_at_rule(sub_name)

			if _is_font_feature_block_kind(sub_kind) {
				fb := _parse_font_feature_block_rule(p, sub_tok, sub_name, sub_kind)
				small_buf_push(p, &items, fb)
			} else {
				_ = emit_error(
					p,
					css_syntax.DIAG_C_INVALID_AT_RULE,
					cur_span(p),
					"unexpected_at_rule_in_font_feature_values",
					found = sub_name,
				)
				small_buf_push(p, &items, parse_unknown_at_rule(p, sub_tok, sub_name))
			}
			continue
		}

		// Allow descriptors (e.g. `font-display`) or recover cleanly.
		decl, ok := parse_declaration(p, allow_curly_stop = false)
		if ok && decl != nil {
			small_buf_push(p, &items, decl)
		} else if !p.oom_hit && !p.fatal_error_set {
			if !check_recovery_budget(p) {
				break
			}
			diag_idx := emit_error(
				p,
				css_syntax.DIAG_C_INVALID_AT_RULE,
				cur_span(p),
				"unexpected_item_in_font_feature_values",
				found = css_syntax.token_kind_name(p.cur_tok.kind),
			)
			rec_span := recover_until_semicolon_or_block_end(p)
			bad_span := sp.from_bounds(loop_start, max(loop_start, rec_span.end))
			small_buf_push(p, &items, make_bogus_decl(p, bad_span, diag_idx))
		}

		if !at_eof(p) && !at(p, .R_Curly) && !p.fatal_error_set && p.cur_tok.start <= loop_start {
			advance(p)
		}
	}

	if !eat(p, .R_Curly) && !p.oom_hit && !p.fatal_error_set {
		_ = emit_error(
			p,
			css_syntax.DIAG_C_UNCLOSED_BLOCK,
			cur_span(p),
			"unclosed_font_feature_values_block",
			expected = "}",
			found = css_syntax.token_kind_name(p.cur_tok.kind),
		)
	}

	return small_buf_finish(p, &items), end_span(p, block_start)
}

@(private = "file", require_results)
_is_font_feature_block_kind :: #force_inline proc "contextless" (k: css_syntax.At_Rule_Kind) -> bool {
	#partial switch k {
	case .Stylistic,
	     .Historical_Forms,
	     .Styleset,
	     .Character_Variant,
	     .Swash,
	     .Ornaments,
	     .Annotation:
		return true
	}
	return false
}

@(private = "file", require_results)
_parse_font_feature_block_rule :: proc(
	p: ^Parser,
	at_tok: css_syntax.Token,
	name: string,
	feature_kind: css_syntax.At_Rule_Kind,
) -> css_ast.Block_Item {
	start := at_tok.start
	name_span := css_syntax.token_span(at_tok)
	flags := at_rule_base_flags(at_tok, name)
	advance(p) // consume @stylistic / @styleset / ...

	if !at(p, .L_Curly) {
		diag_idx := emit_error(
			p,
			css_syntax.DIAG_C_INVALID_AT_RULE,
			cur_span(p),
			"expected_font_feature_block",
			expected = "{",
			found = css_syntax.token_kind_name(p.cur_tok.kind),
		)
		return recover_bogus_at_rule(p, start, diag_idx)
	}

	flags += {.Has_Block}
	decls, block_span := parse_declaration_only_block(p)

	return alloc_node(p, css_ast.Font_Feature_Block_Rule{
		span         = end_span(p, start),
		feature_kind = feature_kind,
		flags        = flags,
		name_span    = name_span,
		block_span   = block_span,
		name         = name,
		declarations = decls,
	}, .Font_Feature_Block_Rule)
}

// Parse `@font-palette-values --name { <declarations> }`.
@(private, require_results)
parse_font_palette_values_rule :: proc(
	p: ^Parser,
	at_tok: css_syntax.Token,
	name: string,
) -> css_ast.Block_Item {
	start := at_tok.start
	flags := at_rule_base_flags(at_tok, name)
	advance(p) // consume @font-palette-values

	if !at(p, .Dashed_Ident) {
		diag_idx := emit_error(
			p,
			css_syntax.DIAG_C_INVALID_AT_RULE,
			cur_span(p),
			"expected_font_palette_dashed_ident",
			expected = "dashed-ident",
			found = css_syntax.token_kind_name(p.cur_tok.kind),
		)
		return recover_bogus_at_rule(p, start, diag_idx)
	}

	pal_name_span := cur_span(p)
	pal_name := decode_ident(p, p.cur_tok)
	advance(p)

	if !at(p, .L_Curly) {
		diag_idx := emit_error(
			p,
			css_syntax.DIAG_C_INVALID_AT_RULE,
			cur_span(p),
			"expected_font_palette_block",
			expected = "{",
			found = css_syntax.token_kind_name(p.cur_tok.kind),
		)
		return recover_bogus_at_rule(p, start, diag_idx)
	}

	flags += {.Has_Block}
	decls, block_span := parse_declaration_only_block(p)

	return alloc_node(p, css_ast.Font_Palette_Values_Rule{
		span         = end_span(p, start),
		flags        = flags,
		name_span    = pal_name_span,
		block_span   = block_span,
		name         = pal_name,
		declarations = decls,
	}, .Font_Palette_Values_Rule)
}

// Parse `@counter-style <name> { <declarations> }`.
@(private, require_results)
parse_counter_style_rule :: proc(
	p: ^Parser,
	at_tok: css_syntax.Token,
	name: string,
) -> css_ast.Block_Item {
	start := at_tok.start
	flags := at_rule_base_flags(at_tok, name)
	advance(p) // consume @counter-style

	if !css_syntax.kind_is_ident(p.cur_tok.kind) {
		diag_idx := emit_error(
			p,
			css_syntax.DIAG_C_INVALID_AT_RULE,
			cur_span(p),
			"expected_counter_style_name",
			expected = "ident",
			found = css_syntax.token_kind_name(p.cur_tok.kind),
		)
		return recover_bogus_at_rule(p, start, diag_idx)
	}

	cs_name_span := cur_span(p)
	cs_name := decode_ident(p, p.cur_tok)
	advance(p)

	if !at(p, .L_Curly) {
		diag_idx := emit_error(
			p,
			css_syntax.DIAG_C_INVALID_AT_RULE,
			cur_span(p),
			"expected_counter_style_block",
			expected = "{",
			found = css_syntax.token_kind_name(p.cur_tok.kind),
		)
		return recover_bogus_at_rule(p, start, diag_idx)
	}

	flags += {.Has_Block}
	decls, block_span := parse_declaration_only_block(p)

	return alloc_node(p, css_ast.Counter_Style_Rule{
		span         = end_span(p, start),
		flags        = flags,
		name_span    = cs_name_span,
		block_span   = block_span,
		name         = cs_name,
		declarations = decls,
	}, .Counter_Style_Rule)
}

// Parse `@color-profile [ device-cmyk | --name ] { <declarations> }`.
@(private, require_results)
parse_color_profile_rule :: proc(
	p: ^Parser,
	at_tok: css_syntax.Token,
	name: string,
) -> css_ast.Block_Item {
	start := at_tok.start
	flags := at_rule_base_flags(at_tok, name)
	advance(p) // consume @color-profile

	if !css_syntax.kind_is_ident(p.cur_tok.kind) {
		diag_idx := emit_error(
			p,
			css_syntax.DIAG_C_INVALID_AT_RULE,
			cur_span(p),
			"expected_color_profile_name",
			expected = "ident_or_dashed_ident",
			found = css_syntax.token_kind_name(p.cur_tok.kind),
		)
		return recover_bogus_at_rule(p, start, diag_idx)
	}

	cp_name_span := cur_span(p)
	cp_name := decode_ident(p, p.cur_tok)
	advance(p)

	if !at(p, .L_Curly) {
		diag_idx := emit_error(
			p,
			css_syntax.DIAG_C_INVALID_AT_RULE,
			cur_span(p),
			"expected_color_profile_block",
			expected = "{",
			found = css_syntax.token_kind_name(p.cur_tok.kind),
		)
		return recover_bogus_at_rule(p, start, diag_idx)
	}

	flags += {.Has_Block}
	decls, block_span := parse_declaration_only_block(p)

	return alloc_node(p, css_ast.Color_Profile_Rule{
		span         = end_span(p, start),
		flags        = flags,
		name_span    = cp_name_span,
		block_span   = block_span,
		name         = cp_name,
		declarations = decls,
	}, .Color_Profile_Rule)
}

// Parse `@page <page-selector-list>? { <declarations + 16 @page margin box rules> }`.
@(private, require_results)
parse_page_rule :: proc(
	p: ^Parser,
	at_tok: css_syntax.Token,
	name: string,
) -> css_ast.Block_Item {
	start := at_tok.start
	flags := at_rule_base_flags(at_tok, name)
	advance(p) // consume @page

	prelude := parse_component_value_list(
		p,
		{.Semicolon, .R_Curly},
		stop_at_curly = true,
		decl_hints = nil,
	)
	prelude_span := component_values_span(prelude)

	if !at(p, .L_Curly) {
		diag_idx := emit_error(
			p,
			css_syntax.DIAG_C_INVALID_AT_RULE,
			cur_span(p),
			"expected_page_block",
			expected = "{",
			found = css_syntax.token_kind_name(p.cur_tok.kind),
		)
		return recover_bogus_at_rule(p, start, diag_idx)
	}

	flags += {.Has_Block}
	items, block_span := _parse_page_block(p)

	return alloc_node(p, css_ast.Page_Rule{
		span         = end_span(p, start),
		flags        = flags,
		prelude_span = prelude_span,
		block_span   = block_span,
		prelude      = prelude,
		items        = items,
	}, .Page_Rule)
}

@(private = "file", require_results)
_parse_page_block :: proc(p: ^Parser) -> ([]css_ast.Block_Item, sp.Span) {
	block_start := p.cur_tok.start
	advance(p) // consume '{'

	if !enter_depth(p) {
		_ = recover_until_block_end(p)
		_ = eat(p, .R_Curly)
		return nil, end_span(p, block_start)
	}
	defer leave_depth(p)

	items: Small_Buf(css_ast.Block_Item, 8) = ---
	small_buf_init(&items)

	for !at_eof(p) && !at(p, .R_Curly) && !p.fatal_error_set {
		loop_start := p.cur_tok.start
		if at(p, .Semicolon) {
			stmt := alloc_node(p, css_ast.Empty_Stmt{span = cur_span(p)}, .Empty_Stmt)
			advance(p)
			small_buf_push(p, &items, stmt)
			continue
		}

		if at(p, .At_Keyword) {
			m_tok := p.cur_tok
			raw := token_raw(p, m_tok)
			m_raw := raw[1:] if len(raw) > 1 else ""
			m_name := decode_ident_slice(p, m_raw, .Escaped in m_tok.flags)
			m_kind := css_syntax.lookup_at_rule(m_name)

			if css_syntax.at_rule_is_page_margin(m_kind) {
				margin_rule := _parse_page_margin_rule(p, m_tok, m_name, m_kind)
				small_buf_push(p, &items, margin_rule)
			} else {
				at_item := parse_at_rule(p)
				if at_item != nil {
					small_buf_push(p, &items, at_item)
				}
			}
			continue
		}

		decl, ok := parse_declaration(p, allow_curly_stop = false)
		if ok && decl != nil {
			small_buf_push(p, &items, decl)
		} else if !p.oom_hit && !p.fatal_error_set {
			if !check_recovery_budget(p) {
				break
			}
			diag_idx := emit_error(
				p,
				css_syntax.DIAG_C_INVALID_DECLARATION,
				cur_span(p),
				"invalid_page_declaration",
				found = css_syntax.token_kind_name(p.cur_tok.kind),
			)
			rec_span := recover_until_semicolon_or_block_end(p)
			bad_span := sp.from_bounds(loop_start, max(loop_start, rec_span.end))
			small_buf_push(p, &items, make_bogus_decl(p, bad_span, diag_idx))
		}

		if !at_eof(p) && !at(p, .R_Curly) && !p.fatal_error_set && p.cur_tok.start <= loop_start {
			advance(p)
		}
	}

	if !eat(p, .R_Curly) && !p.oom_hit && !p.fatal_error_set {
		_ = emit_error(
			p,
			css_syntax.DIAG_C_UNCLOSED_BLOCK,
			cur_span(p),
			"unclosed_page_block",
			expected = "}",
			found = css_syntax.token_kind_name(p.cur_tok.kind),
		)
	}

	return small_buf_finish(p, &items), end_span(p, block_start)
}

@(private = "file", require_results)
_parse_page_margin_rule :: proc(
	p: ^Parser,
	at_tok: css_syntax.Token,
	name: string,
	margin_kind: css_syntax.At_Rule_Kind,
) -> css_ast.Block_Item {
	start := at_tok.start
	name_span := css_syntax.token_span(at_tok)
	flags := at_rule_base_flags(at_tok, name)
	advance(p) // consume @top-left / @bottom-center / ...

	if !at(p, .L_Curly) {
		diag_idx := emit_error(
			p,
			css_syntax.DIAG_C_INVALID_AT_RULE,
			cur_span(p),
			"expected_page_margin_block",
			expected = "{",
			found = css_syntax.token_kind_name(p.cur_tok.kind),
		)
		return recover_bogus_at_rule(p, start, diag_idx)
	}

	flags += {.Has_Block}
	items, block_span := _parse_page_margin_block(p)

	return alloc_node(p, css_ast.Page_Margin_Rule{
		span        = end_span(p, start),
		margin_kind = margin_kind,
		flags       = flags,
		name_span   = name_span,
		block_span  = block_span,
		name        = name,
		items       = items,
	}, .Page_Margin_Rule)
}

@(private = "file", require_results)
_parse_page_margin_block :: proc(p: ^Parser) -> ([]css_ast.Block_Item, sp.Span) {
	block_start := p.cur_tok.start
	advance(p) // consume '{'

	if !enter_depth(p) {
		_ = recover_until_block_end(p)
		_ = eat(p, .R_Curly)
		return nil, end_span(p, block_start)
	}
	defer leave_depth(p)

	items: Small_Buf(css_ast.Block_Item, 8) = ---
	small_buf_init(&items)

	for !at_eof(p) && !at(p, .R_Curly) && !p.fatal_error_set {
		loop_start := p.cur_tok.start
		if at(p, .Semicolon) {
			stmt := alloc_node(p, css_ast.Empty_Stmt{span = cur_span(p)}, .Empty_Stmt)
			advance(p)
			small_buf_push(p, &items, stmt)
			continue
		}

		if at(p, .At_Keyword) {
			at_item := parse_at_rule(p)
			if at_item != nil {
				small_buf_push(p, &items, at_item)
			}
			continue
		}

		decl, ok := parse_declaration(p, allow_curly_stop = false)
		if ok && decl != nil {
			small_buf_push(p, &items, decl)
		} else if !p.oom_hit && !p.fatal_error_set {
			if !check_recovery_budget(p) {
				break
			}
			diag_idx := emit_error(
				p,
				css_syntax.DIAG_C_INVALID_DECLARATION,
				cur_span(p),
				"invalid_page_margin_declaration",
				found = css_syntax.token_kind_name(p.cur_tok.kind),
			)
			rec_span := recover_until_semicolon_or_block_end(p)
			bad_span := sp.from_bounds(loop_start, max(loop_start, rec_span.end))
			small_buf_push(p, &items, make_bogus_decl(p, bad_span, diag_idx))
		}

		if !at_eof(p) && !at(p, .R_Curly) && !p.fatal_error_set && p.cur_tok.start <= loop_start {
			advance(p)
		}
	}

	if !eat(p, .R_Curly) && !p.oom_hit && !p.fatal_error_set {
		_ = emit_error(
			p,
			css_syntax.DIAG_C_UNCLOSED_BLOCK,
			cur_span(p),
			"unclosed_page_margin_block",
			expected = "}",
			found = css_syntax.token_kind_name(p.cur_tok.kind),
		)
	}

	return small_buf_finish(p, &items), end_span(p, block_start)
}

// Parse `@viewport` / `@-ms-viewport { <declarations> }`.
@(private, require_results)
parse_viewport_rule :: proc(
	p: ^Parser,
	at_tok: css_syntax.Token,
	name: string,
	at_kind: css_syntax.At_Rule_Kind,
) -> css_ast.Block_Item {
	start := at_tok.start
	flags := at_rule_base_flags(at_tok, name)
	advance(p) // consume @viewport / @-ms-viewport

	if !at(p, .L_Curly) {
		diag_idx := emit_error(
			p,
			css_syntax.DIAG_C_INVALID_AT_RULE,
			cur_span(p),
			"unexpected_viewport_prelude",
			expected = "{",
			found = css_syntax.token_kind_name(p.cur_tok.kind),
		)
		_ = parse_component_value_list(p, {.Semicolon, .R_Curly}, stop_at_curly = true)
		if !at(p, .L_Curly) {
			return recover_bogus_at_rule(p, start, diag_idx)
		}
	}

	flags += {.Has_Block}
	decls, block_span := parse_declaration_only_block(p)

	return alloc_node(p, css_ast.Viewport_Rule{
		span         = end_span(p, start),
		at_kind      = at_kind,
		flags        = flags,
		block_span   = block_span,
		declarations = decls,
	}, .Viewport_Rule)
}
