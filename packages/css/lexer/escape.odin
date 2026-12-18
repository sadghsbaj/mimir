#+vet explicit-allocators
package css_lexer

import "base:intrinsics"
import "core:mem"
import "core:simd"
import "core:unicode/utf8"

// Decode CSS Syntax L3 §4.3.7 escapes and §3.3 preprocessing in an identifier slice.
// Zero-allocation fast path: returns raw directly when no '\', '\x00', '\r', or '\f' is present.
@(require_results)
decode_css_ident :: proc(
	raw: string,
	allocator: mem.Allocator,
) -> (
	string,
	mem.Allocator_Error,
) {
	return _decode_css_escapes(raw, false, allocator)
}

// Decode CSS Syntax L3 §4.3.5 + §4.3.7 escapes and §3.3 preprocessing in a CSS string body (without outer quotes).
// Zero-allocation fast path: returns raw directly when no '\', '\x00', '\r', or '\f' is present.
// Escaped newlines (\LF, \CRLF, \CR, \FF) are stripped; trailing lone '\' at EOF is ignored.
@(require_results)
decode_css_string :: proc(
	raw: string,
	allocator: mem.Allocator,
) -> (
	string,
	mem.Allocator_Error,
) {
	return _decode_css_escapes(raw, true, allocator)
}

// Strip surrounding CSS string quotes ('...', "...", or HTML quote entities &quot;/&apos;/&#34;/&#39;/&#x22;/&#x27;).
// Handles unterminated strings (strips only the opening quote) without allocating.
@(require_results)
strip_css_string_quotes :: proc "contextless" (raw: string) -> string {
	n := len(raw)
	if n == 0 {
		return ""
	}
	bytes := transmute([]u8)raw
	b0 := bytes[0]

	if b0 == '"' || b0 == '\'' {
		start := 1
		end := n
		if end > start && bytes[end - 1] == b0 {
			// Ensure closing quote is not escaped by an odd number of preceding backslashes.
			bsl_count := 0
			for j := end - 2; j >= start && bytes[j] == '\\'; j -= 1 {
				bsl_count += 1
			}
			if (bsl_count & 1) == 0 {
				end -= 1
			}
		} else if end > start {
			// Check for HTML entity closing quote matching b0.
			end = _trim_trailing_html_quote(bytes, start, end, b0)
		}
		return raw[start:end]
	}

	if b0 == '&' {
		if q, open_len, ok := match_html_quote_entity(bytes, 0); ok {
			start := int(open_len)
			end := n
			if end > start && bytes[end - 1] == q {
				bsl_count := 0
				for j := end - 2; j >= start && bytes[j] == '\\'; j -= 1 {
					bsl_count += 1
				}
				if (bsl_count & 1) == 0 {
					end -= 1
				}
			} else if end > start {
				end = _trim_trailing_html_quote(bytes, start, end, q)
			}
			return raw[start:end]
		}
	}

	return raw
}

// --- Internal implementation ---

@(private = "file", require_results)
_trim_trailing_html_quote :: proc "contextless" (
	bytes: []u8,
	start, end: int,
	quote: u8,
) -> int {
	if end - start < 5 || bytes[end - 1] != ';' {
		return end
	}
	// Scan backward from ';' to locate '&' (handles &quot;, &apos;, &#34;, &#0034;, &#X0022;, etc.).
	amp := end - 2
	for amp >= start && bytes[amp] != '&' {
		b := bytes[amp]
		if b == ';' || b == '"' || b == '\'' || b == '\\' {
			return end
		}
		amp -= 1
	}
	if amp >= start && bytes[amp] == '&' {
		if q, elen, ok := match_html_quote_entity(bytes, u32(amp)); ok && amp + int(elen) == end && q == quote {
			bsl_count := 0
			for j := amp - 1; j >= start && bytes[j] == '\\'; j -= 1 {
				bsl_count += 1
			}
			if (bsl_count & 1) == 0 {
				return amp
			}
		}
	}
	return end
}

// Find the first byte index requiring escape decoding or preprocessing ('\', '\x00', '\r', '\f'), or -1 if clean.
@(private = "file", require_results)
_find_first_decode_trigger :: proc "contextless" (bytes: []u8) -> int #no_bounds_check {
	n := len(bytes)
	i := 0
	raw := raw_data(bytes)

	if n >= 16 {
		v_bsl := simd.u8x16('\\')
		v_nul := simd.u8x16(0)
		v_cr := simd.u8x16('\r')
		v_ff := simd.u8x16('\f')

		for i + 16 <= n {
			chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
			hit :=
				simd.lanes_eq(chunk, v_bsl) |
				simd.lanes_eq(chunk, v_nul) |
				simd.lanes_eq(chunk, v_cr) |
				simd.lanes_eq(chunk, v_ff)
			mask := transmute(u16)simd.extract_msbs(hit)
			if mask != 0 {
				return i + int(intrinsics.count_trailing_zeros(mask))
			}
			i += 16
		}
	}

	for i < n {
		b := raw[i]
		if b == '\\' || b == 0 || b == '\r' || b == '\f' {
			return i
		}
		i += 1
	}
	return -1
}

