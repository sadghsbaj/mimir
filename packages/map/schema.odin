#+vet explicit-allocators
package mimir_map

import "core:c"
import "core:crypto"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sys/posix"
import sqlite "mimir_sqlite:."

// Hardened SQLite DDL (schema_version = 2, Red-Team B8 & B10 compliant).
// - External-content FTS5 (`content='symbols', content_rowid='id'`) synced via
//   AFTER INSERT / AFTER DELETE / AFTER UPDATE OF search_tokens triggers.
// - All mandatory FK & query indexes created upfront.
SCHEMA_DDL :: `
PRAGMA foreign_keys = ON;
PRAGMA user_version = 2;

CREATE TABLE meta (
	key   TEXT PRIMARY KEY,
	value TEXT NOT NULL
);

CREATE TABLE manifests (
	rel_path     TEXT PRIMARY KEY,
	kind         TEXT NOT NULL,
	size_bytes   INTEGER NOT NULL,
	mtime_ns     INTEGER NOT NULL,
	ctime_ns     INTEGER NOT NULL,
	content_hash INTEGER NOT NULL
);

CREATE TABLE files (
	id                 INTEGER PRIMARY KEY,
	rel_path           TEXT NOT NULL UNIQUE,
	dir_path           TEXT NOT NULL,
	language           TEXT NOT NULL,
	size_bytes         INTEGER NOT NULL,
	mtime_ns           INTEGER NOT NULL,
	ctime_ns           INTEGER NOT NULL,
	dev                INTEGER NOT NULL,
	ino                INTEGER NOT NULL,
	content_hash       INTEGER NOT NULL,
	export_hash        INTEGER NOT NULL DEFAULT 0,
	line_count         INTEGER NOT NULL DEFAULT 0,
	parse_errors       INTEGER NOT NULL DEFAULT 0,
	has_dynamic_import INTEGER NOT NULL DEFAULT 0,
	is_entry           INTEGER NOT NULL DEFAULT 0,
	is_test            INTEGER NOT NULL DEFAULT 0,
	skipped_reason     TEXT NOT NULL DEFAULT ''
);

CREATE TABLE symbols (
	id                  INTEGER PRIMARY KEY,
	file_id             INTEGER NOT NULL REFERENCES files(id) ON DELETE CASCADE,
	symbol_key          TEXT NOT NULL,
	name                TEXT NOT NULL,
	qualname            TEXT NOT NULL,
	kind                TEXT NOT NULL,
	visibility          TEXT NOT NULL,
	ns                  TEXT NOT NULL DEFAULT 'value' CHECK (ns IN ('value','type','any')),
	export_name         TEXT,
	parent_id           INTEGER REFERENCES symbols(id) ON DELETE SET NULL,
	canonical_symbol_id INTEGER REFERENCES symbols(id) ON DELETE SET NULL,
	start_line          INTEGER NOT NULL,
	start_col           INTEGER NOT NULL,
	end_line            INTEGER NOT NULL,
	end_col             INTEGER NOT NULL,
	byte_start          INTEGER NOT NULL,
	byte_end            INTEGER NOT NULL,
	signature           TEXT NOT NULL DEFAULT '',
	doc                 TEXT NOT NULL DEFAULT '',
	search_tokens       TEXT NOT NULL DEFAULT '',
	is_async              INTEGER NOT NULL DEFAULT 0,
	is_default            INTEGER NOT NULL DEFAULT 0,
	cognitive_complexity  INTEGER NOT NULL DEFAULT 0,
	cyclomatic_complexity INTEGER NOT NULL DEFAULT 0,
	max_nesting           INTEGER NOT NULL DEFAULT 0,
	param_count           INTEGER NOT NULL DEFAULT 0,
	UNIQUE(file_id, symbol_key)
);

CREATE TABLE edges (
	id            INTEGER PRIMARY KEY,
	src_file_id   INTEGER NOT NULL REFERENCES files(id) ON DELETE CASCADE,
	dst_file_id   INTEGER REFERENCES files(id) ON DELETE SET NULL,
	kind          TEXT NOT NULL,
	specifier     TEXT NOT NULL,
	imported_name TEXT NOT NULL DEFAULT '',
	exported_name TEXT NOT NULL DEFAULT '',
	target_kind   TEXT NOT NULL DEFAULT 'unresolved'
		CHECK (target_kind IN ('workspace_file','external_pkg','node_builtin','virtual','asset','unresolved','dynamic')),
	is_type_only  INTEGER NOT NULL DEFAULT 0,
	line          INTEGER NOT NULL DEFAULT 1,
	col           INTEGER NOT NULL DEFAULT 1
);

CREATE TABLE refs (
	id            INTEGER PRIMARY KEY,
	src_file_id   INTEGER NOT NULL REFERENCES files(id) ON DELETE CASCADE,
	src_symbol_id INTEGER REFERENCES symbols(id) ON DELETE CASCADE,
	dst_symbol_id INTEGER REFERENCES symbols(id) ON DELETE SET NULL,
	edge_id       INTEGER REFERENCES edges(id) ON DELETE SET NULL,
	target_name   TEXT NOT NULL DEFAULT '',
	target_ns     TEXT NOT NULL DEFAULT 'any' CHECK (target_ns IN ('value','type','any')),
	kind          TEXT NOT NULL,
	confidence    TEXT NOT NULL DEFAULT 'exact' CHECK (confidence IN ('exact','heuristic')),
	line          INTEGER NOT NULL DEFAULT 1,
	col           INTEGER NOT NULL DEFAULT 1
);

CREATE VIRTUAL TABLE fts_symbols USING fts5(
	search_tokens,
	content='symbols',
	content_rowid='id',
	tokenize='unicode61 tokenchars ''_$'''
);

CREATE TRIGGER symbols_ai AFTER INSERT ON symbols BEGIN
	INSERT INTO fts_symbols(rowid, search_tokens) VALUES (new.id, new.search_tokens);
END;

CREATE TRIGGER symbols_ad AFTER DELETE ON symbols BEGIN
	INSERT INTO fts_symbols(fts_symbols, rowid, search_tokens) VALUES ('delete', old.id, old.search_tokens);
END;

CREATE TRIGGER symbols_au AFTER UPDATE OF search_tokens ON symbols BEGIN
	INSERT INTO fts_symbols(fts_symbols, rowid, search_tokens) VALUES ('delete', old.id, old.search_tokens);
	INSERT INTO fts_symbols(rowid, search_tokens) VALUES (new.id, new.search_tokens);
END;

CREATE INDEX idx_files_dir_path ON files(dir_path);
CREATE INDEX idx_files_language ON files(language);

CREATE INDEX idx_symbols_file_id ON symbols(file_id);
CREATE INDEX idx_symbols_file_loc ON symbols(file_id, start_line, start_col);
CREATE INDEX idx_symbols_name ON symbols(name);
CREATE INDEX idx_symbols_name_nocase ON symbols(name COLLATE NOCASE);
CREATE INDEX idx_symbols_file_export ON symbols(file_id, export_name) WHERE export_name IS NOT NULL;
CREATE INDEX idx_symbols_canonical ON symbols(canonical_symbol_id) WHERE canonical_symbol_id IS NOT NULL;
CREATE INDEX idx_symbols_parent ON symbols(parent_id) WHERE parent_id IS NOT NULL;
CREATE INDEX idx_symbols_cognitive ON symbols(cognitive_complexity DESC, cyclomatic_complexity DESC) WHERE cyclomatic_complexity > 0;

CREATE INDEX idx_edges_src_file ON edges(src_file_id);
CREATE INDEX idx_edges_dst_file ON edges(dst_file_id) WHERE dst_file_id IS NOT NULL;
CREATE INDEX idx_edges_unresolved ON edges(src_file_id) WHERE dst_file_id IS NULL;
CREATE INDEX idx_edges_glob ON edges(src_file_id) WHERE kind = 'glob_import';

CREATE INDEX idx_refs_src_symbol ON refs(src_symbol_id) WHERE src_symbol_id IS NOT NULL;
CREATE INDEX idx_refs_dst_symbol ON refs(dst_symbol_id, confidence) WHERE dst_symbol_id IS NOT NULL;
CREATE INDEX idx_refs_src_file ON refs(src_file_id);
CREATE INDEX idx_refs_edge ON refs(edge_id) WHERE edge_id IS NOT NULL;
CREATE INDEX idx_refs_heuristic ON refs(target_name, confidence) WHERE confidence = 'heuristic';
`

