#+vet explicit-allocators
package css_parser

import sp "mimir:span"
import css_ast "mimir_css:ast"
import css_syntax "mimir_css:syntax"

// Central extensible dispatch for all CSS `@`-rules (CSS3, 2023-2026 modern specs, CSS Modules, Tailwind v4).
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
	// Conditional / grouping at-rules (at_rule_conditional.odin)
	case .Media:
		return parse_media_rule(p, tok, name)
	case .Supports:
		return parse_supports_rule(p, tok, name)
	case .Container:
		return parse_container_rule(p, tok, name)
	case .Scope:
		return parse_scope_rule(p, tok, name)
	case .Starting_Style:
		return parse_starting_style_rule(p, tok, name)
	case .Layer:
		return parse_layer_rule(p, tok, name)
	case .Document, .Moz_Document:
		return parse_document_rule(p, tok, name, at_kind)

	// Modern, statement & keyframes at-rules (at_rule_modern.odin)
	case .Function:
		return parse_function_rule(p, tok, name)
	case .Property:
		return parse_property_rule(p, tok, name)
	case .Position_Try:
		return parse_position_try_rule(p, tok, name)
	case .View_Transition:
		return parse_view_transition_rule(p, tok, name)
	case .Keyframes, .Webkit_Keyframes, .Moz_Keyframes, .Ms_Keyframes, .O_Keyframes:
		return parse_keyframes_rule(p, tok, name, at_kind)
	case .Import:
		return parse_import_rule(p, tok, name)
	case .Namespace:
		return parse_namespace_rule(p, tok, name)
	case .Charset:
		return parse_charset_rule(p, tok, name)
	case .Custom_Media:
		return parse_custom_media_rule(p, tok, name)

	// Font, counter, color-profile, page & viewport at-rules (at_rule_font_page.odin)
	case .Font_Face:
		return parse_font_face_rule(p, tok, name)
	case .Font_Feature_Values:
		return parse_font_feature_values_rule(p, tok, name)
	case .Font_Palette_Values:
		return parse_font_palette_values_rule(p, tok, name)
	case .Counter_Style:
		return parse_counter_style_rule(p, tok, name)
	case .Color_Profile:
		return parse_color_profile_rule(p, tok, name)
	case .Page:
		return parse_page_rule(p, tok, name)
	case .Viewport, .Ms_Viewport:
		return parse_viewport_rule(p, tok, name, at_kind)

	// Dialect & legacy at-rules (at_rule_dialect.odin)
	case .Value:
		return parse_css_module_value_rule(p, tok, name)
	case .Theme,
	     .Utility,
	     .Variant,
	     .Custom_Variant,
	     .Apply,
	     .Source,
	     .Reference,
	     .Config,
	     .Plugin,
	     .Slot:
		return parse_tailwind_at_rule(p, tok, name, at_kind)
	case .Nest:
		return parse_nest_rule(p, tok, name)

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
	flags := at_rule_base_flags(at_tok, name)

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
		items, block_span = parse_declaration_or_rule_block(p, in_style_rule = p.depth > 0)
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

// --- Shared at-rule helpers ---

@(private, require_results)
at_rule_base_flags :: #force_inline proc "contextless" (
	at_tok: css_syntax.Token,
	name: string,
) -> css_ast.At_Rule_Flags {
	flags: css_ast.At_Rule_Flags
	if .Escaped in at_tok.flags {
		flags += {.Name_Escaped}
	}
	if len(name) > 0 && name[0] == '-' {
		flags += {.Vendor_Prefixed}
	}
	return flags
}

@(private, require_results)
component_values_span :: #force_inline proc "contextless" (values: []css_ast.Component_Value) -> sp.Span {
	if len(values) == 0 {
		return sp.SPAN_NONE
	}
	return sp.from_bounds(values[0].span.start, values[len(values) - 1].span.end)
}

@(private, require_results)
extract_function_name :: proc(
	p: ^Parser,
	tok: css_syntax.Token,
) -> (
	name: string,
	name_span: sp.Span,
) {
	raw_full := token_raw(p, tok)
	raw_name := raw_full[:len(raw_full) - 1] if len(raw_full) > 0 && raw_full[len(raw_full) - 1] == '(' else raw_full
	name_end := tok.end - 1 if tok.end > tok.start else tok.start
	name_span = sp.from_bounds(tok.start, name_end)
	name = decode_ident_slice(p, raw_name, .Escaped in tok.flags)
	return
}

// Recover a malformed at-rule into a Bogus_At_Rule spanning from start through its block or semicolon.
@(private, require_results)
recover_bogus_at_rule :: proc(p: ^Parser, start: u32, diag_idx: u32) -> ^css_ast.Bogus_At_Rule {
	_ = recover_rule(p, stop_at_r_curly = p.depth > 0)
	return make_bogus_at_rule(p, end_span(p, start), diag_idx)
}

