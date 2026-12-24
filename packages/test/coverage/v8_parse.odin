#+vet explicit-allocators
package test_coverage

import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:unicode/utf8"
import "mimir:arena"
import "mimir:source"
import json "../../json"

// Metadata recorded per script in `<run_dir>/sourcemaps*.ndjson` (or passed directly in tests).
V8_Transform_Record :: struct {
	url:            string, // Vite module URL / id or `file://` URL
	file:           string, // Original source file path
	code:           string, // Exact post-ssrTransform JS source (from V8 Debugger.getScriptSource or disk fallback)
	map_json:       string, // Optional inline SourceMap v3 JSON string
	source_map_url: string, // Optional `sourceMapURL` from `Debugger.scriptParsed` (inline `data:` or `.map` path)
	anchor_shifted: bool,   // Optional backwards-compat flag when `map_json` has prepended `;` for `__mimir_cov_anchor__`
	wrapper_offset: u32,    // UTF-16 code units prepended on line 1 (e.g., Vitest `'use strict';async (...)=>{{`)
}

// Options controlling Path B V8 coverage parsing and remapping.
V8_Parse_Options :: struct {
	project_root:  string,
	transforms:    []V8_Transform_Record,
	include_tests: bool, // P1-9: Defaults to false (excludes *.test.*, *.spec.*, __tests__/ from coverage)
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

// Builds a `Utf16_Line_Table` directly from V8 `source-map-cache[url].lineLengths`
// (each entry is the UTF-16 length of one generated line excluding `\n`).
@(require_results)
build_utf16_line_table_from_line_lengths :: proc(
	line_lengths: []u32,
	alloc: mem.Allocator,
) -> (
	tbl: Utf16_Line_Table,
	ok: bool,
) {
	if len(line_lengths) == 0 {
		return {}, false
	}
	u16_starts, err := make([]u32, len(line_lengths), alloc)
	if err != .None {
		return {}, false
	}
	cur: u32 = 0
	for ll, i in line_lengths {
		u16_starts[i] = cur
		cur += ll + 1
	}
	return Utf16_Line_Table{
		line_u16_starts  = u16_starts,
		line_byte_starts = nil,
		total_u16_len    = cur - 1,
		total_byte_len   = 0,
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

// Converts a 0-based UTF-16 code-unit offset into a 0-based UTF-8 byte offset in `code`.
// Runs in O(log L) + O(1) for pure-ASCII lines and exact UTF-16 rune decoding for non-ASCII lines.
@(require_results)
utf16_offset_to_byte_offset :: proc "contextless" (
	code: string,
	tbl: ^Utf16_Line_Table,
	u16_off: u32,
) -> u32 {
	if tbl == nil || len(code) == 0 || len(tbl.line_u16_starts) == 0 || len(tbl.line_byte_starts) == 0 {
		return 0
	}
	off := min(u16_off, tbl.total_u16_len)
	if off >= tbl.total_u16_len {
		return tbl.total_byte_len
	}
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
	line_u16 := tbl.line_u16_starts[idx]
	line_byte := tbl.line_byte_starts[idx]
	next_u16 := tbl.line_u16_starts[idx + 1] if idx + 1 < len(tbl.line_u16_starts) else tbl.total_u16_len
	next_byte := tbl.line_byte_starts[idx + 1] if idx + 1 < len(tbl.line_byte_starts) else tbl.total_byte_len
	rem_u16 := off - line_u16
	if (next_u16 - line_u16) == (next_byte - line_byte) {
		return min(line_byte + rem_u16, next_byte)
	}

	u16_col: u32 = 0
	pos := int(line_byte)
	limit := int(next_byte)
	for pos < limit {
		if u16_col >= rem_u16 {
			return u32(pos)
		}
		b := code[pos]
		if b < 0x80 {
			u16_col += 1
			pos += 1
			continue
		}
		r, sz := utf8.decode_rune_in_string(code[pos:limit])
		if sz <= 0 {
			pos += 1
			u16_col += 1
			continue
		}
		u16_col += 2 if r > 0xffff else 1
		pos += sz
	}
	return next_byte
}

// Parses `<run_dir>/sourcemaps*.ndjson` lines into arena-allocated `V8_Transform_Record`s.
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

	_append_sourcemaps_ndjson(ndjson_text, a, &out)
	if len(out) == 0 {
		return nil, true
	}
	cloned, cerr := arena.alloc_slice_clone(a, out[:])
	if cerr != nil {
		return nil, false
	}
	return cloned, true
}

@(private = "file")
_append_sourcemaps_ndjson :: proc(
	ndjson_text: string,
	a: ^arena.Arena,
	out: ^[dynamic]V8_Transform_Record,
) {
	scratch: arena.Arena
	if aerr := arena.init(&scratch, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 2 * mem.Megabyte,
		commit_size  = 128 * mem.Kilobyte,
	}); aerr != nil {
		return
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
		sm_url_raw, _ := json.object_get_string(obj, "sourceMapURL")
		anchor_shifted, _ := json.object_get_bool(obj, "anchor_shifted")
		wrapper_offset: u32 = 0
		if wo, wo_ok := json.object_get_int(obj, "wrapper_offset"); wo_ok && wo > 0 && wo <= i64(max(u32)) {
			wrapper_offset = u32(wo)
		}

		map_raw := ""
		if map_mem, has_m := json.object_get(obj, "map"); has_m {
			if map_mem.value.kind == .Object {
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
		sm_url_s, _ := arena.alloc_string(a, sm_url_raw)

		_, _ = append(out, V8_Transform_Record{
			url            = url_s,
			file           = file_s,
			code           = code_s,
			map_json       = map_s,
			source_map_url = sm_url_s,
			anchor_shifted = anchor_shifted,
			wrapper_offset = wrapper_offset,
		})
	}
}

// Parses all `v8-*.json` files and `sourcemaps*.ndjson` files in `run_dir` into a `Coverage_Report`.
// Stream-parses `v8-*.json` files one-by-one (freeing each raw JSON blob immediately after parsing)
// and enforces `MAX_COVERAGE_FILE_BYTES` (64 MiB) + regular-file checks on every read.
// P1-9: Tolerates individual corrupt/truncated `v8-*.json` files instead of aborting the whole directory.
@(require_results)
parse_v8_coverage_dir :: proc(
	run_dir: string,
	project_root: string,
	alloc: mem.Allocator,
	include_tests: bool = false,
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

	// Sort filenames deterministically so `sourcemaps*.ndjson` and `v8-*.json` order is stable.
	slice.sort_by(entries, proc(a, b: os.File_Info) -> bool {
		return a.name < b.name
	})

	transforms_dyn, td_err := make([dynamic]V8_Transform_Record, 0, 32, alloc)
	if td_err != .None {
		return {}, .OOM
	}
	defer delete(transforms_dyn)

	// Pass 1: Load `sourcemaps*.ndjson` records one file at a time.
	for fi in entries {
		if fi.type != .Regular {
			continue
		}
		if fi.name == "sourcemaps.ndjson" ||
		   (strings.has_prefix(fi.name, "sourcemaps-") && strings.has_suffix(fi.name, ".ndjson")) {
			fp, jok := _join_path_alloc(run_dir, fi.name, alloc)
			if !jok {
				continue
			}
			if data, rerr := source.read_file_bounded(fp, MAX_COVERAGE_FILE_BYTES, alloc); rerr == .None {
				if len(data) > 0 {
					_append_sourcemaps_ndjson(string(data), &sm_arena, &transforms_dyn)
					delete(data, alloc)
				}
			}
			delete(fp, alloc)
		}
	}

	opts := V8_Parse_Options{
		project_root  = project_root,
		transforms    = transforms_dyn[:],
		include_tests = include_tests,
	}

	st: _V8_Stream_State
	if init_err := _v8_stream_init(&st, opts, alloc); init_err != .None {
		return {}, init_err
	}
	defer _v8_stream_destroy(&st)

	// Pass 2: Stream-parse each `v8-*.json` file one-by-one, freeing its raw bytes immediately.
	for fi in entries {
		if fi.type != .Regular {
			continue
		}
		if strings.has_prefix(fi.name, "v8-") && strings.has_suffix(fi.name, ".json") {
			fp, jok := _join_path_alloc(run_dir, fi.name, alloc)
			if !jok {
				continue
			}
			data, rerr := source.read_file_bounded(fp, MAX_COVERAGE_FILE_BYTES, alloc)
			delete(fp, alloc)
			if rerr != .None {
				continue
			}
			if len(data) > 0 {
				_v8_stream_feed_blob(&st, string(data))
				delete(data, alloc)
			}
		}
	}

	return _v8_stream_finish(&st)
}

@(private = "file")
_V8_Stream_State :: struct {
	rep:               Coverage_Report,
	canon_root:        string,
	has_canon_root:    bool,
	opts:              V8_Parse_Options,
	sm_arena:          arena.Arena,
	parse_scratch:     arena.Arena,
	snap_arena:        arena.Arena,
	parsed_transforms: []_Compiled_Transform,
	script_groups:     map[string]^_Script_Group,
	v8_sm_cache:       map[string]_V8_Source_Map_Cache_Entry,
	non_empty_blobs:   int,
	valid_blobs:       int,
	bad_format_blobs:  int,
	alloc:             mem.Allocator,
	has_sm_arena:      bool,
	has_parse_scratch: bool,
	has_snap_arena:    bool,
	has_groups:        bool,
	has_sm_cache:      bool,
}

@(private = "file", require_results)
_v8_stream_init :: proc(
	st: ^_V8_Stream_State,
	opts: V8_Parse_Options,
	alloc: mem.Allocator,
) -> Coverage_Error {
	st^ = _V8_Stream_State{
		opts  = opts,
		alloc = alloc,
	}
	if !_coverage_report_init_arena(&st.rep, alloc) {
		return .OOM
	}
	st.rep.provider = .Mimir_V8

	canon_root, cr_ok := _canonicalize_path_alloc(opts.project_root, alloc)
	st.canon_root = canon_root
	st.has_canon_root = cr_ok

	if len(opts.project_root) > 0 {
		pr, perr := arena.alloc_string(st.rep._arena, canon_root if (cr_ok && len(canon_root) > 0) else opts.project_root)
		if perr != nil {
			_v8_stream_destroy(st)
			return .OOM
		}
		st.rep.project_root = pr
	}

	if aerr := arena.init(&st.sm_arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 4 * mem.Megabyte,
		commit_size  = 128 * mem.Kilobyte,
	}); aerr != nil {
		_v8_stream_destroy(st)
		return .OOM
	}
	st.has_sm_arena = true

	// P2-5: Single resettable scratch arena reused across Stage 0 (sourcemap JSON),
	// Stage 1 (V8 JSON), and Stage 2 (inline/external sourcemaps + AST parsing) to
	// eliminate per-file VM arena mmap/munmap syscalls.
	if aerr := arena.init(&st.parse_scratch, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 4 * mem.Megabyte,
		commit_size  = 256 * mem.Kilobyte,
	}); aerr != nil {
		_v8_stream_destroy(st)
		return .OOM
	}
	st.has_parse_scratch = true

	parsed_transforms, pt_err := make([]_Compiled_Transform, len(opts.transforms), alloc)
	if pt_err != .None {
		_v8_stream_destroy(st)
		return .OOM
	}
	st.parsed_transforms = parsed_transforms

	for tr, i in opts.transforms {
		ct := _Compiled_Transform{rec = tr}
		if len(tr.map_json) > 0 {
			sm, sm_ok := parse_sourcemap_json(&st.sm_arena, tr.map_json, alloc, &st.parse_scratch)
			if sm_ok {
				ct.sm = sm
				ct.has_sm = true
			}
		}
		st.parsed_transforms[i] = ct
	}

	if aerr := arena.init(&st.snap_arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 4 * mem.Megabyte,
		commit_size  = 128 * mem.Kilobyte,
	}); aerr != nil {
		_v8_stream_destroy(st)
		return .OOM
	}
	st.has_snap_arena = true

	script_groups, sg_err := make(map[string]^_Script_Group, 32, alloc)
	if sg_err != .None {
		_v8_stream_destroy(st)
		return .OOM
	}
	st.script_groups = script_groups
	st.has_groups = true

	v8_sm_cache, smc_err := make(map[string]_V8_Source_Map_Cache_Entry, 32, alloc)
	if smc_err != .None {
		_v8_stream_destroy(st)
		return .OOM
	}
	st.v8_sm_cache = v8_sm_cache
	st.has_sm_cache = true

	return .None
}

