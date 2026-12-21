#+vet explicit-allocators
package mimir_map

import "core:fmt"
import "core:io"
import "core:math"
import "core:strings"
import "core:unicode/utf8"

// Writes RFC 8259 JSON-escaped string content (without surrounding quotes) directly to `w`.
// Escapes `"`, `\`, `\b`, `\f`, `\n`, `\r`, `\t`, all control bytes `< 0x20` as `\u00XX`,
// and replaces any invalid UTF-8 byte sequence with `\uFFFD` so output is always valid UTF-8 JSON.
@(private = "package")
_write_json_string_content :: proc(w: io.Writer, s: string) -> io.Error {
	hex := "0123456789abcdef"
	seg_start := 0
	i := 0
	for i < len(s) {
		b := s[i]
		if b >= 0x80 {
			r, size := utf8.decode_rune_in_string(s[i:])
			if r == utf8.RUNE_ERROR && size == 1 {
				if i > seg_start {
					_, _ = io.write_string(w, s[seg_start:i])
				}
				_, _ = io.write_string(w, `\uFFFD`)
				i += 1
				seg_start = i
				continue
			}
			i += size
			continue
		}
		esc := ""
		switch b {
		case '"':
			esc = `\"`
		case '\\':
			esc = `\\`
		case '\b':
			esc = `\b`
		case '\f':
			esc = `\f`
		case '\n':
			esc = `\n`
		case '\r':
			esc = `\r`
		case '\t':
			esc = `\t`
		case:
			if b < 0x20 {
				if i > seg_start {
					_, _ = io.write_string(w, s[seg_start:i])
				}
				buf := [6]u8{'\\', 'u', '0', '0', hex[(b >> 4) & 0xf], hex[b & 0xf]}
				_, _ = io.write(w, buf[:])
				i += 1
				seg_start = i
				continue
			}
			i += 1
			continue
		}
		if i > seg_start {
			_, _ = io.write_string(w, s[seg_start:i])
		}
		_, _ = io.write_string(w, esc)
		i += 1
		seg_start = i
	}
	if seg_start < len(s) {
		_, err := io.write_string(w, s[seg_start:])
		return err
	}
	return .None
}

// Writes a strict RFC 8259 JSON-escaped quoted string directly to `w`.
@(private = "package")
_write_json_string :: proc(w: io.Writer, s: string) -> io.Error {
	io.write_byte(w, '"') or_return
	_write_json_string_content(w, s) or_return
	return io.write_byte(w, '"')
}

// Writes raw SQLite BLOB bytes as a valid ASCII JSON string `"X'<hex>'"`.
@(private = "package")
_write_json_blob_hex :: proc(w: io.Writer, data: []u8) -> io.Error {
	hex := "0123456789abcdef"
	_, err := io.write_string(w, `"X'`)
	if err != .None {
		return err
	}
	for b in data {
		pair := [2]u8{hex[(b >> 4) & 0xf], hex[b & 0xf]}
		_, _ = io.write(w, pair[:])
	}
	_, err = io.write_string(w, `'"`)
	return err
}

// Writes raw SQLite BLOB bytes as `X'<hex>'` for TSV/compact output.
@(private = "package")
_write_tsv_blob_hex :: proc(w: io.Writer, data: []u8) {
	hex := "0123456789abcdef"
	_, _ = io.write_string(w, "X'")
	for b in data {
		pair := [2]u8{hex[(b >> 4) & 0xf], hex[b & 0xf]}
		_, _ = io.write(w, pair[:])
	}
	_ = io.write_byte(w, '\'')
}

@(private = "package")
_write_json_f64 :: proc(w: io.Writer, v: f64) -> io.Error {
	if math.is_nan(v) || math.is_inf(v) {
		_, err := io.write_string(w, "null")
		return err
	}
	_ = fmt.wprintf(w, "%g", v)
	return .None
}

@(private = "package")
_write_caveats_compact :: proc(w: io.Writer, c: Caveats) {
	if c.parse_errors == 0 && c.unresolved_edges == 0 && c.dynamic_imports == 0 &&
	   c.ambiguous_reexports == 0 && c.skipped_large == 0 && c.skipped_binary == 0 &&
	   !c.readonly_immutable {
		return
	}
	_, _ = io.write_string(w, "caveats:")
	if c.parse_errors > 0 {
		_ = fmt.wprintf(w, " parse_errors=%d", c.parse_errors)
	}
	if c.unresolved_edges > 0 {
		_ = fmt.wprintf(w, " unresolved_edges=%d", c.unresolved_edges)
	}
	if c.dynamic_imports > 0 {
		_ = fmt.wprintf(w, " dynamic_imports=%d", c.dynamic_imports)
	}
	if c.ambiguous_reexports > 0 {
		_ = fmt.wprintf(w, " ambiguous_reexports=%d", c.ambiguous_reexports)
	}
	if c.skipped_large > 0 {
		_ = fmt.wprintf(w, " skipped_large=%d", c.skipped_large)
	}
	if c.skipped_binary > 0 {
		_ = fmt.wprintf(w, " skipped_binary=%d", c.skipped_binary)
	}
	if c.readonly_immutable {
		_, _ = io.write_string(w, " readonly_immutable=true")
	}
	_ = io.write_byte(w, '\n')
}

@(private = "package")
_write_caveats_jsonl :: proc(w: io.Writer, c: Caveats) {
	_ = fmt.wprintf(
		w,
		`{{"type":"caveats","parse_errors":%d,"unresolved_edges":%d,"dynamic_imports":%d,"ambiguous_reexports":%d,"skipped_large":%d,"skipped_binary":%d,"readonly_immutable":%s}}` + "\n",
		c.parse_errors,
		c.unresolved_edges,
		c.dynamic_imports,
		c.ambiguous_reexports,
		c.skipped_large,
		c.skipped_binary,
		"true" if c.readonly_immutable else "false",
	)
}

@(private = "package")
_write_tsv_cell :: proc(w: io.Writer, s: string) {
	for i in 0 ..< len(s) {
		ch := s[i]
		if ch == '\t' || ch == '\n' || ch == '\r' {
			_ = io.write_byte(w, ' ')
		} else {
			_ = io.write_byte(w, ch)
		}
	}
}

@(private = "package")
_trim_single_line :: proc(s: string) -> string {
	return strings.trim_space(s)
}
