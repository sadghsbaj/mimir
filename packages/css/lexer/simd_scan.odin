#+vet explicit-allocators
package css_lexer

import "base:intrinsics"
import "core:simd"

// Stop reason reported by scan_string_simd.
String_Scan_Stop :: enum u8 {
	Eof       = 0,
	Quote     = 1,
	Backslash = 2,
	Newline   = 3,
	Nul       = 4,
	Amp       = 5,
}

// 256-byte LUT for CSS Syntax L3 whitespace bytes: SP, TAB, LF, CR, FF.
@(private, rodata, align = 64)
CSS_WHITESPACE_LUT := [256]bool{
	' '  = true,
	'\t' = true,
	'\n' = true,
	'\r' = true,
	'\f' = true,
}

// 256-byte LUT for CSS Syntax L3 newline bytes: LF, CR, FF.
@(private, rodata, align = 64)
CSS_NEWLINE_LUT := [256]bool{
	'\n' = true,
	'\r' = true,
	'\f' = true,
}

// 256-byte LUT for ASCII CSS identifier continuation bytes: [a-zA-Z0-9_-].
@(private, rodata, align = 64)
ASCII_IDENT_CHAR_LUT := [256]bool{
	'-'         = true,
	'0' ..= '9' = true,
	'A' ..= 'Z' = true,
	'_'         = true,
	'a' ..= 'z' = true,
}

// 256-byte LUT for ASCII CSS identifier start bytes: [a-zA-Z_].
@(private, rodata, align = 64)
ASCII_IDENT_START_LUT := [256]bool{
	'A' ..= 'Z' = true,
	'_'         = true,
	'a' ..= 'z' = true,
}

// Return true iff b is a CSS Syntax L3 whitespace byte (SP, TAB, LF, CR, FF).
@(require_results)
is_css_whitespace :: #force_inline proc "contextless" (b: u8) -> bool {
	return CSS_WHITESPACE_LUT[b]
}

// Return true iff b is a CSS Syntax L3 newline byte (LF, CR, FF).
@(require_results)
is_css_newline :: #force_inline proc "contextless" (b: u8) -> bool {
	return CSS_NEWLINE_LUT[b]
}

// Scan contiguous CSS whitespace starting at start using ARM64 NEON 16-byte SIMD chunks.
// Returns the first non-whitespace byte offset and whether any newline (\n, \r, \f) was seen.
@(require_results)
scan_whitespace_simd :: proc "contextless" (
	#no_alias bytes: []u8,
	start: u32,
) -> (
	end: u32,
	has_newline: bool,
) #no_bounds_check {
	n := len(bytes)
	i := int(start)
	if i >= n {
		return u32(n), false
	}
	raw := raw_data(bytes)

	// Peel up to 4 scalar bytes for short 1-4 byte spacing runs before entering NEON.
	if i + 16 <= n {
		peel_end := i + 4
		for i < peel_end {
			b := raw[i]
			if !CSS_WHITESPACE_LUT[b] {
				return u32(i), has_newline
			}
			if CSS_NEWLINE_LUT[b] {
				has_newline = true
			}
			i += 1
		}
		if i + 16 <= n {
			v_sp := simd.u8x16(' ')
			v_tb := simd.u8x16('\t')
			v_lf := simd.u8x16('\n')
			v_cr := simd.u8x16('\r')
			v_ff := simd.u8x16('\f')

			for i + 16 <= n {
				chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
				is_nl :=
					simd.lanes_eq(chunk, v_lf) |
					simd.lanes_eq(chunk, v_cr) |
					simd.lanes_eq(chunk, v_ff)
				is_ws := simd.lanes_eq(chunk, v_sp) | simd.lanes_eq(chunk, v_tb) | is_nl
				bad := ~transmute(u16)simd.extract_msbs(is_ws)
				if bad != 0 {
					tz := u32(intrinsics.count_trailing_zeros(bad))
					if !has_newline && tz > 0 {
						nl_mask := transmute(u16)simd.extract_msbs(is_nl)
						valid_mask := (u16(1) << tz) - 1
						if (nl_mask & valid_mask) != 0 {
							has_newline = true
						}
					}
					return u32(i) + tz, has_newline
				}
				if !has_newline && transmute(u16)simd.extract_msbs(is_nl) != 0 {
					has_newline = true
				}
				i += 16
			}
		}
	}

	for i < n {
		b := raw[i]
		if !CSS_WHITESPACE_LUT[b] {
			break
		}
		if CSS_NEWLINE_LUT[b] {
			has_newline = true
		}
		i += 1
	}
	return u32(i), has_newline
}

