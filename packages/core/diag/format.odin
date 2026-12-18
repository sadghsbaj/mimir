#+vet explicit-allocators
package diag

import "base:intrinsics"
import "core:io"
import "core:unicode/utf8"
import "mimir:source"
import "mimir:span"

// Formatting options; zero value {} selects .Utf16 columns and ultra-compact output without snippets.
Format_Options :: struct {
	col_encoding:    source.Position_Encoding,
	include_snippet: bool,
}

// Format a single Diagnostic as a compact single-line record (plus optional 2-line caret snippet).
@(require_results)
format_compact :: proc(
	w: io.Writer,
	d: ^Diagnostic,
	sf: ^source.Source_File = nil,
	opts: Format_Options = {},
) -> io.Error {
	if d == nil {
		return .None
	}
	fb: _Fmt_Buf = ---
	fb.w = w
	fb.n = 0
	fb.err = .None
	format_compact_impl(&fb, d, sf, nil, opts)
	return _buf_flush(&fb)
}

// Format a single Diagnostic using a multi-file source table for primary and cross-file label resolution.
@(require_results)
format_compact_multi :: proc(
	w: io.Writer,
	d: ^Diagnostic,
	sources: []source.Source_File,
	opts: Format_Options = {},
) -> io.Error {
	if d == nil {
		return .None
	}
	primary_sf := lookup_source(sources, d.source_id)
	fb: _Fmt_Buf = ---
	fb.w = w
	fb.n = 0
	fb.err = .None
	format_compact_impl(&fb, d, primary_sf, sources, opts)
	return _buf_flush(&fb)
}

// Format all diagnostics in bag against a single optional Source_File.
@(require_results)
format_bag_compact :: proc(
	w: io.Writer,
	bag: ^Diag_Bag,
	sf: ^source.Source_File = nil,
	opts: Format_Options = {},
) -> io.Error {
	if bag == nil || len(bag.items) == 0 {
		return .None
	}
	fb: _Fmt_Buf = ---
	fb.w = w
	fb.n = 0
	fb.err = .None
	for &d in bag.items {
		format_compact_impl(&fb, &d, sf, nil, opts)
		if intrinsics.unlikely(fb.err != .None) {
			return fb.err
		}
	}
	return _buf_flush(&fb)
}

// Format all diagnostics in bag with multi-file Source_Id resolution.
@(require_results)
format_bag_compact_multi :: proc(
	w: io.Writer,
	bag: ^Diag_Bag,
	sources: []source.Source_File,
	opts: Format_Options = {},
) -> io.Error {
	if bag == nil || len(bag.items) == 0 {
		return .None
	}
	fb: _Fmt_Buf = ---
	fb.w = w
	fb.n = 0
	fb.err = .None
	for &d in bag.items {
		primary_sf := lookup_source(sources, d.source_id)
		format_compact_impl(&fb, &d, primary_sf, sources, opts)
		if intrinsics.unlikely(fb.err != .None) {
			return fb.err
		}
	}
	return _buf_flush(&fb)
}

// Format a single Diagnostic as a strict RFC 8259 minified JSONL record ('\n'-terminated).
@(require_results)
format_jsonl :: proc(
	w: io.Writer,
	d: ^Diagnostic,
	sf: ^source.Source_File = nil,
	opts: Format_Options = {},
) -> io.Error {
	if d == nil {
		return .None
	}
	fb: _Fmt_Buf = ---
	fb.w = w
	fb.n = 0
	fb.err = .None
	format_jsonl_impl(&fb, d, sf, nil, opts)
	return _buf_flush(&fb)
}

// Format a single Diagnostic as strict RFC 8259 minified JSONL using a multi-file source table.
@(require_results)
format_jsonl_multi :: proc(
	w: io.Writer,
	d: ^Diagnostic,
	sources: []source.Source_File,
	opts: Format_Options = {},
) -> io.Error {
	if d == nil {
		return .None
	}
	primary_sf := lookup_source(sources, d.source_id)
	fb: _Fmt_Buf = ---
	fb.w = w
	fb.n = 0
	fb.err = .None
	format_jsonl_impl(&fb, d, primary_sf, sources, opts)
	return _buf_flush(&fb)
}

// Format all diagnostics in bag as strict RFC 8259 minified JSONL against a single optional Source_File.
@(require_results)
format_bag_jsonl :: proc(
	w: io.Writer,
	bag: ^Diag_Bag,
	sf: ^source.Source_File = nil,
	opts: Format_Options = {},
) -> io.Error {
	if bag == nil || len(bag.items) == 0 {
		return .None
	}
	fb: _Fmt_Buf = ---
	fb.w = w
	fb.n = 0
	fb.err = .None
	for &d in bag.items {
		format_jsonl_impl(&fb, &d, sf, nil, opts)
		if intrinsics.unlikely(fb.err != .None) {
			return fb.err
		}
	}
	return _buf_flush(&fb)
}

