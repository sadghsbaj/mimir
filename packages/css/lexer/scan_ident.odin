#+vet explicit-allocators
package css_lexer

import "core:unicode/utf8"
import css_syntax "mimir_css:syntax"

// Token.aux value on Token_Kind.Function when the function name is a <dashed-ident> (e.g., `--my-fn(`).
FUNC_AUX_DASHED :: u16(1)

// Return true iff tok is a .Function token whose name starts with `--` (CSS Custom Function).
@(require_results)
token_is_dashed_function :: #force_inline proc "contextless" (tok: css_syntax.Token) -> bool {
	return tok.kind == .Function && tok.aux == FUNC_AUX_DASHED
}

// Return true iff r is a CSS Syntax L3 non-ASCII ident code point.
@(require_results)
is_css_non_ascii_ident_rune :: proc "contextless" (r: rune) -> bool {
	if r < 0x80 {
		return false
	}
	if r >= 0x10000 {
		return true
	}
	if r >= 0x3001 && r <= 0xD7FF {
		return true
	}
	if r >= 0xC0 && r <= 0x1FFF {
		return r != 0xD7 && r != 0xF7 && r != 0x37E
	}
	if r == 0xB7 || r == 0x200C || r == 0x200D || r == 0x203F || r == 0x2040 {
		return true
	}
	if r >= 0x2070 && r <= 0x218F {
		return true
	}
	if r >= 0x2C00 && r <= 0x2FEF {
		return true
	}
	if r >= 0xF900 && r <= 0xFDCF {
		return true
	}
	if r >= 0xFDF0 && r <= 0xFFFD {
		return true
	}
	return false
}

// Return true iff bytes[pos:] starts a valid CSS escape (CSS Syntax L3 §4.3.8: '\' not followed by newline).
@(require_results)
is_valid_escape_at :: #force_inline proc "contextless" (bytes: []u8, pos: u32) -> bool {
	n := u32(len(bytes))
	if pos >= n || bytes[pos] != '\\' {
		return false
	}
	if pos + 1 >= n {
		// Per CSS Syntax L3 §4.3.8, EOF is not a newline; valid escape decodes to U+FFFD with parse error.
		return true
	}
	return !CSS_NEWLINE_LUT[bytes[pos + 1]]
}

// Return true iff bytes[pos:] starts a CSS identifier sequence (CSS Syntax L3 §4.3.9).
@(require_results)
is_ident_start_at :: proc "contextless" (bytes: []u8, pos: u32) -> bool {
	n := u32(len(bytes))
	if pos >= n {
		return false
	}
	b := bytes[pos]
	if ASCII_IDENT_START_LUT[b] {
		return true
	}
	if b == '-' {
		if pos + 1 >= n {
			return false
		}
		b1 := bytes[pos + 1]
		if b1 == '-' || ASCII_IDENT_START_LUT[b1] {
			return true
		}
		if b1 == '\\' {
			return is_valid_escape_at(bytes, pos + 1)
		}
		if b1 >= 0x80 {
			r, w := utf8.decode_rune_in_bytes(bytes[pos + 1:])
			return w > 0 && is_css_non_ascii_ident_rune(r)
		}
		return false
	}
	if b == '\\' {
		return is_valid_escape_at(bytes, pos)
	}
	if b >= 0x80 {
		r, w := utf8.decode_rune_in_bytes(bytes[pos:])
		return w > 0 && is_css_non_ascii_ident_rune(r)
	}
	return false
}

// Return true iff bytes[pos:] starts an ident code point or valid escape (used for #hash tokens).
@(require_results)
is_ident_char_or_escape_at :: proc "contextless" (bytes: []u8, pos: u32) -> bool {
	n := u32(len(bytes))
	if pos >= n {
		return false
	}
	b := bytes[pos]
	if ASCII_IDENT_CHAR_LUT[b] {
		return true
	}
	if b == '\\' {
		return is_valid_escape_at(bytes, pos)
	}
	if b >= 0x80 {
		r, w := utf8.decode_rune_in_bytes(bytes[pos:])
		return w > 0 && is_css_non_ascii_ident_rune(r)
	}
	return false
}

