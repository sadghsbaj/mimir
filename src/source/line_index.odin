#+vet explicit-allocators
package source

import "base:intrinsics"
import "core:mem"
import "core:simd"

// Line terminator recognition mode for Line_Index.
Line_Break_Mode :: enum u8 {
	Standard_CRLF  = 0, // \n, \r\n, lone \r
	ECMAScript_All = 1, // \n, \r\n, lone \r, U+2028 (LS), U+2029 (PS)
}

// Column unit encoding for line_col_to_offset; zero value is LSP default (.Utf16).
Position_Encoding :: enum u8 {
	Utf16 = 0,
	Utf8  = 1,
	Utf32 = 2,
}

// 0-based line and column coordinates within a source buffer.
Line_Col :: struct {
	line:      u32,
	col_utf8:  u32,
	col_utf16: u32,
}

#assert(size_of(Line_Col) == 12 && align_of(Line_Col) == 4)

// Compact offset-to-line index with O(log L) line lookup and O(1) ASCII UTF-16 columns.
Line_Index :: struct {
	line_starts: []u32,
	allocator:   mem.Allocator,
	mode:        Line_Break_Mode,
	is_ascii:    bool,
	built:       bool,
}

// Build (or rebuild) li over text in a single pass.
// Frees any prior line_starts owned by li before populating the new index.
@(require_results)
line_index_build :: proc(
	li: ^Line_Index,
	text: string,
	mode: Line_Break_Mode = .Standard_CRLF,
	allocator: mem.Allocator = context.allocator,
) -> mem.Allocator_Error {
	if li.line_starts != nil {
		line_index_destroy(li)
	}

	bytes := transmute([]u8)text
	n := len(bytes)

	initial_cap := 1 if n == 0 else n / 48 + 16
	starts: [dynamic]u32
	starts.allocator = allocator
	if alloc_err := non_zero_reserve(&starts, initial_cap); alloc_err != .None {
		return alloc_err
	}

	is_ascii: bool
	scan_err: mem.Allocator_Error
	if mode == .Standard_CRLF {
		is_ascii, scan_err = scan_line_starts_crlf(bytes, &starts)
	} else {
		is_ascii, scan_err = scan_line_starts_ecmascript(bytes, &starts)
	}
	if scan_err != .None {
		delete(starts)
		return scan_err
	}

	shrink(&starts)

	li.line_starts = starts[:]
	li.allocator = allocator
	li.mode = mode
	li.is_ascii = is_ascii
	li.built = true
	return .None
}

