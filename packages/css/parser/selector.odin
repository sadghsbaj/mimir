#+vet explicit-allocators
package css_parser

import "core:strconv"
import sp "mimir:span"
import css_ast "mimir_css:ast"
import css_lexer "mimir_css:lexer"
import css_syntax "mimir_css:syntax"

// Parse a comma-separated CSS selector list (Selectors L4/L5 + CSS Nesting + 2023-2026 + dialects).
@(private, require_results)
parse_selector_list :: proc(
	p: ^Parser,
	allow_relative := false,
	forgiving := false,
	stop_at_r_paren := false,
) -> []css_ast.Complex_Selector {
	sels: Small_Buf(css_ast.Complex_Selector, 4) = ---
	small_buf_init(&sels)

	for !at_eof(p) {
		if _is_selector_list_stop(p, stop_at_r_paren) {
			break
		}

		item_start := p.cur_tok.start
		sel, ok := parse_complex_selector(p, allow_relative = allow_relative, stop_at_r_paren = stop_at_r_paren)
		if ok {
			small_buf_push(p, &sels, sel)
		} else {
			if forgiving {
				_ = _skip_to_selector_comma_or_stop(p, stop_at_r_paren)
			} else {
				diag_idx := emit_error(
					p,
					css_syntax.DIAG_C_INVALID_SELECTOR,
					cur_span(p),
					"invalid_selector",
					found = css_syntax.token_kind_name(p.cur_tok.kind),
				)
				bad_span := _skip_to_selector_comma_or_stop(p, stop_at_r_paren)
				if !sp.is_empty(bad_span) {
					bogus_sub := make_bogus_sub_selector(p, bad_span, diag_idx)
					sub_slice := alloc_slice_clone(p, []css_ast.Sub_Selector{bogus_sub})
					comp := css_ast.Compound_Selector{
						span          = bad_span,
						id            = next_id(p),
						flags         = {.Has_Bogus},
						sub_selectors = sub_slice,
					}
					p.present_kinds += {.Compound_Selector}
					comp_slice := alloc_slice_clone(p, []css_ast.Compound_Selector{comp})
					bad_complex := css_ast.Complex_Selector{
						span      = bad_span,
						id        = next_id(p),
						flags     = {.Has_Bogus},
						compounds = comp_slice,
					}
					p.present_kinds += {.Complex_Selector}
					small_buf_push(p, &sels, bad_complex)
				}
			}
		}

		if eat(p, .Comma) {
			// Allow empty/trailing comma gracefully in forgiving lists; emit diagnostic otherwise.
			if _is_selector_list_stop(p, stop_at_r_paren) || at_eof(p) {
				if !forgiving {
					_ = emit_error(
						p,
						css_syntax.DIAG_C_INVALID_SELECTOR,
						cur_span(p),
						"trailing_comma_in_selector",
					)
				}
				break
			}
			continue
		}

		// Stopped before expected delimiter; if unexpected tokens remain before list terminator, handle cleanly.
		if !_is_selector_list_stop(p, stop_at_r_paren) && !at_eof(p) {
			if forgiving {
				_ = _skip_to_selector_comma_or_stop(p, stop_at_r_paren)
				if eat(p, .Comma) {
					continue
				}
			} else {
				_ = emit_error(
					p,
					css_syntax.DIAG_C_INVALID_SELECTOR,
					cur_span(p),
					"unexpected_token_in_selector",
					found = css_syntax.token_kind_name(p.cur_tok.kind),
				)
				_ = _skip_to_selector_comma_or_stop(p, stop_at_r_paren)
				if eat(p, .Comma) {
					continue
				}
			}
		}

		if !at_eof(p) && !_is_selector_list_stop(p, stop_at_r_paren) && p.cur_tok.start <= item_start {
			advance(p)
		}
		break
	}

	return small_buf_finish(p, &sels)
}