// Scan contiguous ASCII identifier bytes [a-zA-Z0-9_-] using 16-byte NEON SIMD chunks.
// Stops immediately at '\', any non-ASCII byte (>= 0x80), or any ASCII delimiter.
@(require_results)
scan_ident_ascii_simd :: proc "contextless" (
	#no_alias bytes: []u8,
	start: u32,
) -> u32 #no_bounds_check {
	n := len(bytes)
	i := int(start)
	if i >= n {
		return u32(n)
	}
	raw := raw_data(bytes)

	// Peel up to 6 scalar bytes before loading NEON constants so short CSS tokens
	// (px, rem, em, gap, rgb, var, flex, grid, color, width) avoid SIMD setup overhead.
	if i + 16 <= n {
		peel_end := i + 6
		for i < peel_end {
			if !ASCII_IDENT_CHAR_LUT[raw[i]] {
				return u32(i)
			}
			i += 1
		}
		if i + 16 <= n {
			v_20 := simd.u8x16(0x20)
			v_a := simd.u8x16('a')
			v_alpha_span := simd.u8x16('z' - 'a')
			v_0 := simd.u8x16('0')
			v_digit_span := simd.u8x16(9)
			v_dash := simd.u8x16('-')
			v_under := simd.u8x16('_')

			for i + 16 <= n {
				chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
				lower := chunk | v_20
				is_alpha := simd.lanes_le(lower - v_a, v_alpha_span)
				is_digit := simd.lanes_le(chunk - v_0, v_digit_span)
				is_extra := simd.lanes_eq(chunk, v_dash) | simd.lanes_eq(chunk, v_under)
				ok := is_alpha | is_digit | is_extra
				bad := ~transmute(u16)simd.extract_msbs(ok)
				if bad != 0 {
					return u32(i + int(intrinsics.count_trailing_zeros(bad)))
				}
				i += 16
			}
		}
	}

	for i < n && ASCII_IDENT_CHAR_LUT[raw[i]] {
		i += 1
	}
	return u32(i)
}

// Scan a CSS block comment body starting at start (immediately after `/*`) until `*/` or EOF.
// When terminated == true, end points immediately past `*/`; otherwise end == len(bytes).
@(require_results)
scan_block_comment_simd :: proc "contextless" (
	#no_alias bytes: []u8,
	start: u32,
) -> (
	end: u32,
	terminated: bool,
	has_newline: bool,
) #no_bounds_check {
	n := len(bytes)
	i := int(start)
	raw := raw_data(bytes)

	if i + 16 <= n {
		v_star := simd.u8x16('*')
		v_lf := simd.u8x16('\n')
		v_cr := simd.u8x16('\r')
		v_ff := simd.u8x16('\f')

		// Phase 1: track newlines while searching for `*`.
		for !has_newline && i + 16 <= n {
			chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
			is_nl :=
				simd.lanes_eq(chunk, v_lf) |
				simd.lanes_eq(chunk, v_cr) |
				simd.lanes_eq(chunk, v_ff)
			is_star := simd.lanes_eq(chunk, v_star)
			star_mask := transmute(u16)simd.extract_msbs(is_star)
			nl_mask := transmute(u16)simd.extract_msbs(is_nl)

			for star_mask != 0 {
				bit := u32(intrinsics.count_trailing_zeros(star_mask))
				star_mask &= star_mask - 1
				p := i + int(bit)
				if p + 1 < n && raw[p + 1] == '/' {
					if bit > 0 {
						valid_mask := (u16(1) << bit) - 1
						if (nl_mask & valid_mask) != 0 {
							has_newline = true
						}
					}
					return u32(p + 2), true, has_newline
				}
			}
			if nl_mask != 0 {
				has_newline = true
			}
			i += 16
		}

		// Phase 2: newline already observed; scan strictly for `*` followed by `/`.
		for i + 16 <= n {
			chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
			star_mask := transmute(u16)simd.extract_msbs(simd.lanes_eq(chunk, v_star))
			for star_mask != 0 {
				bit := int(intrinsics.count_trailing_zeros(star_mask))
				star_mask &= star_mask - 1
				p := i + bit
				if p + 1 < n && raw[p + 1] == '/' {
					return u32(p + 2), true, has_newline
				}
			}
			i += 16
		}
	}

	for i < n {
		b := raw[i]
		if b == '*' && i + 1 < n && raw[i + 1] == '/' {
			return u32(i + 2), true, has_newline
		}
		if CSS_NEWLINE_LUT[b] {
			has_newline = true
		}
		i += 1
	}
	return u32(n), false, has_newline
}