// Format all diagnostics in bag as strict RFC 8259 minified JSONL with multi-file Source_Id resolution.
@(require_results)
format_bag_jsonl_multi :: proc(
	w: io.Writer,
	bag: ^Diag_Bag,
	sources: []source.Source_File,
	opts: Format_Options = {},
) -> io.Error {
	if bag == nil || len(bag.items) == 0 {
		return .None
	}
	fb: _Fmt_Buf = ---
	fb.w = w
	fb.n = 0
	fb.err = .None
	for &d in bag.items {
		primary_sf := lookup_source(sources, d.source_id)
		format_jsonl_impl(&fb, &d, primary_sf, sources, opts)
		if intrinsics.unlikely(fb.err != .None) {
			return fb.err
		}
	}
	return _buf_flush(&fb)
}

// --- Zero-allocation stack-buffered writer ---

@(private = "file")
_FMT_BUF_CAP :: 1024

@(private = "file")
_Fmt_Buf :: struct {
	w:   io.Writer,
	buf: [_FMT_BUF_CAP]u8,
	n:   int,
	err: io.Error,
}

@(private = "file")
_buf_flush :: proc(fb: ^_Fmt_Buf) -> io.Error {
	if intrinsics.unlikely(fb.err != .None) {
		fb.n = 0
		return fb.err
	}
	if fb.n > 0 {
		_, err := io.write(fb.w, fb.buf[:fb.n])
		fb.n = 0
		if intrinsics.unlikely(err != .None) {
			fb.err = err
			return err
		}
	}
	return .None
}

@(private = "file")
_buf_reserve :: #force_inline proc(fb: ^_Fmt_Buf, need: int) -> bool {
	if intrinsics.likely(fb.n + need <= _FMT_BUF_CAP) {
		return true
	}
	return _buf_flush(fb) == .None
}

@(private = "file")
_buf_byte :: #force_inline proc(fb: ^_Fmt_Buf, b: u8) {
	if intrinsics.unlikely(fb.n >= _FMT_BUF_CAP) {
		if _buf_flush(fb) != .None {
			return
		}
	}
	#no_bounds_check fb.buf[fb.n] = b
	fb.n += 1
}

@(private = "file")
_buf_bytes_slow :: proc(fb: ^_Fmt_Buf, p: []u8) {
	if _buf_flush(fb) != .None {
		return
	}
	if len(p) >= _FMT_BUF_CAP {
		_, err := io.write(fb.w, p)
		if err != .None {
			fb.err = err
		}
		return
	}
	intrinsics.mem_copy_non_overlapping(&fb.buf[0], raw_data(p), len(p))
	fb.n = len(p)
}

@(private = "file")
_buf_bytes :: #force_inline proc(#no_alias fb: ^_Fmt_Buf, #no_alias p: []u8) {
	plen := len(p)
	if plen == 0 {
		return
	}
	if intrinsics.likely(fb.n + plen <= _FMT_BUF_CAP) {
		intrinsics.mem_copy_non_overlapping(&fb.buf[fb.n], raw_data(p), plen)
		fb.n += plen
		return
	}
	_buf_bytes_slow(fb, p)
}

@(private = "file")
_buf_str :: #force_inline proc(#no_alias fb: ^_Fmt_Buf, s: string) {
	_buf_bytes(fb, transmute([]u8)s)
}

@(private = "file")
_buf_repeat :: proc(fb: ^_Fmt_Buf, ch: u8, count: int) {
	rem := count
	for rem > 0 {
		avail := _FMT_BUF_CAP - fb.n
		if avail == 0 {
			if _buf_flush(fb) != .None {
				return
			}
			avail = _FMT_BUF_CAP
		}
		chunk := min(rem, avail)
		base := fb.n
		for k in 0 ..< chunk {
			fb.buf[base + k] = ch
		}
		fb.n = base + chunk
		rem -= chunk
	}
}

@(private = "file")
@(rodata)
_DIGIT_PAIRS := [200]u8{
	'0', '0', '0', '1', '0', '2', '0', '3', '0', '4', '0', '5', '0', '6', '0', '7', '0', '8', '0', '9',
	'1', '0', '1', '1', '1', '2', '1', '3', '1', '4', '1', '5', '1', '6', '1', '7', '1', '8', '1', '9',
	'2', '0', '2', '1', '2', '2', '2', '3', '2', '4', '2', '5', '2', '6', '2', '7', '2', '8', '2', '9',
	'3', '0', '3', '1', '3', '2', '3', '3', '3', '4', '3', '5', '3', '6', '3', '7', '3', '8', '3', '9',
	'4', '0', '4', '1', '4', '2', '4', '3', '4', '4', '4', '5', '4', '6', '4', '7', '4', '8', '4', '9',
	'5', '0', '5', '1', '5', '2', '5', '3', '5', '4', '5', '5', '5', '6', '5', '7', '5', '8', '5', '9',
	'6', '0', '6', '1', '6', '2', '6', '3', '6', '4', '6', '5', '6', '6', '6', '7', '6', '8', '6', '9',
	'7', '0', '7', '1', '7', '2', '7', '3', '7', '4', '7', '5', '7', '6', '7', '7', '7', '8', '7', '9',
	'8', '0', '8', '1', '8', '2', '8', '3', '8', '4', '8', '5', '8', '6', '8', '7', '8', '8', '8', '9',
	'9', '0', '9', '1', '9', '2', '9', '3', '9', '4', '9', '5', '9', '6', '9', '7', '9', '8', '9', '9',
}

