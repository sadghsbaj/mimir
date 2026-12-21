#+vet explicit-allocators
package test_coverage

import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:unicode/utf8"
import "mimir:arena"
import json "../../json"

// Metadata recorded per transformed module in `<run_dir>/sourcemaps.ndjson` (or passed directly in tests).
V8_Transform_Record :: struct {
	url:            string, // Vite module URL / id or `file://` URL
	file:           string, // Original source file path
	code:           string, // Optional transformed JS source (if empty, falls back to reading `file` on disk)
	map_json:       string, // Optional SourceMap v3 JSON string
	anchor_shifted: bool,   // True when `map_json` has the prepended `;` for `__mimir_cov_anchor__`
}

// Options controlling Path B V8 coverage parsing and remapping.
V8_Parse_Options :: struct {
	project_root: string,
	transforms:   []V8_Transform_Record,
}

// Fast exact UTF-16 code-unit offset -> 1-based `(line, col)` lookup table.
// V8 `ScriptCoverage` offsets count UTF-16 code units (surrogate pairs = 2 units).
Utf16_Line_Table :: struct {
	line_u16_starts:  []u32, // UTF-16 start offset of each 1-based line (`[0] == 0`)
	line_byte_starts: []u32, // UTF-8 byte start offset of each 1-based line (`[0] == 0`)
	total_u16_len:    u32,
	total_byte_len:   u32,
	_alloc:           mem.Allocator,
}

// Builds a `Utf16_Line_Table` over UTF-8 source `code` in a single pass.
@(require_results)
build_utf16_line_table :: proc(code: string, alloc: mem.Allocator) -> (tbl: Utf16_Line_Table, ok: bool) {
	u16_starts, e1 := make([dynamic]u32, 0, 64, alloc)
	if e1 != .None {
		return {}, false
	}
	byte_starts, e2 := make([dynamic]u32, 0, 64, alloc)
	if e2 != .None {
		delete(u16_starts)
		return {}, false
	}

	_, _ = append(&u16_starts, 0)
	_, _ = append(&byte_starts, 0)

	u16_pos: u32 = 0
	byte_pos := 0
	for byte_pos < len(code) {
		b := code[byte_pos]
		if b < 0x80 {
			u16_pos += 1
			byte_pos += 1
			if b == '\n' {
				_, _ = append(&u16_starts, u16_pos)
				_, _ = append(&byte_starts, u32(byte_pos))
			}
			continue
		}
		r, size := utf8.decode_rune_in_string(code[byte_pos:])
		u16_units: u32 = 2 if r > 0xffff else 1
		u16_pos += u16_units
		byte_pos += size
	}

	return Utf16_Line_Table{
		line_u16_starts  = u16_starts[:],
		line_byte_starts = byte_starts[:],
		total_u16_len    = u16_pos,
		total_byte_len   = u32(len(code)),
		_alloc           = alloc,
	}, true
}

utf16_line_table_destroy :: proc(tbl: ^Utf16_Line_Table) {
	if tbl == nil {
		return
	}
	if tbl._alloc.procedure != nil {
		delete(tbl.line_u16_starts, tbl._alloc)
		delete(tbl.line_byte_starts, tbl._alloc)
	}
	tbl^ = {}
}

