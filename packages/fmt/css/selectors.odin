#+vet explicit-allocators
package fmt_css

import "mimir:arena"
import sp "mimir:span"
import css_ast "mimir_css:ast"
import ir "mimir_fmt:ir"

// Emits a comma-separated CSS selector list.
// When `wrap_in_parens` is false (top-level/nested style rule), selectors wrap at the current indent;
// when true (`:is()`, `:where()`, `:has()`, `@scope()`), wraps with inner indent + softlines.
@(private = "package")
emit_selector_list :: proc(
	f: ^Formatter,
	sels: []css_ast.Complex_Selector,
	list_end: u32,
	wrap_in_parens: bool,
) {
	if len(sels) == 0 {
		return
	}

	g := ir.doc_group_begin(&f.b)
	ind: ir.Doc_Mark
	if wrap_in_parens {
		ind = ir.doc_indent_begin(&f.b)
		ir.doc_softline(&f.b)
	}

	for i in 0 ..< len(sels) {
		sel := &sels[i]
		if i > 0 {
			prev_end := sels[i - 1].span.end
			comma_pos := find_byte_outside_comments(f.src, f.comments[f.comment_idx:], prev_end, sel.span.start, ',')
			_, _ = emit_inline_comments_before(f, comma_pos, space_before = true, space_after = false)
			ir.doc_text(&f.b, ",")
			comma_end := min(comma_pos + 1, sel.span.start)
			_emit_after_comma_comments_and_sep(f, comma_end, sel.span.start)
		} else {
			_, _ = emit_inline_comments_before(f, sel.span.start, space_before = false, space_after = true)
		}
		emit_complex_selector(f, sel)
	}

	_, _ = emit_inline_comments_before(f, list_end, space_before = true, space_after = false)

	if wrap_in_parens {
		ir.doc_indent_end(&f.b, ind)
		ir.doc_softline(&f.b)
	}
	ir.doc_group_end(&f.b, g)
}

// Emits comments between `,` and the next selector, followed by the inter-selector break/space.
// - Comments on the same line as `,` stay attached after `,` (`.a, /* c */ .b` or `.a, /* c */\n.b`).
// - Comments starting on a new line after `,` remain on their own line above the next selector
//   and expand the enclosing selector-list group so all selectors break symmetrically.
@(private = "file")
_emit_after_comma_comments_and_sep :: proc(f: ^Formatter, comma_end: u32, next_start: u32) {
	if f.comment_idx >= len(f.comments) || f.comments[f.comment_idx].span.end > next_start {
		ir.doc_line(&f.b)
		return
	}

	prev_end := comma_end
	had_line_break := false
	last_was_line := false
	last_was_multiline := false

	for f.comment_idx < len(f.comments) && f.comments[f.comment_idx].span.end <= next_start {
		c := f.comments[f.comment_idx]
		f.comment_idx += 1

		if last_was_line || last_was_multiline || has_newline_between(f.src, prev_end, c.span.start) {
			ir.doc_hardline(&f.b)
			had_line_break = true
		} else {
			ir.doc_space(&f.b)
		}

		emit_comment(f, c)
		prev_end = c.span.end
		last_was_line = (c.kind == .Line)
		last_was_multiline = is_multiline_comment(f.src, c)
	}

	if last_was_line {
		ir.doc_hardline(&f.b)
	} else if had_line_break {
		if last_was_multiline || has_newline_between(f.src, prev_end, next_start) {
			ir.doc_hardline(&f.b)
		} else {
			ir.doc_space(&f.b)
		}
	} else {
		ir.doc_line(&f.b)
	}
}

