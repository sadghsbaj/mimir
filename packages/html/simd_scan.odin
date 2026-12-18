#+vet explicit-allocators
package mimir_html

import "base:intrinsics"
import "core:simd"

// Scan forward in `src[start:end]` for the next HTML text stop byte:
// `'<'`, `'&'`, `'\r'`, or `'\x00'`.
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
		v_cr  := simd.u8x16('\r')
		v_nul := simd.u8x16(0)
		for i + 16 <= end {
			chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
			hit :=
				simd.lanes_eq(chunk, v_lt) |
				simd.lanes_eq(chunk, v_amp) |
				simd.lanes_eq(chunk, v_cr) |
				simd.lanes_eq(chunk, v_nul)
			mask := transmute(u16)simd.extract_msbs(hit)
			if mask != 0 {
				return i + int(intrinsics.count_trailing_zeros(mask))
			}
			i += 16
		}
	}
	for i < end {
		b := raw[i]
		if b == '<' || b == '&' || b == '\r' || b == 0 {
			return i
		}
		i += 1
	}
	return end
}

// Scan forward in `src[start:end]` for the next HTML text stop byte including `'{'` (template mode).
@(require_results)
simd_find_text_stop_template :: proc "contextless" (src: string, start, end: int) -> int #no_bounds_check {
	i := start
	if i >= end {
		return end
	}
	raw := raw_data(src)
	if i + 16 <= end {
		v_lt  := simd.u8x16('<')
		v_amp := simd.u8x16('&')
		v_lb  := simd.u8x16('{')
		v_cr  := simd.u8x16('\r')
		v_nul := simd.u8x16(0)
		for i + 16 <= end {
			chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
			hit :=
				simd.lanes_eq(chunk, v_lt) |
				simd.lanes_eq(chunk, v_amp) |
				simd.lanes_eq(chunk, v_lb) |
				simd.lanes_eq(chunk, v_cr) |
				simd.lanes_eq(chunk, v_nul)
			mask := transmute(u16)simd.extract_msbs(hit)
			if mask != 0 {
				return i + int(intrinsics.count_trailing_zeros(mask))
			}
			i += 16
		}
	}
	for i < end {
		b := raw[i]
		if b == '<' || b == '&' || b == '{' || b == '\r' || b == 0 {
			return i
		}
		i += 1
	}
	return end
}

// Scan forward in `src[start:end]` for the next double-quoted attribute value stop byte:
// `'"'`, `'&'`, `'\r'`, or `'\x00'`.
@(require_results)
simd_find_attr_double_stop :: proc "contextless" (src: string, start, end: int) -> int #no_bounds_check {
	i := start
	if i >= end {
		return end
	}
	raw := raw_data(src)
	if i + 16 <= end {
		v_qt  := simd.u8x16('"')
		v_amp := simd.u8x16('&')
		v_cr  := simd.u8x16('\r')
		v_nul := simd.u8x16(0)
		for i + 16 <= end {
			chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
			hit :=
				simd.lanes_eq(chunk, v_qt) |
				simd.lanes_eq(chunk, v_amp) |
				simd.lanes_eq(chunk, v_cr) |
				simd.lanes_eq(chunk, v_nul)
			mask := transmute(u16)simd.extract_msbs(hit)
			if mask != 0 {
				return i + int(intrinsics.count_trailing_zeros(mask))
			}
			i += 16
		}
	}
	for i < end {
		b := raw[i]
		if b == '"' || b == '&' || b == '\r' || b == 0 {
			return i
		}
		i += 1
	}
	return end
}

// Scan forward in `src[start:end]` for the next single-quoted attribute value stop byte:
// `'\''`, `'&'`, `'\r'`, or `'\x00'`.
@(require_results)
simd_find_attr_single_stop :: proc "contextless" (src: string, start, end: int) -> int #no_bounds_check {
	i := start
	if i >= end {
		return end
	}
	raw := raw_data(src)
	if i + 16 <= end {
		v_qt  := simd.u8x16('\'')
		v_amp := simd.u8x16('&')
		v_cr  := simd.u8x16('\r')
		v_nul := simd.u8x16(0)
		for i + 16 <= end {
			chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
			hit :=
				simd.lanes_eq(chunk, v_qt) |
				simd.lanes_eq(chunk, v_amp) |
				simd.lanes_eq(chunk, v_cr) |
				simd.lanes_eq(chunk, v_nul)
			mask := transmute(u16)simd.extract_msbs(hit)
			if mask != 0 {
				return i + int(intrinsics.count_trailing_zeros(mask))
			}
			i += 16
		}
	}
	for i < end {
		b := raw[i]
		if b == '\'' || b == '&' || b == '\r' || b == 0 {
			return i
		}
		i += 1
	}
	return end
}

// Scan forward in `src[start:end]` for the next comment-interesting byte:
// `'-'`, `'<'`, `'\r'`, or `'\x00'`.
@(require_results)
simd_find_comment_dash :: proc "contextless" (src: string, start, end: int) -> int #no_bounds_check {
	i := start
	if i >= end {
		return end
	}
	raw := raw_data(src)
	if i + 16 <= end {
		v_dash := simd.u8x16('-')
		v_lt   := simd.u8x16('<')
		v_cr   := simd.u8x16('\r')
		v_nul  := simd.u8x16(0)
		for i + 16 <= end {
			chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
			hit :=
				simd.lanes_eq(chunk, v_dash) |
				simd.lanes_eq(chunk, v_lt) |
				simd.lanes_eq(chunk, v_cr) |
				simd.lanes_eq(chunk, v_nul)
			mask := transmute(u16)simd.extract_msbs(hit)
			if mask != 0 {
				return i + int(intrinsics.count_trailing_zeros(mask))
			}
			i += 16
		}
	}
	for i < end {
		b := raw[i]
		if b == '-' || b == '<' || b == '\r' || b == 0 {
			return i
		}
		i += 1
	}
	return end
}