// Parse a single flat Complex_Selector (optional leading combinator when allow_relative is true).
@(private, require_results)
parse_complex_selector :: proc(
	p: ^Parser,
	allow_relative := false,
	stop_at_r_paren := false,
) -> (
	css_ast.Complex_Selector,
	bool,
) {
	if !enter_depth(p) {
		return {}, false
	}
	defer leave_depth(p)

	start := p.cur_tok.start
	complex_flags: css_ast.Selector_Flags
	first_comb := css_ast.Combinator.None

	if allow_relative {
		if comb, ok := _eat_explicit_combinator(p); ok {
			first_comb = comb
			complex_flags += {.Is_Relative}
		}
	}

	first_comp, first_ok := _parse_compound_selector(p, first_comb)
	if !first_ok {
		return {}, false
	}

	compounds: Small_Buf(css_ast.Compound_Selector, 4) = ---
	small_buf_init(&compounds)
	small_buf_push(p, &compounds, first_comp)
	if .Has_Nesting in first_comp.flags {
		complex_flags += {.Has_Nesting}
	}
	if .Has_Bogus in first_comp.flags {
		complex_flags += {.Has_Bogus}
	}

	for !at_eof(p) && !_is_selector_list_stop(p, stop_at_r_paren) && !at(p, .Comma) {
		comb := css_ast.Combinator.None
		if exp_comb, has_exp := _eat_explicit_combinator(p); has_exp {
			comb = exp_comb
		} else if (.Preceding_Whitespace in p.cur_tok.flags) && _can_start_compound_selector(p) {
			comb = .Descendant
		} else {
			break
		}

		comp, comp_ok := _parse_compound_selector(p, comb)
		if !comp_ok {
			if comb != .Descendant {
				_ = emit_error(
					p,
					css_syntax.DIAG_C_INVALID_SELECTOR,
					cur_span(p),
					"expected_compound_selector_after_combinator",
					found = css_syntax.token_kind_name(p.cur_tok.kind),
				)
				complex_flags += {.Has_Bogus}
			}
			break
		}
		if .Has_Nesting in comp.flags {
			complex_flags += {.Has_Nesting}
		}
		if .Has_Bogus in comp.flags {
			complex_flags += {.Has_Bogus}
		}
		small_buf_push(p, &compounds, comp)
	}

	comp_slice := small_buf_finish(p, &compounds)
	sel := css_ast.Complex_Selector{
		span      = end_span(p, start),
		id        = next_id(p),
		flags     = complex_flags,
		compounds = comp_slice,
	}
	p.present_kinds += {.Complex_Selector}
	return sel, true
}

// --- Internal selector parsing helpers ---

@(private = "file", require_results)
_is_selector_list_stop :: #force_inline proc "contextless" (p: ^Parser, stop_at_r_paren: bool) -> bool {
	k := p.cur_tok.kind
	if k == .L_Curly || k == .R_Curly || k == .Semicolon || k == .Eof || k == .Host_Stop {
		return true
	}
	return stop_at_r_paren && k == .R_Paren
}

@(private = "file", require_results)
_skip_to_selector_comma_or_stop :: proc(p: ^Parser, stop_at_r_paren: bool) -> sp.Span {
	start := p.cur_tok.start
	paren_depth := 0
	brack_depth := 0
	for !at_eof(p) {
		k := p.cur_tok.kind
		if paren_depth == 0 && brack_depth == 0 {
			if k == .Comma || _is_selector_list_stop(p, stop_at_r_paren) {
				break
			}
		}
		#partial switch k {
		case .L_Paren, .Function:
			paren_depth += 1
		case .R_Paren:
			if paren_depth > 0 {
				paren_depth -= 1
			}
		case .L_Brack:
			brack_depth += 1
		case .R_Brack:
			if brack_depth > 0 {
				brack_depth -= 1
			}
		}
		prev := p.cur_tok.start
		advance(p)
		if !at_eof(p) && p.cur_tok.start <= prev {
			break
		}
	}
	return end_span(p, start)
}

@(private = "file", require_results)
_eat_explicit_combinator :: proc(p: ^Parser) -> (css_ast.Combinator, bool) {
	#partial switch p.cur_tok.kind {
	case .R_Angle:
		comb := css_ast.Combinator.Deep_Vue if css_lexer.token_is_vue_deep(p.cur_tok) else .Child
		advance(p)
		return comb, true
	case .Plus:
		advance(p)
		return .Next_Sibling, true
	case .Tilde:
		advance(p)
		return .Subsequent_Sibling, true
	case .Pipe2:
		advance(p)
		return .Column, true
	}
	return .None, false
}

@(private = "file", require_results)
_can_start_compound_selector :: #force_inline proc "contextless" (p: ^Parser) -> bool {
	#partial switch p.cur_tok.kind {
	case .Ident, .Star, .Pipe, .Hash, .Dot, .L_Brack, .Amp, .Colon, .Colon2:
		return true
	}
	return false
}

@(private = "file", require_results)
_parse_compound_selector :: proc(
	p: ^Parser,
	comb: css_ast.Combinator,
) -> (
	css_ast.Compound_Selector,
	bool,
) {
	start := p.cur_tok.start
	comp_flags: css_ast.Selector_Flags
	type_sel := _parse_optional_type_selector(p)

	subs: Small_Buf(css_ast.Sub_Selector, 4) = ---
	small_buf_init(&subs)
	prev_was_nesting := false

	for !at_eof(p) {
		if (type_sel != nil || small_buf_len(&subs) > 0) && (.Preceding_Whitespace in p.cur_tok.flags) {
			break
		}

		// CSS Nesting L1 + BEM compound nesting selectors: `&__bar`, `&_title`, `&--mod`, `&div`, `&*`, `&ns|el`.
		if prev_was_nesting && (at(p, .Ident) || at(p, .Dashed_Ident) || at(p, .Star) || at(p, .Pipe)) {
			glued_type := _parse_glued_nesting_type_selector(p)
			if glued_type != nil {
				small_buf_push(p, &subs, glued_type)
				prev_was_nesting = false
				continue
			}
		}

		sub, ok := _parse_sub_selector(p, &comp_flags)
		if !ok {
			break
		}
		_, is_nest := sub.(^css_ast.Nesting_Selector)
		prev_was_nesting = is_nest
		small_buf_push(p, &subs, sub)
	}

	if type_sel == nil && small_buf_len(&subs) == 0 {
		return {}, false
	}

	comp := css_ast.Compound_Selector{
		span              = end_span(p, start),
		id                = next_id(p),
		combinator_before = comb,
		flags             = comp_flags,
		type_sel          = type_sel,
		sub_selectors     = small_buf_finish(p, &subs),
	}
	p.present_kinds += {.Compound_Selector}
	return comp, true
}