// Scan a line comment body starting at start (immediately after `//`) until `\n`, `\r`, `\f`, or EOF.
// Does not consume the terminating line break.
@(require_results)
scan_line_comment_simd :: proc "contextless" (
	#no_alias bytes: []u8,
	start: u32,
) -> u32 #no_bounds_check {
	n := len(bytes)
	i := int(start)
	raw := raw_data(bytes)

	if i + 16 <= n {
		v_lf := simd.u8x16('\n')
		v_cr := simd.u8x16('\r')
		v_ff := simd.u8x16('\f')

		for i + 16 <= n {
			chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
			hit :=
				simd.lanes_eq(chunk, v_lf) |
				simd.lanes_eq(chunk, v_cr) |
				simd.lanes_eq(chunk, v_ff)
			mask := transmute(u16)simd.extract_msbs(hit)
			if mask != 0 {
				return u32(i + int(intrinsics.count_trailing_zeros(mask)))
			}
			i += 16
		}
	}

	for i < n {
		if CSS_NEWLINE_LUT[raw[i]] {
			break
		}
		i += 1
	}
	return u32(i)
}

// Scan a CSS string body from start until quote, '\', newline (\n/\r/\f), '\x00', EOF,
// or '&' (when html_quote_entities is true). Also reports if any non-ASCII byte (>= 0x80) was seen.
@(require_results)
scan_string_simd :: proc "contextless" (
	#no_alias bytes: []u8,
	start: u32,
	quote: u8,
	html_quote_entities: bool,
) -> (
	stop_pos: u32,
	stop_kind: String_Scan_Stop,
	has_non_ascii: bool,
) #no_bounds_check {
	n := len(bytes)
	i := int(start)
	raw := raw_data(bytes)

	if i + 16 <= n {
		v_quote := simd.u8x16(quote)
		v_bsl := simd.u8x16('\\')
		v_lf := simd.u8x16('\n')
		v_cr := simd.u8x16('\r')
		v_ff := simd.u8x16('\f')
		v_nul := simd.u8x16(0)

		if html_quote_entities {
			v_amp := simd.u8x16('&')
			for i + 16 <= n {
				chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
				hit :=
					simd.lanes_eq(chunk, v_quote) |
					simd.lanes_eq(chunk, v_bsl) |
					simd.lanes_eq(chunk, v_lf) |
					simd.lanes_eq(chunk, v_cr) |
					simd.lanes_eq(chunk, v_ff) |
					simd.lanes_eq(chunk, v_nul) |
					simd.lanes_eq(chunk, v_amp)
				mask := transmute(u16)simd.extract_msbs(hit)
				if mask != 0 {
					tz := u32(intrinsics.count_trailing_zeros(mask))
					if !has_non_ascii && tz > 0 {
						hi_mask := transmute(u16)simd.extract_msbs(chunk)
						valid_mask := (u16(1) << tz) - 1
						if (hi_mask & valid_mask) != 0 {
							has_non_ascii = true
						}
					}
					p := u32(i) + tz
					return p, _classify_string_stop(raw[p], quote), has_non_ascii
				}
				if !has_non_ascii && transmute(u16)simd.extract_msbs(chunk) != 0 {
					has_non_ascii = true
				}
				i += 16
			}
		} else {
			for i + 16 <= n {
				chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
				hit :=
					simd.lanes_eq(chunk, v_quote) |
					simd.lanes_eq(chunk, v_bsl) |
					simd.lanes_eq(chunk, v_lf) |
					simd.lanes_eq(chunk, v_cr) |
					simd.lanes_eq(chunk, v_ff) |
					simd.lanes_eq(chunk, v_nul)
				mask := transmute(u16)simd.extract_msbs(hit)
				if mask != 0 {
					tz := u32(intrinsics.count_trailing_zeros(mask))
					if !has_non_ascii && tz > 0 {
						hi_mask := transmute(u16)simd.extract_msbs(chunk)
						valid_mask := (u16(1) << tz) - 1
						if (hi_mask & valid_mask) != 0 {
							has_non_ascii = true
						}
					}
					p := u32(i) + tz
					return p, _classify_string_stop(raw[p], quote), has_non_ascii
				}
				if !has_non_ascii && transmute(u16)simd.extract_msbs(chunk) != 0 {
					has_non_ascii = true
				}
				i += 16
			}
		}
	}

	for i < n {
		b := raw[i]
		if b == quote {
			return u32(i), .Quote, has_non_ascii
		}
		if b == '\\' {
			return u32(i), .Backslash, has_non_ascii
		}
		if CSS_NEWLINE_LUT[b] {
			return u32(i), .Newline, has_non_ascii
		}
		if b == 0 {
			return u32(i), .Nul, has_non_ascii
		}
		if html_quote_entities && b == '&' {
			return u32(i), .Amp, has_non_ascii
		}
		if b >= 0x80 {
			has_non_ascii = true
		}
		i += 1
	}
	return u32(n), .Eof, has_non_ascii
}

