#+vet explicit-allocators
package diag

import "core:io"
import "core:strconv"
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
	return format_compact_impl(w, d, sf, nil, opts)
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
	return format_compact_impl(w, d, primary_sf, sources, opts)
}

// Format all diagnostics in bag against a single optional Source_File.
@(require_results)
format_bag_compact :: proc(
	w: io.Writer,
	bag: ^Diag_Bag,
	sf: ^source.Source_File = nil,
	opts: Format_Options = {},
) -> io.Error {
	if bag == nil {
		return .None
	}
	for &d in bag.items {
		if err := format_compact_impl(w, &d, sf, nil, opts); err != .None {
			return err
		}
	}
	return .None
}

// Format all diagnostics in bag with multi-file Source_Id resolution.
@(require_results)
format_bag_compact_multi :: proc(
	w: io.Writer,
	bag: ^Diag_Bag,
	sources: []source.Source_File,
	opts: Format_Options = {},
) -> io.Error {
	if bag == nil {
		return .None
	}
	for &d in bag.items {
		primary_sf := lookup_source(sources, d.source_id)
		if err := format_compact_impl(w, &d, primary_sf, sources, opts); err != .None {
			return err
		}
	}
	return .None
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
	return format_jsonl_impl(w, d, sf, nil, opts)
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
	return format_jsonl_impl(w, d, primary_sf, sources, opts)
}

// Format all diagnostics in bag as strict RFC 8259 minified JSONL against a single optional Source_File.
@(require_results)
format_bag_jsonl :: proc(
	w: io.Writer,
	bag: ^Diag_Bag,
	sf: ^source.Source_File = nil,
	opts: Format_Options = {},
) -> io.Error {
	if bag == nil {
		return .None
	}
	for &d in bag.items {
		if err := format_jsonl_impl(w, &d, sf, nil, opts); err != .None {
			return err
		}
	}
	return .None
}

