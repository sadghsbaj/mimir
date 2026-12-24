#+vet explicit-allocators
package test_coverage

import "core:encoding/base64"
import "core:mem"
import "core:slice"
import "core:strings"
import "mimir:arena"
import json "../../json"

// Hard cap on sourcemap JSON size (32 MiB) for inline base64/percent-encoded and external `.map` files.
MAX_SOURCEMAP_BYTES :: 32 * mem.Megabyte

// Single decoded SourceMap v3 mapping segment (0-based coordinates).
Source_Map_Segment :: struct {
	gen_col:    u32,
	source_idx: i32, // -1 when 1-field unmapped segment
	orig_line:  u32,
	orig_col:   u32,
	name_idx:   i32, // -1 when no name field
}

// Slice descriptor into `Source_Map.segments` for one 0-based generated line.
Source_Map_Line :: struct {
	start: u32,
	count: u32,
}

// Pure-Odin arena-allocated SourceMap v3 table.
Source_Map :: struct {
	sources:         []string,
	sources_content: []string,
	source_root:     string,
	names:           []string,
	lines:           []Source_Map_Line,
	segments:        []Source_Map_Segment,
	valid:           bool,
}

// Resolved 1-based original line and 0-based original column.
Original_Position :: struct {
	source:     string,
	source_idx: i32,
	line:       u32, // 1-based
	col:        u32, // 0-based
	found:      bool,
}

@(private = "file")
_VLQ_BASE_SHIFT :: u32(5)
@(private = "file")
_VLQ_BASE_MASK :: u32((1 << _VLQ_BASE_SHIFT) - 1) // 0x1F
@(private = "file")
_VLQ_CONTINUATION_BIT :: u32(1 << _VLQ_BASE_SHIFT) // 0x20
@(private = "file")
_VLQ_MAX_SHIFT :: u32(35) // Caps decoded integers cleanly within signed 32-bit range

@(private = "file", rodata)
_BASE64_LUT := [256]i8{
	'+' = 62,
	'/' = 63,
	'0' = 52, '1' = 53, '2' = 54, '3' = 55, '4' = 56,
	'5' = 57, '6' = 58, '7' = 59, '8' = 60, '9' = 61,
	'A' = 0,  'B' = 1,  'C' = 2,  'D' = 3,  'E' = 4,  'F' = 5,  'G' = 6,
	'H' = 7,  'I' = 8,  'J' = 9,  'K' = 10, 'L' = 11, 'M' = 12, 'N' = 13,
	'O' = 14, 'P' = 15, 'Q' = 16, 'R' = 17, 'S' = 18, 'T' = 19, 'U' = 20,
	'V' = 21, 'W' = 22, 'X' = 23, 'Y' = 24, 'Z' = 25,
	'a' = 26, 'b' = 27, 'c' = 28, 'd' = 29, 'e' = 30, 'f' = 31, 'g' = 32,
	'h' = 33, 'i' = 34, 'j' = 35, 'k' = 36, 'l' = 37, 'm' = 38, 'n' = 39,
	'o' = 40, 'p' = 41, 'q' = 42, 'r' = 43, 's' = 44, 't' = 45, 'u' = 46,
	'v' = 47, 'w' = 48, 'x' = 49, 'y' = 50, 'z' = 51,
}

@(private = "file", require_results)
_b64_digit :: #force_inline proc "contextless" (b: u8) -> i8 {
	if b == 'A' {
		return 0
	}
	v := _BASE64_LUT[b]
	return v if v != 0 else -1
}

// Decodes one signed Base64-VLQ integer starting at `s[pos^]`, advancing `pos^`.
// Bounds-safe and overflow-safe on arbitrary malformed input.
@(require_results)
decode_vlq :: proc "contextless" (s: string, pos: ^int) -> (val: i64, ok: bool) {
	if pos == nil || pos^ < 0 || pos^ >= len(s) {
		return 0, false
	}
	result: u64 = 0
	shift: u32 = 0
	for {
		if pos^ >= len(s) {
			return 0, false // Truncated continuation sequence
		}
		d := _b64_digit(s[pos^])
		if d < 0 {
			return 0, false
		}
		pos^ += 1
		if shift > _VLQ_MAX_SHIFT {
			return 0, false
		}
		digit := u32(d)
		result |= u64(digit & _VLQ_BASE_MASK) << shift
		shift += _VLQ_BASE_SHIFT
		if (digit & _VLQ_CONTINUATION_BIT) == 0 {
			break
		}
	}
	is_neg := (result & 1) != 0
	mag := i64(result >> 1)
	if is_neg {
		return -mag, true
	}
	return mag, true
}