@(private = "package")
emit_complex_selector :: proc(f: ^Formatter, sel: ^css_ast.Complex_Selector) {
	if sel == nil || len(sel.compounds) == 0 {
		return
	}

	for i in 0 ..< len(sel.compounds) {
		comp := &sel.compounds[i]
		if i == 0 {
			if comp.combinator_before != .None {
				_emit_combinator_symbol(f, comp.combinator_before)
				_, ended_nl := emit_inline_comments_before(f, comp.span.start, space_before = true, space_after = false)
				if !ended_nl {
					ir.doc_space(&f.b)
				}
			} else {
				_, _ = emit_inline_comments_before(f, comp.span.start, space_before = false, space_after = true)
			}
		} else {
			prev_end := sel.compounds[i - 1].span.end
			_emit_combinator_between(f, comp.combinator_before, prev_end, comp.span.start)
		}
		_emit_compound_selector(f, comp)
	}
}

@(private = "file")
_emit_combinator_between :: proc(f: ^Formatter, comb: css_ast.Combinator, prev_end: u32, next_start: u32) {
	switch comb {
	case .None:
		_, _ = emit_inline_comments_before(f, next_start, space_before = false, space_after = false)

	case .Descendant:
		_, ended_nl := emit_inline_comments_before(f, next_start, space_before = true, space_after = false)
		if !ended_nl {
			ir.doc_space(&f.b)
		}

	case .Child:
		comb_pos := find_byte_outside_comments(f.src, f.comments[f.comment_idx:], prev_end, next_start, '>')
		_, c_nl := emit_inline_comments_before(f, comb_pos, space_before = true, space_after = false)
		ir.doc_text(&f.b, ">" if c_nl else " >")
		_, ended_nl := emit_inline_comments_before(f, next_start, space_before = true, space_after = false)
		if !ended_nl {
			ir.doc_space(&f.b)
		}

	case .Next_Sibling:
		comb_pos := find_byte_outside_comments(f.src, f.comments[f.comment_idx:], prev_end, next_start, '+')
		_, c_nl := emit_inline_comments_before(f, comb_pos, space_before = true, space_after = false)
		ir.doc_text(&f.b, "+" if c_nl else " +")
		_, ended_nl := emit_inline_comments_before(f, next_start, space_before = true, space_after = false)
		if !ended_nl {
			ir.doc_space(&f.b)
		}

	case .Subsequent_Sibling:
		comb_pos := find_byte_outside_comments(f.src, f.comments[f.comment_idx:], prev_end, next_start, '~')
		_, c_nl := emit_inline_comments_before(f, comb_pos, space_before = true, space_after = false)
		ir.doc_text(&f.b, "~" if c_nl else " ~")
		_, ended_nl := emit_inline_comments_before(f, next_start, space_before = true, space_after = false)
		if !ended_nl {
			ir.doc_space(&f.b)
		}

	case .Column:
		comb_pos := find_byte_outside_comments(f.src, f.comments[f.comment_idx:], prev_end, next_start, '|')
		_, c_nl := emit_inline_comments_before(f, comb_pos, space_before = true, space_after = false)
		ir.doc_text(&f.b, "||" if c_nl else " ||")
		_, ended_nl := emit_inline_comments_before(f, next_start, space_before = true, space_after = false)
		if !ended_nl {
			ir.doc_space(&f.b)
		}

	case .Deep_Vue:
		comb_pos := find_byte_outside_comments(f.src, f.comments[f.comment_idx:], prev_end, next_start, '>')
		_, c_nl := emit_inline_comments_before(f, comb_pos, space_before = true, space_after = false)
		ir.doc_text(&f.b, ">>>" if c_nl else " >>>")
		_, ended_nl := emit_inline_comments_before(f, next_start, space_before = true, space_after = false)
		if !ended_nl {
			ir.doc_space(&f.b)
		}
	}
}

@(private = "file")
_emit_combinator_symbol :: proc(f: ^Formatter, comb: css_ast.Combinator) {
	switch comb {
	case .None, .Descendant:
	case .Child:
		ir.doc_text(&f.b, ">")
	case .Next_Sibling:
		ir.doc_text(&f.b, "+")
	case .Subsequent_Sibling:
		ir.doc_text(&f.b, "~")
	case .Column:
		ir.doc_text(&f.b, "||")
	case .Deep_Vue:
		ir.doc_text(&f.b, ">>>")
	}
}

