#+vet explicit-allocators
package test_coverage

import "core:mem"
import "core:os"
import "core:strings"
import "mimir:arena"
import sqlite "mimir_sqlite:."

@(private = "file")
_MAP_SCHEMA_VERSION :: i64(1)

// Joins `rep.files` with `.mimir/cache/index.v1.sqlite` (strictly read-only, never
// mutating or creating the DB) to attach `Uncovered_Export` entries for exported
// runtime symbols (`fn`, `method`, `class`, `component`) that have 0 hits.
//
// Returns `true` if the SQLite index was opened and validated; returns `false`
// gracefully when the index is absent, unreadable, or has an incompatible schema.
join_uncovered_exports :: proc(
	rep: ^Coverage_Report,
	db_path: string,
	alloc: mem.Allocator,
	check_freshness: bool = true,
) -> bool {
	if rep == nil || rep._arena == nil || len(rep.files) == 0 || len(db_path) == 0 {
		return false
	}
	if !os.is_file(db_path) {
		return false
	}

	db, opened := _open_map_db_readonly(db_path, alloc)
	if !opened {
		return false
	}
	defer _ = sqlite.close(&db)

	if !_check_schema_version(&db) {
		return false
	}

	file_stmt, _, f_rc := sqlite.prepare(
		&db,
		"SELECT id, size_bytes FROM files WHERE rel_path = ?1;",
	)
	if f_rc != .OK {
		return false
	}
	defer _ = sqlite.finalize(&file_stmt)

	sym_stmt, _, s_rc := sqlite.prepare(
		&db,
		"SELECT qualname, name, kind, start_line, end_line FROM symbols " +
		"WHERE file_id = ?1 " +
		"AND visibility IN ('exported', 'default') " +
		"AND kind IN ('fn', 'method', 'class', 'component') " +
		"AND ns = 'value' " +
		"ORDER BY start_line ASC, id ASC;",
	)
	if s_rc != .OK {
		return false
	}
	defer _ = sqlite.finalize(&sym_stmt)

	out_arena := rep._arena
	scratch_exports, mk_err := make([dynamic]Uncovered_Export, 0, 16, alloc)
	if mk_err != .None {
		return false
	}
	defer delete(scratch_exports)

	for &fc in rep.files {
		// 100% covered files with zero uncovered lines and zero uncovered functions cannot have 0-hit exports.
		if fc.lines_total > 0 && fc.lines_hit >= fc.lines_total &&
		   len(fc.uncovered_lines) == 0 && len(fc.uncovered_funcs) == 0 {
			continue
		}

		_ = sqlite.reset(&file_stmt)
		_ = sqlite.clear_bindings(&file_stmt)
		if sqlite.bind_text(&file_stmt, 1, fc.rel_path) != .OK {
			continue
		}
		if sqlite.step(&file_stmt) != .ROW {
			continue
		}
		file_id := sqlite.column_int64(&file_stmt, 0)
		db_size := sqlite.column_int64(&file_stmt, 1)

		// Freshness guard: if file exists on disk under `project_root` and its size changed,
		// skip attaching potentially stale line numbers.
		if check_freshness && len(rep.project_root) > 0 {
			abs_path, a_ok := _join_path_alloc(rep.project_root, fc.rel_path, alloc)
			if a_ok {
				if fi, st_err := os.stat(abs_path, alloc); st_err == nil {
					disk_size := fi.size
					os.file_info_delete(fi, alloc)
					if disk_size != db_size {
						delete(abs_path, alloc)
						continue
					}
				}
				delete(abs_path, alloc)
			}
		}

		clear(&scratch_exports)
		_ = sqlite.reset(&sym_stmt)
		_ = sqlite.clear_bindings(&sym_stmt)
		if sqlite.bind_int64(&sym_stmt, 1, file_id) != .OK {
			continue
		}

		for sqlite.step(&sym_stmt) == .ROW {
			qualname := sqlite.column_text(&sym_stmt, 0)
			short_name := sqlite.column_text(&sym_stmt, 1)
			kind := sqlite.column_text(&sym_stmt, 2)
			s_line_i := sqlite.column_int64(&sym_stmt, 3)
			e_line_i := sqlite.column_int64(&sym_stmt, 4)
			if s_line_i <= 0 {
				continue
			}
			s_line := u32(s_line_i)
			e_line := u32(e_line_i) if e_line_i >= s_line_i else s_line

			if !_symbol_is_zero_hit(&fc, short_name, s_line, e_line) {
				continue
			}

			qn_s, qerr := arena.alloc_string(out_arena, qualname if len(qualname) > 0 else short_name)
			kd_s, kerr := arena.alloc_string(out_arena, kind)
			if qerr != nil || kerr != nil {
				continue
			}
			_, _ = append(&scratch_exports, Uncovered_Export{
				qualname   = qn_s,
				kind       = kd_s,
				start_line = s_line,
				end_line   = e_line,
			})
		}

		if len(scratch_exports) > 0 {
			if cloned, cerr := arena.alloc_slice_clone(out_arena, scratch_exports[:]); cerr == nil {
				fc.uncovered_exports = cloned
			}
		}
	}

	rep.map_joined = true
	rep.totals = compute_coverage_totals(rep.files)
	return true
}

