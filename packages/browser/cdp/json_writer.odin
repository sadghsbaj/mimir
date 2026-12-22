#+vet explicit-allocators
package browser_cdp

import "core:fmt"
import "core:math"
import "core:mem"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"

JSON_WRITER_MAX_DEPTH :: 64

JSON_Writer :: struct {
	buf:        [dynamic]u8,
	need_comma: [JSON_WRITER_MAX_DEPTH]bool,
	depth:      int,
	expect_val: bool,
	err:        bool, // Sticky error flag set on OOM or nesting depth >= JSON_WRITER_MAX_DEPTH.
}

jw_init :: proc(w: ^JSON_Writer, cap_hint: int, allocator: mem.Allocator) -> mem.Allocator_Error {
	w^ = {}
	buf, err := make([dynamic]u8, 0, max(cap_hint, 64), allocator)
	if err != .None {
		w.err = true
		return err
	}
	w.buf = buf
	return .None
}

jw_destroy :: proc(w: ^JSON_Writer) {
	if w == nil {
		return
	}
	delete(w.buf)
	w^ = {}
}

jw_reset :: proc(w: ^JSON_Writer) {
	clear(&w.buf)
	w.depth = 0
	w.expect_val = false
	w.err = false
	w.need_comma[0] = false
}

@(require_results)
jw_ok :: proc "contextless" (w: ^JSON_Writer) -> bool {
	return w != nil && !w.err
}

@(require_results)
jw_string :: proc "contextless" (w: ^JSON_Writer) -> string {
	return string(w.buf[:])
}

@(private = "file")
jw_append_bytes :: proc(w: ^JSON_Writer, data: []u8) {
	if w.err || len(data) == 0 {
		return
	}
	if _, aerr := append(&w.buf, ..data); aerr != .None {
		w.err = true
	}
}

@(private = "file")
jw_append_byte :: proc(w: ^JSON_Writer, b: u8) {
	if w.err {
		return
	}
	if _, aerr := append(&w.buf, b); aerr != .None {
		w.err = true
	}
}

@(private = "file")
jw_before_value :: proc(w: ^JSON_Writer) {
	if w.err {
		return
	}
	if w.expect_val {
		w.expect_val = false
		return
	}
	if w.depth > 0 && w.depth < JSON_WRITER_MAX_DEPTH {
		if w.need_comma[w.depth] {
			jw_append_byte(w, ',')
		}
		w.need_comma[w.depth] = true
	}
}

jw_begin_object :: proc(w: ^JSON_Writer) {
	if w.err {
		return
	}
	if w.depth + 1 >= JSON_WRITER_MAX_DEPTH {
		w.err = true
		return
	}
	jw_before_value(w)
	jw_append_byte(w, '{')
	w.depth += 1
	w.need_comma[w.depth] = false
}

jw_end_object :: proc(w: ^JSON_Writer) {
	if w.err {
		return
	}
	if w.depth <= 0 {
		w.err = true
		return
	}
	w.depth -= 1
	jw_append_byte(w, '}')
}

jw_begin_array :: proc(w: ^JSON_Writer) {
	if w.err {
		return
	}
	if w.depth + 1 >= JSON_WRITER_MAX_DEPTH {
		w.err = true
		return
	}
	jw_before_value(w)
	jw_append_byte(w, '[')
	w.depth += 1
	w.need_comma[w.depth] = false
}

jw_end_array :: proc(w: ^JSON_Writer) {
	if w.err {
		return
	}
	if w.depth <= 0 {
		w.err = true
		return
	}
	w.depth -= 1
	jw_append_byte(w, ']')
}

// Write a strictly valid UTF-8 RFC 8259 escaped JSON string literal into `buf`.
// Invalid UTF-8 byte sequences are replaced with U+FFFD (\ufffd).
jw_write_escaped_string :: proc(buf: ^[dynamic]u8, s: string) -> bool {
	if _, err := append(buf, '"'); err != .None {
		return false
	}
	hex := "0123456789abcdef"
	i := 0
	for i < len(s) {
		ch := s[i]
		if ch < 0x80 {
			switch ch {
			case '"':
				if _, err := append(buf, '\\', '"'); err != .None { return false }
			case '\\':
				if _, err := append(buf, '\\', '\\'); err != .None { return false }
			case '\b':
				if _, err := append(buf, '\\', 'b'); err != .None { return false }
			case '\f':
				if _, err := append(buf, '\\', 'f'); err != .None { return false }
			case '\n':
				if _, err := append(buf, '\\', 'n'); err != .None { return false }
			case '\r':
				if _, err := append(buf, '\\', 'r'); err != .None { return false }
			case '\t':
				if _, err := append(buf, '\\', 't'); err != .None { return false }
			case:
				if ch < 0x20 {
					if _, err := append(buf, '\\', 'u', '0', '0', hex[(ch >> 4) & 0xF], hex[ch & 0xF]); err != .None {
						return false
					}
				} else {
					if _, err := append(buf, ch); err != .None { return false }
				}
			}
			i += 1
			continue
		}
		r, width := utf8.decode_rune_in_string(s[i:])
		if r == utf8.RUNE_ERROR && width == 1 {
			if _, err := append(buf, 0xEF, 0xBF, 0xBD); err != .None { return false }
			i += 1
		} else {
			if _, err := append(buf, ..transmute([]u8)s[i:i + width]); err != .None { return false }
			i += width
		}
	}
	if _, err := append(buf, '"'); err != .None {
		return false
	}
	return true
}