@(private = "file")
_emit_compound_selector :: proc(f: ^Formatter, comp: ^css_ast.Compound_Selector) {
	if comp == nil {
		return
	}
	if comp.type_sel != nil {
		// Inside a compound selector, NEVER add spaces around inline comments (spaces turn compounds into descendants!).
		_, _ = emit_inline_comments_before(f, comp.type_sel.span.start, space_before = false, space_after = false)
		ir.doc_text(&f.b, slice_span(f.src, comp.type_sel.span))
	}
	for sub in comp.sub_selectors {
		sub_span := css_ast.sub_selector_span(sub)
		_, _ = emit_inline_comments_before(f, sub_span.start, space_before = false, space_after = false)
		_emit_sub_selector(f, sub)
	}
}

@(private = "file")
_emit_sub_selector :: proc(f: ^Formatter, sub: css_ast.Sub_Selector) {
	switch s in sub {
	case ^css_ast.Type_Selector:
		if s != nil {
			ir.doc_text(&f.b, slice_span(f.src, s.span))
		}
	case ^css_ast.Id_Selector:
		if s != nil {
			ir.doc_text(&f.b, slice_span(f.src, s.span))
		}
	case ^css_ast.Class_Selector:
		if s != nil {
			ir.doc_text(&f.b, slice_span(f.src, s.span))
		}
	case ^css_ast.Nesting_Selector:
		ir.doc_text(&f.b, "&")
	case ^css_ast.Attr_Selector:
		if s != nil {
			_emit_attr_selector(f, s)
		}
	case ^css_ast.Pseudo_Class_Selector:
		if s != nil {
			_emit_pseudo_class_selector(f, s)
		}
	case ^css_ast.Pseudo_Element_Selector:
		if s != nil {
			_emit_pseudo_element_selector(f, s)
		}
	case ^css_ast.Bogus_Sub_Selector:
		if s != nil {
			ir.doc_text(&f.b, slice_span(f.src, s.span))
		}
	}
}

