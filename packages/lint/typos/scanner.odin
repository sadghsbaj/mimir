#+vet explicit-allocators
package lint_typos

import "base:intrinsics"
import "core:simd"

// Maximum line length scanned; longer lines are treated as minified/generated code and skipped.
MAX_TYPOS_LINE_LEN :: 500

// Single-pass ASCII character-class flags (P5 dense @(rodata) 256-byte LUT).
@(private = "file")
_CF_LOWER :: u8(1 << 0)
@(private = "file")
_CF_UPPER :: u8(1 << 1)
@(private = "file")
_CF_DIGIT :: u8(1 << 2)
@(private = "file")
_CF_HEX :: u8(1 << 3)
@(private = "file")
_CF_IDENT :: u8(1 << 4)
@(private = "file")
_CF_SPACE :: u8(1 << 5)
@(private = "file")
_CF_URL_STOP :: u8(1 << 6)
@(private = "file")
_CF_B64 :: u8(1 << 7)

@(private = "file")
_CF_ALPHA :: _CF_LOWER | _CF_UPPER

@(private = "file")
@(rodata)
_CHAR_FLAGS := [256]u8{
	' ' = _CF_SPACE | _CF_URL_STOP,
	'\t' = _CF_SPACE | _CF_URL_STOP,
	'\r' = _CF_SPACE | _CF_URL_STOP,
	'\n' = _CF_SPACE | _CF_URL_STOP,
	'"' = _CF_URL_STOP,
	'\'' = _CF_URL_STOP,
	'`' = _CF_URL_STOP,
	'<' = _CF_URL_STOP,
	'>' = _CF_URL_STOP,
	'(' = _CF_URL_STOP,
	')' = _CF_URL_STOP,
	'[' = _CF_URL_STOP,
	']' = _CF_URL_STOP,
	'{' = _CF_URL_STOP,
	'}' = _CF_URL_STOP,
	',' = _CF_URL_STOP,
	';' = _CF_URL_STOP,
	'\\' = _CF_URL_STOP,
	'+' = _CF_B64,
	'/' = _CF_B64,
	'=' = _CF_B64,
	'_' = _CF_IDENT,
	'$' = _CF_IDENT,
	'0' ..= '9' = _CF_DIGIT | _CF_HEX | _CF_IDENT | _CF_B64,
	'A' ..= 'F' = _CF_UPPER | _CF_HEX | _CF_IDENT | _CF_B64,
	'G' ..= 'Z' = _CF_UPPER | _CF_IDENT | _CF_B64,
	'a' ..= 'f' = _CF_LOWER | _CF_HEX | _CF_IDENT | _CF_B64,
	'g' ..= 'z' = _CF_LOWER | _CF_IDENT | _CF_B64,
}

@(private = "package")
_scan_dialect :: proc(s: ^_Scanner, dialect: Source_Dialect) {
	n := len(s.src)
	switch dialect {
	case .JS, .TS:
		_scan_js_ts(s, 0, n, false)
	case .JSX, .TSX:
		_scan_js_ts(s, 0, n, true)
	case .HTML, .Svelte, .Astro:
		_scan_markup(s, dialect)
	case .CSS:
		_scan_css(s, 0, n)
	case .Markdown:
		_scan_markdown(s)
	case .JSON:
		_scan_json(s, 0, n)
	case .TOML:
		_scan_toml(s, 0, n)
	case .YAML:
		_scan_yaml(s, 0, n)
	case .XML:
		_scan_xml(s)
	case .Plain:
		_scan_text_range(s, 0, n, .Safe, false, false)
	}
}

@(private = "file")
_typos_simd_any :: #force_inline proc "contextless" (v: simd.u8x16) -> bool {
	when ODIN_ARCH == .arm64 {
		return simd.reduce_max(v) != 0
	} else {
		return transmute(u16)simd.extract_msbs(v) != 0
	}
}

// --- Cached O(1) minified-line detector (> 500 bytes) ---

@(private = "file")
_is_line_too_long :: #force_inline proc "contextless" (s: ^_Scanner, pos: int) -> bool {
	if pos >= s.line_start && pos < s.line_end {
		return s.line_too_long
	}
	return _refresh_line_bounds(s, pos)
}

@(private = "file")
_refresh_line_bounds :: proc "contextless" (s: ^_Scanner, pos: int) -> bool {
	src := s.src
	n := len(src)
	ls := pos
	if pos == s.line_end {
		ls = pos
	} else {
		for ls > 0 {
			#no_bounds_check if src[ls - 1] == '\n' {
				break
			}
			ls -= 1
		}
	}
	le := pos
	for le < n {
		#no_bounds_check b := src[le]
		le += 1
		if b == '\n' {
			break
		}
	}
	content_len := le - ls
	if content_len > 0 {
		#no_bounds_check if src[ls + content_len - 1] == '\n' {
			content_len -= 1
		}
	}
	if content_len > 0 {
		#no_bounds_check if src[ls + content_len - 1] == '\r' {
			content_len -= 1
		}
	}
	s.line_start = ls
	s.line_end = le
	s.line_too_long = content_len > MAX_TYPOS_LINE_LEN
	return s.line_too_long
}

// --- Identifier sub-word splitter & checker ---

// Split an ASCII identifier / kebab-case / CamelCase / snake_case / acronym run into exact sub-words
// and check each against the dictionary.
@(private = "file")
_check_identifier_run :: proc(s: ^_Scanner, id_start, id_end: int, fix_mode: _Fix_Mode) {
	if s.stopped || id_end - id_start < MIN_TYPO_LEN {
		return
	}
	if _is_line_too_long(s, id_start) {
		return
	}

	src := s.src
	lower_buf: [32]u8 = ---
	i := id_start

	for i < id_end {
		// Skip delimiters: '_', '-', '$', digits, or anything non-ASCII-alpha.
		#no_bounds_check f := _CHAR_FLAGS[src[i]]
		if (f & _CF_ALPHA) == 0 {
			i += 1
			continue
		}

		w_start := i
		is_all_lower := false
		if (f & _CF_UPPER) != 0 {
			// Uppercase start: either TitleCase (`Lenght`), ALL_UPPER (`LENGHT`),
			// or Acronym + TitleCase (`XMLHttp`, `HTMLDocuemnt`).
			i += 1
			if i < id_end {
				#no_bounds_check f1 := _CHAR_FLAGS[src[i]]
				if (f1 & _CF_UPPER) != 0 {
					// Run of uppercase letters.
					for i < id_end {
						#no_bounds_check fi := _CHAR_FLAGS[src[i]]
						if (fi & _CF_UPPER) == 0 {
							break
						}
						i += 1
					}
					// If immediately followed by a lowercase letter, the last uppercase letter
					// starts the next TitleCase word (e.g., XML|Http, HTML|Docuemnt).
					if i < id_end {
						#no_bounds_check next_f := _CHAR_FLAGS[src[i]]
						if (next_f & _CF_LOWER) != 0 {
							i -= 1
						}
					}
				} else if (f1 & _CF_LOWER) != 0 {
					// TitleCase word: consume trailing lowercase letters.
					for i < id_end {
						#no_bounds_check fi := _CHAR_FLAGS[src[i]]
						if (fi & _CF_LOWER) == 0 {
							break
						}
						i += 1
					}
				}
			}
		} else {
			// Lowercase start: consume all contiguous lowercase letters (zero-copy lookup).
			is_all_lower = true
			i += 1
			for i < id_end {
				#no_bounds_check fi := _CHAR_FLAGS[src[i]]
				if (fi & _CF_LOWER) == 0 {
					break
				}
				i += 1
			}
		}

		w_len := i - w_start
		if w_len < MIN_TYPO_LEN || w_len > MAX_TYPO_LEN {
			continue
		}

		word_lower: string
		if is_all_lower {
			word_lower = src[w_start:i]
		} else {
			// Fast ASCII lowercase fold (every byte in [w_start, i) is guaranteed A-Z or a-z).
			for k in 0 ..< w_len {
				#no_bounds_check lower_buf[k] = src[w_start + k] | 0x20
			}
			word_lower = string(lower_buf[:w_len])
		}
		if correction, found := lookup_typo(word_lower); found {
			_emit_typo(s, w_start, i, id_start, id_end, correction, fix_mode)
			if s.stopped {
				return
			}
		}
	}
}

// --- Prose / comment / string text scanner with zero-FP skip rules ---

