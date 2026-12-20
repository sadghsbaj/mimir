#+vet explicit-allocators
package lexer

import "base:intrinsics"
import "core:simd"
import "core:unicode/utf8"
import "mimir:diag"
import "mimir:syntax"

when ODIN_ARCH == .arm64 && ODIN_ENDIAN == .Little {
	@(private = "file", require_results)
	_jsx_simd_mask :: #force_inline proc "contextless" (v: simd.u8x16) -> u64 {
		return transmute(u64)(#simd[8]u8)(simd.shr(transmute(simd.u16x8)v, simd.u16x8(4)))
	}

	@(private = "file", require_results)
	_jsx_simd_first_lane :: #force_inline proc "contextless" (m: u64) -> u32 {
		return u32(intrinsics.count_trailing_zeros(m) >> 2)
	}
} else {
	@(private = "file", require_results)
	_jsx_simd_mask :: #force_inline proc "contextless" (v: simd.u8x16) -> u32 {
		return u32(transmute(u16)simd.extract_msbs(v))
	}

	@(private = "file", require_results)
	_jsx_simd_first_lane :: #force_inline proc "contextless" (m: u32) -> u32 {
		return u32(intrinsics.count_trailing_zeros(m))
	}
}

// Stateless parser-driven JSX lexer transitions (zero modal fields on Lexer).

// Lex the next JSX child token without skipping whitespace or comments.
// Emits `.L_Angle` (`<`), `.L_Curly` (`{`), `.JSX_Text` (with `.Jsx_Trivia_Ws` fused in one pass), or `.Eof`.
// Reports DIAG_P_JSX_UNEXPECTED_TEXT_CHAR on unescaped `>` or `}` in JSX text.
@(private = "file", cold)
_advance_jsx_child_slow_into :: #force_no_inline proc "contextless" (l: ^Lexer, out_cur: ^Token_Cursor) {
	l.trivia.previous_token = out_cur.tok
	store_token(&out_cur.tok, _next_jsx_child_slow(l))
}

@(private = "file", cold)
_advance_jsx_unexpected_char_into :: #force_no_inline proc "contextless" (
	l: ^Lexer,
	start: u32,
	hit_pos: u32,
	hit_byte: u8,
	out_cur: ^Token_Cursor,
) {
	l.pos = hit_pos
	l.token_start = start
	l.trivia.previous_token = out_cur.tok
	kind := _unexpected_jsx_text_char(l, hit_pos, hit_byte)
	store_token_parts(&out_cur.tok, start, hit_pos, kind)
}

@(private = "file", cold)
_advance_jsx_child_text_fallback_into :: #force_no_inline proc "contextless" (
	l: ^Lexer,
	raw: [^]u8,
	start: u32,
	n: u32,
	out_cur: ^Token_Cursor,
) #no_bounds_check {
	_ = raw
	hit_pos, hit_byte, found, is_trivia_ws := _scan_jsx_child_end(l.bytes, start)
	if intrinsics.unlikely(!found) {
		l.pos = n
		store_token_parts(&out_cur.tok, start, n, .Eof)
		return
	}
	if intrinsics.likely(hit_byte == '<' || hit_byte == '{') {
		l.pos = hit_pos
		flags: Token_Flags = {.Jsx_Trivia_Ws} if is_trivia_ws else {}
		store_token_parts(&out_cur.tok, start, hit_pos, .JSX_Text, flags)
		return
	}
	_advance_jsx_unexpected_char_into(l, start, hit_pos, hit_byte, out_cur)
}