// Decodes SourceMap v3 `mappings` string into arena `a`.
// Handles empty lines (`;`), multi-segment lines (`,`), 1/4/5-field segments, negative deltas,
// validates `source_idx < len(sources)` when sources are provided, and rejects malformed inputs safely.
@(require_results)
parse_sourcemap_mappings :: proc(
	a: ^arena.Arena,
	mappings: string,
	sources: []string,
	source_root: string,
	names: []string,
	scratch_alloc: mem.Allocator,
	sources_content: []string = nil,
) -> (
	sm: Source_Map,
	ok: bool,
) {
	if a == nil {
		return {}, false
	}

	if len(sources) > 0 {
		dst_src, serr := arena.alloc_slice(a, string, len(sources))
		if serr != nil {
			return {}, false
		}
		for s, i in sources {
			cs, cerr := arena.alloc_string(a, s)
			if cerr != nil {
				return {}, false
			}
			dst_src[i] = cs
		}
		sm.sources = dst_src
	}
	if len(sources_content) > 0 {
		dst_sc, scerr := arena.alloc_slice(a, string, len(sources_content))
		if scerr != nil {
			return {}, false
		}
		for s, i in sources_content {
			if len(s) > 0 {
				cs, cerr := arena.alloc_string(a, s)
				if cerr != nil {
					return {}, false
				}
				dst_sc[i] = cs
			}
		}
		sm.sources_content = dst_sc
	}
	if len(source_root) > 0 {
		sr, serr := arena.alloc_string(a, source_root)
		if serr != nil {
			return {}, false
		}
		sm.source_root = sr
	}
	if len(names) > 0 {
		dst_names, nerr := arena.alloc_slice(a, string, len(names))
		if nerr != nil {
			return {}, false
		}
		for nm, i in names {
			cn, cerr := arena.alloc_string(a, nm)
			if cerr != nil {
				return {}, false
			}
			dst_names[i] = cn
		}
		sm.names = dst_names
	}

	if len(mappings) == 0 {
		sm.valid = true
		return sm, true
	}

	line_count := 1
	for i in 0 ..< len(mappings) {
		if mappings[i] == ';' {
			line_count += 1
		}
	}

	lines_out, lerr := arena.alloc_slice(a, Source_Map_Line, line_count)
	if lerr != nil {
		return {}, false
	}

	segs_dyn, mk_err := make([dynamic]Source_Map_Segment, 0, min(len(mappings) / 2 + 16, 1 << 20), scratch_alloc)
	if mk_err != .None {
		return {}, false
	}
	defer delete(segs_dyn)

	gen_col: i64 = 0
	source_idx: i64 = 0
	orig_line: i64 = 0
	orig_col: i64 = 0
	name_idx: i64 = 0

	cur_line := 0
	line_seg_start := u32(0)
	pos := 0
	n := len(mappings)

	for pos < n {
		ch := mappings[pos]
		if ch == ';' {
			lines_out[cur_line] = Source_Map_Line{
				start = line_seg_start,
				count = u32(len(segs_dyn)) - line_seg_start,
			}
			cur_line += 1
			line_seg_start = u32(len(segs_dyn))
			gen_col = 0
			pos += 1
			continue
		}
		if ch == ',' {
			pos += 1
			continue
		}

		fields: [5]i64
		fcount := 0
		for pos < n && mappings[pos] != ',' && mappings[pos] != ';' {
			if fcount >= 5 {
				return {}, false
			}
			v, vok := decode_vlq(mappings, &pos)
			if !vok {
				return {}, false
			}
			fields[fcount] = v
			fcount += 1
		}

		if fcount != 1 && fcount != 4 && fcount != 5 {
			return {}, false
		}

		gen_col += fields[0]
		if gen_col < 0 || gen_col > i64(max(u32)) {
			return {}, false
		}

		seg := Source_Map_Segment{
			gen_col    = u32(gen_col),
			source_idx = -1,
			name_idx   = -1,
		}

		if fcount >= 4 {
			source_idx += fields[1]
			orig_line += fields[2]
			orig_col += fields[3]
			if source_idx < 0 || source_idx > i64(max(i32)) ||
			   (len(sources) > 0 && source_idx >= i64(len(sources))) ||
			   orig_line < 0 || orig_line > i64(max(u32)) ||
			   orig_col < 0 || orig_col > i64(max(u32)) {
				return {}, false
			}
			seg.source_idx = i32(source_idx)
			seg.orig_line = u32(orig_line)
			seg.orig_col = u32(orig_col)
		}

		if fcount == 5 {
			name_idx += fields[4]
			if name_idx < 0 || name_idx > i64(max(i32)) {
				return {}, false
			}
			seg.name_idx = i32(name_idx)
		}

		if _, aerr := append(&segs_dyn, seg); aerr != .None {
			return {}, false
		}
	}

	if cur_line < line_count {
		lines_out[cur_line] = Source_Map_Line{
			start = line_seg_start,
			count = u32(len(segs_dyn)) - line_seg_start,
		}
	}

	// P2: Use `stable_sort_by` so equal `gen_col` segments preserve deterministic source order.
	for l in lines_out {
		if l.count <= 1 {
			continue
		}
		line_segs := segs_dyn[l.start : l.start + l.count]
		sorted := true
		for i in 1 ..< len(line_segs) {
			if line_segs[i].gen_col < line_segs[i - 1].gen_col {
				sorted = false
				break
			}
		}
		if !sorted {
			slice.stable_sort_by(line_segs, proc(x, y: Source_Map_Segment) -> bool {
				return x.gen_col < y.gen_col
			})
		}
	}

	if len(segs_dyn) > 0 {
		cloned, cerr := arena.alloc_slice_clone(a, segs_dyn[:])
		if cerr != nil {
			return {}, false
		}
		sm.segments = cloned
	}
	sm.lines = lines_out
	sm.valid = true
	return sm, true
}