// Consume one CSS escape sequence starting at pos (where bytes[pos] == '\\' and is_valid_escape_at is true).
// Returns the byte offset immediately after the escape and whether it hit EOF right after '\'.
@(private, require_results)
_consume_escape_raw :: proc "contextless" (
	bytes: []u8,
	pos: u32,
) -> (
	next_pos: u32,
	hit_eof: bool,
	has_non_ascii: bool,
) {
	n := u32(len(bytes))
	i := pos + 1
	if i >= n {
		return n, true, false
	}

	b := bytes[i]
	if _, is_hex := _hex_digit_value(b); is_hex {
		i += 1
		count := 1
		for count < 6 && i < n {
			if _, ok := _hex_digit_value(bytes[i]); !ok {
				break
			}
			i += 1
			count += 1
		}
		if i < n && CSS_WHITESPACE_LUT[bytes[i]] {
			if bytes[i] == '\r' && i + 1 < n && bytes[i + 1] == '\n' {
				i += 2
			} else {
				i += 1
			}
		}
		return i, false, false
	}

	if b < 0x80 {
		return i + 1, false, false
	}

	_, w := utf8.decode_rune_in_bytes(bytes[i:])
	return i + u32(max(w, 1)), false, true
}

// Scan a CSS identifier sequence starting at start (CSS Syntax L3 §4.3.10).
// When allow_slash is true, '/' is included (for Tailwind utility names like `w/2`).
@(private, require_results)
_scan_ident_sequence :: proc "contextless" (
	bytes: []u8,
	start: u32,
	allow_slash := false,
) -> (
	end: u32,
	flags: css_syntax.Token_Flags,
	has_eof_escape: bool,
) {
	n := u32(len(bytes))
	pos := scan_ident_ascii_simd(bytes, start)
	if pos >= n {
		return pos, {}, false
	}
	b := bytes[pos]
	if !allow_slash && b != '\\' && b < 0x80 {
		return pos, {}, false
	}

	for pos < n {
		b = bytes[pos]
		if ASCII_IDENT_CHAR_LUT[b] {
			pos = scan_ident_ascii_simd(bytes, pos)
			continue
		}
		if allow_slash && b == '/' {
			pos += 1
			continue
		}
		if b == '\\' {
			if !is_valid_escape_at(bytes, pos) {
				break
			}
			flags += {.Escaped}
			next_pos, eof_esc, non_ascii := _consume_escape_raw(bytes, pos)
			if eof_esc {
				has_eof_escape = true
			}
			if non_ascii {
				flags += {.Has_Non_Ascii}
			}
			pos = next_pos
			continue
		}
		if b >= 0x80 {
			r, w := utf8.decode_rune_in_bytes(bytes[pos:])
			if w > 0 && is_css_non_ascii_ident_rune(r) {
				flags += {.Has_Non_Ascii}
				pos += u32(w)
				continue
			}
		}
		break
	}

	return pos, flags, has_eof_escape
}

// Scan an ident-like token starting at start (CSS Syntax L3 §4.3.4):
// produces .Ident, .Dashed_Ident, .Function (aux = FUNC_AUX_DASHED for `--name(`), .Url, or .Bad_Url.
@(private, require_results)
_scan_ident_like_token :: proc(
	l: ^Lexer,
	start: u32,
) -> (
	kind: css_syntax.Token_Kind,
	end: u32,
	extra_flags: css_syntax.Token_Flags,
	aux: u16,
) {
	bytes := l.bytes
	n := u32(len(bytes))
	ident_end, ident_flags, has_eof_escape := _scan_ident_sequence(bytes, start)
	if has_eof_escape {
		_emit_error(l, css_syntax.DIAG_C_INVALID_ESCAPE, "invalid_escape", ident_end - 1, ident_end)
	}

	escaped := .Escaped in ident_flags

	if ident_end < n && bytes[ident_end] == '(' {
		if _ident_is_ascii_url(bytes, start, ident_end, escaped) {
			// Peek past CSS whitespace after `url(`.
			ws_end, _ := scan_whitespace_simd(bytes, ident_end + 1)
			if ws_end < n {
				b := bytes[ws_end]
				if b == '"' || b == '\'' {
					return .Function, ident_end + 1, ident_flags, 0
				}
				if css_syntax.css_options_has_dialect(l.opts.source_opts, .Html_Quote_Entities) && b == '&' {
					if _, _, is_ent := match_html_quote_entity(bytes, ws_end); is_ent {
						return .Function, ident_end + 1, ident_flags, 0
					}
				}
			}
			return _scan_unquoted_url(l, start, ws_end, ident_flags)
		}

		fn_aux: u16 = FUNC_AUX_DASHED if _ident_is_dashed(bytes, start, ident_end, escaped) else 0
		return .Function, ident_end + 1, ident_flags, fn_aux
	}

	if _ident_is_dashed(bytes, start, ident_end, escaped) {
		return .Dashed_Ident, ident_end, ident_flags, 0
	}
	return .Ident, ident_end, ident_flags, 0
}