// Converts a 0-based UTF-16 code-unit offset into 1-based `line` and 0-based UTF-16 `col`.
@(require_results)
utf16_offset_to_line_col :: proc "contextless" (
	tbl: ^Utf16_Line_Table,
	u16_off: u32,
) -> (
	line_1based: u32,
	col_0based: u32,
) {
	if tbl == nil || len(tbl.line_u16_starts) == 0 {
		return 1, 0
	}
	off := min(u16_off, tbl.total_u16_len)
	lo := 0
	hi := len(tbl.line_u16_starts)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		if tbl.line_u16_starts[mid] <= off {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	idx := max(lo - 1, 0)
	return u32(idx + 1), off - tbl.line_u16_starts[idx]
}

// Parses `<run_dir>/sourcemaps.ndjson` lines into arena-allocated `V8_Transform_Record`s.
@(require_results)
parse_sourcemaps_ndjson :: proc(
	ndjson_text: string,
	a: ^arena.Arena,
	alloc: mem.Allocator,
) -> (
	records: []V8_Transform_Record,
	ok: bool,
) {
	if a == nil {
		return nil, false
	}
	if len(ndjson_text) == 0 {
		return nil, true
	}

	out, mk_err := make([dynamic]V8_Transform_Record, 0, 32, alloc)
	if mk_err != .None {
		return nil, false
	}
	defer delete(out)

	scratch: arena.Arena
	if aerr := arena.init(&scratch, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 2 * mem.Megabyte,
		commit_size  = 128 * mem.Kilobyte,
	}); aerr != nil {
		return nil, false
	}
	defer arena.destroy(&scratch)

	rest := ndjson_text
	for len(rest) > 0 {
		nl := strings.index_byte(rest, '\n')
		line: string
		if nl < 0 {
			line = rest
			rest = ""
		} else {
			line = rest[:nl]
			rest = rest[nl + 1:]
		}
		trimmed := strings.trim_space(line)
		if len(trimmed) == 0 {
			continue
		}

		arena.reset(&scratch)
		parsed := json.parse_string(&scratch, trimmed, nil, json.Parse_Options{
			allow_lone_surrogates = true,
			max_depth             = 64,
		})
		if parsed.has_errors || parsed.doc == nil || !parsed.doc.has_root {
			continue
		}
		obj, o_ok := json.value_object(&parsed.doc.root)
		if !o_ok {
			continue
		}

		url_raw, _ := json.object_get_string(obj, "url")
		file_raw, _ := json.object_get_string(obj, "file")
		code_raw, _ := json.object_get_string(obj, "code")
		anchor_shifted, _ := json.object_get_bool(obj, "anchor_shifted")

		map_raw := ""
		if map_mem, has_m := json.object_get(obj, "map"); has_m {
			if map_mem.value.kind == .Object {
				// Slice exact original JSON substring using exact byte span from `mimir_json`!
				s0 := int(map_mem.value.span.start)
				s1 := int(map_mem.value.span.end)
				if s0 >= 0 && s1 <= len(trimmed) && s0 < s1 {
					map_raw = trimmed[s0:s1]
				}
			} else if ms, ms_ok := json.value_string(&map_mem.value); ms_ok {
				map_raw = ms
			}
		}

		url_s, _ := arena.alloc_string(a, url_raw)
		file_s, _ := arena.alloc_string(a, file_raw)
		code_s, _ := arena.alloc_string(a, code_raw)
		map_s, _ := arena.alloc_string(a, map_raw)

		_, _ = append(&out, V8_Transform_Record{
			url            = url_s,
			file           = file_s,
			code           = code_s,
			map_json       = map_s,
			anchor_shifted = anchor_shifted,
		})
	}

	if len(out) == 0 {
		return nil, true
	}
	cloned, cerr := arena.alloc_slice_clone(a, out[:])
	if cerr != nil {
		return nil, false
	}
	return cloned, true
}

// Parses all `v8-*.json` files and optional `sourcemaps.ndjson` in `run_dir` into a `Coverage_Report`.
@(require_results)
parse_v8_coverage_dir :: proc(
	run_dir: string,
	project_root: string,
	alloc: mem.Allocator,
) -> (
	rep: Coverage_Report,
	err: Coverage_Error,
) {
	if len(run_dir) == 0 || !os.is_directory(run_dir) {
		return {}, .IO_Error
	}

	sm_arena: arena.Arena
	if aerr := arena.init(&sm_arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 4 * mem.Megabyte,
		commit_size  = 128 * mem.Kilobyte,
	}); aerr != nil {
		return {}, .OOM
	}
	defer arena.destroy(&sm_arena)

	transforms: []V8_Transform_Record
	sm_path, sm_ok := _join_path_alloc(run_dir, "sourcemaps.ndjson", alloc)
	if sm_ok {
		defer delete(sm_path, alloc)
		if os.is_file(sm_path) {
			if sm_bytes, rerr := os.read_entire_file(sm_path, alloc); rerr == nil {
				defer delete(sm_bytes, alloc)
				transforms, _ = parse_sourcemaps_ndjson(string(sm_bytes), &sm_arena, alloc)
			}
		}
	}

	entries, derr := os.read_directory_by_path(run_dir, -1, alloc)
	if derr != nil {
		return {}, .IO_Error
	}
	defer {
		for fi in entries {
			os.file_info_delete(fi, alloc)
		}
		delete(entries, alloc)
	}

	blobs, berr := make([dynamic]string, 0, len(entries), alloc)
	if berr != .None {
		return {}, .OOM
	}
	defer {
		for s in blobs {
			delete(s, alloc)
		}
		delete(blobs)
	}

	for fi in entries {
		if fi.type != .Regular {
			continue
		}
		if !strings.has_prefix(fi.name, "v8-") || !strings.has_suffix(fi.name, ".json") {
			continue
		}
		fp, jok := _join_path_alloc(run_dir, fi.name, alloc)
		if !jok {
			continue
		}
		data, rerr := os.read_entire_file(fp, alloc)
		delete(fp, alloc)
		if rerr != nil {
			continue
		}
		_, _ = append(&blobs, string(data))
	}

	return parse_v8_coverage(blobs[:], V8_Parse_Options{
		project_root = project_root,
		transforms   = transforms,
	}, alloc)
}

