#+vet explicit-allocators
package css_parser

import sp "mimir:span"
import css_ast "mimir_css:ast"
import css_lexer "mimir_css:lexer"
import css_syntax "mimir_css:syntax"

// =============================================================================
// Modern, Statement & Keyframes At-Rules:
// `@function`, `@property`, `@position-try`, `@view-transition`,
// `@keyframes` (incl. vendor prefixes + 2026 `scroll 50%`),
// `@import`, `@namespace`, `@charset`, `@custom-media`
// =============================================================================

// Parse 2025/2026 CSS Custom Function:
// `@function --name( [ --param <css-type>? [: <default>]? ]#? ) [ returns <css-type> ]? { <items> }`.
@(private, require_results)
parse_function_rule :: proc(
	p: ^Parser,
	at_tok: css_syntax.Token,
	name: string,
) -> css_ast.Block_Item {
	start := at_tok.start
	flags := at_rule_base_flags(at_tok, name)
	advance(p) // consume @function

	if !at(p, .Function) || !css_lexer.token_is_dashed_function(p.cur_tok) {
		diag_idx := emit_error(
			p,
			css_syntax.DIAG_C_INVALID_FUNCTION_RULE,
			cur_span(p),
			"expected_dashed_function_name",
			expected = "--name(",
			found = css_syntax.token_kind_name(p.cur_tok.kind),
		)
		return recover_bogus_at_rule(p, start, diag_idx)
	}

	fn_name, fn_name_span := extract_function_name(p, p.cur_tok)
	advance(p) // consume `--name(`

	params: Small_Buf(css_ast.Function_Param, 4) = ---
	small_buf_init(&params)

	for !at_eof(p) && !at(p, .R_Paren) && !at(p, .L_Curly) && !at(p, .R_Curly) {
		loop_start := p.cur_tok.start
		if !at(p, .Dashed_Ident) {
			_ = emit_error(
				p,
				css_syntax.DIAG_C_INVALID_FUNCTION_RULE,
				cur_span(p),
				"expected_function_param_name",
				expected = "dashed-ident",
				found = css_syntax.token_kind_name(p.cur_tok.kind),
			)
			_ = parse_component_value_list(p, {.Comma, .R_Paren, .R_Curly}, stop_at_curly = true)
			if eat(p, .Comma) {
				continue
			}
			break
		}

		param_start := p.cur_tok.start
		param_name_span := cur_span(p)
		param_name := decode_ident(p, p.cur_tok)
		advance(p) // consume `--param`

		// Optional `<css-type>` before `:`, `,`, or `)` (e.g. `<length>`, `<length>#`, `type(<color> | auto)`).
		type_values: []css_ast.Component_Value
		if !at(p, .Colon) && !at(p, .Comma) && !at(p, .R_Paren) && !at(p, .L_Curly) && !at_eof(p) {
			type_values = parse_component_value_list(
				p,
				{.Colon, .Comma, .R_Paren, .Semicolon, .R_Curly},
				stop_at_curly = true,
			)
		}

		// Optional `: <default-value>`.
		default_value: []css_ast.Component_Value
		if eat(p, .Colon) {
			default_value = parse_component_value_list(
				p,
				{.Comma, .R_Paren, .Semicolon, .R_Curly},
				stop_at_curly = false,
			)
		}

		small_buf_push(p, &params, css_ast.Function_Param{
			span          = end_span(p, param_start),
			name_span     = param_name_span,
			name          = param_name,
			type_values   = type_values,
			default_value = default_value,
		})

		if eat(p, .Comma) {
			if at(p, .R_Paren) {
				_ = emit_error(
					p,
					css_syntax.DIAG_C_INVALID_FUNCTION_RULE,
					cur_span(p),
					"trailing_comma_in_function_params",
				)
				break
			}
			continue
		}

		if !at(p, .R_Paren) && !at_eof(p) && p.cur_tok.start <= loop_start {
			advance(p)
		}
		break
	}

	_ = expect(p, .R_Paren)

	// Optional `returns <css-type>`.
	return_type: []css_ast.Component_Value
	if at(p, .Ident) && css_syntax.ascii_ieq(decode_ident(p, p.cur_tok), "returns") {
		advance(p) // consume `returns`
		return_type = parse_component_value_list(
			p,
			{.Semicolon, .R_Curly},
			stop_at_curly = true,
		)
		if len(return_type) == 0 {
			_ = emit_error(
				p,
				css_syntax.DIAG_C_INVALID_FUNCTION_RULE,
				cur_span(p),
				"expected_function_return_type",
				found = css_syntax.token_kind_name(p.cur_tok.kind),
			)
		}
	} else if !at(p, .L_Curly) && !at(p, .Semicolon) && !at(p, .R_Curly) && !at_eof(p) {
		_ = emit_error(
			p,
			css_syntax.DIAG_C_INVALID_FUNCTION_RULE,
			cur_span(p),
			"unexpected_tokens_in_function_prelude",
			found = css_syntax.token_kind_name(p.cur_tok.kind),
		)
		_ = parse_component_value_list(p, {.Semicolon, .R_Curly}, stop_at_curly = true)
	}

	if !at(p, .L_Curly) {
		diag_idx := emit_error(
			p,
			css_syntax.DIAG_C_INVALID_FUNCTION_RULE,
			cur_span(p),
			"expected_function_block",
			expected = "{",
			found = css_syntax.token_kind_name(p.cur_tok.kind),
		)
		return recover_bogus_at_rule(p, start, diag_idx)
	}

	flags += {.Has_Block}
	saved_in_fn := p.in_function_rule
	p.in_function_rule = true
	items, block_span := parse_declaration_or_rule_block(p, in_style_rule = false)
	p.in_function_rule = saved_in_fn

	return alloc_node(p, css_ast.Function_Rule{
		span        = end_span(p, start),
		flags       = flags,
		name_span   = fn_name_span,
		block_span  = block_span,
		name        = fn_name,
		params      = small_buf_finish(p, &params),
		return_type = return_type,
		items       = items,
	}, .Function_Rule)
}

