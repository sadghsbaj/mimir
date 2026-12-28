#+vet explicit-allocators
package test_mutate

import "base:intrinsics"
import "core:c"
import "core:crypto"
import "core:fmt"
import "core:hash/xxhash"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sys/posix"
import "core:time"
import sqlite "mimir_sqlite:."
import test_core "mimir_test:core"

@(private = "file")
_g_cache_probe_seq: u64 = 0

MUTATE_CACHE_DB_FILENAME  :: "mutate.v1.sqlite"
MUTATE_CACHE_SCHEMA_VER   :: i64(1)
MUTATE_CACHE_MAX_ENTRIES  :: i64(50_000)

@(private = "file")
_MAP_SCHEMA_VER :: i64(2)

@(private = "file")
_MUTATE_CACHE_DDL :: `
PRAGMA user_version = 1;
CREATE TABLE IF NOT EXISTS mutant_cache (
	mutant_hash       INTEGER NOT NULL,
	env_hash          INTEGER NOT NULL,
	test_closure_hash INTEGER NOT NULL,
	status            INTEGER NOT NULL,
	killing_test      TEXT NOT NULL DEFAULT '',
	duration_ms       INTEGER NOT NULL DEFAULT 0,
	updated_at        INTEGER NOT NULL,
	PRIMARY KEY (mutant_hash, env_hash, test_closure_hash)
);
CREATE INDEX IF NOT EXISTS idx_mutant_cache_updated ON mutant_cache(updated_at ASC);
`

// Cached mutation execution outcome retrieved from `<cache_dir>/mutate/mutate.v1.sqlite`.
Cache_Entry :: struct {
	status:       Mutant_Status,
	killing_test: string,
	duration_ms:  i64,
}

MUTATE_CACHE_SUBDIR :: "mutate"
MAP_CACHE_SUBDIR    :: "map"

// Incremental SQLite mutation cache handle. Degrades gracefully to read-only or disabled
// when the cache directory is unwritable so read-only CI/containers never fail.
Mutate_Cache :: struct {
	db:          sqlite.DB,
	db_path:     string,
	writable:    bool,
	opened:      bool,
	max_entries: i64,
	_alloc:      mem.Allocator,
}

// Opens (or initializes) `<cache_dir>/mutate/mutate.v1.sqlite`.
// - Ensures root `<cache_dir>/.gitignore` contains `"*\n"`.
// - Degrades gracefully to read-only or disabled if `<cache_dir>` or `<cache_dir>/mutate` is read-only.
@(require_results)
mutate_cache_open :: proc(
	cache_dir: string,
	project_root: string,
	alloc: mem.Allocator,
	max_entries: i64 = MUTATE_CACHE_MAX_ENTRIES,
) -> (
	c: Mutate_Cache,
) {
	c._alloc = alloc
	c.max_entries = max_entries if max_entries > 0 else MUTATE_CACHE_MAX_ENTRIES

	eff_dir := cache_dir
	owned_dir := false
	if len(eff_dir) == 0 && len(project_root) > 0 {
		if j, ok := _join_path_alloc(project_root, ".mimir/cache", alloc); ok {
			eff_dir = j
			owned_dir = true
		}
	}
	defer if owned_dir {
		delete(eff_dir, alloc)
	}
	if len(eff_dir) == 0 {
		return c
	}

	// Fail closed if `cache_dir` escapes `project_root` via symlink or contains a dangling/escaping symlink.
	if len(project_root) > 0 {
		if !_cache_is_confined_in_root(project_root, eff_dir, alloc) {
			return c
		}
	} else if _cache_has_escaping_or_dangling_symlink(eff_dir, alloc) {
		return c
	}

	root_writable := _ensure_dir_and_gitignore(eff_dir, alloc)

	mutate_dir, md_ok := _join_path_alloc(eff_dir, MUTATE_CACHE_SUBDIR, alloc)
	if !md_ok {
		return c
	}
	defer delete(mutate_dir, alloc)

	if !_cache_is_confined_in_root(eff_dir, mutate_dir, alloc) {
		return c
	}

	dir_writable := root_writable && _ensure_dir_writable(mutate_dir, alloc)

	db_path, dp_ok := _join_path_alloc(mutate_dir, MUTATE_CACHE_DB_FILENAME, alloc)
	if !dp_ok {
		return c
	}

	if dir_writable {
		rw_flags := sqlite.Open_Flags{.Read_Write, .Create, .No_Follow, .Full_Mutex, .Ex_Res_Code}
		db, rc := sqlite.open(db_path, rw_flags, alloc)
		if rc == .OK {
			_ = sqlite.busy_timeout(&db, 5000)
			// P2-5: Check existing `PRAGMA user_version` BEFORE setting schema version / DDL.
			existing_ver, ver_rc := _probe_user_version(&db)
			if ver_rc == .OK && existing_ver != 0 && existing_ver != MUTATE_CACHE_SCHEMA_VER {
				_ = sqlite.close(&db)
				delete(db_path, alloc)
				return c
			}
			_ = sqlite.exec(&db, "PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL;", alloc)
			if sqlite.exec(&db, _MUTATE_CACHE_DDL, alloc) == .OK {
				c.db = db
				c.db_path = db_path
				c.writable = true
				c.opened = true
				return c
			}
			_ = sqlite.close(&db)
		}
	}

	// Graceful read-only fallback when cache dir is read-only but an existing DB is present.
	if os.is_file(db_path) {
		if ro_db, ro_ok := _open_sqlite_readonly_safe(db_path, MUTATE_CACHE_SCHEMA_VER, alloc); ro_ok {
			c.db = ro_db
			c.db_path = db_path
			c.writable = false
			c.opened = true
			return c
		}
	}

	delete(db_path, alloc)
	return c
}