@(private = "file")
_scan_text_range :: proc(
	s: ^_Scanner,
	start, end: int,
	fix_mode: _Fix_Mode,
	has_escapes: bool,
	skip_entities: bool,
) {
	if s.stopped || start >= end {
		return
	}
	src := s.src
	i := start
	lower_buf: [32]u8 = ---

	// Ensure initial line bounds are populated once before entering the byte loop.
	if _is_line_too_long(s, i) {
		i = min(end, s.line_end)
	}

	for i < end {
		if i >= s.line_end {
			if _is_line_too_long(s, i) {
				i = min(end, s.line_end)
				continue
			}
		}
		#no_bounds_check b := src[i]

		if b == '\n' {
			i += 1
			continue
		}

		if has_escapes && b == '\\' {
			i = _skip_escape(src, i, end)
			continue
		}

		if skip_entities && b == '&' {
			next_i, matched := _try_skip_entity(src, i, end)
			if matched {
				i = next_i
				continue
			}
			i += 1
			continue
		}

		// CSS hex colors: #RGB, #RGBA, #RRGGBB, #RRGGBBAA
		if b == '#' {
			next_i, matched := _try_skip_css_hex_color(src, i, end)
			if matched {
				i = next_i
				continue
			}
			i += 1
			continue
		}

		// Non-ASCII UTF-8 bytes
		if b >= 0x80 {
			if _is_utf8_punct(src, i, end) {
				i += 3
				continue
			}
			// Non-ASCII letter/symbol: skip whole contiguous non-ASCII/ASCII word so accented
			// words like `für` or `résumé` never split into bogus ASCII fragments.
			i = _skip_non_ascii_word(src, i, end)
			continue
		}

		#no_bounds_check f := _CHAR_FLAGS[b]
		if (f & (_CF_ALPHA | _CF_DIGIT | _CF_IDENT)) == 0 {
			i += 1
			continue
		}

		// Fast single-pass path for plain prose words (`[a-z]+` or TitleCase `[A-Z][a-z]+`)
		// terminated by whitespace or URL-stop punctuation (cannot be URL, email, UUID, or hash).
		if (f & _CF_ALPHA) != 0 {
			j := i + 1
			for j < end {
				#no_bounds_check fj := _CHAR_FLAGS[src[j]]
				if (fj & _CF_LOWER) == 0 {
					break
				}
				j += 1
			}
			w_len := j - i
			if w_len < 16 {
				clean_end := j == end
				if !clean_end {
					#no_bounds_check next_b := src[j]
					if next_b < 0x80 {
						#no_bounds_check next_f := _CHAR_FLAGS[next_b]
						if (next_f & _CF_URL_STOP) != 0 {
							clean_end = true
						} else if (next_b == '.' || next_b == ':' || next_b == '!' || next_b == '?') {
							// Punctuation followed by EOF or whitespace/URL-stop (e.g. "word." or "Note:")
							if j + 1 == end {
								clean_end = true
							} else {
								#no_bounds_check after_b := src[j + 1]
								if after_b < 0x80 && (_CHAR_FLAGS[after_b] & _CF_URL_STOP) != 0 {
									clean_end = true
								}
							}
						}
					}
				}
				if clean_end {
					if w_len >= MIN_TYPO_LEN {
						word_lower: string
						if (f & _CF_LOWER) != 0 {
							word_lower = src[i:j]
						} else {
							#no_bounds_check lower_buf[0] = b | 0x20
							for k in 1 ..< w_len {
								#no_bounds_check lower_buf[k] = src[i + k]
							}
							word_lower = string(lower_buf[:w_len])
						}
						if correction, found := lookup_typo(word_lower); found {
							_emit_typo(s, i, j, i, j, correction, fix_mode)
							if s.stopped {
								return
							}
						}
					}
					i = j
					continue
				}
			}
		}

		// Known URL schemes (http://, https://, ftp://, mailto:, file://, ws://, wss://, data:, www.)
		if _is_url_prefix(src, i, end) {
			i = _skip_url_token(src, i, end, has_escapes)
			continue
		}

		// Hex literal: 0x[0-9a-fA-F_]+
		if b == '0' && i + 2 < end {
			#no_bounds_check b1 := src[i + 1]
			#no_bounds_check b2 := src[i + 2]
			if (b1 == 'x' || b1 == 'X') && (_CHAR_FLAGS[b2] & _CF_HEX) != 0 {
				i += 3
				for i < end {
					#no_bounds_check c := src[i]
					if (_CHAR_FLAGS[c] & _CF_HEX) != 0 || c == '_' {
						i += 1
					} else {
						break
					}
				}
				continue
			}
		}

		// UUID: 8-4-4-4-12 hex digits
		if i + 36 <= end && _is_uuid_at(src, i, start, end) {
			i += 36
			continue
		}

		// Inspect contiguous URL/email/base64-like token boundaries before splitting words.
		tok_start := i
		has_scheme_sep := false
		has_at := false
		has_dot_after_at := false
		has_non_ascii_letter := false
		j := i

		for j < end {
			#no_bounds_check c := src[j]
			if c >= 0x80 {
				if _is_utf8_punct(src, j, end) {
					break
				}
				has_non_ascii_letter = true
				j += 1
				continue
			}
			if (_CHAR_FLAGS[c] & _CF_URL_STOP) != 0 {
				break
			}
			if c == ':' && j + 2 < end {
				#no_bounds_check c1 := src[j + 1]
				#no_bounds_check c2 := src[j + 2]
				if c1 == '/' && c2 == '/' {
					has_scheme_sep = true
				}
			} else if c == '@' && j > tok_start {
				has_at = true
			} else if c == '.' && has_at {
				has_dot_after_at = true
			}
			j += 1
		}

		// Custom-scheme URL (`foo://...`) or email (`user@domain.tld`) -> skip entire token.
		if has_scheme_sep || (has_at && has_dot_after_at) {
			i = j
			continue
		}

		// Base64 or long hex hash blob inside token -> skip entire blob.
		if _is_hash_or_base64(src[tok_start:j]) {
			i = j
			continue
		}

		// Scan identifier sub-runs inside [tok_start, j), skipping any sub-run touching non-ASCII letters.
		if !has_non_ascii_letter {
			_scan_token_identifiers(s, tok_start, j, fix_mode)
		} else {
			_scan_token_skip_non_ascii(s, tok_start, j, fix_mode)
		}
		i = j
		if s.stopped {
			return
		}
	}
}

@(private = "file")
_scan_token_identifiers :: proc(s: ^_Scanner, start, end: int, fix_mode: _Fix_Mode) {
	src := s.src
	i := start
	for i < end {
		#no_bounds_check b := src[i]
		if (_CHAR_FLAGS[b] & (_CF_ALPHA | _CF_DIGIT | _CF_IDENT)) == 0 && b != '-' {
			i += 1
			continue
		}
		run_start := i
		for i < end {
			#no_bounds_check c := src[i]
			if (_CHAR_FLAGS[c] & (_CF_ALPHA | _CF_DIGIT | _CF_IDENT)) != 0 || c == '-' {
				i += 1
			} else {
				break
			}
		}
		// Skip sub-runs that are themselves hex hashes or base64 segments (e.g. `token=eyJ...`).
		if !_is_hash_or_base64(src[run_start:i]) {
			_check_identifier_run(s, run_start, i, fix_mode)
			if s.stopped {
				return
			}
		}
	}
}

@(private = "file")
_scan_token_skip_non_ascii :: proc(s: ^_Scanner, start, end: int, fix_mode: _Fix_Mode) {
	src := s.src
	i := start
	for i < end {
		#no_bounds_check b := src[i]
		if b >= 0x80 || (_CHAR_FLAGS[b] & (_CF_ALPHA | _CF_DIGIT | _CF_IDENT)) != 0 || b == '-' {
			run_start := i
			touched_non_ascii := false
			for i < end {
				#no_bounds_check c := src[i]
				if c >= 0x80 {
					if _is_utf8_punct(src, i, end) {
						break
					}
					touched_non_ascii = true
					i += 1
				} else if (_CHAR_FLAGS[c] & (_CF_ALPHA | _CF_DIGIT | _CF_IDENT)) != 0 || c == '-' {
					i += 1
				} else {
					break
				}
			}
			if !touched_non_ascii && !_is_hash_or_base64(src[run_start:i]) {
				_check_identifier_run(s, run_start, i, fix_mode)
				if s.stopped {
					return
				}
			}
		} else {
			i += 1
		}
	}
}

// --- Token skip helpers (contextless) ---

@(private = "file")
_skip_escape :: proc "contextless" (src: string, pos, end: int) -> int {
	i := pos + 1
	if i >= end {
		return end
	}
	#no_bounds_check esc := src[i]
	if esc == 'u' {
		i += 1
		if i < end && src[i] == '{' {
			i += 1
			limit := min(end, i + 10)
			for i < limit {
				#no_bounds_check c := src[i]
				i += 1
				if c == '}' {
					break
				}
			}
			return i
		}
		limit := min(end, i + 4)
		for i < limit {
			#no_bounds_check if (_CHAR_FLAGS[src[i]] & _CF_HEX) == 0 {
				break
			}
			i += 1
		}
		return i
	}
	if esc == 'x' {
		i += 1
		limit := min(end, i + 2)
		for i < limit {
			#no_bounds_check if (_CHAR_FLAGS[src[i]] & _CF_HEX) == 0 {
				break
			}
			i += 1
		}
		return i
	}
	if esc >= '0' && esc <= '7' {
		limit := min(end, i + 3)
		for i < limit {
			#no_bounds_check c := src[i]
			if c < '0' || c > '7' {
				break
			}
			i += 1
		}
		return i
	}
	return i + 1
}