@(private = "file")
_advance_jsx_child_text_into :: #force_no_inline proc "contextless" (l: ^Lexer, raw: [^]u8, start: u32, n: u32, out_cur: ^Token_Cursor) #no_bounds_check {
	b0 := raw[start]

	// Fast-path A: formatted JSX indentation (`\n        <div` or `\n    {expr}`) — 1 SIMD op, zero-push leaf!
	if b0 == '\n' {
		pos := start + 1
		if intrinsics.likely(pos + 16 <= n) {
			v := intrinsics.unaligned_load((^simd.u8x16)(raw[pos:]))
			m := _jsx_simd_mask(simd.lanes_ne(v, simd.u8x16(' ')))
			if intrinsics.likely(m != 0) {
				pos += _jsx_simd_first_lane(m)
				c := raw[pos]
				if intrinsics.likely(c == '<' || c == '{') {
					l.pos = pos
					store_token_parts(&out_cur.tok, start, pos, .JSX_Text, {.Jsx_Trivia_Ws})
					return
				}
			}
		}
	} else if JSX_TEXT_CLASS_LUT[b0] == 0 {
		// Fast-path B: plain non-whitespace ASCII text (e.g. `Hello World<`) — known only_ws == false!
		// `(v | 0x02) == '>'` matches ONLY `'<'` (0x3C) and `'>'` (0x3E) with zero false positives.
		pos := start + 1
		v_ang := simd.u8x16('>')
		v_two := simd.u8x16(0x02)
		v_lc := simd.u8x16('{')
		v_rc := simd.u8x16('}')
		if intrinsics.likely(pos + 16 <= n) {
			v := intrinsics.unaligned_load((^simd.u8x16)(raw[pos:]))
			hit_vec := simd.lanes_eq(v | v_two, v_ang) | simd.lanes_eq(v, v_lc) | simd.lanes_eq(v, v_rc)
			m := _jsx_simd_mask(hit_vec)
			if intrinsics.likely(m != 0) {
				pos += _jsx_simd_first_lane(m)
				c := raw[pos]
				if intrinsics.likely(c == '<' || c == '{') {
					l.pos = pos
					store_token_parts(&out_cur.tok, start, pos, .JSX_Text)
					return
				}
				_advance_jsx_unexpected_char_into(l, start, pos, c, out_cur)
				return
			}
			pos += 16
			for pos + 16 <= n {
				v2 := intrinsics.unaligned_load((^simd.u8x16)(raw[pos:]))
				hv2 := simd.lanes_eq(v2 | v_two, v_ang) | simd.lanes_eq(v2, v_lc) | simd.lanes_eq(v2, v_rc)
				m2 := _jsx_simd_mask(hv2)
				if m2 != 0 {
					pos += _jsx_simd_first_lane(m2)
					c := raw[pos]
					if intrinsics.likely(c == '<' || c == '{') {
						l.pos = pos
						store_token_parts(&out_cur.tok, start, pos, .JSX_Text)
						return
					}
					_advance_jsx_unexpected_char_into(l, start, pos, c, out_cur)
					return
				}
				pos += 16
			}
		}
		for pos < n {
			c := raw[pos]
			if c == '<' || c == '{' {
				l.pos = pos
				store_token_parts(&out_cur.tok, start, pos, .JSX_Text)
				return
			}
			if c == '>' || c == '}' {
				_advance_jsx_unexpected_char_into(l, start, pos, c, out_cur)
				return
			}
			pos += 1
		}
		l.pos = n
		store_token_parts(&out_cur.tok, start, n, .Eof)
		return
	}

	_advance_jsx_child_text_fallback_into(l, raw, start, n, out_cur)
}

// Void-return zero-push in-place JSX child advance (64-bit+32-bit stores).
advance_jsx_child_into :: #force_no_inline proc "contextless" (l: ^Lexer, out_cur: ^Token_Cursor) #no_bounds_check {
	out_cur.prev_end = out_cur.tok.end
	if intrinsics.unlikely(l.fast_flags != {} || l.pending != {}) {
		_advance_jsx_child_slow_into(l, out_cur)
		return
	}
	start := l.pos
	bytes := l.bytes
	n := u32(len(bytes))
	if intrinsics.unlikely(start >= n) {
		store_token_parts(&out_cur.tok, n, n, .Eof)
		return
	}
	raw := raw_data(bytes)
	b := raw[start]
	if b == '<' {
		end := start + 1
		l.pos = end
		store_token_parts(&out_cur.tok, start, end, .L_Angle)
		return
	}
	if b == '{' {
		end := start + 1
		l.pos = end
		store_token_parts(&out_cur.tok, start, end, .L_Curly)
		return
	}
	_advance_jsx_child_text_into(l, raw, start, n, out_cur)
}

@(private = "file", cold)
_advance_jsx_attr_value_slow_into :: #force_no_inline proc "contextless" (l: ^Lexer, out_cur: ^Token_Cursor) {
	l.trivia.previous_token = out_cur.tok
	store_token(&out_cur.tok, next_jsx_attribute_value(l))
}