mutate_cache_close :: proc(c: ^Mutate_Cache) {
	if c == nil {
		return
	}
	if c.opened && c.db.raw != nil {
		_ = sqlite.close(&c.db)
	}
	if len(c.db_path) > 0 && c._alloc.procedure != nil {
		delete(c.db_path, c._alloc)
	}
	c^ = {}
}

// Looks up a cached mutant result by `(mutant_hash, env_hash, test_closure_hash)`.
// Clones `killing_test` onto `alloc` when found.
@(require_results)
mutate_cache_get :: proc(
	c: ^Mutate_Cache,
	mutant_hash: u64,
	env_hash: u64,
	test_closure_hash: u64,
	alloc: mem.Allocator,
) -> (
	entry: Cache_Entry,
	found: bool,
) {
	if c == nil || !c.opened || c.db.raw == nil {
		return {}, false
	}

	stmt, _, rc := sqlite.prepare(
		&c.db,
		"SELECT status, killing_test, duration_ms FROM mutant_cache " +
		"WHERE mutant_hash = ?1 AND env_hash = ?2 AND test_closure_hash = ?3;",
	)
	if rc != .OK {
		return {}, false
	}
	defer _ = sqlite.finalize(&stmt)

	_ = sqlite.bind_int64(&stmt, 1, cast(i64)mutant_hash)
	_ = sqlite.bind_int64(&stmt, 2, cast(i64)env_hash)
	_ = sqlite.bind_int64(&stmt, 3, cast(i64)test_closure_hash)

	if sqlite.step(&stmt) != .ROW {
		return {}, false
	}

	st_raw := sqlite.column_int64(&stmt, 0)
	if st_raw < 0 || st_raw > i64(Mutant_Status.Ignored) {
		return {}, false
	}
	kt_borrowed := sqlite.column_text(&stmt, 1)
	kt_cloned := ""
	if len(kt_borrowed) > 0 {
		cloned, cerr := strings.clone(kt_borrowed, alloc)
		if cerr != .None {
			return {}, false
		}
		kt_cloned = cloned
	}

	return Cache_Entry{
		status       = Mutant_Status(st_raw),
		killing_test = kt_cloned,
		duration_ms  = sqlite.column_int64(&stmt, 2),
	}, true
}