// Parse optional Type_Selector (`tag`, `*`, `ns|tag`, `ns|*`, `*|tag`, `*|*`, `|tag`, `|*`).
@(private = "file", require_results)
_parse_optional_type_selector :: proc(p: ^Parser) -> ^css_ast.Type_Selector {
	start := p.cur_tok.start
	flags: css_ast.Selector_Flags
	ns_span := sp.SPAN_NONE
	ns_str := ""

	if at(p, .Pipe) {
		// Empty namespace `|tag` or `|*`.
		ns_span = cur_span(p)
		flags += {.Has_Ns}
		advance(p)
		return _finish_type_selector_after_ns(p, start, ns_span, "", flags)
	}

	if at(p, .Ident) || at(p, .Star) {
		first_tok := p.cur_tok
		next := peek(p)
		if next.kind == .Pipe && !(.Preceding_Whitespace in next.flags) {
			// Qualified namespace `ns|tag`, `ns|*`, `*|tag`, `*|*`.
			ns_span = css_syntax.token_span(first_tok)
			flags += {.Has_Ns}
			if first_tok.kind == .Star {
				flags += {.Ns_Any}
				ns_str = "*"
			} else {
				ns_str = decode_ident(p, first_tok)
				if .Escaped in first_tok.flags {
					flags += {.Escaped}
				}
			}
			advance(p) // consume ns / *
			advance(p) // consume |
			return _finish_type_selector_after_ns(p, start, ns_span, ns_str, flags)
		}

		// Simple type or universal selector without namespace.
		name_span := css_syntax.token_span(first_tok)
		name_str: string
		if first_tok.kind == .Star {
			flags += {.Universal}
			name_str = "*"
		} else {
			name_str = decode_ident(p, first_tok)
			if .Escaped in first_tok.flags {
				flags += {.Escaped}
			}
		}
		advance(p)
		return alloc_node(p, css_ast.Type_Selector{
			span      = end_span(p, start),
			flags     = flags,
			ns_span   = sp.SPAN_NONE,
			name_span = name_span,
			ns        = "",
			name      = name_str,
		}, .Type_Selector)
	}

	return nil
}

// Parse a glued type/ident/dashed-ident selector immediately following `&` (`&__bar`, `&_title`, `&--mod`, `&div`, `&*`, `&ns|el`).
@(private = "file", require_results)
_parse_glued_nesting_type_selector :: proc(p: ^Parser) -> ^css_ast.Type_Selector {
	if at(p, .Dashed_Ident) {
		tok := p.cur_tok
		name_span := css_syntax.token_span(tok)
		flags: css_ast.Selector_Flags
		if .Escaped in tok.flags {
			flags += {.Escaped}
		}
		name_str := decode_ident(p, tok)
		advance(p)
		return alloc_node(p, css_ast.Type_Selector{
			span      = name_span,
			flags     = flags,
			ns_span   = sp.SPAN_NONE,
			name_span = name_span,
			ns        = "",
			name      = name_str,
		}, .Type_Selector)
	}
	return _parse_optional_type_selector(p)
}

@(private = "file", require_results)
_finish_type_selector_after_ns :: proc(
	p: ^Parser,
	start: u32,
	ns_span: sp.Span,
	ns_str: string,
	base_flags: css_ast.Selector_Flags,
) -> ^css_ast.Type_Selector {
	flags := base_flags
	name_span := sp.SPAN_NONE
	name_str := ""

	if !(.Preceding_Whitespace in p.cur_tok.flags) && (at(p, .Ident) || at(p, .Star)) {
		tok := p.cur_tok
		name_span = css_syntax.token_span(tok)
		if tok.kind == .Star {
			flags += {.Universal}
			name_str = "*"
		} else {
			name_str = decode_ident(p, tok)
			if .Escaped in tok.flags {
				flags += {.Escaped}
			}
		}
		advance(p)
	} else {
		_ = emit_error(
			p,
			css_syntax.DIAG_C_INVALID_SELECTOR,
			cur_span(p),
			"expected_type_selector_after_namespace",
			expected = "ident_or_star",
			found = css_syntax.token_kind_name(p.cur_tok.kind),
		)
	}

	return alloc_node(p, css_ast.Type_Selector{
		span      = end_span(p, start),
		flags     = flags,
		ns_span   = ns_span,
		name_span = name_span,
		ns        = ns_str,
		name      = name_str,
	}, .Type_Selector)
}

