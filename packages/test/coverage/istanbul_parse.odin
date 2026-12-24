#+vet explicit-allocators
package test_coverage

import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "mimir:arena"
import json "../../json"

// Hard per-file cap on Istanbul JSON coverage reports (64 MiB) to prevent unbounded RAM allocation.
MAX_COVERAGE_FILE_BYTES :: 64 * 1024 * 1024

// Path A: Reads and parses an Istanbul `coverage-final.json` file produced by
// `@vitest/coverage-v8` or `@vitest/coverage-istanbul`.
@(require_results)
parse_istanbul_coverage_file :: proc(
	path: string,
	project_root: string,
	provider: Provider_Kind,
	alloc: mem.Allocator,
) -> (
	rep: Coverage_Report,
	err: Coverage_Error,
) {
	if len(path) == 0 || !os.is_file(path) {
		return {}, .IO_Error
	}
	fi, st_err := os.stat(path, alloc)
	if st_err != nil {
		return {}, .IO_Error
	}
	fsize := fi.size
	os.file_info_delete(fi, alloc)
	if fsize > i64(MAX_COVERAGE_FILE_BYTES) {
		return {}, .IO_Error
	}
	data, rerr := os.read_entire_file(path, alloc)
	if rerr != nil {
		return {}, .IO_Error
	}
	defer delete(data, alloc)
	return parse_istanbul_coverage(string(data), project_root, provider, alloc)
}