// Path B: Parses one or more V8 `ScriptCoverage` JSON blobs (`{"result":[...]}`), locates
// `__mimir_cov_anchor__` (`startOffset = W`), subtracts `W + 34` (or `0` for raw
// `NODE_V8_COVERAGE`), converts UTF-16 code unit offsets to 1-based `(line, col)`,
// remaps via `sourcemap_vlq.odin`, and merges line/branch/function hits across workers.
@(require_results)
parse_v8_coverage :: proc(
	v8_json_blobs: []string,
	opts: V8_Parse_Options,
	alloc: mem.Allocator,
) -> (
	rep: Coverage_Report,
	err: Coverage_Error,
) {
	if !_coverage_report_init_arena(&rep, alloc) {
		return {}, .OOM
	}
	rep.provider = .Mimir_V8
	if len(opts.project_root) > 0 {
		pr, perr := arena.alloc_string(rep._arena, opts.project_root)
		if perr != nil {
			coverage_report_destroy(&rep)
			return {}, .OOM
		}
		rep.project_root = pr
	}

	if len(v8_json_blobs) == 0 {
		return rep, .None
	}

	// Per-file merged accumulators across all worker snapshots.
	file_accs, fa_err := make(map[string]^_File_Acc, 32, alloc)
	if fa_err != .None {
		coverage_report_destroy(&rep)
		return {}, .OOM
	}
	defer {
		for _, acc in file_accs {
			_file_acc_destroy(acc, alloc)
		}
		delete(file_accs)
	}

	scratch: arena.Arena
	if aerr := arena.init(&scratch, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 4 * mem.Megabyte,
		commit_size  = 256 * mem.Kilobyte,
	}); aerr != nil {
		coverage_report_destroy(&rep)
		return {}, .OOM
	}
	defer arena.destroy(&scratch)

	// Parse transforms' sourcemaps once up front into an arena.
	sm_arena: arena.Arena
	if aerr := arena.init(&sm_arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 2 * mem.Megabyte,
		commit_size  = 128 * mem.Kilobyte,
	}); aerr != nil {
		coverage_report_destroy(&rep)
		return {}, .OOM
	}
	defer arena.destroy(&sm_arena)

	parsed_transforms, pt_err := make([]_Compiled_Transform, len(opts.transforms), alloc)
	if pt_err != .None {
		coverage_report_destroy(&rep)
		return {}, .OOM
	}
	defer delete(parsed_transforms, alloc)

	for tr, i in opts.transforms {
		ct := _Compiled_Transform{
			rec = tr,
		}
		if len(tr.map_json) > 0 {
			sm, sm_ok := parse_sourcemap_json(&sm_arena, tr.map_json, alloc)
			if sm_ok {
				ct.sm = sm
				ct.has_sm = true
			}
		}
		parsed_transforms[i] = ct
	}

	valid_blobs := 0
	for blob in v8_json_blobs {
		if len(strings.trim_space(blob)) == 0 {
			continue
		}
		arena.reset(&scratch)
		parsed := json.parse_string(&scratch, blob, nil, json.Parse_Options{
			allow_lone_surrogates = true,
			max_depth             = 256,
		})
		if parsed.has_errors || parsed.doc == nil || !parsed.doc.has_root {
			coverage_report_destroy(&rep)
			return {}, .Invalid_JSON
		}
		root_obj, root_ok := json.value_object(&parsed.doc.root)
		if !root_ok {
			coverage_report_destroy(&rep)
			return {}, .Invalid_Format
		}
		scripts, has_res := json.object_get_array(root_obj, "result")
		if !has_res {
			coverage_report_destroy(&rep)
			return {}, .Invalid_Format
		}
		valid_blobs += 1

		for &script_val in scripts {
			script_obj, sok := json.value_object(&script_val)
			if !sok {
				continue
			}
			_process_v8_script(
				script_obj,
				parsed_transforms,
				opts.project_root,
				rep._arena,
				&file_accs,
				alloc,
			)
		}
	}

	if valid_blobs == 0 {
		return rep, .None
	}

	// Materialize sorted `File_Coverage` slice into `rep._arena`.
	files_dyn, fd_err := make([dynamic]File_Coverage, 0, len(file_accs), alloc)
	if fd_err != .None {
		coverage_report_destroy(&rep)
		return {}, .OOM
	}
	defer delete(files_dyn)

	for rel_path, acc in file_accs {
		fc := _finalize_file_acc(rep._arena, rel_path, acc, alloc)
		_, _ = append(&files_dyn, fc)
	}

	if len(files_dyn) > 0 {
		sort_coverage_files(files_dyn[:])
		cloned, cerr := arena.alloc_slice_clone(rep._arena, files_dyn[:])
		if cerr != nil {
			coverage_report_destroy(&rep)
			return {}, .OOM
		}
		rep.files = cloned
	}
	rep.totals = compute_coverage_totals(rep.files)
	return rep, .None
}

