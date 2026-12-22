#+vet explicit-allocators
package browser_cdp

import "core:fmt"
import "core:math"
import "core:mem"
import "core:strconv"
import "core:strings"

JSON_WRITER_MAX_DEPTH :: 64

JSON_Writer :: struct {
	buf:        [dynamic]u8,
	need_comma: [JSON_WRITER_MAX_DEPTH]bool,
	depth:      int,
	expect_val: bool,
}

jw_init :: proc(w: ^JSON_Writer, cap_hint: int, allocator: mem.Allocator) -> mem.Allocator_Error {
	w^ = {}
	buf, err := make([dynamic]u8, 0, max(cap_hint, 64), allocator)
	if err != .None {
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
	w.need_comma[0] = false
}

@(require_results)
jw_string :: proc "contextless" (w: ^JSON_Writer) -> string {
	return string(w.buf[:])
}

@(private = "file")
jw_before_value :: proc(w: ^JSON_Writer) {
	if w.expect_val {
		w.expect_val = false
		return
	}
	if w.depth > 0 && w.depth < JSON_WRITER_MAX_DEPTH {
		if w.need_comma[w.depth] {
			_, _ = append(&w.buf, ',')
		}
		w.need_comma[w.depth] = true
	}
}

jw_begin_object :: proc(w: ^JSON_Writer) {
	jw_before_value(w)
	_, _ = append(&w.buf, '{')
	w.depth += 1
	if w.depth < JSON_WRITER_MAX_DEPTH {
		w.need_comma[w.depth] = false
	}
}

jw_end_object :: proc(w: ^JSON_Writer) {
	if w.depth > 0 {
		w.depth -= 1
	}
	_, _ = append(&w.buf, '}')
}

jw_begin_array :: proc(w: ^JSON_Writer) {
	jw_before_value(w)
	_, _ = append(&w.buf, '[')
	w.depth += 1
	if w.depth < JSON_WRITER_MAX_DEPTH {
		w.need_comma[w.depth] = false
	}
}

jw_end_array :: proc(w: ^JSON_Writer) {
	if w.depth > 0 {
		w.depth -= 1
	}
	_, _ = append(&w.buf, ']')
}

// Write an RFC 8259 escaped JSON string literal (including surrounding quotes) directly into `buf`.
jw_write_escaped_string :: proc(buf: ^[dynamic]u8, s: string) {
	_, _ = append(buf, '"')
	hex := "0123456789abcdef"
	for i in 0 ..< len(s) {
		ch := s[i]
		switch ch {
		case '"':
			_, _ = append(buf, '\\', '"')
		case '\\':
			_, _ = append(buf, '\\', '\\')
		case '\b':
			_, _ = append(buf, '\\', 'b')
		case '\f':
			_, _ = append(buf, '\\', 'f')
		case '\n':
			_, _ = append(buf, '\\', 'n')
		case '\r':
			_, _ = append(buf, '\\', 'r')
		case '\t':
			_, _ = append(buf, '\\', 't')
		case:
			if ch < 0x20 {
				_, _ = append(buf, '\\', 'u', '0', '0', hex[(ch >> 4) & 0xF], hex[ch & 0xF])
			} else {
				_, _ = append(buf, ch)
			}
		}
	}
	_, _ = append(buf, '"')
}

jw_key :: proc(w: ^JSON_Writer, key: string) {
	if w.depth > 0 && w.depth < JSON_WRITER_MAX_DEPTH {
		if w.need_comma[w.depth] {
			_, _ = append(&w.buf, ',')
		}
		w.need_comma[w.depth] = true
	}
	jw_write_escaped_string(&w.buf, key)
	_, _ = append(&w.buf, ':')
	w.expect_val = true
}

jw_string_val :: proc(w: ^JSON_Writer, val: string) {
	jw_before_value(w)
	jw_write_escaped_string(&w.buf, val)
}

jw_int_val :: proc(w: ^JSON_Writer, val: i64) {
	jw_before_value(w)
	tmp: [32]u8 = ---
	s := strconv.write_int(tmp[:], val, 10)
	_, _ = append(&w.buf, ..transmute([]u8)s)
}

jw_float_val :: proc(w: ^JSON_Writer, val: f64) {
	jw_before_value(w)
	if math.is_nan(val) || math.is_inf(val) {
		_, _ = append(&w.buf, ..transmute([]u8)string("null"))
		return
	}
	tmp: [64]u8 = ---
	s := fmt.bprintf(tmp[:], "%g", val)
	_, _ = append(&w.buf, ..transmute([]u8)s)
}

jw_bool_val :: proc(w: ^JSON_Writer, val: bool) {
	jw_before_value(w)
	lit := "true" if val else "false"
	_, _ = append(&w.buf, ..transmute([]u8)lit)
}

jw_null_val :: proc(w: ^JSON_Writer) {
	jw_before_value(w)
	_, _ = append(&w.buf, ..transmute([]u8)string("null"))
}

jw_raw_val :: proc(w: ^JSON_Writer, raw_json: string) {
	jw_before_value(w)
	if len(raw_json) == 0 {
		_, _ = append(&w.buf, ..transmute([]u8)string("null"))
		return
	}
	_, _ = append(&w.buf, ..transmute([]u8)raw_json)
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

// Helper to append a JSON-escaped string directly onto a `strings.Builder`.
sb_write_json_string :: proc(b: ^strings.Builder, s: string) {
	strings.write_byte(b, '"')
	hex := "0123456789abcdef"
	for i in 0 ..< len(s) {
		ch := s[i]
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
	}
	strings.write_byte(b, '"')
}