// Parses a SourceMap v3 JSON object into arena `a`.
@(require_results)
parse_sourcemap_object :: proc(
	a: ^arena.Arena,
	obj: ^json.Object,
	scratch_alloc: mem.Allocator,
) -> (
	sm: Source_Map,
	ok: bool,
) {
	if a == nil || obj == nil {
		return {}, false
	}
	mappings, has_m := json.object_get_string(obj, "mappings")
	if !has_m {
		return {}, false
	}
	source_root, _ := json.object_get_string(obj, "sourceRoot")

	sources_dyn, s_err := make([dynamic]string, 0, 4, scratch_alloc)
	if s_err != .None {
		return {}, false
	}
	defer delete(sources_dyn)

	if src_arr, has_s := json.object_get_array(obj, "sources"); has_s {
		for &v in src_arr {
			if s, sok := json.value_string(&v); sok {
				_, _ = append(&sources_dyn, s)
			} else {
				_, _ = append(&sources_dyn, "")
			}
		}
	}

	names_dyn, n_err := make([dynamic]string, 0, 8, scratch_alloc)
	if n_err != .None {
		return {}, false
	}
	defer delete(names_dyn)

	if nm_arr, has_n := json.object_get_array(obj, "names"); has_n {
		for &v in nm_arr {
			if s, sok := json.value_string(&v); sok {
				_, _ = append(&names_dyn, s)
			} else {
				_, _ = append(&names_dyn, "")
			}
		}
	}

	sources_content_dyn, sc_err := make([dynamic]string, 0, 4, scratch_alloc)
	if sc_err != .None {
		return {}, false
	}
	defer delete(sources_content_dyn)

	if sc_arr, has_sc := json.object_get_array(obj, "sourcesContent"); has_sc {
		for &v in sc_arr {
			if s, sok := json.value_string(&v); sok {
				_, _ = append(&sources_content_dyn, s)
			} else {
				_, _ = append(&sources_content_dyn, "")
			}
		}
	}

	return parse_sourcemap_mappings(a, mappings, sources_dyn[:], source_root, names_dyn[:], scratch_alloc, sources_content_dyn[:])
}