// Upserts a mutant execution result into the cache. No-op when cache is read-only or disabled.
mutate_cache_put :: proc(
	c: ^Mutate_Cache,
	mutant_hash: u64,
	env_hash: u64,
	test_closure_hash: u64,
	status: Mutant_Status,
	killing_test: string,
	duration_ms: i64,
	updated_at: i64 = 0,
) -> bool {
	if c == nil || !c.opened || !c.writable || c.db.raw == nil {
		return false
	}
	ts := updated_at if updated_at > 0 else time.now()._nsec

	stmt, _, rc := sqlite.prepare(
		&c.db,
		"INSERT OR REPLACE INTO mutant_cache " +
		"(mutant_hash, env_hash, test_closure_hash, status, killing_test, duration_ms, updated_at) " +
		"VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7);",
	)
	if rc != .OK {
		return false
	}
	defer _ = sqlite.finalize(&stmt)

	_ = sqlite.bind_int64(&stmt, 1, cast(i64)mutant_hash)
	_ = sqlite.bind_int64(&stmt, 2, cast(i64)env_hash)
	_ = sqlite.bind_int64(&stmt, 3, cast(i64)test_closure_hash)
	_ = sqlite.bind_int64(&stmt, 4, i64(status))
	_ = sqlite.bind_text(&stmt, 5, killing_test)
	_ = sqlite.bind_int64(&stmt, 6, duration_ms)
	_ = sqlite.bind_int64(&stmt, 7, ts)

	return sqlite.step(&stmt) == .DONE
}

// Prunes the oldest rows beyond `c.max_entries` (default 50,000). Returns number of pruned rows.
mutate_cache_prune :: proc(c: ^Mutate_Cache) -> i64 {
	if c == nil || !c.opened || !c.writable || c.db.raw == nil {
		return 0
	}

	cnt_stmt, _, crc := sqlite.prepare(&c.db, "SELECT COUNT(*) FROM mutant_cache;")
	if crc != .OK {
		return 0
	}
	total: i64 = 0
	if sqlite.step(&cnt_stmt) == .ROW {
		total = sqlite.column_int64(&cnt_stmt, 0)
	}
	_ = sqlite.finalize(&cnt_stmt)

	if total <= c.max_entries {
		return 0
	}
	excess := total - c.max_entries

	del_stmt, _, drc := sqlite.prepare(
		&c.db,
		"DELETE FROM mutant_cache WHERE rowid IN (" +
		"SELECT rowid FROM mutant_cache ORDER BY updated_at ASC LIMIT ?1);",
	)
	if drc != .OK {
		return 0
	}
	defer _ = sqlite.finalize(&del_stmt)
	_ = sqlite.bind_int64(&del_stmt, 1, excess)
	if sqlite.step(&del_stmt) != .DONE {
		return 0
	}
	return i64(sqlite.changes(&c.db))
}

// =============================================================================
// Environment Hash & Transitive Forward-Dependency Closure Hash
// =============================================================================

// Returns true iff `status` is a deterministic mutation outcome safe to persist in SQLite cache.
// P1-3: NEVER cache transient `.Runtime_Error`, `.Pending`, or `.Ignored` statuses!
@(require_results)
is_cacheable_status :: proc "contextless" (status: Mutant_Status) -> bool {
	#partial switch status {
	case .Killed, .Survived, .Timeout, .No_Coverage, .Compile_Error:
		return true
	}
	return false
}