@(private = "file")
_try_skip_entity :: proc "contextless" (src: string, pos, end: int) -> (int, bool) {
	i := pos + 1
	if i >= end {
		return pos, false
	}
	limit := min(end, pos + 32)
	#no_bounds_check first := src[i]
	if first == '#' {
		i += 1
		if i < limit && (src[i] == 'x' || src[i] == 'X') {
			i += 1
			dig_start := i
			for i < limit && (_CHAR_FLAGS[src[i]] & _CF_HEX) != 0 {
				i += 1
			}
			if i > dig_start && i < limit && src[i] == ';' {
				return i + 1, true
			}
			return pos, false
		}
		dig_start := i
		for i < limit && (_CHAR_FLAGS[src[i]] & _CF_DIGIT) != 0 {
			i += 1
		}
		if i > dig_start && i < limit && src[i] == ';' {
			return i + 1, true
		}
		return pos, false
	}
	if (_CHAR_FLAGS[first] & _CF_ALPHA) == 0 {
		return pos, false
	}
	i += 1
	for i < limit && (_CHAR_FLAGS[src[i]] & (_CF_ALPHA | _CF_DIGIT)) != 0 {
		i += 1
	}
	if i < limit && src[i] == ';' {
		return i + 1, true
	}
	return pos, false
}

@(private = "file")
_try_skip_css_hex_color :: proc "contextless" (src: string, pos, end: int) -> (int, bool) {
	i := pos + 1
	for i < end && i - pos - 1 <= 8 {
		#no_bounds_check if (_CHAR_FLAGS[src[i]] & _CF_HEX) == 0 {
			break
		}
		i += 1
	}
	hex_len := i - (pos + 1)
	if hex_len < 3 || hex_len > 8 {
		return pos, false
	}
	if i < end {
		#no_bounds_check if (_CHAR_FLAGS[src[i]] & (_CF_ALPHA | _CF_DIGIT | _CF_IDENT)) != 0 {
			return pos, false
		}
	}
	return i, true
}

@(private = "file")
_is_utf8_punct :: #force_inline proc "contextless" (src: string, pos, end: int) -> bool {
	// U+2000..U+203F (General Punctuation: smart quotes, en/em dashes, ellipsis, thin spaces)
	// UTF-8 encoding: 0xE2 0x80 0x80..0xBF
	if pos + 2 < end {
		#no_bounds_check return src[pos] == 0xE2 && src[pos + 1] == 0x80 && src[pos + 2] >= 0x80 && src[pos + 2] <= 0xBF
	}
	return false
}

@(private = "file")
_skip_non_ascii_word :: proc "contextless" (src: string, pos, end: int) -> int {
	i := pos
	for i < end {
		#no_bounds_check c := src[i]
		if c >= 0x80 {
			if _is_utf8_punct(src, i, end) {
				break
			}
			i += 1
		} else if (_CHAR_FLAGS[c] & (_CF_ALPHA | _CF_DIGIT)) != 0 {
			i += 1
		} else {
			break
		}
	}
	return i
}

@(private = "file")
_has_prefix_ci :: proc "contextless" (src: string, pos, end: int, lower_prefix: string) -> bool {
	plen := len(lower_prefix)
	if pos + plen > end {
		return false
	}
	for k in 0 ..< plen {
		#no_bounds_check c := src[pos + k]
		if c >= 'A' && c <= 'Z' {
			c += 32
		}
		#no_bounds_check if c != lower_prefix[k] {
			return false
		}
	}
	return true
}

@(private = "file")
_is_url_prefix :: proc "contextless" (src: string, pos, end: int) -> bool {
	#no_bounds_check c0 := src[pos]
	if c0 >= 'A' && c0 <= 'Z' {
		c0 += 32
	}
	switch c0 {
	case 'h':
		return _has_prefix_ci(src, pos, end, "https://") || _has_prefix_ci(src, pos, end, "http://")
	case 'f':
		return _has_prefix_ci(src, pos, end, "ftp://") || _has_prefix_ci(src, pos, end, "ftps://") || _has_prefix_ci(src, pos, end, "file://")
	case 'm':
		return _has_prefix_ci(src, pos, end, "mailto:")
	case 'w':
		return _has_prefix_ci(src, pos, end, "www.") || _has_prefix_ci(src, pos, end, "ws://") || _has_prefix_ci(src, pos, end, "wss://")
	case 'd':
		return _has_prefix_ci(src, pos, end, "data:")
	}
	return false
}

@(private = "file")
_skip_url_token :: proc "contextless" (src: string, pos, end: int, has_escapes: bool) -> int {
	i := pos
	for i < end {
		#no_bounds_check c := src[i]
		if has_escapes && c == '\\' {
			break
		}
		if (_CHAR_FLAGS[c] & _CF_URL_STOP) != 0 {
			break
		}
		i += 1
	}
	return i
}

@(private = "file")
_is_uuid_at :: proc "contextless" (src: string, pos, start, end: int) -> bool {
	if pos + 36 > end {
		return false
	}
	if pos > start {
		#no_bounds_check prev := src[pos - 1]
		if (_CHAR_FLAGS[prev] & (_CF_ALPHA | _CF_DIGIT)) != 0 {
			return false
		}
	}
	if pos + 36 < end {
		#no_bounds_check next := src[pos + 36]
		if (_CHAR_FLAGS[next] & (_CF_ALPHA | _CF_DIGIT)) != 0 {
			return false
		}
	}
	#no_bounds_check if src[pos + 8] != '-' || src[pos + 13] != '-' || src[pos + 18] != '-' || src[pos + 23] != '-' {
		return false
	}
	for k in 0 ..< 36 {
		if k == 8 || k == 13 || k == 18 || k == 23 {
			continue
		}
		#no_bounds_check if (_CHAR_FLAGS[src[pos + k]] & _CF_HEX) == 0 {
			return false
		}
	}
	return true
}

@(private = "file")
_is_hash_or_base64 :: proc "contextless" (tok: string) -> bool {
	n := len(tok)
	if n < 16 {
		return false
	}

	all_hex := true
	all_b64 := true
	has_digit := false
	has_lower := false
	has_upper := false
	has_b64_sym := false
	digit_switches := 0
	prev_digit := false

	for i in 0 ..< n {
		#no_bounds_check c := tok[i]
		f := _CHAR_FLAGS[c]
		if (f & _CF_HEX) == 0 {
			all_hex = false
		}
		if (f & _CF_B64) == 0 && c != '-' && c != '_' {
			all_b64 = false
		}
		is_dig := (f & _CF_DIGIT) != 0
		if is_dig {
			has_digit = true
		} else if (f & _CF_LOWER) != 0 {
			has_lower = true
		} else if (f & _CF_UPPER) != 0 {
			has_upper = true
		} else if c == '+' || c == '/' || c == '=' {
			has_b64_sym = true
		}
		if i > 0 && is_dig != prev_digit {
			digit_switches += 1
		}
		prev_digit = is_dig
	}

	// Hex digest / SHA / MD5 / commit hash (>= 16 hex chars with both digits and letters)
	if all_hex && has_digit && (has_lower || has_upper) {
		return true
	}

	// Base64 / JWT / high-entropy token (>= 20 chars with digits + mixed case or +/=)
	if n >= 20 && all_b64 {
		if has_b64_sym && (has_digit || (has_lower && has_upper)) {
			return true
		}
		if has_digit && has_lower && has_upper && digit_switches >= 2 {
			return true
		}
	}
	return false
}

// --- Dialect 1: JS / TS / JSX / TSX ---

@(private = "file")
_Js_Import_State :: enum u8 {
	None,
	Import,
	From,
	Require,
	Require_Dot,
	Require_Resolve,
	Call_Open,
}

@(private = "file")
_Tpl_Frame :: struct {
	depth:     int,
	skip_text: bool,
}