// Parses a raw SourceMap v3 JSON text string into arena `a`.
// Optional `reuse_scratch` avoids per-file VM arena allocation/teardown on batch workloads.
@(require_results)
parse_sourcemap_json :: proc(
	a: ^arena.Arena,
	json_text: string,
	scratch_alloc: mem.Allocator,
	reuse_scratch: ^arena.Arena = nil,
) -> (
	sm: Source_Map,
	ok: bool,
) {
	if a == nil || len(json_text) == 0 || len(json_text) > MAX_SOURCEMAP_BYTES {
		return {}, false
	}
	local_scratch: arena.Arena
	scratch_ptr := reuse_scratch
	if scratch_ptr == nil {
		if aerr := arena.init(&local_scratch, arena.Arena_Options{
			mode         = .Growing_VM,
			reserve_size = 1 * mem.Megabyte,
			commit_size  = 64 * mem.Kilobyte,
		}); aerr != nil {
			return {}, false
		}
		scratch_ptr = &local_scratch
	} else {
		arena.reset(scratch_ptr)
	}
	defer if reuse_scratch == nil {
		arena.destroy(&local_scratch)
	}

	parsed := json.parse_string(scratch_ptr, json_text, nil, json.Parse_Options{
		allow_lone_surrogates = true,
		max_depth             = 64,
	})
	if parsed.has_errors || parsed.doc == nil || !parsed.doc.has_root {
		return {}, false
	}
	obj, obj_ok := json.value_object(&parsed.doc.root)
	if !obj_ok {
		return {}, false
	}
	return parse_sourcemap_object(a, obj, scratch_alloc)
}

// P1-4: Scans from the end of `code` for the last `//# sourceMappingURL=...` or
// `//@ sourceMappingURL=...` directive (ignoring trailing whitespace).
@(require_results)
extract_sourcemap_url_from_code :: proc(code: string) -> string {
	if len(code) == 0 {
		return ""
	}
	// Scan lines backward from the end (check up to last 8 non-empty lines).
	end := len(code)
	checked := 0
	for end > 0 && checked < 8 {
		for end > 0 && (code[end - 1] == '\n' || code[end - 1] == '\r') {
			end -= 1
		}
		if end == 0 {
			break
		}
		start := end
		for start > 0 && code[start - 1] != '\n' {
			start -= 1
		}
		line := strings.trim_space(code[start:end])
		end = start
		if len(line) == 0 {
			continue
		}
		checked += 1
		url := ""
		if strings.has_prefix(line, "//# sourceMappingURL=") {
			url = strings.trim_space(line[len("//# sourceMappingURL="):])
		} else if strings.has_prefix(line, "//@ sourceMappingURL=") {
			url = strings.trim_space(line[len("//@ sourceMappingURL="):])
		} else if strings.has_prefix(line, "/*# sourceMappingURL=") && strings.has_suffix(line, "*/") {
			url = strings.trim_space(line[len("/*# sourceMappingURL=") : len(line) - 2])
		}
		if len(url) > 0 {
			return url
		}
	}
	return ""
}

