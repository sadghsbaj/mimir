#+vet explicit-allocators
package mimir_md

import "base:intrinsics"
import "core:simd"

// Scan forward from `start` in `src` for the next `\n` or `\r` using 16-byte SIMD vectors (NEON on ARM64).
// Returns the byte index of `\n`/`\r`, or `len(src)` if none is found.
@(require_results)
simd_find_line_end :: proc "contextless" (src: string, start: int) -> int #no_bounds_check {
	n := len(src)
	i := start
	if i >= n {
		return n
	}
	raw := raw_data(src)
	if i + 16 <= n {
		v_lf := simd.u8x16('\n')
		v_cr := simd.u8x16('\r')
		for i + 16 <= n {
			chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
			eq := simd.lanes_eq(chunk, v_lf) | simd.lanes_eq(chunk, v_cr)
			mask := transmute(u16)simd.extract_msbs(eq)
			if mask != 0 {
				return i + int(intrinsics.count_trailing_zeros(mask))
			}
			i += 16
		}
	}
	for i < n {
		b := raw[i]
		if b == '\n' || b == '\r' {
			return i
		}
		i += 1
	}
	return n
}

// Scan forward from `start` over leading `' '` and `'\t'` bytes using 16-byte SIMD vectors.
// Returns the index of the first byte that is neither `' '` nor `'\t'`, or `end`.
@(require_results)
simd_skip_spaces_tabs :: proc "contextless" (src: string, start, end: int) -> int #no_bounds_check {
	i := start
	if i >= end {
		return end
	}
	raw := raw_data(src)
	if i + 16 <= end {
		v_sp := simd.u8x16(' ')
		v_tb := simd.u8x16('\t')
		for i + 16 <= end {
			chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
			is_ws := simd.lanes_eq(chunk, v_sp) | simd.lanes_eq(chunk, v_tb)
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
		if b != ' ' && b != '\t' {
			return i
		}
		i += 1
	}
	return end
}

// Scan forward in `src[start:end]` for the next inline special byte:
// `'\\'`, `` '`' ``, `'*'`, `'_'`, `'['`, `']'`, `'!'`, `'<'`, `'&'`, `'\n'`, `'\r'`, or `'\x00'`.
// Uses 16-byte SIMD vectors for long plain-text runs.
@(require_results)
simd_find_inline_special :: proc "contextless" (src: string, start, end: int) -> int #no_bounds_check {
	i := start
	if i >= end {
		return end
	}
	raw := raw_data(src)
	if i + 16 <= end {
		v_bs   := simd.u8x16('\\')
		v_bt   := simd.u8x16('`')
		v_star := simd.u8x16('*')
		v_us   := simd.u8x16('_')
		v_lb   := simd.u8x16('[')
		v_rb   := simd.u8x16(']')
		v_bang := simd.u8x16('!')
		v_lt   := simd.u8x16('<')
		v_amp  := simd.u8x16('&')
		v_lf   := simd.u8x16('\n')
		v_cr   := simd.u8x16('\r')
		v_nul  := simd.u8x16(0)
		for i + 16 <= end {
			chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
			hit :=
				simd.lanes_eq(chunk, v_bs) |
				simd.lanes_eq(chunk, v_bt) |
				simd.lanes_eq(chunk, v_star) |
				simd.lanes_eq(chunk, v_us) |
				simd.lanes_eq(chunk, v_lb) |
				simd.lanes_eq(chunk, v_rb) |
				simd.lanes_eq(chunk, v_bang) |
				simd.lanes_eq(chunk, v_lt) |
				simd.lanes_eq(chunk, v_amp) |
				simd.lanes_eq(chunk, v_lf) |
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
		if (ASCII_CLASS_LUT[b] & ASCII_FLAG_INLINE_SPECIAL) != 0 || b == 0 {
			return i
		}
		i += 1
	}
	return end
}