// =============================================================================
// Internal V8 Script Processing & Interval Sweep
// =============================================================================

@(private = "file")
_Compiled_Transform :: struct {
	rec:    V8_Transform_Record,
	sm:     Source_Map,
	has_sm: bool,
}

@(private = "file")
_Fn_Key :: struct {
	line: u32,
	name: string,
}

@(private = "file")
_Fn_Acc :: struct {
	name:     string,
	line:     u32,
	end_line: u32,
	hits:     u64,
}

@(private = "file")
_Branch_Key :: struct {
	start_u16: u32,
	end_u16:   u32,
}

@(private = "file")
_File_Acc :: struct {
	line_hits:   map[u32]u64,
	fn_accs:     map[_Fn_Key]_Fn_Acc,
	branch_hits: map[_Branch_Key]u64,
}

@(private = "file")
_file_acc_destroy :: proc(acc: ^_File_Acc, alloc: mem.Allocator) {
	if acc == nil {
		return
	}
	delete(acc.line_hits)
	delete(acc.fn_accs)
	delete(acc.branch_hits)
	free(acc, alloc)
}

@(private = "file", require_results)
_get_or_create_file_acc :: proc(
	accs: ^map[string]^_File_Acc,
	rel_path: string,
	alloc: mem.Allocator,
) -> ^_File_Acc {
	if existing, ok := accs^[rel_path]; ok {
		return existing
	}
	acc, err := new(_File_Acc, alloc)
	if err != .None {
		return nil
	}
	acc.line_hits = make(map[u32]u64, 32, alloc)
	acc.fn_accs = make(map[_Fn_Key]_Fn_Acc, 8, alloc)
	acc.branch_hits = make(map[_Branch_Key]u64, 16, alloc)
	accs^[rel_path] = acc
	return acc
}

@(private = "file")
_Adj_Range :: struct {
	start: u32,
	end:   u32,
	count: u64,
	order: u32,
}

@(private = "file", require_results)
_should_skip_v8_url :: proc(url: string) -> bool {
	if len(url) == 0 {
		return true
	}
	if strings.has_prefix(url, "node:") ||
	   strings.has_prefix(url, "v8:") ||
	   strings.has_prefix(url, "internal/") ||
	   strings.contains(url, "/node_modules/") ||
	   strings.contains(url, "\\node_modules\\") ||
	   strings.contains(url, "vitest.cov.mjs") ||
	   strings.contains(url, "setup-cov.mjs") {
		return true
	}
	return false
}