@(private = "file")
_put_u32_large :: proc "contextless" (dst: ^[_FMT_BUF_CAP]u8, n: int, val: u32) -> int {
	tmp: [10]u8 = ---
	pos := 10
	v := val
	for v >= 100 {
		q := v / 100
		rem := (v - q * 100) * 2
		v = q
		pos -= 2
		tmp[pos] = _DIGIT_PAIRS[rem]
		tmp[pos + 1] = _DIGIT_PAIRS[rem + 1]
	}
	if v >= 10 {
		idx := v * 2
		pos -= 2
		tmp[pos] = _DIGIT_PAIRS[idx]
		tmp[pos + 1] = _DIGIT_PAIRS[idx + 1]
	} else {
		pos -= 1
		tmp[pos] = u8('0' + v)
	}
	count := 10 - pos
	for k in 0 ..< count {
		dst[n + k] = tmp[pos + k]
	}
	return n + count
}

// Caller must guarantee n >= 0 && n + 10 <= _FMT_BUF_CAP.
@(private = "file")
_put_u32_unchecked :: #force_inline proc "contextless" (dst: ^[_FMT_BUF_CAP]u8, n: int, val: u32) -> int {
	#no_bounds_check {
		if val < 10 {
			dst[n] = u8('0' + val)
			return n + 1
		}
		if val < 100 {
			idx := val * 2
			dst[n] = _DIGIT_PAIRS[idx]
			dst[n + 1] = _DIGIT_PAIRS[idx + 1]
			return n + 2
		}
	}
	return _put_u32_large(dst, n, val)
}

@(private = "file")
_buf_u32 :: #force_inline proc(fb: ^_Fmt_Buf, val: u32) {
	if !_buf_reserve(fb, 10) {
		return
	}
	fb.n = _put_u32_unchecked(&fb.buf, fb.n, val)
}

// Caller must guarantee n >= 0 && n + 6 <= _FMT_BUF_CAP.
@(private = "file")
_put_code_unchecked :: #force_inline proc "contextless" (dst: ^[_FMT_BUF_CAP]u8, n: int, code: Diag_Code) -> int {
	if code == DIAG_NONE {
		return n
	}
	prefix := code_prefix(code)
	raw := u16(code)
	if intrinsics.likely(raw < 9000) {
		hi := raw / 100
		lo := raw - hi * 100
		#no_bounds_check {
			dst[n] = prefix
			dst[n + 1] = _DIGIT_PAIRS[hi * 2]
			dst[n + 2] = _DIGIT_PAIRS[hi * 2 + 1]
			dst[n + 3] = _DIGIT_PAIRS[lo * 2]
			dst[n + 4] = _DIGIT_PAIRS[lo * 2 + 1]
		}
		return n + 5
	}
	#no_bounds_check dst[n] = prefix
	return _put_u32_unchecked(dst, n + 1, u32(raw))
}

@(private = "file")
_buf_code :: #force_inline proc(fb: ^_Fmt_Buf, code: Diag_Code) {
	if code == DIAG_NONE {
		return
	}
	if !_buf_reserve(fb, 11) {
		return
	}
	fb.n = _put_code_unchecked(&fb.buf, fb.n, code)
}

// --- Internal formatting implementation ---

@(private = "file")
Span_Loc :: struct {
	start_line: u32,
	start_col:  u32,
	end_line:   u32,
	end_col:    u32,
}