@(private = "file", require_results)
_parse_sub_selector :: proc(
	p: ^Parser,
	comp_flags: ^css_ast.Selector_Flags,
) -> (
	css_ast.Sub_Selector,
	bool,
) {
	#partial switch p.cur_tok.kind {
	case .Hash:
		tok := p.cur_tok
		span := css_syntax.token_span(tok)
		raw := token_raw(p, tok)
		body := raw[1:] if len(raw) > 1 else ""
		flags: css_ast.Selector_Flags
		if .Escaped in tok.flags {
			flags += {.Escaped}
		}
		if !(.Hash_Id_Type in tok.flags) {
			_ = emit_error(p, css_syntax.DIAG_C_INVALID_SELECTOR, span, "invalid_id_selector", found = raw)
		}
		name := decode_ident_slice(p, body, .Escaped in tok.flags)
		name_span := sp.from_bounds(tok.start + 1, tok.end) if tok.end > tok.start else span
		advance(p)
		return alloc_node(p, css_ast.Id_Selector{
			span      = span,
			flags     = flags,
			name_span = name_span,
			name      = name,
		}, .Id_Selector), true

	case .Dot:
		dot_start := p.cur_tok.start
		advance(p)
		if !(.Preceding_Whitespace in p.cur_tok.flags) && css_syntax.kind_is_ident(p.cur_tok.kind) {
			tok := p.cur_tok
			flags: css_ast.Selector_Flags
			if .Escaped in tok.flags {
				flags += {.Escaped}
			}
			name := decode_ident(p, tok)
			name_span := css_syntax.token_span(tok)
			advance(p)
			return alloc_node(p, css_ast.Class_Selector{
				span      = end_span(p, dot_start),
				flags     = flags,
				name_span = name_span,
				name      = name,
			}, .Class_Selector), true
		}
		diag_idx := emit_error(
			p,
			css_syntax.DIAG_C_INVALID_SELECTOR,
			cur_span(p),
			"expected_class_name",
			expected = "ident",
			found = css_syntax.token_kind_name(p.cur_tok.kind),
		)
		comp_flags^ += {.Has_Bogus}
		return make_bogus_sub_selector(p, end_span(p, dot_start), diag_idx), true

	case .L_Brack:
		return _parse_attr_selector(p, comp_flags), true

	case .Amp:
		span := cur_span(p)
		advance(p)
		comp_flags^ += {.Has_Nesting}
		if !p.speculative {
			p.sheet_flags += {.Has_Nesting}
		}
		return alloc_node(p, css_ast.Nesting_Selector{
			span = span,
		}, .Nesting_Selector), true

	case .Colon:
		return _parse_pseudo_class_or_legacy_element(p, comp_flags), true

	case .Colon2:
		return _parse_pseudo_element(p, comp_flags), true
	}

	return nil, false
}