// Computes a deterministic `env_hash` covering mutation schema version, runner identity,
// Node executable fingerprint, installed Vitest package version (resolved from `pkg_root`),
// all 12 Vite/Vitest config variants + explicit config_path, `<project_root>/mimir.toml`
// (and explicit mimir_config_path), `<pkg_root>/tsconfig*.json`, `<pkg_root>/package.json`,
// and timeout parameters.
@(require_results)
compute_env_hash :: proc(
	project_root: string,
	runner_identity: string,
	alloc: mem.Allocator,
	config_path: string = "",
	timeout_ms: int = 0,
	timeout_factor: int = 0,
	mimir_config_path: string = "",
	pkg_root: string = "",
) -> u64 {
	b: strings.Builder
	strings.builder_init_len_cap(&b, 0, 1024, alloc)
	defer strings.builder_destroy(&b)

	fmt.sbprintf(&b, "mimir-mutate-v1\x00%s\x00t=%d\x00f=%d\n", runner_identity, timeout_ms, timeout_factor)

	eff_proj := _strip_trailing_slashes(project_root)
	eff_pkg := _strip_trailing_slashes(pkg_root) if len(pkg_root) > 0 else eff_proj

	// P1-3: Fingerprint active Node binary (path + size + mtime_ns) without spawning a subprocess.
	if node_bin, has_node := _resolve_node_executable(eff_pkg, alloc); has_node {
		_ = strings.write_string(&b, "node=")
		_ = strings.write_string(&b, node_bin)
		if fi, st_err := os.stat(node_bin, alloc); st_err == nil {
			fmt.sbprintf(&b, ":%d:%d", fi.size, fi.modification_time._nsec)
			os.file_info_delete(fi, alloc)
		}
		_ = strings.write_byte(&b, '\n')
		delete(node_bin, alloc)
	}

	hash_file_into :: proc(b: ^strings.Builder, label: string, full_path: string, alloc: mem.Allocator) {
		if data, rerr := os.read_entire_file(full_path, alloc); rerr == nil {
			h := xxhash.XXH3_64(data)
			_ = strings.write_string(b, label)
			_ = strings.write_byte(b, '=')
			_write_u64_hex(b, h)
			_ = strings.write_byte(b, '\n')
			delete(data, alloc)
		}
	}

	if len(config_path) > 0 {
		hash_file_into(&b, "explicit_cfg", config_path, alloc)
	}
	if len(mimir_config_path) > 0 {
		hash_file_into(&b, "mimir_cfg", mimir_config_path, alloc)
	}

	// Always hash workspace root `mimir.toml` (and root `package.json`/`tsconfig.json` when `pkg_root != project_root`).
	if len(eff_proj) > 0 {
		if full, ok := _join_path_alloc(eff_proj, "mimir.toml", alloc); ok {
			hash_file_into(&b, "mimir.toml", full, alloc)
			delete(full, alloc)
		}
		if len(eff_pkg) > 0 && eff_pkg != eff_proj {
			root_files := [2]string{"package.json", "tsconfig.json"}
			for rf in root_files {
				if full, ok := _join_path_alloc(eff_proj, rf, alloc); ok {
					lbl := fmt.aprintf("root:%s", rf, allocator = alloc)
					hash_file_into(&b, lbl, full, alloc)
					delete(lbl, alloc)
					delete(full, alloc)
				}
			}
		}
	}

	if len(eff_pkg) > 0 {
		// All 12 Vite/Vitest config variants + package.json + tsconfig*.json from `pkg_root`.
		config_files := [16]string{
			"package.json",
			"tsconfig.json",
			"tsconfig.app.json",
			"tsconfig.node.json",
			"vitest.config.ts",
			"vitest.config.mts",
			"vitest.config.cts",
			"vitest.config.js",
			"vitest.config.mjs",
			"vitest.config.cjs",
			"vite.config.ts",
			"vite.config.mts",
			"vite.config.cts",
			"vite.config.js",
			"vite.config.mjs",
			"vite.config.cjs",
		}
		for cf in config_files {
			if full, ok := _join_path_alloc(eff_pkg, cf, alloc); ok {
				hash_file_into(&b, cf, full, alloc)
				delete(full, alloc)
			}
		}

		// Walk up from `pkg_root` (bounded by `project_root` when distinct) for `node_modules/vitest/package.json`.
		bound_root := eff_proj if (len(eff_proj) > 0 && eff_pkg != eff_proj && _cache_is_within_or_eq(eff_pkg, eff_proj)) else ""
		if cur, cerr := strings.clone(eff_pkg, alloc); cerr == .None {
			defer delete(cur, alloc)
			for _ in 0 ..< 16 {
				if vpkg, vok := _join_path_alloc(cur, "node_modules/vitest/package.json", alloc); vok {
					if os.is_file(vpkg) {
						hash_file_into(&b, "vitest_pkg", vpkg, alloc)
						delete(vpkg, alloc)
						break
					}
					delete(vpkg, alloc)
				}
				if len(bound_root) > 0 && cur == bound_root {
					break
				}
				// Step to parent directory.
				slash := strings.last_index_byte(cur, '/')
				if slash <= 0 {
					break
				}
				if parent, perr := strings.clone(cur[:slash], alloc); perr == .None {
					delete(cur, alloc)
					cur = parent
				} else {
					break
				}
			}
		}
	}

	return xxhash.XXH3_64(transmute([]u8)strings.to_string(b))
}