@(private = "file")
scan_line_starts_crlf :: proc(
	#no_alias bytes: []u8,
	#no_alias starts: ^[dynamic]u32,
) -> (
	is_ascii: bool,
	err: mem.Allocator_Error,
) {
	n := len(bytes)
	raw_bytes := raw_data(bytes)
	raw_starts := raw_data(starts^)
	cap_starts := cap(starts^)
	raw_starts[0] = 0
	count := 1

	v_lf64 := simd.u8x64('\n')
	v_cr64 := simd.u8x64('\r')
	ascii_acc64 := simd.u8x64(0)

	i := 0
	for i + 64 <= n {
		chunk := intrinsics.unaligned_load((^simd.u8x64)(raw_bytes[i:]))
		ascii_acc64 |= chunk

		eq := simd.lanes_eq(chunk, v_lf64) | simd.lanes_eq(chunk, v_cr64)
		mask := transmute(u64)simd.extract_msbs(eq)
		if mask != 0 {
			if intrinsics.unlikely(count + 64 > cap_starts) {
				_ = non_zero_resize(starts, count)
				non_zero_reserve(starts, max(cap_starts * 2, count + 64)) or_return
				raw_starts = raw_data(starts^)
				cap_starts = cap(starts^)
			}

			for mask != 0 {
				bit := intrinsics.count_trailing_zeros(mask)
				mask &= mask - 1
				pos := i + int(bit)
				if intrinsics.likely(raw_bytes[pos] == '\n') {
					raw_starts[count] = u32(pos + 1)
					count += 1
				} else if pos + 1 < n && raw_bytes[pos + 1] == '\n' {
					raw_starts[count] = u32(pos + 2)
					count += 1
					if bit < 63 {
						mask &= mask - 1
					} else {
						i += 1
					}
				} else {
					raw_starts[count] = u32(pos + 1)
					count += 1
				}
			}
		}
		i += 64
	}

	v_lf := simd.u8x16('\n')
	v_cr := simd.u8x16('\r')
	ascii_acc := simd.u8x16(simd.reduce_or(ascii_acc64))

	for i + 16 <= n {
		chunk := intrinsics.unaligned_load((^simd.u8x16)(raw_bytes[i:]))
		ascii_acc |= chunk

		eq := simd.lanes_eq(chunk, v_lf) | simd.lanes_eq(chunk, v_cr)
		mask := transmute(u16)simd.extract_msbs(eq)
		if mask != 0 {
			if intrinsics.unlikely(count + 16 > cap_starts) {
				_ = non_zero_resize(starts, count)
				non_zero_reserve(starts, max(cap_starts * 2, count + 16)) or_return
				raw_starts = raw_data(starts^)
				cap_starts = cap(starts^)
			}

			for mask != 0 {
				bit := intrinsics.count_trailing_zeros(mask)
				mask &= mask - 1
				pos := i + int(bit)
				if intrinsics.likely(raw_bytes[pos] == '\n') {
					raw_starts[count] = u32(pos + 1)
					count += 1
				} else if pos + 1 < n && raw_bytes[pos + 1] == '\n' {
					raw_starts[count] = u32(pos + 2)
					count += 1
					if bit < 15 {
						mask &= mask - 1
					} else {
						i += 1
					}
				} else {
					raw_starts[count] = u32(pos + 1)
					count += 1
				}
			}
		}
		i += 16
	}

	or_bits := simd.reduce_or(ascii_acc)

	// Scalar tail for final < 16 bytes.
	if intrinsics.unlikely(count + (n - i) > cap_starts) {
		_ = non_zero_resize(starts, count)
		non_zero_reserve(starts, count + (n - i)) or_return
		raw_starts = raw_data(starts^)
	}
	for i < n {
		b := bytes[i]
		or_bits |= b
		if b == '\n' {
			i += 1
			raw_starts[count] = u32(i)
			count += 1
		} else if b == '\r' {
			if i + 1 < n && bytes[i + 1] == '\n' {
				i += 2
			} else {
				i += 1
			}
			raw_starts[count] = u32(i)
			count += 1
		} else {
			i += 1
		}
	}

	_ = non_zero_resize(starts, count)
	return (or_bits & 0x80) == 0, .None
}