// Applies the complete v1 schema to a newly created SQLite database.
@(private = "package", require_results)
_init_schema :: proc(db: ^sqlite.DB, alloc: mem.Allocator) -> sqlite.Result_Code {
	return sqlite.exec(db, SCHEMA_DDL, alloc)
}

// Configures required runtime pragmas on every RW connection (Red-Team B1/I4).
@(private = "package", require_results)
_configure_rw_connection :: proc(db: ^sqlite.DB, alloc: mem.Allocator) -> sqlite.Result_Code {
	_ = sqlite.busy_timeout(db, 5000)
	return sqlite.exec(db, "PRAGMA foreign_keys = ON; PRAGMA synchronous = NORMAL;", alloc)
}

// Reads `PRAGMA user_version` from `db`. Returns `(-1, false)` on error.
@(private = "package", require_results)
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
_schema_mkdir_all_concurrent :: proc(dir: string) -> bool {
	if len(dir) == 0 {
		return false
	}
	if os.is_directory(dir) {
		return true
	}
	attempts := 8
	for i in 0 ..< len(dir) {
		if dir[i] == '/' || dir[i] == '\\' {
			attempts += 1
		}
	}
	for _ in 0 ..< attempts {
		err := os.make_directory_all(dir)
		if err == nil || os.is_directory(dir) {
			return true
		}
		if err != .Exist {
			return false
		}
		if os.exists(dir) && !os.is_directory(dir) {
			return false
		}
	}
	return os.is_directory(dir)
}

