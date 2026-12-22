#+vet explicit-allocators
package mimir_map

import "core:mem"
import "core:os"
import sqlite "mimir_sqlite:."

// Hardened SQLite DDL (schema_version = 1, Red-Team B8 & B10 compliant).
// - External-content FTS5 (`content='symbols', content_rowid='id'`) synced via
//   AFTER INSERT / AFTER DELETE / AFTER UPDATE OF search_tokens triggers.
// - All mandatory FK & query indexes created upfront.
SCHEMA_DDL :: `
PRAGMA foreign_keys = ON;
PRAGMA user_version = 1;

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
	is_async            INTEGER NOT NULL DEFAULT 0,
	is_default          INTEGER NOT NULL DEFAULT 0,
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

// Ensures `<cache_dir>` exists and writes `<cache_dir>/.gitignore` with exact `"*\n"`
// if absent. NEVER writes to project root or `.git`.
@(require_results)
ensure_cache_dir_and_gitignore :: proc(cache_dir: string, alloc: mem.Allocator) -> bool {
	if len(cache_dir) == 0 {
		return false
	}
	if !os.is_directory(cache_dir) {
		created := false
		for _ in 0 ..< 8 {
			if err := os.make_directory_all(cache_dir); err == nil || os.is_directory(cache_dir) {
				created = true
				break
			}
		}
		if !created {
			return false
		}
	}

	gi_path, ok := _join_path_alloc(cache_dir, ".gitignore", alloc)
	if !ok {
		return false
	}
	defer delete(gi_path, alloc)

	if !os.exists(gi_path) {
		if werr := os.write_entire_file(gi_path, "*\n"); werr != nil {
			if !os.exists(gi_path) {
				return false
			}
		}
	}
	return _dir_is_writable(cache_dir, alloc)
}

// Ensures root `<cache_dir>` + `<cache_dir>/.gitignore` ("*\n") AND `<cache_dir>/map` exist and are writable.
@(require_results)
ensure_map_cache_dirs :: proc(cache_dir: string, map_dir: string, alloc: mem.Allocator) -> bool {
	if !ensure_cache_dir_and_gitignore(cache_dir, alloc) {
		return false
	}
	if len(map_dir) == 0 {
		return false
	}
	if !os.is_directory(map_dir) {
		created := false
		for _ in 0 ..< 8 {
			if err := os.make_directory_all(map_dir); err == nil || os.is_directory(map_dir) {
				created = true
				break
			}
		}
		if !created {
			return false
		}
	}
	return _dir_is_writable(map_dir, alloc)
}