jw_key :: proc(w: ^JSON_Writer, key: string) {
	if w.err {
		return
	}
	if w.depth > 0 && w.depth < JSON_WRITER_MAX_DEPTH {
		if w.need_comma[w.depth] {
			jw_append_byte(w, ',')
		}
		w.need_comma[w.depth] = true
	}
	if !jw_write_escaped_string(&w.buf, key) {
		w.err = true
		return
	}
	jw_append_byte(w, ':')
	w.expect_val = true
}

jw_string_val :: proc(w: ^JSON_Writer, val: string) {
	if w.err {
		return
	}
	jw_before_value(w)
	if !jw_write_escaped_string(&w.buf, val) {
		w.err = true
	}
}

jw_int_val :: proc(w: ^JSON_Writer, val: i64) {
	if w.err {
		return
	}
	jw_before_value(w)
	tmp: [32]u8 = ---
	s := strconv.write_int(tmp[:], val, 10)
	jw_append_bytes(w, transmute([]u8)s)
}

jw_float_val :: proc(w: ^JSON_Writer, val: f64) {
	if w.err {
		return
	}
	jw_before_value(w)
	if math.is_nan(val) || math.is_inf(val) {
		jw_append_bytes(w, transmute([]u8)string("null"))
		return
	}
	tmp: [64]u8 = ---
	s := fmt.bprintf(tmp[:], "%g", val)
	jw_append_bytes(w, transmute([]u8)s)
}

jw_bool_val :: proc(w: ^JSON_Writer, val: bool) {
	if w.err {
		return
	}
	jw_before_value(w)
	lit := "true" if val else "false"
	jw_append_bytes(w, transmute([]u8)lit)
}

jw_null_val :: proc(w: ^JSON_Writer) {
	if w.err {
		return
	}
	jw_before_value(w)
	jw_append_bytes(w, transmute([]u8)string("null"))
}

jw_raw_val :: proc(w: ^JSON_Writer, raw_json: string) {
	if w.err {
		return
	}
	jw_before_value(w)
	if len(raw_json) == 0 {
		jw_append_bytes(w, transmute([]u8)string("null"))
		return
	}
	jw_append_bytes(w, transmute([]u8)raw_json)
}

jw_kv_string :: proc(w: ^JSON_Writer, key, val: string) {
	jw_key(w, key)
	jw_string_val(w, val)
}

jw_kv_int :: proc(w: ^JSON_Writer, key: string, val: i64) {
	jw_key(w, key)
	jw_int_val(w, val)
}

jw_kv_float :: proc(w: ^JSON_Writer, key: string, val: f64) {
	jw_key(w, key)
	jw_float_val(w, val)
}

jw_kv_bool :: proc(w: ^JSON_Writer, key: string, val: bool) {
	jw_key(w, key)
	jw_bool_val(w, val)
}

jw_kv_null :: proc(w: ^JSON_Writer, key: string) {
	jw_key(w, key)
	jw_null_val(w)
}

jw_kv_raw :: proc(w: ^JSON_Writer, key, raw_json: string) {
	jw_key(w, key)
	jw_raw_val(w, raw_json)
}

// Helper to append a strictly valid UTF-8 JSON-escaped string directly onto a `strings.Builder`.
sb_write_json_string :: proc(b: ^strings.Builder, s: string) {
	strings.write_byte(b, '"')
	hex := "0123456789abcdef"
	i := 0
	for i < len(s) {
		ch := s[i]
		if ch < 0x80 {
			switch ch {
			case '"':
				strings.write_string(b, `\"`)
			case '\\':
				strings.write_string(b, `\\`)
			case '\b':
				strings.write_string(b, `\b`)
			case '\f':
				strings.write_string(b, `\f`)
			case '\n':
				strings.write_string(b, `\n`)
			case '\r':
				strings.write_string(b, `\r`)
			case '\t':
				strings.write_string(b, `\t`)
			case:
				if ch < 0x20 {
					strings.write_string(b, `\u00`)
					strings.write_byte(b, hex[(ch >> 4) & 0xF])
					strings.write_byte(b, hex[ch & 0xF])
				} else {
					strings.write_byte(b, ch)
				}
			}
			i += 1
			continue
		}
		r, width := utf8.decode_rune_in_string(s[i:])
		if r == utf8.RUNE_ERROR && width == 1 {
			strings.write_rune(b, 0xFFFD)
			i += 1
		} else {
			strings.write_string(b, s[i:i + width])
			i += width
		}
	}
	strings.write_byte(b, '"')
}
