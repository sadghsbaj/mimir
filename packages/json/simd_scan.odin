#+vet explicit-allocators
package mimir_json

import "base:intrinsics"
import "core:simd"

// Stop reason reported by scan_string_simd.
@(private)
String_Scan_Stop :: enum u8 {
	Eof       = 0,
	Quote     = 1,
	Backslash = 2,
	Control   = 3,
}

// 256-byte LUT for exact RFC 8259 JSON whitespace: SP (0x20), TAB (0x09), LF (0x0A), CR (0x0D).
@(private, rodata, align = 64)
JSON_WS_LUT := [256]bool{
	' '  = true,
	'\t' = true,
	'\n' = true,
	'\r' = true,
}

// Scan contiguous RFC 8259 whitespace starting at start using a 4-byte scalar peel + 16-byte NEON.
@(private, require_results)
scan_ws_simd :: proc "contextless" (
	#no_alias bytes: []u8,
	start: u32,
) -> u32 #no_bounds_check {
	n := len(bytes)
	i := int(start)
	if i >= n {
		return u32(n)
	}
	raw := raw_data(bytes)

	// Fast exit for minified JSON (0 whitespace bytes).
	if !JSON_WS_LUT[raw[i]] {
		return u32(i)
	}
	i += 1

	// Peel up to 3 more scalar bytes (4 total) for short pretty-printed gaps before entering NEON.
	if i + 16 <= n {
		peel_end := i + 3
		for i < peel_end {
			if !JSON_WS_LUT[raw[i]] {
				return u32(i)
			}
			i += 1
		}
		if i + 16 <= n {
			v_sp := simd.u8x16(' ')
			v_tb := simd.u8x16('\t')
			v_lf := simd.u8x16('\n')
			v_cr := simd.u8x16('\r')

			for i + 16 <= n {
				chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
				is_ws :=
					simd.lanes_eq(chunk, v_sp) |
					simd.lanes_eq(chunk, v_tb) |
					simd.lanes_eq(chunk, v_lf) |
					simd.lanes_eq(chunk, v_cr)
				bad := ~transmute(u16)simd.extract_msbs(is_ws)
				if bad != 0 {
					return u32(i + int(intrinsics.count_trailing_zeros(bad)))
				}
				i += 16
			}
		}
	}

	for i < n && JSON_WS_LUT[raw[i]] {
		i += 1
	}
	return u32(i)
}

// Scan a JSON string body starting at start (immediately after opening `"` or after an escape)
// until `"`, `\`, an unescaped control byte (< 0x20), or EOF.
// Simultaneously tracks whether any non-ASCII byte (>= 0x80) occurred before stop_pos.
// Peels chunk 0 inline (~95% of short JSON keys/strings end within 16 bytes) and delegates
// >= 16-byte strings and short-buffer tails out of line.
@(private, require_results)
scan_string_simd :: #force_inline proc "contextless" (
	#no_alias bytes: []u8,
	start: u32,
) -> (
	stop_pos: u32,
	stop_kind: String_Scan_Stop,
	has_non_ascii: bool,
) #no_bounds_check {
	n := len(bytes)
	i := int(start)
	raw := raw_data(bytes)

	if i + 16 <= n {
		chunk0 := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
		hit0 :=
			simd.lanes_eq(chunk0, simd.u8x16('"')) |
			simd.lanes_eq(chunk0, simd.u8x16('\\')) |
			simd.lanes_lt(chunk0, simd.u8x16(0x20))
		mask0 := transmute(u16)simd.extract_msbs(hit0)
		if mask0 != 0 {
			tz := u32(intrinsics.count_trailing_zeros(mask0))
			if tz > 0 && simd.reduce_max(chunk0) >= 0x80 {
				hi_mask := transmute(u16)simd.extract_msbs(chunk0)
				valid_mask := (u16(1) << tz) - 1
				has_non_ascii = (hi_mask & valid_mask) != 0
			}
			p := u32(i) + tz
			b := raw[p]
			if b == '"' {
				return p, .Quote, has_non_ascii
			}
			if b == '\\' {
				return p, .Backslash, has_non_ascii
			}
			return p, .Control, has_non_ascii
		}
		return scan_string_simd_long(bytes, u32(i + 16), chunk0)
	}

	return scan_string_scalar(bytes, start, false)
}