// Parse `@property --name { <declarations> }`.
@(private, require_results)
parse_property_rule :: proc(
	p: ^Parser,
	at_tok: css_syntax.Token,
	name: string,
) -> css_ast.Block_Item {
	start := at_tok.start
	flags := at_rule_base_flags(at_tok, name)
	advance(p) // consume @property

	if !at(p, .Dashed_Ident) {
		diag_idx := emit_error(
			p,
			css_syntax.DIAG_C_INVALID_AT_RULE,
			cur_span(p),
			"expected_property_dashed_ident",
			expected = "dashed-ident",
			found = css_syntax.token_kind_name(p.cur_tok.kind),
		)
		return recover_bogus_at_rule(p, start, diag_idx)
	}

	prop_name_span := cur_span(p)
	prop_name := decode_ident(p, p.cur_tok)
	advance(p)

	if !at(p, .L_Curly) {
		diag_idx := emit_error(
			p,
			css_syntax.DIAG_C_INVALID_AT_RULE,
			cur_span(p),
			"expected_property_block",
			expected = "{",
			found = css_syntax.token_kind_name(p.cur_tok.kind),
		)
		return recover_bogus_at_rule(p, start, diag_idx)
	}

	flags += {.Has_Block}
	decls, block_span := parse_declaration_only_block(p)

	return alloc_node(p, css_ast.Property_Rule{
		span         = end_span(p, start),
		flags        = flags,
		name_span    = prop_name_span,
		block_span   = block_span,
		name         = prop_name,
		declarations = decls,
	}, .Property_Rule)
}