@(private = "file", require_results)
_match_transform :: proc(
	url: string,
	transforms: []_Compiled_Transform,
) -> (^_Compiled_Transform, bool) {
	if len(transforms) == 0 {
		return nil, false
	}
	clean_url := _strip_url_scheme_and_query(url)

	// 1. Exact URL match.
	for &tr in transforms {
		if tr.rec.url == url {
			return &tr, true
		}
	}
	// 2. Normalized path match (`url` or `file`).
	for &tr in transforms {
		if _strip_url_scheme_and_query(tr.rec.url) == clean_url ||
		   _strip_url_scheme_and_query(tr.rec.file) == clean_url {
			return &tr, true
		}
	}
	// 3. Suffix match when Vite emitted root-relative `/src/...` URL.
	for &tr in transforms {
		cf := _strip_url_scheme_and_query(tr.rec.file)
		if len(clean_url) > 1 && strings.has_suffix(cf, clean_url) {
			return &tr, true
		}
	}
	return nil, false
}

@(private = "file", require_results)
_strip_url_scheme_and_query :: proc(raw: string) -> string {
	s := raw
	if strings.has_prefix(s, "file://") {
		s = s[len("file://"):]
	}
	if q := strings.index_byte(s, '?'); q >= 0 {
		s = s[:q]
	}
	return s
}