// Void-return zero-push in-place JSX attribute value advance (handles `="str"` in 1 SIMD op and `={expr}` in 3 instr).
advance_jsx_attribute_value_into :: #force_no_inline proc "contextless" (l: ^Lexer, out_cur: ^Token_Cursor) #no_bounds_check {
	out_cur.prev_end = out_cur.tok.end
	if intrinsics.unlikely(l.fast_flags != {} || l.pending != {}) {
		_advance_jsx_attr_value_slow_into(l, out_cur)
		return
	}

	pos := l.pos
	bytes := l.bytes
	n := u32(len(bytes))
	if intrinsics.unlikely(pos + 2 > n) {
		_advance_jsx_attr_value_slow_into(l, out_cur)
		return
	}

	raw := raw_data(bytes)
	b := raw[pos]
	if b == ' ' {
		pos += 1
		b = raw[pos]
	}

	if b == '"' || b == '\'' {
		scan := pos + 1
		if intrinsics.likely(scan + 16 <= n) {
			v_q := simd.u8x16(b)
			v := intrinsics.unaligned_load((^simd.u8x16)(raw[scan:]))
			m := _jsx_simd_mask(simd.lanes_eq(v, v_q))
			if intrinsics.likely(m != 0) {
				end := scan + _jsx_simd_first_lane(m) + 1
				l.pos = end
				store_token_parts(&out_cur.tok, pos, end, .Str)
				return
			}
			scan += 16
			for scan + 16 <= n {
				v2 := intrinsics.unaligned_load((^simd.u8x16)(raw[scan:]))
				m2 := _jsx_simd_mask(simd.lanes_eq(v2, v_q))
				if m2 != 0 {
					end := scan + _jsx_simd_first_lane(m2) + 1
					l.pos = end
					store_token_parts(&out_cur.tok, pos, end, .Str)
					return
				}
				scan += 16
			}
		}
		for scan < n {
			if raw[scan] == b {
				end := scan + 1
				l.pos = end
				store_token_parts(&out_cur.tok, pos, end, .Str)
				return
			}
			scan += 1
		}
		_advance_jsx_attr_value_slow_into(l, out_cur)
		return
	}

	if b == '{' {
		end := pos + 1
		l.pos = end
		store_token_parts(&out_cur.tok, pos, end, .L_Curly)
		return
	}

	_advance_jsx_attr_value_slow_into(l, out_cur)
}

@(require_results)
next_jsx_child :: #force_no_inline proc "contextless" (l: ^Lexer) -> Token #no_bounds_check {
	if intrinsics.unlikely(l.fast_flags != {} || l.pending != {}) {
		return _next_jsx_child_slow(l)
	}
	start := l.pos
	bytes := l.bytes
	n := u32(len(bytes))
	if intrinsics.unlikely(start >= n) {
		tok := Token{start = n, end = n, kind = .Eof}
		l.trivia.previous_token = tok
		return tok
	}
	b := raw_data(bytes)[start]
	if b == '<' {
		end := start + 1
		l.pos = end
		tok := Token{start = start, end = end, kind = .L_Angle}
		l.trivia.previous_token = tok
		return tok
	}
	if b == '{' {
		end := start + 1
		l.pos = end
		tok := Token{start = start, end = end, kind = .L_Curly}
		l.trivia.previous_token = tok
		return tok
	}
	return _next_jsx_child_text_fast(l, start)
}

@(private = "file", require_results)
_next_jsx_child_text_fast :: #force_no_inline proc "contextless" (l: ^Lexer, start: u32) -> Token #no_bounds_check {
	bytes := l.bytes
	n := u32(len(bytes))
	hit_pos, hit_byte, found, is_trivia_ws := _scan_jsx_child_end(bytes, start)
	if intrinsics.unlikely(!found) {
		l.pos = n
		tok := Token{start = start, end = n, kind = .Eof}
		l.trivia.previous_token = tok
		return tok
	}
	l.pos = hit_pos
	if intrinsics.likely(hit_byte == '<' || hit_byte == '{') {
		flags: Token_Flags = {.Jsx_Trivia_Ws} if is_trivia_ws else {}
		tok := Token{start = start, end = hit_pos, flags = flags, kind = .JSX_Text}
		l.trivia.previous_token = tok
		return tok
	}
	l.token_start = start
	kind := _unexpected_jsx_text_char(l, hit_pos, hit_byte)
	tok := Token{start = start, end = hit_pos, kind = kind}
	l.trivia.previous_token = tok
	return tok
}

