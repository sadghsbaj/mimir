#+vet explicit-allocators
package mimir_perf

import "core:c"
import "core:crypto"
import "core:encoding/endian"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sys/posix"
import "core:time"
import sqlite "mimir_sqlite:."

PERF_STORE_SCHEMA_VERSION :: i64(1)
PERF_STORE_FILENAME :: "perf.v1.sqlite"
PERF_STORE_SUBDIR :: "perf"

@(private = "file")
_STORE_SCHEMA_DDL :: `
CREATE TABLE IF NOT EXISTS baselines (
	id           INTEGER PRIMARY KEY,
	name         TEXT NOT NULL UNIQUE,
	mode         TEXT NOT NULL,
	created_at   INTEGER NOT NULL,
	git_sha      TEXT NOT NULL DEFAULT '',
	node_version TEXT NOT NULL DEFAULT '',
	meta_json    TEXT NOT NULL DEFAULT '{}'
);

CREATE TABLE IF NOT EXISTS bench_records (
	id                 INTEGER PRIMARY KEY,
	baseline_id        INTEGER NOT NULL REFERENCES baselines(id) ON DELETE CASCADE,
	target             TEXT NOT NULL,
	kind               TEXT NOT NULL,
	p50_ns             REAL NOT NULL,
	p95_ns             REAL NOT NULL,
	p99_ns             REAL NOT NULL,
	mean_ns            REAL NOT NULL,
	cv_pct             REAL NOT NULL,
	ops_per_sec        REAL NOT NULL,
	alloc_bytes_per_op REAL NOT NULL DEFAULT 0,
	gc_pct             REAL NOT NULL DEFAULT 0,
	leak_slope         REAL NOT NULL DEFAULT 0,
	leak_suspect       INTEGER NOT NULL DEFAULT 0,
	sample_count       INTEGER NOT NULL DEFAULT 0,
	samples_blob       BLOB NOT NULL,
	hotspots_json      TEXT NOT NULL DEFAULT '[]',
	metrics_json       TEXT NOT NULL DEFAULT '{}',
	UNIQUE(baseline_id, target)
);

CREATE INDEX IF NOT EXISTS idx_bench_records_baseline ON bench_records(baseline_id);
PRAGMA user_version = 1;
`

// Strict baseline name validation: `[A-Za-z0-9._-]{1,64}` and cannot be `.` or `..`.
@(require_results)
is_valid_baseline_name :: proc "contextless" (name: string) -> bool {
	if len(name) == 0 || len(name) > 64 {
		return false
	}
	if name == "." || name == ".." {
		return false
	}
	for i in 0 ..< len(name) {
		ch := name[i]
		ok := (ch >= 'a' && ch <= 'z') ||
			(ch >= 'A' && ch <= 'Z') ||
			(ch >= '0' && ch <= '9') ||
			ch == '.' || ch == '_' || ch == '-'
		if !ok {
			return false
		}
	}
	return true
}

@(private = "file", require_results)
_resolve_realpath :: proc(p: string, alloc: mem.Allocator) -> (string, bool) {
	pc, err := strings.clone_to_cstring(p, alloc)
	if err != .None {
		return "", false
	}
	defer delete(pc, alloc)
	buf: [4096]u8
	res := posix.realpath(pc, &buf[0])
	if res == nil {
		return "", false
	}
	cloned, cerr := strings.clone(string(res), alloc)
	return cloned, cerr == .None
}

@(private = "file", require_results)
_lstat_path :: proc(p: string, st: ^posix.stat_t, alloc: mem.Allocator) -> bool {
	pc, err := strings.clone_to_cstring(p, alloc)
	if err != .None {
		return false
	}
	defer delete(pc, alloc)
	return posix.lstat(pc, st) == .OK
}

@(private = "file", require_results)
_is_strictly_within :: proc "contextless" (cand, root: string) -> bool {
	if len(root) == 0 || len(cand) <= len(root) {
		return false
	}
	if root == "/" {
		return cand[0] == '/' && len(cand) > 1
	}
	return cand[:len(root)] == root && cand[len(root)] == '/'
}

@(private = "file", require_results)
_is_within_or_eq :: proc "contextless" (cand, root: string) -> bool {
	return cand == root || _is_strictly_within(cand, root)
}

@(private = "file", require_results)
_lexical_abs_clean :: proc(p: string, alloc: mem.Allocator) -> (string, bool) {
	if filepath.is_abs(p) {
		cl, err := filepath.clean(p, alloc)
		return cl, err == .None
	}
	cwd, cerr := os.get_working_directory(alloc)
	if cerr != nil {
		return "", false
	}
	defer delete(cwd, alloc)
	joined, jerr := filepath.join({cwd, p}, alloc)
	if jerr != .None {
		return "", false
	}
	defer delete(joined, alloc)
	cl, cl_err := filepath.clean(joined, alloc)
	return cl, cl_err == .None
}