// Computes `test_closure_hash` over `covering_tests` AND their transitive workspace
// forward-dependencies queried read-only from `<cache_dir>/map/index.v1.sqlite` (or
// `<cache_dir>/map/index.sqlite` if present; default `.mimir/cache/map/index.v1.sqlite`).
// Falls back safely to hashing `covering_tests` + `sut_rel_path` + `package.json`/configs
// when the map index SQLite database is absent!
@(require_results)
compute_test_closure_hash :: proc(
	project_root: string,
	cache_dir: string,
	sut_rel_path: string,
	covering_tests: []string,
	alloc: mem.Allocator,
) -> u64 {
	closure_files := make([dynamic]string, 0, len(covering_tests) + 8, alloc)
	defer {
		for s in closure_files {
			delete(s, alloc)
		}
		delete(closure_files)
	}

	seen := make(map[string]struct{}, max(16, (len(covering_tests) + 4) * 2), alloc)
	defer delete(seen)

	add_unique :: proc(
		list: ^[dynamic]string,
		seen: ^map[string]struct{},
		rel: string,
		alloc: mem.Allocator,
	) {
		if len(rel) == 0 {
			return
		}
		if _, dup := seen[rel]; dup {
			return
		}
		c, err := strings.clone(rel, alloc)
		if err != .None {
			return
		}
		seen[c] = {}
		if _, aerr := append(list, c); aerr != .None {
			delete_key(seen, c)
			delete(c, alloc)
		}
	}

	add_unique(&closure_files, &seen, sut_rel_path, alloc)
	for ct in covering_tests {
		add_unique(&closure_files, &seen, ct, alloc)
	}

	// Expand transitive workspace forward-dependencies via read-only map index DB if present.
	map_db_found := _expand_forward_deps_from_map_db(
		project_root,
		cache_dir,
		&closure_files,
		&seen,
		alloc,
	)

	slice.sort(closure_files[:])

	b: strings.Builder
	strings.builder_init_len_cap(&b, 0, 512, alloc)
	defer strings.builder_destroy(&b)

	_ = strings.write_string(&b, "map=1\n" if map_db_found else "map=0\n")

	for rel in closure_files {
		_ = strings.write_string(&b, rel)
		_ = strings.write_byte(&b, '=')
		// P1-3: If `rel` is already absolute, read it directly without stripping `/` onto `project_root`!
		if len(rel) > 0 && rel[0] == '/' {
			if data, rerr := os.read_entire_file(rel, alloc); rerr == nil {
				_write_u64_hex(&b, xxhash.XXH3_64(data))
				delete(data, alloc)
			} else {
				_ = strings.write_string(&b, "missing")
			}
		} else if len(project_root) > 0 {
			if full, ok := _join_path_alloc(project_root, rel, alloc); ok {
				if data, rerr := os.read_entire_file(full, alloc); rerr == nil {
					_write_u64_hex(&b, xxhash.XXH3_64(data))
					delete(data, alloc)
				} else {
					_ = strings.write_string(&b, "missing")
				}
				delete(full, alloc)
			}
		}
		_ = strings.write_byte(&b, '\n')
	}

	// Fallback config salt when index DB is absent so config/dependency edits invalidate safely.
	if !map_db_found && len(project_root) > 0 {
		fallback_files := [3]string{"package.json", "vitest.config.ts", "tsconfig.json"}
		for ff in fallback_files {
			if full, ok := _join_path_alloc(project_root, ff, alloc); ok {
				if data, rerr := os.read_entire_file(full, alloc); rerr == nil {
					_ = strings.write_string(&b, "cfg:")
					_ = strings.write_string(&b, ff)
					_ = strings.write_byte(&b, '=')
					_write_u64_hex(&b, xxhash.XXH3_64(data))
					_ = strings.write_byte(&b, '\n')
					delete(data, alloc)
				}
				delete(full, alloc)
			}
		}
	}

	return xxhash.XXH3_64(transmute([]u8)strings.to_string(b))
}