@(private = "file")
format_compact_impl :: proc(
	#no_alias fb: ^_Fmt_Buf,
	#no_alias d: ^Diagnostic,
	#no_alias primary_sf: ^source.Source_File,
	sources: []source.Source_File,
	opts: Format_Options,
) {
	// 1. path:line:col[-line:col]
	if primary_sf != nil && len(primary_sf.path) > 0 {
		_buf_str(fb, primary_sf.path)
		_buf_byte(fb, ':')
	}

	loc := resolve_span_loc(primary_sf, d.span, opts.col_encoding)
	write_compact_loc(fb, loc)

	// 2. E[!][CODE] (max 11 bytes: " E![X65535]")
	if _buf_reserve(fb, 12) {
		n := fb.n
		#no_bounds_check {
			fb.buf[n] = ' '
			fb.buf[n + 1] = severity_char(d.severity)
			n += 2
			if .Fatal in d.flags {
				fb.buf[n] = '!'
				n += 1
			}
			if d.code != DIAG_NONE {
				fb.buf[n] = '['
				n = _put_code_unchecked(&fb.buf, n + 1, d.code)
				fb.buf[n] = ']'
				n += 1
			}
		}
		fb.n = n
	}

	// 3. tag
	if len(d.tag) > 0 {
		_buf_byte(fb, ' ')
		_buf_str(fb, d.tag)
	}

	// 4. [exp="..."]
	if len(d.expected) > 0 {
		_buf_str(fb, ` exp="`)
		write_compact_escaped(fb, d.expected)
		_buf_byte(fb, '"')
	}

	// 5. [got="..."]
	if len(d.found) > 0 {
		_buf_str(fb, ` got="`)
		write_compact_escaped(fb, d.found)
		_buf_byte(fb, '"')
	}

	// 6. at=start..end (max 26 bytes: " at=4294967295..4294967295")
	at_start, at_end := safe_span_bounds(d.span)
	if _buf_reserve(fb, 26) {
		n := fb.n
		#no_bounds_check {
			fb.buf[n] = ' '
			fb.buf[n + 1] = 'a'
			fb.buf[n + 2] = 't'
			fb.buf[n + 3] = '='
			n = _put_u32_unchecked(&fb.buf, n + 4, at_start)
			fb.buf[n] = '.'
			fb.buf[n + 1] = '.'
			n = _put_u32_unchecked(&fb.buf, n + 2, at_end)
		}
		fb.n = n
	}

	// 7. [hint="..."]
	if len(d.hint) > 0 {
		_buf_str(fb, ` hint="`)
		write_compact_escaped(fb, d.hint)
		_buf_byte(fb, '"')
	}

	// 8. [rel=name@[path:]line:col[-line:col](s..e),...]
	if len(d.labels) > 0 {
		_buf_str(fb, " rel=")
		for lbl, i in d.labels {
			if i > 0 {
				_buf_byte(fb, ',')
			}
			name := lbl.text if len(lbl.text) > 0 else label_kind_name(lbl.kind)
			_buf_str(fb, name)
			_buf_byte(fb, '@')

			lbl_sf, cross_file := resolve_label_source(lbl, d.source_id, primary_sf, sources)
			if cross_file && lbl_sf != nil && len(lbl_sf.path) > 0 {
				_buf_str(fb, lbl_sf.path)
				_buf_byte(fb, ':')
			}

			lbl_loc := resolve_span_loc(lbl_sf, lbl.span, opts.col_encoding)
			write_compact_loc(fb, lbl_loc)

			lbl_start, lbl_end := safe_span_bounds(lbl.span)
			if _buf_reserve(fb, 24) {
				n := fb.n
				fb.buf[n] = '('
				n = _put_u32_unchecked(&fb.buf, n + 1, lbl_start)
				fb.buf[n] = '.'
				fb.buf[n + 1] = '.'
				n = _put_u32_unchecked(&fb.buf, n + 2, lbl_end)
				fb.buf[n] = ')'
				fb.n = n + 1
			}
		}
	}

	// 9. [fix|fix?|fix!=s..e:"...",...]
	edits := diag_fix_edits(d)
	if len(edits) > 0 {
		safety, _ := diag_fix_safety(d)
		switch safety {
		case .Safe:
			_buf_str(fb, " fix=")
		case .Suggestion:
			_buf_str(fb, " fix?=")
		case .Dangerous:
			_buf_str(fb, " fix!=")
		}
		for ed, i in edits {
			ed_start, ed_end := safe_span_bounds(ed.span)
			if _buf_reserve(fb, 25) {
				n := fb.n
				#no_bounds_check {
					if i > 0 {
						fb.buf[n] = ','
						n += 1
					}
					n = _put_u32_unchecked(&fb.buf, n, ed_start)
					fb.buf[n] = '.'
					fb.buf[n + 1] = '.'
					n = _put_u32_unchecked(&fb.buf, n + 2, ed_end)
					fb.buf[n] = ':'
					fb.buf[n + 1] = '"'
				}
				fb.n = n + 2
			}
			write_compact_escaped(fb, ed.replacement)
			_buf_byte(fb, '"')
		}
	}

	_buf_byte(fb, '\n')

	// 10. Optional 1 trimmed source line + ^~~~ caret line (zero ASCII boxes, zero ANSI colors).
	if opts.include_snippet && primary_sf != nil && !span.is_none(d.span) {
		write_snippet(fb, primary_sf, d.span)
	}
}