// Verify `candidate` is strictly confined within `project_root` using lstat + posix.realpath.
@(private = "file", require_results)
_is_confined_in_root :: proc(project_root: string, candidate: string, alloc: mem.Allocator) -> bool {
	if len(project_root) == 0 || len(candidate) == 0 {
		return false
	}
	lex_root, lr_ok := _lexical_abs_clean(project_root, alloc)
	if !lr_ok {
		return false
	}
	defer delete(lex_root, alloc)

	canon_root := lex_root
	owns_canon := false
	if rp, ok := _resolve_realpath(lex_root, alloc); ok {
		canon_root = rp
		owns_canon = true
	}
	defer if owns_canon {
		delete(canon_root, alloc)
	}

	joined := candidate
	owns_joined := false
	if !filepath.is_abs(candidate) {
		j, jerr := filepath.join({canon_root, candidate}, alloc)
		if jerr != .None {
			return false
		}
		joined = j
		owns_joined = true
	}
	defer if owns_joined {
		delete(joined, alloc)
	}

	lex_cand, lc_ok := _lexical_abs_clean(joined, alloc)
	if !lc_ok {
		return false
	}
	defer delete(lex_cand, alloc)

	if !_is_strictly_within(lex_cand, canon_root) {
		if _is_strictly_within(lex_cand, lex_root) {
			suffix := lex_cand[len(lex_root):]
			rewritten, rw_err := strings.concatenate({canon_root, suffix}, alloc)
			if rw_err != .None {
				return false
			}
			delete(lex_cand, alloc)
			lex_cand = rewritten
		} else {
			return false
		}
	}

	// Reject any existing symlink component escaping `canon_root` or dangling.
	probe := lex_cand
	for len(probe) > len(canon_root) {
		st: posix.stat_t
		if _lstat_path(probe, &st, alloc) {
			if posix.S_ISLNK(st.st_mode) {
				rp, rok := _resolve_realpath(probe, alloc)
				if !rok {
					return false
				}
				within := _is_strictly_within(rp, canon_root)
				delete(rp, alloc)
				if !within {
					return false
				}
			} else if rp, rok := _resolve_realpath(probe, alloc); rok {
				within := _is_within_or_eq(rp, canon_root)
				delete(rp, alloc)
				if !within {
					return false
				}
			}
		}
		parent := filepath.dir(probe)
		if parent == probe || len(parent) == 0 || !_is_within_or_eq(parent, canon_root) {
			break
		}
		probe = parent
	}
	return true
}

// Concurrent-safe directory creation using atomic posix.mkdir + lstat verification
// (zero is_directory -> exists TOCTOU races, rejects symlinks along created components).
@(private = "file", require_results)
_mkdir_all_confined :: proc(canon_root: string, target_dir: string, alloc: mem.Allocator) -> bool {
	if !_is_strictly_within(target_dir, canon_root) {
		return false
	}

	rel := target_dir[len(canon_root) + 1:]
	if len(rel) == 0 {
		return false
	}

	cur, cerr := strings.clone(canon_root, alloc)
	if cerr != .None {
		return false
	}
	defer delete(cur, alloc)

	rem := rel
	for len(rem) > 0 {
		slash := strings.index_byte(rem, '/')
		part := rem
		if slash >= 0 {
			part = rem[:slash]
			rem = rem[slash + 1:]
		} else {
			rem = ""
		}
		if len(part) == 0 || part == "." {
			continue
		}
		if part == ".." {
			return false
		}

		next, jerr := strings.concatenate({cur, "/", part}, alloc)
		if jerr != .None {
			return false
		}
		delete(cur, alloc)
		cur = next

		c_cur, cserr := strings.clone_to_cstring(cur, alloc)
		if cserr != .None {
			return false
		}
		mk_res := posix.mkdir(c_cur, {.IRUSR, .IWUSR, .IXUSR, .IRGRP, .IXGRP, .IROTH, .IXOTH})
		mk_err := posix.errno()
		st: posix.stat_t
		lstat_ok := posix.lstat(c_cur, &st) == .OK
		delete(c_cur, alloc)

		if mk_res != .OK && mk_err != .EEXIST {
			return false
		}
		if !lstat_ok || posix.S_ISLNK(st.st_mode) || !posix.S_ISDIR(st.st_mode) {
			return false
		}
	}

	rp, rok := _resolve_realpath(cur, alloc)
	if !rok {
		return false
	}
	defer delete(rp, alloc)
	return _is_strictly_within(rp, canon_root)
}