@(private = "file")
_process_v8_script :: proc(
	script_obj: ^json.Object,
	transforms: []_Compiled_Transform,
	project_root: string,
	out_arena: ^arena.Arena,
	file_accs: ^map[string]^_File_Acc,
	alloc: mem.Allocator,
) {
	url, has_url := json.object_get_string(script_obj, "url")
	if !has_url || _should_skip_v8_url(url) {
		return
	}
	fns, has_fns := json.object_get_array(script_obj, "functions")
	if !has_fns || len(fns) == 0 {
		return
	}

	tr, has_tr := _match_transform(url, transforms)
	raw_file := tr.rec.file if (has_tr && len(tr.rec.file) > 0) else url
	if _should_skip_v8_url(raw_file) {
		return
	}

	// Find `__mimir_cov_anchor__` (`startOffset = W`).
	// If found -> `base_strip = W + 34`. If absent (raw NODE_V8_COVERAGE) -> `base_strip = 0`.
	base_strip: u32 = 0
	found_anchor := false
	for &fn_val in fns {
		fn_obj, fok := json.value_object(&fn_val)
		if !fok {
			continue
		}
		fn_name, _ := json.object_get_string(fn_obj, "functionName")
		if fn_name != MIMIR_COV_ANCHOR_NAME {
			continue
		}
		ranges, rok := json.object_get_array(fn_obj, "ranges")
		if rok && len(ranges) > 0 {
			if r0, r0_ok := json.value_object(&ranges[0]); r0_ok {
				if so, so_ok := json.object_get_int(r0, "startOffset"); so_ok && so >= 0 {
					base_strip = u32(so) + MIMIR_COV_ANCHOR_LEN
					found_anchor = true
					break
				}
			}
		}
	}

	// Obtain transformed source text for UTF-16 offset -> (line, col) conversion.
	code := ""
	owned_code: []u8 = nil
	defer if owned_code != nil {
		delete(owned_code, alloc)
	}
	if has_tr && len(tr.rec.code) > 0 {
		code = tr.rec.code
	} else {
		disk_path := _strip_url_scheme_and_query(raw_file)
		if os.is_file(disk_path) {
			if data, rerr := os.read_entire_file(disk_path, alloc); rerr == nil {
				owned_code = data
				code = string(data)
			}
		}
	}
	if len(code) == 0 {
		return
	}

	// If `code` itself still includes the leading anchor prefix, strip it so offset 0
	// of `code` matches `base_strip = W + 34` exactly.
	anchor_line_shift: u32 = 0
	if has_tr && tr.rec.anchor_shifted {
		anchor_line_shift = 1
	}
	if found_anchor && strings.has_prefix(code, MIMIR_COV_ANCHOR_PREFIX) {
		code = code[MIMIR_COV_ANCHOR_LEN:]
	}

	tbl, tbl_ok := build_utf16_line_table(code, alloc)
	if !tbl_ok {
		return
	}
	defer utf16_line_table_destroy(&tbl)

	default_rel := relativize_coverage_path(out_arena, raw_file, project_root)
	if len(default_rel) == 0 {
		return
	}

	// Collect all adjusted ranges across all non-anchor functions in this script.
	adj_ranges, ar_err := make([dynamic]_Adj_Range, 0, len(fns) * 2, alloc)
	if ar_err != .None {
		return
	}
	defer delete(adj_ranges)

	pts, pts_err := make([dynamic]u32, 0, len(fns) * 4, alloc)
	if pts_err != .None {
		return
	}
	defer delete(pts)

	order_counter: u32 = 0
	for &fn_val in fns {
		fn_obj, fok := json.value_object(&fn_val)
		if !fok {
			continue
		}
		fn_name, _ := json.object_get_string(fn_obj, "functionName")
		if fn_name == MIMIR_COV_ANCHOR_NAME {
			continue
		}
		is_block, _ := json.object_get_bool(fn_obj, "isBlockCoverage")
		ranges, rok := json.object_get_array(fn_obj, "ranges")
		if !rok || len(ranges) == 0 {
			continue
		}

		for &rv, ridx in ranges {
			robj, robj_ok := json.value_object(&rv)
			if !robj_ok {
				continue
			}
			raw_s, s_ok := json.object_get_int(robj, "startOffset")
			raw_e, e_ok := json.object_get_int(robj, "endOffset")
			if !s_ok || !e_ok || raw_e <= raw_s {
				continue
			}
			cnt := _json_obj_u64(robj, "count")

			// Adjust by `base_strip` (`W + 34` or `0`), clamping out wrapper/anchor bytes.
			if raw_e <= i64(base_strip) {
				continue
			}
			adj_s := u32(max(raw_s - i64(base_strip), 0))
			adj_e := min(u32(raw_e - i64(base_strip)), tbl.total_u16_len)
			if adj_e <= adj_s {
				continue
			}

			order_counter += 1
			_, _ = append(&adj_ranges, _Adj_Range{
				start = adj_s,
				end   = adj_e,
				count = cnt,
				order = order_counter,
			})
			_, _ = append(&pts, adj_s)
			_, _ = append(&pts, adj_e)

			// Function coverage: top range (`ridx == 0`) of named non-anchor functions.
			if ridx == 0 && len(fn_name) > 0 && raw_s >= i64(base_strip) {
				gen_l1, gen_c1 := utf16_offset_to_line_col(&tbl, adj_s)
				gen_l2, gen_c2 := utf16_offset_to_line_col(&tbl, adj_e - 1)
				orig_rel, orig_l1 := _remap_pos(
					out_arena,
					tr,
					has_tr,
					anchor_line_shift,
					gen_l1,
					gen_c1,
					default_rel,
					project_root,
				)
				_, orig_l2 := _remap_pos(
					out_arena,
					tr,
					has_tr,
					anchor_line_shift,
					gen_l2,
					gen_c2,
					default_rel,
					project_root,
				)
				if orig_l2 < orig_l1 {
					orig_l2 = orig_l1
				}
				if acc := _get_or_create_file_acc(file_accs, orig_rel, alloc); acc != nil {
					fn_name_a, _ := arena.alloc_string(out_arena, fn_name)
					fk := _Fn_Key{line = orig_l1, name = fn_name_a}
					if existing, ex := acc.fn_accs[fk]; ex {
						existing.hits += cnt
						if orig_l2 > existing.end_line {
							existing.end_line = orig_l2
						}
						acc.fn_accs[fk] = existing
					} else {
						acc.fn_accs[fk] = _Fn_Acc{
							name     = fn_name_a,
							line     = orig_l1,
							end_line = orig_l2,
							hits     = cnt,
						}
					}
				}
			}

			// Branch coverage: nested block ranges (`ridx > 0`) inside block-coverage functions.
			if is_block && ridx > 0 && raw_s >= i64(base_strip) {
				gen_l1, gen_c1 := utf16_offset_to_line_col(&tbl, adj_s)
				orig_rel, _ := _remap_pos(
					out_arena,
					tr,
					has_tr,
					anchor_line_shift,
					gen_l1,
					gen_c1,
					default_rel,
					project_root,
				)
				if acc := _get_or_create_file_acc(file_accs, orig_rel, alloc); acc != nil {
					bk := _Branch_Key{start_u16 = adj_s, end_u16 = adj_e}
					prev_b, _ := acc.branch_hits[bk]
					acc.branch_hits[bk] = prev_b + cnt
				}
			}
		}
	}

	if len(adj_ranges) == 0 || len(pts) < 2 {
		return
	}

	// Coordinate-compress unique boundary points.
	slice.sort(pts[:])
	unique_n := 1
	for i in 1 ..< len(pts) {
		if pts[i] != pts[unique_n - 1] {
			pts[unique_n] = pts[i]
			unique_n += 1
		}
	}
	u_pts := pts[:unique_n]

	// Compute per-snapshot line hits via innermost-range sweep.
	// Local snapshot map uses max-hit per line; then we ADD snapshot hits into `file_accs`
	// so multi-worker runs sum cleanly!
	snap_lines, sl_err := make(map[_Snap_Line_Key]u64, 64, alloc)
	if sl_err != .None {
		return
	}
	defer delete(snap_lines)

	for i in 0 ..< len(u_pts) - 1 {
		seg_s := u_pts[i]
		seg_e := u_pts[i + 1]
		if seg_e <= seg_s {
			continue
		}

		// Find innermost (narrowest span) range covering `[seg_s, seg_e)`.
		best_span := max(u32)
		best_order: u32 = 0
		best_count: u64 = 0
		found := false
		for r in adj_ranges {
			if r.start <= seg_s && r.end >= seg_e {
				span := r.end - r.start
				if !found || span < best_span || (span == best_span && r.order > best_order) {
					best_span = span
					best_order = r.order
					best_count = r.count
					found = true
				}
			}
		}
		if !found {
			continue
		}

		l1, c1 := utf16_offset_to_line_col(&tbl, seg_s)
		l2, c2 := utf16_offset_to_line_col(&tbl, seg_e - 1)
		for ln := l1; ln <= l2; ln += 1 {
			col_start := c1 if ln == l1 else u32(0)
			col_end_incl := c2 if ln == l2 else max(u32)
			first_non_ws_col, has_code := _find_first_non_ws_u16_col(code, &tbl, ln, col_start, col_end_incl)
			if !has_code {
				continue
			}
			orig_rel, orig_ln := _remap_pos(
				out_arena,
				tr,
				has_tr,
				anchor_line_shift,
				ln,
				first_non_ws_col,
				default_rel,
				project_root,
			)
			if orig_ln == 0 || len(orig_rel) == 0 {
				continue
			}
			key := _Snap_Line_Key{rel_path = orig_rel, line = orig_ln}
			if prev, ex := snap_lines[key]; !ex || best_count > prev {
				snap_lines[key] = best_count
			}
		}
	}

	// Merge snapshot line hits into global `file_accs`.
	for k, hits in snap_lines {
		if acc := _get_or_create_file_acc(file_accs, k.rel_path, alloc); acc != nil {
			prev_h, _ := acc.line_hits[k.line]
			acc.line_hits[k.line] = prev_h + hits
		}
	}
}