@(private = "file", require_results)
_next_jsx_child_slow :: #force_no_inline proc "contextless" (l: ^Lexer) -> Token #no_bounds_check {
	_clear_annotations(l)
	start := l.pos
	bytes := l.bytes
	n := u32(len(bytes))

	kind: Token_Kind
	extra_flags: Token_Flags

	if intrinsics.unlikely(start >= n) {
		kind = .Eof
	} else {
		b := raw_data(bytes)[start]
		if b == '<' {
			l.pos = start + 1
			kind = .L_Angle
		} else if b == '{' {
			l.pos = start + 1
			kind = .L_Curly
		} else {
			hit_pos, hit_byte, found, is_trivia_ws := _scan_jsx_child_end(bytes, start)
			if !found {
				l.pos = n
				kind = .Eof
			} else {
				l.pos = hit_pos
				if intrinsics.likely(hit_byte == '<' || hit_byte == '{') {
					kind = .JSX_Text
					if is_trivia_ws {
						extra_flags = {.Jsx_Trivia_Ws}
					}
				} else {
					l.token_start = start
					kind = _unexpected_jsx_text_char(l, hit_pos, hit_byte)
				}
			}
		}
	}

	if intrinsics.likely(l.pending == {}) {
		return _finish_fresh_token_flags(l, kind, start, l.pos, extra_flags)
	}
	l.token_start = start
	tok := _finish_next_push(l, kind)
	if extra_flags != {} {
		tok.flags += extra_flags
		if intrinsics.unlikely(.Collect_Tokens in l.fast_flags) && len(l.tokens) > 0 {
			l.tokens[len(l.tokens) - 1] = tok
		}
		if !(.Skip_Trivia in l.fast_flags) {
			l.trivia.previous_token = tok
		}
	}
	return tok
}

// Lex the next token after `=` in a JSX attribute.
// Skips normal whitespace/comments; if the next non-trivia byte is `"` or `'`, reads a raw
// JSX string literal (no backslash escapes, raw newlines allowed); otherwise lexes a normal token.
@(require_results)
next_jsx_attribute_value :: proc "contextless" (l: ^Lexer) -> Token #no_bounds_check {
	_clear_annotations(l)
	pos := l.pos
	bytes := l.bytes
	n := u32(len(bytes))

	if intrinsics.likely(pos < n && l.pending == {}) {
		raw := raw_data(bytes)
		b := raw[pos]
		if b == ' ' {
			pos += 1
			if intrinsics.unlikely(pos >= n) {
				l.pos = n
				l.token_start = n
				return _finish_fresh_token(l, .Eof, n, n)
			}
			b = raw[pos]
		}

		if intrinsics.unlikely(.Has_Host_Stops in l.fast_flags && (b == '}' || b == '{' || b == '<')) {
			l.pos = pos
			kind := _read_next_jsx_attribute_value(l)
			return _finish_next_push(l, kind)
		}

		if b == '"' || b == '\'' {
			after_open := pos + 1
			rel := _find_byte_simd(bytes[after_open:], b)
			if intrinsics.likely(rel >= 0) {
				end := after_open + u32(rel) + 1
				l.pos = end
				return _finish_fresh_token(l, .Str, pos, end)
			}
			l.token_start = pos
			l.pos = n
			_emit_error(l, diag.DIAG_L_UNTERMINATED_STRING, "unterminated_jsx_string", pos, n)
			return _finish_fresh_token(l, .Eof, pos, n)
		}

		if single := SINGLE_BYTE_TOKENS[b]; single != .Eof {
			end := pos + 1
			l.pos = end
			return _finish_fresh_token(l, single, pos, end)
		}

		l.pos = pos
	}

	kind := _read_next_jsx_attribute_value(l)
	return _finish_next_push(l, kind)
}

// Continue lexing a JSX identifier if the byte immediately after `start_tok` is `-`
// (no whitespace or comment between identifier parts, e.g. `data-test-id` or `<my-element>`).
// Returns `(start_tok, false)` on the 99% fast path when the next byte is not `-`.
@(require_results)
continue_lex_jsx_identifier :: #force_inline proc "contextless" (
	l: ^Lexer,
	start_tok: Token,
) -> (
	tok: Token,
	contains_dash: bool,
) #no_bounds_check {
	if intrinsics.likely(l.pos >= u32(len(l.bytes)) || raw_data(l.bytes)[l.pos] != '-') {
		return start_tok, false
	}
	return _continue_lex_jsx_identifier_at_dash(l, start_tok), true
}