// Parse a dotted CSS cascade `<layer-name>` (`ident (. ident)*` without intervening whitespace around dots).
@(private, require_results)
parse_layer_name :: proc(p: ^Parser) -> (css_ast.Layer_Name, bool) {
	if !css_syntax.kind_is_ident(p.cur_tok.kind) {
		return {}, false
	}

	start := p.cur_tok.start
	parts: Small_Buf(string, 4) = ---
	small_buf_init(&parts)

	small_buf_push(p, &parts, decode_ident(p, p.cur_tok))
	advance(p)

	for at(p, .Dot) && !(.Preceding_Whitespace in p.cur_tok.flags) {
		next := peek(p)
		if !css_syntax.kind_is_ident(next.kind) || (.Preceding_Whitespace in next.flags) {
			break
		}
		advance(p) // consume '.'
		small_buf_push(p, &parts, decode_ident(p, p.cur_tok))
		advance(p) // consume ident
	}

	return css_ast.Layer_Name{
		span  = end_span(p, start),
		parts = small_buf_finish(p, &parts),
	}, true
}

// Parse a CSS `<string>` or `<url>` (`url(...)` unquoted token OR `url("...")` function form).
@(private, require_results)
parse_url_or_string :: proc(p: ^Parser) -> (uri: string, uri_span: sp.Span, ok: bool) {
	if at(p, .Str) {
		tok := p.cur_tok
		uri = decode_string(p, tok)
		uri_span = css_syntax.token_span(tok)
		advance(p)
		return uri, uri_span, true
	}

	if at(p, .Url) {
		tok := p.cur_tok
		uri = decode_url(p, tok)
		uri_span = css_syntax.token_span(tok)
		advance(p)
		return uri, uri_span, true
	}

	if at(p, .Function) {
		fn_name, _ := extract_function_name(p, p.cur_tok)
		if css_syntax.ascii_ieq(fn_name, "url") {
			fn_start := p.cur_tok.start
			advance(p) // consume `url(`
			if at(p, .Str) {
				uri = decode_string(p, p.cur_tok)
				advance(p)
			} else if at(p, .Ident) {
				uri = decode_ident(p, p.cur_tok)
				advance(p)
			}
			// Consume any optional URL modifiers inside `url("..." ...)` up to `)`.
			if !at(p, .R_Paren) && !at_eof(p) {
				_ = parse_component_value_list(p, {.R_Paren, .Semicolon, .R_Curly}, stop_at_curly = true)
			}
			_ = expect(p, .R_Paren)
			return uri, end_span(p, fn_start), true
		}
	}

	return "", sp.SPAN_NONE, false
}

// Parse a single CSS declaration inside parentheses `prop: val [!important]` stopping before `)`.
// Shared by `@supports (display: grid)`, `@import supports(display: grid)`, and `@container style(--a: 1)`.
@(private, require_results)
parse_paren_declaration :: proc(p: ^Parser) -> (^css_ast.Declaration, bool) {
	if !css_syntax.kind_is_ident(p.cur_tok.kind) {
		return nil, false
	}

	start := p.cur_tok.start
	name_tok := p.cur_tok
	is_custom := name_tok.kind == .Dashed_Ident
	name_span := css_syntax.token_span(name_tok)
	name := decode_ident(p, name_tok)

	flags: css_ast.Decl_Flags
	if is_custom {
		flags += {.Is_Custom_Property}
		if !p.speculative {
			p.sheet_flags += {.Has_Custom_Props}
		}
	}
	if .Escaped in name_tok.flags {
		flags += {.Name_Escaped}
	}

	advance(p) // consume property name

	if !eat(p, .Colon) {
		return nil, false
	}

	values := parse_component_value_list(
		p,
		{.R_Paren, .Semicolon, .R_Curly},
		stop_at_curly = !is_custom,
		decl_hints = &flags,
	)

	// Strip trailing `!important` while preserving its exact span.
	important_span := sp.SPAN_NONE
	if len(values) >= 2 {
		v_imp := values[len(values) - 1]
		v_bang := values[len(values) - 2]
		if v_bang.kind == .Delim && v_bang.delim == '!' && v_imp.kind == .Ident {
			if css_syntax.ascii_ieq(component_value_ident_text(p, v_imp), "important") {
				flags += {.Is_Important}
				important_span = sp.merge(v_bang.span, v_imp.span)
				if len(values) == 2 {
					values = nil
				} else {
					values = values[:len(values) - 2]
				}
			}
		}
	}

	decl := alloc_node(p, css_ast.Declaration{
		span           = end_span(p, start),
		flags          = flags,
		name_span      = name_span,
		important_span = important_span,
		name           = name,
		values         = values,
	}, .Declaration)

	return decl, true
}