@(private = "file")
_Snap_Line_Key :: struct {
	rel_path: string,
	line:     u32,
}

@(private = "file", require_results)
_find_first_non_ws_u16_col :: proc(
	code: string,
	tbl: ^Utf16_Line_Table,
	line_1based: u32,
	col_start: u32,
	col_end_incl: u32,
) -> (
	col_0based: u32,
	has_non_ws: bool,
) {
	idx := int(line_1based) - 1
	if idx < 0 || idx >= len(tbl.line_byte_starts) {
		return 0, false
	}
	b_start := int(tbl.line_byte_starts[idx])
	b_end := len(code)
	if idx + 1 < len(tbl.line_byte_starts) {
		b_end = int(tbl.line_byte_starts[idx + 1])
	}
	if b_start >= b_end {
		return 0, false
	}

	u16_col: u32 = 0
	p := b_start
	for p < b_end {
		if u16_col > col_end_incl {
			break
		}
		b := code[p]
		if b < 0x80 {
			if u16_col >= col_start {
				if b != ' ' && b != '\t' && b != '\r' && b != '\n' {
					return u16_col, true
				}
			}
			u16_col += 1
			p += 1
			continue
		}
		r, sz := utf8.decode_rune_in_string(code[p:b_end])
		if u16_col >= col_start {
			return u16_col, true
		}
		u16_col += 2 if r > 0xffff else 1
		p += sz
	}
	return 0, false
}