@(private = "file")
format_jsonl_impl :: proc(
	#no_alias fb: ^_Fmt_Buf,
	#no_alias d: ^Diagnostic,
	#no_alias primary_sf: ^source.Source_File,
	sources: []source.Source_File,
	opts: Format_Options,
) {
	path := primary_sf.path if primary_sf != nil else ""
	at_start, at_end := safe_span_bounds(d.span)
	loc := resolve_span_loc(primary_sf, d.span, opts.col_encoding)

	// Required keys in strict order: "f", "s", "c", "t", "at", "loc".
	_buf_str(fb, `{"f":`)
	write_json_string(fb, path)

	_buf_str(fb, `,"s":"`)
	_buf_byte(fb, severity_char(d.severity))
	_buf_str(fb, `","c":"`)
	_buf_code(fb, d.code)
	_buf_str(fb, `","t":`)
	write_json_string(fb, d.tag)

	// Max 81 bytes: `,"at":[4294967295,4294967295],"loc":[4294967295,4294967295,4294967295,4294967295]`
	if _buf_reserve(fb, 84) {
		_buf_str(fb, `,"at":[`)
		#no_bounds_check {
			n := _put_u32_unchecked(&fb.buf, fb.n, at_start)
			fb.buf[n] = ','
			n = _put_u32_unchecked(&fb.buf, n + 1, at_end)
			fb.n = n
		}
		_buf_str(fb, `],"loc":[`)
		#no_bounds_check {
			n := _put_u32_unchecked(&fb.buf, fb.n, loc.start_line)
			fb.buf[n] = ','
			n = _put_u32_unchecked(&fb.buf, n + 1, loc.start_col)
			fb.buf[n] = ','
			n = _put_u32_unchecked(&fb.buf, n + 1, loc.end_line)
			fb.buf[n] = ','
			n = _put_u32_unchecked(&fb.buf, n + 1, loc.end_col)
			fb.buf[n] = ']'
			fb.n = n + 1
		}
	}

	// Optional keys omitted when empty/false/nil.
	if .Fatal in d.flags {
		_buf_str(fb, `,"fatal":true`)
	}

	if len(d.expected) > 0 {
		_buf_str(fb, `,"exp":`)
		write_json_string(fb, d.expected)
	}

	if len(d.found) > 0 {
		_buf_str(fb, `,"got":`)
		write_json_string(fb, d.found)
	}

	if len(d.hint) > 0 {
		_buf_str(fb, `,"hint":`)
		write_json_string(fb, d.hint)
	}

	if len(d.labels) > 0 {
		_buf_str(fb, `,"rel":[`)
		for lbl, i in d.labels {
			if i > 0 {
				_buf_byte(fb, ',')
			}
			lbl_sf, cross_file := resolve_label_source(lbl, d.source_id, primary_sf, sources)
			lbl_loc := resolve_span_loc(lbl_sf, lbl.span, opts.col_encoding)
			lbl_start, lbl_end := safe_span_bounds(lbl.span)
			name := lbl.text if len(lbl.text) > 0 else label_kind_name(lbl.kind)

			_buf_str(fb, `{"t":`)
			write_json_string(fb, name)
			if _buf_reserve(fb, 84) {
				_buf_str(fb, `,"at":[`)
				#no_bounds_check {
					n := _put_u32_unchecked(&fb.buf, fb.n, lbl_start)
					fb.buf[n] = ','
					n = _put_u32_unchecked(&fb.buf, n + 1, lbl_end)
					fb.n = n
				}
				_buf_str(fb, `],"loc":[`)
				#no_bounds_check {
					n := _put_u32_unchecked(&fb.buf, fb.n, lbl_loc.start_line)
					fb.buf[n] = ','
					n = _put_u32_unchecked(&fb.buf, n + 1, lbl_loc.start_col)
					fb.buf[n] = ','
					n = _put_u32_unchecked(&fb.buf, n + 1, lbl_loc.end_line)
					fb.buf[n] = ','
					n = _put_u32_unchecked(&fb.buf, n + 1, lbl_loc.end_col)
					fb.buf[n] = ']'
					fb.n = n + 1
				}
			}
			if cross_file && lbl_sf != nil && len(lbl_sf.path) > 0 {
				_buf_str(fb, `,"f":`)
				write_json_string(fb, lbl_sf.path)
			}
			_buf_byte(fb, '}')
		}
		_buf_byte(fb, ']')
	}

	edits := diag_fix_edits(d)
	if len(edits) > 0 {
		safety, _ := diag_fix_safety(d)
		safety_str: string
		switch safety {
		case .Safe:
			safety_str = "safe"
		case .Suggestion:
			safety_str = "sug"
		case .Dangerous:
			safety_str = "danger"
		}
		_buf_str(fb, `,"fix":{"k":"`)
		_buf_str(fb, safety_str)
		_buf_str(fb, `","e":[`)
		for ed, i in edits {
			ed_start, ed_end := safe_span_bounds(ed.span)
			if _buf_reserve(fb, 24) {
				n := fb.n
				if i > 0 {
					fb.buf[n] = ','
					n += 1
				}
				fb.buf[n] = '['
				n = _put_u32_unchecked(&fb.buf, n + 1, ed_start)
				fb.buf[n] = ','
				n = _put_u32_unchecked(&fb.buf, n + 1, ed_end)
				fb.buf[n] = ','
				fb.n = n + 1
			}
			write_json_string(fb, ed.replacement)
			_buf_byte(fb, ']')
		}
		_buf_str(fb, "]}")
	}

	_buf_str(fb, "}\n")
}

@(private = "file")
lookup_source :: proc "contextless" (
	sources: []source.Source_File,
	id: span.Source_Id,
) -> ^source.Source_File {
	if id == span.SOURCE_ID_NONE || len(sources) == 0 {
		return nil
	}
	idx := uint(id)
	if idx < uint(len(sources)) && sources[idx].id == id {
		return &sources[idx]
	}
	for &sf in sources {
		if sf.id == id {
			return &sf
		}
	}
	if idx < uint(len(sources)) {
		return &sources[idx]
	}
	return nil
}