// Atomically write `<cache_dir>/.gitignore` with exact `"*\n"` if absent.
@(private = "file", require_results)
_write_gitignore_atomic :: proc(cache_dir: string, alloc: mem.Allocator) -> bool {
	gi_path, jerr := os.join_path({cache_dir, ".gitignore"}, alloc)
	if jerr != .None {
		return false
	}
	defer delete(gi_path, alloc)

	st: posix.stat_t
	if _lstat_path(gi_path, &st, alloc) {
		return !posix.S_ISLNK(st.st_mode)
	}

	payload := transmute([]u8)string("*\n")
	pid := os.get_pid()
	for _ in 0 ..< 8 {
		rnd: [8]u8
		crypto.rand_bytes(rnd[:])
		tag := endian.unchecked_get_u64le(rnd[:])
		tmp_path := fmt.aprintf("%s.tmp.%d.%016x", gi_path, pid, tag, allocator = alloc)
		tmp_c, cerr := strings.clone_to_cstring(tmp_path, alloc)
		if cerr != .None {
			delete(tmp_path, alloc)
			return false
		}

		fd := posix.open(
			tmp_c,
			{.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC},
			{.IRUSR, .IWUSR, .IRGRP, .IROTH},
		)
		if fd < 0 {
			eno := posix.errno()
			delete(tmp_c, alloc)
			delete(tmp_path, alloc)
			if eno == .EEXIST {
				continue
			}
			return _lstat_path(gi_path, &st, alloc)
		}

		off := 0
		write_ok := true
		for off < len(payload) {
			rem := len(payload) - off
			n := posix.write(fd, &payload[off], c.size_t(rem))
			if n < 0 {
				if posix.errno() == .EINTR {
					continue
				}
				write_ok = false
				break
			}
			if n == 0 {
				write_ok = false
				break
			}
			off += int(n)
		}
		close_ok := posix.close(fd) == .OK
		if !write_ok || !close_ok {
			_ = posix.unlink(tmp_c)
			delete(tmp_c, alloc)
			delete(tmp_path, alloc)
			return _lstat_path(gi_path, &st, alloc)
		}

		if rerr := os.rename(tmp_path, gi_path); rerr != nil {
			_ = posix.unlink(tmp_c)
			delete(tmp_c, alloc)
			delete(tmp_path, alloc)
			return _lstat_path(gi_path, &st, alloc)
		}
		delete(tmp_c, alloc)
		delete(tmp_path, alloc)
		return true
	}
	return _lstat_path(gi_path, &st, alloc)
}

// Resolve and verify `<project_root>/<cache_dir>/perf/perf.v1.sqlite`, creating directories and
// `<cache_dir>/.gitignore` atomically when `create_dirs` is true.
@(require_results)
resolve_store_path :: proc(
	project_root: string,
	cache_dir: string,
	create_dirs: bool,
	alloc: mem.Allocator,
) -> (
	db_path: string,
	err: Store_Error,
) {
	if len(project_root) == 0 {
		return "", .Path_Escape
	}
	eff_cache := cache_dir if len(cache_dir) > 0 else ".mimir/cache"

	lex_root, lr_ok := _lexical_abs_clean(project_root, alloc)
	if !lr_ok {
		return "", .IO_Error
	}
	defer delete(lex_root, alloc)

	canon_root := lex_root
	owns_canon := false
	if rp, ok := _resolve_realpath(lex_root, alloc); ok {
		canon_root = rp
		owns_canon = true
	}
	defer if owns_canon {
		delete(canon_root, alloc)
	}

	raw_cache := eff_cache
	owns_raw_cache := false
	if !filepath.is_abs(eff_cache) {
		j, jerr := filepath.join({canon_root, eff_cache}, alloc)
		if jerr != .None {
			return "", .Alloc_Failed
		}
		raw_cache = j
		owns_raw_cache = true
	}
	defer if owns_raw_cache {
		delete(raw_cache, alloc)
	}

	clean_cache, cc_ok := _lexical_abs_clean(raw_cache, alloc)
	if !cc_ok {
		return "", .IO_Error
	}
	defer delete(clean_cache, alloc)

	// Re-anchor clean_cache against canon_root if lex_root was a symlink (e.g. /var -> /private/var on macOS).
	if !_is_strictly_within(clean_cache, canon_root) {
		if _is_strictly_within(clean_cache, lex_root) {
			suffix := clean_cache[len(lex_root):]
			rewritten, rw_err := strings.concatenate({canon_root, suffix}, alloc)
			if rw_err != .None {
				return "", .Alloc_Failed
			}
			delete(clean_cache, alloc)
			clean_cache = rewritten
		} else {
			return "", .Path_Escape
		}
	}

	if !_is_confined_in_root(canon_root, clean_cache, alloc) {
		return "", .Path_Escape
	}

	perf_dir, pd_err := filepath.join({clean_cache, PERF_STORE_SUBDIR}, alloc)
	if pd_err != .None {
		return "", .Alloc_Failed
	}
	defer delete(perf_dir, alloc)

	if !_is_confined_in_root(canon_root, perf_dir, alloc) {
		return "", .Path_Escape
	}

	if create_dirs {
		if !_mkdir_all_confined(canon_root, clean_cache, alloc) {
			return "", .Path_Escape
		}
		if !_write_gitignore_atomic(clean_cache, alloc) {
			return "", .IO_Error
		}
		if !_mkdir_all_confined(canon_root, perf_dir, alloc) {
			return "", .Path_Escape
		}
	}

	full_db, db_err := filepath.join({perf_dir, PERF_STORE_FILENAME}, alloc)
	if db_err != .None {
		return "", .Alloc_Failed
	}

	if !_is_confined_in_root(canon_root, full_db, alloc) {
		delete(full_db, alloc)
		return "", .Path_Escape
	}

	// Explicitly reject a symlink at the final sqlite file path itself.
	db_st: posix.stat_t
	if _lstat_path(full_db, &db_st, alloc) && posix.S_ISLNK(db_st.st_mode) {
		delete(full_db, alloc)
		return "", .Path_Escape
	}

	return full_db, .None
}