// P1-4: Decodes an inline `data:application/json[;charset=utf-8][;base64],<payload>`
// sourcemap URL into a heap-allocated JSON string (caller deletes with `alloc`).
@(require_results)
decode_inline_sourcemap_json :: proc(url: string, alloc: mem.Allocator) -> (json_text: string, ok: bool) {
	if !strings.has_prefix(url, "data:") {
		return "", false
	}
	comma := strings.index_byte(url, ',')
	if comma < 0 || comma + 1 >= len(url) {
		return "", false
	}
	meta := url[len("data:"):comma]
	payload := url[comma + 1:]

	// Verify JSON media type (e.g. `application/json`, `application/json;charset=utf-8;base64`).
	if !strings.has_prefix(meta, "application/json") {
		return "", false
	}

	is_base64 := strings.has_suffix(meta, ";base64") || strings.contains(meta, ";base64;")
	if is_base64 {
		// Base64 expands 3 bytes to 4 chars; reject oversized payloads before decoding.
		max_b64_len :: (MAX_SOURCEMAP_BYTES / 3 + 1) * 4 + 4
		if len(payload) > max_b64_len {
			return "", false
		}
		decoded, derr := base64.decode(payload, allocator = alloc)
		if derr != nil || len(decoded) == 0 || len(decoded) > MAX_SOURCEMAP_BYTES {
			if len(decoded) > 0 {
				delete(decoded, alloc)
			}
			return "", false
		}
		return string(decoded), true
	}

	// Non-base64 URL percent-encoded JSON payload (each output byte is at most 3 input chars).
	if len(payload) > MAX_SOURCEMAP_BYTES * 3 {
		return "", false
	}
	buf, berr := make([]u8, min(len(payload), MAX_SOURCEMAP_BYTES), alloc)
	if berr != .None {
		return "", false
	}
	w := 0
	i := 0
	for i < len(payload) {
		if w >= MAX_SOURCEMAP_BYTES {
			delete(buf, alloc)
			return "", false
		}
		ch := payload[i]
		if ch == '%' && i + 2 < len(payload) {
			hi := _sm_hex_val(payload[i + 1])
			lo := _sm_hex_val(payload[i + 2])
			if hi >= 0 && lo >= 0 {
				ch = u8((hi << 4) | lo)
				i += 3
			} else {
				i += 1
			}
		} else {
			i += 1
		}
		buf[w] = ch
		w += 1
	}
	if w == len(buf) {
		return string(buf), true
	}
	out, cerr := strings.clone(string(buf[:w]), alloc)
	delete(buf, alloc)
	return out, cerr == .None
}

// P1-4: Joins `source_root` + `source` (inserting `/` if missing) and resolves relative
// paths against `map_dir`, collapsing `.` and `..` segments cleanly into arena `a`.
@(require_results)
resolve_sourcemap_source_path :: proc(
	a: ^arena.Arena,
	source_root: string,
	source: string,
	map_dir: string,
	scratch_alloc: mem.Allocator,
) -> string {
	if a == nil || len(source) == 0 {
		return ""
	}
	if strings.has_prefix(source, "file://") || strings.has_prefix(source, "/@fs/") {
		out, _ := arena.alloc_string(a, source)
		return out
	}

	combined := source
	owned_combined := ""
	defer if len(owned_combined) > 0 {
		delete(owned_combined, scratch_alloc)
	}

	if len(source_root) > 0 && !strings.has_prefix(source, "/") && !(len(source) >= 2 && source[1] == ':') {
		sr := source_root
		if strings.has_suffix(sr, "/") || strings.has_suffix(sr, "\\") {
			owned_combined = strings.concatenate({sr, source}, scratch_alloc)
		} else {
			owned_combined = strings.concatenate({sr, "/", source}, scratch_alloc)
		}
		combined = owned_combined
	}

	full := combined
	owned_full := ""
	defer if len(owned_full) > 0 {
		delete(owned_full, scratch_alloc)
	}

	is_abs := strings.has_prefix(combined, "/") || strings.has_prefix(combined, "file://") ||
		(len(combined) >= 2 && combined[1] == ':')
	if !is_abs && len(map_dir) > 0 {
		if strings.has_suffix(map_dir, "/") || strings.has_suffix(map_dir, "\\") {
			owned_full = strings.concatenate({map_dir, combined}, scratch_alloc)
		} else {
			owned_full = strings.concatenate({map_dir, "/", combined}, scratch_alloc)
		}
		full = owned_full
	}

	return _normalize_dot_segments_arena(a, full, scratch_alloc)
}