@(private = "file")
_scan_js_ts :: proc(s: ^_Scanner, start, end: int, is_jsx: bool) {
	src := s.src
	i := start
	imp_state := _Js_Import_State.None
	regex_allowed := true

	// Stack of brace depths & skip flags for nested `${ ... }` template interpolations.
	tpl_stack: [32]_Tpl_Frame = ---
	tpl_top := 0
	brace_depth := 0

	for i < end && !s.stopped {
		#no_bounds_check b := src[i]

		// Whitespace preserves import specifier state and regex_allowed.
		if (_CHAR_FLAGS[b] & _CF_SPACE) != 0 {
			i += 1
			for i < end {
				#no_bounds_check if (_CHAR_FLAGS[src[i]] & _CF_SPACE) == 0 {
					break
				}
				i += 1
			}
			continue
		}

		// Comments & regex / division
		if b == '/' {
			if i + 1 < end {
				#no_bounds_check b1 := src[i + 1]
				if b1 == '/' {
					// Line comment
					c_start := i + 2
					i += 2
					for i < end {
						#no_bounds_check if src[i] == '\n' {
							break
						}
						i += 1
					}
					// Skip TypeScript triple-slash `<reference ... />` directives.
					if !_is_ts_triple_slash_ref(src, c_start, i) {
						_scan_text_range(s, c_start, i, .Safe, false, false)
					}
					continue
				}
				if b1 == '*' {
					// Block comment
					c_start := i + 2
					i += 2
					for i + 1 < end {
						#no_bounds_check if src[i] == '*' && src[i + 1] == '/' {
							break
						}
						i += 1
					}
					c_end := i if i + 1 < end else end
					if i + 1 < end {
						i += 2
					} else {
						i = end
					}
					_scan_text_range(s, c_start, c_end, .Safe, false, false)
					continue
				}
			}
			// Regex literal vs division operator
			if regex_allowed {
				next_i, ok := _try_skip_js_regex(src, i, end)
				if ok {
					i = next_i
					imp_state = .None
					regex_allowed = false
					continue
				}
			}
			i += 1
			imp_state = .None
			regex_allowed = true
			continue
		}

		// String literals ('...' or "...")
		if b == '"' || b == '\'' {
			quote := b
			s_start := i + 1
			i += 1
			for i < end {
				#no_bounds_check c := src[i]
				if c == '\\' {
					i += 2
					continue
				}
				if c == quote || c == '\n' {
					break
				}
				i += 1
			}
			s_end := min(i, end)
			if i < end && src[i] == quote {
				i += 1
			}
			skip_specifier :=
				imp_state == .Import ||
				imp_state == .From ||
				imp_state == .Call_Open
			imp_state = .None
			regex_allowed = false
			if !skip_specifier {
				_scan_text_range(s, s_start, s_end, .None, true, is_jsx)
			}
			continue
		}

		// Template literals (`...${expr}...`)
		if b == '`' {
			skip_tpl := imp_state == .Call_Open
			imp_state = .None
			regex_allowed = false
			i = _scan_js_template_chunk(s, i + 1, end, &tpl_stack, &tpl_top, brace_depth, skip_tpl)
			continue
		}

		// Resume template literal after matching `}` of `${ ... }`
		if b == '}' {
			if tpl_top > 0 && tpl_stack[tpl_top - 1].depth == brace_depth {
				tpl_top -= 1
				skip_tpl := tpl_stack[tpl_top].skip_text
				imp_state = .None
				regex_allowed = false
				i = _scan_js_template_chunk(s, i + 1, end, &tpl_stack, &tpl_top, brace_depth, skip_tpl)
				continue
			}
			if brace_depth > 0 {
				brace_depth -= 1
			}
			i += 1
			imp_state = .None
			regex_allowed = false
			continue
		}

		// JSX closing tag `</tagName>` — skip so `/` is never misparsed as a regex literal start.
		if is_jsx && b == '<' && i + 1 < end && src[i + 1] == '/' {
			i += 2
			for i < end && src[i] != '>' && src[i] != '\n' {
				i += 1
			}
			if i < end && src[i] == '>' {
				i += 1
			}
			imp_state = .None
			regex_allowed = false
			continue
		}

		if b == '{' {
			brace_depth += 1
			i += 1
			imp_state = .None
			regex_allowed = true
			continue
		}

		// JSX/HTML entities inside JSX text (e.g., `&nbsp;`, `&amp;`, `&becaus;`)
		if is_jsx && b == '&' {
			next_i, matched := _try_skip_entity(src, i, end)
			if matched {
				i = next_i
				imp_state = .None
				continue
			}
		}

		// Numeric literals (0x..., 0b..., 0o..., 123_456n, 1e+10) — never scan as identifiers.
		if (_CHAR_FLAGS[b] & _CF_DIGIT) != 0 {
			i += 1
			for i < end {
				#no_bounds_check c := src[i]
				if (_CHAR_FLAGS[c] & (_CF_ALPHA | _CF_DIGIT)) != 0 || c == '_' {
					i += 1
				} else {
					break
				}
			}
			imp_state = .None
			regex_allowed = false
			continue
		}

		// Identifiers (ASCII or UTF-8)
		if (_CHAR_FLAGS[b] & (_CF_ALPHA | _CF_IDENT)) != 0 || b >= 0x80 {
			if b >= 0x80 {
				if _is_utf8_punct(src, i, end) {
					i += 3
					imp_state = .None
					continue
				}
				i = _skip_non_ascii_word(src, i, end)
				imp_state = .None
				regex_allowed = false
				continue
			}

			id_start := i
			touched_non_ascii := false
			all_lower := (_CHAR_FLAGS[b] & _CF_LOWER) != 0
			i += 1
			for i < end {
				#no_bounds_check c := src[i]
				#no_bounds_check cf := _CHAR_FLAGS[c]
				if (cf & _CF_LOWER) != 0 {
					i += 1
				} else if (cf & _CF_IDENT) != 0 {
					all_lower = false
					i += 1
				} else if c >= 0x80 && !_is_utf8_punct(src, i, end) {
					touched_non_ascii = true
					i += 1
				} else {
					break
				}
			}

			if !touched_non_ascii {
				ident := src[id_start:i]
				if all_lower {
					switch ident {
					case "import":
						imp_state = .Import
						regex_allowed = false
					case "from":
						imp_state = .From
						regex_allowed = false
					case "require":
						imp_state = .Require
						regex_allowed = false
					case "resolve":
						if imp_state == .Require_Dot {
							imp_state = .Require_Resolve
						} else {
							imp_state = .None
						}
						regex_allowed = false
					case "return", "throw", "case", "in", "of", "typeof", "void", "delete", "new", "yield", "await", "else", "do":
						imp_state = .None
						regex_allowed = true
					case:
						imp_state = .None
						regex_allowed = false
						id_len := i - id_start
						if id_len >= MIN_TYPO_LEN && id_len <= MAX_TYPO_LEN && !_is_line_too_long(s, id_start) {
							if correction, found := lookup_typo(ident); found {
								_emit_typo(s, id_start, i, id_start, i, correction, .Suggestion)
							}
						}
					}
				} else {
					imp_state = .None
					regex_allowed = false
					if !_is_hash_or_base64(ident) {
						_check_identifier_run(s, id_start, i, .Suggestion)
					}
				}
			} else {
				imp_state = .None
				regex_allowed = false
			}
			continue
		}

		// Punctuation state transitions
		switch b {
		case '.':
			if imp_state == .Require {
				imp_state = .Require_Dot
			} else {
				imp_state = .None
			}
			regex_allowed = false
		case '(':
			if imp_state == .Import || imp_state == .Require || imp_state == .Require_Resolve {
				imp_state = .Call_Open
			} else {
				imp_state = .None
			}
			regex_allowed = true
		case ')', ']':
			imp_state = .None
			regex_allowed = false
		case '[', ',', ';', ':', '!', '?', '&', '|', '^', '~', '+', '-', '*', '%', '=', '<', '>':
			imp_state = .None
			regex_allowed = true
		case:
			imp_state = .None
		}
		i += 1
	}
}

@(private = "file")
_scan_js_template_chunk :: proc(
	s: ^_Scanner,
	start, end: int,
	tpl_stack: ^[32]_Tpl_Frame,
	tpl_top: ^int,
	brace_depth: int,
	skip_text: bool,
) -> int {
	src := s.src
	i := start
	for i < end {
		#no_bounds_check c := src[i]
		if c == '\\' {
			i += 2
			continue
		}
		if c == '`' {
			if !skip_text {
				_scan_text_range(s, start, i, .None, true, false)
			}
			return i + 1
		}
		if c == '$' && i + 1 < end && src[i + 1] == '{' {
			if !skip_text {
				_scan_text_range(s, start, i, .None, true, false)
			}
			if tpl_top^ < len(tpl_stack) {
				tpl_stack[tpl_top^] = _Tpl_Frame{depth = brace_depth, skip_text = skip_text}
				tpl_top^ += 1
			}
			return i + 2
		}
		i += 1
	}
	if !skip_text {
		_scan_text_range(s, start, end, .None, true, false)
	}
	return end
}

@(private = "file")
_try_skip_js_regex :: proc "contextless" (src: string, pos, end: int) -> (int, bool) {
	i := pos + 1
	if i >= end {
		return pos, false
	}
	in_class := false
	for i < end {
		#no_bounds_check c := src[i]
		if c == '\n' || c == '\r' {
			return pos, false
		}
		if c == '\\' {
			i += 2
			continue
		}
		if c == '[' {
			in_class = true
			i += 1
			continue
		}
		if c == ']' {
			in_class = false
			i += 1
			continue
		}
		if c == '/' && !in_class {
			i += 1
			for i < end {
				#no_bounds_check fc := src[i]
				if (_CHAR_FLAGS[fc] & _CF_ALPHA) != 0 {
					i += 1
				} else {
					break
				}
			}
			return i, true
		}
		i += 1
	}
	return pos, false
}

@(private = "file")
_is_ts_triple_slash_ref :: proc "contextless" (src: string, start, end: int) -> bool {
	if start >= end || src[start] != '/' {
		return false
	}
	i := start + 1
	for i < end && (src[i] == ' ' || src[i] == '\t') {
		i += 1
	}
	return _has_prefix_ci(src, i, end, "<reference")
}

// --- Dialect 2: CSS (comments only -> .Safe) ---

@(private = "file")
_scan_css :: proc(s: ^_Scanner, start, end: int) {
	src := s.src
	i := start
	for i < end && !s.stopped {
		#no_bounds_check b := src[i]
		if b == '"' || b == '\'' {
			quote := b
			i += 1
			for i < end {
				#no_bounds_check c := src[i]
				if c == '\\' {
					i += 2
					continue
				}
				if c == quote || c == '\n' {
					if c == quote {
						i += 1
					}
					break
				}
				i += 1
			}
			continue
		}
		if b == '/' && i + 1 < end && src[i + 1] == '*' {
			c_start := i + 2
			i += 2
			for i + 1 < end {
				#no_bounds_check if src[i] == '*' && src[i + 1] == '/' {
					break
				}
				i += 1
			}
			c_end := i if i + 1 < end else end
			if i + 1 < end {
				i += 2
			} else {
				i = end
			}
			_scan_text_range(s, c_start, c_end, .Safe, false, false)
			continue
		}
		i += 1
	}
}

