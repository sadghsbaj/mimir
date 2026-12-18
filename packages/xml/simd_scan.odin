#+vet explicit-allocators
package mimir_xml

import "base:intrinsics"
import "core:simd"

// Scan forward in `src[start:end]` for the next XML text stop byte:
// `'<'`, `'&'`, `']'`, bytes `< 0x20` other than `'\t'` and `'\n'` (catches `'\r'` and illegal XML 1.0 control chars),
// or any non-ASCII byte `>= 0x80` (for UTF-8 / XML 1.0 Char validation).
@(require_results)
simd_find_text_stop :: proc "contextless" (src: string, start, end: int) -> int #no_bounds_check {
	i := start
	if i >= end {
		return end
	}
	raw := raw_data(src)
	if i + 16 <= end {
		v_lt  := simd.u8x16('<')
		v_amp := simd.u8x16('&')
		v_rb  := simd.u8x16(']')
		v_sp  := simd.u8x16(0x20)
		v_lf  := simd.u8x16('\n')
		v_tb  := simd.u8x16('\t')
		for i + 16 <= end {
			chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
			is_ctrl := simd.lanes_lt(chunk, v_sp) & ~simd.lanes_eq(chunk, v_lf) & ~simd.lanes_eq(chunk, v_tb)
			hit :=
				simd.lanes_eq(chunk, v_lt) |
				simd.lanes_eq(chunk, v_amp) |
				simd.lanes_eq(chunk, v_rb) |
				is_ctrl |
				chunk // MSB of chunk is already 1 iff byte >= 0x80
			mask := transmute(u16)simd.extract_msbs(hit)
			if mask != 0 {
				return i + int(intrinsics.count_trailing_zeros(mask))
			}
			i += 16
		}
	}
	for i < end {
		b := raw[i]
		if b == '<' || b == '&' || b == ']' || b >= 0x80 || (b < 0x20 && b != '\n' && b != '\t') {
			return i
		}
		i += 1
	}
	return end
}

// Scan forward in `src[start:end]` for the end of an ASCII XML NameChar run (`[A-Za-z0-9._:-]`).
// Exits immediately on any non-ASCII byte (`>= 0x80`) so the caller can validate Unicode XML 1.0 NameChar ranges.
@(require_results)
simd_find_name_end :: proc "contextless" (src: string, start, end: int) -> int #no_bounds_check {
	i := start
	if i >= end {
		return end
	}
	raw := raw_data(src)
	if i + 16 <= end {
		v_case  := simd.u8x16(0x20)
		v_a     := simd.u8x16('a')
		v_z     := simd.u8x16('z')
		v_0     := simd.u8x16('0')
		v_colon := simd.u8x16(':') // '0'..=':' covers '0'..='9' plus ':'
		v_dash  := simd.u8x16('-')
		v_dot   := simd.u8x16('.')
		v_under := simd.u8x16('_')
		for i + 16 <= end {
			chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
			lower := chunk | v_case
			is_alpha := simd.lanes_ge(lower, v_a) & simd.lanes_le(lower, v_z)
			is_dig_c := simd.lanes_ge(chunk, v_0) & simd.lanes_le(chunk, v_colon)
			is_punct := simd.lanes_eq(chunk, v_dash) | simd.lanes_eq(chunk, v_dot) | simd.lanes_eq(chunk, v_under)
			is_name := is_alpha | is_dig_c | is_punct
			mask := transmute(u16)simd.extract_msbs(is_name)
			if mask != 0xFFFF {
				non_name := (~mask) & 0xFFFF
				return i + int(intrinsics.count_trailing_zeros(non_name))
			}
			i += 16
		}
	}
	for i < end {
		if !is_ascii_name_char(raw[i]) {
			return i
		}
		i += 1
	}
	return end
}