@(private = "file")
_emit_attr_selector :: proc(f: ^Formatter, attr: ^css_ast.Attr_Selector) {
	ir.doc_text(&f.b, "[")

	if .Has_Ns in attr.flags {
		if sp.is_valid(attr.ns_span) {
			_, _ = emit_inline_comments_before(f, attr.ns_span.start, space_before = false, space_after = false)
			raw_ns := slice_span(f.src, attr.ns_span)
			if raw_ns == "|" {
				ir.doc_text(&f.b, "|")
			} else {
				ir.doc_text(&f.b, raw_ns)
				ir.doc_text(&f.b, "|")
			}
		} else {
			ir.doc_text(&f.b, "|")
		}
	}

	_, _ = emit_inline_comments_before(f, attr.name_span.start, space_before = false, space_after = false)
	ir.doc_text(&f.b, slice_span(f.src, attr.name_span))

	if attr.matcher != .None {
		matcher_first: u8
		switch attr.matcher {
		case .None:
		case .Exact:
			matcher_first = '='
		case .Includes:
			matcher_first = '~'
		case .Dash_Match:
			matcher_first = '|'
		case .Prefix:
			matcher_first = '^'
		case .Suffix:
			matcher_first = '$'
		case .Substring:
			matcher_first = '*'
		}
		matcher_limit := attr.value_span.start if sp.is_valid(attr.value_span) else (attr.span.end - 1 if attr.span.end > attr.span.start else attr.span.end)
		if matcher_first != 0 {
			matcher_pos := find_byte_outside_comments(f.src, f.comments[f.comment_idx:], attr.name_span.end, matcher_limit, matcher_first)
			_, _ = emit_inline_comments_before(f, matcher_pos, space_before = true, space_after = true)
		}
		switch attr.matcher {
		case .None:
		case .Exact:
			ir.doc_text(&f.b, "=")
		case .Includes:
			ir.doc_text(&f.b, "~=")
		case .Dash_Match:
			ir.doc_text(&f.b, "|=")
		case .Prefix:
			ir.doc_text(&f.b, "^=")
		case .Suffix:
			ir.doc_text(&f.b, "$=")
		case .Substring:
			ir.doc_text(&f.b, "*=")
		}

		if sp.is_valid(attr.value_span) {
			_, _ = emit_inline_comments_before(f, attr.value_span.start, space_before = false, space_after = false)
			raw_val := slice_span(f.src, attr.value_span)
			if len(raw_val) >= 2 && (raw_val[0] == '"' || raw_val[0] == '\'') {
				emit_css_string(f, raw_val)
			} else {
				ir.doc_text(&f.b, raw_val)
			}
		}

		if attr.modifier != .None {
			close_pos_m := attr.span.end - 1 if attr.span.end > attr.span.start else attr.span.end
			mod_search_start := attr.value_span.end if sp.is_valid(attr.value_span) else attr.name_span.end
			mod_kw := "i" if attr.modifier == .I else "s"
			mod_pos := find_keyword_outside_comments(f.src, f.comments[f.comment_idx:], mod_search_start, close_pos_m, mod_kw)
			_, mod_nl := emit_inline_comments_before(f, mod_pos, space_before = true, space_after = false)
			if !mod_nl {
				ir.doc_space(&f.b)
			}
			ir.doc_text(&f.b, mod_kw)
		}
	}

	close_pos := attr.span.end - 1 if attr.span.end > attr.span.start else attr.span.end
	_, _ = emit_inline_comments_before(f, close_pos, space_before = true, space_after = false)
	ir.doc_text(&f.b, "]")
}

@(private = "file")
_emit_pseudo_class_selector :: proc(f: ^Formatter, pc: ^css_ast.Pseudo_Class_Selector) {
	ir.doc_text(&f.b, ":")
	ir.doc_text(&f.b, slice_span(f.src, pc.name_span))
	if .Functional in pc.flags {
		ir.doc_text(&f.b, "(")
		close_pos := pc.span.end - 1 if pc.span.end > pc.span.start else pc.span.end
		_emit_pseudo_arg(f, &pc.arg, close_pos)
		ir.doc_text(&f.b, ")")
	}
}

@(private = "file")
_emit_pseudo_element_selector :: proc(f: ^Formatter, pe: ^css_ast.Pseudo_Element_Selector) {
	if .Legacy_Single in pe.flags {
		ir.doc_text(&f.b, ":")
	} else {
		ir.doc_text(&f.b, "::")
	}
	ir.doc_text(&f.b, slice_span(f.src, pe.name_span))
	if .Functional in pe.flags {
		ir.doc_text(&f.b, "(")
		close_pos := pe.span.end - 1 if pe.span.end > pe.span.start else pe.span.end
		_emit_pseudo_arg(f, &pe.arg, close_pos)
		ir.doc_text(&f.b, ")")
	}
}

@(private = "file")
_emit_pseudo_arg :: proc(f: ^Formatter, arg: ^css_ast.Pseudo_Arg, close_pos: u32) {
	if arg == nil {
		_, _ = emit_inline_comments_before(f, close_pos, space_before = false, space_after = false)
		return
	}

	switch arg.form {
	case .None:
		_, _ = emit_inline_comments_before(f, close_pos, space_before = false, space_after = false)
	case .Selector_List:
		if len(arg.data.selectors) > 0 {
			emit_selector_list(f, arg.data.selectors, close_pos, wrap_in_parens = true)
		} else {
			_, _ = emit_inline_comments_before(f, close_pos, space_before = false, space_after = false)
		}
	case .Nth:
		_emit_nth_selector(f, arg.data.nth, close_pos)
	case .Values:
		if len(arg.data.values) > 0 {
			_, _ = emit_inline_comments_before(f, arg.data.values[0].span.start, space_before = false, space_after = true)
			emit_component_values(f, arg.data.values, Value_Emit_Mode.Normal, wrap_commas = false)
		}
		_, _ = emit_inline_comments_before(f, close_pos, space_before = true, space_after = false)
	}
}

