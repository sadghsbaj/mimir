#+vet explicit-allocators
package str

import "base:intrinsics"
import "core:io"
import "core:mem"
import "core:simd"
import "core:unicode/utf8"

// Canonical WTF-8 string representing ECMAScript UTF-16 code-unit sequences.
// Invariants:
// - Unicode scalars (0..0xD7FF, 0xE000..0x10FFFF) use standard UTF-8 (1-4 bytes).
// - Lone surrogates (0xD800..0xDFFF) use 3-byte WTF-8 encoding: 0xED, 0xA0..0xBF, 0x80..0xBF.
// - A lead surrogate (0xD800..0xDBFF) is never immediately followed by a trail surrogate (0xDC00..0xDFFF).
JS_String :: distinct string
#assert(size_of(JS_String) == 16 && align_of(JS_String) == 8)

JS_String_Builder :: struct {
	buf:                [dynamic]u8,
	pending_lead:       u16,
	has_lone_surrogate: bool,
	non_ascii:          bool,
}

@(require_results)
js_builder_init :: proc(
	b: ^JS_String_Builder,
	allocator: mem.Allocator,
	initial_cap := 0,
) -> mem.Allocator_Error {
	b^ = {}
	buf, err := make([dynamic]u8, 0, initial_cap, allocator)
	if err != nil {
		return err
	}
	b.buf = buf
	return nil
}

js_builder_destroy :: proc(b: ^JS_String_Builder) {
	delete(b.buf)
	b^ = {}
}

js_builder_reset :: proc(b: ^JS_String_Builder) {
	clear(&b.buf)
	b.pending_lead = 0
	b.has_lone_surrogate = false
	b.non_ascii = false
}

@(require_results)
js_builder_push_byte :: proc(b: ^JS_String_Builder, c: u8) -> mem.Allocator_Error {
	if err := _flush_pending_lead(b); err != nil {
		return err
	}
	if c >= 0x80 {
		b.non_ascii = true
	}
	_, err := append(&b.buf, c)
	return err
}

// Appends a valid UTF-8 string. Empty strings do not flush a pending lead surrogate.
@(require_results)
js_builder_push_str :: proc(b: ^JS_String_Builder, s: string) -> mem.Allocator_Error {
	if len(s) == 0 {
		return nil
	}
	if err := _flush_pending_lead(b); err != nil {
		return err
	}
	if !b.non_ascii && _bytes_has_non_ascii(transmute([]u8)s) {
		b.non_ascii = true
	}
	_, err := append(&b.buf, s)
	return err
}

@(require_results)
js_builder_push_rune :: proc(b: ^JS_String_Builder, r: rune) -> mem.Allocator_Error {
	if r >= 0xD800 && r <= 0xDFFF {
		return js_builder_push_code_unit(b, u16(r))
	}
	if err := _flush_pending_lead(b); err != nil {
		return err
	}
	if r >= 0 && r < 0x80 {
		_, err := append(&b.buf, u8(r))
		return err
	}
	b.non_ascii = true
	encoded, n := utf8.encode_rune(r)
	_, err := append(&b.buf, ..encoded[:n])
	return err
}

@(require_results)
js_builder_push_code_unit :: proc(b: ^JS_String_Builder, unit: u16) -> mem.Allocator_Error {
	if unit >= 0xD800 && unit <= 0xDBFF {
		if err := _flush_pending_lead(b); err != nil {
			return err
		}
		b.pending_lead = unit
		b.non_ascii = true
		return nil
	}
	if unit >= 0xDC00 && unit <= 0xDFFF {
		b.non_ascii = true
		if b.pending_lead != 0 {
			cp := _combine_surrogates(b.pending_lead, unit)
			encoded, n := utf8.encode_rune(cp)
			_, err := append(&b.buf, ..encoded[:n])
			if err != nil {
				return err
			}
			b.pending_lead = 0
			return nil
		}
		surr := _encode_surrogate(unit)
		_, err := append(&b.buf, ..surr[:])
		if err != nil {
			return err
		}
		b.has_lone_surrogate = true
		return nil
	}
	if err := _flush_pending_lead(b); err != nil {
		return err
	}
	if unit < 0x80 {
		_, err := append(&b.buf, u8(unit))
		return err
	}
	b.non_ascii = true
	encoded, n := utf8.encode_rune(rune(unit))
	_, err := append(&b.buf, ..encoded[:n])
	return err
}