@(private = "file", require_results)
_expand_forward_deps_from_map_db :: proc(
	project_root: string,
	cache_dir: string,
	closure_files: ^[dynamic]string,
	seen: ^map[string]struct{},
	alloc: mem.Allocator,
) -> bool {
	eff_dir := cache_dir
	owned_dir := false
	if len(eff_dir) == 0 && len(project_root) > 0 {
		if j, ok := _join_path_alloc(project_root, ".mimir/cache", alloc); ok {
			eff_dir = j
			owned_dir = true
		}
	}
	defer if owned_dir {
		delete(eff_dir, alloc)
	}
	if len(eff_dir) == 0 {
		return false
	}

	// Probe canonical `<cache_dir>/map/index.v1.sqlite` first, then legacy `<cache_dir>/map/index.sqlite`.
	candidates := [2]string{"map/index.v1.sqlite", "map/index.sqlite"}
	db: sqlite.DB
	opened := false
	for name in candidates {
		if cand_path, ok := _join_path_alloc(eff_dir, name, alloc); ok {
			if os.is_file(cand_path) {
				if d, d_ok := _open_sqlite_readonly_safe(cand_path, _MAP_SCHEMA_VER, alloc); d_ok {
					db = d
					opened = true
				}
			}
			delete(cand_path, alloc)
			if opened {
				break
			}
		}
	}
	if !opened {
		return false
	}
	defer _ = sqlite.close(&db)

	file_id_stmt, _, rc1 := sqlite.prepare(&db, "SELECT id FROM files WHERE rel_path = ?1;")
	if rc1 != .OK {
		return false
	}
	defer _ = sqlite.finalize(&file_id_stmt)

	edge_stmt, _, rc2 := sqlite.prepare(
		&db,
		"SELECT DISTINCT f.id, f.rel_path FROM edges e " +
		"JOIN files f ON f.id = e.dst_file_id " +
		"WHERE e.src_file_id = ?1 AND e.dst_file_id IS NOT NULL " +
		"AND e.target_kind = 'workspace_file';",
	)
	if rc2 != .OK {
		return false
	}
	defer _ = sqlite.finalize(&edge_stmt)

	queue := make([dynamic]i64, 0, len(closure_files^) + 16, alloc)
	defer delete(queue)

	visited_ids := make(map[i64]struct{}, 64, alloc)
	defer delete(visited_ids)

	// Seed BFS queue with initial files in `closure_files`.
	for rel in closure_files^ {
		_ = sqlite.reset(&file_id_stmt)
		_ = sqlite.clear_bindings(&file_id_stmt)
		if sqlite.bind_text(&file_id_stmt, 1, rel) != .OK {
			continue
		}
		if sqlite.step(&file_id_stmt) == .ROW {
			fid := sqlite.column_int64(&file_id_stmt, 0)
			if _, vis := visited_ids[fid]; !vis {
				visited_ids[fid] = {}
				_, _ = append(&queue, fid)
			}
		}
	}

	// Bounded BFS over forward dependency edges (cap 4096 nodes to prevent pathological cycles).
	MAX_BFS_NODES :: 4096
	head := 0
	for head < len(queue) && len(visited_ids) < MAX_BFS_NODES {
		src_id := queue[head]
		head += 1

		_ = sqlite.reset(&edge_stmt)
		_ = sqlite.clear_bindings(&edge_stmt)
		if sqlite.bind_int64(&edge_stmt, 1, src_id) != .OK {
			continue
		}

		for sqlite.step(&edge_stmt) == .ROW {
			dst_id := sqlite.column_int64(&edge_stmt, 0)
			dst_rel := sqlite.column_text(&edge_stmt, 1)
			if len(dst_rel) > 0 {
				if _, dup := seen[dst_rel]; !dup {
					if c, cerr := strings.clone(dst_rel, alloc); cerr == .None {
						seen[c] = {}
						if _, aerr := append(closure_files, c); aerr != .None {
							delete_key(seen, c)
							delete(c, alloc)
						}
					}
				}
			}
			if _, vis := visited_ids[dst_id]; !vis && len(visited_ids) < MAX_BFS_NODES {
				visited_ids[dst_id] = {}
				_, _ = append(&queue, dst_id)
			}
		}
	}

	return true
}