// Scan an unquoted CSS url(...) token body starting at body_start (after `url(` and leading whitespace).
// Implements CSS Syntax L3 §4.3.6 and §4.3.14 (bad-url remnants).
@(private = "file", require_results)
_scan_unquoted_url :: proc(
	l: ^Lexer,
	url_start: u32,
	body_start: u32,
	initial_flags: css_syntax.Token_Flags,
) -> (
	kind: css_syntax.Token_Kind,
	end: u32,
	extra_flags: css_syntax.Token_Flags,
	aux: u16,
) {
	bytes := l.bytes
	n := u32(len(bytes))
	pos := body_start
	flags := initial_flags

	for pos < n {
		b := bytes[pos]
		if b == ')' {
			return .Url, pos + 1, flags, 0
		}

		if CSS_WHITESPACE_LUT[b] {
			ws_end, _ := scan_whitespace_simd(bytes, pos)
			if ws_end >= n {
				_emit_error(l, css_syntax.DIAG_C_BAD_URL, "unterminated_url", url_start, n)
				return .Bad_Url, n, flags, 0
			}
			if bytes[ws_end] == ')' {
				return .Url, ws_end + 1, flags, 0
			}
			rem_end, rem_flags := _consume_bad_url_remnants(bytes, ws_end)
			_emit_error(l, css_syntax.DIAG_C_BAD_URL, "bad_url", url_start, rem_end)
			return .Bad_Url, rem_end, flags | rem_flags, 0
		}

		if b == '"' || b == '\'' || b == '(' || _is_non_printable_url_byte(b) {
			rem_end, rem_flags := _consume_bad_url_remnants(bytes, pos + 1)
			_emit_error(l, css_syntax.DIAG_C_BAD_URL, "bad_url", url_start, rem_end)
			return .Bad_Url, rem_end, flags | rem_flags, 0
		}

		if b == '\\' {
			if is_valid_escape_at(bytes, pos) {
				flags += {.Escaped}
				next_pos, eof_esc, non_ascii := _consume_escape_raw(bytes, pos)
				if non_ascii {
					flags += {.Has_Non_Ascii}
				}
				if eof_esc {
					_emit_error(l, css_syntax.DIAG_C_BAD_URL, "unterminated_url", url_start, next_pos)
					return .Bad_Url, next_pos, flags, 0
				}
				pos = next_pos
				continue
			}
			rem_end, rem_flags := _consume_bad_url_remnants(bytes, pos + 1)
			_emit_error(l, css_syntax.DIAG_C_BAD_URL, "bad_url", url_start, rem_end)
			return .Bad_Url, rem_end, flags | rem_flags, 0
		}

		if b >= 0x80 {
			flags += {.Has_Non_Ascii}
			_, w := utf8.decode_rune_in_bytes(bytes[pos:])
			pos += u32(max(w, 1))
			continue
		}

		pos += 1
	}

	_emit_error(l, css_syntax.DIAG_C_BAD_URL, "unterminated_url", url_start, n)
	return .Bad_Url, n, flags, 0
}

// Consume remnants of a bad URL until unescaped ')' or EOF (CSS Syntax L3 §4.3.14).
@(private = "file", require_results)
_consume_bad_url_remnants :: proc "contextless" (
	bytes: []u8,
	start: u32,
) -> (
	end: u32,
	flags: css_syntax.Token_Flags,
) {
	n := u32(len(bytes))
	pos := start
	for pos < n {
		b := bytes[pos]
		if b == ')' {
			return pos + 1, flags
		}
		if b == '\\' && is_valid_escape_at(bytes, pos) {
			flags += {.Escaped}
			next_pos, _, non_ascii := _consume_escape_raw(bytes, pos)
			if non_ascii {
				flags += {.Has_Non_Ascii}
			}
			pos = next_pos
			continue
		}
		if b >= 0x80 {
			flags += {.Has_Non_Ascii}
			_, w := utf8.decode_rune_in_bytes(bytes[pos:])
			pos += u32(max(w, 1))
			continue
		}
		pos += 1
	}
	return n, flags
}