@(private = "file")
_v8_stream_destroy :: proc(st: ^_V8_Stream_State) {
	if st == nil {
		return
	}
	alloc := st.alloc
	if st.has_sm_cache {
		delete(st.v8_sm_cache)
	}
	if st.has_groups {
		for _, grp in st.script_groups {
			_script_group_destroy(grp, alloc)
		}
		delete(st.script_groups)
	}
	if st.has_snap_arena {
		arena.destroy(&st.snap_arena)
	}
	if st.parsed_transforms != nil {
		delete(st.parsed_transforms, alloc)
	}
	if st.has_parse_scratch {
		arena.destroy(&st.parse_scratch)
	}
	if st.has_sm_arena {
		arena.destroy(&st.sm_arena)
	}
	if st.has_canon_root && len(st.canon_root) > 0 {
		delete(st.canon_root, alloc)
	}
	if st.rep._arena != nil {
		coverage_report_destroy(&st.rep)
	}
	st^ = {}
}

@(private = "file")
_v8_stream_feed_blob :: proc(st: ^_V8_Stream_State, blob: string) {
	if st == nil || len(strings.trim_space(blob)) == 0 {
		return
	}
	st.non_empty_blobs += 1
	arena.reset(&st.parse_scratch)

	parsed := json.parse_string(&st.parse_scratch, blob, nil, json.Parse_Options{
		allow_lone_surrogates = true,
		max_depth             = 256,
	})
	if parsed.has_errors || parsed.doc == nil || !parsed.doc.has_root {
		return
	}
	root_obj, root_ok := json.value_object(&parsed.doc.root)
	if !root_ok {
		st.bad_format_blobs += 1
		return
	}
	scripts, has_res := json.object_get_array(root_obj, "result")
	if !has_res {
		st.bad_format_blobs += 1
		return
	}
	st.valid_blobs += 1

	if sm_cache_obj, has_smc := json.object_get_object(root_obj, "source-map-cache"); has_smc && sm_cache_obj != nil {
		_collect_v8_source_map_cache(sm_cache_obj, &st.sm_arena, &st.v8_sm_cache, st.alloc)
	}

	for &script_val in scripts {
		script_obj, sok := json.value_object(&script_val)
		if !sok {
			continue
		}
		_collect_v8_script_snapshot(script_obj, &st.snap_arena, &st.script_groups, st.alloc)
	}
}

@(private = "file", require_results)
_v8_stream_finish :: proc(st: ^_V8_Stream_State) -> (rep: Coverage_Report, err: Coverage_Error) {
	if st.non_empty_blobs > 0 && st.valid_blobs == 0 {
		return {}, .Invalid_Format if st.bad_format_blobs > 0 else .Invalid_JSON
	}
	if st.valid_blobs == 0 {
		out := st.rep
		st.rep = {}
		return out, .None
	}

	alloc := st.alloc

	// Stage 2: Merge each script's snapshots via true V8 range-tree merging (P0-4) and
	// attribute to native Odin AST sites (`ast_accs`, primary path) or legacy line-based
	// accumulators (`file_accs`, graceful fallback when original source is unavailable/unparseable).
	ast_arena: arena.Arena
	if aerr := arena.init(&ast_arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 4 * mem.Megabyte,
		commit_size  = 128 * mem.Kilobyte,
	}); aerr != nil {
		return {}, .OOM
	}
	defer arena.destroy(&ast_arena)

	ast_cache, ac_err := make(map[string]_Ast_Cache_Entry, 32, alloc)
	if ac_err != .None {
		return {}, .OOM
	}
	defer delete(ast_cache)

	ast_accs, aa_err := make(map[string]^_Ast_File_Acc, 32, alloc)
	if aa_err != .None {
		return {}, .OOM
	}
	defer {
		for _, acc in ast_accs {
			_ast_file_acc_destroy(acc, alloc)
		}
		delete(ast_accs)
	}

	file_accs, fa_err := make(map[string]^_File_Acc, 32, alloc)
	if fa_err != .None {
		return {}, .OOM
	}
	defer {
		for _, acc in file_accs {
			_file_acc_destroy(acc, alloc)
		}
		delete(file_accs)
	}

	for _, grp in st.script_groups {
		_merge_and_process_script_group(
			grp,
			st.parsed_transforms,
			&st.v8_sm_cache,
			st.opts.project_root,
			st.canon_root,
			st.opts.include_tests,
			&st.sm_arena,
			&ast_arena,
			&st.parse_scratch,
			st.rep._arena,
			&ast_cache,
			&ast_accs,
			&file_accs,
			alloc,
		)
	}

	// Stage 3: Materialize sorted `File_Coverage` slice into `st.rep._arena`.
	files_dyn, fd_err := make([dynamic]File_Coverage, 0, len(ast_accs) + len(file_accs), alloc)
	if fd_err != .None {
		return {}, .OOM
	}
	defer delete(files_dyn)

	for rel_path, acc in ast_accs {
		fc := _finalize_ast_file_acc(st.rep._arena, rel_path, acc, alloc)
		_, _ = append(&files_dyn, fc)
	}
	for rel_path, acc in file_accs {
		if _, has_ast := ast_accs[rel_path]; has_ast {
			continue
		}
		fc := _finalize_file_acc(st.rep._arena, rel_path, acc, alloc)
		_, _ = append(&files_dyn, fc)
	}

	if len(files_dyn) > 0 {
		sort_coverage_files(files_dyn[:])
		cloned, cerr := arena.alloc_slice_clone(st.rep._arena, files_dyn[:])
		if cerr != nil {
			return {}, .OOM
		}
		st.rep.files = cloned
	}
	st.rep.totals = compute_coverage_totals(st.rep.files)

	out := st.rep
	st.rep = {}
	return out, .None
}

// Path B: Parses and merges one or more V8 `ScriptCoverage` JSON blobs (`{"result":[...]}`)
// using true V8 range-tree merging (`bcoe/v8-coverage` semantics, P0-4), O(R log R) stack
// sweep (P1-9), inline base64 + external `.map` sourcemaps (P1-4), and strict unmapped
// boilerplate skipping (P0-5).
@(require_results)
parse_v8_coverage :: proc(
	v8_json_blobs: []string,
	opts: V8_Parse_Options,
	alloc: mem.Allocator,
) -> (
	rep: Coverage_Report,
	err: Coverage_Error,
) {
	if len(v8_json_blobs) == 0 {
		if !_coverage_report_init_arena(&rep, alloc) {
			return {}, .OOM
		}
		rep.provider = .Mimir_V8
		canon_root, cr_ok := _canonicalize_path_alloc(opts.project_root, alloc)
		defer if cr_ok && len(canon_root) > 0 {
			delete(canon_root, alloc)
		}
		if len(opts.project_root) > 0 {
			pr, perr := arena.alloc_string(rep._arena, canon_root if (cr_ok && len(canon_root) > 0) else opts.project_root)
			if perr != nil {
				coverage_report_destroy(&rep)
				return {}, .OOM
			}
			rep.project_root = pr
		}
		return rep, .None
	}

	st: _V8_Stream_State
	if init_err := _v8_stream_init(&st, opts, alloc); init_err != .None {
		return {}, init_err
	}
	defer _v8_stream_destroy(&st)

	for blob in v8_json_blobs {
		_v8_stream_feed_blob(&st, blob)
	}
	return _v8_stream_finish(&st)
}

// =============================================================================
// Internal V8 Snapshot Grouping, Range-Tree Merge & O(R log R) Sweep
// =============================================================================

@(private = "file")
_Compiled_Transform :: struct {
	rec:    V8_Transform_Record,
	sm:     Source_Map,
	has_sm: bool,
}

@(private = "file")
_V8_Source_Map_Cache_Entry :: struct {
	sm:           Source_Map,
	has_sm:       bool,
	line_lengths: []u32,
	map_url:      string,
}

@(private = "file")
_collect_v8_source_map_cache :: proc(
	sm_cache_obj: ^json.Object,
	sm_arena: ^arena.Arena,
	cache: ^map[string]_V8_Source_Map_Cache_Entry,
	alloc: mem.Allocator,
) {
	if sm_cache_obj == nil || sm_arena == nil || cache == nil {
		return
	}
	for &member in sm_cache_obj.members {
		if _should_skip_v8_url(member.key) {
			continue
		}
		entry_obj, ok := json.value_object(&member.value)
		if !ok || entry_obj == nil {
			continue
		}
		norm_key := _strip_url_scheme_and_query(member.key)
		if len(norm_key) == 0 {
			continue
		}
		if existing, exists := cache^[norm_key]; exists && existing.has_sm && len(existing.line_lengths) > 0 {
			continue
		}

		ll_arr, has_ll := json.object_get_array(entry_obj, "lineLengths")
		if !has_ll || len(ll_arr) == 0 {
			continue
		}
		line_lens, ll_err := arena.alloc_slice(sm_arena, u32, len(ll_arr))
		if ll_err != nil {
			continue
		}
		valid_ll := true
		for &lv, li in ll_arr {
			if iv, iok := json.value_int(&lv); iok && iv >= 0 && iv <= i64(max(u32)) {
				line_lens[li] = u32(iv)
			} else if fv, fok := json.value_float(&lv); fok && fv >= 0 && fv <= f64(max(u32)) {
				line_lens[li] = u32(fv)
			} else {
				valid_ll = false
				break
			}
		}
		if !valid_ll {
			continue
		}

		entry := _V8_Source_Map_Cache_Entry{
			line_lengths = line_lens,
		}
		if data_obj, has_data := json.object_get_object(entry_obj, "data"); has_data && data_obj != nil {
			if sm, sm_ok := parse_sourcemap_object(sm_arena, data_obj, alloc); sm_ok && sm.valid && len(sm.segments) > 0 {
				entry.sm = sm
				entry.has_sm = true
			}
		}
		if url_s, has_u := json.object_get_string(entry_obj, "url"); has_u && len(url_s) > 0 {
			entry.map_url, _ = arena.alloc_string(sm_arena, url_s)
		}
		if !entry.has_sm && len(entry.map_url) == 0 {
			continue
		}

		key_a, kerr := arena.alloc_string(sm_arena, norm_key)
		if kerr != nil {
			continue
		}
		cache^[key_a] = entry
	}
}

@(private = "file")
_Raw_Range :: struct {
	start: i64,
	end:   i64,
	count: u64,
}

@(private = "file")
_Raw_Fn :: struct {
	name:     string,
	is_block: bool,
	ranges:   []_Raw_Range,
}

@(private = "file")
_Script_Snapshot :: struct {
	base_strip:   u32,
	found_anchor: bool,
	fns:          []_Raw_Fn,
}

@(private = "file")
_Script_Group :: struct {
	url:       string,
	snapshots: [dynamic]_Script_Snapshot,
}

@(private = "file")
_script_group_destroy :: proc(grp: ^_Script_Group, alloc: mem.Allocator) {
	if grp == nil {
		return
	}
	delete(grp.snapshots)
	free(grp, alloc)
}

@(private = "file")
_Class_Init_Kind :: enum u8 {
	None     = 0,
	Static   = 1,
	Instance = 2,
}

@(private = "file")
_Adj_Range :: struct {
	start:     u32,
	end:       u32,
	count:     u64,
	order:     u32,
	init_kind: _Class_Init_Kind,
}

@(private = "file")
_Fn_Span_Key :: struct {
	start: u32,
	end:   u32,
}

@(private = "file")
_Branch_Span :: struct {
	start: u32,
	end:   u32,
}

@(private = "file")
_Fn_Group :: struct {
	start:         u32,
	end:           u32,
	name:          string,
	is_block:      bool,
	explicit_user: bool, // True if raw startOffset >= base_strip (not Vite SSR wrapper)
	children:      [dynamic]_Branch_Span,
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
	tag:       u8, // 0 = explicit child range, 1 = implicit taken sibling arm
}

@(private = "file")
_Ast_Cache_Entry :: struct {
	sites:     ^Ast_Cov_Sites,
	attempted: bool,
}