// Return true iff `text` consists solely of ECMAScript whitespace/line-terminators
// AND contains at least one line terminator (`\n`, `\r`, U+2028, U+2029).
// Matches TypeScript's `JsxText.containsOnlyTriviaWhiteSpaces` semantics.
@(require_results)
jsx_text_contains_only_trivia_whitespaces :: proc "contextless" (text: string) -> bool #no_bounds_check {
	bytes := transmute([]u8)text
	n := len(bytes)
	if n == 0 {
		return false
	}

	saw_newline := false
	i := 0
	for i < n {
		b := bytes[i]
		if intrinsics.likely(b < 0x80) {
			switch b {
			case '\n', '\r':
				saw_newline = true
				i += 1
			case ' ', '\t', '\v', '\f':
				i += 1
			case:
				return false
			}
			continue
		}

		r, width := utf8.decode_rune(bytes[i:])
		if width <= 0 {
			return false
		}
		if syntax.is_line_terminator(r) {
			saw_newline = true
			i += width
		} else if syntax.is_white_space(r) {
			i += width
		} else {
			return false
		}
	}
	return saw_newline
}

// --- Internal JSX scanners ---

@(private = "file", rodata)
ASCII_JSX_ID_CONTINUE := [256]u8{
	'0' ..= '9' = 1,
	'A' ..= 'Z' = 1,
	'a' ..= 'z' = 1,
	'_'         = 1,
	'$'         = 1,
	'-'         = 1,
}

// Single-pass byte classification LUT for JSX child text scanning:
// 0 = normal non-whitespace ASCII, 1 = horizontal ASCII ws, 2 = ASCII newline,
// 3 = non-ASCII byte (>= 0x80), 4 = JSX child stop byte (`<`, `{`, `>`, `}`).
@(private = "file", rodata, align = 64)
JSX_TEXT_CLASS_LUT := [256]u8{
	' '           = 1,
	'\t'          = 1,
	'\v'          = 1,
	'\f'          = 1,
	'\n'          = 2,
	'\r'          = 2,
	0x80 ..= 0xFF = 3,
	'<'           = 4,
	'{'           = 4,
	'>'           = 4,
	'}'           = 4,
}

@(private = "file", cold, require_results)
_unexpected_jsx_text_char :: proc "contextless" (l: ^Lexer, hit_pos: u32, hit_byte: u8) -> Token_Kind {
	found_str := "}" if hit_byte == '}' else ">"
	_emit_error(
		l,
		diag.DIAG_P_JSX_UNEXPECTED_TEXT_CHAR,
		"unexpected_jsx_text_char",
		hit_pos,
		hit_pos + 1,
		found = found_str,
	)
	return .Eof
}

// Scan forward in `bytes[start:]` until `<`, `{`, `>`, or `}` while fusing
// `contains_only_trivia_whitespaces` tracking in one pass (8-byte scalar peel + 16-byte SIMD).
@(private = "file", require_results)
_scan_jsx_child_end :: #force_inline proc "contextless" (
	bytes: []u8,
	start: u32,
) -> (
	pos: u32,
	hit: u8,
	found: bool,
	is_trivia_ws: bool,
) #no_bounds_check {
	n := len(bytes)
	i := int(start)
	raw := raw_data(bytes)

	only_ws := true
	saw_newline := false
	saw_non_ascii := false

	// Peel first 8 scalar bytes so short JSX indentation (`\n    <div`) and short text avoid SIMD setup.
	peel_end := min(i + 8, n)
	for i < peel_end {
		b := raw[i]
		cls := JSX_TEXT_CLASS_LUT[b]
		if cls == 0 {
			only_ws = false
			i += 1
			continue
		}
		if cls == 4 {
			if intrinsics.unlikely(only_ws && saw_non_ascii) {
				return u32(i), b, true, jsx_text_contains_only_trivia_whitespaces(string(bytes[start:i]))
			}
			return u32(i), b, true, only_ws && saw_newline
		}
		if cls == 2 {
			saw_newline = true
		} else if cls == 3 {
			saw_non_ascii = true
		}
		i += 1
	}

	if i + 16 <= n {
		if !only_ws {
			p, h, ok := _scan_jsx_child_end_simd_plain(raw, i, n)
			return p, h, ok, false
		}
		return _scan_jsx_child_end_simd_ws(bytes, start, i, saw_newline, saw_non_ascii)
	}

	for i < n {
		b := raw[i]
		cls := JSX_TEXT_CLASS_LUT[b]
		if cls == 0 {
			only_ws = false
		} else if cls == 4 {
			if intrinsics.unlikely(only_ws && saw_non_ascii) {
				return u32(i), b, true, jsx_text_contains_only_trivia_whitespaces(string(bytes[start:i]))
			}
			return u32(i), b, true, only_ws && saw_newline
		} else if cls == 2 {
			saw_newline = true
		} else if cls == 3 {
			saw_non_ascii = true
		}
		i += 1
	}
	return u32(n), 0, false, false
}