@(private = "file", require_results)
_read_user_version :: proc(db: ^sqlite.DB) -> (i64, bool) {
	stmt, _, rc := sqlite.prepare(db, "PRAGMA user_version;")
	if rc != .OK {
		return -1, false
	}
	defer _ = sqlite.finalize(&stmt)
	if sqlite.step(&stmt) != .ROW {
		return -1, false
	}
	return sqlite.column_int64(&stmt, 0), true
}

@(private = "file", require_results)
_open_perf_db :: proc(
	project_root: string,
	cache_dir: string,
	create_if_missing: bool,
	alloc: mem.Allocator,
) -> (
	db: sqlite.DB,
	err: Store_Error,
) {
	db_path, path_err := resolve_store_path(project_root, cache_dir, create_if_missing, alloc)
	if path_err != .None {
		return {}, path_err
	}
	defer delete(db_path, alloc)

	if !create_if_missing {
		st: posix.stat_t
		if !_lstat_path(db_path, &st, alloc) {
			return {}, .Not_Found
		}
	}

	flags := sqlite.Open_Flags{.Read_Write, .No_Follow, .Full_Mutex, .Ex_Res_Code}
	if create_if_missing {
		flags += {.Create}
	}
	opened, rc := sqlite.open(db_path, flags, alloc)
	if rc != .OK {
		return {}, .SQLite_Error
	}

	_ = sqlite.busy_timeout(&opened, 5000)

	// Check PRAGMA user_version BEFORE any DDL!
	ver, ver_ok := _read_user_version(&opened)
	if !ver_ok {
		_ = sqlite.close(&opened)
		return {}, .SQLite_Error
	}

	if ver == 0 {
		if !create_if_missing {
			_ = sqlite.close(&opened)
			return {}, .Schema_Mismatch
		}
		if sqlite.exec(&opened, "BEGIN IMMEDIATE;", alloc) != .OK {
			_ = sqlite.close(&opened)
			return {}, .SQLite_Error
		}
		ver2, ver2_ok := _read_user_version(&opened)
		if !ver2_ok {
			_ = sqlite.exec(&opened, "ROLLBACK;", alloc)
			_ = sqlite.close(&opened)
			return {}, .SQLite_Error
		}
		if ver2 == 0 {
			if sqlite.exec(&opened, _STORE_SCHEMA_DDL, alloc) != .OK {
				_ = sqlite.exec(&opened, "ROLLBACK;", alloc)
				_ = sqlite.close(&opened)
				return {}, .SQLite_Error
			}
		} else if ver2 != PERF_STORE_SCHEMA_VERSION {
			_ = sqlite.exec(&opened, "ROLLBACK;", alloc)
			_ = sqlite.close(&opened)
			return {}, .Schema_Mismatch
		}
		if sqlite.exec(&opened, "COMMIT;", alloc) != .OK {
			_ = sqlite.exec(&opened, "ROLLBACK;", alloc)
			_ = sqlite.close(&opened)
			return {}, .SQLite_Error
		}
	} else if ver != PERF_STORE_SCHEMA_VERSION {
		_ = sqlite.close(&opened)
		return {}, .Schema_Mismatch
	}

	// Enable WAL + FK + NORMAL sync after schema check.
	if sqlite.exec(&opened, "PRAGMA journal_mode = WAL; PRAGMA foreign_keys = ON; PRAGMA synchronous = NORMAL;", alloc) != .OK {
		_ = sqlite.close(&opened)
		return {}, .SQLite_Error
	}

	return opened, .None
}