// =============================================================================
// Internal SQLite & Directory Helpers
// =============================================================================

@(private = "file", require_results)
_cache_mkdir_all_concurrent :: proc(dir: string) -> bool {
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
_cache_resolve_realpath :: proc(p: string, alloc: mem.Allocator) -> (string, bool) {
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
_cache_is_symlink_lstat :: proc(p: string, alloc: mem.Allocator) -> bool {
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
_cache_is_strictly_within :: proc "contextless" (cand, root: string) -> bool {
	if len(root) == 0 || len(cand) <= len(root) {
		return false
	}
	if root == "/" {
		return cand[0] == '/' && len(cand) > 1
	}
	return cand[:len(root)] == root && cand[len(root)] == '/'
}

@(private = "file", require_results)
_cache_is_within_or_eq :: proc "contextless" (cand, root: string) -> bool {
	return cand == root || _cache_is_strictly_within(cand, root)
}

@(private = "file", require_results)
_cache_lexical_abs_clean :: proc(p: string, alloc: mem.Allocator) -> (string, bool) {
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
_cache_is_confined_in_root :: proc(root: string, candidate: string, alloc: mem.Allocator) -> bool {
	if len(root) == 0 || len(candidate) == 0 {
		return false
	}
	lex_root, lr_ok := _cache_lexical_abs_clean(root, alloc)
	if !lr_ok {
		return false
	}
	defer delete(lex_root, alloc)

	canon_root := lex_root
	owns_canon := false
	if rp, ok := _cache_resolve_realpath(lex_root, alloc); ok {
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

	lex_cand, lc_ok := _cache_lexical_abs_clean(joined, alloc)
	if !lc_ok {
		return false
	}
	defer delete(lex_cand, alloc)

	if !_cache_is_strictly_within(lex_cand, canon_root) {
		if _cache_is_strictly_within(lex_cand, lex_root) {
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

	if _cache_is_symlink_lstat(lex_cand, alloc) {
		rp, ok := _cache_resolve_realpath(lex_cand, alloc)
		if !ok {
			return false
		}
		defer delete(rp, alloc)
		return _cache_is_strictly_within(rp, canon_root)
	}

	if rp, ok := _cache_resolve_realpath(lex_cand, alloc); ok {
		defer delete(rp, alloc)
		return _cache_is_strictly_within(rp, canon_root)
	}

	probe := lex_cand
	for len(probe) > len(canon_root) {
		parent := filepath.dir(probe)
		if parent == probe || len(parent) == 0 || !_cache_is_strictly_within(parent, canon_root) {
			break
		}
		if _cache_is_symlink_lstat(parent, alloc) {
			rp, ok := _cache_resolve_realpath(parent, alloc)
			if !ok {
				return false
			}
			within := _cache_is_within_or_eq(rp, canon_root)
			delete(rp, alloc)
			return within
		}
		if rp, ok := _cache_resolve_realpath(parent, alloc); ok {
			within := !owns_canon || _cache_is_within_or_eq(rp, canon_root)
			delete(rp, alloc)
			return within
		}
		probe = parent
	}
	return true
}

@(private = "file", require_results)
_cache_has_escaping_or_dangling_symlink :: proc(path: string, alloc: mem.Allocator) -> bool {
	if len(path) == 0 {
		return true
	}
	cur, ok := _cache_lexical_abs_clean(path, alloc)
	if !ok {
		return true
	}
	defer delete(cur, alloc)

	probe := cur
	for len(probe) > 1 {
		if _cache_is_symlink_lstat(probe, alloc) {
			rp, rok := _cache_resolve_realpath(probe, alloc)
			if !rok {
				return true
			}
			defer delete(rp, alloc)
			parent := filepath.dir(probe)
			prp, pok := _cache_resolve_realpath(parent, alloc)
			if !pok {
				return true
			}
			defer delete(prp, alloc)
			if !_cache_is_within_or_eq(rp, prp) {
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
_cache_write_gitignore_atomic :: proc(dir: string, alloc: mem.Allocator) -> bool {
	gi_path, ok := _join_path_alloc(dir, ".gitignore", alloc)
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

@(private = "file", require_results)
_ensure_dir_and_gitignore :: proc(dir: string, alloc: mem.Allocator) -> bool {
	if len(dir) == 0 {
		return false
	}
	if !_cache_mkdir_all_concurrent(dir) {
		return false
	}
	if !_cache_write_gitignore_atomic(dir, alloc) {
		return false
	}
	return _ensure_dir_writable(dir, alloc)
}

@(private = "file", require_results)
_ensure_dir_writable :: proc(dir: string, alloc: mem.Allocator) -> bool {
	if len(dir) == 0 {
		return false
	}
	if !_cache_mkdir_all_concurrent(dir) {
		return false
	}

	// P2-5: Use PID + atomic sequence unique probe filename to avoid concurrent process races.
	seq := intrinsics.atomic_add_explicit(&_g_cache_probe_seq, 1, .Relaxed) + 1
	probe_name := fmt.aprintf(".mimir-mutate-probe-%d-%d.tmp", test_core.current_pid(), seq, allocator = alloc)
	defer delete(probe_name, alloc)
	probe, pok := _join_path_alloc(dir, probe_name, alloc)
	if !pok {
		return false
	}
	defer delete(probe, alloc)
	if werr := os.write_entire_file(probe, ""); werr != nil {
		return false
	}
	_ = os.remove(probe)
	return true
}

@(private = "file", require_results)
_open_sqlite_readonly_safe :: proc(
	db_path: string,
	expected_user_version: i64,
	alloc: mem.Allocator,
) -> (
	db: sqlite.DB,
	ok: bool,
) {
	ro_flags := sqlite.Open_Flags{.Read_Only, .No_Follow, .No_Mutex, .Ex_Res_Code}
	d, rc := sqlite.open(db_path, ro_flags, alloc)
	if rc == .OK {
		_ = sqlite.busy_timeout(&d, 1000)
		_ = sqlite.exec(&d, "PRAGMA query_only = ON;", alloc)
		ver, prc := _probe_user_version(&d)
		if prc == .OK {
			if expected_user_version <= 0 || ver == expected_user_version {
				return d, true
			}
			_ = sqlite.close(&d)
			return {}, false
		}
		rc = prc
		_ = sqlite.close(&d)
	}

	prim := sqlite.primary_result_code(rc)
	if rc == .READONLY_CANTINIT || rc == .READONLY_DIRECTORY || rc == .READONLY_RECOVERY ||
	   prim == .READONLY || prim == .CANTOPEN || prim == .IOERR || prim == .PERM {
		// Refuse `?immutable=1` if a non-empty `-wal` exists (would silently ignore WAL commits).
		if wal_path, werr := strings.concatenate({db_path, "-wal"}, alloc); werr == .None {
			defer delete(wal_path, alloc)
			if wal_fi, st_err := os.stat(wal_path, alloc); st_err == nil {
				wal_sz := wal_fi.size
				os.file_info_delete(wal_fi, alloc)
				if wal_sz > 0 {
					return {}, false
				}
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
		if prc2 == .OK && (expected_user_version <= 0 || ver2 == expected_user_version) {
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
	_ = strings.write_string(&b, "file:")
	for i in 0 ..< len(path) {
		ch := path[i]
		switch ch {
		case '?':
			_ = strings.write_string(&b, "%3F")
		case '#':
			_ = strings.write_string(&b, "%23")
		case '%':
			_ = strings.write_string(&b, "%25")
		case:
			_ = strings.write_byte(&b, ch)
		}
	}
	_ = strings.write_string(&b, "?immutable=1")
	return strings.to_string(b), true
}

@(private = "file")
_write_u64_hex :: proc(b: ^strings.Builder, v: u64) {
	hex := "0123456789abcdef"
	buf: [16]u8 = ---
	x := v
	for i := 15; i >= 0; i -= 1 {
		buf[i] = hex[x & 0xf]
		x >>= 4
	}
	_, _ = strings.write_bytes(b, buf[:])
}