// Format all diagnostics in bag as strict RFC 8259 minified JSONL with multi-file Source_Id resolution.
@(require_results)
format_bag_jsonl_multi :: proc(
	w: io.Writer,
	bag: ^Diag_Bag,
	sources: []source.Source_File,
	opts: Format_Options = {},
) -> io.Error {
	if bag == nil {
		return .None
	}
	for &d in bag.items {
		primary_sf := lookup_source(sources, d.source_id)
		if err := format_jsonl_impl(w, &d, primary_sf, sources, opts); err != .None {
			return err
		}
	}
	return .None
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
	w: io.Writer,
	d: ^Diagnostic,
	primary_sf: ^source.Source_File,
	sources: []source.Source_File,
	opts: Format_Options,
) -> io.Error {
	// 1. path:line:col[-line:col]
	if primary_sf != nil && len(primary_sf.path) > 0 {
		if _, err := io.write_string(w, primary_sf.path); err != .None {
			return err
		}
		if err := io.write_byte(w, ':'); err != .None {
			return err
		}
	}

	loc := resolve_span_loc(primary_sf, d.span, opts.col_encoding)
	if err := write_compact_loc(w, loc); err != .None {
		return err
	}

	// 2. E[!][CODE]
	if err := io.write_byte(w, ' '); err != .None {
		return err
	}
	if err := io.write_byte(w, severity_char(d.severity)); err != .None {
		return err
	}
	if .Fatal in d.flags {
		if err := io.write_byte(w, '!'); err != .None {
			return err
		}
	}
	if d.code != DIAG_NONE {
		if err := io.write_byte(w, '['); err != .None {
			return err
		}
		if err := code_write(w, d.code); err != .None {
			return err
		}
		if err := io.write_byte(w, ']'); err != .None {
			return err
		}
	}

	// 3. tag
	if len(d.tag) > 0 {
		if err := io.write_byte(w, ' '); err != .None {
			return err
		}
		if _, err := io.write_string(w, d.tag); err != .None {
			return err
		}
	}

	// 4. [exp="..."]
	if len(d.expected) > 0 {
		if _, err := io.write_string(w, ` exp="`); err != .None {
			return err
		}
		if err := write_compact_escaped(w, d.expected); err != .None {
			return err
		}
		if err := io.write_byte(w, '"'); err != .None {
			return err
		}
	}

	// 5. [got="..."]
	if len(d.found) > 0 {
		if _, err := io.write_string(w, ` got="`); err != .None {
			return err
		}
		if err := write_compact_escaped(w, d.found); err != .None {
			return err
		}
		if err := io.write_byte(w, '"'); err != .None {
			return err
		}
	}

	// 6. at=start..end
	at_start, at_end := safe_span_bounds(d.span)
	if _, err := io.write_string(w, " at="); err != .None {
		return err
	}
	if err := write_u32(w, at_start); err != .None {
		return err
	}
	if _, err := io.write_string(w, ".."); err != .None {
		return err
	}
	if err := write_u32(w, at_end); err != .None {
		return err
	}

	// 7. [hint="..."]
	if len(d.hint) > 0 {
		if _, err := io.write_string(w, ` hint="`); err != .None {
			return err
		}
		if err := write_compact_escaped(w, d.hint); err != .None {
			return err
		}
		if err := io.write_byte(w, '"'); err != .None {
			return err
		}
	}

	// 8. [rel=name@[path:]line:col[-line:col](s..e),...]
	if len(d.labels) > 0 {
		if _, err := io.write_string(w, " rel="); err != .None {
			return err
		}
		for lbl, i in d.labels {
			if i > 0 {
				if err := io.write_byte(w, ','); err != .None {
					return err
				}
			}
			name := lbl.text if len(lbl.text) > 0 else label_kind_name(lbl.kind)
			if _, err := io.write_string(w, name); err != .None {
				return err
			}
			if err := io.write_byte(w, '@'); err != .None {
				return err
			}

			lbl_sf, cross_file := resolve_label_source(lbl, d.source_id, primary_sf, sources)
			if cross_file && lbl_sf != nil && len(lbl_sf.path) > 0 {
				if _, err := io.write_string(w, lbl_sf.path); err != .None {
					return err
				}
				if err := io.write_byte(w, ':'); err != .None {
					return err
				}
			}

			lbl_loc := resolve_span_loc(lbl_sf, lbl.span, opts.col_encoding)
			if err := write_compact_loc(w, lbl_loc); err != .None {
				return err
			}

			lbl_start, lbl_end := safe_span_bounds(lbl.span)
			if err := io.write_byte(w, '('); err != .None {
				return err
			}
			if err := write_u32(w, lbl_start); err != .None {
				return err
			}
			if _, err := io.write_string(w, ".."); err != .None {
				return err
			}
			if err := write_u32(w, lbl_end); err != .None {
				return err
			}
			if err := io.write_byte(w, ')'); err != .None {
				return err
			}
		}
	}

	// 9. [fix|fix?|fix!=s..e:"...",...]
	edits := diag_fix_edits(d)
	if len(edits) > 0 {
		safety, _ := diag_fix_safety(d)
		switch safety {
		case .Safe:
			if _, err := io.write_string(w, " fix="); err != .None {
				return err
			}
		case .Suggestion:
			if _, err := io.write_string(w, " fix?="); err != .None {
				return err
			}
		case .Dangerous:
			if _, err := io.write_string(w, " fix!="); err != .None {
				return err
			}
		}
		for ed, i in edits {
			if i > 0 {
				if err := io.write_byte(w, ','); err != .None {
					return err
				}
			}
			ed_start, ed_end := safe_span_bounds(ed.span)
			if err := write_u32(w, ed_start); err != .None {
				return err
			}
			if _, err := io.write_string(w, ".."); err != .None {
				return err
			}
			if err := write_u32(w, ed_end); err != .None {
				return err
			}
			if _, err := io.write_string(w, `:"`); err != .None {
				return err
			}
			if err := write_compact_escaped(w, ed.replacement); err != .None {
				return err
			}
			if err := io.write_byte(w, '"'); err != .None {
				return err
			}
		}
	}

	if err := io.write_byte(w, '\n'); err != .None {
		return err
	}

	// 10. Optional 1 trimmed source line + ^~~~ caret line (zero ASCII boxes, zero ANSI colors).
	if opts.include_snippet && primary_sf != nil && !span.is_none(d.span) {
		if err := write_snippet(w, primary_sf, d.span); err != .None {
			return err
		}
	}

	return .None
}