// Pack `[]f64` as little-endian IEEE-754 bytes encoded as uppercase hex (for SQLite `unhex(?)`).
@(private = "file", require_results)
_encode_samples_le_hex :: proc(samples: []f64, alloc: mem.Allocator) -> (string, bool) {
	if len(samples) == 0 {
		return "", true
	}
	hex_chars := "0123456789ABCDEF"
	out, err := make([]u8, len(samples) * 16, alloc)
	if err != .None {
		return "", false
	}
	raw8: [8]u8 = ---
	pos := 0
	for v in samples {
		bits := transmute(u64)v
		endian.unchecked_put_u64le(raw8[:], bits)
		for b in raw8 {
			out[pos] = hex_chars[b >> 4]
			out[pos + 1] = hex_chars[b & 0x0F]
			pos += 2
		}
	}
	return string(out), true
}

// Unpack raw LE IEEE-754 bytes from a SQLite BLOB column into `[]f64`.
@(private = "file", require_results)
_decode_samples_le_blob :: proc(blob: []u8, alloc: mem.Allocator) -> ([]f64, bool) {
	if len(blob) == 0 {
		return nil, true
	}
	if len(blob) % 8 != 0 {
		return nil, false
	}
	count := len(blob) / 8
	out, err := make([]f64, count, alloc)
	if err != .None {
		return nil, false
	}
	for i in 0 ..< count {
		bits := endian.unchecked_get_u64le(blob[i * 8 : i * 8 + 8])
		out[i] = transmute(f64)bits
	}
	return out, true
}