// Scan forward in `src[start:end]` for the next RAWTEXT / Script data stop byte:
// `'<'`, `'\r'`, or `'\x00'`.
@(require_results)
simd_find_rawtext_lt :: proc "contextless" (src: string, start, end: int) -> int #no_bounds_check {
	i := start
	if i >= end {
		return end
	}
	raw := raw_data(src)
	if i + 16 <= end {
		v_lt  := simd.u8x16('<')
		v_cr  := simd.u8x16('\r')
		v_nul := simd.u8x16(0)
		for i + 16 <= end {
			chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
			hit :=
				simd.lanes_eq(chunk, v_lt) |
				simd.lanes_eq(chunk, v_cr) |
				simd.lanes_eq(chunk, v_nul)
			mask := transmute(u16)simd.extract_msbs(hit)
			if mask != 0 {
				return i + int(intrinsics.count_trailing_zeros(mask))
			}
			i += 16
		}
	}
	for i < end {
		b := raw[i]
		if b == '<' || b == '\r' || b == 0 {
			return i
		}
		i += 1
	}
	return end
}

// Scan forward in `src[start:end]` for the next Script-escaped stop byte:
// `'<'`, `'-'`, `'\r'`, or `'\x00'`.
@(require_results)
simd_find_script_escaped_stop :: proc "contextless" (src: string, start, end: int) -> int #no_bounds_check {
	i := start
	if i >= end {
		return end
	}
	raw := raw_data(src)
	if i + 16 <= end {
		v_lt   := simd.u8x16('<')
		v_dash := simd.u8x16('-')
		v_cr   := simd.u8x16('\r')
		v_nul  := simd.u8x16(0)
		for i + 16 <= end {
			chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
			hit :=
				simd.lanes_eq(chunk, v_lt) |
				simd.lanes_eq(chunk, v_dash) |
				simd.lanes_eq(chunk, v_cr) |
				simd.lanes_eq(chunk, v_nul)
			mask := transmute(u16)simd.extract_msbs(hit)
			if mask != 0 {
				return i + int(intrinsics.count_trailing_zeros(mask))
			}
			i += 16
		}
	}
	for i < end {
		b := raw[i]
		if b == '<' || b == '-' || b == '\r' || b == 0 {
			return i
		}
		i += 1
	}
	return end
}

// Scan forward in `src[start:end]` for the next CDATA stop byte:
// `']'`, `'\r'`, or `'\x00'`.
@(require_results)
simd_find_cdata_stop :: proc "contextless" (src: string, start, end: int) -> int #no_bounds_check {
	i := start
	if i >= end {
		return end
	}
	raw := raw_data(src)
	if i + 16 <= end {
		v_rb  := simd.u8x16(']')
		v_cr  := simd.u8x16('\r')
		v_nul := simd.u8x16(0)
		for i + 16 <= end {
			chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
			hit :=
				simd.lanes_eq(chunk, v_rb) |
				simd.lanes_eq(chunk, v_cr) |
				simd.lanes_eq(chunk, v_nul)
			mask := transmute(u16)simd.extract_msbs(hit)
			if mask != 0 {
				return i + int(intrinsics.count_trailing_zeros(mask))
			}
			i += 16
		}
	}
	for i < end {
		b := raw[i]
		if b == ']' || b == '\r' || b == 0 {
			return i
		}
		i += 1
	}
	return end
}

// Skip HTML whitespace bytes (`' '`, `'\t'`, `'\n'`, `'\f'`, `'\r'`) using 16-byte SIMD vectors.
@(require_results)
simd_skip_html_ws :: proc "contextless" (src: string, start, end: int) -> int #no_bounds_check {
	i := start
	if i >= end {
		return end
	}
	raw := raw_data(src)
	if i + 16 <= end {
		v_sp := simd.u8x16(' ')
		v_tb := simd.u8x16('\t')
		v_lf := simd.u8x16('\n')
		v_ff := simd.u8x16('\f')
		v_cr := simd.u8x16('\r')
		for i + 16 <= end {
			chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
			is_ws :=
				simd.lanes_eq(chunk, v_sp) |
				simd.lanes_eq(chunk, v_tb) |
				simd.lanes_eq(chunk, v_lf) |
				simd.lanes_eq(chunk, v_ff) |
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
		if !is_html_whitespace(raw[i]) {
			return i
		}
		i += 1
	}
	return end
}

// Scan `src[start:end]` for the first ASCII uppercase byte `'A'..='Z'`.
// Returns `end` if the slice contains no ASCII uppercase letters (zero-copy lowercase fast path).
@(require_results)
simd_find_uppercase :: proc "contextless" (src: string, start, end: int) -> int #no_bounds_check {
	i := start
	if i >= end {
		return end
	}
	raw := raw_data(src)
	if i + 16 <= end {
		v_a := simd.u8x16('A')
		v_z := simd.u8x16('Z')
		for i + 16 <= end {
			chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
			is_up := simd.lanes_ge(chunk, v_a) & simd.lanes_le(chunk, v_z)
			mask := transmute(u16)simd.extract_msbs(is_up)
			if mask != 0 {
				return i + int(intrinsics.count_trailing_zeros(mask))
			}
			i += 16
		}
	}
	for i < end {
		b := raw[i]
		if b >= 'A' && b <= 'Z' {
			return i
		}
		i += 1
	}
	return end
}