@(private = "file")
format_jsonl_impl :: proc(
	w: io.Writer,
	d: ^Diagnostic,
	primary_sf: ^source.Source_File,
	sources: []source.Source_File,
	opts: Format_Options,
) -> io.Error {
	path := primary_sf.path if primary_sf != nil else ""
	at_start, at_end := safe_span_bounds(d.span)
	loc := resolve_span_loc(primary_sf, d.span, opts.col_encoding)

	// Required keys in strict order: "f", "s", "c", "t", "at", "loc".
	if _, err := io.write_string(w, `{"f":`); err != .None {
		return err
	}
	if err := write_json_string(w, path); err != .None {
		return err
	}

	if _, err := io.write_string(w, `,"s":"`); err != .None {
		return err
	}
	if err := io.write_byte(w, severity_char(d.severity)); err != .None {
		return err
	}
	if _, err := io.write_string(w, `","c":"`); err != .None {
		return err
	}
	if err := code_write(w, d.code); err != .None {
		return err
	}
	if _, err := io.write_string(w, `","t":`); err != .None {
		return err
	}
	if err := write_json_string(w, d.tag); err != .None {
		return err
	}

	if _, err := io.write_string(w, `,"at":[`); err != .None {
		return err
	}
	if err := write_u32(w, at_start); err != .None {
		return err
	}
	if err := io.write_byte(w, ','); err != .None {
		return err
	}
	if err := write_u32(w, at_end); err != .None {
		return err
	}
	if _, err := io.write_string(w, `],"loc":[`); err != .None {
		return err
	}
	if err := write_json_loc(w, loc); err != .None {
		return err
	}
	if err := io.write_byte(w, ']'); err != .None {
		return err
	}

	// Optional keys omitted when empty/false/nil.
	if .Fatal in d.flags {
		if _, err := io.write_string(w, `,"fatal":true`); err != .None {
			return err
		}
	}

	if len(d.expected) > 0 {
		if _, err := io.write_string(w, `,"exp":`); err != .None {
			return err
		}
		if err := write_json_string(w, d.expected); err != .None {
			return err
		}
	}

	if len(d.found) > 0 {
		if _, err := io.write_string(w, `,"got":`); err != .None {
			return err
		}
		if err := write_json_string(w, d.found); err != .None {
			return err
		}
	}

	if len(d.hint) > 0 {
		if _, err := io.write_string(w, `,"hint":`); err != .None {
			return err
		}
		if err := write_json_string(w, d.hint); err != .None {
			return err
		}
	}

	if len(d.labels) > 0 {
		if _, err := io.write_string(w, `,"rel":[`); err != .None {
			return err
		}
		for lbl, i in d.labels {
			if i > 0 {
				if err := io.write_byte(w, ','); err != .None {
					return err
				}
			}
			lbl_sf, cross_file := resolve_label_source(lbl, d.source_id, primary_sf, sources)
			lbl_loc := resolve_span_loc(lbl_sf, lbl.span, opts.col_encoding)
			lbl_start, lbl_end := safe_span_bounds(lbl.span)
			name := lbl.text if len(lbl.text) > 0 else label_kind_name(lbl.kind)

			if _, err := io.write_string(w, `{"t":`); err != .None {
				return err
			}
			if err := write_json_string(w, name); err != .None {
				return err
			}
			if _, err := io.write_string(w, `,"at":[`); err != .None {
				return err
			}
			if err := write_u32(w, lbl_start); err != .None {
				return err
			}
			if err := io.write_byte(w, ','); err != .None {
				return err
			}
			if err := write_u32(w, lbl_end); err != .None {
				return err
			}
			if _, err := io.write_string(w, `],"loc":[`); err != .None {
				return err
			}
			if err := write_json_loc(w, lbl_loc); err != .None {
				return err
			}
			if err := io.write_byte(w, ']'); err != .None {
				return err
			}
			if cross_file && lbl_sf != nil && len(lbl_sf.path) > 0 {
				if _, err := io.write_string(w, `,"f":`); err != .None {
					return err
				}
				if err := write_json_string(w, lbl_sf.path); err != .None {
					return err
				}
			}
			if err := io.write_byte(w, '}'); err != .None {
				return err
			}
		}
		if err := io.write_byte(w, ']'); err != .None {
			return err
		}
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
		if _, err := io.write_string(w, `,"fix":{"k":"`); err != .None {
			return err
		}
		if _, err := io.write_string(w, safety_str); err != .None {
			return err
		}
		if _, err := io.write_string(w, `","e":[`); err != .None {
			return err
		}
		for ed, i in edits {
			if i > 0 {
				if err := io.write_byte(w, ','); err != .None {
					return err
				}
			}
			ed_start, ed_end := safe_span_bounds(ed.span)
			if err := io.write_byte(w, '['); err != .None {
				return err
			}
			if err := write_u32(w, ed_start); err != .None {
				return err
			}
			if err := io.write_byte(w, ','); err != .None {
				return err
			}
			if err := write_u32(w, ed_end); err != .None {
				return err
			}
			if err := io.write_byte(w, ','); err != .None {
				return err
			}
			if err := write_json_string(w, ed.replacement); err != .None {
				return err
			}
			if err := io.write_byte(w, ']'); err != .None {
				return err
			}
		}
		if _, err := io.write_string(w, "]}"); err != .None {
			return err
		}
	}

	if _, err := io.write_string(w, "}\n"); err != .None {
		return err
	}
	return .None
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
resolve_span_loc :: proc "contextless" (
	sf: ^source.Source_File,
	s: span.Span,
	enc: source.Position_Encoding,
) -> Span_Loc {
	if sf == nil || span.is_none(s) {
		return {}
	}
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
write_compact_loc :: proc(w: io.Writer, loc: Span_Loc) -> io.Error {
	if err := write_u32(w, loc.start_line); err != .None {
		return err
	}
	if err := io.write_byte(w, ':'); err != .None {
		return err
	}
	if err := write_u32(w, loc.start_col); err != .None {
		return err
	}
	if loc.start_line != loc.end_line || loc.start_col != loc.end_col {
		if err := io.write_byte(w, '-'); err != .None {
			return err
		}
		if err := write_u32(w, loc.end_line); err != .None {
			return err
		}
		if err := io.write_byte(w, ':'); err != .None {
			return err
		}
		if err := write_u32(w, loc.end_col); err != .None {
			return err
		}
	}
	return .None
}

@(private = "file")
write_json_loc :: proc(w: io.Writer, loc: Span_Loc) -> io.Error {
	if err := write_u32(w, loc.start_line); err != .None {
		return err
	}
	if err := io.write_byte(w, ','); err != .None {
		return err
	}
	if err := write_u32(w, loc.start_col); err != .None {
		return err
	}
	if err := io.write_byte(w, ','); err != .None {
		return err
	}
	if err := write_u32(w, loc.end_line); err != .None {
		return err
	}
	if err := io.write_byte(w, ','); err != .None {
		return err
	}
	return write_u32(w, loc.end_col)
}

@(private = "file")
write_u32 :: proc(w: io.Writer, v: u32) -> io.Error {
	buf: [16]u8
	s, _ := strconv.write_uint(buf[:], u64(v), 10)
	_, err := io.write_string(w, s)
	return err
}

@(private = "file")
HEX_UPPER := [16]u8{'0', '1', '2', '3', '4', '5', '6', '7', '8', '9', 'A', 'B', 'C', 'D', 'E', 'F'}

// Escape quoted compact-format string: \", \\, \n, \r, \t, \xHH for < 0x20.
@(private = "file")
write_compact_escaped :: proc(w: io.Writer, s: string) -> io.Error {
	bytes := transmute([]u8)s
	run_start := 0
	for i := 0; i < len(bytes); i += 1 {
		b := bytes[i]
		if b != '"' && b != '\\' && b >= 0x20 {
			continue
		}
		if i > run_start {
			if _, err := io.write(w, bytes[run_start:i]); err != .None {
				return err
			}
		}
		switch b {
		case '"':
			if _, err := io.write_string(w, `\"`); err != .None {
				return err
			}
		case '\\':
			if _, err := io.write_string(w, `\\`); err != .None {
				return err
			}
		case '\n':
			if _, err := io.write_string(w, `\n`); err != .None {
				return err
			}
		case '\r':
			if _, err := io.write_string(w, `\r`); err != .None {
				return err
			}
		case '\t':
			if _, err := io.write_string(w, `\t`); err != .None {
				return err
			}
		case:
			esc: [4]u8 = {'\\', 'x', HEX_UPPER[b >> 4], HEX_UPPER[b & 0x0F]}
			if _, err := io.write(w, esc[:]); err != .None {
				return err
			}
		}
		run_start = i + 1
	}
	if run_start < len(bytes) {
		if _, err := io.write(w, bytes[run_start:]); err != .None {
			return err
		}
	}
	return .None
}

// Write a strict RFC 8259 JSON string literal, replacing invalid UTF-8 bytes with \uFFFD.
@(private = "file")
write_json_string :: proc(w: io.Writer, s: string) -> io.Error {
	if err := io.write_byte(w, '"'); err != .None {
		return err
	}

	bytes := transmute([]u8)s
	n := len(bytes)
	run_start := 0
	i := 0
	for i < n {
		b := bytes[i]
		if b < 0x80 {
			if b != '"' && b != '\\' && b >= 0x20 {
				i += 1
				continue
			}
			if i > run_start {
				if _, err := io.write(w, bytes[run_start:i]); err != .None {
					return err
				}
			}
			switch b {
			case '"':
				if _, err := io.write_string(w, `\"`); err != .None {
					return err
				}
			case '\\':
				if _, err := io.write_string(w, `\\`); err != .None {
					return err
				}
			case '\b':
				if _, err := io.write_string(w, `\b`); err != .None {
					return err
				}
			case '\f':
				if _, err := io.write_string(w, `\f`); err != .None {
					return err
				}
			case '\n':
				if _, err := io.write_string(w, `\n`); err != .None {
					return err
				}
			case '\r':
				if _, err := io.write_string(w, `\r`); err != .None {
					return err
				}
			case '\t':
				if _, err := io.write_string(w, `\t`); err != .None {
					return err
				}
			case:
				esc: [6]u8 = {'\\', 'u', '0', '0', HEX_UPPER[b >> 4], HEX_UPPER[b & 0x0F]}
				if _, err := io.write(w, esc[:]); err != .None {
					return err
				}
			}
			i += 1
			run_start = i
			continue
		}

		// Non-ASCII byte: validate UTF-8 sequence; emit \uFFFD on invalid byte(s).
		r, size := utf8.decode_rune_in_string(s[i:])
		if r == utf8.RUNE_ERROR && size == 1 {
			if i > run_start {
				if _, err := io.write(w, bytes[run_start:i]); err != .None {
					return err
				}
			}
			if _, err := io.write_string(w, `\uFFFD`); err != .None {
				return err
			}
			i += 1
			run_start = i
		} else {
			i += size
		}
	}

	if run_start < n {
		if _, err := io.write(w, bytes[run_start:n]); err != .None {
			return err
		}
	}

	return io.write_byte(w, '"')
}

// Write 1 trimmed source line + 1 '^~~~' caret line without ASCII boxes or ANSI colors.
@(private = "file")
write_snippet :: proc(w: io.Writer, sf: ^source.Source_File, s: span.Span) -> io.Error {
	if len(sf.text) == 0 {
		return .None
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
	if _, err := io.write_string(w, "  "); err != .None {
		return err
	}
	for ch in transmute([]u8)trimmed {
		out_b := u8(' ') if ch == '\t' else ch
		if err := io.write_byte(w, out_b); err != .None {
			return err
		}
	}
	if err := io.write_byte(w, '\n'); err != .None {
		return err
	}

	// Line 2: 2-space indent + spaces + ^~~~ caret underline.
	indent_cols := count_display_cols(raw_line[lead:span_rel_start])
	caret_cols := count_display_cols(raw_line[span_rel_start:span_rel_end])
	if caret_cols < 1 {
		caret_cols = 1
	}

	if _, err := io.write_string(w, "  "); err != .None {
		return err
	}
	for _ in 0 ..< indent_cols {
		if err := io.write_byte(w, ' '); err != .None {
			return err
		}
	}
	if err := io.write_byte(w, '^'); err != .None {
		return err
	}
	for _ in 1 ..< caret_cols {
		if err := io.write_byte(w, '~'); err != .None {
			return err
		}
	}
	return io.write_byte(w, '\n')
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