@(private = "file", require_results)
_remap_pos :: proc(
	out_arena: ^arena.Arena,
	tr: ^_Compiled_Transform,
	has_tr: bool,
	anchor_line_shift: u32,
	gen_line: u32,
	gen_col: u32,
	default_rel: string,
	project_root: string,
) -> (
	rel_path: string,
	orig_line: u32,
) {
	if has_tr && tr != nil && tr.has_sm {
		mapped := sourcemap_lookup_line_best(&tr.sm, gen_line + anchor_line_shift, gen_col)
		if mapped.found {
			if len(mapped.source) > 0 {
				src_path := mapped.source
				if len(tr.sm.source_root) > 0 && !strings.has_prefix(src_path, "/") && !strings.has_prefix(src_path, "file://") {
					combined, cerr := arena.alloc_concat(out_arena, tr.sm.source_root, src_path)
					if cerr == nil {
						src_path = combined
					}
				}
				return relativize_coverage_path(out_arena, src_path, project_root), mapped.line
			}
			return default_rel, mapped.line
		}
	}
	return default_rel, gen_line
}

@(private = "file", require_results)
_finalize_file_acc :: proc(
	out_arena: ^arena.Arena,
	rel_path: string,
	acc: ^_File_Acc,
	alloc: mem.Allocator,
) -> File_Coverage {
	fc := File_Coverage{
		rel_path = rel_path,
	}

	uncov_lines, _ := make([dynamic]u32, 0, len(acc.line_hits), alloc)
	defer delete(uncov_lines)

	for ln, hits in acc.line_hits {
		fc.lines_total += 1
		if hits > 0 {
			fc.lines_hit += 1
		} else {
			_, _ = append(&uncov_lines, ln)
		}
	}
	fc.uncovered_lines = coalesce_line_ranges(uncov_lines[:], out_arena)

	for _, hits in acc.branch_hits {
		fc.branches_total += 1
		if hits > 0 {
			fc.branches_hit += 1
		}
	}

	uncov_fns, _ := make([dynamic]Uncovered_Function, 0, len(acc.fn_accs), alloc)
	defer delete(uncov_fns)

	for _, fa in acc.fn_accs {
		fc.funcs_total += 1
		if fa.hits > 0 {
			fc.funcs_hit += 1
		} else {
			_, _ = append(&uncov_fns, Uncovered_Function{
				name     = fa.name,
				line     = fa.line,
				end_line = fa.end_line,
			})
		}
	}
	if len(uncov_fns) > 0 {
		slice.sort_by(uncov_fns[:], proc(a, b: Uncovered_Function) -> bool {
			if a.line != b.line {
				return a.line < b.line
			}
			return a.name < b.name
		})
		if cloned, cerr := arena.alloc_slice_clone(out_arena, uncov_fns[:]); cerr == nil {
			fc.uncovered_funcs = cloned
		}
	}

	fc.line_pct = compute_pct(fc.lines_hit, fc.lines_total)
	fc.branch_pct = compute_pct(fc.branches_hit, fc.branches_total)
	fc.func_pct = compute_pct(fc.funcs_hit, fc.funcs_total)
	return fc
}

@(private = "file", require_results)
_json_obj_u64 :: proc "contextless" (obj: ^json.Object, key: string) -> u64 {
	if iv, ok := json.object_get_int(obj, key); ok && iv > 0 {
		return u64(iv)
	}
	if fv, ok := json.object_get_float(obj, key); ok && fv > 0 {
		return u64(fv)
	}
	return 0
}

@(private = "package", require_results)
_join_path_alloc :: proc(a, b: string, alloc: mem.Allocator) -> (string, bool) {
	if len(a) == 0 {
		out, err := strings.clone(b, alloc)
		return out, err == .None
	}
	if len(b) == 0 {
		out, err := strings.clone(a, alloc)
		return out, err == .None
	}
	a_slash := a[len(a) - 1] == '/'
	b_slash := b[0] == '/'
	b_part := b[1:] if b_slash else b
	need_sep := !a_slash
	total := len(a) + len(b_part) + (1 if need_sep else 0)
	buf, err := make([]u8, total, alloc)
	if err != .None {
		return "", false
	}
	copy(buf[:len(a)], a)
	off := len(a)
	if need_sep {
		buf[off] = '/'
		off += 1
	}
	copy(buf[off:], b_part)
	return string(buf), true
}