// =============================================================================
// Internal Helpers
// =============================================================================

@(private = "file", require_results)
_symbol_is_zero_hit :: proc "contextless" (
	fc: ^File_Coverage,
	short_name: string,
	start_line: u32,
	end_line: u32,
) -> bool {
	if fc.lines_total > 0 && fc.lines_hit == 0 {
		return true
	}

	// 1. Direct match against a 0-hit function entry from Istanbul or V8 coverage.
	for uf in fc.uncovered_funcs {
		if uf.line >= start_line && uf.line <= end_line {
			if uf.line <= start_line + 1 || (len(short_name) > 0 && uf.name == short_name) {
				return true
			}
		}
	}

	// 2. Declaration/entry line itself is uncovered.
	if line_in_ranges(start_line, fc.uncovered_lines) {
		return true
	}

	return false
}

@(private = "file", require_results)
_open_map_db_readonly :: proc(db_path: string, alloc: mem.Allocator) -> (db: sqlite.DB, ok: bool) {
	d, rc := sqlite.open(db_path, {.Read_Only, .No_Mutex}, alloc)
	if rc == .OK {
		_ = sqlite.busy_timeout(&d, 1000)
		_ = sqlite.exec(&d, "PRAGMA query_only = ON;", alloc)
		return d, true
	}

	// Fallback for read-only directories where WAL/SHM creation fails: open with `immutable=1`.
	uri, u_ok := _build_immutable_uri(db_path, alloc)
	if !u_ok {
		return {}, false
	}
	defer delete(uri, alloc)

	d2, rc2 := sqlite.open(uri, {.Read_Only, .Uri, .No_Mutex}, alloc)
	if rc2 != .OK {
		return {}, false
	}
	_ = sqlite.exec(&d2, "PRAGMA query_only = ON;", alloc)
	return d2, true
}

@(private = "file", require_results)
_build_immutable_uri :: proc(path: string, alloc: mem.Allocator) -> (string, bool) {
	b, berr := strings.builder_make(0, len(path) + 32, alloc)
	if berr != .None {
		return "", false
	}
	strings.write_string(&b, "file:")
	for i in 0 ..< len(path) {
		ch := path[i]
		switch ch {
		case '?':
			strings.write_string(&b, "%3F")
		case '#':
			strings.write_string(&b, "%23")
		case '%':
			strings.write_string(&b, "%25")
		case:
			strings.write_byte(&b, ch)
		}
	}
	strings.write_string(&b, "?immutable=1")
	return strings.to_string(b), true
}

@(private = "file", require_results)
_check_schema_version :: proc(db: ^sqlite.DB) -> bool {
	stmt, _, rc := sqlite.prepare(db, "PRAGMA user_version;")
	if rc != .OK {
		return false
	}
	defer _ = sqlite.finalize(&stmt)
	if sqlite.step(&stmt) != .ROW {
		return false
	}
	return sqlite.column_int64(&stmt, 0) == _MAP_SCHEMA_VERSION
}