@(private = "file")
scan_line_starts_ecmascript :: proc(
	#no_alias bytes: []u8,
	#no_alias starts: ^[dynamic]u32,
) -> (
	is_ascii: bool,
	err: mem.Allocator_Error,
) {
	n := len(bytes)
	raw_bytes := raw_data(bytes)
	raw_starts := raw_data(starts^)
	cap_starts := cap(starts^)
	raw_starts[0] = 0
	count := 1

	v_lf64 := simd.u8x64('\n')
	v_cr64 := simd.u8x64('\r')
	v_e2_64 := simd.u8x64(0xE2)
	ascii_acc64 := simd.u8x64(0)

	i := 0
	for i + 64 <= n {
		chunk := intrinsics.unaligned_load((^simd.u8x64)(raw_bytes[i:]))
		ascii_acc64 |= chunk

		eq :=
			simd.lanes_eq(chunk, v_lf64) |
			simd.lanes_eq(chunk, v_cr64) |
			simd.lanes_eq(chunk, v_e2_64)
		mask := transmute(u64)simd.extract_msbs(eq)
		if mask != 0 {
			if intrinsics.unlikely(count + 64 > cap_starts) {
				_ = non_zero_resize(starts, count)
				non_zero_reserve(starts, max(cap_starts * 2, count + 64)) or_return
				raw_starts = raw_data(starts^)
				cap_starts = cap(starts^)
			}

			for mask != 0 {
				bit := intrinsics.count_trailing_zeros(mask)
				mask &= mask - 1
				pos := i + int(bit)
				b := raw_bytes[pos]
				if intrinsics.likely(b == '\n') {
					raw_starts[count] = u32(pos + 1)
					count += 1
				} else if b == '\r' {
					if pos + 1 < n && raw_bytes[pos + 1] == '\n' {
						raw_starts[count] = u32(pos + 2)
						count += 1
						if bit < 63 {
							mask &= mask - 1
						} else {
							i += 1
						}
					} else {
						raw_starts[count] = u32(pos + 1)
						count += 1
					}
				} else if pos + 2 < n &&
					raw_bytes[pos + 1] == 0x80 &&
					(raw_bytes[pos + 2] == 0xA8 || raw_bytes[pos + 2] == 0xA9) {
					// b == 0xE2: U+2028 (LS) or U+2029 (PS).
					// 0x80/0xA8/0xA9 are disjoint from {\n, \r, 0xE2}, so continuation bytes
					// cannot spuriously re-match inside this chunk or the next chunk.
					raw_starts[count] = u32(pos + 3)
					count += 1
				}
			}
		}
		i += 64
	}

	v_lf := simd.u8x16('\n')
	v_cr := simd.u8x16('\r')
	v_e2 := simd.u8x16(0xE2)
	ascii_acc := simd.u8x16(simd.reduce_or(ascii_acc64))

	for i + 16 <= n {
		chunk := intrinsics.unaligned_load((^simd.u8x16)(raw_bytes[i:]))
		ascii_acc |= chunk

		eq := simd.lanes_eq(chunk, v_lf) | simd.lanes_eq(chunk, v_cr) | simd.lanes_eq(chunk, v_e2)
		mask := transmute(u16)simd.extract_msbs(eq)
		if mask != 0 {
			if intrinsics.unlikely(count + 16 > cap_starts) {
				_ = non_zero_resize(starts, count)
				non_zero_reserve(starts, max(cap_starts * 2, count + 16)) or_return
				raw_starts = raw_data(starts^)
				cap_starts = cap(starts^)
			}

			for mask != 0 {
				bit := intrinsics.count_trailing_zeros(mask)
				mask &= mask - 1
				pos := i + int(bit)
				b := raw_bytes[pos]
				if intrinsics.likely(b == '\n') {
					raw_starts[count] = u32(pos + 1)
					count += 1
				} else if b == '\r' {
					if pos + 1 < n && raw_bytes[pos + 1] == '\n' {
						raw_starts[count] = u32(pos + 2)
						count += 1
						if bit < 15 {
							mask &= mask - 1
						} else {
							i += 1
						}
					} else {
						raw_starts[count] = u32(pos + 1)
						count += 1
					}
				} else if pos + 2 < n &&
					raw_bytes[pos + 1] == 0x80 &&
					(raw_bytes[pos + 2] == 0xA8 || raw_bytes[pos + 2] == 0xA9) {
					raw_starts[count] = u32(pos + 3)
					count += 1
				}
			}
		}
		i += 16
	}

	or_bits := simd.reduce_or(ascii_acc)

	// Scalar tail for final < 16 bytes.
	if intrinsics.unlikely(count + (n - i) > cap_starts) {
		_ = non_zero_resize(starts, count)
		non_zero_reserve(starts, count + (n - i)) or_return
		raw_starts = raw_data(starts^)
	}
	for i < n {
		b := raw_bytes[i]
		or_bits |= b
		if b == '\n' {
			i += 1
			raw_starts[count] = u32(i)
			count += 1
		} else if b == '\r' {
			if i + 1 < n && raw_bytes[i + 1] == '\n' {
				i += 2
			} else {
				i += 1
			}
			raw_starts[count] = u32(i)
			count += 1
		} else if b == 0xE2 &&
			i + 2 < n &&
			raw_bytes[i + 1] == 0x80 &&
			(raw_bytes[i + 2] == 0xA8 || raw_bytes[i + 2] == 0xA9) {
			or_bits |= raw_bytes[i + 1] | raw_bytes[i + 2]
			i += 3
			raw_starts[count] = u32(i)
			count += 1
		} else {
			i += 1
		}
	}

	_ = non_zero_resize(starts, count)
	return (or_bits & 0x80) == 0, .None
}