// --- Dialect 3: HTML / Svelte / Astro ---

@(private = "file")
_scan_markup :: proc(s: ^_Scanner, dialect: Source_Dialect) {
	src := s.src
	n := len(src)
	i := 0
	is_template := dialect == .Svelte || dialect == .Astro

	// Skip UTF-8 BOM if present.
	if n >= 3 && src[0] == 0xEF && src[1] == 0xBB && src[2] == 0xBF {
		i = 3
	}

	// Astro frontmatter: leading `---` ... `---` block scanned as TypeScript.
	if dialect == .Astro {
		fm_start := i
		for fm_start < n && (src[fm_start] == ' ' || src[fm_start] == '\t' || src[fm_start] == '\r' || src[fm_start] == '\n') {
			fm_start += 1
		}
		if _is_fence_line(src, fm_start, n, '-') {
			body_start := _after_line(src, fm_start, n)
			if close_pos, close_end, found := _find_astro_frontmatter_end(src, body_start, n); found {
				_scan_js_ts(s, body_start, close_pos, false)
				i = close_end
			}
		}
	}

	text_start := i
	for i < n && !s.stopped {
		#no_bounds_check b := src[i]

		// Svelte / Astro `{expr}` interpolation in text nodes -> JS/TS scanning.
		if is_template && b == '{' {
			if i > text_start {
				_scan_text_range(s, text_start, i, .Safe, false, true)
			}
			expr_end := _find_balanced_brace_end(src, i, n)
			inner_start := i + 1
			inner_end := expr_end - 1 if expr_end > i + 1 && src[expr_end - 1] == '}' else expr_end
			// Skip Svelte block tag prefix (`#if`, `#each`, `:else`, `/if`, `@html`, `@const`, etc.)
			if dialect == .Svelte && inner_start < inner_end {
				#no_bounds_check sig := src[inner_start]
				if sig == '#' || sig == ':' || sig == '/' || sig == '@' {
					inner_start += 1
					for inner_start < inner_end && (_CHAR_FLAGS[src[inner_start]] & _CF_ALPHA) != 0 {
						inner_start += 1
					}
				}
			}
			if inner_start < inner_end {
				_scan_js_ts(s, inner_start, inner_end, dialect == .Astro)
			}
			i = expr_end
			text_start = i
			continue
		}

		if b != '<' {
			i += 1
			continue
		}

		// Flush preceding text node.
		if i > text_start {
			_scan_text_range(s, text_start, i, .Safe, false, true)
			if s.stopped {
				return
			}
		}

		// HTML comment: <!-- ... -->
		if i + 4 <= n && src[i:i + 4] == "<!--" {
			c_start := i + 4
			i += 4
			for i + 2 < n {
				#no_bounds_check if src[i] == '-' && src[i + 1] == '-' && src[i + 2] == '>' {
					break
				}
				i += 1
			}
			c_end := i if i + 2 < n else n
			if i + 2 < n {
				i += 3
			} else {
				i = n
			}
			_scan_text_range(s, c_start, c_end, .Safe, false, false)
			text_start = i
			continue
		}

		// CDATA: <![CDATA[ ... ]]>
		if i + 9 <= n && src[i:i + 9] == "<![CDATA[" {
			c_start := i + 9
			i += 9
			for i + 2 < n {
				#no_bounds_check if src[i] == ']' && src[i + 1] == ']' && src[i + 2] == '>' {
					break
				}
				i += 1
			}
			c_end := i if i + 2 < n else n
			if i + 2 < n {
				i += 3
			} else {
				i = n
			}
			_scan_text_range(s, c_start, c_end, .Safe, false, false)
			text_start = i
			continue
		}

		// Declaration / processing instruction: <! ... > or <? ... ?>
		if i + 1 < n && (src[i + 1] == '!' || src[i + 1] == '?') {
			i += 2
			for i < n && src[i] != '>' {
				i += 1
			}
			if i < n {
				i += 1
			}
			text_start = i
			continue
		}

		// Closing tag: </tag>
		if i + 1 < n && src[i + 1] == '/' {
			i += 2
			for i < n && src[i] != '>' {
				i += 1
			}
			if i < n {
				i += 1
			}
			text_start = i
			continue
		}

		// Opening tag: `<tagName ...>`
		if i + 1 < n && (_CHAR_FLAGS[src[i + 1]] & _CF_ALPHA) != 0 {
			name_start := i + 1
			j := name_start
			for j < n {
				#no_bounds_check c := src[j]
				if (_CHAR_FLAGS[c] & (_CF_ALPHA | _CF_DIGIT)) != 0 || c == '-' || c == ':' || c == '.' {
					j += 1
				} else {
					break
				}
			}
			tag_name := src[name_start:j]
			is_script := _eq_ci(tag_name, "script")
			is_style := _eq_ci(tag_name, "style")

			tag_end, self_closing := _scan_html_tag_attrs(s, j, n, is_template)
			i = tag_end

			if !self_closing && is_script {
				close_start, close_end := _find_raw_closing_tag(src, i, n, "script")
				_scan_js_ts(s, i, close_start, false)
				i = close_end
			} else if !self_closing && is_style {
				close_start, close_end := _find_raw_closing_tag(src, i, n, "style")
				_scan_css(s, i, close_start)
				i = close_end
			}
			text_start = i
			continue
		}

		// Stray `<` in text
		i += 1
	}

	if text_start < n && !s.stopped {
		_scan_text_range(s, text_start, n, .Safe, false, true)
	}
}

@(private = "file")
_scan_html_tag_attrs :: proc(
	s: ^_Scanner,
	start, end: int,
	is_template: bool,
) -> (tag_end: int, self_closing: bool) {
	src := s.src
	i := start
	for i < end && !s.stopped {
		#no_bounds_check b := src[i]
		if (_CHAR_FLAGS[b] & _CF_SPACE) != 0 {
			i += 1
			continue
		}
		if b == '>' {
			return i + 1, false
		}
		if b == '/' {
			if i + 1 < end && src[i + 1] == '>' {
				return i + 2, true
			}
			i += 1
			continue
		}
		if is_template && b == '{' {
			i = _find_balanced_brace_end(src, i, end)
			continue
		}

		// Attribute name
		attr_start := i
		for i < end {
			#no_bounds_check c := src[i]
			if (_CHAR_FLAGS[c] & _CF_SPACE) != 0 || c == '=' || c == '>' || c == '/' {
				break
			}
			i += 1
		}
		attr_name := src[attr_start:i]
		scan_val := _eq_ci(attr_name, "alt") || _eq_ci(attr_name, "title")

		for i < end && (_CHAR_FLAGS[src[i]] & _CF_SPACE) != 0 {
			i += 1
		}
		if i >= end || src[i] != '=' {
			continue
		}
		i += 1
		for i < end && (_CHAR_FLAGS[src[i]] & _CF_SPACE) != 0 {
			i += 1
		}
		if i >= end {
			break
		}

		#no_bounds_check v := src[i]
		if v == '"' || v == '\'' {
			quote := v
			val_start := i + 1
			i += 1
			for i < end && src[i] != quote {
				i += 1
			}
			val_end := i
			if i < end {
				i += 1
			}
			if scan_val && val_start < val_end {
				if is_template {
					_scan_template_attr_value(s, val_start, val_end)
				} else {
					_scan_text_range(s, val_start, val_end, .Safe, false, true)
				}
			}
		} else if is_template && v == '{' {
			i = _find_balanced_brace_end(src, i, end)
		} else {
			val_start := i
			for i < end {
				#no_bounds_check c := src[i]
				if (_CHAR_FLAGS[c] & _CF_SPACE) != 0 || c == '>' {
					break
				}
				i += 1
			}
			if scan_val && val_start < i {
				_scan_text_range(s, val_start, i, .Safe, false, true)
			}
		}
	}
	return end, false
}

@(private = "file")
_scan_template_attr_value :: proc(s: ^_Scanner, start, end: int) {
	src := s.src
	i := start
	seg_start := start
	for i < end && !s.stopped {
		if src[i] == '{' {
			if i > seg_start {
				_scan_text_range(s, seg_start, i, .Safe, false, true)
			}
			i = _find_balanced_brace_end(src, i, end)
			seg_start = i
			continue
		}
		i += 1
	}
	if seg_start < end && !s.stopped {
		_scan_text_range(s, seg_start, end, .Safe, false, true)
	}
}

@(private = "file")
_find_raw_closing_tag :: proc "contextless" (
	src: string,
	start, end: int,
	lower_tag: string,
) -> (body_end: int, after_tag: int) {
	tlen := len(lower_tag)
	i := start
	for i + 2 + tlen <= end {
		#no_bounds_check if src[i] == '<' && src[i + 1] == '/' {
			if _has_prefix_ci(src, i + 2, end, lower_tag) {
				j := i + 2 + tlen
				if j < end {
					#no_bounds_check c := src[j]
					if c == '>' || (_CHAR_FLAGS[c] & _CF_SPACE) != 0 {
						for j < end && src[j] != '>' {
							j += 1
						}
						if j < end {
							j += 1
						}
						return i, j
					}
				}
			}
		}
		i += 1
	}
	return end, end
}