@(private = "file")
resolve_label_source :: proc "contextless" (
	lbl: Diag_Label,
	primary_id: span.Source_Id,
	primary_sf: ^source.Source_File,
	sources: []source.Source_File,
) -> (sf: ^source.Source_File, cross_file: bool) {
	if lbl.source_id == span.SOURCE_ID_NONE || lbl.source_id == primary_id {
		return primary_sf, false
	}
	if len(sources) > 0 {
		found := lookup_source(sources, lbl.source_id)
		if found != nil {
			return found, primary_sf == nil || found != primary_sf
		}
	}
	return primary_sf, false
}

@(private = "file")
safe_span_bounds :: #force_inline proc "contextless" (s: span.Span) -> (u32, u32) {
	if span.is_none(s) {
		return 0, 0
	}
	return s.start, s.end
}

@(private = "file")
line_of_starts :: #force_inline proc "contextless" (line_starts: []u32, offset: u32) -> u32 {
	lo: u32 = 0
	hi := u32(len(line_starts))
	for lo + 1 < hi {
		mid := lo + (hi - lo) / 2
		if line_starts[mid] <= offset {
			lo = mid
		} else {
			hi = mid
		}
	}
	return lo
}

@(private = "file")
resolve_span_loc :: #force_inline proc "contextless" (
	sf: ^source.Source_File,
	s: span.Span,
	enc: source.Position_Encoding,
) -> Span_Loc {
	if sf == nil || span.is_none(s) {
		return {}
	}

	// Fast path: built ASCII Line_Index avoids duplicate binary searches on single-line spans
	// and computes UTF-8 / UTF-16 / UTF-32 columns identically in O(1).
	if intrinsics.likely(sf.line_index.built && sf.line_index.is_ascii && len(sf.line_index.line_starts) > 0) {
		text_len := u32(len(sf.text))
		local_start := host_to_local_clamped(sf, s.start)
		if local_start > 0 && local_start < text_len && sf.text[local_start] == '\n' && sf.text[local_start - 1] == '\r' {
			local_start -= 1
		}

		line_starts := sf.line_index.line_starts
		start_line := line_of_starts(line_starts, local_start)
		start_line_off := line_starts[start_line]
		sl := start_line + 1
		sc := (local_start - start_line_off) + 1
		if s.end == s.start {
			return Span_Loc{start_line = sl, start_col = sc, end_line = sl, end_col = sc}
		}

		local_end := host_to_local_clamped(sf, s.end)
		if local_end > 0 && local_end < text_len && sf.text[local_end] == '\n' && sf.text[local_end - 1] == '\r' {
			local_end -= 1
		}

		next_idx := int(start_line) + 1
		if intrinsics.likely(local_end >= start_line_off && (next_idx >= len(line_starts) || local_end < line_starts[next_idx])) {
			return Span_Loc{start_line = sl, start_col = sc, end_line = sl, end_col = (local_end - start_line_off) + 1}
		}

		end_line := line_of_starts(line_starts, local_end)
		return Span_Loc{
			start_line = sl,
			start_col  = sc,
			end_line   = end_line + 1,
			end_col    = (local_end - line_starts[end_line]) + 1,
		}
	}

	return resolve_span_loc_slow(sf, s, enc)
}

@(private = "file")
resolve_span_loc_slow :: proc "contextless" (
	sf: ^source.Source_File,
	s: span.Span,
	enc: source.Position_Encoding,
) -> Span_Loc {
	sl, sc := offset_to_1based(sf, s.start, enc)
	if s.end == s.start {
		return Span_Loc{start_line = sl, start_col = sc, end_line = sl, end_col = sc}
	}
	el, ec := offset_to_1based(sf, s.end, enc)
	return Span_Loc{start_line = sl, start_col = sc, end_line = el, end_col = ec}
}

@(private = "file")
offset_to_1based :: proc "contextless" (
	sf: ^source.Source_File,
	host_offset: u32,
	enc: source.Position_Encoding,
) -> (line: u32, col: u32) {
	lc := source.offset_to_line_col(sf, host_offset)
	switch enc {
	case .Utf16:
		return lc.line + 1, lc.col_utf16 + 1
	case .Utf8:
		return lc.line + 1, lc.col_utf8 + 1
	case .Utf32:
		local_off := host_to_local_clamped(sf, host_offset)
		if local_off > 0 && local_off < u32(len(sf.text)) && sf.text[local_off] == '\n' && sf.text[local_off - 1] == '\r' {
			local_off -= 1
		}
		line_start := local_off - min(local_off, lc.col_utf8)
		cp: u32 = 0
		for b in transmute([]u8)sf.text[line_start:local_off] {
			if (b & 0xC0) != 0x80 {
				cp += 1
			}
		}
		return lc.line + 1, cp + 1
	}
	return lc.line + 1, lc.col_utf16 + 1
}

@(private = "file")
host_to_local_clamped :: #force_inline proc "contextless" (sf: ^source.Source_File, host_offset: u32) -> u32 {
	if host_offset < sf.desc.base_offset {
		return 0
	}
	local := host_offset - sf.desc.base_offset
	return min(local, u32(len(sf.text)))
}