// Release line_starts via li.allocator and zero li.
line_index_destroy :: proc(li: ^Line_Index) {
	if li == nil {
		return
	}
	if li.line_starts != nil && li.allocator.procedure != nil {
		delete(li.line_starts, li.allocator)
	}
	li^ = {}
}

// Return total number of lines indexed (0 if unbuilt).
@(require_results)
line_index_line_count :: #force_inline proc "contextless" (li: ^Line_Index) -> u32 {
	if li == nil || !li.built {
		return 0
	}
	return u32(len(li.line_starts))
}

// Return 0-based line number for byte offset in O(log L) time.
// Clamps offsets beyond the buffer end to the last line.
@(require_results)
line_index_line_of :: proc "contextless" (li: ^Line_Index, offset: u32) -> u32 {
	if li == nil || !li.built || len(li.line_starts) == 0 {
		return 0
	}
	lo: u32 = 0
	hi := u32(len(li.line_starts))
	for lo + 1 < hi {
		mid := lo + (hi - lo) / 2
		if li.line_starts[mid] <= offset {
			lo = mid
		} else {
			hi = mid
		}
	}
	return lo
}

// Convert byte offset to 0-based Line_Col.
// Normalizes offsets landing on the '\n' byte of a "\r\n" sequence to the preceding '\r'.
@(require_results)
line_index_offset_to_line_col :: proc "contextless" (
	li: ^Line_Index,
	text: string,
	offset: u32,
) -> Line_Col {
	if li == nil || !li.built || len(li.line_starts) == 0 {
		return {}
	}

	off := normalize_offset_for_crlf(text, offset)
	line := line_index_line_of(li, off)
	line_start := li.line_starts[line]
	col_utf8 := off - line_start

	if li.is_ascii {
		return Line_Col{line = line, col_utf8 = col_utf8, col_utf16 = col_utf8}
	}

	col_utf16 := count_utf16_units(text[line_start:off])
	return Line_Col{line = line, col_utf8 = col_utf8, col_utf16 = col_utf16}
}

// Convert 0-based (line, col) in the requested encoding back to a byte offset.
// Returns (0, false) if line >= line_count or col is past the line content end.
@(require_results)
line_index_line_col_to_offset :: proc "contextless" (
	li: ^Line_Index,
	text: string,
	line, col: u32,
	enc: Position_Encoding = .Utf16,
) -> (u32, bool) {
	if li == nil || !li.built || line >= u32(len(li.line_starts)) {
		return 0, false
	}

	start, end := line_content_bounds(li, text, line)
	return col_to_offset_in_range(text, start, end, col, enc, li.is_ascii)
}

// Return the slice of text for 0-based line with trailing line terminator stripped.
@(require_results)
line_index_line_text :: proc "contextless" (
	li: ^Line_Index,
	text: string,
	line: u32,
) -> (string, bool) {
	if li == nil || !li.built || line >= u32(len(li.line_starts)) {
		return "", false
	}

	start, end := line_content_bounds(li, text, line)
	if uint(end) > uint(len(text)) || start > end {
		return "", false
	}
	return text[start:end], true
}

// --- Internal shared helpers (package-private) ---