@(private = "file", require_results)
scan_string_simd_long :: proc "contextless" (
	#no_alias bytes: []u8,
	start: u32,
	initial_non_ascii: simd.u8x16,
) -> (
	stop_pos: u32,
	stop_kind: String_Scan_Stop,
	has_non_ascii: bool,
) #no_bounds_check {
	n := len(bytes)
	i := int(start)
	raw := raw_data(bytes)

	v_quote := simd.u8x16('"')
	v_bsl := simd.u8x16('\\')
	v_ctrl := simd.u8x16(0x20)
	non_ascii_acc := initial_non_ascii

	for i + 16 <= n {
		chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
		hit :=
			simd.lanes_eq(chunk, v_quote) |
			simd.lanes_eq(chunk, v_bsl) |
			simd.lanes_lt(chunk, v_ctrl)
		mask := transmute(u16)simd.extract_msbs(hit)
		if mask != 0 {
			tz := u32(intrinsics.count_trailing_zeros(mask))
			if simd.reduce_max(non_ascii_acc) >= 0x80 {
				has_non_ascii = true
			} else if tz > 0 && simd.reduce_max(chunk) >= 0x80 {
				hi_mask := transmute(u16)simd.extract_msbs(chunk)
				valid_mask := (u16(1) << tz) - 1
				if (hi_mask & valid_mask) != 0 {
					has_non_ascii = true
				}
			}
			p := u32(i) + tz
			b := raw[p]
			if b == '"' {
				return p, .Quote, has_non_ascii
			}
			if b == '\\' {
				return p, .Backslash, has_non_ascii
			}
			return p, .Control, has_non_ascii
		}
		non_ascii_acc |= chunk
		i += 16
	}
	return scan_string_scalar(bytes, u32(i), simd.reduce_max(non_ascii_acc) >= 0x80)
}

@(private = "file", require_results)
scan_string_scalar :: proc "contextless" (
	#no_alias bytes: []u8,
	start: u32,
	initial_non_ascii: bool,
) -> (
	stop_pos: u32,
	stop_kind: String_Scan_Stop,
	has_non_ascii: bool,
) #no_bounds_check {
	n := len(bytes)
	i := int(start)
	raw := raw_data(bytes)
	has_non_ascii = initial_non_ascii

	for i < n {
		b := raw[i]
		if b == '"' {
			return u32(i), .Quote, has_non_ascii
		}
		if b == '\\' {
			return u32(i), .Backslash, has_non_ascii
		}
		if b < 0x20 {
			return u32(i), .Control, has_non_ascii
		}
		if b >= 0x80 {
			has_non_ascii = true
		}
		i += 1
	}
	return u32(n), .Eof, has_non_ascii
}

// Scan a JSONC line comment body starting at start (immediately after `//`) until `\n`, `\r`, or EOF.
// Does not consume the terminating line break.
@(private, require_results)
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

		for i + 16 <= n {
			chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
			hit := simd.lanes_eq(chunk, v_lf) | simd.lanes_eq(chunk, v_cr)
			mask := transmute(u16)simd.extract_msbs(hit)
			if mask != 0 {
				return u32(i + int(intrinsics.count_trailing_zeros(mask)))
			}
			i += 16
		}
	}

	for i < n {
		b := raw[i]
		if b == '\n' || b == '\r' {
			break
		}
		i += 1
	}
	return u32(i)
}

// Scan a JSONC block comment body starting at start (immediately after `/*`) until `*/` or EOF.
// When terminated == true, end points immediately past `*/`; otherwise end == len(bytes).
@(private, require_results)
scan_block_comment_simd :: proc "contextless" (
	#no_alias bytes: []u8,
	start: u32,
) -> (
	end: u32,
	terminated: bool,
) #no_bounds_check {
	n := len(bytes)
	i := int(start)
	raw := raw_data(bytes)

	if i + 16 <= n {
		v_star := simd.u8x16('*')

		for i + 16 <= n {
			chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
			star_mask := transmute(u16)simd.extract_msbs(simd.lanes_eq(chunk, v_star))
			for star_mask != 0 {
				bit := int(intrinsics.count_trailing_zeros(star_mask))
				star_mask &= star_mask - 1
				p := i + bit
				if p + 1 < n && raw[p + 1] == '/' {
					return u32(p + 2), true
				}
			}
			i += 16
		}
	}

	for i < n {
		if raw[i] == '*' && i + 1 < n && raw[i + 1] == '/' {
			return u32(i + 2), true
		}
		i += 1
	}
	return u32(n), false
}