// Parse `@position-try --name { <declarations> }`.
@(private, require_results)
parse_position_try_rule :: proc(
	p: ^Parser,
	at_tok: css_syntax.Token,
	name: string,
) -> css_ast.Block_Item {
	start := at_tok.start
	flags := at_rule_base_flags(at_tok, name)
	advance(p) // consume @position-try

	if !at(p, .Dashed_Ident) {
		diag_idx := emit_error(
			p,
			css_syntax.DIAG_C_INVALID_AT_RULE,
			cur_span(p),
			"expected_position_try_dashed_ident",
			expected = "dashed-ident",
			found = css_syntax.token_kind_name(p.cur_tok.kind),
		)
		return recover_bogus_at_rule(p, start, diag_idx)
	}

	try_name_span := cur_span(p)
	try_name := decode_ident(p, p.cur_tok)
	advance(p)

	if !at(p, .L_Curly) {
		diag_idx := emit_error(
			p,
			css_syntax.DIAG_C_INVALID_AT_RULE,
			cur_span(p),
			"expected_position_try_block",
			expected = "{",
			found = css_syntax.token_kind_name(p.cur_tok.kind),
		)
		return recover_bogus_at_rule(p, start, diag_idx)
	}

	flags += {.Has_Block}
	decls, block_span := parse_declaration_only_block(p)

	return alloc_node(p, css_ast.Position_Try_Rule{
		span         = end_span(p, start),
		flags        = flags,
		name_span    = try_name_span,
		block_span   = block_span,
		name         = try_name,
		declarations = decls,
	}, .Position_Try_Rule)
}