@(private = "file", require_results)
_parse_attr_selector :: proc(p: ^Parser, comp_flags: ^css_ast.Selector_Flags) -> css_ast.Sub_Selector {
	start := p.cur_tok.start
	advance(p) // consume '['

	flags: css_ast.Selector_Flags
	ns_span := sp.SPAN_NONE
	ns_str := ""
	name_span := sp.SPAN_NONE
	name_str := ""

	// Optional namespace prefix: `ns|attr`, `*|attr`, `|attr`.
	if at(p, .Pipe) {
		ns_span = cur_span(p)
		flags += {.Has_Ns}
		advance(p)
	} else if (css_syntax.kind_is_ident(p.cur_tok.kind) || at(p, .Star)) && !at_eof(p) {
		next := peek(p)
		if next.kind == .Pipe && !(.Preceding_Whitespace in next.flags) {
			ns_tok := p.cur_tok
			ns_span = css_syntax.token_span(ns_tok)
			flags += {.Has_Ns}
			if ns_tok.kind == .Star {
				flags += {.Ns_Any}
				ns_str = "*"
			} else {
				ns_str = decode_ident(p, ns_tok)
			}
			advance(p) // consume ns / *
			advance(p) // consume |
		}
	}

	if css_syntax.kind_is_ident(p.cur_tok.kind) {
		tok := p.cur_tok
		name_span = css_syntax.token_span(tok)
		name_str = decode_ident(p, tok)
		if .Escaped in tok.flags {
			flags += {.Escaped}
		}
		advance(p)
	} else {
		diag_idx := emit_error(
			p,
			css_syntax.DIAG_C_INVALID_SELECTOR,
			cur_span(p),
			"expected_attribute_name",
			expected = "ident",
			found = css_syntax.token_kind_name(p.cur_tok.kind),
		)
		comp_flags^ += {.Has_Bogus}
		_skip_until_r_brack(p)
		_ = eat(p, .R_Brack)
		return make_bogus_sub_selector(p, end_span(p, start), diag_idx)
	}

	matcher := css_ast.Attr_Matcher.None
	modifier := css_ast.Attr_Modifier.None
	value_span := sp.SPAN_NONE
	value_str := ""

	if css_syntax.kind_is_attr_matcher(p.cur_tok.kind) {
		#partial switch p.cur_tok.kind {
		case .Eq:
			matcher = .Exact
		case .Tilde_Eq:
			matcher = .Includes
		case .Pipe_Eq:
			matcher = .Dash_Match
		case .Caret_Eq:
			matcher = .Prefix
		case .Dollar_Eq:
			matcher = .Suffix
		case .Star_Eq:
			matcher = .Substring
		}
		advance(p)

		if at(p, .Str) {
			value_span = cur_span(p)
			value_str = decode_string(p, p.cur_tok)
			advance(p)
		} else if css_syntax.kind_is_ident(p.cur_tok.kind) {
			value_span = cur_span(p)
			value_str = decode_ident(p, p.cur_tok)
			advance(p)
		} else {
			_ = emit_error(
				p,
				css_syntax.DIAG_C_INVALID_SELECTOR,
				cur_span(p),
				"expected_attribute_value",
				expected = "string_or_ident",
				found = css_syntax.token_kind_name(p.cur_tok.kind),
			)
			comp_flags^ += {.Has_Bogus}
		}

		// Optional case-sensitivity modifier `i` or `s`.
		if at(p, .Ident) {
			mod_raw := decode_ident(p, p.cur_tok)
			if css_syntax.ascii_ieq(mod_raw, "i") {
				modifier = .I
				advance(p)
			} else if css_syntax.ascii_ieq(mod_raw, "s") {
				modifier = .S
				advance(p)
			}
		}
	}

	if !eat(p, .R_Brack) {
		_ = emit_error(
			p,
			css_syntax.DIAG_C_UNCLOSED_BLOCK,
			cur_span(p),
			"unclosed_attribute_selector",
			expected = "]",
			found = css_syntax.token_kind_name(p.cur_tok.kind),
		)
		_skip_until_r_brack(p)
		_ = eat(p, .R_Brack)
	}

	return alloc_node(p, css_ast.Attr_Selector{
		span       = end_span(p, start),
		matcher    = matcher,
		modifier   = modifier,
		flags      = flags,
		ns_span    = ns_span,
		name_span  = name_span,
		value_span = value_span,
		ns         = ns_str,
		name       = name_str,
		value      = value_str,
	}, .Attr_Selector)
}

@(private = "file")
_skip_until_r_brack :: proc(p: ^Parser) {
	depth := 0
	for !at_eof(p) {
		k := p.cur_tok.kind
		if depth == 0 && (k == .R_Brack || k == .L_Curly || k == .R_Curly || k == .Semicolon) {
			break
		}
		if k == .L_Brack {
			depth += 1
		} else if k == .R_Brack && depth > 0 {
			depth -= 1
		}
		prev := p.cur_tok.start
		advance(p)
		if !at_eof(p) && p.cur_tok.start <= prev {
			break
		}
	}
}