// Appends a canonical WTF-8 JS_String, repairing lead+trail surrogates across boundaries
// and preserving accurate has_lone_surrogate tracking.
@(require_results)
js_builder_push_js_str :: proc(b: ^JS_String_Builder, s: JS_String) -> mem.Allocator_Error {
	if len(s) == 0 {
		return nil
	}

	raw := transmute([]u8)s

	if b.pending_lead != 0 {
		if _starts_with_trail_surrogate(raw) {
			trail := _decode_surrogate(raw[0], raw[1], raw[2])
			cp := _combine_surrogates(b.pending_lead, trail)
			encoded, n := utf8.encode_rune(cp)
			_, err := append(&b.buf, ..encoded[:n])
			if err != nil {
				return err
			}
			b.pending_lead = 0
			b.non_ascii = true
			raw = raw[3:]
			if len(raw) == 0 {
				return nil
			}
		} else {
			if err := _flush_pending_lead(b); err != nil {
				return err
			}
		}
	}

	trailing_lead: u16 = 0
	body := raw
	if _ends_with_lead_surrogate(raw) {
		n := len(raw)
		trailing_lead = _decode_surrogate(raw[n - 3], raw[n - 2], raw[n - 1])
		body = raw[:n - 3]
	}

	if len(body) > 0 {
		_, err := append(&b.buf, ..body)
		if err != nil {
			return err
		}
		if !b.non_ascii && _bytes_has_non_ascii(body) {
			b.non_ascii = true
		}
		if !b.has_lone_surrogate && _bytes_have_lone_surrogate(body) {
			b.has_lone_surrogate = true
		}
	}

	if trailing_lead != 0 {
		b.pending_lead = trailing_lead
		b.non_ascii = true
	}

	return nil
}

// Flushes any pending lead surrogate and returns a view into b.buf.
@(require_results)
js_builder_finish :: proc(
	b: ^JS_String_Builder,
) -> (
	s: JS_String,
	has_lone_surrogate: bool,
	err: mem.Allocator_Error,
) {
	if flush_err := _flush_pending_lead(b); flush_err != nil {
		return JS_String(""), b.has_lone_surrogate, flush_err
	}
	return JS_String(string(b.buf[:])), b.has_lone_surrogate, nil
}

// Flushes any pending lead surrogate and returns a newly allocated copy owned by allocator.
@(require_results)
js_builder_finish_clone :: proc(
	b: ^JS_String_Builder,
	allocator: mem.Allocator,
) -> (
	s: JS_String,
	has_lone_surrogate: bool,
	err: mem.Allocator_Error,
) {
	if flush_err := _flush_pending_lead(b); flush_err != nil {
		return JS_String(""), b.has_lone_surrogate, flush_err
	}
	if len(b.buf) == 0 {
		return JS_String(""), b.has_lone_surrogate, nil
	}
	cloned, alloc_err := non_zero_make([]u8, len(b.buf), allocator)
	if alloc_err != nil {
		return JS_String(""), b.has_lone_surrogate, alloc_err
	}
	copy(cloned, b.buf[:])
	return JS_String(string(cloned)), b.has_lone_surrogate, nil
}

@(require_results)
js_str_has_lone_surrogate :: proc "contextless" (s: JS_String) -> bool {
	return _bytes_have_lone_surrogate(transmute([]u8)s)
}

@(require_results)
js_str_as_utf8 :: proc "contextless" (s: JS_String) -> (string, bool) {
	if js_str_has_lone_surrogate(s) {
		return "", false
	}
	return string(s), true
}

