#+vet explicit-allocators
package mimir_yaml

import "base:intrinsics"
import "core:simd"

// Scan forward until `\n`, `\r`, or EOF using 16-byte ARM64 NEON vectors.
@(private, require_results)
scan_line_end_simd :: proc "contextless" (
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

// Skip contiguous ASCII space bytes (' ', 0x20) starting at start using a 4-byte scalar peel + NEON.
@(private, require_results)
scan_spaces_simd :: proc "contextless" (
	#no_alias bytes: []u8,
	start: u32,
) -> u32 #no_bounds_check {
	n := len(bytes)
	i := int(start)
	if i >= n {
		return u32(n)
	}
	raw := raw_data(bytes)

	if raw[i] != ' ' {
		return u32(i)
	}
	i += 1

	// Peel up to 3 more spaces (common 2-space and 4-space YAML indents exit without SIMD setup).
	if i + 16 <= n {
		peel_end := i + 3
		for i < peel_end {
			if raw[i] != ' ' {
				return u32(i)
			}
			i += 1
		}
		if i + 16 <= n {
			v_sp := simd.u8x16(' ')
			for i + 16 <= n {
				chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
				eq := simd.lanes_eq(chunk, v_sp)
				bad := ~transmute(u16)simd.extract_msbs(eq)
				if bad != 0 {
					return u32(i + int(intrinsics.count_trailing_zeros(bad)))
				}
				i += 16
			}
		}
	}

	for i < n && raw[i] == ' ' {
		i += 1
	}
	return u32(i)
}

// Skip contiguous inline whitespace (' ' or '\t') starting at start using scalar peel + NEON.
@(private, require_results)
scan_ws_inline_simd :: proc "contextless" (
	#no_alias bytes: []u8,
	start: u32,
) -> u32 #no_bounds_check {
	n := len(bytes)
	i := int(start)
	if i >= n {
		return u32(n)
	}
	raw := raw_data(bytes)

	b0 := raw[i]
	if b0 != ' ' && b0 != '\t' {
		return u32(i)
	}
	i += 1

	if i + 16 <= n {
		peel_end := i + 3
		for i < peel_end {
			b := raw[i]
			if b != ' ' && b != '\t' {
				return u32(i)
			}
			i += 1
		}
		if i + 16 <= n {
			v_sp := simd.u8x16(' ')
			v_tb := simd.u8x16('\t')
			for i + 16 <= n {
				chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
				is_ws := simd.lanes_eq(chunk, v_sp) | simd.lanes_eq(chunk, v_tb)
				bad := ~transmute(u16)simd.extract_msbs(is_ws)
				if bad != 0 {
					return u32(i + int(intrinsics.count_trailing_zeros(bad)))
				}
				i += 16
			}
		}
	}

	for i < n {
		b := raw[i]
		if b != ' ' && b != '\t' {
			break
		}
		i += 1
	}
	return u32(i)
}

// Scan a single-quoted scalar chunk until `'`, `\n`, `\r`, or EOF using NEON.
@(private, require_results)
scan_single_quoted_simd :: proc "contextless" (
	#no_alias bytes: []u8,
	start: u32,
) -> u32 #no_bounds_check {
	n := len(bytes)
	i := int(start)
	raw := raw_data(bytes)

	if i + 16 <= n {
		v_sq := simd.u8x16('\'')
		v_lf := simd.u8x16('\n')
		v_cr := simd.u8x16('\r')
		for i + 16 <= n {
			chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
			hit :=
				simd.lanes_eq(chunk, v_sq) |
				simd.lanes_eq(chunk, v_lf) |
				simd.lanes_eq(chunk, v_cr)
			mask := transmute(u16)simd.extract_msbs(hit)
			if mask != 0 {
				return u32(i + int(intrinsics.count_trailing_zeros(mask)))
			}
			i += 16
		}
	}

	for i < n {
		b := raw[i]
		if b == '\'' || b == '\n' || b == '\r' {
			break
		}
		i += 1
	}
	return u32(i)
}

// Scan a double-quoted scalar chunk until `"`, `\`, `\n`, `\r`, or control byte (< 0x20) using NEON.
@(private, require_results)
scan_double_quoted_simd :: proc "contextless" (
	#no_alias bytes: []u8,
	start: u32,
) -> u32 #no_bounds_check {
	n := len(bytes)
	i := int(start)
	raw := raw_data(bytes)

	if i + 16 <= n {
		v_dq := simd.u8x16('"')
		v_bs := simd.u8x16('\\')
		v_ctrl := simd.u8x16(0x20)
		for i + 16 <= n {
			chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
			hit :=
				simd.lanes_eq(chunk, v_dq) |
				simd.lanes_eq(chunk, v_bs) |
				simd.lanes_lt(chunk, v_ctrl)
			mask := transmute(u16)simd.extract_msbs(hit)
			if mask != 0 {
				return u32(i + int(intrinsics.count_trailing_zeros(mask)))
			}
			i += 16
		}
	}

	for i < n {
		b := raw[i]
		if b == '"' || b == '\\' || b < 0x20 {
			break
		}
		i += 1
	}
	return u32(i)
}