@(private = "file")
write_compact_loc :: #force_inline proc(fb: ^_Fmt_Buf, loc: Span_Loc) {
	// Max 43 bytes: "4294967295:4294967295-4294967295:4294967295"
	if !_buf_reserve(fb, 44) {
		return
	}
	#no_bounds_check {
		n := _put_u32_unchecked(&fb.buf, fb.n, loc.start_line)
		fb.buf[n] = ':'
		n = _put_u32_unchecked(&fb.buf, n + 1, loc.start_col)
		if loc.start_line != loc.end_line || loc.start_col != loc.end_col {
			fb.buf[n] = '-'
			n = _put_u32_unchecked(&fb.buf, n + 1, loc.end_line)
			fb.buf[n] = ':'
			n = _put_u32_unchecked(&fb.buf, n + 1, loc.end_col)
		}
		fb.n = n
	}
}

@(private = "file")
@(rodata)
HEX_UPPER := [16]u8{'0', '1', '2', '3', '4', '5', '6', '7', '8', '9', 'A', 'B', 'C', 'D', 'E', 'F'}

// 1 = needs escape in compact quoted strings (< 0x20, '"', '\\').
@(private = "file")
@(rodata)
_COMPACT_ESCAPE_LUT := [256]u8{
	0x00 ..= 0x1F = 1,
	'"'           = 1,
	'\\'          = 1,
}

// 0 = safe printable ASCII, 1 = JSON ASCII escape (< 0x20, '"', '\\'), 2 = non-ASCII UTF-8 validation.
@(private = "file")
@(rodata)
_JSON_SPECIAL_LUT := [256]u8{
	0x00 ..= 0x1F = 1,
	'"'           = 1,
	'\\'          = 1,
	0x80 ..= 0xFF = 2,
}

// Escape quoted compact-format string: \", \\, \n, \r, \t, \xHH for < 0x20.
@(private = "file")
write_compact_escaped :: #force_inline proc(#no_alias fb: ^_Fmt_Buf, s: string) {
	bytes := transmute([]u8)s
	slen := len(bytes)
	if intrinsics.likely(fb.n + slen <= _FMT_BUF_CAP) {
		dst := fb.n
		#no_bounds_check for i := 0; i < slen; i += 1 {
			b := bytes[i]
			if intrinsics.unlikely(_COMPACT_ESCAPE_LUT[b] != 0) {
				fb.n = dst + i
				write_compact_escaped_tail(fb, bytes[i:])
				return
			}
			fb.buf[dst + i] = b
		}
		fb.n = dst + slen
		return
	}
	write_compact_escaped_tail(fb, bytes)
}

@(private = "file")
write_compact_escaped_tail :: proc(fb: ^_Fmt_Buf, bytes: []u8) {
	n := len(bytes)
	run_start := 0
	i := 0
	for i < n {
		for i + 4 <= n &&
			(_COMPACT_ESCAPE_LUT[bytes[i]] |
				_COMPACT_ESCAPE_LUT[bytes[i + 1]] |
				_COMPACT_ESCAPE_LUT[bytes[i + 2]] |
				_COMPACT_ESCAPE_LUT[bytes[i + 3]]) == 0 {
			i += 4
		}
		for i < n && _COMPACT_ESCAPE_LUT[bytes[i]] == 0 {
			i += 1
		}
		if i >= n {
			break
		}

		if i > run_start {
			_buf_bytes(fb, bytes[run_start:i])
		}
		b := bytes[i]
		switch b {
		case '"':
			_buf_str(fb, `\"`)
		case '\\':
			_buf_str(fb, `\\`)
		case '\n':
			_buf_str(fb, `\n`)
		case '\r':
			_buf_str(fb, `\r`)
		case '\t':
			_buf_str(fb, `\t`)
		case:
			esc: [4]u8 = {'\\', 'x', HEX_UPPER[b >> 4], HEX_UPPER[b & 0x0F]}
			_buf_bytes(fb, esc[:])
		}
		i += 1
		run_start = i
	}
	if run_start < n {
		_buf_bytes(fb, bytes[run_start:n])
	}
}

// Write a strict RFC 8259 JSON string literal, replacing invalid UTF-8 bytes with \uFFFD.
@(private = "file")
write_json_string :: #force_inline proc(#no_alias fb: ^_Fmt_Buf, s: string) {
	bytes := transmute([]u8)s
	slen := len(bytes)
	if intrinsics.likely(fb.n + slen + 2 <= _FMT_BUF_CAP) {
		dst := fb.n
		#no_bounds_check {
			fb.buf[dst] = '"'
			dst += 1
			for i := 0; i < slen; i += 1 {
				b := bytes[i]
				if intrinsics.unlikely(_JSON_SPECIAL_LUT[b] != 0) {
					fb.n = dst + i
					write_json_string_tail(fb, s[i:])
					return
				}
				fb.buf[dst + i] = b
			}
			fb.buf[dst + slen] = '"'
		}
		fb.n = dst + slen + 1
		return
	}
	_buf_byte(fb, '"')
	write_json_string_tail(fb, s)
}