// Path A: Parses an Istanbul-format JSON string (`statementMap`/`s`, `branchMap`/`b`,
// `fnMap`/`f`) into an arena-owned `Coverage_Report`, relativized to `project_root`
// and sorted lowest `line_pct` first.
@(require_results)
parse_istanbul_coverage :: proc(
	json_text: string,
	project_root: string,
	provider: Provider_Kind,
	alloc: mem.Allocator,
) -> (
	rep: Coverage_Report,
	err: Coverage_Error,
) {
	if len(json_text) == 0 {
		return {}, .Invalid_JSON
	}

	if !_coverage_report_init_arena(&rep, alloc) {
		return {}, .OOM
	}
	rep.provider = provider if provider != .Unknown else .Vitest_Istanbul

	canon_root, cr_ok := _canonicalize_path_alloc(project_root, alloc)
	defer if cr_ok && len(canon_root) > 0 {
		delete(canon_root, alloc)
	}

	if len(project_root) > 0 {
		pr, perr := arena.alloc_string(rep._arena, canon_root if (cr_ok && len(canon_root) > 0) else project_root)
		if perr != nil {
			coverage_report_destroy(&rep)
			return {}, .OOM
		}
		rep.project_root = pr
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

	parsed := json.parse_string(&scratch, json_text, nil, json.Parse_Options{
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

	files_dyn, f_err := make([dynamic]File_Coverage, 0, len(root_obj.members), alloc)
	if f_err != .None {
		coverage_report_destroy(&rep)
		return {}, .OOM
	}
	defer delete(files_dyn)

	out_arena := rep._arena
	for &member in root_obj.members {
		entry_obj, ok := json.value_object(&member.value)
		if !ok {
			continue
		}
		raw_path, has_p := json.object_get_string(entry_obj, "path")
		if !has_p || len(raw_path) == 0 {
			raw_path = member.key
		}
		if len(raw_path) == 0 || _is_node_modules_path(raw_path) {
			continue
		}

		fc, fc_ok := _parse_istanbul_file_entry(out_arena, entry_obj, raw_path, project_root, canon_root, alloc)
		if !fc_ok {
			coverage_report_destroy(&rep)
			return {}, .OOM
		}
		if _is_node_modules_path(fc.rel_path) {
			continue
		}
		if _, aerr := append(&files_dyn, fc); aerr != .None {
			coverage_report_destroy(&rep)
			return {}, .OOM
		}
	}

	if len(files_dyn) > 0 {
		sort_coverage_files(files_dyn[:])
		cloned, cerr := arena.alloc_slice_clone(out_arena, files_dyn[:])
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
// Internal Istanbul File Entry Decoder
// =============================================================================

// P2: Exclude both absolute `/node_modules/` and relative `node_modules/` paths.
@(private = "file", require_results)
_is_node_modules_path :: proc(p: string) -> bool {
	return strings.has_prefix(p, "node_modules/") ||
		strings.has_prefix(p, "node_modules\\") ||
		strings.contains(p, "/node_modules/") ||
		strings.contains(p, "\\node_modules\\")
}

@(private = "file", require_results)
_parse_istanbul_file_entry :: proc(
	out_arena: ^arena.Arena,
	entry: ^json.Object,
	raw_path: string,
	project_root: string,
	canon_root: string,
	alloc: mem.Allocator,
) -> (
	fc: File_Coverage,
	ok: bool,
) {
	fc.rel_path = relativize_coverage_path(out_arena, raw_path, project_root, canon_root)

	// 1. Statements & Line aggregation (standard Istanbul `getLineCoverage` semantics).
	line_hits, lh_err := make(map[u32]u64, 64, alloc)
	if lh_err != .None {
		return {}, false
	}
	defer delete(line_hits)

	stmt_map, has_sm := json.object_get_object(entry, "statementMap")
	stmt_counts, _ := json.object_get_object(entry, "s")
	if has_sm && stmt_map != nil {
		for &sm_member in stmt_map.members {
			fc.stmts_total += 1
			hits := _lookup_hit_count(stmt_counts, sm_member.key)
			if hits > 0 {
				fc.stmts_hit += 1
			}
			loc_obj, lok := json.value_object(&sm_member.value)
			if !lok {
				continue
			}
			start_line := _loc_start_line(loc_obj)
			if start_line == 0 {
				continue
			}
			prev, exists := line_hits[start_line]
			if !exists || hits > prev {
				line_hits[start_line] = hits
			}
		}
	}

	covered_lines_dyn, cl_err := make([dynamic]u32, 0, len(line_hits), alloc)
	if cl_err != .None {
		return {}, false
	}
	defer delete(covered_lines_dyn)

	uncovered_lines_dyn, ul_err := make([dynamic]u32, 0, len(line_hits), alloc)
	if ul_err != .None {
		return {}, false
	}
	defer delete(uncovered_lines_dyn)

	for ln, hits in line_hits {
		fc.lines_total += 1
		if hits > 0 {
			fc.lines_hit += 1
			_, _ = append(&covered_lines_dyn, ln)
		} else {
			_, _ = append(&uncovered_lines_dyn, ln)
		}
	}
	fc.covered_lines = coalesce_line_ranges(covered_lines_dyn[:], out_arena)
	fc.uncovered_lines = coalesce_line_ranges(uncovered_lines_dyn[:], out_arena)

	// 2. Branches (`b` maps branch id -> array of per-arm hit counts).
	if branch_counts, has_b := json.object_get_object(entry, "b"); has_b && branch_counts != nil {
		for &bm in branch_counts.members {
			arms, aok := json.value_array(&bm.value)
			if !aok {
				continue
			}
			for &arm in arms {
				fc.branches_total += 1
				if _json_val_u64(&arm) > 0 {
					fc.branches_hit += 1
				}
			}
		}
	}

	// 3. Functions (`fnMap` + `f`).
	fn_map, has_fm := json.object_get_object(entry, "fnMap")
	fn_counts, _ := json.object_get_object(entry, "f")
	if has_fm && fn_map != nil {
		uncov_fns, uf_err := make([dynamic]Uncovered_Function, 0, 8, alloc)
		if uf_err != .None {
			return {}, false
		}
		defer delete(uncov_fns)

		for &fm in fn_map.members {
			fc.funcs_total += 1
			hits := _lookup_hit_count(fn_counts, fm.key)
			if hits > 0 {
				fc.funcs_hit += 1
				continue
			}
			fn_obj, fok := json.value_object(&fm.value)
			if !fok {
				continue
			}
			name_raw, _ := json.object_get_string(fn_obj, "name")
			if len(name_raw) == 0 {
				name_raw = "(anonymous)"
			}
			name_s, _ := arena.alloc_string(out_arena, name_raw)

			start_line: u32 = 0
			end_line: u32 = 0
			if decl_obj, dok := json.object_get_object(fn_obj, "decl"); dok {
				start_line = _loc_start_line(decl_obj)
				end_line = _loc_end_line(decl_obj)
			}
			if loc_obj, lok := json.object_get_object(fn_obj, "loc"); lok {
				if start_line == 0 {
					start_line = _loc_start_line(loc_obj)
				}
				loc_end := _loc_end_line(loc_obj)
				if loc_end > end_line {
					end_line = loc_end
				}
			}
			if start_line == 0 {
				if lv, lok := json.object_get_int(fn_obj, "line"); lok && lv > 0 {
					start_line = u32(lv)
				}
			}
			if end_line < start_line {
				end_line = start_line
			}

			_, _ = append(&uncov_fns, Uncovered_Function{
				name     = name_s,
				line     = start_line,
				end_line = end_line,
			})
		}

		if len(uncov_fns) > 0 {
			slice.sort_by(uncov_fns[:], proc(a, b: Uncovered_Function) -> bool {
				if a.line != b.line {
					return a.line < b.line
				}
				return a.name < b.name
			})
			cloned_fns, cerr := arena.alloc_slice_clone(out_arena, uncov_fns[:])
			if cerr != nil {
				return {}, false
			}
			fc.uncovered_funcs = cloned_fns
		}
	}

	fc.stmt_pct = compute_pct(fc.stmts_hit, fc.stmts_total)
	fc.line_pct = compute_pct(fc.lines_hit, fc.lines_total)
	fc.branch_pct = compute_pct(fc.branches_hit, fc.branches_total)
	fc.func_pct = compute_pct(fc.funcs_hit, fc.funcs_total)
	return fc, true
}

@(private = "file", require_results)
_lookup_hit_count :: proc "contextless" (counts_obj: ^json.Object, key: string) -> u64 {
	if counts_obj == nil {
		return 0
	}
	m, ok := json.object_get(counts_obj, key)
	if !ok {
		return 0
	}
	return _json_val_u64(&m.value)
}

@(private = "file", require_results)
_json_val_u64 :: proc "contextless" (v: ^json.Value) -> u64 {
	if iv, ok := json.value_int(v); ok && iv > 0 {
		return u64(iv)
	}
	if fv, ok := json.value_float(v); ok && fv > 0 {
		return u64(fv)
	}
	return 0
}

@(private = "file", require_results)
_loc_start_line :: proc "contextless" (loc_obj: ^json.Object) -> u32 {
	start_obj, ok := json.object_get_object(loc_obj, "start")
	if !ok {
		return 0
	}
	if lv, lok := json.object_get_int(start_obj, "line"); lok && lv > 0 {
		return u32(lv)
	}
	return 0
}

@(private = "file", require_results)
_loc_end_line :: proc "contextless" (loc_obj: ^json.Object) -> u32 {
	end_obj, ok := json.object_get_object(loc_obj, "end")
	if !ok {
		return 0
	}
	if lv, lok := json.object_get_int(end_obj, "line"); lok && lv > 0 {
		return u32(lv)
	}
	return 0
}