// Scan a plain scalar segment until a potential terminator (`:`, `#`, ` `, `\t`, `\n`, `\r`,
// or in flow context `,`, `[`, `]`, `{`, `}`) or EOF using NEON.
// Simultaneously reports whether any non-ASCII byte (>= 0x80) occurred before the stop position.
@(private, require_results)
scan_plain_stop_simd :: proc "contextless" (
	#no_alias bytes: []u8,
	start: u32,
	in_flow: bool,
) -> (
	stop: u32,
	has_non_ascii: bool,
) #no_bounds_check {
	n := len(bytes)
	i := int(start)
	raw := raw_data(bytes)

	if i + 16 <= n {
		v_sp := simd.u8x16(' ')
		v_tb := simd.u8x16('\t')
		v_lf := simd.u8x16('\n')
		v_cr := simd.u8x16('\r')
		v_co := simd.u8x16(':')
		v_ha := simd.u8x16('#')
		non_ascii_acc := simd.u8x16(0)

		if !in_flow {
			for i + 16 <= n {
				chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
				hit :=
					simd.lanes_eq(chunk, v_sp) |
					simd.lanes_eq(chunk, v_tb) |
					simd.lanes_eq(chunk, v_lf) |
					simd.lanes_eq(chunk, v_cr) |
					simd.lanes_eq(chunk, v_co) |
					simd.lanes_eq(chunk, v_ha)
				mask := transmute(u16)simd.extract_msbs(hit)
				if mask != 0 {
					tz := u32(intrinsics.count_trailing_zeros(mask))
					if simd.reduce_max(non_ascii_acc) >= 0x80 {
						has_non_ascii = true
					} else if tz > 0 && simd.reduce_max(chunk) >= 0x80 {
						hi := transmute(u16)simd.extract_msbs(chunk)
						valid := (u16(1) << tz) - 1
						has_non_ascii = (hi & valid) != 0
					}
					return u32(i) + tz, has_non_ascii
				}
				non_ascii_acc |= chunk
				i += 16
			}
		} else {
			v_cm := simd.u8x16(',')
			v_lb := simd.u8x16('[')
			v_rb := simd.u8x16(']')
			v_lc := simd.u8x16('{')
			v_rc := simd.u8x16('}')
			for i + 16 <= n {
				chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
				hit :=
					simd.lanes_eq(chunk, v_sp) |
					simd.lanes_eq(chunk, v_tb) |
					simd.lanes_eq(chunk, v_lf) |
					simd.lanes_eq(chunk, v_cr) |
					simd.lanes_eq(chunk, v_co) |
					simd.lanes_eq(chunk, v_ha) |
					simd.lanes_eq(chunk, v_cm) |
					simd.lanes_eq(chunk, v_lb) |
					simd.lanes_eq(chunk, v_rb) |
					simd.lanes_eq(chunk, v_lc) |
					simd.lanes_eq(chunk, v_rc)
				mask := transmute(u16)simd.extract_msbs(hit)
				if mask != 0 {
					tz := u32(intrinsics.count_trailing_zeros(mask))
					if simd.reduce_max(non_ascii_acc) >= 0x80 {
						has_non_ascii = true
					} else if tz > 0 && simd.reduce_max(chunk) >= 0x80 {
						hi := transmute(u16)simd.extract_msbs(chunk)
						valid := (u16(1) << tz) - 1
						has_non_ascii = (hi & valid) != 0
					}
					return u32(i) + tz, has_non_ascii
				}
				non_ascii_acc |= chunk
				i += 16
			}
		}
		has_non_ascii = simd.reduce_max(non_ascii_acc) >= 0x80
	}

	if !in_flow {
		for i < n {
			b := raw[i]
			switch b {
			case ' ', '\t', '\n', '\r', ':', '#':
				return u32(i), has_non_ascii
			}
			if b >= 0x80 {
				has_non_ascii = true
			}
			i += 1
		}
	} else {
		for i < n {
			b := raw[i]
			switch b {
			case ' ', '\t', '\n', '\r', ':', '#', ',', '[', ']', '{', '}':
				return u32(i), has_non_ascii
			}
			if b >= 0x80 {
				has_non_ascii = true
			}
			i += 1
		}
	}
	return u32(n), has_non_ascii
}