@(private = "file", require_results)
_schema_resolve_realpath :: proc(p: string, alloc: mem.Allocator) -> (string, bool) {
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
_schema_is_symlink_lstat :: proc(p: string, alloc: mem.Allocator) -> bool {
	pc, err := strings.clone_to_cstring(p, alloc)
	if err != .None {
		return false
	}
	defer delete(pc, alloc)
	st: posix.stat_t
	if posix.lstat(pc, &st) != .OK {
		return false
	}
	return posix.S_ISLNK(st.st_mode)
}

@(private = "file", require_results)
_schema_is_strictly_within :: proc "contextless" (cand, root: string) -> bool {
	if len(root) == 0 || len(cand) <= len(root) {
		return false
	}
	if root == "/" {
		return cand[0] == '/' && len(cand) > 1
	}
	return cand[:len(root)] == root && cand[len(root)] == '/'
}

@(private = "file", require_results)
_schema_is_within_or_eq :: proc "contextless" (cand, root: string) -> bool {
	return cand == root || _schema_is_strictly_within(cand, root)
}

@(private = "file", require_results)
_schema_lexical_abs_clean :: proc(p: string, alloc: mem.Allocator) -> (string, bool) {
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

@(private = "file", require_results)
_schema_is_confined_in_root :: proc(root: string, candidate: string, alloc: mem.Allocator) -> bool {
	if len(root) == 0 || len(candidate) == 0 {
		return false
	}
	lex_root, lr_ok := _schema_lexical_abs_clean(root, alloc)
	if !lr_ok {
		return false
	}
	defer delete(lex_root, alloc)

	canon_root := lex_root
	owns_canon := false
	if rp, ok := _schema_resolve_realpath(lex_root, alloc); ok {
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

	lex_cand, lc_ok := _schema_lexical_abs_clean(joined, alloc)
	if !lc_ok {
		return false
	}
	defer delete(lex_cand, alloc)

	if !_schema_is_strictly_within(lex_cand, canon_root) {
		if _schema_is_strictly_within(lex_cand, lex_root) {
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

	if _schema_is_symlink_lstat(lex_cand, alloc) {
		rp, ok := _schema_resolve_realpath(lex_cand, alloc)
		if !ok {
			return false
		}
		defer delete(rp, alloc)
		return _schema_is_strictly_within(rp, canon_root)
	}

	if rp, ok := _schema_resolve_realpath(lex_cand, alloc); ok {
		defer delete(rp, alloc)
		return _schema_is_strictly_within(rp, canon_root)
	}

	probe := lex_cand
	for len(probe) > len(canon_root) {
		parent := filepath.dir(probe)
		if parent == probe || len(parent) == 0 || !_schema_is_strictly_within(parent, canon_root) {
			break
		}
		if _schema_is_symlink_lstat(parent, alloc) {
			rp, ok := _schema_resolve_realpath(parent, alloc)
			if !ok {
				return false
			}
			within := _schema_is_within_or_eq(rp, canon_root)
			delete(rp, alloc)
			return within
		}
		if rp, ok := _schema_resolve_realpath(parent, alloc); ok {
			within := !owns_canon || _schema_is_within_or_eq(rp, canon_root)
			delete(rp, alloc)
			return within
		}
		probe = parent
	}
	return true
}

@(private = "file", require_results)
_schema_has_escaping_or_dangling_symlink :: proc(path: string, alloc: mem.Allocator) -> bool {
	if len(path) == 0 {
		return true
	}
	cur, ok := _schema_lexical_abs_clean(path, alloc)
	if !ok {
		return true
	}
	defer delete(cur, alloc)

	probe := cur
	for len(probe) > 1 {
		if _schema_is_symlink_lstat(probe, alloc) {
			rp, rok := _schema_resolve_realpath(probe, alloc)
			if !rok {
				return true
			}
			defer delete(rp, alloc)
			parent := filepath.dir(probe)
			prp, pok := _schema_resolve_realpath(parent, alloc)
			if !pok {
				return true
			}
			defer delete(prp, alloc)
			if !_schema_is_within_or_eq(rp, prp) {
				return true
			}
		}
		parent := filepath.dir(probe)
		if parent == probe || len(parent) == 0 {
			break
		}
		probe = parent
	}
	return false
}

@(private = "file", require_results)
_schema_write_gitignore_atomic :: proc(cache_dir: string, alloc: mem.Allocator) -> bool {
	gi_path, ok := _join_path_alloc(cache_dir, ".gitignore", alloc)
	if !ok {
		return false
	}
	defer delete(gi_path, alloc)
	if os.exists(gi_path) {
		return true
	}

	payload := transmute([]u8)string("*\n")
	pid := os.get_pid()
	for _ in 0 ..< 8 {
		rnd: [8]u8
		crypto.rand_bytes(rnd[:])
		tag := u64(rnd[0]) | (u64(rnd[1]) << 8) | (u64(rnd[2]) << 16) | (u64(rnd[3]) << 24) |
			(u64(rnd[4]) << 32) | (u64(rnd[5]) << 40) | (u64(rnd[6]) << 48) | (u64(rnd[7]) << 56)

		tmp_path := fmt.aprintf("%s.tmp.%d.%016x", gi_path, pid, tag, allocator = alloc)
		tmp_c, tcerr := strings.clone_to_cstring(tmp_path, alloc)
		if tcerr != .None {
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
			return os.exists(gi_path)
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
			return os.exists(gi_path)
		}

		if rerr := os.rename(tmp_path, gi_path); rerr != nil {
			_ = posix.unlink(tmp_c)
			delete(tmp_c, alloc)
			delete(tmp_path, alloc)
			return os.exists(gi_path)
		}
		delete(tmp_c, alloc)
		delete(tmp_path, alloc)
		return true
	}
	return os.exists(gi_path)
}

// Ensures `<cache_dir>` exists and writes `<cache_dir>/.gitignore` with exact `"*\n"`
// if absent. NEVER writes to project root or `.git`, and fails closed on symlink escape.
@(require_results)
ensure_cache_dir_and_gitignore :: proc(
	cache_dir: string,
	alloc: mem.Allocator,
	project_root: string = "",
) -> bool {
	if len(cache_dir) == 0 {
		return false
	}
	if len(project_root) > 0 {
		if !_schema_is_confined_in_root(project_root, cache_dir, alloc) {
			return false
		}
	} else if _schema_has_escaping_or_dangling_symlink(cache_dir, alloc) {
		return false
	}
	if !_schema_mkdir_all_concurrent(cache_dir) {
		return false
	}
	if !_schema_write_gitignore_atomic(cache_dir, alloc) {
		return false
	}
	return _dir_is_writable(cache_dir, alloc)
}

// Ensures root `<cache_dir>` + `<cache_dir>/.gitignore` ("*\n") AND `<cache_dir>/map` exist and are writable.
@(require_results)
ensure_map_cache_dirs :: proc(
	cache_dir: string,
	map_dir: string,
	alloc: mem.Allocator,
	project_root: string = "",
) -> bool {
	if !ensure_cache_dir_and_gitignore(cache_dir, alloc, project_root) {
		return false
	}
	if len(map_dir) == 0 {
		return false
	}
	if !_schema_is_confined_in_root(cache_dir, map_dir, alloc) {
		return false
	}
	if !_schema_mkdir_all_concurrent(map_dir) {
		return false
	}
	return _dir_is_writable(map_dir, alloc)
}