// Pure 4-compare 16-byte SIMD stop scanner once a non-whitespace byte has already been seen.
@(private = "file", require_results)
_scan_jsx_child_end_simd_plain :: #force_no_inline proc "contextless" (
	raw: [^]u8,
	start, n: int,
) -> (
	pos: u32,
	hit: u8,
	found: bool,
) #no_bounds_check {
	i := start
	v_lt := simd.u8x16('<')
	v_gt := simd.u8x16('>')
	v_lc := simd.u8x16('{')
	v_rc := simd.u8x16('}')
	for i + 16 <= n {
		chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
		m1 := simd.lanes_eq(chunk, v_lt) | simd.lanes_eq(chunk, v_gt)
		m2 := simd.lanes_eq(chunk, v_lc) | simd.lanes_eq(chunk, v_rc)
		hit_vec := m1 | m2
		if simd.reduce_or(hit_vec) != 0 {
			mask := transmute(u16)simd.extract_msbs(hit_vec)
			off := i + int(intrinsics.count_trailing_zeros(mask))
			return u32(off), raw[off], true
		}
		i += 16
	}
	for i < n {
		b := raw[i]
		if b == '<' || b == '{' || b == '>' || b == '}' {
			return u32(i), b, true
		}
		i += 1
	}
	return u32(n), 0, false
}

// Fused 16-byte SIMD stop + whitespace scanner for long indentation runs (>= 8 bytes of leading ws).
@(private = "file", require_results)
_scan_jsx_child_end_simd_ws :: #force_no_inline proc "contextless" (
	bytes: []u8,
	start: u32,
	i_in: int,
	saw_newline_in, saw_non_ascii_in: bool,
) -> (
	pos: u32,
	hit: u8,
	found: bool,
	is_trivia_ws: bool,
) #no_bounds_check {
	n := len(bytes)
	raw := raw_data(bytes)
	i := i_in
	only_ws := true
	saw_newline := saw_newline_in
	saw_non_ascii := saw_non_ascii_in

	v_lt := simd.u8x16('<')
	v_gt := simd.u8x16('>')
	v_lc := simd.u8x16('{')
	v_rc := simd.u8x16('}')
	v_sp := simd.u8x16(' ')
	v_tb := simd.u8x16('\t')
	v_lf := simd.u8x16('\n')
	v_cr := simd.u8x16('\r')

	for i + 16 <= n {
		chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
		hit_vec :=
			(simd.lanes_eq(chunk, v_lt) | simd.lanes_eq(chunk, v_gt)) |
			(simd.lanes_eq(chunk, v_lc) | simd.lanes_eq(chunk, v_rc))
		if simd.reduce_or(hit_vec) != 0 {
			mask := transmute(u16)simd.extract_msbs(hit_vec)
			off := i + int(intrinsics.count_trailing_zeros(mask))
			for j := i; j < off; j += 1 {
				cls := JSX_TEXT_CLASS_LUT[raw[j]]
				if cls == 0 {
					only_ws = false
					break
				} else if cls == 2 {
					saw_newline = true
				} else if cls == 3 {
					saw_non_ascii = true
				}
			}
			if intrinsics.unlikely(only_ws && saw_non_ascii) {
				return u32(off), raw[off], true, jsx_text_contains_only_trivia_whitespaces(string(bytes[start:off]))
			}
			return u32(off), raw[off], true, only_ws && saw_newline
		}

		ws_nl := simd.lanes_eq(chunk, v_lf) | simd.lanes_eq(chunk, v_cr)
		ws_common := (simd.lanes_eq(chunk, v_sp) | simd.lanes_eq(chunk, v_tb)) | ws_nl
		if simd.reduce_and(ws_common) != 0 {
			if !saw_newline && simd.reduce_or(ws_nl) != 0 {
				saw_newline = true
			}
		} else {
			for j := i; j < i + 16; j += 1 {
				cls := JSX_TEXT_CLASS_LUT[raw[j]]
				if cls == 0 {
					only_ws = false
					break
				} else if cls == 2 {
					saw_newline = true
				} else if cls == 3 {
					saw_non_ascii = true
				}
			}
		}
		i += 16
		if !only_ws {
			p, h, ok := _scan_jsx_child_end_simd_plain(raw, i, n)
			return p, h, ok, false
		}
	}

	for i < n {
		b := raw[i]
		cls := JSX_TEXT_CLASS_LUT[b]
		if cls == 0 {
			only_ws = false
		} else if cls == 4 {
			if intrinsics.unlikely(only_ws && saw_non_ascii) {
				return u32(i), b, true, jsx_text_contains_only_trivia_whitespaces(string(bytes[start:i]))
			}
			return u32(i), b, true, only_ws && saw_newline
		} else if cls == 2 {
			saw_newline = true
		} else if cls == 3 {
			saw_non_ascii = true
		}
		i += 1
	}
	return u32(n), 0, false, false
}