@(private = "package")
normalize_offset_for_crlf :: #force_inline proc "contextless" (text: string, offset: u32) -> u32 {
	off := min(offset, u32(len(text)))
	if off > 0 && off < u32(len(text)) && text[off] == '\n' && text[off - 1] == '\r' {
		off -= 1
	}
	return off
}

@(private = "package")
count_utf16_units :: #force_inline proc "contextless" (s: string) -> u32 {
	units: u32 = 0
	for b in transmute([]u8)s {
		units += u32((b & 0xC0) != 0x80) + u32(b >= 0xF0)
	}
	return units
}

@(private = "package")
strip_line_break_end :: proc "contextless" (
	text: string,
	start, raw_end: u32,
	mode: Line_Break_Mode,
) -> u32 {
	end := min(raw_end, u32(len(text)))
	if end <= start {
		return start
	}
	if text[end - 1] == '\n' {
		end -= 1
		if end > start && text[end - 1] == '\r' {
			end -= 1
		}
		return end
	}
	if text[end - 1] == '\r' {
		return end - 1
	}
	if mode == .ECMAScript_All &&
		end - start >= 3 &&
		text[end - 3] == 0xE2 &&
		text[end - 2] == 0x80 &&
		(text[end - 1] == 0xA8 || text[end - 1] == 0xA9) {
		return end - 3
	}
	return end
}

@(private = "file")
line_content_bounds :: proc "contextless" (
	li: ^Line_Index,
	text: string,
	line: u32,
) -> (u32, u32) {
	start := li.line_starts[line]
	raw_end: u32
	if int(line) + 1 < len(li.line_starts) {
		raw_end = li.line_starts[line + 1]
	} else {
		raw_end = u32(len(text))
	}
	return start, strip_line_break_end(text, start, raw_end, li.mode)
}

@(private = "package")
col_to_offset_in_range :: proc "contextless" (
	text: string,
	start, end: u32,
	col: u32,
	enc: Position_Encoding,
	is_ascii: bool,
) -> (u32, bool) {
	if uint(end) > uint(len(text)) || start > end {
		return 0, false
	}

	line_len := end - start
	if enc == .Utf8 || is_ascii {
		if col > line_len {
			return 0, false
		}
		return start + col, true
	}

	switch enc {
	case .Utf16:
		units: u32 = 0
		pos := start
		for pos < end {
			if units == col {
				return pos, true
			}
			b := text[pos]
			char_bytes: u32 = 1
			char_units: u32 = 1
			if b < 0x80 {
				char_bytes = 1
				char_units = 1
			} else if b < 0xC0 {
				char_bytes = 1
				char_units = 0
			} else if b < 0xE0 {
				char_bytes = 2
				char_units = 1
			} else if b < 0xF0 {
				char_bytes = 3
				char_units = 1
			} else {
				char_bytes = 4
				char_units = 2
			}
			if pos + char_bytes > end {
				char_bytes = end - pos
			}
			if units + char_units > col {
				// col lands inside a UTF-16 surrogate pair; clamp to the scalar boundary.
				return pos, true
			}
			units += char_units
			pos += char_bytes
		}
		if units == col {
			return end, true
		}
		return 0, false

	case .Utf32:
		cp: u32 = 0
		pos := start
		for pos < end {
			if cp == col {
				return pos, true
			}
			b := text[pos]
			char_bytes: u32 = 1
			if b < 0x80 {
				char_bytes = 1
				cp += 1
			} else if b < 0xC0 {
				char_bytes = 1
			} else if b < 0xE0 {
				char_bytes = 2
				cp += 1
			} else if b < 0xF0 {
				char_bytes = 3
				cp += 1
			} else {
				char_bytes = 4
				cp += 1
			}
			if pos + char_bytes > end {
				char_bytes = end - pos
			}
			pos += char_bytes
		}
		if cp == col {
			return end, true
		}
		return 0, false

	case .Utf8:
		if col > line_len {
			return 0, false
		}
		return start + col, true
	}

	return 0, false
}