// Save (or atomically replace) a named baseline and its benchmark records into SQLite.
@(require_results)
store_save_baseline :: proc(
	project_root: string,
	cache_dir: string,
	name: string,
	mode: string,
	git_sha: string,
	node_version: string,
	records: []Baseline_Record,
	alloc: mem.Allocator,
) -> Store_Error {
	if !is_valid_baseline_name(name) {
		return .Invalid_Name
	}

	db, open_err := _open_perf_db(project_root, cache_dir, true, alloc)
	if open_err != .None {
		return open_err
	}
	defer _ = sqlite.close(&db)

	if sqlite.exec(&db, "BEGIN IMMEDIATE;", alloc) != .OK {
		return .SQLite_Error
	}
	committed := false
	defer if !committed {
		_ = sqlite.exec(&db, "ROLLBACK;", alloc)
	}

	// Delete any existing baseline with the same name (cascades to bench_records).
	{
		del_stmt, _, rc := sqlite.prepare(&db, "DELETE FROM baselines WHERE name = ?1;")
		if rc != .OK {
			return .SQLite_Error
		}
		defer _ = sqlite.finalize(&del_stmt)
		if sqlite.bind_text(&del_stmt, 1, name) != .OK || sqlite.step(&del_stmt) != .DONE {
			return .SQLite_Error
		}
	}

	// Insert new baseline header.
	now_sec := time.to_unix_seconds(time.now())
	baseline_id: i64 = 0
	{
		ins_b, _, rc := sqlite.prepare(
			&db,
			"INSERT INTO baselines(name, mode, created_at, git_sha, node_version, meta_json) VALUES(?1, ?2, ?3, ?4, ?5, '{}');",
		)
		if rc != .OK {
			return .SQLite_Error
		}
		defer _ = sqlite.finalize(&ins_b)
		if sqlite.bind_text(&ins_b, 1, name) != .OK ||
		   sqlite.bind_text(&ins_b, 2, mode) != .OK ||
		   sqlite.bind_int64(&ins_b, 3, now_sec) != .OK ||
		   sqlite.bind_text(&ins_b, 4, git_sha) != .OK ||
		   sqlite.bind_text(&ins_b, 5, node_version) != .OK ||
		   sqlite.step(&ins_b) != .DONE {
			return .SQLite_Error
		}
		baseline_id = sqlite.last_insert_rowid(&db)
	}

	// Insert all benchmark records with raw LE IEEE-754 BLOB via `unhex(?)`.
	{
		ins_r, _, rc := sqlite.prepare(
			&db,
			`INSERT INTO bench_records(
				baseline_id, target, kind,
				p50_ns, p95_ns, p99_ns, mean_ns, cv_pct, ops_per_sec,
				alloc_bytes_per_op, gc_pct, leak_slope, leak_suspect,
				sample_count, samples_blob, hotspots_json, metrics_json
			) VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, unhex(?15), ?16, ?17);`,
		)
		if rc != .OK {
			return .SQLite_Error
		}
		defer _ = sqlite.finalize(&ins_r)

		for rec in records {
			hex_blob, hex_ok := _encode_samples_le_hex(rec.samples, alloc)
			if !hex_ok {
				return .Alloc_Failed
			}
			defer if len(hex_blob) > 0 {
				delete(hex_blob, alloc)
			}

			hot_json := rec.hotspots_json if len(rec.hotspots_json) > 0 else "[]"
			met_json := rec.metrics_json if len(rec.metrics_json) > 0 else "{}"

			_ = sqlite.reset(&ins_r)
			_ = sqlite.clear_bindings(&ins_r)
			if sqlite.bind_int64(&ins_r, 1, baseline_id) != .OK ||
			   sqlite.bind_text(&ins_r, 2, rec.target) != .OK ||
			   sqlite.bind_text(&ins_r, 3, rec.kind) != .OK ||
			   sqlite.bind_double(&ins_r, 4, rec.p50_ns) != .OK ||
			   sqlite.bind_double(&ins_r, 5, rec.p95_ns) != .OK ||
			   sqlite.bind_double(&ins_r, 6, rec.p99_ns) != .OK ||
			   sqlite.bind_double(&ins_r, 7, rec.mean_ns) != .OK ||
			   sqlite.bind_double(&ins_r, 8, rec.cv_pct) != .OK ||
			   sqlite.bind_double(&ins_r, 9, rec.ops_per_sec) != .OK ||
			   sqlite.bind_double(&ins_r, 10, rec.alloc_bytes_per_op) != .OK ||
			   sqlite.bind_double(&ins_r, 11, rec.gc_pct) != .OK ||
			   sqlite.bind_double(&ins_r, 12, rec.leak_slope) != .OK ||
			   sqlite.bind_int64(&ins_r, 13, 1 if rec.leak_suspect else 0) != .OK ||
			   sqlite.bind_int64(&ins_r, 14, i64(len(rec.samples))) != .OK ||
			   sqlite.bind_text(&ins_r, 15, hex_blob) != .OK ||
			   sqlite.bind_text(&ins_r, 16, hot_json) != .OK ||
			   sqlite.bind_text(&ins_r, 17, met_json) != .OK ||
			   sqlite.step(&ins_r) != .DONE {
				return .SQLite_Error
			}
		}
	}

	if sqlite.exec(&db, "COMMIT;", alloc) != .OK {
		return .SQLite_Error
	}
	committed = true
	return .None
}