@(private = "file", require_results)
_parse_pseudo_class_or_legacy_element :: proc(
	p: ^Parser,
	comp_flags: ^css_ast.Selector_Flags,
) -> css_ast.Sub_Selector {
	start := p.cur_tok.start
	advance(p) // consume ':'

	if .Preceding_Whitespace in p.cur_tok.flags {
		diag_idx := emit_error(
			p,
			css_syntax.DIAG_C_INVALID_SELECTOR,
			cur_span(p),
			"whitespace_after_colon_in_selector",
		)
		comp_flags^ += {.Has_Bogus}
		return make_bogus_sub_selector(p, end_span(p, start), diag_idx)
	}

	if at(p, .Function) {
		tok := p.cur_tok
		raw_full := token_raw(p, tok)
		raw_name := raw_full[:len(raw_full) - 1] if len(raw_full) > 0 && raw_full[len(raw_full) - 1] == '(' else raw_full
		name_end := tok.end - 1 if tok.end > tok.start else tok.start
		name_span := sp.from_bounds(tok.start, name_end)
		name := decode_ident_slice(p, raw_name, .Escaped in tok.flags)

		p_flags := css_ast.Pseudo_Flags{.Functional}
		if .Escaped in tok.flags {
			p_flags += {.Escaped}
		}

		info, known := css_syntax.lookup_pseudo_class(name)
		if known && (.Dialect_Extension in info.flags) {
			_validate_pseudo_class_dialect(p, name, sp.from_bounds(start, name_end))
		}

		advance(p) // consume `name(`
		arg := _parse_pseudo_arg(p, name, info.arg_kind if known else .Value_List, info.flags if known else {})

		if !eat(p, .R_Paren) && !p.oom_hit {
			_ = emit_error(
				p,
				css_syntax.DIAG_C_UNCLOSED_BLOCK,
				cur_span(p),
				"unclosed_pseudo_class",
				expected = ")",
				found = css_syntax.token_kind_name(p.cur_tok.kind),
			)
		}

		return alloc_node(p, css_ast.Pseudo_Class_Selector{
			span      = end_span(p, start),
			flags     = p_flags,
			name_span = name_span,
			name      = name,
			arg       = arg,
		}, .Pseudo_Class_Selector)
	}

	if css_syntax.kind_is_ident(p.cur_tok.kind) {
		tok := p.cur_tok
		name_span := css_syntax.token_span(tok)
		name := decode_ident(p, tok)
		p_flags: css_ast.Pseudo_Flags
		if .Escaped in tok.flags {
			p_flags += {.Escaped}
		}
		advance(p)

		info, known := css_syntax.lookup_pseudo_class(name)
		if known && (.Dialect_Extension in info.flags) {
			_validate_pseudo_class_dialect(p, name, sp.from_bounds(start, name_span.end))
		}
		if known && (.Legacy_Pseudo_Element in info.flags) {
			p_flags += {.Legacy_Single}
			return alloc_node(p, css_ast.Pseudo_Element_Selector{
				span      = end_span(p, start),
				flags     = p_flags,
				name_span = name_span,
				name      = name,
			}, .Pseudo_Element_Selector)
		}

		return alloc_node(p, css_ast.Pseudo_Class_Selector{
			span      = end_span(p, start),
			flags     = p_flags,
			name_span = name_span,
			name      = name,
		}, .Pseudo_Class_Selector)
	}

	diag_idx := emit_error(
		p,
		css_syntax.DIAG_C_INVALID_SELECTOR,
		cur_span(p),
		"expected_pseudo_class_name",
		expected = "ident_or_function",
		found = css_syntax.token_kind_name(p.cur_tok.kind),
	)
	comp_flags^ += {.Has_Bogus}
	return make_bogus_sub_selector(p, end_span(p, start), diag_idx)
}

@(private = "file", require_results)
_parse_pseudo_element :: proc(
	p: ^Parser,
	comp_flags: ^css_ast.Selector_Flags,
) -> css_ast.Sub_Selector {
	start := p.cur_tok.start
	advance(p) // consume '::'

	if .Preceding_Whitespace in p.cur_tok.flags {
		diag_idx := emit_error(
			p,
			css_syntax.DIAG_C_INVALID_SELECTOR,
			cur_span(p),
			"whitespace_after_double_colon",
		)
		comp_flags^ += {.Has_Bogus}
		return make_bogus_sub_selector(p, end_span(p, start), diag_idx)
	}

	if at(p, .Function) {
		tok := p.cur_tok
		raw_full := token_raw(p, tok)
		raw_name := raw_full[:len(raw_full) - 1] if len(raw_full) > 0 && raw_full[len(raw_full) - 1] == '(' else raw_full
		name_end := tok.end - 1 if tok.end > tok.start else tok.start
		name_span := sp.from_bounds(tok.start, name_end)
		name := decode_ident_slice(p, raw_name, .Escaped in tok.flags)

		p_flags := css_ast.Pseudo_Flags{.Functional}
		if .Escaped in tok.flags {
			p_flags += {.Escaped}
		}

		info, known := css_syntax.lookup_pseudo_element(name)
		if known && (.Dialect_Extension in info.flags) {
			_validate_pseudo_element_dialect(p, name, sp.from_bounds(start, name_end))
		}

		advance(p) // consume `name(`
		arg := _parse_pseudo_arg(p, name, info.arg_kind if known else .Value_List, {})

		if !eat(p, .R_Paren) && !p.oom_hit {
			_ = emit_error(
				p,
				css_syntax.DIAG_C_UNCLOSED_BLOCK,
				cur_span(p),
				"unclosed_pseudo_element",
				expected = ")",
				found = css_syntax.token_kind_name(p.cur_tok.kind),
			)
		}

		return alloc_node(p, css_ast.Pseudo_Element_Selector{
			span      = end_span(p, start),
			flags     = p_flags,
			name_span = name_span,
			name      = name,
			arg       = arg,
		}, .Pseudo_Element_Selector)
	}

	if css_syntax.kind_is_ident(p.cur_tok.kind) {
		tok := p.cur_tok
		name_span := css_syntax.token_span(tok)
		name := decode_ident(p, tok)
		p_flags: css_ast.Pseudo_Flags
		if .Escaped in tok.flags {
			p_flags += {.Escaped}
		}
		advance(p)

		info, known := css_syntax.lookup_pseudo_element(name)
		if known && (.Dialect_Extension in info.flags) {
			_validate_pseudo_element_dialect(p, name, sp.from_bounds(start, name_span.end))
		}

		return alloc_node(p, css_ast.Pseudo_Element_Selector{
			span      = end_span(p, start),
			flags     = p_flags,
			name_span = name_span,
			name      = name,
		}, .Pseudo_Element_Selector)
	}

	diag_idx := emit_error(
		p,
		css_syntax.DIAG_C_INVALID_SELECTOR,
		cur_span(p),
		"expected_pseudo_element_name",
		expected = "ident_or_function",
		found = css_syntax.token_kind_name(p.cur_tok.kind),
	)
	comp_flags^ += {.Has_Bogus}
	return make_bogus_sub_selector(p, end_span(p, start), diag_idx)
}