@(private = "file")
_find_balanced_brace_end :: proc "contextless" (src: string, start, end: int) -> int {
	depth := 0
	i := start
	for i < end {
		#no_bounds_check c := src[i]
		if c == '"' || c == '\'' || c == '`' {
			quote := c
			i += 1
			for i < end {
				#no_bounds_check q := src[i]
				if q == '\\' {
					i += 2
					continue
				}
				if q == quote {
					i += 1
					break
				}
				i += 1
			}
			continue
		}
		if c == '/' && i + 1 < end {
			if src[i + 1] == '/' {
				i += 2
				for i < end && src[i] != '\n' {
					i += 1
				}
				continue
			}
			if src[i + 1] == '*' {
				i += 2
				for i + 1 < end {
					if src[i] == '*' && src[i + 1] == '/' {
						i += 2
						break
					}
					i += 1
				}
				continue
			}
		}
		if c == '{' {
			depth += 1
		} else if c == '}' {
			depth -= 1
			if depth <= 0 {
				return i + 1
			}
		}
		i += 1
	}
	return end
}

@(private = "file")
_find_astro_frontmatter_end :: proc "contextless" (
	src: string,
	start, end: int,
) -> (close_start: int, after_close: int, found: bool) {
	i := start
	at_line_start := true
	for i < end {
		if at_line_start {
			if _is_fence_line(src, i, end, '-') {
				return i, _after_line(src, i, end), true
			}
			at_line_start = false
		}
		#no_bounds_check c := src[i]
		if c == '\n' {
			at_line_start = true
			i += 1
			continue
		}
		if c == '"' || c == '\'' || c == '`' {
			quote := c
			i += 1
			for i < end {
				#no_bounds_check q := src[i]
				if q == '\\' {
					i += 2
					continue
				}
				if q == quote {
					i += 1
					break
				}
				i += 1
			}
			continue
		}
		if c == '/' && i + 1 < end {
			if src[i + 1] == '/' {
				i += 2
				for i < end && src[i] != '\n' {
					i += 1
				}
				continue
			}
			if src[i + 1] == '*' {
				i += 2
				for i + 1 < end {
					if src[i] == '*' && src[i + 1] == '/' {
						i += 2
						break
					}
					i += 1
				}
				continue
			}
		}
		i += 1
	}
	return end, end, false
}

// --- Dialect 4: Markdown ---

@(private = "file")
_scan_markdown :: proc(s: ^_Scanner) {
	src := s.src
	n := len(src)
	i := 0

	// Skip UTF-8 BOM.
	if n >= 3 && src[0] == 0xEF && src[1] == 0xBB && src[2] == 0xBF {
		i = 3
	}

	// Optional YAML (---) or TOML (+++) frontmatter at top of document.
	if _is_fence_line(src, i, n, '-') {
		fm_body := _after_line(src, i, n)
		if close_pos, close_end, found := _find_simple_fence_end(src, fm_body, n, '-'); found {
			_scan_yaml(s, fm_body, close_pos)
			i = close_end
		}
	} else if _is_fence_line(src, i, n, '+') {
		fm_body := _after_line(src, i, n)
		if close_pos, close_end, found := _find_simple_fence_end(src, fm_body, n, '+'); found {
			_scan_toml(s, fm_body, close_pos)
			i = close_end
		}
	}

	in_fence := false
	fence_char: u8 = 0
	fence_len := 0
	seg_start := i
	at_line_start := true

	for i < n && !s.stopped {
		if at_line_start {
			// Check fenced code block open/close (up to 3 leading spaces).
			lead := i
			spaces := 0
			for lead < n && src[lead] == ' ' && spaces < 3 {
				lead += 1
				spaces += 1
			}

			if in_fence {
				if lead < n && src[lead] == fence_char {
					run := lead
					for run < n && src[run] == fence_char {
						run += 1
					}
					if run - lead >= fence_len && _rest_of_line_blank(src, run, n) {
						in_fence = false
						i = _after_line(src, run, n)
						seg_start = i
						at_line_start = true
						continue
					}
				}
				i = _after_line(src, i, n)
				seg_start = i
				at_line_start = true
				continue
			}

			if lead < n && (src[lead] == '`' || src[lead] == '~') {
				fc := src[lead]
				run := lead
				for run < n && src[run] == fc {
					run += 1
				}
				flen := run - lead
				if flen >= 3 {
					// Backtick info strings cannot contain backticks per CommonMark.
					valid_open := true
					if fc == '`' {
						p := run
						for p < n && src[p] != '\n' {
							if src[p] == '`' {
								valid_open = false
								break
							}
							p += 1
						}
					}
					if valid_open {
						if i > seg_start {
							_scan_text_range(s, seg_start, i, .Safe, false, true)
						}
						in_fence = true
						fence_char = fc
						fence_len = flen
						i = _after_line(src, run, n)
						seg_start = i
						at_line_start = true
						continue
					}
				}
			}

			// Reference link definition: `[label]: url ...` -> skip entire line after `]:`.
			if lead < n && src[lead] == '[' {
				if colon_end, ok := _match_md_ref_def(src, lead, n); ok {
					if i > seg_start {
						_scan_text_range(s, seg_start, i, .Safe, false, true)
					}
					i = colon_end
					seg_start = i
					at_line_start = true
					continue
				}
			}

			at_line_start = false
		}

		// SIMD fast-skip over plain prose bytes in Markdown until a special delimiter
		// (`\n`, `\`, `` ` ``, `]`, `<`) is reached.
		if i + 16 <= n {
			raw := raw_data(src)
			v_lf := simd.u8x16('\n')
			v_bs := simd.u8x16('\\')
			v_bt := simd.u8x16('`')
			v_rb := simd.u8x16(']')
			v_lt := simd.u8x16('<')
			for i + 16 <= n {
				chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
				hits :=
					simd.lanes_eq(chunk, v_lf) |
					simd.lanes_eq(chunk, v_bs) |
					simd.lanes_eq(chunk, v_bt) |
					simd.lanes_eq(chunk, v_rb) |
					simd.lanes_eq(chunk, v_lt)
				if _typos_simd_any(hits) {
					break
				}
				i += 16
			}
			if i >= n {
				break
			}
		}

		#no_bounds_check b := src[i]
		if b == '\n' {
			i += 1
			at_line_start = true
			continue
		}

		// Markdown backslash-escaped punctuation (e.g. \` or \[ or \<) must not open code spans/links/tags.
		if b == '\\' && i + 1 < n && src[i + 1] != '\n' {
			i += 2
			continue
		}

		// Inline code span: `...` or ``...``
		if b == '`' {
			ticks := i
			for ticks < n && src[ticks] == '`' {
				ticks += 1
			}
			tick_len := ticks - i
			if close_end, found := _find_md_inline_code_end(src, ticks, n, tick_len); found {
				if i > seg_start {
					_scan_text_range(s, seg_start, i, .Safe, false, true)
				}
				i = close_end
				seg_start = i
				continue
			}
			i = ticks
			continue
		}

		// Markdown link/image URL target: `](url ...)`
		if b == ']' && i + 1 < n && src[i + 1] == '(' {
			if i > seg_start {
				_scan_text_range(s, seg_start, i, .Safe, false, true)
			}
			i = _skip_md_link_dest(src, i + 2, n)
			seg_start = i
			continue
		}

		// Inline HTML comment or tag in Markdown
		if b == '<' {
			if i + 4 <= n && src[i:i + 4] == "<!--" {
				if i > seg_start {
					_scan_text_range(s, seg_start, i, .Safe, false, true)
				}
				c_start := i + 4
				i += 4
				for i + 2 < n {
					if src[i] == '-' && src[i + 1] == '-' && src[i + 2] == '>' {
						break
					}
					i += 1
				}
				c_end := i if i + 2 < n else n
				if i + 2 < n {
					i += 3
				} else {
					i = n
				}
				_scan_text_range(s, c_start, c_end, .Safe, false, false)
				seg_start = i
				continue
			}
			if i + 1 < n && ((_CHAR_FLAGS[src[i + 1]] & _CF_ALPHA) != 0 || src[i + 1] == '/') {
				if tag_end, ok := _try_skip_md_html_tag(src, i, n); ok {
					if i > seg_start {
						_scan_text_range(s, seg_start, i, .Safe, false, true)
					}
					i = tag_end
					seg_start = i
					continue
				}
			}
		}

		i += 1
	}

	if !in_fence && seg_start < n && !s.stopped {
		_scan_text_range(s, seg_start, n, .Safe, false, true)
	}
}

@(private = "file")
_find_md_inline_code_end :: proc "contextless" (
	src: string,
	start, end, tick_len: int,
) -> (after_close: int, found: bool) {
	i := start
	for i < end {
		#no_bounds_check c := src[i]
		if c == '\n' && i + 1 < end && src[i + 1] == '\n' {
			return start, false
		}
		if c == '`' {
			run := i
			for run < end && src[run] == '`' {
				run += 1
			}
			if run - i == tick_len {
				return run, true
			}
			i = run
			continue
		}
		i += 1
	}
	return start, false
}

@(private = "file")
_skip_md_link_dest :: proc "contextless" (src: string, start, end: int) -> int {
	i := start
	depth := 1
	for i < end && depth > 0 {
		#no_bounds_check c := src[i]
		if c == '\\' {
			i += 2
			continue
		}
		if c == '\n' {
			return i
		}
		if c == '(' {
			depth += 1
		} else if c == ')' {
			depth -= 1
		}
		i += 1
	}
	return i
}