@(private = "file")
_Ast_Branch_Acc :: struct {
	parent_hits: u64,
	arm_hits:    []u64,
}

@(private = "file")
_Ast_File_Acc :: struct {
	sites:       ^Ast_Cov_Sites,
	stmt_hits:   []u64,
	func_hits:   []u64,
	branch_accs: []_Ast_Branch_Acc,
}

@(private = "file")
_ast_file_acc_destroy :: proc(acc: ^_Ast_File_Acc, alloc: mem.Allocator) {
	if acc == nil {
		return
	}
	if acc.stmt_hits != nil {
		delete(acc.stmt_hits, alloc)
	}
	if acc.func_hits != nil {
		delete(acc.func_hits, alloc)
	}
	if acc.branch_accs != nil {
		for ba in acc.branch_accs {
			if ba.arm_hits != nil {
				delete(ba.arm_hits, alloc)
			}
		}
		delete(acc.branch_accs, alloc)
	}
	free(acc, alloc)
}

@(private = "file", require_results)
_get_or_create_ast_file_acc :: proc(
	accs: ^map[string]^_Ast_File_Acc,
	rel_path: string,
	sites: ^Ast_Cov_Sites,
	alloc: mem.Allocator,
) -> ^_Ast_File_Acc {
	if len(rel_path) == 0 || sites == nil || !sites.valid {
		return nil
	}
	if existing, ok := accs^[rel_path]; ok {
		return existing
	}
	acc, err := new(_Ast_File_Acc, alloc)
	if err != .None {
		return nil
	}
	acc.sites = sites
	if len(sites.stmts) > 0 {
		sh, serr := make([]u64, len(sites.stmts), alloc)
		if serr != .None {
			_ast_file_acc_destroy(acc, alloc)
			return nil
		}
		acc.stmt_hits = sh
	}
	if len(sites.funcs) > 0 {
		fh, ferr := make([]u64, len(sites.funcs), alloc)
		if ferr != .None {
			_ast_file_acc_destroy(acc, alloc)
			return nil
		}
		acc.func_hits = fh
	}
	if len(sites.branches) > 0 {
		ba, berr := make([]_Ast_Branch_Acc, len(sites.branches), alloc)
		if berr != .None {
			_ast_file_acc_destroy(acc, alloc)
			return nil
		}
		acc.branch_accs = ba
		for br, bi in sites.branches {
			if len(br.arms) > 0 {
				ah, aerr := make([]u64, len(br.arms), alloc)
				if aerr != .None {
					_ast_file_acc_destroy(acc, alloc)
					return nil
				}
				acc.branch_accs[bi].arm_hits = ah
			}
		}
	}
	accs^[rel_path] = acc
	return acc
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
	if len(rel_path) == 0 {
		return nil
	}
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

@(private = "file", require_results)
_should_skip_v8_url :: proc(url: string) -> bool {
	if len(url) == 0 {
		return true
	}
	if strings.has_prefix(url, "node:") ||
	   strings.has_prefix(url, "v8:") ||
	   strings.has_prefix(url, "internal/") ||
	   strings.has_prefix(url, "\x00") ||
	   strings.has_prefix(url, "virtual:") ||
	   strings.has_prefix(url, "node_modules/") ||
	   strings.has_prefix(url, "node_modules\\") ||
	   strings.contains(url, "/node_modules/") ||
	   strings.contains(url, "\\node_modules\\") ||
	   strings.contains(url, "vitest.cov.mjs") ||
	   strings.contains(url, "setup-cov.mjs") {
		return true
	}
	if strings.contains(url, "?raw") || strings.contains(url, "&raw") ||
	   strings.contains(url, "?url") || strings.contains(url, "&url") ||
	   strings.contains(url, "?inline") || strings.contains(url, "&inline") ||
	   strings.contains(url, "type=style") || strings.contains(url, "lang.css") ||
	   strings.contains(url, "lang.scss") || strings.contains(url, "lang.sass") ||
	   strings.contains(url, "lang.less") || strings.contains(url, "lang.styl") {
		return true
	}
	return false
}

// P1-9: Exclude test files (`*.test.*`, `*.spec.*`, `__tests__/`) by default in Path B.
@(private = "file", require_results)
_is_test_file_path :: proc(rel_path: string) -> bool {
	if len(rel_path) == 0 {
		return false
	}
	if strings.has_prefix(rel_path, "__tests__/") ||
	   strings.contains(rel_path, "/__tests__/") ||
	   strings.contains(rel_path, "\\__tests__\\") {
		return true
	}
	base := rel_path
	if sl := strings.last_index_byte(rel_path, '/'); sl >= 0 {
		base = rel_path[sl + 1:]
	}
	if strings.contains(base, ".test.") || strings.contains(base, ".spec.") {
		return true
	}
	return false
}

@(private = "file", require_results)
_strip_url_scheme_and_query :: proc(raw: string) -> string {
	s := raw
	if strings.has_prefix(s, "file://localhost/") {
		s = s[len("file://localhost"):]
	} else if strings.has_prefix(s, "file://") {
		s = s[len("file://"):]
	}
	if q := strings.index_byte(s, '?'); q >= 0 {
		s = s[:q]
	}
	if strings.has_prefix(s, "/@fs/") {
		s = s[len("/@fs"):]
	}
	return s
}

@(private = "file", require_results)
_has_path_boundary_suffix :: proc "contextless" (full: string, suffix: string) -> bool {
	if len(suffix) == 0 || len(full) < len(suffix) {
		return false
	}
	if full[len(full) - len(suffix):] != suffix {
		return false
	}
	if len(full) == len(suffix) {
		return true
	}
	if suffix[0] == '/' || suffix[0] == '\\' {
		return true
	}
	prev := full[len(full) - len(suffix) - 1]
	return prev == '/' || prev == '\\'
}

// P1-2 & P2: Scan transforms in reverse (latest transform wins) and enforce `/` path
// boundaries on suffix matching so `index.ts` never matches `my_index.ts`.
@(private = "file", require_results)
_match_transform :: proc(
	url: string,
	transforms: []_Compiled_Transform,
	project_root: string,
) -> (^_Compiled_Transform, bool) {
	if len(transforms) == 0 {
		return nil, false
	}
	clean_url := _strip_url_scheme_and_query(url)

	// 1. Exact URL match (latest wins).
	for i := len(transforms) - 1; i >= 0; i -= 1 {
		if transforms[i].rec.url == url {
			return &transforms[i], true
		}
	}
	// 2. Normalized path match (`url` or `file`, latest wins).
	for i := len(transforms) - 1; i >= 0; i -= 1 {
		if _strip_url_scheme_and_query(transforms[i].rec.url) == clean_url ||
		   _strip_url_scheme_and_query(transforms[i].rec.file) == clean_url {
			return &transforms[i], true
		}
	}
	// 3. Path-boundary-checked suffix match (e.g. Vite `/src/foo.ts` against `/repo/src/foo.ts`).
	_ = project_root
	for i := len(transforms) - 1; i >= 0; i -= 1 {
		cf := _strip_url_scheme_and_query(transforms[i].rec.file)
		if len(clean_url) > 1 && (_has_path_boundary_suffix(cf, clean_url) || _has_path_boundary_suffix(clean_url, cf)) {
			return &transforms[i], true
		}
	}
	return nil, false
}

@(private = "file")
_collect_v8_script_snapshot :: proc(
	script_obj: ^json.Object,
	snap_arena: ^arena.Arena,
	groups: ^map[string]^_Script_Group,
	alloc: mem.Allocator,
) {
	url, has_url := json.object_get_string(script_obj, "url")
	if !has_url || _should_skip_v8_url(url) {
		return
	}
	fns_arr, has_fns := json.object_get_array(script_obj, "functions")
	if !has_fns || len(fns_arr) == 0 {
		return
	}

	norm_key := _strip_url_scheme_and_query(url)
	if len(norm_key) == 0 {
		return
	}

	grp, exists := groups^[norm_key]
	if !exists {
		key_a, kerr := arena.alloc_string(snap_arena, norm_key)
		url_a, uerr := arena.alloc_string(snap_arena, url)
		if kerr != nil || uerr != nil {
			return
		}
		g, gerr := new(_Script_Group, alloc)
		if gerr != .None {
			return
		}
		g.url = url_a
		g.snapshots = make([dynamic]_Script_Snapshot, 0, 4, alloc)
		groups^[key_a] = g
		grp = g
	}

	base_strip: u32 = 0
	found_anchor := false
	fns_out, fn_err := arena.alloc_slice(snap_arena, _Raw_Fn, len(fns_arr))
	if fn_err != nil {
		return
	}

	fn_count := 0
	for &fn_val in fns_arr {
		fn_obj, fok := json.value_object(&fn_val)
		if !fok {
			continue
		}
		fn_name, _ := json.object_get_string(fn_obj, "functionName")
		is_block, _ := json.object_get_bool(fn_obj, "isBlockCoverage")
		ranges_arr, rok := json.object_get_array(fn_obj, "ranges")
		if !rok || len(ranges_arr) == 0 {
			continue
		}

		if fn_name == MIMIR_COV_ANCHOR_NAME {
			if r0, r0_ok := json.value_object(&ranges_arr[0]); r0_ok {
				if so, so_ok := json.object_get_int(r0, "startOffset"); so_ok && so >= 0 {
					base_strip = u32(so) + MIMIR_COV_ANCHOR_LEN
					found_anchor = true
				}
			}
			continue
		}

		r_slice, rerr := arena.alloc_slice(snap_arena, _Raw_Range, len(ranges_arr))
		if rerr != nil {
			continue
		}
		rc := 0
		for &rv in ranges_arr {
			robj, robj_ok := json.value_object(&rv)
			if !robj_ok {
				continue
			}
			rs, s_ok := json.object_get_int(robj, "startOffset")
			re, e_ok := json.object_get_int(robj, "endOffset")
			if !s_ok || !e_ok || re <= rs {
				continue
			}
			r_slice[rc] = _Raw_Range{
				start = rs,
				end   = re,
				count = _json_obj_u64(robj, "count"),
			}
			rc += 1
		}
		if rc == 0 {
			continue
		}
		name_a, _ := arena.alloc_string(snap_arena, fn_name)
		fns_out[fn_count] = _Raw_Fn{
			name     = name_a,
			is_block = is_block,
			ranges   = r_slice[:rc],
		}
		fn_count += 1
	}

	if fn_count == 0 {
		return
	}
	_, _ = append(&grp.snapshots, _Script_Snapshot{
		base_strip   = base_strip,
		found_anchor = found_anchor,
		fns          = fns_out[:fn_count],
	})
}

@(private = "file")
_merge_and_process_script_group :: proc(
	grp: ^_Script_Group,
	transforms: []_Compiled_Transform,
	v8_sm_cache: ^map[string]_V8_Source_Map_Cache_Entry,
	project_root: string,
	canon_root: string,
	include_tests: bool,
	sm_arena: ^arena.Arena,
	ast_arena: ^arena.Arena,
	work_scratch: ^arena.Arena,
	out_arena: ^arena.Arena,
	ast_cache: ^map[string]_Ast_Cache_Entry,
	ast_accs: ^map[string]^_Ast_File_Acc,
	file_accs: ^map[string]^_File_Acc,
	alloc: mem.Allocator,
) {
	if grp == nil || len(grp.snapshots) == 0 {
		return
	}

	tr, has_tr := _match_transform(grp.url, transforms, project_root)
	raw_file := tr.rec.file if (has_tr && len(tr.rec.file) > 0) else grp.url
	if _should_skip_v8_url(raw_file) {
		return
	}

	// Check Node.js V8 `source-map-cache` (emitted by `--experimental-transform-types` /
	// `--experimental-strip-types` when running TS directly on Node without a Vitest wrapper).
	v8_cache_entry: _V8_Source_Map_Cache_Entry
	has_v8_cache := false
	if !(has_tr && tr.has_sm) && v8_sm_cache != nil && len(v8_sm_cache^) > 0 {
		norm_url := _strip_url_scheme_and_query(grp.url)
		if ce, found := v8_sm_cache^[norm_url]; found && len(ce.line_lengths) > 0 {
			v8_cache_entry = ce
			has_v8_cache = ce.has_sm
		}
	}

	// Obtain exact script text (post-ssrTransform code from Debugger.getScriptSource or disk fallback).
	// When V8 `source-map-cache` supplies generated `lineLengths` + VLQ sourcemap for a transformed
	// script, do NOT load raw `.ts` disk source as generated `code` (its offsets differ from V8!).
	code := ""
	owned_code: []u8 = nil
	defer if owned_code != nil {
		delete(owned_code, alloc)
	}
	if has_tr && len(tr.rec.code) > 0 {
		code = tr.rec.code
	} else if !has_v8_cache {
		disk_path := _strip_url_scheme_and_query(raw_file)
		if len(disk_path) > 0 {
			if data, rerr := source.read_file_bounded(disk_path, MAX_COVERAGE_FILE_BYTES, alloc); rerr == .None && len(data) > 0 {
				owned_code = data
				code = string(data)
			}
		}
	}
	if len(code) == 0 && !has_v8_cache {
		return
	}

	any_anchor := false
	for snap in grp.snapshots {
		if snap.found_anchor {
			any_anchor = true
			break
		}
	}
	anchor_line_shift: u32 = 0
	if has_tr && tr.rec.anchor_shifted {
		anchor_line_shift = 1
	}
	if any_anchor && strings.has_prefix(code, MIMIR_COV_ANCHOR_PREFIX) {
		code = code[MIMIR_COV_ANCHOR_LEN:]
	}

	// P1-4: Resolve sourcemap from transform record, V8 `source-map-cache`, inline `//# sourceMappingURL=data:...`, or external `.map` file!
	script_dir := _dir_of_path(_strip_url_scheme_and_query(raw_file))
	sm_ptr: ^Source_Map = nil
	local_sm: Source_Map
	map_dir := script_dir
	if has_tr && tr.has_sm {
		sm_ptr = &tr.sm
	} else if has_v8_cache && v8_cache_entry.has_sm {
		local_sm = v8_cache_entry.sm
		sm_ptr = &local_sm
	} else {
		sm_url := tr.rec.source_map_url if (has_tr && len(tr.rec.source_map_url) > 0) else ""
		if len(sm_url) == 0 {
			sm_url = extract_sourcemap_url_from_code(code)
		}
		if len(sm_url) > 0 {
			sm_json_str := ""
			owned_sm_json := ""
			defer if len(owned_sm_json) > 0 {
				delete(owned_sm_json, alloc)
			}
			if strings.has_prefix(sm_url, "data:") {
				if decoded, d_ok := decode_inline_sourcemap_json(sm_url, alloc); d_ok {
					owned_sm_json = decoded
					sm_json_str = decoded
				}
			} else {
				ext_map_path := resolve_sourcemap_source_path(sm_arena, "", sm_url, script_dir, alloc)
				ext_clean := _strip_url_scheme_and_query(ext_map_path)
				if len(ext_clean) > 0 {
					if mbytes, merr := source.read_file_bounded(ext_clean, MAX_SOURCEMAP_BYTES, alloc); merr == .None && len(mbytes) > 0 {
						owned_sm_json = string(mbytes)
						sm_json_str = owned_sm_json
						map_dir = _dir_of_path(ext_clean)
					}
				}
			}
			if len(sm_json_str) > 0 {
				if parsed_sm, p_ok := parse_sourcemap_json(sm_arena, sm_json_str, alloc, work_scratch); p_ok {
					local_sm = parsed_sm
					sm_ptr = &local_sm
				}
			}
		}
	}

	// Strip Vite/Vitest line-1 SSR wrapper prefix (`'use strict';async (__vite_ssr_...)=>{{`)
	// so `code` line 1 col 0 and V8 offsets align 1:1 with SourceMap line 0 col 0 (and raw JS)!
	wrapper_u16_strip: u32 = 0
	wrapper_double_brace := false
	if !any_anchor && len(code) > 0 {
		if has_tr && tr.rec.wrapper_offset > 0 {
			wrapper_u16_strip = tr.rec.wrapper_offset
		} else if sm_ptr != nil && sm_ptr.valid && len(sm_ptr.segments) > 0 {
			wrapper_u16_strip = _detect_vite_ssr_wrapper_u16_len(code)
		}
		if wrapper_u16_strip > 0 {
			if byte_off, b_ok := _utf16_prefix_to_byte_offset(code, wrapper_u16_strip); b_ok && byte_off > 0 && byte_off < len(code) {
				wrapper_double_brace = byte_off >= 2 && code[byte_off - 2] == '{' && code[byte_off - 1] == '{'
				code = code[byte_off:]
			} else {
				wrapper_u16_strip = 0
			}
		}
	}

	tbl: Utf16_Line_Table
	tbl_ok := false
	if has_v8_cache && len(code) == 0 {
		tbl, tbl_ok = build_utf16_line_table_from_line_lengths(v8_cache_entry.line_lengths, alloc)
	} else {
		tbl, tbl_ok = build_utf16_line_table(code, alloc)
	}
	if !tbl_ok {
		return
	}
	defer utf16_line_table_destroy(&tbl)

	default_rel := relativize_coverage_path(out_arena, raw_file, project_root, canon_root)
	if len(default_rel) == 0 {
		return
	}

	// Build sorted adjusted range lists per snapshot + union of boundary points + merged function/branch groups.
	n_snaps := len(grp.snapshots)
	per_snap_ranges, psr_err := make([][dynamic]_Adj_Range, n_snaps, alloc)
	if psr_err != .None {
		return
	}
	defer {
		for s in 0 ..< n_snaps {
			delete(per_snap_ranges[s])
		}
		delete(per_snap_ranges, alloc)
	}

	all_pts, pts_err := make([dynamic]u32, 0, 128, alloc)
	if pts_err != .None {
		return
	}
	defer delete(all_pts)

	fn_groups, fg_err := make(map[_Fn_Span_Key]^_Fn_Group, 16, alloc)
	if fg_err != .None {
		return
	}
	defer {
		for _, fg in fn_groups {
			delete(fg.children)
			free(fg, alloc)
		}
		delete(fn_groups)
	}

	has_static_init := false
	has_instance_init := false

	for snap, s_idx in grp.snapshots {
		sr, sr_err := make([dynamic]_Adj_Range, 0, len(snap.fns) * 2, alloc)
		if sr_err != .None {
			continue
		}
		order_counter: u32 = 0
		for fn in snap.fns {
			if len(fn.ranges) == 0 {
				continue
			}

			init_kind := _Class_Init_Kind.None
			if fn.name == "<static_initializer>" {
				init_kind = .Static
				has_static_init = true
			} else if fn.name == "<instance_members_initializer>" {
				init_kind = .Instance
				has_instance_init = true
			}

			fn_adj_s: u32 = 0
			fn_adj_e: u32 = 0
			fn_valid := false
			fn_explicit_user := false
			eff_strip := snap.base_strip if snap.found_anchor else (snap.base_strip + wrapper_u16_strip)

			for r, ridx in fn.ranges {
				if r.end <= i64(eff_strip) {
					continue
				}
				adj_s := u32(max(r.start - i64(eff_strip), 0))
				adj_e := min(u32(r.end - i64(eff_strip)), tbl.total_u16_len)
				if adj_e <= adj_s {
					continue
				}

				order_counter += 1
				_, _ = append(&sr, _Adj_Range{
					start     = adj_s,
					end       = adj_e,
					count     = r.count,
					order     = order_counter,
					init_kind = init_kind,
				})
				_, _ = append(&all_pts, adj_s)
				_, _ = append(&all_pts, adj_e)

				if ridx == 0 {
					fn_adj_s = adj_s
					fn_adj_e = adj_e
					fn_valid = true
					fn_explicit_user = r.start >= i64(eff_strip)
					if len(fn.name) > 0 || fn.is_block {
						fk := _Fn_Span_Key{start = fn_adj_s, end = fn_adj_e}
						fg, ex := fn_groups[fk]
						if !ex {
							nf, nferr := new(_Fn_Group, alloc)
							if nferr == .None {
								nf.start = fn_adj_s
								nf.end = fn_adj_e
								nf.name = fn.name
								nf.is_block = fn.is_block
								nf.explicit_user = fn_explicit_user
								nf.children = make([dynamic]_Branch_Span, 0, 4, alloc)
								fn_groups[fk] = nf
								fg = nf
							}
						} else {
							if len(fg.name) == 0 && len(fn.name) > 0 {
								fg.name = fn.name
							}
							if fn.is_block {
								fg.is_block = true
							}
							if fn_explicit_user {
								fg.explicit_user = true
							}
						}
					}
				} else if fn_valid && fn.is_block && r.start >= i64(eff_strip) {
					fk := _Fn_Span_Key{start = fn_adj_s, end = fn_adj_e}
					if fg, ex := fn_groups[fk]; ex {
						_append_unique_branch(&fg.children, _Branch_Span{start = adj_s, end = adj_e})
					}
				}
			}
		}

		// Sort snapshot ranges in V8 nesting tree order: `start ASC, end DESC, order ASC`.
		if len(sr) > 1 {
			slice.sort_by(sr[:], proc(a, b: _Adj_Range) -> bool {
				if a.start != b.start {
					return a.start < b.start
				}
				if a.end != b.end {
					return a.end > b.end
				}
				return a.order < b.order
			})
		}
		per_snap_ranges[s_idx] = sr
	}

	if len(all_pts) < 2 {
		return
	}

	// Coordinate-compress unique boundary points.
	slice.sort(all_pts[:])
	unique_n := 1
	for i in 1 ..< len(all_pts) {
		if all_pts[i] != all_pts[unique_n - 1] {
			all_pts[unique_n] = all_pts[i]
			unique_n += 1
		}
	}
	u_pts := all_pts[:unique_n]
	n_segs := len(u_pts) - 1

	merged_seg_counts, mc_err := make([]u64, n_segs, alloc)
	if mc_err != .None {
		return
	}
	defer delete(merged_seg_counts, alloc)

	merged_seg_seen, ms_err := make([]bool, n_segs, alloc)
	if ms_err != .None {
		return
	}
	defer delete(merged_seg_seen, alloc)

	// P1-9 & P1-1: O(R log R) stack-based sweep line per snapshot!
	// Automatically inherits tightest enclosing parent count when V8 omitted a child range
	// whose count equaled its parent (P0-4 true V8 range-tree merge!).
	// When a script contains BOTH `<static_initializer>` and `<instance_members_initializer>`
	// (which share the exact same class-body span `{ ... }` in V8!), sweep them separately so
	// an uninstantiated class (`<instance_members_initializer>` cnt=0) never clobbers executed
	// `static {}` / `static field = ...` (`<static_initializer>` cnt=1)!
	active_stack, as_err := make([dynamic]_Adj_Range, 0, 32, alloc)
	if as_err != .None {
		return
	}
	defer delete(active_stack)

	has_class_init_collision := has_static_init && has_instance_init
	static_seg_counts: []u64 = nil
	static_seg_seen: []bool = nil
	defer {
		if static_seg_counts != nil {
			delete(static_seg_counts, alloc)
		}
		if static_seg_seen != nil {
			delete(static_seg_seen, alloc)
		}
	}

	if has_class_init_collision {
		// Primary sweep (`merged_seg_counts`) skips `.Static` so `.Instance` (cnt=0 when
		// uninstantiated) + all narrower class methods (including V8-elided 0-hit methods!)
		// stay exact, while `static_seg_counts` skips `.Instance` so `<static_initializer>`
		// (`static {}` / `static field = ...`) is never clobbered by uninstantiated classes!
		_sweep_v8_snapshots(per_snap_ranges, u_pts, .Static, merged_seg_counts, merged_seg_seen, &active_stack)
		sc, sc_err := make([]u64, n_segs, alloc)
		ss, ss_err := make([]bool, n_segs, alloc)
		if sc_err == .None && ss_err == .None {
			static_seg_counts = sc
			static_seg_seen = ss
			_sweep_v8_snapshots(per_snap_ranges, u_pts, .Instance, static_seg_counts, static_seg_seen, &active_stack)
		} else {
			if sc != nil {
				delete(sc, alloc)
			}
			if ss != nil {
				delete(ss, alloc)
			}
			has_class_init_collision = false
		}
	} else {
		_sweep_v8_snapshots(per_snap_ranges, u_pts, .None, merged_seg_counts, merged_seg_seen, &active_stack)
	}

	// Primary AST-aware attribution path (O((Sites + Ranges) log Ranges)):
	// - Untransformed JS (no sourcemap): zero-overhead direct UTF-16 -> UTF-8 byte attribution
	//   parsed directly from `code` (`prefer_inline = true`, P1-5) so V8 offsets and AST spans
	//   always index the exact same string.
	// - Sourcemapped TS/TSX/JSX/Svelte/Astro: segment-projected Orig_Cov_Range -> AST sites.
	// Falls back seamlessly per-file to legacy line-based V8 attribution when source is missing/unparseable.
	has_sm := sm_ptr != nil && sm_ptr.valid && len(sm_ptr.segments) > 0
	if !has_sm {
		if !include_tests && _is_test_file_path(default_rel) {
			return
		}
		disk_orig := _strip_url_scheme_and_query(raw_file)
		inline_ast_src := code
		if wrapper_u16_strip > 0 {
			inline_ast_src = _strip_trailing_vite_wrapper_suffix(inline_ast_src, wrapper_double_brace)
		}
		sites := _get_or_parse_ast_sites(
			ast_arena,
			work_scratch,
			ast_cache,
			default_rel,
			disk_orig,
			project_root,
			canon_root,
			inline_ast_src,
			alloc,
			prefer_inline = true,
		)
		if sites != nil && sites.valid {
			raw_ranges, rr_ok := _build_direct_orig_ranges(code, &tbl, u_pts, merged_seg_counts, merged_seg_seen, alloc)
			if rr_ok {
				defer delete(raw_ranges, alloc)
				static_ranges: []Orig_Cov_Range = nil
				if has_class_init_collision {
					if sr, sr_ok := _build_direct_orig_ranges(code, &tbl, u_pts, static_seg_counts, static_seg_seen, alloc); sr_ok {
						static_ranges = sr
					}
				}
				defer if static_ranges != nil {
					delete(static_ranges, alloc)
				}
				if acc := _get_or_create_ast_file_acc(ast_accs, default_rel, sites, alloc); acc != nil {
					_attribute_ranges_to_ast_acc(acc, raw_ranges, static_ranges)
				}
				return
			}
		}
	} else {
		all_ast_handled := _project_sourcemap_and_attribute_ast(
			sm_ptr,
			anchor_line_shift,
			code,
			&tbl,
			u_pts,
			merged_seg_counts,
			merged_seg_seen,
			static_seg_counts,
			static_seg_seen,
			has_class_init_collision,
			default_rel,
			map_dir,
			project_root,
			canon_root,
			include_tests,
			sm_arena,
			ast_arena,
			work_scratch,
			out_arena,
			ast_cache,
			ast_accs,
			alloc,
		)
		if all_ast_handled {
			return
		}
	}

	// Graceful fallback: line-based V8 range attribution for files unavailable or unparseable on disk.
	for seg_i in 0 ..< n_segs {
		if !merged_seg_seen[seg_i] {
			continue
		}
		seg_s := u_pts[seg_i]
		seg_e := u_pts[seg_i + 1]
		if seg_e <= seg_s {
			continue
		}
		seg_hits := merged_seg_counts[seg_i]

		l1, c1 := utf16_offset_to_line_col(&tbl, seg_s)
		l2, c2 := utf16_offset_to_line_col(&tbl, seg_e - 1)
		for ln := l1; ln <= l2; ln += 1 {
			if has_sm && len(code) > 0 && len(tbl.line_byte_starts) > 0 {
				lb_s := tbl.line_byte_starts[ln - 1]
				lb_e := tbl.line_byte_starts[ln] if int(ln) < len(tbl.line_byte_starts) else tbl.total_byte_len
				if _is_vite_ssr_synthetic_line(code[lb_s:lb_e]) {
					continue
				}
			}
			col_start := c1 if ln == l1 else u32(0)
			col_end_incl := c2 if ln == l2 else max(u32)
			first_col, has_exec := _find_executable_u16_col(code, &tbl, ln, col_start, col_end_incl)
			if !has_exec {
				continue
			}
			orig_rel, orig_ln := _remap_pos(
				out_arena,
				sm_ptr,
				anchor_line_shift,
				ln,
				first_col,
				default_rel,
				map_dir,
				project_root,
				canon_root,
				alloc,
			)
			if orig_ln == 0 || len(orig_rel) == 0 {
				continue
			}
			if !include_tests && _is_test_file_path(orig_rel) {
				continue
			}
			if _, has_ast := ast_accs^[orig_rel]; has_ast {
				continue
			}
			if acc := _get_or_create_file_acc(file_accs, orig_rel, alloc); acc != nil {
				if prev, ex := acc.line_hits[orig_ln]; !ex || seg_hits > prev {
					acc.line_hits[orig_ln] = seg_hits
				}
			}
		}
	}

	// Emit merged function & branch coverage via true V8 range-tree inheritance (P0-4).
	for _, fg in fn_groups {
		merged_parent_count := _sum_enclosing_count_across_snapshots(per_snap_ranges, fg.start, fg.end)

		// Function coverage (named user functions only).
		if len(fg.name) > 0 && fg.explicit_user {
			gen_l1, gen_c1 := utf16_offset_to_line_col(&tbl, fg.start)
			gen_l2, gen_c2 := utf16_offset_to_line_col(&tbl, fg.end - 1)
			orig_rel, orig_l1 := _remap_pos(
				out_arena,
				sm_ptr,
				anchor_line_shift,
				gen_l1,
				gen_c1,
				default_rel,
				map_dir,
				project_root,
				canon_root,
				alloc,
			)
			if orig_l1 > 0 && len(orig_rel) > 0 && (include_tests || !_is_test_file_path(orig_rel)) {
				if _, has_ast := ast_accs^[orig_rel]; has_ast {
					continue
				}
				_, orig_l2 := _remap_pos(
					out_arena,
					sm_ptr,
					anchor_line_shift,
					gen_l2,
					gen_c2,
					default_rel,
					map_dir,
					project_root,
					canon_root,
					alloc,
				)
				if orig_l2 < orig_l1 {
					orig_l2 = orig_l1
				}
				if acc := _get_or_create_file_acc(file_accs, orig_rel, alloc); acc != nil {
					// P2: Look up by raw `fg.name` BEFORE cloning into `out_arena`.
					probe_fk := _Fn_Key{line = orig_l1, name = fg.name}
					if existing, ex := acc.fn_accs[probe_fk]; ex {
						existing.hits += merged_parent_count
						if orig_l2 > existing.end_line {
							existing.end_line = orig_l2
						}
						acc.fn_accs[probe_fk] = existing
					} else {
						fn_name_a, _ := arena.alloc_string(out_arena, fg.name)
						ins_fk := _Fn_Key{line = orig_l1, name = fn_name_a}
						acc.fn_accs[ins_fk] = _Fn_Acc{
							name     = fn_name_a,
							line     = orig_l1,
							end_line = orig_l2,
							hits     = merged_parent_count,
						}
					}
				}
			}
		}

		// Branch coverage (P0-4 true V8 range-tree merge across all snapshots!).
		if fg.is_block && len(fg.children) > 0 {
			for child in fg.children {
				merged_child_count := _sum_enclosing_count_across_snapshots(per_snap_ranges, child.start, child.end)
				gen_l1, gen_c1 := utf16_offset_to_line_col(&tbl, child.start)
				orig_rel, orig_l1 := _remap_pos(
					out_arena,
					sm_ptr,
					anchor_line_shift,
					gen_l1,
					gen_c1,
					default_rel,
					map_dir,
					project_root,
					canon_root,
					alloc,
				)
				if orig_l1 == 0 || len(orig_rel) == 0 {
					continue
				}
				if !include_tests && _is_test_file_path(orig_rel) {
					continue
				}
				if _, has_ast := ast_accs^[orig_rel]; has_ast {
					continue
				}
				if acc := _get_or_create_file_acc(file_accs, orig_rel, alloc); acc != nil {
					bk := _Branch_Key{start_u16 = child.start, end_u16 = child.end, tag = 0}
					prev_b, _ := acc.branch_hits[bk]
					acc.branch_hits[bk] = prev_b + merged_child_count

					// When V8 emitted only 1 explicit child range inside a hit parent because
					// the taken sibling branch had `count === parent.count`, credit the implicit
					// taken sibling arm (`1/2 = 50%` on a single-branch hit!).
					if len(fg.children) == 1 && merged_parent_count > 0 && merged_child_count < merged_parent_count {
						sib_bk := _Branch_Key{start_u16 = fg.start, end_u16 = fg.end, tag = 1}
						prev_sib, _ := acc.branch_hits[sib_bk]
						acc.branch_hits[sib_bk] = prev_sib + (merged_parent_count - merged_child_count)
					}
				}
			}
		}
	}
}

@(private = "file")
_append_unique_branch :: proc(list: ^[dynamic]_Branch_Span, cand: _Branch_Span) {
	for existing in list^ {
		if existing.start == cand.start && existing.end == cand.end {
			return
		}
	}
	_, _ = append(list, cand)
}

// Finds the tightest range enclosing `[q_start, q_end)` in a snapshot's sorted range slice
// (`start ASC, end DESC, order ASC`) using binary search for the rightmost `r.start <= q_start`,
// then scanning backward for the narrowest enclosing span!
@(private = "file", require_results)
_enclosing_count_in_snapshot :: proc "contextless" (ranges: []_Adj_Range, q_start, q_end: u32) -> (count: u64, found: bool) {
	if len(ranges) == 0 {
		return 0, false
	}
	// Binary search for first index with `r.start > q_start`.
	lo := 0
	hi := len(ranges)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		if ranges[mid].start <= q_start {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	best_span := max(u32)
	best_order: u32 = 0
	best_count: u64 = 0
	for i := lo - 1; i >= 0; i -= 1 {
		r := ranges[i]
		if r.end >= q_end {
			span := r.end - r.start
			if !found || span < best_span || (span == best_span && r.order > best_order) {
				best_span = span
				best_order = r.order
				best_count = r.count
				found = true
			}
			// Exact match cannot be beaten by any earlier wider range.
			if r.start == q_start && r.end == q_end {
				break
			}
		}
	}
	return best_count, found
}

@(private = "file", require_results)
_sum_enclosing_count_across_snapshots :: proc "contextless" (
	per_snap: [][dynamic]_Adj_Range,
	q_start, q_end: u32,
) -> u64 {
	total: u64 = 0
	for sr in per_snap {
		if c, ok := _enclosing_count_in_snapshot(sr[:], q_start, q_end); ok {
			total += c
		}
	}
	return total
}

// P1-9: Returns true iff a line's trimmed content is non-executable boilerplate
// (blank, comment-only `//` / `/* ... */` / `* ...`, or bare closing braces `}`, `};`, `});`, `},`, `]`, `);`).
@(private = "file", require_results)
_is_non_executable_line :: proc(line: string) -> bool {
	t := strings.trim_space(line)
	if len(t) == 0 {
		return true
	}
	if strings.has_prefix(t, "//") || strings.has_prefix(t, "/*") ||
	   strings.has_prefix(t, "*/") || strings.has_prefix(t, "* ") || t == "*" {
		return true
	}
	// Bare closing delimiter / semicolon boilerplate lines (`}`, `};`, `});`, `},`, `]`, `];`, `);`, `;`).
	for i in 0 ..< len(t) {
		switch t[i] {
		case '}', ')', ']', ';', ',', ' ', '\t':
			continue
		case:
			return false
		}
	}
	return true
}

@(private = "file", require_results)
_find_executable_u16_col :: proc(
	code: string,
	tbl: ^Utf16_Line_Table,
	line_1based: u32,
	col_start: u32,
	col_end_incl: u32,
) -> (
	col_0based: u32,
	has_exec: bool,
) {
	if len(code) == 0 || len(tbl.line_byte_starts) == 0 {
		return col_start, true
	}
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
	full_line := code[b_start:b_end]
	if _is_non_executable_line(full_line) {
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

// P0-5: When a valid sourcemap with mapped segments is present and `sourcemap_lookup_line_best`
// returns `found == false` (unmapped synthetic boilerplate like `__vite_ssr_exports__`,
// `$.template`, `export {}`), returns `("", 0)` so synthetic lines are NEVER falsely attributed!
@(private = "file", require_results)
_remap_pos :: proc(
	out_arena: ^arena.Arena,
	sm: ^Source_Map,
	anchor_line_shift: u32,
	gen_line: u32,
	gen_col: u32,
	default_rel: string,
	map_dir: string,
	project_root: string,
	canon_root: string,
	alloc: mem.Allocator,
) -> (
	rel_path: string,
	orig_line: u32,
) {
	if sm != nil && sm.valid && len(sm.segments) > 0 {
		mapped := sourcemap_lookup_line_best(sm, gen_line + anchor_line_shift, gen_col)
		if !mapped.found {
			return "", 0
		}
		if len(mapped.source) > 0 {
			resolved := resolve_sourcemap_source_path(out_arena, sm.source_root, mapped.source, map_dir, alloc)
			return relativize_coverage_path(out_arena, resolved, project_root, canon_root), mapped.line
		}
		return default_rel, mapped.line
	}
	return default_rel, gen_line
}

@(private = "file", require_results)
_dir_of_path :: proc "contextless" (p: string) -> string {
	for i := len(p) - 1; i >= 0; i -= 1 {
		if p[i] == '/' || p[i] == '\\' {
			if i == 0 {
				return "/"
			}
			return p[:i]
		}
	}
	return ""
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

	cov_lines, _ := make([dynamic]u32, 0, len(acc.line_hits), alloc)
	defer delete(cov_lines)

	uncov_lines, _ := make([dynamic]u32, 0, len(acc.line_hits), alloc)
	defer delete(uncov_lines)

	for ln, hits in acc.line_hits {
		fc.lines_total += 1
		if hits > 0 {
			fc.lines_hit += 1
			_, _ = append(&cov_lines, ln)
		} else {
			_, _ = append(&uncov_lines, ln)
		}
	}
	fc.covered_lines = coalesce_line_ranges(cov_lines[:], out_arena)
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

	fc.stmt_pct = compute_pct(fc.stmts_hit, fc.stmts_total)
	fc.line_pct = compute_pct(fc.lines_hit, fc.lines_total)
	fc.branch_pct = compute_pct(fc.branches_hit, fc.branches_total)
	fc.func_pct = compute_pct(fc.funcs_hit, fc.funcs_total)
	return fc
}

// =============================================================================
// Native Odin AST-Aware V8 Attribution & Sourcemap Range Projection
// =============================================================================

@(private = "file")
_sweep_v8_snapshots :: proc(
	per_snap_ranges: [][dynamic]_Adj_Range,
	u_pts: []u32,
	skip_kind: _Class_Init_Kind,
	counts_out: []u64,
	seen_out: []bool,
	active_stack: ^[dynamic]_Adj_Range,
) {
	n_segs := len(u_pts) - 1
	for s_idx in 0 ..< len(per_snap_ranges) {
		sr := per_snap_ranges[s_idx][:]
		if len(sr) == 0 {
			continue
		}
		clear(active_stack)
		r_cursor := 0
		for seg_i in 0 ..< n_segs {
			seg_s := u_pts[seg_i]
			for len(active_stack^) > 0 && active_stack^[len(active_stack^) - 1].end <= seg_s {
				pop(active_stack)
			}
			for r_cursor < len(sr) && sr[r_cursor].start <= seg_s {
				r := sr[r_cursor]
				r_cursor += 1
				if skip_kind != .None && r.init_kind == skip_kind {
					continue
				}
				if r.end > seg_s {
					_, _ = append(active_stack, r)
				}
			}
			if len(active_stack^) > 0 {
				counts_out[seg_i] += active_stack^[len(active_stack^) - 1].count
				seen_out[seg_i] = true
			}
		}
	}
}

@(private = "file", require_results)
_build_direct_orig_ranges :: proc(
	code: string,
	tbl: ^Utf16_Line_Table,
	u_pts: []u32,
	seg_counts: []u64,
	seg_seen: []bool,
	alloc: mem.Allocator,
) -> (
	out: []Orig_Cov_Range,
	ok: bool,
) {
	n_segs := len(u_pts) - 1
	dyn, err := make([dynamic]Orig_Cov_Range, 0, n_segs, alloc)
	if err != .None {
		return nil, false
	}
	for seg_i in 0 ..< n_segs {
		if !seg_seen[seg_i] {
			continue
		}
		seg_s := u_pts[seg_i]
		seg_e := u_pts[seg_i + 1]
		if seg_e <= seg_s {
			continue
		}
		bs := utf16_offset_to_byte_offset(code, tbl, seg_s)
		be := utf16_offset_to_byte_offset(code, tbl, seg_e)
		if be <= bs {
			continue
		}
		cnt := seg_counts[seg_i]
		if len(dyn) > 0 && dyn[len(dyn) - 1].end == bs && dyn[len(dyn) - 1].count == cnt {
			dyn[len(dyn) - 1].end = be
		} else {
			_, _ = append(&dyn, Orig_Cov_Range{start = bs, end = be, count = cnt})
		}
	}
	return dyn[:], true
}

// P0-2: Returns the exclusive UTF-16 end offset of 1-based `line_1based` EXCLUDING trailing `\r\n` / `\n` / `\r`.
@(private = "file", require_results)
_utf16_line_content_end :: proc "contextless" (
	code: string,
	tbl: ^Utf16_Line_Table,
	line_1based: u32,
) -> u32 {
	if tbl == nil || line_1based == 0 || int(line_1based) > len(tbl.line_u16_starts) {
		return 0
	}
	idx := int(line_1based) - 1
	u16_start := tbl.line_u16_starts[idx]
	u16_end := tbl.line_u16_starts[idx + 1] if idx + 1 < len(tbl.line_u16_starts) else tbl.total_u16_len
	if len(code) == 0 || len(tbl.line_byte_starts) == 0 {
		if idx + 1 < len(tbl.line_u16_starts) && u16_end > u16_start {
			return u16_end - 1
		}
		return u16_end
	}
	byte_start := tbl.line_byte_starts[idx]
	byte_end := tbl.line_byte_starts[idx + 1] if idx + 1 < len(tbl.line_byte_starts) else tbl.total_byte_len

	if byte_end > byte_start && code[byte_end - 1] == '\n' {
		byte_end -= 1
		if u16_end > u16_start {
			u16_end -= 1
		}
		if byte_end > byte_start && code[byte_end - 1] == '\r' {
			if u16_end > u16_start {
				u16_end -= 1
			}
		}
	} else if byte_end > byte_start && code[byte_end - 1] == '\r' {
		if u16_end > u16_start {
			u16_end -= 1
		}
	}
	return u16_end
}

// P0-1: Exact 3-tier sub-segment mapper projecting V8 sub-interval `[ov_s, ov_e)` inside
// sourcemap segment `[g_start, g_end)` -> `[orig_start_b, orig_end_b)` into original UTF-8 bytes:
// 0. Exact full segment match (`ov_s == g_start && ov_e == g_end`): direct `(orig_start_b, orig_end_b)`.
// 1. Exact 1:1 UTF-16 width match (`g_len == orig_u16_len`): exact UTF-16 col -> UTF-8 byte lookup
//    via `orig_line_col_to_byte` (100% accurate on multi-byte UTF-8 umlauts & emoji surrogate pairs!).
// 2. Width mismatch (e.g. stripped TypeScript types inside a coarse line-level segment):
//    anchors via common UTF-8 prefix & suffix between generated and original slices, then exact
//    substring match in the unmatched middle, and finally proportional UTF-16 scaling (never
//    stretching a trailing `;` across a preceding `cnt=0` hole!).
@(private = "file", require_results)
_map_sub_segment_to_orig_bytes :: proc "contextless" (
	code: string,
	tbl: ^Utf16_Line_Table,
	sites: ^Ast_Cov_Sites,
	seg: Source_Map_Segment,
	g_start: u32,
	g_end: u32,
	orig_start_b: u32,
	orig_end_b: u32,
	orig_u16_end: u32,
	ov_s: u32,
	ov_e: u32,
) -> (
	os_b: u32,
	oe_b: u32,
) {
	if ov_s == g_start && ov_e == g_end {
		return orig_start_b, orig_end_b
	}

	g_len := g_end - g_start
	orig_u16_len := orig_u16_end - seg.orig_col if orig_u16_end > seg.orig_col else 0

	// Tier 1: Exact 1:1 UTF-16 width (untransformed JS/TS tokens, multi-byte UTF-8, emojis).
	if g_len == orig_u16_len && g_len > 0 {
		s_b := orig_line_col_to_byte(sites, seg.orig_line, seg.orig_col + (ov_s - g_start))
		e_b := orig_line_col_to_byte(sites, seg.orig_line, seg.orig_col + (ov_e - g_start))
		s_b = clamp(s_b, orig_start_b, orig_end_b)
		e_b = clamp(e_b, s_b, orig_end_b)
		return s_b, e_b
	}

	// Tier 2: Mismatched width (stripped TS types / transformed syntax inside a coarse segment).
	if len(code) > 0 && len(tbl.line_byte_starts) > 0 {
		gb_s := utf16_offset_to_byte_offset(code, tbl, g_start)
		gb_e := utf16_offset_to_byte_offset(code, tbl, g_end)
		ov_bs := utf16_offset_to_byte_offset(code, tbl, ov_s)
		ov_be := utf16_offset_to_byte_offset(code, tbl, ov_e)

		if gb_e > gb_s && orig_end_b > orig_start_b &&
		   int(gb_e) <= len(code) && int(orig_end_b) <= len(sites.source_text) &&
		   ov_bs >= gb_s && ov_be <= gb_e && ov_be > ov_bs {
			gen_seg := code[gb_s:gb_e]
			orig_seg := sites.source_text[orig_start_b:orig_end_b]
			gen_len := u32(len(gen_seg))
			orig_len := u32(len(orig_seg))
			min_len := min(gen_len, orig_len)

			cp: u32 = 0
			for cp < min_len && gen_seg[cp] == orig_seg[cp] {
				cp += 1
			}
			cs: u32 = 0
			for cs < min_len - cp && gen_seg[gen_len - 1 - cs] == orig_seg[orig_len - 1 - cs] {
				cs += 1
			}

			rel_s := ov_bs - gb_s
			rel_e := ov_be - gb_s
			tail_s := gen_len - rel_s
			tail_e := gen_len - rel_e

			s_anchored := false
			e_anchored := false
			cand_s: u32 = orig_start_b
			cand_e: u32 = orig_end_b

			if rel_s <= cp {
				cand_s = orig_start_b + rel_s
				s_anchored = true
			} else if tail_s <= cs {
				cand_s = orig_end_b - tail_s
				s_anchored = true
			}

			if rel_e <= cp {
				cand_e = orig_start_b + rel_e
				e_anchored = true
			} else if tail_e <= cs {
				cand_e = orig_end_b - tail_e
				e_anchored = true
			}

			if s_anchored && e_anchored && cand_e > cand_s {
				return cand_s, cand_e
			}

			// Anchor 2: Exact verbatim substring match inside the unmatched middle of `orig_seg`!
			gen_sub := code[ov_bs:ov_be]
			if len(gen_sub) >= 2 && !_is_all_ascii_ws(gen_sub) {
				mid_lo := cp
				mid_hi := orig_len - cs
				if mid_hi > mid_lo && int(mid_hi - mid_lo) >= len(gen_sub) {
					prop_off := u32((u64(rel_s) * u64(orig_len)) / u64(gen_len))
					best_pos := -1
					best_dist := max(u32)
					hay := orig_seg[mid_lo:mid_hi]
					scan := 0
					for scan + len(gen_sub) <= len(hay) {
						idx := strings.index(hay[scan:], gen_sub)
						if idx < 0 {
							break
						}
						abs_rel := mid_lo + u32(scan + idx)
						dist := abs_rel - prop_off if abs_rel >= prop_off else prop_off - abs_rel
						if dist < best_dist {
							best_dist = dist
							best_pos = int(abs_rel)
						}
						scan += idx + 1
					}
					if best_pos >= 0 {
						ms := orig_start_b + u32(best_pos)
						me := min(ms + u32(len(gen_sub)), orig_end_b)
						if me > ms {
							return ms, me
						}
					}
				}
			}

			// Partial anchor + proportional fallback: combine whichever endpoint anchored cleanly.
			if !s_anchored && g_len > 0 && orig_u16_len > 0 {
				p_col := seg.orig_col + u32((u64(ov_s - g_start) * u64(orig_u16_len)) / u64(g_len))
				cand_s = clamp(orig_line_col_to_byte(sites, seg.orig_line, p_col), orig_start_b, orig_end_b)
			}
			if !e_anchored && g_len > 0 && orig_u16_len > 0 {
				p_col := seg.orig_col + u32((u64(ov_e - g_start) * u64(orig_u16_len)) / u64(g_len))
				cand_e = clamp(orig_line_col_to_byte(sites, seg.orig_line, p_col), cand_s, orig_end_b)
			}
			if cand_e <= cand_s && cand_s < orig_end_b {
				cand_e = min(cand_s + 1, orig_end_b)
			}
			return cand_s, cand_e
		}
	}

	// Final proportional UTF-16 fallback (when byte bounds unavailable).
	if g_len > 0 && orig_u16_len > 0 {
		s_col := seg.orig_col + u32((u64(ov_s - g_start) * u64(orig_u16_len)) / u64(g_len))
		e_col := seg.orig_col + u32((u64(ov_e - g_start) * u64(orig_u16_len)) / u64(g_len))
		s_b := clamp(orig_line_col_to_byte(sites, seg.orig_line, s_col), orig_start_b, orig_end_b)
		e_b := clamp(orig_line_col_to_byte(sites, seg.orig_line, e_col), s_b, orig_end_b)
		return s_b, e_b
	}
	return orig_start_b, orig_end_b
}

@(private = "file", require_results)
_is_all_ascii_ws :: proc "contextless" (s: string) -> bool {
	for i in 0 ..< len(s) {
		b := s[i]
		if b != ' ' && b != '\t' && b != '\r' && b != '\n' {
			return false
		}
	}
	return true
}

@(private = "file", require_results)
_get_or_parse_ast_sites :: proc(
	ast_arena: ^arena.Arena,
	work_scratch: ^arena.Arena,
	cache: ^map[string]_Ast_Cache_Entry,
	rel_path: string,
	raw_orig_path: string,
	project_root: string,
	canon_root: string,
	inline_source: string,
	alloc: mem.Allocator,
	prefer_inline: bool = false,
) -> ^Ast_Cov_Sites {
	if len(rel_path) == 0 || ast_arena == nil {
		return nil
	}
	if entry, exists := cache^[rel_path]; exists {
		return entry.sites
	}

	// Mark attempted immediately so failed/missing files are never retried redundantly.
	cache^[rel_path] = _Ast_Cache_Entry{sites = nil, attempted = true}

	disk_bytes: []u8 = nil
	defer if disk_bytes != nil {
		delete(disk_bytes, alloc)
	}
	orig_text := ""

	// P1-5: When there is no sourcemap (`prefer_inline = true`), parse the exact `code` V8 executed
	// so V8 UTF-16->byte offsets and AST byte spans always index the identical string!
	if prefer_inline && len(inline_source) > 0 {
		orig_text = inline_source
	}

	// 1. For sourcemapped sources (or when inline_source is empty), read workspace source from disk.
	if len(orig_text) == 0 {
		clean_raw := _strip_url_scheme_and_query(raw_orig_path)
		if len(clean_raw) > 0 {
			if data, rerr := source.read_file_bounded(clean_raw, MAX_COVERAGE_FILE_BYTES, alloc); rerr == .None && len(data) > 0 {
				disk_bytes = data
				orig_text = string(data)
			}
		}
	}
	if len(orig_text) == 0 && len(project_root) > 0 {
		if joined, jok := _join_path_alloc(project_root, rel_path, alloc); jok {
			if data, rerr := source.read_file_bounded(joined, MAX_COVERAGE_FILE_BYTES, alloc); rerr == .None && len(data) > 0 {
				disk_bytes = data
				orig_text = string(data)
			}
			delete(joined, alloc)
		}
	}
	if len(orig_text) == 0 && len(canon_root) > 0 && canon_root != project_root {
		if joined, jok := _join_path_alloc(canon_root, rel_path, alloc); jok {
			if data, rerr := source.read_file_bounded(joined, MAX_COVERAGE_FILE_BYTES, alloc); rerr == .None && len(data) > 0 {
				disk_bytes = data
				orig_text = string(data)
			}
			delete(joined, alloc)
		}
	}

	// 2. Fallback to inline source (`sourcesContent`).
	if len(orig_text) == 0 && len(inline_source) > 0 {
		orig_text = inline_source
	}
	if len(orig_text) == 0 {
		return nil
	}

	extracted, ok := extract_ast_cov_sites(ast_arena, orig_text, rel_path, alloc, work_scratch)
	if !ok || !extracted.valid {
		return nil
	}
	sites_ptr, aerr := arena.alloc_clone(ast_arena, extracted)
	if aerr != nil {
		return nil
	}
	cache^[rel_path] = _Ast_Cache_Entry{sites = sites_ptr, attempted = true}
	return sites_ptr
}

@(private = "file")
_Sm_Source_Target :: struct {
	rel_path:      string,
	sites:         ^Ast_Cov_Sites,
	skip:          bool,
	ranges:        [dynamic]Orig_Cov_Range,
	static_ranges: [dynamic]Orig_Cov_Range,
}

@(private = "file")
_append_projected_sm_intervals :: proc(
	code: string,
	tbl: ^Utf16_Line_Table,
	sites: ^Ast_Cov_Sites,
	seg: Source_Map_Segment,
	g_start: u32,
	g_end: u32,
	orig_start_b: u32,
	orig_end_b: u32,
	orig_u16_end: u32,
	u_pts: []u32,
	seg_counts: []u64,
	seg_seen: []bool,
	lo: int,
	n_segs: int,
	out: ^[dynamic]Orig_Cov_Range,
) {
	for vi := lo; vi < n_segs && u_pts[vi] < g_end; vi += 1 {
		if !seg_seen[vi] {
			continue
		}
		ov_s := max(u_pts[vi], g_start)
		ov_e := min(u_pts[vi + 1], g_end)
		if ov_e <= ov_s {
			continue
		}
		os_b, oe_b := _map_sub_segment_to_orig_bytes(
			code, tbl, sites, seg, g_start, g_end, orig_start_b, orig_end_b, orig_u16_end, ov_s, ov_e,
		)
		if oe_b > os_b {
			_, _ = append(out, Orig_Cov_Range{
				start = os_b,
				end   = oe_b,
				count = seg_counts[vi],
			})
		}
	}
}

// Projects merged generated-JS V8 elementary intervals through `sm` into per-original-file
// `Orig_Cov_Range` slices and attributes them into `ast_accs`.
// Returns `true` iff EVERY non-skipped mapped source had valid `Ast_Cov_Sites` (so legacy
// line-based fallback can be skipped completely).
@(private = "file", require_results)
_project_sourcemap_and_attribute_ast :: proc(
	sm: ^Source_Map,
	anchor_line_shift: u32,
	code: string,
	tbl: ^Utf16_Line_Table,
	u_pts: []u32,
	merged_seg_counts: []u64,
	merged_seg_seen: []bool,
	static_seg_counts: []u64,
	static_seg_seen: []bool,
	has_class_init_collision: bool,
	default_rel: string,
	map_dir: string,
	project_root: string,
	canon_root: string,
	include_tests: bool,
	sm_arena: ^arena.Arena,
	ast_arena: ^arena.Arena,
	work_scratch: ^arena.Arena,
	out_arena: ^arena.Arena,
	ast_cache: ^map[string]_Ast_Cache_Entry,
	ast_accs: ^map[string]^_Ast_File_Acc,
	alloc: mem.Allocator,
) -> bool {
	n_sources := max(len(sm.sources), 1)
	targets, t_err := make([]_Sm_Source_Target, n_sources, alloc)
	if t_err != .None {
		return false
	}
	defer {
		for &tgt in targets {
			delete(tgt.ranges)
			delete(tgt.static_ranges)
		}
		delete(targets, alloc)
	}

	any_ast := false
	any_fallback := false

	for s_idx in 0 ..< n_sources {
		raw_src := sm.sources[s_idx] if s_idx < len(sm.sources) else ""
		orig_abs := ""
		rel := default_rel
		if len(raw_src) > 0 {
			orig_abs = resolve_sourcemap_source_path(sm_arena, sm.source_root, raw_src, map_dir, alloc)
			if !os.is_file(orig_abs) && len(project_root) > 0 {
				trimmed_src := raw_src
				for strings.has_prefix(trimmed_src, "/") || strings.has_prefix(trimmed_src, "./") {
					if strings.has_prefix(trimmed_src, "/") {
						trimmed_src = trimmed_src[1:]
					} else {
						trimmed_src = trimmed_src[2:]
					}
				}
				if len(trimmed_src) > 0 {
					root_cand := resolve_sourcemap_source_path(sm_arena, "", trimmed_src, project_root, alloc)
					if os.is_file(root_cand) {
						orig_abs = root_cand
					}
				}
				if !os.is_file(orig_abs) && len(default_rel) > 0 && _path_basename(raw_src) == _path_basename(default_rel) {
					def_cand := resolve_sourcemap_source_path(sm_arena, "", default_rel, project_root, alloc)
					if os.is_file(def_cand) {
						orig_abs = def_cand
					}
				}
			}
			rel = relativize_coverage_path(out_arena, orig_abs, project_root, canon_root)
		}
		if len(rel) == 0 || _should_skip_v8_url(rel) || (!include_tests && _is_test_file_path(rel)) {
			targets[s_idx].skip = true
			continue
		}
		sc_inline := sm.sources_content[s_idx] if s_idx < len(sm.sources_content) else ""
		sites := _get_or_parse_ast_sites(
			ast_arena,
			work_scratch,
			ast_cache,
			rel,
			orig_abs,
			project_root,
			canon_root,
			sc_inline,
			alloc,
			prefer_inline = false,
		)
		targets[s_idx].rel_path = rel
		targets[s_idx].sites = sites
		if sites != nil && sites.valid {
			any_ast = true
			targets[s_idx].ranges = make([dynamic]Orig_Cov_Range, 0, 64, alloc)
			if has_class_init_collision {
				targets[s_idx].static_ranges = make([dynamic]Orig_Cov_Range, 0, 64, alloc)
			}
		} else {
			any_fallback = true
		}
	}

	if !any_ast {
		return false
	}

	n_segs := len(u_pts) - 1
	gen_line_count := u32(len(tbl.line_u16_starts))

	for gen_line := u32(1); gen_line <= gen_line_count; gen_line += 1 {
		if len(code) > 0 && len(tbl.line_byte_starts) > 0 {
			lb_s := tbl.line_byte_starts[gen_line - 1]
			lb_e := tbl.line_byte_starts[gen_line] if int(gen_line) < len(tbl.line_byte_starts) else tbl.total_byte_len
			if _is_vite_ssr_synthetic_line(code[lb_s:lb_e]) {
				continue
			}
		}
		sm_line_idx := int(gen_line + anchor_line_shift) - 1
		if sm_line_idx < 0 || sm_line_idx >= len(sm.lines) {
			continue
		}
		sm_l := sm.lines[sm_line_idx]
		if sm_l.count == 0 {
			continue
		}
		line_u16_start := tbl.line_u16_starts[gen_line - 1]
		// P0-2: Strip trailing `\r\n` / `\n` / `\r` so next line's `cnt=0` hole never bleeds backward!
		line_u16_end := _utf16_line_content_end(code, tbl, gen_line)
		segs := sm.segments[sm_l.start : sm_l.start + sm_l.count]

		for k in 0 ..< len(segs) {
			seg := segs[k]
			if seg.source_idx < 0 || int(seg.source_idx) >= len(targets) {
				continue
			}
			tgt := &targets[seg.source_idx]
			if tgt.skip || tgt.sites == nil || !tgt.sites.valid {
				continue
			}

			g_start := min(line_u16_start + seg.gen_col, line_u16_end)
			g_end := min(line_u16_start + segs[k + 1].gen_col, line_u16_end) if k + 1 < len(segs) else line_u16_end
			if g_end <= g_start {
				continue
			}

			orig_start_b := orig_line_col_to_byte(tgt.sites, seg.orig_line, seg.orig_col)
			orig_u16_end := orig_line_u16_len(tgt.sites, seg.orig_line)
			orig_end_b := orig_line_end_byte(tgt.sites, seg.orig_line)
			// P0-5: Scan past intermediate unmapped segments (`source_idx < 0`) on the same line.
			for nxt_k := k + 1; nxt_k < len(segs); nxt_k += 1 {
				nxt := segs[nxt_k]
				if nxt.source_idx == seg.source_idx && nxt.orig_line == seg.orig_line && nxt.orig_col > seg.orig_col {
					orig_u16_end = nxt.orig_col
					orig_end_b = orig_line_col_to_byte(tgt.sites, nxt.orig_line, nxt.orig_col)
					break
				}
			}
			text_len := u32(len(tgt.sites.source_text))
			if orig_end_b <= orig_start_b {
				orig_end_b = min(orig_start_b + 1, text_len)
			}
			if orig_end_b <= orig_start_b {
				continue
			}

			// Binary search for first V8 elementary interval with `u_pts[vi + 1] > g_start`.
			lo := 0
			hi := n_segs
			for lo < hi {
				mid := lo + (hi - lo) / 2
				if u_pts[mid + 1] <= g_start {
					lo = mid + 1
				} else {
					hi = mid
				}
			}

			_append_projected_sm_intervals(
				code, tbl, tgt.sites, seg, g_start, g_end, orig_start_b, orig_end_b, orig_u16_end,
				u_pts, merged_seg_counts, merged_seg_seen, lo, n_segs, &tgt.ranges,
			)
			if has_class_init_collision && static_seg_counts != nil && static_seg_seen != nil {
				_append_projected_sm_intervals(
					code, tbl, tgt.sites, seg, g_start, g_end, orig_start_b, orig_end_b, orig_u16_end,
					u_pts, static_seg_counts, static_seg_seen, lo, n_segs, &tgt.static_ranges,
				)
			}
		}
	}

	for &tgt in targets {
		if tgt.skip || tgt.sites == nil || !tgt.sites.valid || len(tgt.ranges) == 0 {
			continue
		}
		flat, f_ok := normalize_orig_cov_ranges(tgt.ranges[:], alloc)
		if !f_ok {
			continue
		}
		defer delete(flat, alloc)

		flat_static: []Orig_Cov_Range = nil
		if has_class_init_collision && len(tgt.static_ranges) > 0 {
			if fs, fs_ok := normalize_orig_cov_ranges(tgt.static_ranges[:], alloc); fs_ok {
				flat_static = fs
			}
		}
		defer if flat_static != nil {
			delete(flat_static, alloc)
		}

		if acc := _get_or_create_ast_file_acc(ast_accs, tgt.rel_path, tgt.sites, alloc); acc != nil {
			_attribute_ranges_to_ast_acc(acc, flat, flat_static)
		}
	}

	return !any_fallback
}

// Attributes normalized original-file V8 ranges into every statement, function, and branch site in O((S+B+F) log R).
// P1-1: Routes `.Class_Static` sites to `static_ranges` (swept skipping `.Instance`) while `.Normal`
// and `.Class_Instance` sites use `ranges` (swept skipping `.Static`), preserving BOTH executed static
// blocks AND uncalled/V8-elided instance fields & methods!
// P0-4: Still probes `arm[0]` when `arm[1]` is an active implicit arm (`if` without `else`, optional chain)
// even if `arm[0]` itself is ignored, preventing `parent_hits > 0` from falsely crediting an unhit implicit arm!
@(private = "file")
_attribute_ranges_to_ast_acc :: proc "contextless" (
	acc: ^_Ast_File_Acc,
	ranges: []Orig_Cov_Range,
	static_ranges: []Orig_Cov_Range = nil,
) {
	if acc == nil || acc.sites == nil || len(ranges) == 0 {
		return
	}
	sites := acc.sites

	for st, i in sites.stmts {
		active := static_ranges if (st.scope == .Class_Static && len(static_ranges) > 0) else ranges
		if cnt, ok := lookup_site_count(active, st.span, st.probe_byte); ok {
			acc.stmt_hits[i] += cnt
		}
	}

	for fn, i in sites.funcs {
		if cnt, ok := lookup_site_count(ranges, fn.probe_span, fn.probe_byte); ok {
			acc.func_hits[i] += cnt
		}
	}

	for br, bi in sites.branches {
		active := static_ranges if (br.scope == .Class_Static && len(static_ranges) > 0) else ranges
		b_acc := &acc.branch_accs[bi]
		if p_cnt, p_ok := lookup_site_count(active, br.span, br.parent_probe); p_ok {
			b_acc.parent_hits += p_cnt
		}
		need_arm0_for_implicit := len(br.arms) == 2 && br.arms[1].is_implicit && !br.arms[1].ignored
		for arm, ai in br.arms {
			if arm.is_implicit {
				continue
			}
			if arm.ignored && !(ai == 0 && need_arm0_for_implicit) {
				continue
			}
			if cnt, ok := lookup_site_count(active, arm.span, arm.probe_byte); ok {
				b_acc.arm_hits[ai] += cnt
			}
		}
	}
}

@(private = "file", require_results)
_finalize_ast_file_acc :: proc(
	out_arena: ^arena.Arena,
	rel_path: string,
	acc: ^_Ast_File_Acc,
	alloc: mem.Allocator,
) -> File_Coverage {
	fc := File_Coverage{
		rel_path = rel_path,
	}
	if acc == nil || acc.sites == nil {
		fc.stmt_pct = 100.0
		fc.line_pct = 100.0
		fc.branch_pct = 100.0
		fc.func_pct = 100.0
		return fc
	}
	sites := acc.sites

	// 1. Statements & Executable Lines (standard Istanbul/V8 semantics: a line is covered iff
	//    at least one executable statement starting on that line had > 0 hits).
	line_hits, lh_err := make(map[u32]u64, len(sites.stmts) + 8, alloc)
	if lh_err == .None {
		defer delete(line_hits)
		for st, i in sites.stmts {
			hits := acc.stmt_hits[i]
			fc.stmts_total += 1
			if hits > 0 {
				fc.stmts_hit += 1
			}
			if st.line > 0 {
				prev, exists := line_hits[st.line]
				if !exists || hits > prev {
					line_hits[st.line] = hits
				}
			}
		}

		cov_lines, _ := make([dynamic]u32, 0, len(line_hits), alloc)
		defer delete(cov_lines)
		uncov_lines, _ := make([dynamic]u32, 0, len(line_hits), alloc)
		defer delete(uncov_lines)

		for ln, hits in line_hits {
			fc.lines_total += 1
			if hits > 0 {
				fc.lines_hit += 1
				_, _ = append(&cov_lines, ln)
			} else {
				_, _ = append(&uncov_lines, ln)
			}
		}
		fc.covered_lines = coalesce_line_ranges(cov_lines[:], out_arena)
		fc.uncovered_lines = coalesce_line_ranges(uncov_lines[:], out_arena)
	}

	// 2. Branches (including uncalled functions' 0/N arms AND implicit `else` = parent > then!).
	for br, bi in sites.branches {
		b_acc := &acc.branch_accs[bi]
		then_hits: u64 = b_acc.arm_hits[0] if len(b_acc.arm_hits) > 0 else 0
		for arm, ai in br.arms {
			if arm.ignored {
				continue
			}
			fc.branches_total += 1
			if arm.is_implicit {
				if b_acc.parent_hits > then_hits {
					fc.branches_hit += 1
				}
			} else {
				if b_acc.arm_hits[ai] > 0 {
					fc.branches_hit += 1
				}
			}
		}
	}

	// 3. Functions.
	uncov_fns, _ := make([dynamic]Uncovered_Function, 0, len(sites.funcs), alloc)
	defer delete(uncov_fns)

	for fn, i in sites.funcs {
		fc.funcs_total += 1
		if acc.func_hits[i] > 0 {
			fc.funcs_hit += 1
		} else {
			name_a, _ := arena.alloc_string(out_arena, fn.name)
			_, _ = append(&uncov_fns, Uncovered_Function{
				name     = name_a,
				line     = fn.line,
				end_line = fn.end_line,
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

	fc.stmt_pct = compute_pct(fc.stmts_hit, fc.stmts_total)
	fc.line_pct = compute_pct(fc.lines_hit, fc.lines_total)
	fc.branch_pct = compute_pct(fc.branches_hit, fc.branches_total)
	fc.func_pct = compute_pct(fc.funcs_hit, fc.funcs_total)
	return fc
}

@(private = "file", require_results)
_utf16_prefix_to_byte_offset :: proc "contextless" (code: string, u16_count: u32) -> (byte_off: int, ok: bool) {
	if u16_count == 0 {
		return 0, true
	}
	u16_seen: u32 = 0
	pos := 0
	for pos < len(code) && u16_seen < u16_count {
		b := code[pos]
		if b < 0x80 {
			u16_seen += 1
			pos += 1
			continue
		}
		r, sz := utf8.decode_rune_in_string(code[pos:])
		if sz <= 0 {
			return 0, false
		}
		u16_seen += 2 if r > 0xffff else 1
		pos += sz
	}
	return pos, u16_seen == u16_count
}

// Defensive fallback for Vite/Vitest SSR wrappers (`'use strict';async (__vite_ssr_...)=>{{`)
// when a sourcemap is present but `wrapper_offset` was not explicitly serialized.
@(private = "file", require_results)
_detect_vite_ssr_wrapper_u16_len :: proc "contextless" (code: string) -> u32 {
	PREFIX :: "'use strict';async (__vite_ssr_"
	if len(code) <= len(PREFIX) || code[:len(PREFIX)] != PREFIX {
		return 0
	}
	limit := min(len(code), 512)
	for i := len(PREFIX); i < limit; i += 1 {
		if code[i] == '\n' || code[i] == '\r' {
			return 0
		}
		if code[i] == ')' && i + 4 < limit &&
		   code[i + 1] == '=' && code[i + 2] == '>' && code[i + 3] == '{' && code[i + 4] == '{' {
			return u32(i + 5)
		}
		if code[i] == ')' && i + 3 < limit &&
		   code[i + 1] == '=' && code[i + 2] == '>' && code[i + 3] == '{' {
			return u32(i + 4)
		}
	}
	return 0
}

// Strips Vitest's trailing wrapper closure (`\n}}` or `\n}`) when parsing unwrapped plain JS inline.
@(private = "file", require_results)
_strip_trailing_vite_wrapper_suffix :: proc "contextless" (code: string, double_brace: bool) -> string {
	s := code
	if double_brace {
		if len(s) >= 3 && s[len(s) - 3:] == "\n}}" {
			s = s[:len(s) - 3]
		} else if len(s) >= 2 && s[len(s) - 2:] == "}}" {
			s = s[:len(s) - 2]
		}
	} else {
		if len(s) >= 2 && s[len(s) - 2:] == "\n}" {
			s = s[:len(s) - 2]
		} else if len(s) >= 1 && s[len(s) - 1] == '}' {
			s = s[:len(s) - 1]
		}
	}
	return s
}

// Returns true iff a generated line is pure Vite/Vitest SSR export-hoisting boilerplate
// (which Rolldown/MagicString.prepend maps onto original line 1 via a synthetic `AAAA,CAAA` anchor).
@(private = "file", require_results)
_is_vite_ssr_synthetic_line :: proc(line: string) -> bool {
	t := strings.trim_space(line)
	if len(t) == 0 {
		return false
	}
	return strings.has_prefix(t, "__vite_ssr_exportName__(") ||
		strings.has_prefix(t, "__vite_ssr_exportAll__(") ||
		strings.has_prefix(t, "Object.defineProperty(__vite_ssr_exports__,")
}

@(private = "file", require_results)
_path_basename :: proc "contextless" (p: string) -> string {
	for i := len(p) - 1; i >= 0; i -= 1 {
		if p[i] == '/' || p[i] == '\\' {
			return p[i + 1:]
		}
	}
	return p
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