@(private = "file")
_validate_pseudo_class_dialect :: proc(p: ^Parser, name: string, span: sp.Span) {
	if css_syntax.ascii_ieq(name, "global") {
		if !has_dialect(p, .Css_Modules) && !has_dialect(p, .Vue_Scoped) && !has_dialect(p, .Svelte_Compat) {
			_ = emit_error(
				p,
				css_syntax.DIAG_C_DIALECT_DISABLED,
				span,
				"dialect_disabled",
				found = ":global",
				hint = "enable_css_modules_vue_or_svelte_dialect",
			)
		}
		return
	}
	if css_syntax.ascii_ieq(name, "local") {
		if !has_dialect(p, .Css_Modules) {
			_ = emit_error(
				p,
				css_syntax.DIAG_C_DIALECT_DISABLED,
				span,
				"dialect_disabled",
				found = ":local",
				hint = "enable_css_modules_dialect",
			)
		}
		return
	}
	if css_syntax.ascii_ieq(name, "deep") || css_syntax.ascii_ieq(name, "slotted") {
		if !has_dialect(p, .Vue_Scoped) {
			_ = emit_error(
				p,
				css_syntax.DIAG_C_DIALECT_DISABLED,
				span,
				"dialect_disabled",
				found = name,
				hint = "enable_vue_scoped_dialect",
			)
		}
	}
}

@(private = "file")
_validate_pseudo_element_dialect :: proc(p: ^Parser, name: string, span: sp.Span) {
	if !has_dialect(p, .Vue_Scoped) {
		_ = emit_error(
			p,
			css_syntax.DIAG_C_DIALECT_DISABLED,
			span,
			"dialect_disabled",
			found = name,
			hint = "enable_vue_scoped_dialect",
		)
	}
}

@(private = "file", require_results)
_parse_pseudo_arg :: proc(
	p: ^Parser,
	name: string,
	arg_kind: css_syntax.Pseudo_Arg_Kind,
	pc_flags: css_syntax.Pseudo_Class_Flags,
) -> css_ast.Pseudo_Arg {
	arg_start := p.cur_tok.start

	switch arg_kind {
	case .Selector_List:
		forgiving := css_syntax.ascii_ieq(name, "is") || css_syntax.ascii_ieq(name, "where")
		sels := parse_selector_list(p, allow_relative = false, forgiving = forgiving, stop_at_r_paren = true)
		return css_ast.Pseudo_Arg{
			span    = end_span(p, arg_start),
			form    = .Selector_List,
			grammar = arg_kind,
			data    = {selectors = sels},
		}

	case .Relative_Selector_List:
		sels := parse_selector_list(p, allow_relative = true, forgiving = true, stop_at_r_paren = true)
		return css_ast.Pseudo_Arg{
			span    = end_span(p, arg_start),
			form    = .Selector_List,
			grammar = arg_kind,
			data    = {selectors = sels},
		}

	case .Compound_Selector, .Compound_Selector_List:
		sels := parse_selector_list(p, allow_relative = false, forgiving = false, stop_at_r_paren = true)
		return css_ast.Pseudo_Arg{
			span    = end_span(p, arg_start),
			form    = .Selector_List,
			grammar = arg_kind,
			data    = {selectors = sels},
		}

	case .Css_Modules_Scope:
		sels := parse_selector_list(p, allow_relative = true, forgiving = false, stop_at_r_paren = true)
		return css_ast.Pseudo_Arg{
			span    = end_span(p, arg_start),
			form    = .Selector_List,
			grammar = arg_kind,
			data    = {selectors = sels},
		}

	case .Nth_Of_Selector:
		nth := _parse_nth_selector(p, allow_of = (.Allows_Of_Selector in pc_flags))
		return css_ast.Pseudo_Arg{
			span    = nth.span,
			form    = .Nth,
			grammar = arg_kind,
			data    = {nth = nth},
		}

	case .None, .Ident, .Ident_Or_Wildcard, .View_Transition_Selector, .Int_List, .Value_List:
		vals := parse_component_value_list(p, {.R_Paren}, stop_at_curly = false, decl_hints = nil)
		return css_ast.Pseudo_Arg{
			span    = end_span(p, arg_start),
			form    = .Values,
			grammar = arg_kind,
			data    = {values = vals},
		}
	}

	vals := parse_component_value_list(p, {.R_Paren}, stop_at_curly = false, decl_hints = nil)
	return css_ast.Pseudo_Arg{
		span    = end_span(p, arg_start),
		form    = .Values,
		grammar = .Value_List,
		data    = {values = vals},
	}
}