// Fast combined NEON scan for ASCII XML QName characters `[A-Za-z0-9._:-]`, returning
// `(name_end, first_colon_pos, colon_count)` in a single pass. `first_colon_pos` is `-1` when no colon is seen.
@(require_results)
simd_scan_ascii_qname :: proc "contextless" (src: string, start, end: int) -> (name_end: int, first_colon: int, colon_count: int) #no_bounds_check {
	i := start
	first_colon = -1
	colon_count = 0
	if i >= end {
		return end, -1, 0
	}
	raw := raw_data(src)
	if i + 16 <= end {
		v_case  := simd.u8x16(0x20)
		v_a     := simd.u8x16('a')
		v_z     := simd.u8x16('z')
		v_0     := simd.u8x16('0')
		v_colon := simd.u8x16(':')
		v_dash  := simd.u8x16('-')
		v_dot   := simd.u8x16('.')
		v_under := simd.u8x16('_')
		for i + 16 <= end {
			chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
			lower := chunk | v_case
			is_alpha := simd.lanes_ge(lower, v_a) & simd.lanes_le(lower, v_z)
			is_dig_c := simd.lanes_ge(chunk, v_0) & simd.lanes_le(chunk, v_colon)
			is_punct := simd.lanes_eq(chunk, v_dash) | simd.lanes_eq(chunk, v_dot) | simd.lanes_eq(chunk, v_under)
			is_name := is_alpha | is_dig_c | is_punct
			mask := transmute(u16)simd.extract_msbs(is_name)
			c_mask := transmute(u16)simd.extract_msbs(simd.lanes_eq(chunk, v_colon))
			if mask != 0xFFFF {
				step := int(intrinsics.count_trailing_zeros((~mask) & 0xFFFF))
				if step > 0 {
					c_in := c_mask & ((u16(1) << u16(step)) - 1)
					if c_in != 0 {
						if first_colon < 0 {
							first_colon = i + int(intrinsics.count_trailing_zeros(c_in))
						}
						colon_count += int(intrinsics.count_ones(c_in))
					}
				}
				return i + step, first_colon, colon_count
			}
			if c_mask != 0 {
				if first_colon < 0 {
					first_colon = i + int(intrinsics.count_trailing_zeros(c_mask))
				}
				colon_count += int(intrinsics.count_ones(c_mask))
			}
			i += 16
		}
	}
	for i < end {
		b := raw[i]
		if !is_ascii_name_char(b) {
			return i, first_colon, colon_count
		}
		if b == ':' {
			if first_colon < 0 {
				first_colon = i
			}
			colon_count += 1
		}
		i += 1
	}
	return end, first_colon, colon_count
}

// Scan forward in `src[start:end]` for the next attribute-value stop byte for quote delimiter `quote` (`'"'` or `'\''`):
// `quote`, `'<'`, `'&'`, any byte `< 0x20` (catches `'\r'`, `'\n'`, `'\t'` for §3.3.3 normalization plus illegal control chars),
// or any non-ASCII byte `>= 0x80`.
@(require_results)
simd_find_attr_stop :: proc "contextless" (src: string, start, end: int, quote: u8) -> int #no_bounds_check {
	i := start
	if i >= end {
		return end
	}
	raw := raw_data(src)
	if i + 16 <= end {
		v_qt  := simd.u8x16(quote)
		v_lt  := simd.u8x16('<')
		v_amp := simd.u8x16('&')
		v_sp  := simd.u8x16(0x20)
		for i + 16 <= end {
			chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
			hit :=
				simd.lanes_eq(chunk, v_qt) |
				simd.lanes_eq(chunk, v_lt) |
				simd.lanes_eq(chunk, v_amp) |
				simd.lanes_lt(chunk, v_sp) |
				chunk // MSB is 1 iff byte >= 0x80
			mask := transmute(u16)simd.extract_msbs(hit)
			if mask != 0 {
				return i + int(intrinsics.count_trailing_zeros(mask))
			}
			i += 16
		}
	}
	for i < end {
		b := raw[i]
		if b == quote || b == '<' || b == '&' || b < 0x20 || b >= 0x80 {
			return i
		}
		i += 1
	}
	return end
}

// Scan forward in `src[start:end]` for the next comment stop byte:
// `'-'` (to detect `--` / `-->`), bytes `< 0x20` other than `'\t'`/`'\n'`, or non-ASCII `>= 0x80`.
@(require_results)
simd_find_comment_dash :: proc "contextless" (src: string, start, end: int) -> int #no_bounds_check {
	i := start
	if i >= end {
		return end
	}
	raw := raw_data(src)
	if i + 16 <= end {
		v_dash := simd.u8x16('-')
		v_sp   := simd.u8x16(0x20)
		v_lf   := simd.u8x16('\n')
		v_tb   := simd.u8x16('\t')
		for i + 16 <= end {
			chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
			is_ctrl := simd.lanes_lt(chunk, v_sp) & ~simd.lanes_eq(chunk, v_lf) & ~simd.lanes_eq(chunk, v_tb)
			hit := simd.lanes_eq(chunk, v_dash) | is_ctrl | chunk
			mask := transmute(u16)simd.extract_msbs(hit)
			if mask != 0 {
				return i + int(intrinsics.count_trailing_zeros(mask))
			}
			i += 16
		}
	}
	for i < end {
		b := raw[i]
		if b == '-' || b >= 0x80 || (b < 0x20 && b != '\n' && b != '\t') {
			return i
		}
		i += 1
	}
	return end
}