// Match an HTML quote character reference at bytes[pos:] (&quot;, &#34;, &#x22;, &apos;, &#39;, &#x27;).
@(require_results)
match_html_quote_entity :: proc "contextless" (
	bytes: []u8,
	pos: u32,
) -> (
	quote: u8,
	byte_len: u32,
	ok: bool,
) #no_bounds_check {
	n := len(bytes)
	p := int(pos)
	if p >= n || bytes[p] != '&' {
		return 0, 0, false
	}
	rem := n - p
	if rem < 5 {
		return 0, 0, false
	}

	b1 := bytes[p + 1]
	if b1 == '#' {
		// Numeric entities: &#34; &#39; &#x22; &#x27; (ASCII case-insensitive x, optional leading zeros).
		i := p + 2
		b2 := bytes[i]
		if b2 == 'x' || b2 == 'X' {
			i += 1
			for i < n && bytes[i] == '0' {
				i += 1
			}
			if i + 2 < n && bytes[i + 2] == ';' {
				span_len := (i + 3) - p
				if span_len > int(max(u32)) {
					return 0, 0, false
				}
				if bytes[i] == '2' && bytes[i + 1] == '2' {
					return '"', u32(span_len), true
				}
				if bytes[i] == '2' && bytes[i + 1] == '7' {
					return '\'', u32(span_len), true
				}
			}
			return 0, 0, false
		}
		for i < n && bytes[i] == '0' {
			i += 1
		}
		if i + 2 < n && bytes[i + 2] == ';' {
			span_len := (i + 3) - p
			if span_len > int(max(u32)) {
				return 0, 0, false
			}
			if bytes[i] == '3' && bytes[i + 1] == '4' {
				return '"', u32(span_len), true
			}
			if bytes[i] == '3' && bytes[i + 1] == '9' {
				return '\'', u32(span_len), true
			}
		}
		return 0, 0, false
	}

	// Named entities: &quot; and &apos; (ASCII case-insensitive).
	if rem >= 6 && bytes[p + 5] == ';' {
		c1 := b1 | 0x20
		c2 := bytes[p + 2] | 0x20
		c3 := bytes[p + 3] | 0x20
		c4 := bytes[p + 4] | 0x20
		if c1 == 'q' && c2 == 'u' && c3 == 'o' && c4 == 't' {
			return '"', 6, true
		}
		if c1 == 'a' && c2 == 'p' && c3 == 'o' && c4 == 's' {
			return '\'', 6, true
		}
	}

	return 0, 0, false
}

@(private = "file", require_results)
_classify_string_stop :: #force_inline proc "contextless" (b, quote: u8) -> String_Scan_Stop {
	if b == quote {
		return .Quote
	}
	if b == '\\' {
		return .Backslash
	}
	if b == 0 {
		return .Nul
	}
	if b == '&' {
		return .Amp
	}
	return .Newline
}