@(private = "file", require_results)
_decode_css_escapes :: proc(
	raw: string,
	is_string: bool,
	allocator: mem.Allocator,
) -> (
	string,
	mem.Allocator_Error,
) {
	bytes := transmute([]u8)raw
	first := _find_first_decode_trigger(bytes)
	if first < 0 {
		// Zero-allocation fast path.
		return raw, .None
	}

	buf, alloc_err := make([dynamic]u8, 0, len(bytes), allocator)
	if alloc_err != .None {
		return "", alloc_err
	}

	if first > 0 {
		if _, err := append(&buf, ..bytes[:first]); err != .None {
			delete(buf)
			return "", err
		}
	}

	i := first
	n := len(bytes)
	for i < n {
		b := bytes[i]
		switch b {
		case 0:
			// CSS Syntax L3 §3.3: NUL -> U+FFFD.
			if err := _append_utf8_rune(&buf, utf8.RUNE_ERROR); err != .None {
				delete(buf)
				return "", err
			}
			i += 1

		case '\r':
			// CSS Syntax L3 §3.3: CRLF and CR -> LF.
			if _, err := append(&buf, '\n'); err != .None {
				delete(buf)
				return "", err
			}
			if i + 1 < n && bytes[i + 1] == '\n' {
				i += 2
			} else {
				i += 1
			}

		case '\f':
			// CSS Syntax L3 §3.3: FF -> LF.
			if _, err := append(&buf, '\n'); err != .None {
				delete(buf)
				return "", err
			}
			i += 1

		case '\\':
			i += 1
			if i >= n {
				// CSS Syntax L3 §4.3.5 (string): EOF after '\' -> do nothing.
				// CSS Syntax L3 §4.3.7 (ident): EOF after '\' -> U+FFFD.
				if !is_string {
					if err := _append_utf8_rune(&buf, utf8.RUNE_ERROR); err != .None {
						delete(buf)
						return "", err
					}
				}
				break
			}

			next := bytes[i]
			if is_string && CSS_NEWLINE_LUT[next] {
				// CSS Syntax L3 §4.3.5: escaped newline in a string is stripped.
				if next == '\r' && i + 1 < n && bytes[i + 1] == '\n' {
					i += 2
				} else {
					i += 1
				}
				continue
			}

			if digit, is_hex := _hex_digit_value(next); is_hex {
				cp := u32(digit)
				i += 1
				count := 1
				for count < 6 && i < n {
					d, ok := _hex_digit_value(bytes[i])
					if !ok {
						break
					}
					cp = (cp << 4) | u32(d)
					i += 1
					count += 1
				}
				// Consume single optional trailing CSS whitespace (CRLF counts as one).
				if i < n && CSS_WHITESPACE_LUT[bytes[i]] {
					if bytes[i] == '\r' && i + 1 < n && bytes[i + 1] == '\n' {
						i += 2
					} else {
						i += 1
					}
				}
				// CSS Syntax L3 §4.3.7: 0, surrogate, or > 0x10FFFF -> U+FFFD.
				out_rune: rune
				if cp == 0 || cp > 0x10FFFF || (cp >= 0xD800 && cp <= 0xDFFF) {
					out_rune = utf8.RUNE_ERROR
				} else {
					out_rune = rune(cp)
				}
				if err := _append_utf8_rune(&buf, out_rune); err != .None {
					delete(buf)
					return "", err
				}
			} else if next == 0 {
				if err := _append_utf8_rune(&buf, utf8.RUNE_ERROR); err != .None {
					delete(buf)
					return "", err
				}
				i += 1
			} else if next == '\r' {
				if _, err := append(&buf, '\n'); err != .None {
					delete(buf)
					return "", err
				}
				if i + 1 < n && bytes[i + 1] == '\n' {
					i += 2
				} else {
					i += 1
				}
			} else if next == '\f' {
				if _, err := append(&buf, '\n'); err != .None {
					delete(buf)
					return "", err
				}
				i += 1
			} else if next < 0x80 {
				if _, err := append(&buf, next); err != .None {
					delete(buf)
					return "", err
				}
				i += 1
			} else {
				_, w := utf8.decode_rune_in_bytes(bytes[i:])
				step := max(w, 1)
				if _, err := append(&buf, ..bytes[i:i + step]); err != .None {
					delete(buf)
					return "", err
				}
				i += step
			}

		case:
			if _, err := append(&buf, b); err != .None {
				delete(buf)
				return "", err
			}
			i += 1
		}
	}

	if len(buf) == 0 {
		delete(buf)
		return "", .None
	}

	if len(buf) != cap(buf) {
		exact, exact_err := non_zero_make([]u8, len(buf), allocator)
		if exact_err != .None {
			delete(buf)
			return "", exact_err
		}
		copy(exact, buf[:])
		delete(buf)
		return string(exact), .None
	}

	return string(buf[:]), .None
}

@(private, require_results)
_hex_digit_value :: #force_inline proc "contextless" (b: u8) -> (u8, bool) {
	if b >= '0' && b <= '9' {
		return b - '0', true
	}
	lower := b | 0x20
	if lower >= 'a' && lower <= 'f' {
		return lower - 'a' + 10, true
	}
	return 0, false
}

@(private = "file", require_results)
_append_utf8_rune :: proc(buf: ^[dynamic]u8, r: rune) -> mem.Allocator_Error {
	encoded, w := utf8.encode_rune(r)
	_, err := append(buf, ..encoded[:w])
	return err
}