@(private = "file", require_results)
_read_next_jsx_attribute_value :: proc "contextless" (l: ^Lexer) -> Token_Kind {
	bytes := l.bytes
	n := u32(len(bytes))

	for {
		if l.pos >= n {
			l.token_start = n
			return .Eof
		}

		b := bytes[l.pos]
		if b == ' ' {
			l.pos += 1
			if l.pos >= n {
				l.token_start = n
				return .Eof
			}
			b = bytes[l.pos]
		}

		if intrinsics.unlikely(l.opts.host_stops != {}) {
			if _is_host_stop_at(l, l.pos) {
				l.token_start = l.pos
				return .Host_Stop
			}
		}

		l.token_start = l.pos

		if b == '"' || b == '\'' {
			return _read_jsx_string_literal(l, b)
		}

		if single := SINGLE_BYTE_TOKENS[b]; single != .Eof {
			if intrinsics.unlikely(l.opts.host_stops != {}) {
				_update_host_brace_depth(l, single)
			}
			l.pos += 1
			return single
		}

		kind := BYTE_HANDLERS[b](l)
		if kind != .Skip {
			return kind
		}
	}
}

// Read a JSX attribute string literal delimited by `"` or `'`.
// JSX strings have NO backslash escape sequences and permit raw line breaks inside quotes.
@(private = "file", require_results)
_read_jsx_string_literal :: proc "contextless" (l: ^Lexer, delimiter: u8) -> Token_Kind {
	after_open := l.pos + 1
	rel := _find_byte_simd(l.bytes[after_open:], delimiter)
	if rel >= 0 {
		l.pos = after_open + u32(rel) + 1
		return .Str
	}

	l.pos = u32(len(l.bytes))
	_emit_error(l, diag.DIAG_L_UNTERMINATED_STRING, "unterminated_jsx_string", l.token_start, l.pos)
	return .Eof
}

@(private = "file", require_results)
_continue_lex_jsx_identifier_at_dash :: #force_no_inline proc "contextless" (
	l: ^Lexer,
	start_tok: Token,
) -> Token #no_bounds_check {
	l.token_start = start_tok.start - l.base_offset
	if .Escaped in start_tok.flags {
		l.pending += {.Escaped}
	}
	l.pos += 1 // consume `-`

	bytes := l.bytes
	n := u32(len(bytes))
	pos := l.pos
	for pos < n {
		b := bytes[pos]
		if ASCII_JSX_ID_CONTINUE[b] != 0 {
			pos += 1
			continue
		}
		if intrinsics.unlikely(b >= 0x80) {
			r, width := utf8.decode_rune(bytes[pos:])
			if width > 0 && (r == '-' || syntax.is_id_continue(r)) {
				pos += u32(width)
				continue
			}
		}
		break
	}
	l.pos = pos
	if intrinsics.likely(l.fast_flags == {} && l.pending == {}) {
		return Token{start = start_tok.start, end = pos, flags = start_tok.flags, kind = .Ident}
	}
	return _finish_next_retokenized(l, .Ident)
}