@(private = "file")
_emit_nth_selector :: proc(f: ^Formatter, nth: ^css_ast.Nth_Selector, close_pos: u32) {
	if nth == nil {
		_, _ = emit_inline_comments_before(f, close_pos, space_before = false, space_after = false)
		return
	}

	anb_end := nth.of_selectors[0].span.start if (.Has_Of in nth.flags) && len(nth.of_selectors) > 0 else close_pos
	_, _ = emit_inline_comments_before(f, nth.span.start, space_before = false, space_after = true)

	// If a comment sits inside the An+B tokens, emit the An+B span verbatim and advance comment markers.
	has_inner_comment := f.comment_idx < len(f.comments) && f.comments[f.comment_idx].span.start < anb_end
	if has_inner_comment {
		raw_anb := trim_ascii_ws(slice_range(f.src, nth.span.start, anb_end))
		emit_verbatim_normalized(f, raw_anb)
		last_was_line := false
		for f.comment_idx < len(f.comments) && f.comments[f.comment_idx].span.end <= anb_end {
			last_was_line = f.comments[f.comment_idx].kind == .Line
			f.comment_idx += 1
			ir.doc_comment_marker(&f.b)
		}
		if last_was_line {
			// A trailing `//` line comment inside An+B MUST terminate with a newline so `)` / `of` is not commented out.
			ir.doc_hardline(&f.b)
		}
		if (.Has_Of in nth.flags) && len(nth.of_selectors) > 0 {
			if !last_was_line {
				ir.doc_space(&f.b)
			}
			emit_selector_list(f, nth.of_selectors, close_pos, wrap_in_parens = false)
		}
		return
	}

	if .Is_Odd in nth.flags {
		ir.doc_text(&f.b, "odd")
	} else if .Is_Even in nth.flags {
		ir.doc_text(&f.b, "even")
	} else {
		_emit_an_plus_b(f, nth.a, nth.b)
	}

	if (.Has_Of in nth.flags) && len(nth.of_selectors) > 0 {
		ir.doc_text(&f.b, " of ")
		emit_selector_list(f, nth.of_selectors, close_pos, wrap_in_parens = false)
	}
	_, _ = emit_inline_comments_before(f, close_pos, space_before = true, space_after = false)
}

@(private = "file")
_emit_an_plus_b :: proc(f: ^Formatter, a, b: i32) {
	buf: [32]u8 = ---
	pos := 0

	if a == 0 {
		pos = _write_i32_into(buf[:], pos, b)
	} else {
		if a == 1 {
			buf[pos] = 'n'
			pos += 1
		} else if a == -1 {
			buf[pos] = '-'
			buf[pos + 1] = 'n'
			pos += 2
		} else {
			pos = _write_i32_into(buf[:], pos, a)
			buf[pos] = 'n'
			pos += 1
		}

		if b > 0 {
			buf[pos] = '+'
			pos += 1
			pos = _write_i32_into(buf[:], pos, b)
		} else if b < 0 {
			pos = _write_i32_into(buf[:], pos, b)
		}
	}

	s, err := arena.alloc_string(f.b.a, string(buf[:pos]))
	if err != nil {
		f.b.oom_hit = true
		return
	}
	ir.doc_text(&f.b, s)
}