// Returns the ECMAScript UTF-16 code unit length of a canonical WTF-8 JS_String.
@(require_results)
js_str_len_utf16 :: proc "contextless" (s: JS_String) -> u32 {
	raw := transmute([]u8)s
	n := len(raw)
	i := 0
	units: u32 = 0

	lead_thresh := simd.i8x16(-64)
	four_byte_thresh := simd.u8x16(0xF0)
	ones := simd.u8x16(1)

	for i + 16 <= n {
		chunk := intrinsics.unaligned_load((^simd.u8x16)(raw_data(raw[i:])))
		if intrinsics.likely(simd.reduce_max(chunk) < 0x80) {
			units += 16
		} else {
			is_lead := simd.lanes_ge(transmute(simd.i8x16)chunk, lead_thresh)
			is_4b := simd.lanes_ge(chunk, four_byte_thresh)
			counts := simd.add(simd.bit_and(is_lead, ones), simd.bit_and(is_4b, ones))
			units += u32(simd.reduce_add_ordered(counts))
		}
		i += 16
	}

	if i + 8 <= n {
		w := intrinsics.unaligned_load((^u64)(raw_data(raw[i:])))
		if (w & 0x8080_8080_8080_8080) == 0 {
			units += 8
			i += 8
		}
	}

	for ; i < n; i += 1 {
		b := raw[i]
		if i8(b) >= -64 {
			units += 1
			if b >= 0xF0 {
				units += 1
			}
		}
	}

	return units
}

@(private = "file", rodata)
HEX_UPPER := [16]u8{'0', '1', '2', '3', '4', '5', '6', '7', '8', '9', 'A', 'B', 'C', 'D', 'E', 'F'}

// Writes s with control characters, double quotes, backslashes, and lone surrogates escaped,
// producing guaranteed valid UTF-8 output.
@(require_results)
js_str_write_escaped :: proc(w: io.Writer, s: JS_String) -> io.Error {
	raw := transmute([]u8)s
	n := len(raw)
	run_start := 0
	i := 0

	for i < n {
		b := raw[i]

		if b == '"' || b == '\\' || b < 0x20 || b == 0x7F {
			if i > run_start {
				if _, err := io.write_full(w, raw[run_start:i]); err != nil {
					return err
				}
			}

			switch b {
			case '"':
				esc := [2]u8{'\\', '"'}
				if _, err := io.write_full(w, esc[:]); err != nil {
					return err
				}
			case '\\':
				esc := [2]u8{'\\', '\\'}
				if _, err := io.write_full(w, esc[:]); err != nil {
					return err
				}
			case '\b':
				esc := [2]u8{'\\', 'b'}
				if _, err := io.write_full(w, esc[:]); err != nil {
					return err
				}
			case '\f':
				esc := [2]u8{'\\', 'f'}
				if _, err := io.write_full(w, esc[:]); err != nil {
					return err
				}
			case '\n':
				esc := [2]u8{'\\', 'n'}
				if _, err := io.write_full(w, esc[:]); err != nil {
					return err
				}
			case '\r':
				esc := [2]u8{'\\', 'r'}
				if _, err := io.write_full(w, esc[:]); err != nil {
					return err
				}
			case '\t':
				esc := [2]u8{'\\', 't'}
				if _, err := io.write_full(w, esc[:]); err != nil {
					return err
				}
			case:
				esc := [6]u8{'\\', 'u', '0', '0', HEX_UPPER[(b >> 4) & 0x0F], HEX_UPPER[b & 0x0F]}
				if _, err := io.write_full(w, esc[:]); err != nil {
					return err
				}
			}

			i += 1
			run_start = i
			continue
		}

		if b == 0xED && i + 2 < n && _is_surrogate_bytes(raw[i], raw[i + 1], raw[i + 2]) {
			if i > run_start {
				if _, err := io.write_full(w, raw[run_start:i]); err != nil {
					return err
				}
			}
			cp := _decode_surrogate(raw[i], raw[i + 1], raw[i + 2])
			esc := [6]u8{
				'\\',
				'u',
				HEX_UPPER[(cp >> 12) & 0x0F],
				HEX_UPPER[(cp >> 8) & 0x0F],
				HEX_UPPER[(cp >> 4) & 0x0F],
				HEX_UPPER[cp & 0x0F],
			}
			if _, err := io.write_full(w, esc[:]); err != nil {
				return err
			}
			i += 3
			run_start = i
			continue
		}

		i += 1
	}

	if run_start < n {
		if _, err := io.write_full(w, raw[run_start:]); err != nil {
			return err
		}
	}

	return nil
}