// Load a named baseline and all its stored benchmark records (including decoded LE f64 samples).
@(require_results)
store_load_baseline :: proc(
	project_root: string,
	cache_dir: string,
	name: string,
	alloc: mem.Allocator,
) -> (
	snap: Baseline_Snapshot,
	err: Store_Error,
) {
	if !is_valid_baseline_name(name) {
		return {}, .Invalid_Name
	}

	db, open_err := _open_perf_db(project_root, cache_dir, false, alloc)
	if open_err != .None {
		return {}, open_err
	}
	defer _ = sqlite.close(&db)

	info: Baseline_Info
	{
		q, _, rc := sqlite.prepare(
			&db,
			"SELECT id, name, mode, created_at, git_sha, node_version FROM baselines WHERE name = ?1;",
		)
		if rc != .OK {
			return {}, .SQLite_Error
		}
		defer _ = sqlite.finalize(&q)
		if sqlite.bind_text(&q, 1, name) != .OK {
			return {}, .SQLite_Error
		}
		step_rc := sqlite.step(&q)
		if step_rc == .DONE {
			return {}, .Not_Found
		}
		if step_rc != .ROW {
			return {}, .SQLite_Error
		}
		info.id = sqlite.column_int64(&q, 0)
		info.name, _ = strings.clone(sqlite.column_text(&q, 1), alloc)
		info.mode, _ = strings.clone(sqlite.column_text(&q, 2), alloc)
		info.created_at = sqlite.column_int64(&q, 3)
		info.git_sha, _ = strings.clone(sqlite.column_text(&q, 4), alloc)
		info.node_version, _ = strings.clone(sqlite.column_text(&q, 5), alloc)
	}

	recs_dyn, rerr := make([dynamic]Baseline_Record, 0, 16, alloc)
	if rerr != .None {
		baseline_info_destroy(&info, alloc)
		return {}, .Alloc_Failed
	}

	{
		qr, _, rc := sqlite.prepare(
			&db,
			`SELECT target, kind, p50_ns, p95_ns, p99_ns, mean_ns, cv_pct, ops_per_sec,
			        alloc_bytes_per_op, gc_pct, leak_slope, leak_suspect,
			        samples_blob, hotspots_json, metrics_json
			 FROM bench_records
			 WHERE baseline_id = ?1
			 ORDER BY target ASC;`,
		)
		if rc != .OK {
			delete(recs_dyn)
			baseline_info_destroy(&info, alloc)
			return {}, .SQLite_Error
		}
		defer _ = sqlite.finalize(&qr)
		if sqlite.bind_int64(&qr, 1, info.id) != .OK {
			delete(recs_dyn)
			baseline_info_destroy(&info, alloc)
			return {}, .SQLite_Error
		}

		for {
			step_rc := sqlite.step(&qr)
			if step_rc == .DONE {
				break
			}
			if step_rc != .ROW {
				for &r in recs_dyn {
					baseline_record_destroy(&r, alloc)
				}
				delete(recs_dyn)
				baseline_info_destroy(&info, alloc)
				return {}, .SQLite_Error
			}

			raw_blob := sqlite.column_blob(&qr, 12)
			decoded_samples, dec_ok := _decode_samples_le_blob(raw_blob, alloc)
			if !dec_ok {
				for &r in recs_dyn {
					baseline_record_destroy(&r, alloc)
				}
				delete(recs_dyn)
				baseline_info_destroy(&info, alloc)
				return {}, .SQLite_Error
			}

			rec := Baseline_Record{
				target             = strings.clone(sqlite.column_text(&qr, 0), alloc),
				kind               = strings.clone(sqlite.column_text(&qr, 1), alloc),
				p50_ns             = sqlite.column_double(&qr, 2),
				p95_ns             = sqlite.column_double(&qr, 3),
				p99_ns             = sqlite.column_double(&qr, 4),
				mean_ns            = sqlite.column_double(&qr, 5),
				cv_pct             = sqlite.column_double(&qr, 6),
				ops_per_sec        = sqlite.column_double(&qr, 7),
				alloc_bytes_per_op = sqlite.column_double(&qr, 8),
				gc_pct             = sqlite.column_double(&qr, 9),
				leak_slope         = sqlite.column_double(&qr, 10),
				leak_suspect       = sqlite.column_int64(&qr, 11) != 0,
				samples            = decoded_samples,
				hotspots_json      = strings.clone(sqlite.column_text(&qr, 13), alloc),
				metrics_json       = strings.clone(sqlite.column_text(&qr, 14), alloc),
			}
			if _, aerr := append(&recs_dyn, rec); aerr != .None {
				baseline_record_destroy(&rec, alloc)
				for &r in recs_dyn {
					baseline_record_destroy(&r, alloc)
				}
				delete(recs_dyn)
				baseline_info_destroy(&info, alloc)
				return {}, .Alloc_Failed
			}
		}
	}

	info.record_count = len(recs_dyn)
	return Baseline_Snapshot{
		info      = info,
		records   = recs_dyn[:],
		allocator = alloc,
	}, .None
}