// Return true iff b is a CSS Syntax L3 §4.2 non-printable code point (0x00..=0x08, 0x0B, 0x0E..=0x1F, 0x7F).
@(private = "file", require_results)
_is_non_printable_url_byte :: #force_inline proc "contextless" (b: u8) -> bool {
	return b <= 0x08 || b == 0x0B || (b >= 0x0E && b <= 0x1F) || b == 0x7F
}

// Decode one code point from a CSS identifier slice without allocating (for short prefix/keyword checks).
@(private = "file", require_results)
_decode_next_ident_cp :: proc "contextless" (
	bytes: []u8,
	pos, end: u32,
) -> (
	cp: rune,
	next_pos: u32,
	ok: bool,
) {
	if pos >= end {
		return 0, pos, false
	}
	b := bytes[pos]
	if b != '\\' {
		if b < 0x80 {
			return rune(b), pos + 1, true
		}
		r, w := utf8.decode_rune_in_bytes(bytes[pos:end])
		return r, pos + u32(max(w, 1)), true
	}

	i := pos + 1
	if i >= end {
		return utf8.RUNE_ERROR, end, true
	}
	next := bytes[i]
	if d0, is_hex := _hex_digit_value(next); is_hex {
		val := u32(d0)
		i += 1
		count := 1
		for count < 6 && i < end {
			d, is_h := _hex_digit_value(bytes[i])
			if !is_h {
				break
			}
			val = (val << 4) | u32(d)
			i += 1
			count += 1
		}
		if i < end && CSS_WHITESPACE_LUT[bytes[i]] {
			if bytes[i] == '\r' && i + 1 < end && bytes[i + 1] == '\n' {
				i += 2
			} else {
				i += 1
			}
		}
		if val == 0 || val > 0x10FFFF || (val >= 0xD800 && val <= 0xDFFF) {
			return utf8.RUNE_ERROR, i, true
		}
		return rune(val), i, true
	}
	if next < 0x80 {
		return rune(next), i + 1, true
	}
	r, w := utf8.decode_rune_in_bytes(bytes[i:end])
	return r, i + u32(max(w, 1)), true
}

// Return true iff the decoded identifier in bytes[start:end] starts with `--` (CSS <dashed-ident>).
@(private, require_results)
_ident_is_dashed :: proc "contextless" (bytes: []u8, start, end: u32, escaped: bool) -> bool {
	if !escaped {
		return end - start >= 2 && bytes[start] == '-' && bytes[start + 1] == '-'
	}
	c0, p1, ok0 := _decode_next_ident_cp(bytes, start, end)
	if !ok0 || c0 != '-' {
		return false
	}
	c1, _, ok1 := _decode_next_ident_cp(bytes, p1, end)
	return ok1 && c1 == '-'
}

// Return true iff the decoded identifier in bytes[start:end] equals "url" ASCII case-insensitively.
@(private = "file", require_results)
_ident_is_ascii_url :: proc "contextless" (bytes: []u8, start, end: u32, escaped: bool) -> bool {
	if !escaped {
		if end - start != 3 {
			return false
		}
		return (bytes[start] | 0x20) == 'u' &&
			(bytes[start + 1] | 0x20) == 'r' &&
			(bytes[start + 2] | 0x20) == 'l'
	}
	c0, p1, ok0 := _decode_next_ident_cp(bytes, start, end)
	if !ok0 || (c0 != 'u' && c0 != 'U') {
		return false
	}
	c1, p2, ok1 := _decode_next_ident_cp(bytes, p1, end)
	if !ok1 || (c1 != 'r' && c1 != 'R') {
		return false
	}
	c2, p3, ok2 := _decode_next_ident_cp(bytes, p2, end)
	return ok2 && (c2 == 'l' || c2 == 'L') && p3 == end
}