@(private = "file", require_results)
_normalize_dot_segments_arena :: proc(a: ^arena.Arena, raw: string, scratch_alloc: mem.Allocator) -> string {
	if len(raw) == 0 {
		return ""
	}
	leading_slash := raw[0] == '/' || raw[0] == '\\'
	segs, err := make([dynamic]string, 0, 16, scratch_alloc)
	if err != .None {
		out, _ := arena.alloc_string(a, raw)
		return out
	}
	defer delete(segs)

	i := 0
	for i < len(raw) {
		for i < len(raw) && (raw[i] == '/' || raw[i] == '\\') {
			i += 1
		}
		start := i
		for i < len(raw) && raw[i] != '/' && raw[i] != '\\' {
			i += 1
		}
		if i == start {
			break
		}
		part := raw[start:i]
		if part == "." {
			continue
		}
		if part == ".." {
			if len(segs) > 0 && segs[len(segs) - 1] != ".." {
				pop(&segs)
			} else if !leading_slash {
				_, _ = append(&segs, part)
			}
			continue
		}
		_, _ = append(&segs, part)
	}

	total := (1 if leading_slash else 0)
	for s, idx in segs {
		if idx > 0 {
			total += 1
		}
		total += len(s)
	}
	if total == 0 {
		out, _ := arena.alloc_string(a, "/" if leading_slash else ".")
		return out
	}
	buf, berr := arena.alloc_slice(a, u8, total)
	if berr != nil {
		return ""
	}
	off := 0
	if leading_slash {
		buf[off] = '/'
		off += 1
	}
	for s, idx in segs {
		if idx > 0 {
			buf[off] = '/'
			off += 1
		}
		copy(buf[off:], s)
		off += len(s)
	}
	return string(buf[:off])
}

@(private = "file", require_results)
_sm_hex_val :: #force_inline proc "contextless" (b: u8) -> int {
	switch b {
	case '0' ..= '9':
		return int(b - '0')
	case 'a' ..= 'f':
		return int(b - 'a') + 10
	case 'A' ..= 'F':
		return int(b - 'A') + 10
	}
	return -1
}

// Exact SourceMap v3 greatest-lower-bound lookup for 1-based `gen_line` and 0-based `gen_col`.
@(require_results)
sourcemap_lookup :: proc "contextless" (
	sm: ^Source_Map,
	gen_line_1based: u32,
	gen_col_0based: u32,
) -> Original_Position {
	if sm == nil || !sm.valid || gen_line_1based == 0 {
		return {}
	}
	line_idx := int(gen_line_1based - 1)
	if line_idx >= len(sm.lines) {
		return {}
	}
	l := sm.lines[line_idx]
	if l.count == 0 {
		return {}
	}
	segs := sm.segments[l.start : l.start + l.count]

	lo := 0
	hi := len(segs)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		if segs[mid].gen_col <= gen_col_0based {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	if lo == 0 {
		return {}
	}
	seg := segs[lo - 1]
	if seg.source_idx < 0 {
		return {}
	}
	src := ""
	if int(seg.source_idx) < len(sm.sources) {
		src = sm.sources[seg.source_idx]
	}
	return Original_Position{
		source     = src,
		source_idx = seg.source_idx,
		line       = seg.orig_line + 1,
		col        = seg.orig_col,
		found      = true,
	}
}

// Coverage-friendly lookup: tries exact GLB lookup first; if `gen_col_0based` falls in
// leading indentation before the line's first segment, falls back to the first mapped
// segment on `gen_line_1based`. Returns `found = false` on unmapped synthetic lines.
@(require_results)
sourcemap_lookup_line_best :: proc "contextless" (
	sm: ^Source_Map,
	gen_line_1based: u32,
	gen_col_0based: u32,
) -> Original_Position {
	pos := sourcemap_lookup(sm, gen_line_1based, gen_col_0based)
	if pos.found {
		return pos
	}
	if sm == nil || !sm.valid || gen_line_1based == 0 {
		return {}
	}
	line_idx := int(gen_line_1based - 1)
	if line_idx >= len(sm.lines) {
		return {}
	}
	l := sm.lines[line_idx]
	if l.count == 0 {
		return {}
	}
	segs := sm.segments[l.start : l.start + l.count]
	for seg in segs {
		if seg.source_idx >= 0 {
			src := ""
			if int(seg.source_idx) < len(sm.sources) {
				src = sm.sources[seg.source_idx]
			}
			return Original_Position{
				source     = src,
				source_idx = seg.source_idx,
				line       = seg.orig_line + 1,
				col        = seg.orig_col,
				found      = true,
			}
		}
	}
	return {}
}
