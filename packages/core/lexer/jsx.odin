#+vet explicit-allocators
package lexer

import "base:intrinsics"
import "core:simd"
import "core:unicode/utf8"
import "mimir:diag"
import "mimir:syntax"

// Stateless parser-driven JSX lexer transitions (zero modal fields on Lexer).

// Lex the next JSX child token without skipping whitespace or comments.
// Emits `.L_Angle` (`<`), `.L_Curly` (`{`), `.JSX_Text`, or `.Eof`.
// Reports DIAG_P_JSX_UNEXPECTED_TEXT_CHAR on unescaped `>` or `}` in JSX text.
@(require_results)
next_jsx_child :: proc(l: ^Lexer) -> Token {
	trivia_clear_annotations(&l.trivia)
	l.token_start = l.pos
	kind := _read_jsx_child(l)
	return _finish_next_push(l, kind)
}

// Lex the next token after `=` in a JSX attribute.
// Skips normal whitespace/comments; if the next non-trivia byte is `"` or `'`, reads a raw
// JSX string literal (no backslash escapes, raw newlines allowed); otherwise lexes a normal token.
@(require_results)
next_jsx_attribute_value :: proc(l: ^Lexer) -> Token {
	trivia_clear_annotations(&l.trivia)
	kind := _read_next_jsx_attribute_value(l)
	return _finish_next_push(l, kind)
}

// Continue lexing a JSX identifier if the byte immediately after `start_tok` is `-`
// (no whitespace or comment between identifier parts, e.g. `data-test-id` or `<my-element>`).
// Returns `(start_tok, false)` on the 99% fast path when the next byte is not `-`.
@(require_results)
continue_lex_jsx_identifier :: #force_inline proc(
	l: ^Lexer,
	start_tok: Token,
) -> (
	tok: Token,
	contains_dash: bool,
) {
	if intrinsics.likely(l.pos >= u32(len(l.bytes)) || l.bytes[l.pos] != '-') {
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

@(private = "file", require_results)
_read_jsx_child :: proc(l: ^Lexer) -> Token_Kind {
	n := u32(len(l.bytes))
	if l.pos >= n {
		return .Eof
	}

	b := l.bytes[l.pos]
	if b == '<' {
		l.pos += 1
		return .L_Angle
	}
	if b == '{' {
		l.pos += 1
		return .L_Curly
	}

	hit_pos, hit_byte, found := _scan_jsx_child_end(l.bytes, l.pos)
	if !found {
		l.pos = n
		return .Eof
	}

	l.pos = hit_pos
	if intrinsics.likely(hit_byte == '<' || hit_byte == '{') {
		return .JSX_Text
	}
	return _unexpected_jsx_text_char(l, hit_pos, hit_byte)
}

@(private = "file", cold, require_results)
_unexpected_jsx_text_char :: proc(l: ^Lexer, hit_pos: u32, hit_byte: u8) -> Token_Kind {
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

// Scan forward in `bytes[start:]` until `<`, `{`, `>`, or `}` using 16-byte SIMD chunks.
@(private = "file", require_results)
_scan_jsx_child_end :: proc "contextless" (
	bytes: []u8,
	start: u32,
) -> (
	pos: u32,
	hit: u8,
	found: bool,
) #no_bounds_check {
	n := len(bytes)
	i := int(start)
	raw := raw_data(bytes)

	if i + 16 <= n {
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

@(private = "file", require_results)
_read_next_jsx_attribute_value :: proc(l: ^Lexer) -> Token_Kind {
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
_read_jsx_string_literal :: proc(l: ^Lexer, delimiter: u8) -> Token_Kind {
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
_continue_lex_jsx_identifier_at_dash :: #force_no_inline proc(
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
	return _finish_next_retokenized(l, .Ident)
}