// Parse `@view-transition { <declarations> }`.
@(private, require_results)
parse_view_transition_rule :: proc(
	p: ^Parser,
	at_tok: css_syntax.Token,
	name: string,
) -> css_ast.Block_Item {
	start := at_tok.start
	flags := at_rule_base_flags(at_tok, name)
	advance(p) // consume @view-transition

	if !at(p, .L_Curly) {
		diag_idx := emit_error(
			p,
			css_syntax.DIAG_C_INVALID_AT_RULE,
			cur_span(p),
			"unexpected_view_transition_prelude",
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

	return alloc_node(p, css_ast.View_Transition_Rule{
		span         = end_span(p, start),
		flags        = flags,
		block_span   = block_span,
		declarations = decls,
	}, .View_Transition_Rule)
}

// Parse `@keyframes` (and `-webkit-`/`-moz-`/`-o-keyframes`) including Scroll-Driven
// Animations named timeline ranges (`entry`, `exit`, `cover`, `contain`, `entry-crossing`,
// `exit-crossing`, and 2026 `scroll 50%`).
@(private, require_results)
parse_keyframes_rule :: proc(
	p: ^Parser,
	at_tok: css_syntax.Token,
	name: string,
	at_kind: css_syntax.At_Rule_Kind,
) -> css_ast.Block_Item {
	start := at_tok.start
	flags := at_rule_base_flags(at_tok, name)
	advance(p) // consume @keyframes

	kf_name := ""
	kf_name_span := sp.SPAN_NONE

	// Optional CSS Modules `:local(...)` / `:global(...)` / `:local name` / `:global name`.
	if at(p, .Colon) {
		kf_name, kf_name_span = _parse_keyframes_css_modules_name(p)
	} else if css_syntax.kind_is_ident(p.cur_tok.kind) {
		kf_name_span = cur_span(p)
		kf_name = decode_ident(p, p.cur_tok)
		advance(p)
	} else if at(p, .Str) {
		kf_name_span = cur_span(p)
		kf_name = decode_string(p, p.cur_tok)
		advance(p)
	} else {
		diag_idx := emit_error(
			p,
			css_syntax.DIAG_C_INVALID_AT_RULE,
			cur_span(p),
			"expected_keyframes_name",
			expected = "ident_or_string",
			found = css_syntax.token_kind_name(p.cur_tok.kind),
		)
		return recover_bogus_at_rule(p, start, diag_idx)
	}

	if !at(p, .L_Curly) {
		diag_idx := emit_error(
			p,
			css_syntax.DIAG_C_INVALID_AT_RULE,
			cur_span(p),
			"expected_keyframes_block",
			expected = "{",
			found = css_syntax.token_kind_name(p.cur_tok.kind),
		)
		return recover_bogus_at_rule(p, start, diag_idx)
	}

	flags += {.Has_Block}
	blocks, block_span := _parse_keyframes_block(p)

	return alloc_node(p, css_ast.Keyframes_Rule{
		span       = end_span(p, start),
		at_kind    = at_kind,
		flags      = flags,
		name_span  = kf_name_span,
		block_span = block_span,
		name       = kf_name,
		blocks     = blocks,
	}, .Keyframes_Rule)
}

@(private = "file", require_results)
_parse_keyframes_css_modules_name :: proc(p: ^Parser) -> (string, sp.Span) {
	colon_start := p.cur_tok.start
	if !has_dialect(p, .Css_Modules) {
		_ = emit_error(
			p,
			css_syntax.DIAG_C_DIALECT_DISABLED,
			cur_span(p),
			"css_modules_keyframes_scope_disabled",
			hint = "enable_css_modules_dialect",
		)
	}
	advance(p) // consume ':'

	kf_name := ""
	if at(p, .Function) {
		advance(p) // consume `local(` / `global(`
		if css_syntax.kind_is_ident(p.cur_tok.kind) {
			kf_name = decode_ident(p, p.cur_tok)
			advance(p)
		} else if at(p, .Str) {
			kf_name = decode_string(p, p.cur_tok)
			advance(p)
		}
		_ = expect(p, .R_Paren)
	} else if at(p, .Ident) {
		advance(p) // consume `local` / `global`
		if css_syntax.kind_is_ident(p.cur_tok.kind) {
			kf_name = decode_ident(p, p.cur_tok)
			advance(p)
		} else if at(p, .Str) {
			kf_name = decode_string(p, p.cur_tok)
			advance(p)
		}
	}
	return kf_name, end_span(p, colon_start)
}

@(private = "file", require_results)
_parse_keyframes_block :: proc(p: ^Parser) -> ([]css_ast.Keyframe_Block, sp.Span) {
	block_start := p.cur_tok.start
	advance(p) // consume '{'

	if !enter_depth(p) {
		_ = recover_until_block_end(p)
		_ = eat(p, .R_Curly)
		return nil, end_span(p, block_start)
	}
	defer leave_depth(p)

	blocks: Small_Buf(css_ast.Keyframe_Block, 4) = ---
	small_buf_init(&blocks)

	for !at_eof(p) && !at(p, .R_Curly) && !p.fatal_error_set {
		loop_start := p.cur_tok.start
		if eat(p, .Semicolon) {
			continue
		}

		sels := _parse_keyframe_selector_list(p)
		if !at(p, .L_Curly) {
			if !check_recovery_budget(p) {
				break
			}
			_ = emit_error(
				p,
				css_syntax.DIAG_C_INVALID_AT_RULE,
				cur_span(p),
				"expected_keyframe_block",
				expected = "{",
				found = css_syntax.token_kind_name(p.cur_tok.kind),
			)
			_ = recover_rule(p, stop_at_r_curly = true)
			if !at_eof(p) && !at(p, .R_Curly) && p.cur_tok.start <= loop_start {
				advance(p)
			}
			continue
		}

		decls, inner_span := parse_declaration_only_block(p)
		small_buf_push(p, &blocks, css_ast.Keyframe_Block{
			span         = end_span(p, loop_start),
			id           = next_id(p),
			flags        = {.Has_Block},
			block_span   = inner_span,
			selectors    = sels,
			declarations = decls,
		})
		p.present_kinds += {.Keyframe_Block}

		if !at_eof(p) && !at(p, .R_Curly) && !p.fatal_error_set && p.cur_tok.start <= loop_start {
			advance(p)
		}
	}

	if !eat(p, .R_Curly) && !p.oom_hit && !p.fatal_error_set {
		_ = emit_error(
			p,
			css_syntax.DIAG_C_UNCLOSED_BLOCK,
			cur_span(p),
			"unclosed_keyframes_block",
			expected = "}",
			found = css_syntax.token_kind_name(p.cur_tok.kind),
		)
	}

	return small_buf_finish(p, &blocks), end_span(p, block_start)
}

@(private = "file", require_results)
_parse_keyframe_selector_list :: proc(p: ^Parser) -> []css_ast.Keyframe_Selector {
	sels: Small_Buf(css_ast.Keyframe_Selector, 4) = ---
	small_buf_init(&sels)

	for !at_eof(p) && !at(p, .L_Curly) && !at(p, .R_Curly) && !at(p, .Semicolon) {
		sel_start := p.cur_tok.start
		sel := _parse_single_keyframe_selector(p)
		small_buf_push(p, &sels, sel)

		if eat(p, .Comma) {
			if at(p, .L_Curly) || at(p, .R_Curly) || at_eof(p) {
				_ = emit_error(
					p,
					css_syntax.DIAG_C_INVALID_AT_RULE,
					cur_span(p),
					"trailing_comma_in_keyframe_selector",
				)
				break
			}
			continue
		}

		if !at(p, .L_Curly) && !at(p, .R_Curly) && !at_eof(p) {
			_ = emit_error(
				p,
				css_syntax.DIAG_C_INVALID_AT_RULE,
				cur_span(p),
				"unexpected_token_in_keyframe_selector",
				found = css_syntax.token_kind_name(p.cur_tok.kind),
			)
			_ = parse_component_value_list(p, {.Comma, .R_Curly, .Semicolon}, stop_at_curly = true)
			if eat(p, .Comma) {
				continue
			}
		}

		if !at_eof(p) && !at(p, .L_Curly) && !at(p, .R_Curly) && p.cur_tok.start <= sel_start {
			advance(p)
		}
		break
	}

	return small_buf_finish(p, &sels)
}

@(private = "file", require_results)
_parse_single_keyframe_selector :: proc(p: ^Parser) -> css_ast.Keyframe_Selector {
	tok := p.cur_tok
	start := tok.start

	if tok.kind == .Percentage {
		num_slice := css_lexer.numeric_value_slice(string(p.lex.bytes), tok, p.base_offset)
		val, _ := css_lexer.parse_css_number(num_slice)
		advance(p)
		return css_ast.Keyframe_Selector{
			span       = css_syntax.token_span(tok),
			kind       = .Percentage,
			percentage = val,
		}
	}

	if tok.kind == .Ident {
		kw := decode_ident(p, tok)
		if css_syntax.ascii_ieq(kw, "from") {
			advance(p)
			return css_ast.Keyframe_Selector{
				span       = css_syntax.token_span(tok),
				kind       = .From,
				percentage = 0,
			}
		}
		if css_syntax.ascii_ieq(kw, "to") {
			advance(p)
			return css_ast.Keyframe_Selector{
				span       = css_syntax.token_span(tok),
				kind       = .To,
				percentage = 100,
			}
		}

		if range_name, is_range := _lookup_keyframe_range_name(kw); is_range {
			advance(p) // consume timeline range keyword
			pct_val := 0.0
			if at(p, .Percentage) {
				pct_tok := p.cur_tok
				num_slice := css_lexer.numeric_value_slice(string(p.lex.bytes), pct_tok, p.base_offset)
				pct_val, _ = css_lexer.parse_css_number(num_slice)
				advance(p)
			} else {
				_ = emit_error(
					p,
					css_syntax.DIAG_C_INVALID_AT_RULE,
					cur_span(p),
					"expected_percentage_after_timeline_range",
					expected = "percentage",
					found = css_syntax.token_kind_name(p.cur_tok.kind),
				)
			}
			return css_ast.Keyframe_Selector{
				span       = end_span(p, start),
				kind       = .Named_Range,
				range_name = range_name,
				percentage = pct_val,
			}
		}
	}

	_ = emit_error(
		p,
		css_syntax.DIAG_C_INVALID_AT_RULE,
		cur_span(p),
		"invalid_keyframe_selector",
		found = css_syntax.token_kind_name(tok.kind),
	)
	advance(p)
	return css_ast.Keyframe_Selector{
		span = end_span(p, start),
		kind = .Bogus,
	}
}

@(private = "file", require_results)
_lookup_keyframe_range_name :: proc "contextless" (name: string) -> (css_ast.Keyframe_Range_Name, bool) {
	if css_syntax.ascii_ieq(name, "entry") {
		return .Entry, true
	}
	if css_syntax.ascii_ieq(name, "exit") {
		return .Exit, true
	}
	if css_syntax.ascii_ieq(name, "cover") {
		return .Cover, true
	}
	if css_syntax.ascii_ieq(name, "contain") {
		return .Contain, true
	}
	if css_syntax.ascii_ieq(name, "entry-crossing") {
		return .Entry_Crossing, true
	}
	if css_syntax.ascii_ieq(name, "exit-crossing") {
		return .Exit_Crossing, true
	}
	if css_syntax.ascii_ieq(name, "scroll") {
		return .Scroll, true
	}
	return .None, false
}

// =============================================================================
// `@import`, `@namespace`, `@charset`, `@custom-media`
// =============================================================================

// Parse `@import [ <string> | <url> ] [ layer | layer(<name>) ]? [ supports(...) ]? <media-query>? ;`.
@(private, require_results)
parse_import_rule :: proc(
	p: ^Parser,
	at_tok: css_syntax.Token,
	name: string,
) -> css_ast.Block_Item {
	start := at_tok.start
	flags := at_rule_base_flags(at_tok, name)
	advance(p) // consume @import

	url_str, url_span, url_ok := parse_url_or_string(p)
	if !url_ok {
		diag_idx := emit_error(
			p,
			css_syntax.DIAG_C_INVALID_AT_RULE,
			cur_span(p),
			"expected_import_url",
			expected = "string_or_url",
			found = css_syntax.token_kind_name(p.cur_tok.kind),
		)
		return recover_bogus_at_rule(p, start, diag_idx)
	}

	has_layer := false
	layer_span := sp.SPAN_NONE
	layer_name := ""

	// Optional `layer` or `layer(a.b.c)`.
	if at(p, .Ident) && css_syntax.ascii_ieq(decode_ident(p, p.cur_tok), "layer") {
		has_layer = true
		flags += {.Anonymous_Layer}
		layer_span = cur_span(p)
		advance(p)
		if !p.speculative {
			p.sheet_flags += {.Has_Layers}
		}
	} else if at(p, .Function) {
		fn_name, _ := extract_function_name(p, p.cur_tok)
		if css_syntax.ascii_ieq(fn_name, "layer") {
			has_layer = true
			l_start := p.cur_tok.start
			advance(p) // consume `layer(`
			ln, ln_ok := parse_layer_name(p)
			if ln_ok {
				if len(ln.parts) == 1 {
					layer_name = ln.parts[0]
				} else if len(ln.parts) > 1 {
					total_len := len(ln.parts) - 1
					for part in ln.parts {
						total_len += len(part)
					}
					buf := alloc_slice(p, u8, total_len)
					if len(buf) == total_len {
						off := 0
						for part, idx in ln.parts {
							if idx > 0 {
								buf[off] = '.'
								off += 1
							}
							copy(buf[off:], part)
							off += len(part)
						}
						layer_name = string(buf)
					}
				}
			} else {
				_ = emit_error(
					p,
					css_syntax.DIAG_C_INVALID_AT_RULE,
					cur_span(p),
					"expected_import_layer_name",
					expected = "ident",
					found = css_syntax.token_kind_name(p.cur_tok.kind),
				)
			}
			if !at(p, .R_Paren) && !at_eof(p) {
				_ = parse_component_value_list(p, {.R_Paren, .Semicolon, .R_Curly}, stop_at_curly = true)
			}
			_ = expect(p, .R_Paren)
			layer_span = end_span(p, l_start)
			if !p.speculative {
				p.sheet_flags += {.Has_Layers}
			}
		}
	}

	// Optional `supports( <supports-condition> | <declaration> )`.
	supports_cond: css_ast.Supports_Condition
	supports_vals: []css_ast.Component_Value
	if at(p, .Function) {
		fn_name, _ := extract_function_name(p, p.cur_tok)
		if css_syntax.ascii_ieq(fn_name, "supports") {
			flags += {.Has_Supports}
			advance(p) // consume `supports(`
			supports_cond, supports_vals = parse_import_supports_inner(p)
			_ = expect(p, .R_Paren)
		}
	}

	// Optional `<media-query-list>`.
	media_vals: []css_ast.Component_Value
	if !at(p, .Semicolon) && !at(p, .R_Curly) && !at(p, .L_Curly) && !at_eof(p) {
		media_vals = parse_component_value_list(
			p,
			{.Semicolon, .R_Curly},
			stop_at_curly = true,
			decl_hints = nil,
		)
		if len(media_vals) > 0 {
			flags += {.Has_Media}
		}
	}

	if eat(p, .Semicolon) {
		flags += {.Has_Semicolon}
	} else if !at(p, .R_Curly) && !at_eof(p) {
		_ = emit_error(
			p,
			css_syntax.DIAG_C_EXPECTED_TOKEN,
			cur_span(p),
			"expected_import_semicolon",
			expected = ";",
			found = css_syntax.token_kind_name(p.cur_tok.kind),
		)
		_ = recover_rule(p, stop_at_r_curly = p.depth > 0)
	}

	return alloc_node(p, css_ast.Import_Rule{
		span               = end_span(p, start),
		flags              = flags,
		has_layer          = has_layer,
		url_span           = url_span,
		layer_span         = layer_span,
		url                = url_str,
		layer_name         = layer_name,
		supports_condition = supports_cond,
		supports_values    = supports_vals,
		media_values       = media_vals,
	}, .Import_Rule)
}

// Parse `@namespace <prefix>? [ <string> | <url> ] ;`.
@(private, require_results)
parse_namespace_rule :: proc(
	p: ^Parser,
	at_tok: css_syntax.Token,
	name: string,
) -> css_ast.Block_Item {
	start := at_tok.start
	flags := at_rule_base_flags(at_tok, name)
	advance(p) // consume @namespace

	prefix := ""
	prefix_span := sp.SPAN_NONE
	if css_syntax.kind_is_ident(p.cur_tok.kind) {
		prefix_span = cur_span(p)
		prefix = decode_ident(p, p.cur_tok)
		advance(p)
	}

	uri, uri_span, ok := parse_url_or_string(p)
	if !ok {
		diag_idx := emit_error(
			p,
			css_syntax.DIAG_C_INVALID_AT_RULE,
			cur_span(p),
			"expected_namespace_uri",
			expected = "string_or_url",
			found = css_syntax.token_kind_name(p.cur_tok.kind),
		)
		return recover_bogus_at_rule(p, start, diag_idx)
	}

	if eat(p, .Semicolon) {
		flags += {.Has_Semicolon}
	} else if !at(p, .R_Curly) && !at_eof(p) {
		_ = emit_error(
			p,
			css_syntax.DIAG_C_EXPECTED_TOKEN,
			cur_span(p),
			"expected_namespace_semicolon",
			expected = ";",
			found = css_syntax.token_kind_name(p.cur_tok.kind),
		)
		_ = recover_rule(p, stop_at_r_curly = p.depth > 0)
	}

	return alloc_node(p, css_ast.Namespace_Rule{
		span        = end_span(p, start),
		flags       = flags,
		prefix_span = prefix_span,
		uri_span    = uri_span,
		prefix      = prefix,
		uri         = uri,
	}, .Namespace_Rule)
}

// Parse `@charset "<encoding>";`.
@(private, require_results)
parse_charset_rule :: proc(
	p: ^Parser,
	at_tok: css_syntax.Token,
	name: string,
) -> css_ast.Block_Item {
	start := at_tok.start
	flags := at_rule_base_flags(at_tok, name)
	advance(p) // consume @charset

	if !p.speculative {
		p.sheet_flags += {.Has_Charset}
	}

	if !at(p, .Str) {
		diag_idx := emit_error(
			p,
			css_syntax.DIAG_C_INVALID_AT_RULE,
			cur_span(p),
			"expected_charset_string",
			expected = "string",
			found = css_syntax.token_kind_name(p.cur_tok.kind),
		)
		return recover_bogus_at_rule(p, start, diag_idx)
	}

	enc_span := cur_span(p)
	encoding := decode_string(p, p.cur_tok)
	advance(p)

	if eat(p, .Semicolon) {
		flags += {.Has_Semicolon}
	} else if !at(p, .R_Curly) && !at_eof(p) {
		_ = emit_error(
			p,
			css_syntax.DIAG_C_EXPECTED_TOKEN,
			cur_span(p),
			"expected_charset_semicolon",
			expected = ";",
			found = css_syntax.token_kind_name(p.cur_tok.kind),
		)
		_ = recover_rule(p, stop_at_r_curly = p.depth > 0)
	}

	return alloc_node(p, css_ast.Charset_Rule{
		span          = end_span(p, start),
		flags         = flags,
		encoding_span = enc_span,
		encoding      = encoding,
	}, .Charset_Rule)
}

// Parse `@custom-media --name [ true | false | <media-query-list> ];`.
@(private, require_results)
parse_custom_media_rule :: proc(
	p: ^Parser,
	at_tok: css_syntax.Token,
	name: string,
) -> css_ast.Block_Item {
	start := at_tok.start
	flags := at_rule_base_flags(at_tok, name)
	advance(p) // consume @custom-media

	if !at(p, .Dashed_Ident) {
		diag_idx := emit_error(
			p,
			css_syntax.DIAG_C_INVALID_AT_RULE,
			cur_span(p),
			"expected_custom_media_name",
			expected = "dashed-ident",
			found = css_syntax.token_kind_name(p.cur_tok.kind),
		)
		return recover_bogus_at_rule(p, start, diag_idx)
	}

	cm_name_span := cur_span(p)
	cm_name := decode_ident(p, p.cur_tok)
	advance(p)

	is_bool := false
	bool_val := false
	query: []css_ast.Component_Value

	if at(p, .Ident) {
		kw := decode_ident(p, p.cur_tok)
		next := peek(p)
		is_term := next.kind == .Semicolon || next.kind == .R_Curly || next.kind == .Eof || next.kind == .Host_Stop
		if is_term && css_syntax.ascii_ieq(kw, "true") {
			is_bool = true
			bool_val = true
			advance(p)
		} else if is_term && css_syntax.ascii_ieq(kw, "false") {
			is_bool = true
			bool_val = false
			advance(p)
		}
	}

	if !is_bool {
		query = parse_component_value_list(
			p,
			{.Semicolon, .R_Curly},
			stop_at_curly = true,
			decl_hints = nil,
		)
		if len(query) == 0 {
			_ = emit_error(
				p,
				css_syntax.DIAG_C_INVALID_AT_RULE,
				cur_span(p),
				"expected_custom_media_value",
				found = css_syntax.token_kind_name(p.cur_tok.kind),
			)
		}
	}

	if eat(p, .Semicolon) {
		flags += {.Has_Semicolon}
	} else if !at(p, .R_Curly) && !at_eof(p) {
		_ = emit_error(
			p,
			css_syntax.DIAG_C_EXPECTED_TOKEN,
			cur_span(p),
			"expected_custom_media_semicolon",
			expected = ";",
			found = css_syntax.token_kind_name(p.cur_tok.kind),
		)
		_ = recover_rule(p, stop_at_r_curly = p.depth > 0)
	}

	return alloc_node(p, css_ast.Custom_Media_Rule{
		span          = end_span(p, start),
		flags         = flags,
		is_bool_value = is_bool,
		bool_value    = bool_val,
		name_span     = cm_name_span,
		name          = cm_name,
		query         = query,
	}, .Custom_Media_Rule)
}