@(private = "file", require_results)
_write_i32_into :: proc "contextless" (dst: []u8, pos_in: int, v: i32) -> int #no_bounds_check {
	pos := pos_in
	if v == 0 {
		dst[pos] = '0'
		return pos + 1
	}
	u: u64
	if v < 0 {
		dst[pos] = '-'
		pos += 1
		u = u64(-i64(v))
	} else {
		u = u64(v)
	}
	tmp: [16]u8 = ---
	k := len(tmp)
	for u > 0 {
		k -= 1
		tmp[k] = u8('0' + u % 10)
		u /= 10
	}
	for i in k ..< len(tmp) {
		dst[pos] = tmp[i]
		pos += 1
	}
	return pos
}

// Emits a `@keyframes` stop selector list (`from`, `to`, `0%`, `50%`, `entry 0%`, `scroll 50%`).
@(private = "package")
emit_keyframe_selector_list :: proc(f: ^Formatter, sels: []css_ast.Keyframe_Selector, block_start: u32) {
	if len(sels) == 0 {
		return
	}

	g := ir.doc_group_begin(&f.b)
	for ks, i in sels {
		if i > 0 {
			comma_pos := find_byte_outside_comments(f.src, f.comments[f.comment_idx:], sels[i - 1].span.end, ks.span.start, ',')
			_, _ = emit_inline_comments_before(f, comma_pos, space_before = true, space_after = false)
			ir.doc_text(&f.b, ",")
			comma_end := min(comma_pos + 1, ks.span.start)
			_emit_after_comma_comments_and_sep(f, comma_end, ks.span.start)
		} else {
			_, _ = emit_inline_comments_before(f, ks.span.start, space_before = false, space_after = true)
		}

		switch ks.kind {
		case .From:
			ir.doc_text(&f.b, "from")
		case .To:
			ir.doc_text(&f.b, "to")
		case .Percentage, .Bogus:
			ir.doc_text(&f.b, slice_span(f.src, ks.span))
		case .Named_Range:
			_emit_keyframe_named_range(f, ks)
		}
	}
	_, _ = emit_inline_comments_before(f, block_start, space_before = true, space_after = false)
	ir.doc_group_end(&f.b, g)
}

@(private = "file")
_emit_keyframe_named_range :: proc(f: ^Formatter, ks: css_ast.Keyframe_Selector) {
	raw := slice_span(f.src, ks.span)
	// Scan backward ONLY over valid CSS percentage bytes (`[0-9.+eE-]*%`) so adjacent inline
	// comments like `entry /* c */0%` never bleed into the percentage slice.
	pct_start := len(raw)
	if pct_start > 0 && raw[pct_start - 1] == '%' {
		pct_start -= 1
		for pct_start > 0 {
			c := raw[pct_start - 1]
			if (c >= '0' && c <= '9') || c == '.' || c == '+' || c == '-' || c == 'e' || c == 'E' {
				pct_start -= 1
			} else {
				break
			}
		}
	}

	range_kw: string
	switch ks.range_name {
	case .None:
		ir.doc_text(&f.b, raw)
		return
	case .Entry:
		range_kw = "entry"
	case .Exit:
		range_kw = "exit"
	case .Cover:
		range_kw = "cover"
	case .Contain:
		range_kw = "contain"
	case .Entry_Crossing:
		range_kw = "entry-crossing"
	case .Exit_Crossing:
		range_kw = "exit-crossing"
	case .Scroll:
		range_kw = "scroll"
	}

	ir.doc_text(&f.b, range_kw)
	if pct_start < len(raw) {
		pct_start_offset := ks.span.start + u32(pct_start)
		_, ended_nl := emit_inline_comments_before(f, pct_start_offset, space_before = true, space_after = false)
		if !ended_nl {
			ir.doc_space(&f.b)
		}
		ir.doc_text(&f.b, raw[pct_start:])
	} else {
		_, _ = emit_inline_comments_before(f, ks.span.end, space_before = true, space_after = false)
	}
}