// Scan forward in `src[start:end]` for the next inline special byte including GFM `'~'`.
// Used only when `.Strikethrough in opts.dialects`; pure CommonMark calls `simd_find_inline_special`.
@(require_results)
simd_find_inline_special_gfm :: proc "contextless" (src: string, start, end: int) -> int #no_bounds_check {
	i := start
	if i >= end {
		return end
	}
	raw := raw_data(src)
	if i + 16 <= end {
		v_bs    := simd.u8x16('\\')
		v_bt    := simd.u8x16('`')
		v_star  := simd.u8x16('*')
		v_us    := simd.u8x16('_')
		v_tilde := simd.u8x16('~')
		v_lb    := simd.u8x16('[')
		v_rb    := simd.u8x16(']')
		v_bang  := simd.u8x16('!')
		v_lt    := simd.u8x16('<')
		v_amp   := simd.u8x16('&')
		v_lf    := simd.u8x16('\n')
		v_cr    := simd.u8x16('\r')
		v_nul   := simd.u8x16(0)
		for i + 16 <= end {
			chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
			hit :=
				simd.lanes_eq(chunk, v_bs) |
				simd.lanes_eq(chunk, v_bt) |
				simd.lanes_eq(chunk, v_star) |
				simd.lanes_eq(chunk, v_us) |
				simd.lanes_eq(chunk, v_tilde) |
				simd.lanes_eq(chunk, v_lb) |
				simd.lanes_eq(chunk, v_rb) |
				simd.lanes_eq(chunk, v_bang) |
				simd.lanes_eq(chunk, v_lt) |
				simd.lanes_eq(chunk, v_amp) |
				simd.lanes_eq(chunk, v_lf) |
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
		if (ASCII_CLASS_LUT[b] & ASCII_FLAG_INLINE_SPECIAL) != 0 || b == '~' || b == 0 {
			return i
		}
		i += 1
	}
	return end
}

// Scan forward in `src[start:end]` for the next HTML-escapable byte (`'&'`, `'<'`, `'>'`, `'"'`).
// Returns the byte index of the match, or `end` if none is found.
@(require_results)
simd_find_html_escape :: proc "contextless" (src: string, start, end: int) -> int #no_bounds_check {
	i := start
	if i >= end {
		return end
	}
	raw := raw_data(src)
	if i + 16 <= end {
		v_amp := simd.u8x16('&')
		v_lt  := simd.u8x16('<')
		v_gt  := simd.u8x16('>')
		v_qt  := simd.u8x16('"')
		for i + 16 <= end {
			chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
			hit :=
				simd.lanes_eq(chunk, v_amp) |
				simd.lanes_eq(chunk, v_lt) |
				simd.lanes_eq(chunk, v_gt) |
				simd.lanes_eq(chunk, v_qt)
			mask := transmute(u16)simd.extract_msbs(hit)
			if mask != 0 {
				return i + int(intrinsics.count_trailing_zeros(mask))
			}
			i += 16
		}
	}
	for i < end {
		if (ASCII_CLASS_LUT[raw[i]] & ASCII_FLAG_HTML_ESCAPE) != 0 {
			return i
		}
		i += 1
	}
	return end
}

// Scan forward in `src[start:end]` for a single byte `target` using 16-byte SIMD vectors.
@(require_results)
simd_find_byte :: proc "contextless" (src: string, start, end: int, target: u8) -> int #no_bounds_check {
	i := start
	if i >= end {
		return end
	}
	raw := raw_data(src)
	if i + 16 <= end {
		v_t := simd.u8x16(target)
		for i + 16 <= end {
			chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
			eq := simd.lanes_eq(chunk, v_t)
			mask := transmute(u16)simd.extract_msbs(eq)
			if mask != 0 {
				return i + int(intrinsics.count_trailing_zeros(mask))
			}
			i += 16
		}
	}
	for i < end {
		if raw[i] == target {
			return i
		}
		i += 1
	}
	return end
}

// Scan forward in `src[start:end]` for the next GFM extended autolink trigger byte ('.', ':', '@')
// using 16-byte portable SIMD vectors. Returns the byte index of the trigger, or `end` if none.
@(require_results)
simd_find_autolink_trigger :: proc "contextless" (src: string, start, end: int) -> int #no_bounds_check {
	i := start
	if i >= end {
		return end
	}
	raw := raw_data(src)
	if i + 16 <= end {
		v_dot   := simd.u8x16('.')
		v_colon := simd.u8x16(':')
		v_at    := simd.u8x16('@')
		for i + 16 <= end {
			chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
			hit :=
				simd.lanes_eq(chunk, v_dot) |
				simd.lanes_eq(chunk, v_colon) |
				simd.lanes_eq(chunk, v_at)
			mask := transmute(u16)simd.extract_msbs(hit)
			if mask != 0 {
				return i + int(intrinsics.count_trailing_zeros(mask))
			}
			i += 16
		}
	}
	for i < end {
		b := raw[i]
		if b == '.' || b == ':' || b == '@' {
			return i
		}
		i += 1
	}
	return end
}