// Scan forward in `src[start:end]` for the next CDATA stop byte:
// `']'` (to detect `]]>`), bytes `< 0x20` other than `'\t'`/`'\n'`, or non-ASCII `>= 0x80`.
@(require_results)
simd_find_cdata_end :: proc "contextless" (src: string, start, end: int) -> int #no_bounds_check {
	i := start
	if i >= end {
		return end
	}
	raw := raw_data(src)
	if i + 16 <= end {
		v_rb := simd.u8x16(']')
		v_sp := simd.u8x16(0x20)
		v_lf := simd.u8x16('\n')
		v_tb := simd.u8x16('\t')
		for i + 16 <= end {
			chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
			is_ctrl := simd.lanes_lt(chunk, v_sp) & ~simd.lanes_eq(chunk, v_lf) & ~simd.lanes_eq(chunk, v_tb)
			hit := simd.lanes_eq(chunk, v_rb) | is_ctrl | chunk
			mask := transmute(u16)simd.extract_msbs(hit)
			if mask != 0 {
				return i + int(intrinsics.count_trailing_zeros(mask))
			}
			i += 16
		}
	}
	for i < end {
		b := raw[i]
		if b == ']' || b >= 0x80 || (b < 0x20 && b != '\n' && b != '\t') {
			return i
		}
		i += 1
	}
	return end
}

// Scan forward in `src[start:end]` for the next Processing Instruction stop byte:
// `'?'` (to detect `?>`), bytes `< 0x20` other than `'\t'`/`'\n'`, or non-ASCII `>= 0x80`.
@(require_results)
simd_find_pi_end :: proc "contextless" (src: string, start, end: int) -> int #no_bounds_check {
	i := start
	if i >= end {
		return end
	}
	raw := raw_data(src)
	if i + 16 <= end {
		v_q  := simd.u8x16('?')
		v_sp := simd.u8x16(0x20)
		v_lf := simd.u8x16('\n')
		v_tb := simd.u8x16('\t')
		for i + 16 <= end {
			chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
			is_ctrl := simd.lanes_lt(chunk, v_sp) & ~simd.lanes_eq(chunk, v_lf) & ~simd.lanes_eq(chunk, v_tb)
			hit := simd.lanes_eq(chunk, v_q) | is_ctrl | chunk
			mask := transmute(u16)simd.extract_msbs(hit)
			if mask != 0 {
				return i + int(intrinsics.count_trailing_zeros(mask))
			}
			i += 16
		}
	}
	for i < end {
		b := raw[i]
		if b == '?' || b >= 0x80 || (b < 0x20 && b != '\n' && b != '\t') {
			return i
		}
		i += 1
	}
	return end
}

// Skip XML 1.0 §2.3 whitespace (`' '`, `'\t'`, `'\n'`, `'\r'`) using 16-byte SIMD vectors.
@(require_results)
simd_skip_xml_ws :: proc "contextless" (src: string, start, end: int) -> int #no_bounds_check {
	i := start
	if i >= end {
		return end
	}
	raw := raw_data(src)
	// Fast scalar prefix for short runs (common 0..4 bytes of attribute spacing / indentation).
	for i < end && i < start + 4 {
		b := raw[i]
		if b != ' ' && b != '\t' && b != '\n' && b != '\r' {
			return i
		}
		i += 1
	}
	if i + 16 <= end {
		v_sp := simd.u8x16(' ')
		v_tb := simd.u8x16('\t')
		v_lf := simd.u8x16('\n')
		v_cr := simd.u8x16('\r')
		for i + 16 <= end {
			chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
			is_ws :=
				simd.lanes_eq(chunk, v_sp) |
				simd.lanes_eq(chunk, v_tb) |
				simd.lanes_eq(chunk, v_lf) |
				simd.lanes_eq(chunk, v_cr)
			mask := transmute(u16)simd.extract_msbs(is_ws)
			if mask != 0xFFFF {
				non_ws := (~mask) & 0xFFFF
				return i + int(intrinsics.count_trailing_zeros(non_ws))
			}
			i += 16
		}
	}
	for i < end {
		b := raw[i]
		if b != ' ' && b != '\t' && b != '\n' && b != '\r' {
			return i
		}
		i += 1
	}
	return end
}
