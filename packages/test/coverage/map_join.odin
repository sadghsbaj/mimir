#+vet explicit-allocators
package test_coverage

import "core:mem"
import "core:os"
import "core:strings"
import "mimir:arena"
import sqlite "mimir_sqlite:."

@(private = "file")
_MAP_SCHEMA_VERSION :: i64(2)

// Joins `rep.files` with `<cache_dir>/map/index.v1.sqlite` (default `.mimir/cache/map/index.v1.sqlite`;
// strictly read-only, never mutating or creating the DB) to attach `Uncovered_Export` entries for exported
// runtime symbols (`fn`, `method`, `class`, `component`, plus methods of exported classes)
// that have 0 hits.
//
// P0-6: Opens with `{.Read_Only, .No_Follow, .No_Mutex, .Ex_Res_Code}` + immediate
// `PRAGMA user_version` readability probe, falling back to `?immutable=1` ONLY when
// the probe fails AND `<db_path>-wal` is absent or 0 bytes (never silently reading
// stale state past a non-empty WAL!).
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

	file_stmt, _, f_rc := sqlite.prepare(
		&db,
		"SELECT id, size_bytes, mtime_ns FROM files WHERE rel_path = ?1;",
	)
	if f_rc != .OK {
		return false
	}
	defer _ = sqlite.finalize(&file_stmt)

	// P0-6: `ns IN ('value', 'any')` includes `export class` (ns='any') while keeping
	// `export type`/`export interface` (ns='type') excluded. Also includes `method`, `get`,
	// `set`, and `ctor` rows whose parent class symbol is exported/default!
	sym_stmt, _, s_rc := sqlite.prepare(
		&db,
		"SELECT s.qualname, s.name, s.kind, s.start_line, s.end_line " +
		"FROM symbols s " +
		"LEFT JOIN symbols p ON p.id = s.parent_id " +
		"WHERE s.file_id = ?1 " +
		"AND s.ns IN ('value', 'any') " +
		"AND (" +
		"  (s.visibility IN ('exported', 'default') AND s.kind IN ('fn', 'method', 'get', 'set', 'ctor', 'class', 'component')) " +
		"  OR (s.kind IN ('method', 'get', 'set', 'ctor') AND p.visibility IN ('exported', 'default'))" +
		") " +
		"ORDER BY s.start_line ASC, s.id ASC;",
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
		if fc.lines_total > 0 && fc.lines_hit >= fc.lines_total &&
		   (fc.stmts_total == 0 || fc.stmts_hit >= fc.stmts_total) &&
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
		db_mtime := sqlite.column_int64(&file_stmt, 2)

		// P2: Freshness guard checks BOTH `size_bytes` AND `mtime_ns` against disk.
		if check_freshness && len(rep.project_root) > 0 {
			abs_path, a_ok := _join_path_alloc(rep.project_root, fc.rel_path, alloc)
			if a_ok {
				if fi, st_err := os.stat(abs_path, alloc); st_err == nil {
					disk_size := fi.size
					disk_mtime := fi.modification_time._nsec
					os.file_info_delete(fi, alloc)
					if disk_size != db_size || (db_mtime > 0 && disk_mtime != db_mtime) {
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

			if !_symbol_is_zero_hit(&fc, kind, short_name, qualname, s_line, e_line) {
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
_uncovered_fn_matches_name :: proc "contextless" (
	uf_name: string,
	kind: string,
	short_name: string,
	qualname: string,
) -> bool {
	if len(uf_name) == 0 {
		return false
	}
	if kind == "ctor" {
		if uf_name == "constructor" || uf_name == "ctor" || (len(short_name) > 0 && uf_name == short_name) {
			return true
		}
		// V8 often reports class constructors under the enclosing class name (prefix before '.').
		for i := len(qualname) - 1; i >= 0; i -= 1 {
			if qualname[i] == '.' {
				if i > 0 && uf_name == qualname[:i] {
					return true
				}
				break
			}
		}
		return false
	}
	if len(short_name) == 0 {
		return false
	}
	if uf_name == short_name {
		return true
	}
	if len(uf_name) == len(short_name) + 4 && uf_name[4:] == short_name {
		if kind == "get" {
			return uf_name[:4] == "get "
		}
		if kind == "set" {
			return uf_name[:4] == "set "
		}
		return uf_name[:4] == "get " || uf_name[:4] == "set "
	}
	return false
}

// P1-10 + Path A (`@vitest/coverage-v8`) + P2-1 exact 0-hit export check:
// - For non-class callable symbols (`fn`, `method`, `get`, `set`, `ctor`, `component`), check
//   authoritative 0-hit function telemetry (`fc.uncovered_funcs`, from Istanbul `fnMap`/`f` or
//   V8 functions) BEFORE `fc.covered_lines`: `@vitest/coverage-v8` (`v8-to-istanbul`) emits
//   `s=1` on declaration header lines (covered by V8's enclosing module/class range) even when
//   `f=0` and all body statements have 0 hits! Guard against nested callbacks by requiring exact
//   symbol name match (with no covered body lines before `uf.line` if `uf.line > start_line`) or
//   default/anonymous exact `start_line` match.
// - Otherwise, if ANY executable line inside `[start_line, end_line]` was covered (`fc.covered_lines`),
//   return false (never falsely flags partially covered functions or classes with covered methods).
// - Otherwise, return true ONLY if an `uncovered_funcs` entry matches OR at least one uncovered
//   line lies inside `[start_line, end_line]` (so exports excluded via `/* v8 ignore next */`
//   in a 0%-covered file are NOT falsely reported as uncovered!).
@(private = "file", require_results)
_symbol_is_zero_hit :: proc "contextless" (
	fc: ^File_Coverage,
	kind: string,
	short_name: string,
	qualname: string,
	start_line: u32,
	end_line: u32,
) -> bool {
	if kind != "class" {
		for uf in fc.uncovered_funcs {
			if uf.line < start_line || uf.line > end_line {
				continue
			}
			if _uncovered_fn_matches_name(uf.name, kind, short_name, qualname) {
				if uf.line == start_line || !any_line_in_ranges(start_line + 1, uf.line - 1, fc.covered_lines) {
					return true
				}
			}
			if uf.line == start_line && (len(short_name) == 0 || short_name == "default") {
				return true
			}
		}
	}

	// If any executable line within this symbol's own span ran, it is NOT 0-hit.
	if any_line_in_ranges(start_line, end_line, fc.covered_lines) {
		return false
	}

	// 1. Exact match against a 0-hit function entry (exact name within span OR exact start line).
	for uf in fc.uncovered_funcs {
		if uf.line >= start_line && uf.line <= end_line {
			if uf.line == start_line || _uncovered_fn_matches_name(uf.name, kind, short_name, qualname) {
				return true
			}
		}
	}

	// 2. All executable lines within `[start_line, end_line]` are uncovered (and >= 1 exists).
	if any_line_in_ranges(start_line, end_line, fc.uncovered_lines) {
		return true
	}

	return false
}

// P0-6: Mirrors `packages/map/sync.odin:_open_readonly_with_fallback`.
// Always probes `PRAGMA user_version` immediately after opening; only falls back to
// `?immutable=1` when the probe fails AND `<db_path>-wal` is absent or 0 bytes!
@(private = "file", require_results)
_open_map_db_readonly :: proc(db_path: string, alloc: mem.Allocator) -> (db: sqlite.DB, ok: bool) {
	ro_flags := sqlite.Open_Flags{.Read_Only, .No_Follow, .No_Mutex, .Ex_Res_Code}
	d, rc := sqlite.open(db_path, ro_flags, alloc)
	if rc == .OK {
		_ = sqlite.busy_timeout(&d, 1000)
		_ = sqlite.exec(&d, "PRAGMA query_only = ON;", alloc)
		ver, probe_rc := _probe_user_version(&d)
		if probe_rc == .OK {
			if ver == _MAP_SCHEMA_VERSION {
				return d, true
			}
			_ = sqlite.close(&d)
			return {}, false
		}
		rc = probe_rc
		_ = sqlite.close(&d)
	}

	prim := sqlite.primary_result_code(rc)
	if rc == .READONLY_CANTINIT || rc == .READONLY_DIRECTORY || rc == .READONLY_RECOVERY ||
	   prim == .READONLY || prim == .CANTOPEN || prim == .IOERR || prim == .PERM {
		wal_path, w_err := strings.concatenate({db_path, "-wal"}, alloc)
		if w_err != .None {
			return {}, false
		}
		defer delete(wal_path, alloc)

		// Refuse `?immutable=1` if a non-empty `-wal` exists (would silently ignore WAL commits!).
		if wal_fi, st_err := os.stat(wal_path, alloc); st_err == nil {
			wal_sz := wal_fi.size
			os.file_info_delete(wal_fi, alloc)
			if wal_sz > 0 {
				return {}, false
			}
		}

		uri, u_ok := _build_immutable_uri(db_path, alloc)
		if !u_ok {
			return {}, false
		}
		defer delete(uri, alloc)

		imm_flags := sqlite.Open_Flags{.Read_Only, .Uri, .No_Follow, .No_Mutex, .Ex_Res_Code}
		d2, rc2 := sqlite.open(uri, imm_flags, alloc)
		if rc2 != .OK {
			return {}, false
		}
		_ = sqlite.exec(&d2, "PRAGMA query_only = ON;", alloc)
		ver2, prc2 := _probe_user_version(&d2)
		if prc2 == .OK && ver2 == _MAP_SCHEMA_VERSION {
			return d2, true
		}
		_ = sqlite.close(&d2)
	}

	return {}, false
}

@(private = "file", require_results)
_probe_user_version :: proc(db: ^sqlite.DB) -> (ver: i64, rc: sqlite.Result_Code) {
	stmt, _, prc := sqlite.prepare(db, "PRAGMA user_version;")
	if prc != .OK {
		return -1, prc
	}
	defer _ = sqlite.finalize(&stmt)
	src := sqlite.step(&stmt)
	if src != .ROW {
		return -1, src if src != .DONE else .ERROR
	}
	return sqlite.column_int64(&stmt, 0), .OK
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