@(private = "file")
write_json_string_tail :: proc(fb: ^_Fmt_Buf, s: string) {
	bytes := transmute([]u8)s
	n := len(bytes)
	run_start := 0
	i := 0
	for i < n {
		for i + 4 <= n &&
			(_JSON_SPECIAL_LUT[bytes[i]] |
				_JSON_SPECIAL_LUT[bytes[i + 1]] |
				_JSON_SPECIAL_LUT[bytes[i + 2]] |
				_JSON_SPECIAL_LUT[bytes[i + 3]]) == 0 {
			i += 4
		}
		for i < n && _JSON_SPECIAL_LUT[bytes[i]] == 0 {
			i += 1
		}
		if i >= n {
			break
		}

		b := bytes[i]
		if _JSON_SPECIAL_LUT[b] == 1 {
			if i > run_start {
				_buf_bytes(fb, bytes[run_start:i])
			}
			switch b {
			case '"':
				_buf_str(fb, `\"`)
			case '\\':
				_buf_str(fb, `\\`)
			case '\b':
				_buf_str(fb, `\b`)
			case '\f':
				_buf_str(fb, `\f`)
			case '\n':
				_buf_str(fb, `\n`)
			case '\r':
				_buf_str(fb, `\r`)
			case '\t':
				_buf_str(fb, `\t`)
			case:
				esc: [6]u8 = {'\\', 'u', '0', '0', HEX_UPPER[b >> 4], HEX_UPPER[b & 0x0F]}
				_buf_bytes(fb, esc[:])
			}
			i += 1
			run_start = i
			continue
		}

		// Non-ASCII byte: validate UTF-8 sequence; emit \uFFFD on invalid byte(s).
		r, size := utf8.decode_rune_in_string(s[i:])
		if r == utf8.RUNE_ERROR && size == 1 {
			if i > run_start {
				_buf_bytes(fb, bytes[run_start:i])
			}
			_buf_str(fb, `\uFFFD`)
			i += 1
			run_start = i
		} else {
			i += size
		}
	}

	if run_start < n {
		_buf_bytes(fb, bytes[run_start:n])
	}

	_buf_byte(fb, '"')
}

// Write 1 trimmed source line + 1 '^~~~' caret line without ASCII boxes or ANSI colors.
@(private = "file")
write_snippet :: proc(fb: ^_Fmt_Buf, sf: ^source.Source_File, s: span.Span) {
	if len(sf.text) == 0 {
		return
	}

	local_start := host_to_local_clamped(sf, s.start)
	local_end := host_to_local_clamped(sf, max(s.start, s.end))

	// Normalize CRLF middle offset.
	if local_start > 0 && local_start < u32(len(sf.text)) && sf.text[local_start] == '\n' && sf.text[local_start - 1] == '\r' {
		local_start -= 1
	}

	// Locate [line_start, line_end) containing local_start.
	bytes := transmute([]u8)sf.text
	n := len(bytes)
	line_start := int(local_start)
	for line_start > 0 && bytes[line_start - 1] != '\n' && bytes[line_start - 1] != '\r' {
		line_start -= 1
	}
	line_end := int(local_start)
	for line_end < n && bytes[line_end] != '\n' && bytes[line_end] != '\r' {
		line_end += 1
	}

	raw_line := sf.text[line_start:line_end]
	span_rel_start := int(local_start) - line_start
	span_rel_end := min(int(local_end), line_end) - line_start
	if span_rel_end < span_rel_start {
		span_rel_end = span_rel_start
	}

	// Trim leading horizontal whitespace without passing span_rel_start.
	lead := 0
	for lead < span_rel_start && (raw_line[lead] == ' ' || raw_line[lead] == '\t') {
		lead += 1
	}
	// Trim trailing horizontal whitespace without cutting before span_rel_end.
	trail := len(raw_line)
	for trail > span_rel_end && (raw_line[trail - 1] == ' ' || raw_line[trail - 1] == '\t') {
		trail -= 1
	}

	trimmed := raw_line[lead:trail]

	// Line 1: 2-space indent + trimmed source line (tabs normalized to single space for exact caret alignment).
	_buf_str(fb, "  ")
	trimmed_bytes := transmute([]u8)trimmed
	t_start := 0
	for ch, ti in trimmed_bytes {
		if ch == '\t' {
			if ti > t_start {
				_buf_bytes(fb, trimmed_bytes[t_start:ti])
			}
			_buf_byte(fb, ' ')
			t_start = ti + 1
		}
	}
	if t_start < len(trimmed_bytes) {
		_buf_bytes(fb, trimmed_bytes[t_start:])
	}
	_buf_byte(fb, '\n')

	// Line 2: 2-space indent + spaces + ^~~~ caret underline.
	indent_cols := count_display_cols(raw_line[lead:span_rel_start])
	caret_cols := count_display_cols(raw_line[span_rel_start:span_rel_end])
	if caret_cols < 1 {
		caret_cols = 1
	}

	_buf_str(fb, "  ")
	_buf_repeat(fb, ' ', indent_cols)
	_buf_byte(fb, '^')
	_buf_repeat(fb, '~', caret_cols - 1)
	_buf_byte(fb, '\n')
}

@(private = "file")
count_display_cols :: proc "contextless" (s: string) -> int {
	cols := 0
	for b in transmute([]u8)s {
		if (b & 0xC0) != 0x80 {
			cols += 1
		}
	}
	return cols
}