// List all saved baselines ordered by most recent first. Returns empty slice when DB does not exist yet.
@(require_results)
store_list_baselines :: proc(
	project_root: string,
	cache_dir: string,
	alloc: mem.Allocator,
) -> (
	list: []Baseline_Info,
	err: Store_Error,
) {
	db, open_err := _open_perf_db(project_root, cache_dir, false, alloc)
	if open_err == .Not_Found {
		return nil, .None
	}
	if open_err != .None {
		return nil, open_err
	}
	defer _ = sqlite.close(&db)

	q, _, rc := sqlite.prepare(
		&db,
		`SELECT b.id, b.name, b.mode, b.created_at, b.git_sha, b.node_version,
		        (SELECT COUNT(*) FROM bench_records r WHERE r.baseline_id = b.id)
		 FROM baselines b
		 ORDER BY b.created_at DESC, b.name ASC;`,
	)
	if rc != .OK {
		return nil, .SQLite_Error
	}
	defer _ = sqlite.finalize(&q)

	out, merr := make([dynamic]Baseline_Info, 0, 8, alloc)
	if merr != .None {
		return nil, .Alloc_Failed
	}

	for {
		step_rc := sqlite.step(&q)
		if step_rc == .DONE {
			break
		}
		if step_rc != .ROW {
			baseline_info_slice_destroy(out[:], alloc)
			return nil, .SQLite_Error
		}
		item := Baseline_Info{
			id           = sqlite.column_int64(&q, 0),
			name         = strings.clone(sqlite.column_text(&q, 1), alloc),
			mode         = strings.clone(sqlite.column_text(&q, 2), alloc),
			created_at   = sqlite.column_int64(&q, 3),
			git_sha      = strings.clone(sqlite.column_text(&q, 4), alloc),
			node_version = strings.clone(sqlite.column_text(&q, 5), alloc),
			record_count = int(sqlite.column_int64(&q, 6)),
		}
		if _, aerr := append(&out, item); aerr != .None {
			baseline_info_destroy(&item, alloc)
			baseline_info_slice_destroy(out[:], alloc)
			return nil, .Alloc_Failed
		}
	}

	return out[:], .None
}

// Delete a named baseline (and its records via ON DELETE CASCADE).
// Returns `.Not_Found` if no baseline with that name exists.
@(require_results)
store_delete_baseline :: proc(
	project_root: string,
	cache_dir: string,
	name: string,
	alloc: mem.Allocator,
) -> Store_Error {
	if !is_valid_baseline_name(name) {
		return .Invalid_Name
	}

	db, open_err := _open_perf_db(project_root, cache_dir, false, alloc)
	if open_err != .None {
		return open_err
	}
	defer _ = sqlite.close(&db)

	stmt, _, rc := sqlite.prepare(&db, "DELETE FROM baselines WHERE name = ?1;")
	if rc != .OK {
		return .SQLite_Error
	}
	defer _ = sqlite.finalize(&stmt)

	if sqlite.bind_text(&stmt, 1, name) != .OK || sqlite.step(&stmt) != .DONE {
		return .SQLite_Error
	}
	if sqlite.changes(&db) == 0 {
		return .Not_Found
	}
	return .None
}

// Compare current benchmark records against a loaded baseline snapshot using Mann-Whitney U.
@(require_results)
compare_against_baseline :: proc(
	base: ^Baseline_Snapshot,
	curr_records: []Baseline_Record,
	threshold_pct: f64,
	alloc: mem.Allocator,
) -> Compare_Report {
	if base == nil {
		return {}
	}
	base_map, merr := make(map[string]^Baseline_Record, max(8, len(base.records) * 2), alloc)
	if merr != .None {
		return {}
	}
	defer delete(base_map)

	for &rec in base.records {
		base_map[rec.target] = &rec
	}

	entries, eerr := make([]Compare_Entry, len(curr_records), alloc)
	if eerr != .None {
		return {}
	}

	regressions := 0
	improvements := 0
	noise_count := 0

	for curr, i in curr_records {
		t_clone, _ := strings.clone(curr.target, alloc)
		k_clone, _ := strings.clone(curr.kind, alloc)
		if b_rec, found := base_map[curr.target]; found && b_rec != nil {
			mwu := mann_whitney_u(b_rec.samples, curr.samples, threshold_pct, alloc)
			switch mwu.verdict {
			case .Slower:
				regressions += 1
			case .Faster:
				improvements += 1
			case .Noise, .Insufficient_Data:
				noise_count += 1
			}
			entries[i] = Compare_Entry{
				target         = t_clone,
				kind           = k_clone,
				mwu            = mwu,
				base_alloc_bop = b_rec.alloc_bytes_per_op,
				curr_alloc_bop = curr.alloc_bytes_per_op,
				base_gc_pct    = b_rec.gc_pct,
				curr_gc_pct    = curr.gc_pct,
			}
		} else {
			noise_count += 1
			entries[i] = Compare_Entry{
				target = t_clone,
				kind   = k_clone,
				mwu    = MWU_Result{
					curr_p50 = curr.p50_ns,
					p_value  = 1.0,
				},
				curr_alloc_bop  = curr.alloc_bytes_per_op,
				curr_gc_pct     = curr.gc_pct,
				missing_in_base = true,
			}
		}
	}

	name_clone, _ := strings.clone(base.info.name, alloc)
	return Compare_Report{
		baseline_name = name_clone,
		threshold_pct = threshold_pct,
		entries       = entries,
		regressions   = regressions,
		improvements  = improvements,
		noise_count   = noise_count,
		allocator     = alloc,
	}
}