@(private = "file")
_match_md_ref_def :: proc "contextless" (src: string, start, end: int) -> (int, bool) {
	i := start + 1
	for i < end {
		#no_bounds_check c := src[i]
		if c == '\n' || c == '[' {
			return start, false
		}
		if c == ']' {
			if i + 1 < end && src[i + 1] == ':' {
				return _after_line(src, i + 2, end), true
			}
			return start, false
		}
		i += 1
	}
	return start, false
}

@(private = "file")
_try_skip_md_html_tag :: proc "contextless" (src: string, start, end: int) -> (int, bool) {
	i := start + 1
	limit := min(end, start + 512)
	for i < limit {
		#no_bounds_check c := src[i]
		if c == '\n' || c == '<' {
			return start, false
		}
		if c == '"' || c == '\'' {
			quote := c
			i += 1
			for i < limit && src[i] != quote && src[i] != '\n' {
				i += 1
			}
			if i < limit && src[i] == quote {
				i += 1
			}
			continue
		}
		if c == '>' {
			return i + 1, true
		}
		i += 1
	}
	return start, false
}

// --- Dialect 5: JSON / JSONC ---

@(private = "file")
_scan_json :: proc(s: ^_Scanner, start, end: int) {
	src := s.src
	i := start
	for i < end && !s.stopped {
		#no_bounds_check b := src[i]
		if b == '/' && i + 1 < end {
			if src[i + 1] == '/' {
				c_start := i + 2
				i += 2
				for i < end && src[i] != '\n' {
					i += 1
				}
				_scan_text_range(s, c_start, i, .Safe, false, false)
				continue
			}
			if src[i + 1] == '*' {
				c_start := i + 2
				i += 2
				for i + 1 < end {
					if src[i] == '*' && src[i + 1] == '/' {
						break
					}
					i += 1
				}
				c_end := i if i + 1 < end else end
				if i + 1 < end {
					i += 2
				} else {
					i = end
				}
				_scan_text_range(s, c_start, c_end, .Safe, false, false)
				continue
			}
		}

		if b == '"' {
			s_start := i + 1
			i += 1
			for i < end {
				#no_bounds_check c := src[i]
				if c == '\\' {
					i += 2
					continue
				}
				if c == '"' {
					break
				}
				i += 1
			}
			s_end := min(i, end)
			if i < end && src[i] == '"' {
				i += 1
			}
			// Skip JSON object keys (strings followed by `:`).
			if !_next_non_trivia_is_colon(src, i, end) {
				_scan_text_range(s, s_start, s_end, .None, true, false)
			}
			continue
		}
		i += 1
	}
}

@(private = "file")
_next_non_trivia_is_colon :: proc "contextless" (src: string, pos, end: int) -> bool {
	i := pos
	for i < end {
		#no_bounds_check c := src[i]
		if (_CHAR_FLAGS[c] & _CF_SPACE) != 0 {
			i += 1
			continue
		}
		if c == '/' && i + 1 < end {
			if src[i + 1] == '/' {
				i += 2
				for i < end && src[i] != '\n' {
					i += 1
				}
				continue
			}
			if src[i + 1] == '*' {
				i += 2
				for i + 1 < end {
					if src[i] == '*' && src[i + 1] == '/' {
						i += 2
						break
					}
					i += 1
				}
				continue
			}
		}
		return c == ':'
	}
	return false
}

// --- Dialect 6: TOML ---

@(private = "file")
_scan_toml :: proc(s: ^_Scanner, start, end: int) {
	src := s.src
	i := start
	in_value := false
	bracket_depth := 0
	brace_depth := 0
	in_inline_key := false

	for i < end && !s.stopped {
		#no_bounds_check b := src[i]

		if b == '\n' {
			i += 1
			if bracket_depth == 0 && brace_depth == 0 {
				in_value = false
			}
			continue
		}

		// Comment: `# ...` -> .Safe
		if b == '#' {
			c_start := i + 1
			i += 1
			for i < end && src[i] != '\n' {
				i += 1
			}
			_scan_text_range(s, c_start, i, .Safe, false, false)
			continue
		}

		// Table header `[section.name]` or `[[array.table]]` when not inside a value.
		if b == '[' && !in_value && brace_depth == 0 {
			i += 1
			for i < end && src[i] != '\n' && src[i] != '#' {
				if src[i] == '"' || src[i] == '\'' {
					q := src[i]
					i += 1
					for i < end && src[i] != q && src[i] != '\n' {
						if q == '"' && src[i] == '\\' {
							i += 2
							continue
						}
						i += 1
					}
					if i < end && src[i] == q {
						i += 1
					}
					continue
				}
				i += 1
			}
			continue
		}

		if b == '=' {
			if brace_depth > 0 {
				in_inline_key = false
			} else {
				in_value = true
			}
			i += 1
			continue
		}

		if b == '{' && in_value {
			brace_depth += 1
			in_inline_key = true
			i += 1
			continue
		}
		if b == '}' && brace_depth > 0 {
			brace_depth -= 1
			in_inline_key = false
			i += 1
			continue
		}
		if b == ',' && brace_depth > 0 && bracket_depth == 0 {
			in_inline_key = true
			i += 1
			continue
		}
		if b == '[' && in_value {
			bracket_depth += 1
			i += 1
			continue
		}
		if b == ']' && bracket_depth > 0 {
			bracket_depth -= 1
			i += 1
			continue
		}

		// Strings: `"""..."""`, `'''...'''`, `"..."`, `'...'`
		if b == '"' || b == '\'' {
			quote := b
			is_basic := quote == '"'
			is_multi := i + 2 < end && src[i + 1] == quote && src[i + 2] == quote
			s_start: int
			s_end: int
			if is_multi {
				s_start = i + 3
				i += 3
				for i + 2 < end {
					if is_basic && src[i] == '\\' {
						i += 2
						continue
					}
					if src[i] == quote && src[i + 1] == quote && src[i + 2] == quote {
						break
					}
					i += 1
				}
				if i + 2 < end {
					s_end = i
					i += 3
				} else {
					s_end = end
					i = end
				}
			} else {
				s_start = i + 1
				i += 1
				for i < end {
					if is_basic && src[i] == '\\' {
						i += 2
						continue
					}
					if src[i] == quote || src[i] == '\n' {
						break
					}
					i += 1
				}
				s_end = min(i, end)
				if i < end && src[i] == quote {
					i += 1
				}
			}
			// Only scan values, never keys (top-level keys or inline-table keys).
			if in_value && !in_inline_key {
				_scan_text_range(s, s_start, s_end, .None, is_basic, false)
			}
			continue
		}

		i += 1
	}
}

// --- Dialect 7: YAML ---

@(private = "file")
_scan_yaml :: proc(s: ^_Scanner, start, end: int) {
	src := s.src
	i := start
	block_indent := -1

	for i < end && !s.stopped {
		line_start := i
		line_end := _find_line_end(src, i, end)
		next_line := line_end + 1 if line_end < end && src[line_end] == '\n' else line_end
		content_end := line_end
		if content_end > line_start && src[content_end - 1] == '\r' {
			content_end -= 1
		}

		// Measure leading indentation.
		p := line_start
		for p < content_end && src[p] == ' ' {
			p += 1
		}
		indent := p - line_start

		// Inside a literal (`|`) or folded (`>`) block scalar.
		if block_indent >= 0 {
			if p == content_end {
				i = next_line
				continue
			}
			if indent > block_indent {
				_scan_text_range(s, p, content_end, .None, false, false)
				i = next_line
				continue
			}
			block_indent = -1
		}

		if p >= content_end {
			i = next_line
			continue
		}

		// Full-line comment
		if src[p] == '#' {
			_scan_text_range(s, p + 1, content_end, .Safe, false, false)
			i = next_line
			continue
		}

		// Document markers (`---`, `...`)
		if (content_end - p >= 3) && (src[p:p + 3] == "---" || src[p:p + 3] == "...") {
			if content_end - p == 3 || src[p + 3] == ' ' || src[p + 3] == '\t' {
				i = next_line
				continue
			}
		}

		// Skip leading sequence item marker `- `
		cur := p
		for cur < content_end && src[cur] == '-' {
			if cur + 1 == content_end || src[cur + 1] == ' ' || src[cur + 1] == '\t' {
				cur += 1
				for cur < content_end && (src[cur] == ' ' || src[cur] == '\t') {
					cur += 1
				}
			} else {
				break
			}
		}

		// Detect mapping key `key: value` on this line and skip the key portion.
		val_start := cur
		if colon_pos, has_key := _find_yaml_mapping_colon(src, cur, content_end); has_key {
			val_start = colon_pos + 1
			for val_start < content_end && (src[val_start] == ' ' || src[val_start] == '\t') {
				val_start += 1
			}
		}

		// Scan value portion (handling quoted strings, block scalar indicator, and trailing `#` comment).
		if val_start < content_end {
			vb := src[val_start]
			if vb == '|' || vb == '>' {
				block_indent = indent
				// Check for comment after block scalar header.
				cpos := _find_yaml_comment(src, val_start + 1, content_end)
				if cpos >= 0 {
					_scan_text_range(s, cpos + 1, content_end, .Safe, false, false)
				}
			} else {
				_scan_yaml_value_line(s, val_start, content_end)
			}
		}

		i = next_line
	}
}