@(private = "file", require_results)
_flush_pending_lead :: proc(b: ^JS_String_Builder) -> mem.Allocator_Error {
	if b.pending_lead == 0 {
		return nil
	}
	surr := _encode_surrogate(b.pending_lead)
	_, err := append(&b.buf, ..surr[:])
	if err != nil {
		return err
	}
	b.pending_lead = 0
	b.has_lone_surrogate = true
	b.non_ascii = true
	return nil
}

@(private = "file", require_results)
_encode_surrogate :: #force_inline proc "contextless" (cp: u16) -> [3]u8 {
	return [3]u8{
		0xED,
		0xA0 | u8((cp >> 6) & 0x1F),
		0x80 | u8(cp & 0x3F),
	}
}

@(private = "file", require_results)
_is_surrogate_bytes :: #force_inline proc "contextless" (b0, b1, b2: u8) -> bool {
	return b0 == 0xED && b1 >= 0xA0 && b1 <= 0xBF && (b2 & 0xC0) == 0x80
}

@(private = "file", require_results)
_starts_with_trail_surrogate :: #force_inline proc "contextless" (raw: []u8) -> bool {
	return len(raw) >= 3 && raw[0] == 0xED && raw[1] >= 0xB0 && raw[1] <= 0xBF && (raw[2] & 0xC0) == 0x80
}

@(private = "file", require_results)
_ends_with_lead_surrogate :: #force_inline proc "contextless" (raw: []u8) -> bool {
	n := len(raw)
	return n >= 3 && raw[n - 3] == 0xED && raw[n - 2] >= 0xA0 && raw[n - 2] <= 0xAF && (raw[n - 1] & 0xC0) == 0x80
}

@(private = "file", require_results)
_decode_surrogate :: #force_inline proc "contextless" (b0, b1, b2: u8) -> u16 {
	_ = b0
	return u16(0xD800) | (u16(b1 & 0x1F) << 6) | u16(b2 & 0x3F)
}

@(private = "file", require_results)
_combine_surrogates :: #force_inline proc "contextless" (lead, trail: u16) -> rune {
	return rune(0x10000) + ((rune(lead) - 0xD800) << 10) + (rune(trail) - 0xDC00)
}

@(private = "file", require_results)
_bytes_has_non_ascii :: #force_inline proc "contextless" (raw: []u8) -> bool {
	n := len(raw)
	i := 0
	for i + 16 <= n {
		chunk := intrinsics.unaligned_load((^simd.u8x16)(raw_data(raw[i:])))
		if simd.reduce_max(chunk) >= 0x80 {
			return true
		}
		i += 16
	}
	if i + 8 <= n {
		w := intrinsics.unaligned_load((^u64)(raw_data(raw[i:])))
		if (w & 0x8080_8080_8080_8080) != 0 {
			return true
		}
		i += 8
	}
	for ; i < n; i += 1 {
		if raw[i] >= 0x80 {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_bytes_have_lone_surrogate :: proc "contextless" (raw: []u8) -> bool {
	n := len(raw)
	i := 0
	ed_vec := simd.u8x16(0xED)

	for i + 16 <= n {
		chunk := intrinsics.unaligned_load((^simd.u8x16)(raw_data(raw[i:])))
		eq := simd.lanes_eq(chunk, ed_vec)
		if intrinsics.unlikely(simd.reduce_or(eq) != 0) {
			mask := transmute(u16)simd.extract_msbs(eq)
			for mask != 0 {
				bit := int(intrinsics.count_trailing_zeros(mask))
				pos := i + bit
				if pos + 2 < n && _is_surrogate_bytes(raw[pos], raw[pos + 1], raw[pos + 2]) {
					return true
				}
				mask &= mask - 1
			}
		}
		i += 16
	}

	for ; i + 2 < n; i += 1 {
		if raw[i] == 0xED && _is_surrogate_bytes(raw[i], raw[i + 1], raw[i + 2]) {
			return true
		}
	}
	return false
}