// Parse CSS Syntax L3 An+B microsyntax + optional Selectors L4 `of <selector-list>` using `.Nth` lexer context.
@(private = "file", require_results)
_parse_nth_selector :: proc(p: ^Parser, allow_of: bool) -> ^css_ast.Nth_Selector {
	relex_nth(p)
	start := p.cur_tok.start
	a: i32 = 0
	b: i32 = 0
	flags: css_ast.Nth_Flags
	valid := true

	if at(p, .Nth_Keyword) {
		raw := token_raw(p, p.cur_tok)
		if css_syntax.ascii_ieq(raw, "odd") {
			a = 2
			b = 1
			flags += {.Is_Odd}
		} else {
			a = 2
			b = 0
			flags += {.Is_Even}
		}
		advance(p)
	} else {
		sign_a: i32 = 1
		has_sign := false
		if at(p, .Plus) {
			has_sign = true
			advance_in(p, .Nth)
		} else if at(p, .Minus) {
			has_sign = true
			sign_a = -1
			advance_in(p, .Nth)
		}

		if at(p, .Nth_N) && (!has_sign || p.cur_tok.start == p.prev_token_end) {
			// `n`, `+n`, `-n`, optionally followed by `[+-] B`.
			a = sign_a
			advance_in(p, .Nth)
			b_val, b_ok := _parse_optional_nth_b(p)
			if b_ok {
				b = b_val
			} else {
				valid = false
			}
		} else if at(p, .Number) && (!has_sign || p.cur_tok.start == p.prev_token_end) {
			num_val, num_ok := _parse_nth_integer(p, p.cur_tok)
			if !num_ok {
				valid = false
			}
			advance_in(p, .Nth)

			if at(p, .Nth_N) && p.cur_tok.start == p.prev_token_end {
				// `An`, `An+B`, `An-B`.
				a = sign_a * num_val
				advance_in(p, .Nth)
				b_val, b_ok := _parse_optional_nth_b(p)
				if b_ok {
					b = b_val
				} else {
					valid = false
				}
			} else {
				// Integer-only `B` (e.g., `:nth-child(3)`).
				a = 0
				b = sign_a * num_val
			}
		} else {
			valid = false
		}
	}

	of_selectors: []css_ast.Complex_Selector
	if valid && allow_of && at(p, .Ident) && css_syntax.ascii_ieq(decode_ident(p, p.cur_tok), "of") {
		flags += {.Has_Of}
		advance(p) // switch cleanly back to .Regular context for selector list
		of_selectors = parse_selector_list(p, allow_relative = false, forgiving = false, stop_at_r_paren = true)
		if len(of_selectors) == 0 {
			valid = false
		}
	}

	if !valid || (!at(p, .R_Paren) && !at_eof(p)) {
		_ = emit_error(
			p,
			css_syntax.DIAG_C_INVALID_AN_PLUS_B,
			cur_span(p),
			"invalid_an_plus_b",
			found = css_syntax.token_kind_name(p.cur_tok.kind),
		)
		// Drain remaining tokens inside `(...)` without consuming `)`.
		_ = parse_component_value_list(p, {.R_Paren}, stop_at_curly = false, decl_hints = nil)
	}

	return alloc_node(p, css_ast.Nth_Selector{
		span         = end_span(p, start),
		flags        = flags,
		a            = a,
		b            = b,
		of_selectors = of_selectors,
	}, .Nth_Selector)
}

@(private = "file", require_results)
_parse_optional_nth_b :: proc(p: ^Parser) -> (i32, bool) {
	sign_b: i32 = 1
	if at(p, .Plus) {
		advance_in(p, .Nth)
	} else if at(p, .Minus) {
		sign_b = -1
		advance_in(p, .Nth)
	} else {
		return 0, true
	}

	if !at(p, .Number) {
		return 0, false
	}
	val, ok := _parse_nth_integer(p, p.cur_tok)
	advance(p) // back to .Regular context for `of` or `)`
	return sign_b * val, ok
}

@(private = "file", require_results)
_parse_nth_integer :: proc(p: ^Parser, tok: css_syntax.Token) -> (i32, bool) {
	if .Number_Is_Float in tok.flags {
		return 0, false
	}
	raw := token_raw(p, tok)
	val, ok := strconv.parse_i64(raw)
	if !ok {
		return 0, false
	}
	return i32(clamp(val, i64(min(i32)), i64(max(i32)))), true
}