@(private = "file")
_scan_yaml_value_line :: proc(s: ^_Scanner, start, end: int) {
	src := s.src
	i := start
	plain_start := start
	for i < end && !s.stopped {
		#no_bounds_check c := src[i]
		if c == '"' || c == '\'' {
			if i > plain_start {
				_scan_text_range(s, plain_start, i, .None, false, false)
			}
			quote := c
			s_start := i + 1
			i += 1
			for i < end {
				if quote == '"' && src[i] == '\\' {
					i += 2
					continue
				}
				if quote == '\'' && src[i] == '\'' && i + 1 < end && src[i + 1] == '\'' {
					i += 2
					continue
				}
				if src[i] == quote {
					break
				}
				i += 1
			}
			s_end := min(i, end)
			if i < end && src[i] == quote {
				i += 1
			}
			// If inside inline flow mapping `{ "key": "val" }`, skip strings followed by `:`.
			if !_next_non_trivia_is_colon(src, i, end) {
				_scan_text_range(s, s_start, s_end, .None, quote == '"', false)
			}
			plain_start = i
			continue
		}
		if c == '#' && (i == start || src[i - 1] == ' ' || src[i - 1] == '\t') {
			if i > plain_start {
				_scan_text_range(s, plain_start, i, .None, false, false)
			}
			_scan_text_range(s, i + 1, end, .Safe, false, false)
			return
		}
		// Inside flow mapping `{ key: val }`, skip unquoted keys before `:`.
		if c == '{' || c == ',' {
			if i > plain_start {
				_scan_text_range(s, plain_start, i, .None, false, false)
			}
			i += 1
			for i < end && (src[i] == ' ' || src[i] == '\t') {
				i += 1
			}
			if colon_pos, has_key := _find_yaml_mapping_colon(src, i, end); has_key {
				i = colon_pos + 1
			}
			plain_start = i
			continue
		}
		i += 1
	}
	if plain_start < end && !s.stopped {
		_scan_text_range(s, plain_start, end, .None, false, false)
	}
}

@(private = "file")
_find_yaml_mapping_colon :: proc "contextless" (src: string, start, end: int) -> (int, bool) {
	if start >= end {
		return start, false
	}
	i := start
	if src[i] == '"' || src[i] == '\'' {
		quote := src[i]
		i += 1
		for i < end {
			if quote == '"' && src[i] == '\\' {
				i += 2
				continue
			}
			if src[i] == quote {
				i += 1
				break
			}
			i += 1
		}
		for i < end && (src[i] == ' ' || src[i] == '\t') {
			i += 1
		}
		if i < end && src[i] == ':' && (i + 1 == end || src[i + 1] == ' ' || src[i + 1] == '\t') {
			return i, true
		}
		return start, false
	}
	for i < end {
		#no_bounds_check c := src[i]
		if c == '#' && (i == start || src[i - 1] == ' ' || src[i - 1] == '\t') {
			return start, false
		}
		if c == '{' || c == '[' || c == ',' || c == '}' || c == ']' {
			return start, false
		}
		if c == ':' && (i + 1 == end || src[i + 1] == ' ' || src[i + 1] == '\t') {
			return i, true
		}
		i += 1
	}
	return start, false
}

@(private = "file")
_find_yaml_comment :: proc "contextless" (src: string, start, end: int) -> int {
	for i := start; i < end; i += 1 {
		if src[i] == '#' && (i == start || src[i - 1] == ' ' || src[i - 1] == '\t') {
			return i
		}
	}
	return -1
}

// --- Dialect 8: XML ---

@(private = "file")
_scan_xml :: proc(s: ^_Scanner) {
	src := s.src
	n := len(src)
	i := 0
	text_start := 0

	for i < n && !s.stopped {
		if src[i] != '<' {
			i += 1
			continue
		}

		// Flush XML text content (no autofix — could be structured data/schema text).
		if i > text_start {
			_scan_text_range(s, text_start, i, .None, false, true)
			if s.stopped {
				return
			}
		}

		// XML comment: <!-- ... --> -> .Safe fix
		if i + 4 <= n && src[i:i + 4] == "<!--" {
			c_start := i + 4
			i += 4
			for i + 2 < n {
				if src[i] == '-' && src[i + 1] == '-' && src[i + 2] == '>' {
					break
				}
				i += 1
			}
			c_end := i if i + 2 < n else n
			if i + 2 < n {
				i += 3
			} else {
				i = n
			}
			_scan_text_range(s, c_start, c_end, .Safe, false, false)
			text_start = i
			continue
		}

		// CDATA: <![CDATA[ ... ]]> -> .None fix
		if i + 9 <= n && src[i:i + 9] == "<![CDATA[" {
			c_start := i + 9
			i += 9
			for i + 2 < n {
				if src[i] == ']' && src[i + 1] == ']' && src[i + 2] == '>' {
					break
				}
				i += 1
			}
			c_end := i if i + 2 < n else n
			if i + 2 < n {
				i += 3
			} else {
				i = n
			}
			_scan_text_range(s, c_start, c_end, .None, false, false)
			text_start = i
			continue
		}

		// Processing instruction / DOCTYPE / closing tag -> skip entirely
		if i + 1 < n && (src[i + 1] == '?' || src[i + 1] == '!' || src[i + 1] == '/') {
			i += 2
			for i < n && src[i] != '>' {
				i += 1
			}
			if i < n {
				i += 1
			}
			text_start = i
			continue
		}

		// Opening tag: skip tag name and attribute names (schema keys); scan non-namespace string attr values with .None.
		i += 1
		for i < n {
			#no_bounds_check c := src[i]
			if (_CHAR_FLAGS[c] & _CF_SPACE) != 0 || c == '>' || c == '/' {
				break
			}
			i += 1
		}
		for i < n && !s.stopped {
			#no_bounds_check c := src[i]
			if (_CHAR_FLAGS[c] & _CF_SPACE) != 0 {
				i += 1
				continue
			}
			if c == '>' {
				i += 1
				break
			}
			if c == '/' {
				i += 1
				continue
			}
			attr_start := i
			for i < n {
				#no_bounds_check ac := src[i]
				if (_CHAR_FLAGS[ac] & _CF_SPACE) != 0 || ac == '=' || ac == '>' || ac == '/' {
					break
				}
				i += 1
			}
			attr_name := src[attr_start:i]
			skip_attr := _eq_ci(attr_name, "xmlns") || _has_prefix_ci(attr_name, 0, len(attr_name), "xmlns:") || _has_prefix_ci(attr_name, 0, len(attr_name), "xsi:")

			for i < n && (_CHAR_FLAGS[src[i]] & _CF_SPACE) != 0 {
				i += 1
			}
			if i >= n || src[i] != '=' {
				continue
			}
			i += 1
			for i < n && (_CHAR_FLAGS[src[i]] & _CF_SPACE) != 0 {
				i += 1
			}
			if i < n && (src[i] == '"' || src[i] == '\'') {
				q := src[i]
				v_start := i + 1
				i += 1
				for i < n && src[i] != q {
					i += 1
				}
				v_end := i
				if i < n {
					i += 1
				}
				if !skip_attr && v_start < v_end {
					_scan_text_range(s, v_start, v_end, .None, false, true)
				}
			}
		}
		text_start = i
	}

	if text_start < n && !s.stopped {
		_scan_text_range(s, text_start, n, .None, false, true)
	}
}

// --- Shared line/string utility helpers (contextless) ---

@(private = "file")
_eq_ci :: proc "contextless" (a, lower_b: string) -> bool {
	if len(a) != len(lower_b) {
		return false
	}
	for i in 0 ..< len(a) {
		#no_bounds_check ca := a[i]
		if ca >= 'A' && ca <= 'Z' {
			ca += 32
		}
		#no_bounds_check if ca != lower_b[i] {
			return false
		}
	}
	return true
}

@(private = "file")
_is_fence_line :: proc "contextless" (src: string, pos, end: int, ch: u8) -> bool {
	if pos + 3 > end {
		return false
	}
	if src[pos] != ch || src[pos + 1] != ch || src[pos + 2] != ch {
		return false
	}
	return _rest_of_line_blank(src, pos + 3, end)
}

@(private = "file")
_rest_of_line_blank :: proc "contextless" (src: string, pos, end: int) -> bool {
	i := pos
	for i < end {
		#no_bounds_check c := src[i]
		if c == '\n' {
			return true
		}
		if c != ' ' && c != '\t' && c != '\r' {
			return false
		}
		i += 1
	}
	return true
}

@(private = "file")
_after_line :: proc "contextless" (src: string, pos, end: int) -> int {
	i := pos
	for i < end {
		#no_bounds_check c := src[i]
		i += 1
		if c == '\n' {
			break
		}
	}
	return i
}

@(private = "file")
_find_line_end :: proc "contextless" (src: string, pos, end: int) -> int {
	i := pos
	for i < end {
		#no_bounds_check if src[i] == '\n' {
			return i
		}
		i += 1
	}
	return end
}

@(private = "file")
_find_simple_fence_end :: proc "contextless" (
	src: string,
	start, end: int,
	ch: u8,
) -> (close_start: int, after_close: int, found: bool) {
	i := start
	for i < end {
		if _is_fence_line(src, i, end, ch) {
			return i, _after_line(src, i, end), true
		}
		i = _after_line(src, i, end)
	}
	return end, end, false
}
