#+vet explicit-allocators
package mimir_map

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "mimir:arena"
import sqlite "mimir_sqlite:."
import config "../config"
import workspace "../workspace"

// =============================================================================
// Effective Normalized Configuration & Opened Session Handle
// =============================================================================

@(private = "package")
_Effective_Opts :: struct {
	project_root:      string,
	cache_dir_rel:     string,
	cache_dir_abs:     string,
	map_dir_abs:       string,
	db_path:           string,
	lock_path:         string,
	include:           []string,
	ignore:            []string,
	test_patterns:     []string,
	entry_points:      []string,
	max_file_size:     i64,
	threads:           int,
	include_locals:    bool,
	respect_gitignore: bool,
	config_hash:       u64,
	owns_project_root: bool,
	owns_cache_rel:    bool,
}

@(private = "package")
_Map_Session :: struct {
	db:                 sqlite.DB,
	lock:               sqlite.File_Lock,
	has_lock:           bool,
	opts:               _Effective_Opts,
	sync_res:           Sync_Result,
	allocator:          mem.Allocator,
}

@(private = "package")
_session_close :: proc(sess: ^_Map_Session) {
	if sess == nil {
		return
	}
	if sess.db.raw != nil {
		_ = sqlite.close(&sess.db)
	}
	if sess.has_lock {
		sqlite.lock_unlock(&sess.lock)
		sqlite.lock_close(&sess.lock)
		sess.has_lock = false
	}
	_effective_opts_destroy(&sess.opts, sess.allocator)
	sess^ = {}
}

@(private = "package")
_effective_opts_destroy :: proc(eo: ^_Effective_Opts, alloc: mem.Allocator) {
	if eo == nil {
		return
	}
	if eo.owns_project_root && len(eo.project_root) > 0 {
		delete(eo.project_root, alloc)
	}
	if eo.owns_cache_rel && len(eo.cache_dir_rel) > 0 {
		delete(eo.cache_dir_rel, alloc)
	}
	if len(eo.cache_dir_abs) > 0 {
		delete(eo.cache_dir_abs, alloc)
	}
	if len(eo.map_dir_abs) > 0 {
		delete(eo.map_dir_abs, alloc)
	}
	if len(eo.db_path) > 0 {
		delete(eo.db_path, alloc)
	}
	if len(eo.lock_path) > 0 {
		delete(eo.lock_path, alloc)
	}
	eo^ = {}
}

@(private = "package", require_results)
_resolve_effective_opts :: proc(opts: Map_Options, alloc: mem.Allocator) -> (_Effective_Opts, Map_Error) {
	eo: _Effective_Opts

	raw_root := opts.project_root
	if len(raw_root) == 0 && opts.cfg != nil {
		raw_root = opts.cfg.project_root
	}
	if len(raw_root) == 0 {
		return {}, .Invalid_Options
	}

	abs_root, abs_err := os.get_absolute_path(raw_root, alloc)
	if abs_err != nil {
		return {}, .Invalid_Options
	}
	// Strip trailing slashes (except `/`).
	end := len(abs_root)
	for end > 1 && abs_root[end - 1] == '/' {
		end -= 1
	}
	if end != len(abs_root) {
		trimmed, terr := strings.clone(abs_root[:end], alloc)
		delete(abs_root, alloc)
		if terr != .None {
			return {}, .OOM
		}
		eo.project_root = trimmed
	} else {
		eo.project_root = abs_root
	}
	eo.owns_project_root = true

	def_map := config.default_map_config()
	cfg_map := def_map
	ws_cache_dir := config.DEFAULT_WORKSPACE_CACHE_DIR
	if opts.cfg != nil {
		cfg_map = opts.cfg.map_cfg
		if len(opts.cfg.workspace.cache_dir) > 0 {
			ws_cache_dir = opts.cfg.workspace.cache_dir
		}
		if cfg_map.max_file_size <= 0 {
			cfg_map.max_file_size = def_map.max_file_size
		}
		if len(cfg_map.test_patterns) == 0 {
			cfg_map.test_patterns = def_map.test_patterns
		}
	}

	raw_cache := opts.cache_dir if len(opts.cache_dir) > 0 else ws_cache_dir
	norm_cache, nc_ok := _normalize_rel_path(raw_cache, alloc)
	if !nc_ok || len(norm_cache) == 0 {
		_effective_opts_destroy(&eo, alloc)
		return {}, .Invalid_Options
	}
	eo.cache_dir_rel = norm_cache
	eo.owns_cache_rel = true

	cache_abs, ca_ok := _join_path_alloc(eo.project_root, eo.cache_dir_rel, alloc)
	if !ca_ok {
		_effective_opts_destroy(&eo, alloc)
		return {}, .OOM
	}
	eo.cache_dir_abs = cache_abs

	map_abs, ma_ok := _join_path_alloc(eo.cache_dir_abs, MAP_SUBDIR, alloc)
	if !ma_ok {
		_effective_opts_destroy(&eo, alloc)
		return {}, .OOM
	}
	eo.map_dir_abs = map_abs

	db_p, db_ok := _join_path_alloc(eo.map_dir_abs, MAP_DB_FILENAME, alloc)
	if !db_ok {
		_effective_opts_destroy(&eo, alloc)
		return {}, .OOM
	}
	eo.db_path = db_p

	lk_p, lk_ok := _join_path_alloc(eo.map_dir_abs, MAP_LOCK_FILENAME, alloc)
	if !lk_ok {
		_effective_opts_destroy(&eo, alloc)
		return {}, .OOM
	}
	eo.lock_path = lk_p

	if len(opts.include) > 0 {
		eo.include = opts.include
	} else if opts.cfg != nil && opts.cfg.has_workspace {
		eo.include = opts.cfg.workspace.include
	}

	if len(opts.ignore) > 0 {
		eo.ignore = opts.ignore
	} else if opts.cfg != nil && opts.cfg.has_workspace {
		eo.ignore = opts.cfg.workspace.ignore
	}

	if opts.has_respect_gitignore {
		eo.respect_gitignore = opts.respect_gitignore
	} else if opts.cfg != nil && opts.cfg.has_workspace {
		eo.respect_gitignore = opts.cfg.workspace.respect_gitignore
	} else {
		eo.respect_gitignore = true
	}

	if opts.has_include_locals {
		eo.include_locals = opts.include_locals
	} else {
		eo.include_locals = cfg_map.include_locals
	}

	eo.max_file_size = opts.max_file_size if opts.max_file_size > 0 else cfg_map.max_file_size
	if eo.max_file_size <= 0 {
		eo.max_file_size = config.DEFAULT_MAP_MAX_FILE_SIZE
	}

	eo.test_patterns = opts.test_patterns if len(opts.test_patterns) > 0 else cfg_map.test_patterns
	eo.entry_points = opts.entry_points if len(opts.entry_points) > 0 else cfg_map.entry_points

	eo.threads = opts.threads
	if eo.threads <= 0 && opts.cfg != nil && opts.cfg.has_workspace {
		eo.threads = opts.cfg.workspace.threads
	}

	eo.config_hash = _compute_config_hash(&eo, alloc)
	return eo, .None
}

@(private = "file", require_results)
_compute_config_hash :: proc(eo: ^_Effective_Opts, alloc: mem.Allocator) -> u64 {
	b: strings.Builder
	strings.builder_init_len_cap(&b, 0, 256, alloc)
	defer strings.builder_destroy(&b)

	fmt.sbprintf(
		&b,
		"v=%d\nlocals=%v\nmax=%d\ngi=%v\n",
		SCHEMA_VERSION,
		eo.include_locals,
		eo.max_file_size,
		eo.respect_gitignore,
	)
	_append_hash_list(&b, "inc", eo.include)
	_append_hash_list(&b, "ign", eo.ignore)
	_append_hash_list(&b, "test", eo.test_patterns)
	_append_hash_list(&b, "entry", eo.entry_points)
	return _xxh3_64_str(strings.to_string(b))
}

@(private = "file")
_append_hash_list :: proc(b: ^strings.Builder, label: string, items: []string) {
	_ = strings.write_string(b, label)
	_ = strings.write_byte(b, '=')
	for it in items {
		_ = strings.write_string(b, it)
		_ = strings.write_byte(b, ',')
	}
	_ = strings.write_byte(b, '\n')
}

// =============================================================================
// Public Programmatic Sync / Status / Rebuild APIs
// =============================================================================

@(require_results)
sync_workspace :: proc(opts: Map_Options, alloc: mem.Allocator) -> (Sync_Result, Map_Error) {
	sess, err := _open_synced_session(opts, false, alloc)
	if err != .None {
		return {}, err
	}
	res := sess.sync_res
	_session_close(&sess)
	return res, .None
}

@(require_results)
rebuild_workspace :: proc(opts: Map_Options, alloc: mem.Allocator) -> (Sync_Result, Map_Error) {
	sess, err := _open_synced_session(opts, true, alloc)
	if err != .None {
		return {}, err
	}
	res := sess.sync_res
	_session_close(&sess)
	return res, .None
}

// Non-mutating status inspection (never writes DB, lock, or `.gitignore`!).
@(require_results)
status_workspace :: proc(opts: Map_Options, alloc: mem.Allocator) -> (Status_Result, Map_Error) {
	eo, eo_err := _resolve_effective_opts(opts, alloc)
	if eo_err != .None {
		return {}, eo_err
	}
	defer _effective_opts_destroy(&eo, alloc)

	res: Status_Result
	db_st := _stat_path(eo.db_path, alloc)
	if !db_st.ok {
		res.exists = false
		res.stale = true
		return res, .None
	}
	res.exists = true
	res.db_size_bytes = db_st.size_bytes

	// Open and validate DB schema BEFORE walking the workspace so invalid/corrupt DBs
	// return immediately without scanning all workspace files.
	db, rc, imm := _open_readonly_with_fallback(eo.db_path, false, alloc)
	if rc != .OK {
		res.schema_ok = false
		res.stale = true
		return res, .None
	}
	defer _ = sqlite.close(&db)

	uv, uv_ok := _read_user_version(&db)
	if !uv_ok || uv != SCHEMA_VERSION {
		res.schema_ok = false
		res.stale = true
		return res, .None
	}
	res.schema_ok = true

	// Walk project_root (always full root, B6) skipping cache_dir_rel.
	skip_dirs := [1]string{eo.cache_dir_rel}
	walk_res, walk_err := workspace.walk_workspace(workspace.Walk_Options{
		root_dir          = eo.project_root,
		project_root      = eo.project_root,
		include           = eo.include,
		ignore            = eo.ignore,
		skip_rel_dirs     = skip_dirs[:],
		respect_gitignore = eo.respect_gitignore,
		collect_stat      = true,
	}, alloc)
	if walk_err != .None {
		return res, .Walk_Error
	}
	defer workspace.walk_result_destroy(&walk_res)

	meta_cfg_hash, has_cfg := _read_meta_u64(&db, "config_hash")
	if !has_cfg || meta_cfg_hash != eo.config_hash {
		res.config_changed = true
		res.stale = true
	}
	res.generation, _ = _read_meta_i64(&db, "generation")

	res.indexed_files = _query_count(&db, "SELECT COUNT(*) FROM files;")
	res.indexed_symbols = _query_count(&db, "SELECT COUNT(*) FROM symbols WHERE kind != 'module';")
	res.indexed_edges = _query_count(&db, "SELECT COUNT(*) FROM edges;")
	res.indexed_refs = _query_count(&db, "SELECT COUNT(*) FROM refs;")
	res.caveats = _read_caveats(&db, imm)

	// Diff walked files against DB stat records in RAM.
	work_arena: arena.Arena
	if aerr := arena.init(&work_arena, {mode = .Growing_VM, reserve_size = 2 * mem.Megabyte}); aerr != nil {
		return res, .OOM
	}
	defer arena.destroy(&work_arena)
	scratch: arena.Arena
	if serr := arena.init(&scratch, {mode = .Growing_VM, reserve_size = 2 * mem.Megabyte}); serr != nil {
		return res, .OOM
	}
	defer arena.destroy(&scratch)

	env := _discover_workspace_env(&work_arena, &scratch, eo.project_root, walk_res.entries, alloc)
	res.manifests_changed = _manifests_differ(&db, env.manifests, &scratch)

	db_files := _load_db_file_stats(&db, &work_arena)
	diff := _compute_file_diff(&work_arena, walk_res.entries, db_files, time.now()._nsec)

	// Verify content hashes for candidate modified files (e.g. files inside the 2s racy-stat
	// window or no-op `touch`) so clean workspaces never report spurious `stale: true`!
	actual_modified := i64(0)
	for wi in diff.modified {
		ent := walk_res.entries[wi]
		row := db_files[ent.rel_path]
		if !_verify_entry_matches_db_row(ent, row, eo.max_file_size, alloc) {
			actual_modified += 1
		}
	}

	res.added_count = i64(len(diff.added))
	res.modified_count = actual_modified
	res.deleted_count = i64(len(diff.deleted))

	if res.added_count > 0 || res.modified_count > 0 || res.deleted_count > 0 || res.manifests_changed || res.config_changed {
		res.stale = true
	}
	return res, .None
}

// =============================================================================
// Core Auto-Sync-On-Read Engine (100% Red-Team B1–B10 & I1–I7 Compliant)
// =============================================================================

@(private = "package")
_DB_File_Row :: struct {
	id:             i64,
	rel_path:       string,
	skipped_reason: string,
	size_bytes:     i64,
	mtime_ns:       i64,
	ctime_ns:       i64,
	dev:            u64,
	ino:            u64,
	content_hash:   u64,
	export_hash:    u64,
}

@(private = "package")
_File_Diff :: struct {
	added:     [dynamic]int, // indices into walk_entries
	modified:  [dynamic]int, // indices into walk_entries (stat changed or within racy window)
	deleted:   [dynamic]i64, // db file ids
	unchanged: i64,
}

@(private = "file")
_Extract_Job :: struct {
	walk_idx:           int,
	existing_id:        i64, // 0 if newly added
	old_hash:           u64,
	old_export:         u64,
	old_skipped_reason: string,
	old_stat:           File_Stat,
	abs_path:           string,
	rel_path:           string,
	file_kind:          workspace.File_Kind,
	// Output fields populated by worker (distinct per job, zero contention!):
	stat_only:          bool,
	skipped_vanish:     bool,
	new_stat:           File_Stat,
	extracted:          Extracted_File,
	out_arena:          arena.Arena,
}

@(private = "package", require_results)
_open_synced_session :: proc(
	opts: Map_Options,
	force_rebuild: bool,
	alloc: mem.Allocator,
) -> (_Map_Session, Map_Error) {
	t0 := time.tick_now()

	eo, eo_err := _resolve_effective_opts(opts, alloc)
	if eo_err != .None {
		return {}, eo_err
	}

	sess := _Map_Session{
		opts      = eo,
		allocator = alloc,
	}
	success := false
	defer if !success {
		_session_close(&sess)
	}

	// Strictly non-mutating `--no-sync` path: NEVER creates cache dir, lockfile, or DB,
	// NEVER rebuilds, and NEVER writes to disk even when workspace files or config changed!
	if opts.no_sync && !force_rebuild {
		if !os.exists(eo.db_path) {
			return {}, .Index_Missing
		}
		// Acquire LOCK_SH ONLY if the sentinel lockfile already exists (NEVER create it!).
		if os.exists(eo.lock_path) {
			if lk, lk_ok := sqlite.lock_open(eo.lock_path, alloc); lk_ok {
				if sqlite.lock_shared(&lk) {
					sess.lock = lk
					sess.has_lock = true
				} else {
					sqlite.lock_close(&lk)
				}
			}
		}
		db, rc, imm := _open_readonly_with_fallback(eo.db_path, false, alloc)
		if rc != .OK {
			if sqlite.primary_result_code(rc) == .NOTADB || sqlite.primary_result_code(rc) == .CORRUPT {
				return {}, .Schema_Invalid
			}
			return {}, .DB_Error
		}
		uv, uv_ok := _read_user_version(&db)
		if !uv_ok || uv != SCHEMA_VERSION {
			_ = sqlite.close(&db)
			return {}, .Schema_Invalid
		}
		// Verify core table exists and is readable.
		chk_stmt, _, chk_rc := sqlite.prepare(&db, "SELECT COUNT(*) FROM files;")
		if chk_rc != .OK {
			_ = sqlite.close(&db)
			return {}, .Schema_Invalid
		}
		chk_step := sqlite.step(&chk_stmt)
		total_f := sqlite.column_int64(&chk_stmt, 0) if chk_step == .ROW else i64(0)
		_ = sqlite.finalize(&chk_stmt)
		if chk_step != .ROW {
			_ = sqlite.close(&db)
			return {}, .Schema_Invalid
		}

		sess.db = db
		sess.sync_res = Sync_Result{
			total_files        = total_f,
			unchanged_files    = total_f,
			fast_path          = true,
			readonly_immutable = imm,
			caveats            = _read_caveats(&sess.db, imm),
			elapsed_ms         = i64(time.duration_milliseconds(time.tick_since(t0))),
		}
		sess.sync_res.generation, _ = _read_meta_i64(&sess.db, "generation")
		success = true
		return sess, .None
	}

	// Always walk full `project_root` (B6) with `collect_stat = true` and `skip_rel_dirs = {cache_dir_rel}`.
	skip_dirs := [1]string{eo.cache_dir_rel}
	walk_res, walk_err := workspace.walk_workspace(workspace.Walk_Options{
		root_dir          = eo.project_root,
		project_root      = eo.project_root,
		include           = eo.include,
		ignore            = eo.ignore,
		skip_rel_dirs     = skip_dirs[:],
		respect_gitignore = eo.respect_gitignore,
		collect_stat      = true,
	}, alloc)
	if walk_err != .None {
		return {}, .Walk_Error
	}
	defer workspace.walk_result_destroy(&walk_res)

	// Ensure `<cache_dir>` + `<cache_dir>/.gitignore` ("*\n") AND `<cache_dir>/map` if writable; otherwise try readonly immutable fallback (B3).
	cache_writable := ensure_map_cache_dirs(eo.cache_dir_abs, eo.map_dir_abs, alloc)
	if !cache_writable {
		if force_rebuild {
			return {}, .Lock_Error
		}
		db, rc, _ := _open_readonly_with_fallback(eo.db_path, false, alloc)
		if rc != .OK {
			if sqlite.primary_result_code(rc) == .NOTADB || sqlite.primary_result_code(rc) == .CORRUPT {
				return {}, .Schema_Invalid
			}
			return {}, .DB_Error
		}
		uv, uv_ok := _read_user_version(&db)
		if !uv_ok || uv != SCHEMA_VERSION {
			_ = sqlite.close(&db)
			return {}, .Schema_Invalid
		}
		sess.db = db
		sess.sync_res = Sync_Result{
			total_files        = _query_count(&sess.db, "SELECT COUNT(*) FROM files;"),
			unchanged_files    = _query_count(&sess.db, "SELECT COUNT(*) FROM files;"),
			fast_path          = true,
			readonly_immutable = true,
			caveats            = _read_caveats(&sess.db, true),
			elapsed_ms         = i64(time.duration_milliseconds(time.tick_since(t0))),
		}
		sess.sync_res.generation, _ = _read_meta_i64(&sess.db, "generation")
		success = true
		return sess, .None
	}

	// Open permanent sentinel lockfile (NEVER unlinked — Red-Team B2!).
	lk, lk_ok := sqlite.lock_open(eo.lock_path, alloc)
	if !lk_ok {
		// Read-only fallback if cache dir exists with DB but lock cannot be opened RW.
		if !force_rebuild {
			db, rc, _ := _open_readonly_with_fallback(eo.db_path, false, alloc)
			if rc == .OK {
				uv, uv_ok := _read_user_version(&db)
				if !uv_ok || uv != SCHEMA_VERSION {
					_ = sqlite.close(&db)
					return {}, .Schema_Invalid
				}
				sess.db = db
				sess.sync_res = Sync_Result{
					total_files        = _query_count(&sess.db, "SELECT COUNT(*) FROM files;"),
					unchanged_files    = _query_count(&sess.db, "SELECT COUNT(*) FROM files;"),
					fast_path          = true,
					readonly_immutable = true,
					caveats            = _read_caveats(&sess.db, true),
					elapsed_ms         = i64(time.duration_milliseconds(time.tick_since(t0))),
				}
				sess.sync_res.generation, _ = _read_meta_i64(&sess.db, "generation")
				success = true
				return sess, .None
			}
		}
		return {}, .Lock_Error
	}
	sess.lock = lk
	sess.has_lock = true

	if !sqlite.lock_shared(&sess.lock) {
		return {}, .Lock_Error
	}

	work_arena: arena.Arena
	if aerr := arena.init(&work_arena, {mode = .Growing_VM, reserve_size = 4 * mem.Megabyte}); aerr != nil {
		return {}, .OOM
	}
	defer arena.destroy(&work_arena)

	scratch: arena.Arena
	if serr := arena.init(&scratch, {mode = .Growing_VM, reserve_size = 4 * mem.Megabyte}); serr != nil {
		return {}, .OOM
	}
	defer arena.destroy(&scratch)

	env := _discover_workspace_env(&work_arena, &scratch, eo.project_root, walk_res.entries, alloc)

	// Determine whether a clean atomic cold build / rebuild is needed.
	need_rebuild := force_rebuild
	ro_db: sqlite.DB
	ro_immutable := false

	if !need_rebuild {
		db, rc, imm := _open_readonly_with_fallback(eo.db_path, true, alloc)
		if rc != .OK {
			need_rebuild = true
		} else {
			ro_db = db
			ro_immutable = imm
			if !_db_is_healthy_and_matching(&ro_db, eo.config_hash) {
				_ = sqlite.close(&ro_db)
				ro_db = {}
				if ro_immutable {
					return {}, .DB_Error
				}
				need_rebuild = true
			}
		}
	}

	if need_rebuild {
		// Red-Team B2: NEVER upgrade LOCK_SH -> LOCK_EX directly! Unlock first, acquire LOCK_EX,
		// then re-check DB state before rebuilding (avoids double rebuild when two callers race).
		sqlite.lock_unlock(&sess.lock)
		if !sqlite.lock_exclusive(&sess.lock) {
			return {}, .Lock_Error
		}

		do_build := force_rebuild
	// Re-check if another process already built a healthy DB while we waited for LOCK_EX.
	if !do_build {
		chk_db, chk_rc, _ := _open_readonly_with_fallback(eo.db_path, true, alloc)
		if chk_rc == .OK {
			healthy := _db_is_healthy_and_matching(&chk_db, eo.config_hash)
			_ = sqlite.close(&chk_db)
			if !healthy {
				do_build = true
			}
		} else {
			do_build = true
		}
	}

		if do_build {
			build_res, b_err := _atomic_cold_build(&eo, &env, walk_res.entries, alloc)
			if b_err != .None {
				return {}, b_err
			}
			// Downgrade LOCK_EX -> unlock -> LOCK_SH for read phase.
			sqlite.lock_unlock(&sess.lock)
			if !sqlite.lock_shared(&sess.lock) {
				return {}, .Lock_Error
			}
			db, rc, imm := _open_readonly_with_fallback(eo.db_path, true, alloc)
			if rc != .OK {
				return {}, .DB_Error
			}
			sess.db = db
			sess.sync_res = build_res
			sess.sync_res.readonly_immutable = imm
			sess.sync_res.caveats = _read_caveats(&sess.db, imm)
			sess.sync_res.elapsed_ms = i64(time.duration_milliseconds(time.tick_since(t0)))
			success = true
			return sess, .None
		}

		// Sibling process already built DB: downgrade to LOCK_SH and open RO.
		sqlite.lock_unlock(&sess.lock)
		if !sqlite.lock_shared(&sess.lock) {
			return {}, .Lock_Error
		}
		db, rc, imm := _open_readonly_with_fallback(eo.db_path, true, alloc)
		if rc != .OK {
			return {}, .DB_Error
		}
		ro_db = db
		ro_immutable = imm
	}

	// Zero-Write Fast Path Check (Red-Team B3):
	// Compare walked files & manifests against the open READONLY database.
	db_files := _load_db_file_stats(&ro_db, &work_arena)
	manifests_changed := _manifests_differ(&ro_db, env.manifests, &scratch)
	diff := _compute_file_diff(&work_arena, walk_res.entries, db_files, time.now()._nsec)

	// If every candidate in `diff.modified` was ONLY flagged due to the 2s racy-stat window
	// (identical stat tuple) and its content hash still matches DB, stay on the zero-write
	// READONLY fast path with zero WAL writes and zero `meta.generation` churn!
	if len(diff.added) == 0 && len(diff.deleted) == 0 && !manifests_changed && len(diff.modified) > 0 {
		all_racy_clean := true
		for wi in diff.modified {
			ent := walk_res.entries[wi]
			row := db_files[ent.rel_path]
			if !_entry_stat_matches_db_row(ent, row) || !_verify_entry_matches_db_row(ent, row, eo.max_file_size, alloc) {
				all_racy_clean = false
				break
			}
		}
		if all_racy_clean {
			diff.unchanged += i64(len(diff.modified))
			clear(&diff.modified)
		}
	}

	if len(diff.added) == 0 && len(diff.modified) == 0 && len(diff.deleted) == 0 && !manifests_changed {
		// CLEAN FAST PATH! Zero writes, stays open in pure READONLY mode!
		sess.db = ro_db
		sess.sync_res = Sync_Result{
			total_files        = i64(len(walk_res.entries)),
			unchanged_files    = diff.unchanged,
			fast_path          = true,
			readonly_immutable = ro_immutable,
			caveats            = _read_caveats(&sess.db, ro_immutable),
			elapsed_ms         = i64(time.duration_milliseconds(time.tick_since(t0))),
		}
		sess.sync_res.generation, _ = _read_meta_i64(&sess.db, "generation")
		success = true
		return sess, .None
	}

	if ro_immutable {
		// Cannot write on immutable FS; return existing read-only index with caveat.
		sess.db = ro_db
		sess.sync_res = Sync_Result{
			total_files        = _query_count(&sess.db, "SELECT COUNT(*) FROM files;"),
			unchanged_files    = diff.unchanged,
			fast_path          = true,
			readonly_immutable = true,
			caveats            = _read_caveats(&sess.db, true),
			elapsed_ms         = i64(time.duration_milliseconds(time.tick_since(t0))),
		}
		sess.sync_res.generation, _ = _read_meta_i64(&sess.db, "generation")
		success = true
		return sess, .None
	}

	expected_gen, _ := _read_meta_i64(&ro_db, "generation")
	_ = sqlite.close(&ro_db)
	ro_db = {}

	// Incremental Update under LOCK_SH + single atomic WAL `BEGIN IMMEDIATE` transaction (B1, I4, I7).
	inc_res, inc_err := _incremental_sync_tx(&eo, &env, walk_res.entries, db_files, &diff, manifests_changed, expected_gen, alloc)
	if inc_err != .None {
		return {}, inc_err
	}

	final_db, final_rc, final_imm := _open_readonly_with_fallback(eo.db_path, true, alloc)
	if final_rc != .OK {
		return {}, .DB_Error
	}
	sess.db = final_db
	sess.sync_res = inc_res
	sess.sync_res.readonly_immutable = final_imm
	sess.sync_res.caveats = _read_caveats(&sess.db, final_imm)
	sess.sync_res.elapsed_ms = i64(time.duration_milliseconds(time.tick_since(t0)))
	success = true
	return sess, .None
}

// =============================================================================
// Read-Only Opening with WAL Recovery & Immutable Fallback (Red-Team B3)
// =============================================================================

@(private = "package", require_results)
_open_readonly_with_fallback :: proc(
	db_path: string,
	allow_rw_recovery: bool,
	alloc: mem.Allocator,
) -> (db: sqlite.DB, rc: sqlite.Result_Code, is_immutable: bool) {
	if !os.exists(db_path) {
		return {}, .ERROR, false
	}

	ro_flags := sqlite.Open_Flags{.Read_Only, .No_Follow, .Ex_Res_Code}
	max_attempts := 8 if allow_rw_recovery else 1

	for attempt in 0 ..< max_attempts {
		db, rc = sqlite.open(db_path, ro_flags, alloc)
		if rc == .OK {
			_ = sqlite.busy_timeout(&db, 5000)
			// Probe readability (`PRAGMA user_version`) to detect READONLY_RECOVERY / CANTINIT / CORRUPT immediately!
			stmt, _, prc := sqlite.prepare(&db, "PRAGMA user_version;")
			if prc == .OK {
				src := sqlite.step(&stmt)
				_ = sqlite.finalize(&stmt)
				if src == .ROW || src == .DONE {
					return db, .OK, false
				}
				rc = src
			} else {
				rc = prc
			}
			_ = sqlite.close(&db)
			db = {}
		}

		// Case 1: WAL needs recovery (`READONLY_RECOVERY` / `READONLY_CANTINIT` on clean closed WAL without `-shm`)
		// -> Open brief RW handle to initialize/recover `-shm`, open & attach `db2` RO WHILE `rw_db` is still open
		//    (so SQLite does NOT unlink `-shm` before `db2` attaches!), then close `rw_db`!
		if (rc == .READONLY_RECOVERY || rc == .READONLY_CANTINIT || sqlite.primary_result_code(rc) == .BUSY || sqlite.primary_result_code(rc) == .LOCKED) && allow_rw_recovery {
			rw_db, rw_rc := sqlite.open(db_path, sqlite.Open_Flags{.Read_Write, .No_Follow, .Ex_Res_Code}, alloc)
			if rw_rc == .OK {
				_ = sqlite.busy_timeout(&rw_db, 5000)
				if sqlite.exec(&rw_db, "PRAGMA user_version;", alloc) == .OK {
					db2, rc2 := sqlite.open(db_path, ro_flags, alloc)
					if rc2 == .OK {
						_ = sqlite.busy_timeout(&db2, 5000)
						stmt2, _, prc2 := sqlite.prepare(&db2, "PRAGMA user_version;")
						if prc2 == .OK {
							src2 := sqlite.step(&stmt2)
							_ = sqlite.finalize(&stmt2)
							if src2 == .ROW || src2 == .DONE {
								_ = sqlite.close(&rw_db)
								return db2, .OK, false
							}
						}
						_ = sqlite.close(&db2)
					}
				}
				_ = sqlite.close(&rw_db)
			}
			if attempt + 1 < max_attempts {
				time.sleep(2 * time.Millisecond)
				continue
			}
		}

		break
	}

	// Case 2: Read-only directory / cannot create `-shm` (`READONLY_CANTINIT` / `READONLY_DIRECTORY` / `CANTOPEN` / `IOERR_SHMOPEN`)
	// -> Fallback to `file:<encoded>?immutable=1` ONLY when `-wal` is absent or 0-byte!
	prim := sqlite.primary_result_code(rc)
	if rc == .READONLY_CANTINIT || rc == .READONLY_DIRECTORY || rc == .READONLY_RECOVERY ||
	   prim == .READONLY || prim == .CANTOPEN || prim == .IOERR || prim == .PERM {
		wal_path, wok := _concat2(db_path, "-wal", alloc)
		if wok {
			defer delete(wal_path, alloc)
			wal_st := _stat_path(wal_path, alloc)
			if !wal_st.ok || wal_st.size_bytes == 0 {
				uri, uok := _build_immutable_uri(db_path, alloc)
				if uok {
					defer delete(uri, alloc)
					imm_flags := sqlite.Open_Flags{.Read_Only, .Uri, .No_Follow, .Ex_Res_Code}
					imm_db, imm_rc := sqlite.open(uri, imm_flags, alloc)
					if imm_rc == .OK {
						chk_stmt, _, chk_prc := sqlite.prepare(&imm_db, "PRAGMA user_version;")
						if chk_prc == .OK {
							chk_src := sqlite.step(&chk_stmt)
							_ = sqlite.finalize(&chk_stmt)
							if chk_src == .ROW || chk_src == .DONE {
								return imm_db, .OK, true
							}
						}
						_ = sqlite.close(&imm_db)
					}
				}
			}
		}
	}

	return {}, rc, false
}

@(private = "file", require_results)
_build_immutable_uri :: proc(path: string, alloc: mem.Allocator) -> (string, bool) {
	b: strings.Builder
	strings.builder_init_len_cap(&b, 0, len(path) + 32, alloc)
	_ = strings.write_string(&b, "file:")
	for i in 0 ..< len(path) {
		ch := path[i]
		if ch == '?' {
			_ = strings.write_string(&b, "%3f")
		} else if ch == '#' {
			_ = strings.write_string(&b, "%23")
		} else if ch == '%' {
			_ = strings.write_string(&b, "%25")
		} else {
			_ = strings.write_byte(&b, ch)
		}
	}
	_ = strings.write_string(&b, "?immutable=1")
	return strings.to_string(b), true
}

@(private = "file", require_results)
_concat2 :: proc(a, b: string, alloc: mem.Allocator) -> (string, bool) {
	buf, err := make([]u8, len(a) + len(b), alloc)
	if err != .None {
		return "", false
	}
	copy(buf[:len(a)], a)
	copy(buf[len(a):], b)
	return string(buf), true
}

@(private = "file", require_results)
_db_is_healthy_and_matching :: proc(db: ^sqlite.DB, expected_config_hash: u64) -> bool {
	uv, ok := _read_user_version(db)
	if !ok || uv != SCHEMA_VERSION {
		return false
	}
	cfg_h, has_h := _read_meta_u64(db, "config_hash")
	if !has_h || cfg_h != expected_config_hash {
		return false
	}
	// Quick structural check that `files` and `fts_symbols` exist and are readable.
	stmt, _, rc := sqlite.prepare(db, "SELECT COUNT(*) FROM files;")
	if rc != .OK {
		return false
	}
	s_rc := sqlite.step(&stmt)
	_ = sqlite.finalize(&stmt)
	return s_rc == .ROW
}

// =============================================================================
// Parallel File Content Verification & Extraction (Outside SQLite Lock!)
// =============================================================================

@(private = "file")
_Extract_Worker_Slot :: struct #align(64) {
	scratch: arena.Arena,
}

@(private = "file")
_run_parallel_extraction :: proc(
	jobs: []_Extract_Job,
	max_file_size: i64,
	include_locals: bool,
	requested_threads: int,
	heap_alloc: mem.Allocator,
) {
	if len(jobs) == 0 {
		return
	}

	worker_count := _resolve_worker_count(requested_threads, len(jobs))
	if worker_count <= 1 || len(jobs) < 4 {
		// Fast serial path (avoids thread pool overhead on 1-3 incremental edits!).
		scratch: arena.Arena
		if err := arena.init(&scratch, {mode = .Growing_VM, reserve_size = 4 * mem.Megabyte}); err != nil {
			return
		}
		defer arena.destroy(&scratch)

		for &job in jobs {
			_extract_one_job(&job, &scratch, max_file_size, include_locals, heap_alloc)
			arena.reset(&scratch)
		}
		return
	}

	shared_next := int(0)

	Task_Ctx :: struct {
		jobs:           []_Extract_Job,
		next_idx:       ^int,
		max_file_size:  i64,
		include_locals: bool,
		heap_alloc:     mem.Allocator,
	}

	tctx := Task_Ctx{
		jobs           = jobs,
		next_idx       = &shared_next,
		max_file_size  = max_file_size,
		include_locals = include_locals,
		heap_alloc     = heap_alloc,
	}

	pool: thread.Pool
	thread.pool_init(&pool, heap_alloc, worker_count)
	defer thread.pool_destroy(&pool)

	worker_proc :: proc(task: thread.Task) {
		tc := (^Task_Ctx)(task.data)
		slot: _Extract_Worker_Slot
		if err := arena.init(&slot.scratch, {mode = .Growing_VM, reserve_size = 4 * mem.Megabyte}); err != nil {
			return
		}
		defer arena.destroy(&slot.scratch)

		for {
			idx := sync.atomic_add(tc.next_idx, 1)
			if idx >= len(tc.jobs) {
				break
			}
			_extract_one_job(&tc.jobs[idx], &slot.scratch, tc.max_file_size, tc.include_locals, tc.heap_alloc)
			arena.reset(&slot.scratch)
		}
	}

	for w in 0 ..< worker_count {
		thread.pool_add_task(&pool, heap_alloc, worker_proc, &tctx, w)
	}
	thread.pool_start(&pool)
	thread.pool_finish(&pool)
}

// Chunk size for cold-build parallel extraction so worker output arenas stay bounded
// and `vm.max_map_count` stays O(workers) instead of O(N files).
MAP_EXTRACT_BATCH_SIZE :: 512

@(private = "file")
_run_parallel_extraction_batched :: proc(
	jobs: []_Extract_Job,
	worker_out_arenas: []arena.Arena,
	worker_scratch_arenas: []arena.Arena,
	max_file_size: i64,
	include_locals: bool,
	heap_alloc: mem.Allocator,
) {
	if len(jobs) == 0 || len(worker_out_arenas) == 0 {
		return
	}

	worker_count := min(len(worker_out_arenas), len(jobs))
	if worker_count <= 1 || len(jobs) < 4 {
		for &job in jobs {
			_extract_one_job_into(&job, &worker_out_arenas[0], &worker_scratch_arenas[0], max_file_size, include_locals, heap_alloc)
			arena.reset(&worker_scratch_arenas[0])
		}
		return
	}

	shared_next := int(0)

	Batch_Task_Ctx :: struct {
		jobs:                  []_Extract_Job,
		worker_out_arenas:     []arena.Arena,
		worker_scratch_arenas: []arena.Arena,
		next_idx:              ^int,
		max_file_size:         i64,
		include_locals:        bool,
		heap_alloc:            mem.Allocator,
	}

	tctx := Batch_Task_Ctx{
		jobs                  = jobs,
		worker_out_arenas     = worker_out_arenas,
		worker_scratch_arenas = worker_scratch_arenas,
		next_idx              = &shared_next,
		max_file_size         = max_file_size,
		include_locals        = include_locals,
		heap_alloc            = heap_alloc,
	}

	pool: thread.Pool
	thread.pool_init(&pool, heap_alloc, worker_count)
	defer thread.pool_destroy(&pool)

	batch_worker_proc :: proc(task: thread.Task) {
		tc := (^Batch_Task_Ctx)(task.data)
		wid := task.user_index
		out_a := &tc.worker_out_arenas[wid]
		scr_a := &tc.worker_scratch_arenas[wid]

		for {
			idx := sync.atomic_add(tc.next_idx, 1)
			if idx >= len(tc.jobs) {
				break
			}
			_extract_one_job_into(&tc.jobs[idx], out_a, scr_a, tc.max_file_size, tc.include_locals, tc.heap_alloc)
			arena.reset(scr_a)
		}
	}

	for w in 0 ..< worker_count {
		thread.pool_add_task(&pool, heap_alloc, batch_worker_proc, &tctx, w)
	}
	thread.pool_start(&pool)
	thread.pool_finish(&pool)
}

@(private = "file")
_extract_one_job :: proc(
	job: ^_Extract_Job,
	scratch: ^arena.Arena,
	max_file_size: i64,
	include_locals: bool,
	heap_alloc: mem.Allocator,
) {
	if aerr := arena.init(&job.out_arena, {mode = .Growing_VM, reserve_size = 128 * mem.Kilobyte}); aerr != nil {
		job.skipped_vanish = true
		return
	}
	_extract_one_job_into(job, &job.out_arena, scratch, max_file_size, include_locals, heap_alloc)
}

@(private = "file")
_extract_one_job_into :: proc(
	job: ^_Extract_Job,
	out_arena: ^arena.Arena,
	scratch: ^arena.Arena,
	max_file_size: i64,
	include_locals: bool,
	heap_alloc: mem.Allocator,
) {
	data, st, _, skip := _read_file_verified(job.abs_path, max_file_size, heap_alloc)
	if skip == .Not_Found || skip == .Not_Regular || skip == .IO_Error {
		job.skipped_vanish = true
		return
	}
	job.new_stat = st

	if skip == .Too_Large || skip == .Binary {
		reason := "large" if skip == .Too_Large else "binary"
		if job.existing_id > 0 && job.old_skipped_reason == reason && st.size_bytes == job.old_stat.size_bytes {
			job.stat_only = true
			return
		}
		job.extracted = Extracted_File{
			rel_path       = _clone_arena_str(out_arena, job.rel_path),
			abs_path       = _clone_arena_str(out_arena, job.abs_path),
			dir_path       = _clone_arena_str(out_arena, _rel_dir_of(job.rel_path)),
			language       = workspace.file_kind_name(job.file_kind),
			file_kind      = job.file_kind,
			size_bytes     = st.size_bytes,
			mtime_ns       = st.mtime_ns,
			ctime_ns       = st.ctime_ns,
			dev            = st.dev,
			ino            = st.ino,
			skipped_reason = reason,
			skipped_large  = skip == .Too_Large,
			skipped_binary = skip == .Binary,
		}
		return
	}
	defer delete(data, heap_alloc)

	content_hash := _xxh3_64_bytes(data)

	// Content-hash fast skip (e.g. `touch` or clock skew on existing unchanged file)!
	if job.existing_id > 0 && len(job.old_skipped_reason) == 0 && content_hash == job.old_hash {
		job.stat_only = true
		return
	}

	text := string(data)
	ef: Extracted_File
	if idxr, ok := find_indexer(job.file_kind); ok {
		ef = idxr.extract(out_arena, scratch, job.abs_path, job.rel_path, text, job.file_kind, include_locals)
	} else {
		ef = _make_empty_extracted_file(out_arena, job.abs_path, job.rel_path, text, job.file_kind, 0)
	}
	ef.size_bytes = st.size_bytes
	ef.mtime_ns = st.mtime_ns
	ef.ctime_ns = st.ctime_ns
	ef.dev = st.dev
	ef.ino = st.ino
	ef.content_hash = content_hash
	job.extracted = ef
}

@(private = "file", require_results)
_resolve_worker_count :: proc(requested: int, job_count: int) -> int {
	n := requested
	if n <= 0 {
		cores := os.get_processor_core_count()
		if cores <= 0 {
			cores = 4
		}
		n = min(cores, 8)
	}
	n = clamp(n, 1, 16)
	if n > job_count {
		n = job_count
	}
	return max(n, 1)
}

@(private = "file")
_destroy_extract_jobs :: proc(jobs: []_Extract_Job) {
	for &job in jobs {
		arena.destroy(&job.out_arena)
	}
}

// =============================================================================
// Atomic Cold Build / Rebuild (DELETE Mode -> Unlink Orphan WAL/SHM -> Rename -> WAL, B2!)
// =============================================================================

@(private = "file", require_results)
_atomic_cold_build :: proc(
	eo: ^_Effective_Opts,
	env: ^Workspace_Graph_Env,
	walk_entries: []workspace.Walk_Entry,
	alloc: mem.Allocator,
) -> (Sync_Result, Map_Error) {
	// 1. Build into temp DB in DELETE journal mode so rename is clean and atomic!
	tmp_name := fmt.aprintf("index.v1.tmp.%d.sqlite", _current_pid(), allocator = alloc)
	defer delete(tmp_name, alloc)
	tmp_path, tp_ok := _join_path_alloc(eo.map_dir_abs, tmp_name, alloc)
	if !tp_ok {
		return {}, .OOM
	}
	defer delete(tmp_path, alloc)
	_ = os.remove(tmp_path)

	db, rc := sqlite.open(tmp_path, sqlite.Open_Flags{.Read_Write, .Create, .No_Follow, .Ex_Res_Code}, alloc)
	if rc != .OK {
		return {}, .DB_Error
	}

	if _init_schema(&db, alloc) != .OK {
		_ = sqlite.close(&db)
		_ = os.remove(tmp_path)
		return {}, .DB_Error
	}
	if sqlite.exec(&db, "PRAGMA journal_mode = DELETE; PRAGMA synchronous = OFF; PRAGMA foreign_keys = ON;", alloc) != .OK {
		_ = sqlite.close(&db)
		_ = os.remove(tmp_path)
		return {}, .DB_Error
	}

	if sqlite.exec(&db, "BEGIN IMMEDIATE;", alloc) != .OK {
		_ = sqlite.close(&db)
		_ = os.remove(tmp_path)
		return {}, .DB_Error
	}

	tx_scratch: arena.Arena
	if serr := arena.init(&tx_scratch, {mode = .Growing_VM, reserve_size = 4 * mem.Megabyte}); serr != nil {
		_ = sqlite.exec(&db, "ROLLBACK;", alloc)
		_ = sqlite.close(&db)
		_ = os.remove(tmp_path)
		return {}, .OOM
	}
	defer arena.destroy(&tx_scratch)

	// 2. Populate DB in bounded batches of `MAP_EXTRACT_BATCH_SIZE` reusing 1 output arena per worker.
	added, tx_err := _populate_cold_db_chunked(&db, &tx_scratch, eo, env, walk_entries, alloc)
	if tx_err != .None {
		_ = sqlite.exec(&db, "ROLLBACK;", alloc)
		_ = sqlite.close(&db)
		_ = os.remove(tmp_path)
		return {}, tx_err
	}

	if sqlite.exec(&db, "COMMIT;", alloc) != .OK {
		_ = sqlite.exec(&db, "ROLLBACK;", alloc)
		_ = sqlite.close(&db)
		_ = os.remove(tmp_path)
		return {}, .DB_Error
	}

	if sqlite.close(&db) != .OK {
		_ = os.remove(tmp_path)
		return {}, .DB_Error
	}

	// 3. Red-Team B2: Unlink orphan `-wal` & `-shm` before atomic rename, then switch to WAL!
	if wal_p, wok := _concat2(eo.db_path, "-wal", alloc); wok {
		_ = os.remove(wal_p)
		delete(wal_p, alloc)
	}
	if shm_p, sok := _concat2(eo.db_path, "-shm", alloc); sok {
		_ = os.remove(shm_p)
		delete(shm_p, alloc)
	}
	if rerr := os.rename(tmp_path, eo.db_path); rerr != nil {
		_ = os.remove(tmp_path)
		return {}, .DB_Error
	}

	wal_db, wrc := sqlite.open(eo.db_path, sqlite.Open_Flags{.Read_Write, .No_Follow, .Ex_Res_Code}, alloc)
	if wrc != .OK {
		return {}, .DB_Error
	}
	_ = sqlite.exec(&wal_db, "PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL;", alloc)
	_ = sqlite.close(&wal_db)

	return Sync_Result{
		total_files = added,
		added_files = added,
		generation  = 1,
		rebuilt     = true,
	}, .None
}

@(private = "file", require_results)
_populate_cold_db_chunked :: proc(
	db: ^sqlite.DB,
	scratch: ^arena.Arena,
	eo: ^_Effective_Opts,
	env: ^Workspace_Graph_Env,
	walk_entries: []workspace.Walk_Entry,
	alloc: mem.Allocator,
) -> (total_added: i64, err: Map_Error) {
	salloc := arena.allocator(scratch)

	// Pass 1: Pre-insert lightweight file rows for all walked paths so cross-file edge
	// resolution has the complete `file_id_by_abs` table BEFORE chunked extraction starts.
	file_ids := make([]i64, len(walk_entries), salloc)
	is_entry_flags := make([]bool, len(walk_entries), salloc)
	is_test_flags := make([]bool, len(walk_entries), salloc)
	file_id_by_abs := make(map[string]i64, len(walk_entries) + 8, salloc)
	all_file_entries := make([dynamic]_DB_File_Path_Entry, 0, len(walk_entries), salloc)

	for ent, wi in walk_entries {
		is_test := _classify_file_test(ent.rel_path, eo.test_patterns)
		is_entry := _classify_file_entry(scratch, env, ent.rel_path, ent.abs_path, is_test, eo.entry_points)
		is_test_flags[wi] = is_test
		is_entry_flags[wi] = is_entry

		placeholder := Extracted_File{
			rel_path   = ent.rel_path,
			abs_path   = ent.abs_path,
			dir_path   = _rel_dir_of(ent.rel_path),
			language   = workspace.file_kind_name(ent.kind),
			file_kind  = ent.kind,
			size_bytes = ent.size_bytes,
			mtime_ns   = ent.mtime_ns,
			ctime_ns   = ent.ctime_ns,
			dev        = ent.dev,
			ino        = ent.ino,
		}
		fid, ok := _upsert_file_row(db, &placeholder, is_entry, is_test)
		if !ok {
			return 0, .DB_Error
		}
		file_ids[wi] = fid
		file_id_by_abs[ent.abs_path] = fid
		_, _ = append(&all_file_entries, _DB_File_Path_Entry{
			id       = fid,
			rel_path = ent.rel_path,
			abs_path = ent.abs_path,
		})
	}

	// Pass 2: Extract & insert files in bounded batches (`MAP_EXTRACT_BATCH_SIZE = 512`),
	// reusing 1 persistent output arena + 1 scratch arena per worker thread across all batches!
	if len(walk_entries) > 0 {
		batch_cap := min(len(walk_entries), MAP_EXTRACT_BATCH_SIZE)
		worker_count := _resolve_worker_count(eo.threads, batch_cap)

		worker_out_arenas, oa_err := make([]arena.Arena, worker_count, alloc)
		if oa_err != .None {
			return 0, .OOM
		}
		defer {
			for &a in worker_out_arenas {
				arena.destroy(&a)
			}
			delete(worker_out_arenas, alloc)
		}

		worker_scratch_arenas, sa_err := make([]arena.Arena, worker_count, alloc)
		if sa_err != .None {
			return 0, .OOM
		}
		defer {
			for &a in worker_scratch_arenas {
				arena.destroy(&a)
			}
			delete(worker_scratch_arenas, alloc)
		}

		for w in 0 ..< worker_count {
			if aerr := arena.init(&worker_out_arenas[w], {mode = .Growing_VM, reserve_size = 4 * mem.Megabyte}); aerr != nil {
				return 0, .OOM
			}
			if aerr := arena.init(&worker_scratch_arenas[w], {mode = .Growing_VM, reserve_size = 4 * mem.Megabyte}); aerr != nil {
				return 0, .OOM
			}
		}

		batch_jobs, bj_err := make([]_Extract_Job, batch_cap, alloc)
		if bj_err != .None {
			return 0, .OOM
		}
		defer delete(batch_jobs, alloc)

		for batch_start := 0; batch_start < len(walk_entries); batch_start += MAP_EXTRACT_BATCH_SIZE {
			batch_end := min(batch_start + MAP_EXTRACT_BATCH_SIZE, len(walk_entries))
			batch_len := batch_end - batch_start

			for &a in worker_out_arenas {
				arena.reset(&a)
			}
			for &a in worker_scratch_arenas {
				arena.reset(&a)
			}

			for i in 0 ..< batch_len {
				wi := batch_start + i
				ent := walk_entries[wi]
				batch_jobs[i] = _Extract_Job{
					walk_idx  = wi,
					abs_path  = ent.abs_path,
					rel_path  = ent.rel_path,
					file_kind = ent.kind,
				}
			}

			_run_parallel_extraction_batched(
				batch_jobs[:batch_len],
				worker_out_arenas,
				worker_scratch_arenas,
				eo.max_file_size,
				eo.include_locals,
				alloc,
			)

			for i in 0 ..< batch_len {
				job := &batch_jobs[i]
				wi := job.walk_idx
				fid := file_ids[wi]
				if job.skipped_vanish {
					if fid > 0 {
						del_stmt, _, drc := sqlite.prepare(db, "DELETE FROM files WHERE id = ?;")
						if drc != .OK {
							return 0, .DB_Error
						}
						_ = sqlite.bind_int64(&del_stmt, 1, fid)
						_ = sqlite.step(&del_stmt)
						_ = sqlite.finalize(&del_stmt)
						file_ids[wi] = 0
					}
					continue
				}

				updated_fid, ok := _upsert_file_row(db, &job.extracted, is_entry_flags[wi], is_test_flags[wi])
				if !ok {
					return 0, .DB_Error
				}
				if !_write_file_symbols_edges_refs(db, scratch, env, updated_fid, &job.extracted, file_id_by_abs, all_file_entries[:], alloc) {
					return 0, .DB_Error
				}
				total_added += 1
			}
		}
	}

	// Pass 3: Canonical barrel export resolution & cross-file ref linking across ALL files.
	empty_set: map[i64]struct{}
	amb_cnt, link_ok := _relink_canonical_and_refs(db, scratch, empty_set, true)
	if !link_ok {
		return 0, .DB_Error
	}

	// Pass 4: Write `manifests` and `meta`.
	if !_replace_manifests_table(db, env.manifests) {
		return 0, .DB_Error
	}
	if !_write_meta_i64(db, "schema_version", SCHEMA_VERSION) ||
	   !_write_meta_i64(db, "generation", 1) ||
	   !_write_meta_u64(db, "config_hash", eo.config_hash) ||
	   !_write_meta_i64(db, "include_locals", 1 if eo.include_locals else 0) ||
	   !_write_meta_i64(db, "ambiguous_reexports", amb_cnt) ||
	   !_write_cached_caveats(db) {
		return 0, .DB_Error
	}
	return total_added, .None
}

// =============================================================================
// Incremental WAL Sync Transaction (Red-Team B1, B6, I4, I7)
// =============================================================================

@(private = "package", require_results)
_incremental_sync_tx :: proc(
	eo: ^_Effective_Opts,
	env: ^Workspace_Graph_Env,
	walk_entries: []workspace.Walk_Entry,
	initial_db_files: map[string]_DB_File_Row,
	initial_diff: ^_File_Diff,
	initial_manifests_changed: bool,
	initial_gen: i64,
	alloc: mem.Allocator,
) -> (Sync_Result, Map_Error) {
	// 1. Prepare and run parallel extraction OUTSIDE the SQLite write lock!
	total_jobs := len(initial_diff.added) + len(initial_diff.modified)
	jobs, mk_err := make([]_Extract_Job, total_jobs, alloc)
	if mk_err != .None {
		return {}, .OOM
	}
	defer {
		_destroy_extract_jobs(jobs)
		delete(jobs, alloc)
	}

	ji := 0
	for wi in initial_diff.added {
		ent := walk_entries[wi]
		jobs[ji] = _Extract_Job{
			walk_idx  = wi,
			abs_path  = ent.abs_path,
			rel_path  = ent.rel_path,
			file_kind = ent.kind,
		}
		ji += 1
	}
	for wi in initial_diff.modified {
		ent := walk_entries[wi]
		row := initial_db_files[ent.rel_path]
		jobs[ji] = _Extract_Job{
			walk_idx           = wi,
			existing_id        = row.id,
			old_hash           = row.content_hash,
			old_export         = row.export_hash,
			old_skipped_reason = row.skipped_reason,
			old_stat = File_Stat{
				ok         = true,
				size_bytes = row.size_bytes,
				mtime_ns   = row.mtime_ns,
				ctime_ns   = row.ctime_ns,
				dev        = row.dev,
				ino        = row.ino,
			},
			abs_path  = ent.abs_path,
			rel_path  = ent.rel_path,
			file_kind = ent.kind,
		}
		ji += 1
	}

	_run_parallel_extraction(jobs, eo.max_file_size, eo.include_locals, eo.threads, alloc)

	// 2. Open RW connection with required pragmas and execute atomic `BEGIN IMMEDIATE` transaction
	//    with optimistic `meta.generation` concurrency check (up to 3 retries).
	rw_db, rc := sqlite.open(eo.db_path, sqlite.Open_Flags{.Read_Write, .No_Follow, .Ex_Res_Code}, alloc)
	if rc != .OK {
		return {}, .DB_Error
	}
	defer _ = sqlite.close(&rw_db)

	if _configure_rw_connection(&rw_db, alloc) != .OK {
		return {}, .DB_Error
	}

	expected_gen := initial_gen
	deleted_ids := initial_diff.deleted[:]
	unchanged_count := initial_diff.unchanged
	manifests_changed := initial_manifests_changed

	// `state_arena` owns retry-recomputed `deleted_ids` & `live_files` across the retry iteration;
	// NEVER reset it before `_apply_incremental_tx_body` consumes `deleted_ids`!
	state_arena: arena.Arena
	if sa_err := arena.init(&state_arena, {mode = .Growing_VM, reserve_size = 2 * mem.Megabyte}); sa_err != nil {
		return {}, .OOM
	}
	defer arena.destroy(&state_arena)

	tx_scratch: arena.Arena
	if serr := arena.init(&tx_scratch, {mode = .Growing_VM, reserve_size = 4 * mem.Megabyte}); serr != nil {
		return {}, .OOM
	}
	defer arena.destroy(&tx_scratch)

	for attempt in 0 ..< 3 {
		arena.reset(&tx_scratch)

		if sqlite.exec(&rw_db, "BEGIN IMMEDIATE;", alloc) != .OK {
			return {}, .DB_Error
		}

		cur_gen, has_gen := _read_meta_i64(&rw_db, "generation")
		if !has_gen {
			_ = sqlite.exec(&rw_db, "ROLLBACK;", alloc)
			return {}, .DB_Error
		}
		if cur_gen != expected_gen {
			_ = sqlite.exec(&rw_db, "ROLLBACK;", alloc)
			if attempt == 2 {
				return {}, .DB_Error
			}

			// Reload a consistent read snapshot into `state_arena` (NOT `tx_scratch`!).
			arena.reset(&state_arena)
			arena.reset(&tx_scratch)

			if sqlite.exec(&rw_db, "BEGIN DEFERRED;", alloc) != .OK {
				return {}, .DB_Error
			}
			snap_gen, has_snap_gen := _read_meta_i64(&rw_db, "generation")
			if !has_snap_gen {
				_ = sqlite.exec(&rw_db, "ROLLBACK;", alloc)
				return {}, .DB_Error
			}
			live_files := _load_db_file_stats(&rw_db, &state_arena)
			manifests_changed = _manifests_differ(&rw_db, env.manifests, &tx_scratch)
			_ = sqlite.exec(&rw_db, "ROLLBACK;", alloc)

			expected_gen = snap_gen
			live_diff := _compute_file_diff(&state_arena, walk_entries, live_files, time.now()._nsec)
			deleted_ids = live_diff.deleted[:]
			unchanged_count = live_diff.unchanged

			// Competing writer may have already synchronized everything!
			if len(live_diff.added) == 0 && len(live_diff.modified) == 0 && len(live_diff.deleted) == 0 && !manifests_changed {
				return Sync_Result{
					total_files     = i64(len(walk_entries)),
					unchanged_files = unchanged_count,
					generation      = expected_gen,
					fast_path       = true,
				}, .None
			}

			// Rebuild `next_jobs` against `live_diff`: reuse already-extracted payloads ONLY when
			// still valid, and freshly extract any newly-dirty or invalidated `stat_only` files!
			old_by_rel := make(map[string]int, len(jobs) + 8, arena.allocator(&tx_scratch))
			for &old_job, oi in jobs {
				old_by_rel[old_job.rel_path] = oi
			}

			next_total := len(live_diff.added) + len(live_diff.modified)
			next_jobs, next_err := make([]_Extract_Job, next_total, alloc)
			if next_err != .None {
				return {}, .OOM
			}
			reextract_indices := make([dynamic]int, 0, next_total, arena.allocator(&tx_scratch))

			nji := 0
			for wi in live_diff.added {
				ent := walk_entries[wi]
				if old_idx, has_old := old_by_rel[ent.rel_path]; has_old {
					old_j := &jobs[old_idx]
					if !old_j.stat_only && !old_j.skipped_vanish {
						next_jobs[nji] = old_j^
						next_jobs[nji].walk_idx = wi
						next_jobs[nji].existing_id = 0
						next_jobs[nji].old_hash = 0
						next_jobs[nji].old_export = 0
						old_j.out_arena = {}
						nji += 1
						continue
					}
				}
				next_jobs[nji] = _Extract_Job{
					walk_idx  = wi,
					abs_path  = ent.abs_path,
					rel_path  = ent.rel_path,
					file_kind = ent.kind,
				}
				_, _ = append(&reextract_indices, nji)
				nji += 1
			}
			for wi in live_diff.modified {
				ent := walk_entries[wi]
				row := live_files[ent.rel_path]
				row_stat := File_Stat{
					ok         = true,
					size_bytes = row.size_bytes,
					mtime_ns   = row.mtime_ns,
					ctime_ns   = row.ctime_ns,
					dev        = row.dev,
					ino        = row.ino,
				}
				if old_idx, has_old := old_by_rel[ent.rel_path]; has_old {
					old_j := &jobs[old_idx]
					if !old_j.stat_only && !old_j.skipped_vanish {
						next_jobs[nji] = old_j^
						next_jobs[nji].walk_idx = wi
						next_jobs[nji].existing_id = row.id
						next_jobs[nji].old_hash = row.content_hash
						next_jobs[nji].old_export = row.export_hash
						next_jobs[nji].old_skipped_reason = row.skipped_reason
						next_jobs[nji].old_stat = row_stat
						old_j.out_arena = {}
						nji += 1
						continue
					}
					if old_j.stat_only && old_j.old_hash == row.content_hash && old_j.old_skipped_reason == row.skipped_reason {
						next_jobs[nji] = old_j^
						next_jobs[nji].walk_idx = wi
						next_jobs[nji].existing_id = row.id
						next_jobs[nji].old_hash = row.content_hash
						next_jobs[nji].old_export = row.export_hash
						next_jobs[nji].old_skipped_reason = row.skipped_reason
						next_jobs[nji].old_stat = row_stat
						old_j.out_arena = {}
						nji += 1
						continue
					}
				}
				next_jobs[nji] = _Extract_Job{
					walk_idx           = wi,
					existing_id        = row.id,
					old_hash           = row.content_hash,
					old_export         = row.export_hash,
					old_skipped_reason = row.skipped_reason,
					old_stat           = row_stat,
					abs_path           = ent.abs_path,
					rel_path           = ent.rel_path,
					file_kind          = ent.kind,
				}
				_, _ = append(&reextract_indices, nji)
				nji += 1
			}

			// Destroy any un-transferred arenas from previous `jobs` before replacing `jobs`.
			_destroy_extract_jobs(jobs)
			delete(jobs, alloc)
			jobs = next_jobs

			// Extract missing/newly-dirty/invalidated-stat_only jobs OUTSIDE the SQLite lock!
			if len(reextract_indices) > 0 {
				sub_jobs, sub_err := make([]_Extract_Job, len(reextract_indices), alloc)
				if sub_err != .None {
					return {}, .OOM
				}
				for target_idx, si in reextract_indices {
					sub_jobs[si] = jobs[target_idx]
				}
				_run_parallel_extraction(sub_jobs, eo.max_file_size, eo.include_locals, eo.threads, alloc)
				for target_idx, si in reextract_indices {
					jobs[target_idx] = sub_jobs[si]
					sub_jobs[si].out_arena = {}
				}
				delete(sub_jobs, alloc)
			}
			continue
		}

		res, ok := _apply_incremental_tx_body(
			&rw_db,
			&tx_scratch,
			eo,
			env,
			jobs,
			deleted_ids,
			manifests_changed,
			cur_gen,
			i64(len(walk_entries)),
			unchanged_count,
			alloc,
		)
		if !ok {
			_ = sqlite.exec(&rw_db, "ROLLBACK;", alloc)
			return {}, .DB_Error
		}

		if sqlite.exec(&rw_db, "COMMIT;", alloc) != .OK {
			_ = sqlite.exec(&rw_db, "ROLLBACK;", alloc)
			return {}, .DB_Error
		}

		return res, .None
	}

	return {}, .DB_Error
}

@(private = "file", require_results)
_apply_incremental_tx_body :: proc(
	db: ^sqlite.DB,
	scratch: ^arena.Arena,
	eo: ^_Effective_Opts,
	env: ^Workspace_Graph_Env,
	jobs: []_Extract_Job,
	deleted_ids: []i64,
	manifests_changed: bool,
	cur_gen: i64,
	total_walk_files: i64,
	initial_unchanged: i64,
	alloc: mem.Allocator,
) -> (Sync_Result, bool) {
	salloc := arena.allocator(scratch)

	added_count := i64(0)
	updated_count := i64(0)
	stat_only_count := i64(0)
	deleted_count := i64(0)

	added_file_ids := make(map[i64]struct{}, 16, salloc)
	added_dirs := make(map[string]struct{}, 16, salloc)
	updated_file_ids := make(map[i64]struct{}, 16, salloc)
	export_changed_ids := make(map[i64]struct{}, 16, salloc)

	// 1. Collect ALL file IDs to delete (explicitly deleted + vanished previously-indexed files)
	//    BEFORE deleting them so we can discover affected incoming edges, glob owners, and
	//    reverse-edge barrel dependents in O(incoming_edges) via `idx_edges_dst_file`!
	to_delete_set := make(map[i64]struct{}, len(deleted_ids) + 4, salloc)
	for fid in deleted_ids {
		if fid > 0 {
			to_delete_set[fid] = {}
		}
	}
	for &job in jobs {
		if job.skipped_vanish && job.existing_id > 0 {
			to_delete_set[job.existing_id] = {}
		}
	}

	orphaned_edge_ids := make([dynamic]i64, 0, 16, salloc)
	affected_glob_srcs := make(map[i64]struct{}, 8, salloc)
	deleted_closure := make(map[i64]struct{}, 16, salloc)

	if len(to_delete_set) > 0 && !manifests_changed {
		in_stmt, _, in_rc := sqlite.prepare(db, "SELECT id, src_file_id, kind FROM edges WHERE dst_file_id = ?;")
		if in_rc != .OK {
			return {}, false
		}
		for fid in to_delete_set {
			_ = sqlite.reset(&in_stmt)
			_ = sqlite.bind_int64(&in_stmt, 1, fid)
			for sqlite.step(&in_stmt) == .ROW {
				eid := sqlite.column_int64(&in_stmt, 0)
				sfid := sqlite.column_int64(&in_stmt, 1)
				if sfid in to_delete_set {
					continue
				}
				k := sqlite.column_text(&in_stmt, 2)
				if k == "glob_import" {
					affected_glob_srcs[sfid] = {}
				} else {
					_, _ = append(&orphaned_edge_ids, eid)
				}
			}
		}
		_ = sqlite.finalize(&in_stmt)

		_expand_reverse_edge_closure(db, scratch, to_delete_set, &deleted_closure)
		for fid in to_delete_set {
			delete_key(&deleted_closure, fid)
		}
	}

	// Execute file deletions (cascades symbols/edges/refs/fts_symbols; edges targeting deleted
	// files get `dst_file_id = NULL` via `ON DELETE SET NULL`).
	if len(to_delete_set) > 0 {
		del_stmt, _, drc := sqlite.prepare(db, "DELETE FROM files WHERE id = ?;")
		if drc != .OK {
			return {}, false
		}
		defer _ = sqlite.finalize(&del_stmt)

		for fid in to_delete_set {
			_ = sqlite.reset(&del_stmt)
			_ = sqlite.bind_int64(&del_stmt, 1, fid)
			if sqlite.step(&del_stmt) == .DONE && sqlite.changes(db) > 0 {
				deleted_count += 1
			}
		}
	}

	// 2. Apply stat-only updates (content_hash unchanged -> zero re-parse and NO generation bump
	//    when there are no semantic changes!), and upsert file rows for all added/updated files
	//    FIRST so `file_id_by_abs` includes every live file!
	stat_stmt, _, s_rc := sqlite.prepare(db, "UPDATE files SET size_bytes = ?, mtime_ns = ?, ctime_ns = ?, dev = ?, ino = ? WHERE id = ?;")
	if s_rc != .OK {
		return {}, false
	}
	defer _ = sqlite.finalize(&stat_stmt)

	job_file_ids := make([]i64, len(jobs), salloc)
	for &job, ji in jobs {
		if job.skipped_vanish {
			continue
		}
		if job.stat_only {
			stat_changed := !job.old_stat.ok ||
				job.new_stat.size_bytes != job.old_stat.size_bytes ||
				job.new_stat.mtime_ns != job.old_stat.mtime_ns ||
				job.new_stat.ctime_ns != job.old_stat.ctime_ns ||
				job.new_stat.dev != job.old_stat.dev ||
				job.new_stat.ino != job.old_stat.ino
			if stat_changed {
				_ = sqlite.reset(&stat_stmt)
				_ = sqlite.bind_int64(&stat_stmt, 1, job.new_stat.size_bytes)
				_ = sqlite.bind_int64(&stat_stmt, 2, job.new_stat.mtime_ns)
				_ = sqlite.bind_int64(&stat_stmt, 3, job.new_stat.ctime_ns)
				_ = sqlite.bind_int64(&stat_stmt, 4, i64(job.new_stat.dev))
				_ = sqlite.bind_int64(&stat_stmt, 5, i64(job.new_stat.ino))
				_ = sqlite.bind_int64(&stat_stmt, 6, job.existing_id)
				_ = sqlite.step(&stat_stmt)
			}
			stat_only_count += 1
			continue
		}

		is_test := _classify_file_test(job.extracted.rel_path, eo.test_patterns)
		is_entry := _classify_file_entry(scratch, env, job.extracted.rel_path, job.extracted.abs_path, is_test, eo.entry_points)
		fid, ok := _upsert_file_row(db, &job.extracted, is_entry, is_test)
		if !ok {
			return {}, false
		}
		job_file_ids[ji] = fid
		if job.existing_id == 0 {
			added_count += 1
			added_file_ids[fid] = {}
			added_dirs[job.extracted.dir_path] = {}
			export_changed_ids[fid] = {}
		} else {
			updated_count += 1
			updated_file_ids[fid] = {}
			if job.extracted.export_hash != job.old_export {
				export_changed_ids[fid] = {}
			}
		}
	}

	// Fast no-op exit: if zero files were added/updated/deleted and manifests did not change
	// (e.g. no-op `touch` or racy-window content-identical re-check), do NOT bump `meta.generation`
	// and do NOT scan the `files` table!
	did_semantic_change := added_count > 0 || updated_count > 0 || deleted_count > 0 || manifests_changed
	if !did_semantic_change {
		return Sync_Result{
			total_files     = total_walk_files,
			unchanged_files = initial_unchanged + stat_only_count,
			generation      = cur_gen,
		}, true
	}

	new_gen := cur_gen + 1

	// Build complete live `file_id_by_abs` and `all_file_entries` from DB ONLY when needed for
	// resolving edges, expanding globs, or refreshing entry/test flags (skipped on leaf deletes!).
	need_file_table := manifests_changed || added_count > 0 || updated_count > 0 || len(orphaned_edge_ids) > 0 || len(affected_glob_srcs) > 0
	file_id_by_abs := make(map[string]i64, 64 if need_file_table else 0, salloc)
	all_file_entries := make([dynamic]_DB_File_Path_Entry, 0, 64 if need_file_table else 0, salloc)
	if need_file_table {
		q_stmt, _, qrc := sqlite.prepare(db, "SELECT id, rel_path FROM files;")
		if qrc != .OK {
			return {}, false
		}
		defer _ = sqlite.finalize(&q_stmt)
		for sqlite.step(&q_stmt) == .ROW {
			fid := sqlite.column_int64(&q_stmt, 0)
			rel := _clone_arena_str(scratch, sqlite.column_text(&q_stmt, 1))
			abs_p, aerr := arena.alloc_concat(scratch, eo.project_root, "/", rel)
			if aerr != nil {
				continue
			}
			file_id_by_abs[abs_p] = fid
			_, _ = append(&all_file_entries, _DB_File_Path_Entry{
				id       = fid,
				rel_path = rel,
				abs_path = abs_p,
			})
		}
	}

	// 3. Upsert symbols (NEVER `INSERT OR REPLACE`, preserving `symbols.id`!), edges, and refs
	//    for every added/updated file!
	for &job, ji in jobs {
		fid := job_file_ids[ji]
		if fid <= 0 || job.skipped_vanish || job.stat_only {
			continue
		}
		if !_write_file_symbols_edges_refs(db, scratch, env, fid, &job.extracted, file_id_by_abs, all_file_entries[:], alloc) {
			return {}, false
		}
	}

	// 4. Red-Team B2/B3/B6: Incremental Edge Consistency!
	// - If manifests changed: re-resolve ALL non-glob edges, re-expand `glob_import` edges,
	//   & refresh `is_entry`/`is_test` on all files.
	// - If files added: re-resolve `dst_file_id IS NULL` edges (includes any edges orphaned by
	//   deletions in the same tx) + edges whose target dir/parent dir is in `added_dirs`, and
	//   re-expand `glob_import` edges.
	// - If ONLY files deleted (`added_count == 0`): re-resolve ONLY `orphaned_edge_ids` that
	//   pointed to deleted files, and re-expand ONLY `affected_glob_srcs` — O(affected) instead
	//   of scanning all edges!
	reresolved_src_files := make(map[i64]struct{}, 16, salloc)
	if manifests_changed {
		if !_reresolve_db_edges(db, scratch, eo, env, file_id_by_abs, true, added_dirs, &reresolved_src_files) {
			return {}, false
		}
		if !_reexpand_glob_edges(db, scratch, eo, env, all_file_entries[:], added_file_ids, updated_file_ids, nil, &reresolved_src_files, alloc) {
			return {}, false
		}
		if !_refresh_entry_test_flags(db, scratch, eo, env, all_file_entries[:]) {
			return {}, false
		}
	} else if added_count > 0 {
		if !_reresolve_db_edges(db, scratch, eo, env, file_id_by_abs, false, added_dirs, &reresolved_src_files) {
			return {}, false
		}
		if !_reexpand_glob_edges(db, scratch, eo, env, all_file_entries[:], added_file_ids, updated_file_ids, nil, &reresolved_src_files, alloc) {
			return {}, false
		}
	} else if deleted_count > 0 {
		if len(orphaned_edge_ids) > 0 {
			if !_reresolve_specific_edges(db, scratch, eo, env, file_id_by_abs, orphaned_edge_ids[:], &reresolved_src_files) {
				return {}, false
			}
		}
		if len(affected_glob_srcs) > 0 {
			if !_reexpand_glob_edges(db, scratch, eo, env, all_file_entries[:], added_file_ids, updated_file_ids, &affected_glob_srcs, &reresolved_src_files, alloc) {
				return {}, false
			}
		}
	}

	// 5. Red-Team B6/M12: Reverse-Edge Barrel Closure Re-Linking (WITHOUT re-parsing importers!).
	relink_files := make(map[i64]struct{}, 32, salloc)
	for fid in added_file_ids {
		relink_files[fid] = {}
	}
	for fid in updated_file_ids {
		relink_files[fid] = {}
	}
	for fid in reresolved_src_files {
		relink_files[fid] = {}
	}
	for fid in deleted_closure {
		relink_files[fid] = {}
	}

	if manifests_changed {
		// Re-link all cross-file refs cleanly when manifests shifted resolution rules globally.
		amb_cnt, ok := _relink_canonical_and_refs(db, scratch, relink_files, true)
		if !ok {
			return {}, false
		}
		_ = _write_meta_i64(db, "ambiguous_reexports", amb_cnt)
	} else {
		if len(export_changed_ids) > 0 {
			_expand_reverse_edge_closure(db, scratch, export_changed_ids, &relink_files)
		}
		prev_amb, _ := _read_meta_i64(db, "ambiguous_reexports")
		if len(relink_files) > 0 || (deleted_count > 0 && prev_amb > 0) {
			amb_cnt, ok := _relink_canonical_and_refs(db, scratch, relink_files, false, prev_amb > 0)
			if !ok {
				return {}, false
			}
			_ = _write_meta_i64(db, "ambiguous_reexports", amb_cnt)
		}
	}

	if manifests_changed {
		if !_replace_manifests_table(db, env.manifests) {
			return {}, false
		}
	}
	if !_write_cached_caveats(db) {
		return {}, false
	}
	if !_write_meta_i64(db, "generation", new_gen) {
		return {}, false
	}

	return Sync_Result{
		total_files     = total_walk_files,
		added_files     = added_count,
		updated_files   = updated_count,
		deleted_files   = deleted_count,
		unchanged_files = initial_unchanged + stat_only_count,
		generation      = new_gen,
	}, true
}

// =============================================================================
// DB Upsert Helpers (NEVER `INSERT OR REPLACE` on `files` or `symbols` — B1!)
// =============================================================================

@(private = "file", require_results)
_upsert_file_row :: proc(
	db: ^sqlite.DB,
	ef: ^Extracted_File,
	is_entry: bool,
	is_test: bool,
) -> (i64, bool) {
	SQL :: `INSERT INTO files (
		rel_path, dir_path, language, size_bytes, mtime_ns, ctime_ns, dev, ino,
		content_hash, export_hash, line_count, parse_errors, has_dynamic_import,
		is_entry, is_test, skipped_reason
	) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
	ON CONFLICT(rel_path) DO UPDATE SET
		dir_path           = excluded.dir_path,
		language           = excluded.language,
		size_bytes         = excluded.size_bytes,
		mtime_ns           = excluded.mtime_ns,
		ctime_ns           = excluded.ctime_ns,
		dev                = excluded.dev,
		ino                = excluded.ino,
		content_hash       = excluded.content_hash,
		export_hash        = excluded.export_hash,
		line_count         = excluded.line_count,
		parse_errors       = excluded.parse_errors,
		has_dynamic_import = excluded.has_dynamic_import,
		is_entry           = excluded.is_entry,
		is_test            = excluded.is_test,
		skipped_reason     = excluded.skipped_reason
	RETURNING id;`

	stmt, _, rc := sqlite.prepare(db, SQL)
	if rc != .OK {
		return 0, false
	}
	defer _ = sqlite.finalize(&stmt)

	_ = sqlite.bind_text(&stmt, 1, ef.rel_path)
	_ = sqlite.bind_text(&stmt, 2, ef.dir_path)
	_ = sqlite.bind_text(&stmt, 3, ef.language)
	_ = sqlite.bind_int64(&stmt, 4, ef.size_bytes)
	_ = sqlite.bind_int64(&stmt, 5, ef.mtime_ns)
	_ = sqlite.bind_int64(&stmt, 6, ef.ctime_ns)
	_ = sqlite.bind_int64(&stmt, 7, i64(ef.dev))
	_ = sqlite.bind_int64(&stmt, 8, i64(ef.ino))
	_ = sqlite.bind_int64(&stmt, 9, i64(ef.content_hash))
	_ = sqlite.bind_int64(&stmt, 10, i64(ef.export_hash))
	_ = sqlite.bind_int64(&stmt, 11, i64(ef.line_count))
	_ = sqlite.bind_int64(&stmt, 12, i64(ef.parse_errors))
	_ = sqlite.bind_int64(&stmt, 13, 1 if ef.has_dynamic_import else 0)
	_ = sqlite.bind_int64(&stmt, 14, 1 if is_entry else 0)
	_ = sqlite.bind_int64(&stmt, 15, 1 if is_test else 0)
	_ = sqlite.bind_text(&stmt, 16, ef.skipped_reason)

	if sqlite.step(&stmt) != .ROW {
		return 0, false
	}
	return sqlite.column_int64(&stmt, 0), true
}

@(private = "file", require_results)
_write_file_symbols_edges_refs :: proc(
	db: ^sqlite.DB,
	scratch: ^arena.Arena,
	env: ^Workspace_Graph_Env,
	file_id: i64,
	ef: ^Extracted_File,
	file_id_by_abs: map[string]i64,
	all_files: []_DB_File_Path_Entry,
	alloc: mem.Allocator,
) -> bool {
	tmp := arena.temp_begin(scratch)
	defer arena.temp_end(tmp)
	salloc := arena.allocator(scratch)

	// 1. Collect pre-existing symbol IDs for `file_id` so we only DELETE genuinely removed keys (B1!).
	old_sym_ids := make([dynamic]i64, 0, 32, salloc)
	{
		q_stmt, _, qrc := sqlite.prepare(db, "SELECT id FROM symbols WHERE file_id = ?;")
		if qrc != .OK {
			return false
		}
		_ = sqlite.bind_int64(&q_stmt, 1, file_id)
		for sqlite.step(&q_stmt) == .ROW {
			_, _ = append(&old_sym_ids, sqlite.column_int64(&q_stmt, 0))
		}
		_ = sqlite.finalize(&q_stmt)
	}

	// 2. Upsert every extracted symbol via `ON CONFLICT(file_id, symbol_key) DO UPDATE ... RETURNING id`!
	SYM_UPSERT_SQL :: `INSERT INTO symbols (
		file_id, symbol_key, name, qualname, kind, visibility, ns, export_name,
		parent_id, start_line, start_col, end_line, end_col, byte_start, byte_end,
		signature, doc, search_tokens, is_async, is_default,
		cognitive_complexity, cyclomatic_complexity, max_nesting, param_count
	) VALUES (?, ?, ?, ?, ?, ?, ?, ?, NULL, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
	ON CONFLICT(file_id, symbol_key) DO UPDATE SET
		name                  = excluded.name,
		qualname              = excluded.qualname,
		kind                  = excluded.kind,
		visibility            = excluded.visibility,
		ns                    = excluded.ns,
		export_name           = excluded.export_name,
		parent_id             = NULL,
		canonical_symbol_id   = NULL,
		start_line            = excluded.start_line,
		start_col             = excluded.start_col,
		end_line              = excluded.end_line,
		end_col               = excluded.end_col,
		byte_start            = excluded.byte_start,
		byte_end              = excluded.byte_end,
		signature             = excluded.signature,
		doc                   = excluded.doc,
		search_tokens         = excluded.search_tokens,
		is_async              = excluded.is_async,
		is_default            = excluded.is_default,
		cognitive_complexity  = excluded.cognitive_complexity,
		cyclomatic_complexity = excluded.cyclomatic_complexity,
		max_nesting           = excluded.max_nesting,
		param_count           = excluded.param_count
	RETURNING id;`

	sym_ids := make([]i64, len(ef.symbols), salloc)
	live_sym_set := make(map[i64]struct{}, len(ef.symbols) + 4, salloc)

	if len(ef.symbols) > 0 {
		ustmt, _, urc := sqlite.prepare(db, SYM_UPSERT_SQL)
		if urc != .OK {
			return false
		}
		defer _ = sqlite.finalize(&ustmt)

		for &sym, si in ef.symbols {
			toks := build_search_tokens(sym.name, sym.qualname, sym.doc, ef.rel_path, alloc)
			defer if len(toks) > 0 {
				delete(toks, alloc)
			}

			_ = sqlite.reset(&ustmt)
			_ = sqlite.bind_int64(&ustmt, 1, file_id)
			_ = sqlite.bind_text(&ustmt, 2, sym.symbol_key)
			_ = sqlite.bind_text(&ustmt, 3, sym.name)
			_ = sqlite.bind_text(&ustmt, 4, sym.qualname)
			_ = sqlite.bind_text(&ustmt, 5, symbol_kind_name(sym.kind))
			_ = sqlite.bind_text(&ustmt, 6, visibility_name(sym.visibility))
			_ = sqlite.bind_text(&ustmt, 7, target_ns_name(sym.ns))
			if sym.has_export && len(sym.export_name) > 0 {
				_ = sqlite.bind_text(&ustmt, 8, sym.export_name)
			} else {
				_ = sqlite.bind_null(&ustmt, 8)
			}
			_ = sqlite.bind_int64(&ustmt, 9, i64(sym.start_line))
			_ = sqlite.bind_int64(&ustmt, 10, i64(sym.start_col))
			_ = sqlite.bind_int64(&ustmt, 11, i64(sym.end_line))
			_ = sqlite.bind_int64(&ustmt, 12, i64(sym.end_col))
			_ = sqlite.bind_int64(&ustmt, 13, i64(sym.byte_start))
			_ = sqlite.bind_int64(&ustmt, 14, i64(sym.byte_end))
			_ = sqlite.bind_text(&ustmt, 15, sym.signature)
			_ = sqlite.bind_text(&ustmt, 16, sym.doc)
			_ = sqlite.bind_text(&ustmt, 17, toks)
			_ = sqlite.bind_int64(&ustmt, 18, 1 if sym.is_async else 0)
			_ = sqlite.bind_int64(&ustmt, 19, 1 if sym.is_default else 0)
			_ = sqlite.bind_int64(&ustmt, 20, i64(sym.cognitive_complexity))
			_ = sqlite.bind_int64(&ustmt, 21, i64(sym.cyclomatic_complexity))
			_ = sqlite.bind_int64(&ustmt, 22, i64(sym.max_nesting))
			_ = sqlite.bind_int64(&ustmt, 23, i64(sym.param_count))

			if sqlite.step(&ustmt) != .ROW {
				return false
			}
			sid := sqlite.column_int64(&ustmt, 0)
			sym_ids[si] = sid
			live_sym_set[sid] = {}
		}

		// Pass 2: Set `parent_id` and local `canonical_symbol_id` links now that all symbol IDs exist.
		pstmt, _, prc := sqlite.prepare(db, "UPDATE symbols SET parent_id = ? WHERE id = ?;")
		if prc != .OK {
			return false
		}
		defer _ = sqlite.finalize(&pstmt)

		cstmt, _, crc := sqlite.prepare(db, "UPDATE symbols SET canonical_symbol_id = ? WHERE id = ?;")
		if crc != .OK {
			return false
		}
		defer _ = sqlite.finalize(&cstmt)

		for &sym, si in ef.symbols {
			if sym.parent_idx != INDEX_NONE && int(sym.parent_idx) < len(sym_ids) {
				pid := sym_ids[sym.parent_idx]
				if pid > 0 && pid != sym_ids[si] {
					_ = sqlite.reset(&pstmt)
					_ = sqlite.bind_int64(&pstmt, 1, pid)
					_ = sqlite.bind_int64(&pstmt, 2, sym_ids[si])
					_ = sqlite.step(&pstmt)
				}
			}
			if sym.has_local_canonical && int(sym.local_canonical_idx) < len(sym_ids) {
				cid := sym_ids[sym.local_canonical_idx]
				if cid > 0 && cid != sym_ids[si] {
					_ = sqlite.reset(&cstmt)
					_ = sqlite.bind_int64(&cstmt, 1, cid)
					_ = sqlite.bind_int64(&cstmt, 2, sym_ids[si])
					_ = sqlite.step(&cstmt)
				}
			}
		}
	}

	// 3. Delete ONLY symbol rows whose `symbol_key` disappeared from this file!
	if len(old_sym_ids) > 0 {
		dstmt, _, drc := sqlite.prepare(db, "DELETE FROM symbols WHERE id = ?;")
		if drc != .OK {
			return false
		}
		defer _ = sqlite.finalize(&dstmt)
		for old_id in old_sym_ids {
			if old_id not_in live_sym_set {
				_ = sqlite.reset(&dstmt)
				_ = sqlite.bind_int64(&dstmt, 1, old_id)
				_ = sqlite.step(&dstmt)
			}
		}
	}

	// 4. Replace outgoing `refs` and `edges` for `file_id`.
	{
		dr, _, drc1 := sqlite.prepare(db, "DELETE FROM refs WHERE src_file_id = ?;")
		if drc1 != .OK {
			return false
		}
		_ = sqlite.bind_int64(&dr, 1, file_id)
		_ = sqlite.step(&dr)
		_ = sqlite.finalize(&dr)

		de, _, drc2 := sqlite.prepare(db, "DELETE FROM edges WHERE src_file_id = ?;")
		if drc2 != .OK {
			return false
		}
		_ = sqlite.bind_int64(&de, 1, file_id)
		_ = sqlite.step(&de)
		_ = sqlite.finalize(&de)
	}

	// 5. Insert resolved outgoing edges.
	EDGE_INS_SQL :: `INSERT INTO edges (
		src_file_id, dst_file_id, kind, specifier, imported_name, exported_name,
		target_kind, is_type_only, line, col
	) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?) RETURNING id;`

	edge_ids := make([]i64, len(ef.edges), salloc)
	if len(ef.edges) > 0 {
		estmt, _, erc := sqlite.prepare(db, EDGE_INS_SQL)
		if erc != .OK {
			return false
		}
		defer _ = sqlite.finalize(&estmt)

		glob_dsts := make([dynamic]i64, 0, 8, salloc)
		for &e, ei in ef.edges {
			if e.kind == .Glob_Import {
				clear(&glob_dsts)
				_expand_glob_edge_targets(scratch, env, ef.abs_path, ef.rel_path, e.glob_positives, e.glob_negatives, all_files, &glob_dsts)
				if len(glob_dsts) == 0 {
					_ = sqlite.reset(&estmt)
					_ = sqlite.bind_int64(&estmt, 1, file_id)
					_ = sqlite.bind_null(&estmt, 2)
					_ = sqlite.bind_text(&estmt, 3, edge_kind_name(e.kind))
					_ = sqlite.bind_text(&estmt, 4, e.specifier)
					_ = sqlite.bind_text(&estmt, 5, e.imported_name)
					_ = sqlite.bind_text(&estmt, 6, e.exported_name)
					_ = sqlite.bind_text(&estmt, 7, target_kind_name(.Virtual))
					_ = sqlite.bind_int64(&estmt, 8, 1 if e.is_type_only else 0)
					_ = sqlite.bind_int64(&estmt, 9, i64(e.line))
					_ = sqlite.bind_int64(&estmt, 10, i64(e.col))
					if sqlite.step(&estmt) == .ROW {
						edge_ids[ei] = sqlite.column_int64(&estmt, 0)
					}
				} else {
					for dst_fid, gi in glob_dsts {
						_ = sqlite.reset(&estmt)
						_ = sqlite.bind_int64(&estmt, 1, file_id)
						_ = sqlite.bind_int64(&estmt, 2, dst_fid)
						_ = sqlite.bind_text(&estmt, 3, edge_kind_name(e.kind))
						_ = sqlite.bind_text(&estmt, 4, e.specifier)
						_ = sqlite.bind_text(&estmt, 5, e.imported_name)
						_ = sqlite.bind_text(&estmt, 6, e.exported_name)
						_ = sqlite.bind_text(&estmt, 7, target_kind_name(.Workspace_File))
						_ = sqlite.bind_int64(&estmt, 8, 1 if e.is_type_only else 0)
						_ = sqlite.bind_int64(&estmt, 9, i64(e.line))
						_ = sqlite.bind_int64(&estmt, 10, i64(e.col))
						if sqlite.step(&estmt) == .ROW && gi == 0 {
							edge_ids[ei] = sqlite.column_int64(&estmt, 0)
						}
					}
				}
				continue
			}

			dst_fid, tkind := _resolve_edge_target(scratch, env, ef.abs_path, ef.rel_path, e.specifier, e.is_dynamic, e.is_type_only, file_id_by_abs)
			_ = sqlite.reset(&estmt)
			_ = sqlite.bind_int64(&estmt, 1, file_id)
			if dst_fid > 0 {
				_ = sqlite.bind_int64(&estmt, 2, dst_fid)
			} else {
				_ = sqlite.bind_null(&estmt, 2)
			}
			_ = sqlite.bind_text(&estmt, 3, edge_kind_name(e.kind))
			_ = sqlite.bind_text(&estmt, 4, e.specifier)
			_ = sqlite.bind_text(&estmt, 5, e.imported_name)
			_ = sqlite.bind_text(&estmt, 6, e.exported_name)
			_ = sqlite.bind_text(&estmt, 7, target_kind_name(tkind))
			_ = sqlite.bind_int64(&estmt, 8, 1 if e.is_type_only else 0)
			_ = sqlite.bind_int64(&estmt, 9, i64(e.line))
			_ = sqlite.bind_int64(&estmt, 10, i64(e.col))
			if sqlite.step(&estmt) != .ROW {
				return false
			}
			edge_ids[ei] = sqlite.column_int64(&estmt, 0)
		}
	}

	// 6. Insert outgoing `refs` (local refs get `dst_symbol_id` immediately; cross-file refs link via `edge_id`).
	REF_INS_SQL :: `INSERT INTO refs (
		src_file_id, src_symbol_id, dst_symbol_id, edge_id,
		target_name, target_ns, kind, confidence, line, col
	) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?);`

	if len(ef.refs) > 0 {
		rstmt, _, rrc := sqlite.prepare(db, REF_INS_SQL)
		if rrc != .OK {
			return false
		}
		defer _ = sqlite.finalize(&rstmt)

		for &r in ef.refs {
			_ = sqlite.reset(&rstmt)
			_ = sqlite.bind_int64(&rstmt, 1, file_id)
			if r.src_sym_idx != INDEX_NONE && int(r.src_sym_idx) < len(sym_ids) && sym_ids[r.src_sym_idx] > 0 {
				_ = sqlite.bind_int64(&rstmt, 2, sym_ids[r.src_sym_idx])
			} else {
				_ = sqlite.bind_null(&rstmt, 2)
			}
			if r.local_dst_sym_idx != INDEX_NONE && int(r.local_dst_sym_idx) < len(sym_ids) && sym_ids[r.local_dst_sym_idx] > 0 {
				_ = sqlite.bind_int64(&rstmt, 3, sym_ids[r.local_dst_sym_idx])
			} else {
				_ = sqlite.bind_null(&rstmt, 3)
			}
			if r.import_edge_idx != INDEX_NONE && int(r.import_edge_idx) < len(edge_ids) && edge_ids[r.import_edge_idx] > 0 {
				_ = sqlite.bind_int64(&rstmt, 4, edge_ids[r.import_edge_idx])
			} else {
				_ = sqlite.bind_null(&rstmt, 4)
			}
			_ = sqlite.bind_text(&rstmt, 5, r.target_name)
			_ = sqlite.bind_text(&rstmt, 6, target_ns_name(r.target_ns))
			_ = sqlite.bind_text(&rstmt, 7, ref_kind_name(r.kind))
			_ = sqlite.bind_text(&rstmt, 8, confidence_name(r.confidence))
			_ = sqlite.bind_int64(&rstmt, 9, i64(r.line))
			_ = sqlite.bind_int64(&rstmt, 10, i64(r.col))
			if sqlite.step(&rstmt) != .DONE {
				return false
			}
		}
	}

	return true
}

// =============================================================================
// Incremental Edge Re-Resolution & Reverse-Edge Barrel Closure (Red-Team B6)
// =============================================================================

@(private = "file", require_results)
_reresolve_db_edges :: proc(
	db: ^sqlite.DB,
	scratch: ^arena.Arena,
	eo: ^_Effective_Opts,
	env: ^Workspace_Graph_Env,
	file_id_by_abs: map[string]i64,
	reresolve_all: bool,
	added_dirs: map[string]struct{},
	out_changed_srcs: ^map[i64]struct{},
) -> bool {
	salloc := arena.allocator(scratch)

	Edge_Row :: struct {
		edge_id:     i64,
		src_file_id: i64,
		src_rel:      string,
		old_dst_id:   i64,
		old_tkind:    string,
		specifier:    string,
		is_dynamic:   bool,
		is_type_only: bool,
	}

	rows := make([dynamic]Edge_Row, 0, 64, salloc)
	sql := `SELECT e.id, e.src_file_id, f.rel_path, COALESCE(dst.dir_path, ''), COALESCE(e.dst_file_id, 0), e.target_kind, e.specifier, e.is_type_only
		FROM edges e
		JOIN files f ON f.id = e.src_file_id
		LEFT JOIN files dst ON dst.id = e.dst_file_id
		WHERE e.kind != 'glob_import';`
	if !reresolve_all {
		if len(added_dirs) > 0 {
			sql = `SELECT e.id, e.src_file_id, f.rel_path, COALESCE(dst.dir_path, ''), COALESCE(e.dst_file_id, 0), e.target_kind, e.specifier, e.is_type_only
				FROM edges e
				JOIN files f ON f.id = e.src_file_id
				LEFT JOIN files dst ON dst.id = e.dst_file_id
				WHERE e.kind != 'glob_import' AND (e.dst_file_id IS NULL OR e.target_kind = 'workspace_file');`
		} else {
			sql = `SELECT e.id, e.src_file_id, f.rel_path, '', COALESCE(e.dst_file_id, 0), e.target_kind, e.specifier, e.is_type_only
				FROM edges e
				JOIN files f ON f.id = e.src_file_id
				WHERE e.kind != 'glob_import' AND e.dst_file_id IS NULL;`
		}
	}

	qstmt, _, qrc := sqlite.prepare(db, sql)
	if qrc != .OK {
		return false
	}
	for sqlite.step(&qstmt) == .ROW {
		old_dst := sqlite.column_int64(&qstmt, 4)
		// When not reresolve_all, skip resolved edges unless `dst.dir_path` OR its parent dir
		// is in `added_dirs` (catches both extension-priority shadowing & `foo.ts` shadowing `foo/index.ts`!).
		if !reresolve_all && old_dst > 0 {
			dst_dir := sqlite.column_text(&qstmt, 3)
			dst_parent := _rel_dir_of(dst_dir)
			if (dst_dir not_in added_dirs) && (dst_parent not_in added_dirs) {
				continue
			}
		}
		tkind := _clone_arena_str(scratch, sqlite.column_text(&qstmt, 5))
		_, _ = append(&rows, Edge_Row{
			edge_id      = sqlite.column_int64(&qstmt, 0),
			src_file_id  = sqlite.column_int64(&qstmt, 1),
			src_rel      = _clone_arena_str(scratch, sqlite.column_text(&qstmt, 2)),
			old_dst_id   = old_dst,
			old_tkind    = tkind,
			specifier    = _clone_arena_str(scratch, sqlite.column_text(&qstmt, 6)),
			is_dynamic   = tkind == "dynamic",
			is_type_only = sqlite.column_int64(&qstmt, 7) != 0,
		})
	}
	_ = sqlite.finalize(&qstmt)

	if len(rows) == 0 {
		return true
	}

	ustmt, _, urc := sqlite.prepare(db, "UPDATE edges SET dst_file_id = ?, target_kind = ? WHERE id = ?;")
	if urc != .OK {
		return false
	}
	defer _ = sqlite.finalize(&ustmt)

	for row in rows {
		src_abs, aerr := arena.alloc_concat(scratch, eo.project_root, "/", row.src_rel)
		if aerr != nil {
			continue
		}
		new_dst, new_tkind := _resolve_edge_target(scratch, env, src_abs, row.src_rel, row.specifier, row.is_dynamic, row.is_type_only, file_id_by_abs)
		new_tkind_str := target_kind_name(new_tkind)
		if new_dst == row.old_dst_id && new_tkind_str == row.old_tkind {
			continue
		}
		_ = sqlite.reset(&ustmt)
		if new_dst > 0 {
			_ = sqlite.bind_int64(&ustmt, 1, new_dst)
		} else {
			_ = sqlite.bind_null(&ustmt, 1)
		}
		_ = sqlite.bind_text(&ustmt, 2, new_tkind_str)
		_ = sqlite.bind_int64(&ustmt, 3, row.edge_id)
		_ = sqlite.step(&ustmt)
		out_changed_srcs^[row.src_file_id] = {}
	}
	return true
}

// Targeted edge re-resolution for a specific set of edge IDs (e.g. edges orphaned by file
// deletion when no files were added) — O(len(edge_ids)) via primary key lookups!
@(private = "file", require_results)
_reresolve_specific_edges :: proc(
	db: ^sqlite.DB,
	scratch: ^arena.Arena,
	eo: ^_Effective_Opts,
	env: ^Workspace_Graph_Env,
	file_id_by_abs: map[string]i64,
	edge_ids: []i64,
	out_changed_srcs: ^map[i64]struct{},
) -> bool {
	if len(edge_ids) == 0 {
		return true
	}
	qstmt, _, qrc := sqlite.prepare(
		db,
		`SELECT e.src_file_id, f.rel_path, COALESCE(e.dst_file_id, 0), e.target_kind, e.specifier, e.is_type_only
		FROM edges e JOIN files f ON f.id = e.src_file_id WHERE e.id = ?;`,
	)
	if qrc != .OK {
		return false
	}
	defer _ = sqlite.finalize(&qstmt)

	ustmt, _, urc := sqlite.prepare(db, "UPDATE edges SET dst_file_id = ?, target_kind = ? WHERE id = ?;")
	if urc != .OK {
		return false
	}
	defer _ = sqlite.finalize(&ustmt)

	for eid in edge_ids {
		_ = sqlite.reset(&qstmt)
		_ = sqlite.bind_int64(&qstmt, 1, eid)
		if sqlite.step(&qstmt) != .ROW {
			continue
		}
		sfid := sqlite.column_int64(&qstmt, 0)
		src_rel := _clone_arena_str(scratch, sqlite.column_text(&qstmt, 1))
		old_dst := sqlite.column_int64(&qstmt, 2)
		old_tkind := _clone_arena_str(scratch, sqlite.column_text(&qstmt, 3))
		specifier := _clone_arena_str(scratch, sqlite.column_text(&qstmt, 4))
		is_type_only := sqlite.column_int64(&qstmt, 5) != 0
		is_dyn := old_tkind == "dynamic"

		src_abs, aerr := arena.alloc_concat(scratch, eo.project_root, "/", src_rel)
		if aerr != nil {
			continue
		}
		new_dst, new_tkind := _resolve_edge_target(scratch, env, src_abs, src_rel, specifier, is_dyn, is_type_only, file_id_by_abs)
		new_tkind_str := target_kind_name(new_tkind)
		if new_dst == old_dst && new_tkind_str == old_tkind {
			continue
		}
		_ = sqlite.reset(&ustmt)
		if new_dst > 0 {
			_ = sqlite.bind_int64(&ustmt, 1, new_dst)
		} else {
			_ = sqlite.bind_null(&ustmt, 1)
		}
		_ = sqlite.bind_text(&ustmt, 2, new_tkind_str)
		_ = sqlite.bind_int64(&ustmt, 3, eid)
		_ = sqlite.step(&ustmt)
		out_changed_srcs^[sfid] = {}
	}
	return true
}

// Red-Team B2: Re-expands `glob_import` edges (positive + negative patterns) for every
// glob-owning file (or ONLY `only_srcs` when non-nil) not already re-extracted in this
// transaction, cleanly adding newly matched files and removing deleted targets!
@(private = "file", require_results)
_reexpand_glob_edges :: proc(
	db: ^sqlite.DB,
	scratch: ^arena.Arena,
	eo: ^_Effective_Opts,
	env: ^Workspace_Graph_Env,
	all_files: []_DB_File_Path_Entry,
	added_file_ids: map[i64]struct{},
	updated_file_ids: map[i64]struct{},
	only_srcs: ^map[i64]struct{},
	out_changed_srcs: ^map[i64]struct{},
	heap_alloc: mem.Allocator,
) -> bool {
	salloc := arena.allocator(scratch)

	Glob_Owner :: struct {
		file_id:  i64,
		rel_path: string,
	}
	owners := make([dynamic]Glob_Owner, 0, 8, salloc)
	if only_srcs != nil {
		qstmt, _, qrc := sqlite.prepare(db, "SELECT rel_path FROM files WHERE id = ?;")
		if qrc != .OK {
			return false
		}
		for fid in only_srcs^ {
			if (fid in added_file_ids) || (fid in updated_file_ids) {
				continue
			}
			_ = sqlite.reset(&qstmt)
			_ = sqlite.bind_int64(&qstmt, 1, fid)
			if sqlite.step(&qstmt) == .ROW {
				_, _ = append(&owners, Glob_Owner{
					file_id  = fid,
					rel_path = _clone_arena_str(scratch, sqlite.column_text(&qstmt, 0)),
				})
			}
		}
		_ = sqlite.finalize(&qstmt)
	} else {
		qstmt, _, qrc := sqlite.prepare(
			db,
			"SELECT DISTINCT e.src_file_id, f.rel_path FROM edges e JOIN files f ON f.id = e.src_file_id WHERE e.kind = 'glob_import';",
		)
		if qrc != .OK {
			return false
		}
		for sqlite.step(&qstmt) == .ROW {
			fid := sqlite.column_int64(&qstmt, 0)
			if (fid in added_file_ids) || (fid in updated_file_ids) {
				continue
			}
			_, _ = append(&owners, Glob_Owner{
				file_id  = fid,
				rel_path = _clone_arena_str(scratch, sqlite.column_text(&qstmt, 1)),
			})
		}
		_ = sqlite.finalize(&qstmt)
	}

	if len(owners) == 0 {
		return true
	}

	dstmt, _, drc := sqlite.prepare(db, "DELETE FROM edges WHERE src_file_id = ? AND kind = 'glob_import';")
	if drc != .OK {
		return false
	}
	defer _ = sqlite.finalize(&dstmt)

	EDGE_INS_SQL :: `INSERT INTO edges (
		src_file_id, dst_file_id, kind, specifier, imported_name, exported_name,
		target_kind, is_type_only, line, col
	) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?);`
	istmt, _, irc := sqlite.prepare(db, EDGE_INS_SQL)
	if irc != .OK {
		return false
	}
	defer _ = sqlite.finalize(&istmt)

	file_out: arena.Arena
	if aerr := arena.init(&file_out, {mode = .Growing_VM, reserve_size = 128 * mem.Kilobyte}); aerr != nil {
		return false
	}
	defer arena.destroy(&file_out)

	file_scratch: arena.Arena
	if serr := arena.init(&file_scratch, {mode = .Growing_VM, reserve_size = 1 * mem.Megabyte}); serr != nil {
		return false
	}
	defer arena.destroy(&file_scratch)

	glob_dsts := make([dynamic]i64, 0, 16, salloc)

	for owner in owners {
		arena.reset(&file_out)
		arena.reset(&file_scratch)

		abs_path, perr := arena.alloc_concat(&file_scratch, eo.project_root, "/", owner.rel_path)
		if perr != nil {
			continue
		}
		data, _, _, skip := _read_file_verified(abs_path, eo.max_file_size, heap_alloc)
		if skip != .None {
			continue
		}
		fkind := workspace.classify_path(owner.rel_path)
		idxr, has_idxr := find_indexer(fkind)
		if !has_idxr {
			delete(data, heap_alloc)
			continue
		}
		ef := idxr.extract(&file_out, &file_scratch, abs_path, owner.rel_path, string(data), fkind, eo.include_locals)
		delete(data, heap_alloc)

		_ = sqlite.reset(&dstmt)
		_ = sqlite.bind_int64(&dstmt, 1, owner.file_id)
		_ = sqlite.step(&dstmt)

		for &e in ef.edges {
			if e.kind != .Glob_Import {
				continue
			}
			clear(&glob_dsts)
			_expand_glob_edge_targets(&file_scratch, env, abs_path, owner.rel_path, e.glob_positives, e.glob_negatives, all_files, &glob_dsts)
			if len(glob_dsts) == 0 {
				_ = sqlite.reset(&istmt)
				_ = sqlite.bind_int64(&istmt, 1, owner.file_id)
				_ = sqlite.bind_null(&istmt, 2)
				_ = sqlite.bind_text(&istmt, 3, edge_kind_name(e.kind))
				_ = sqlite.bind_text(&istmt, 4, e.specifier)
				_ = sqlite.bind_text(&istmt, 5, e.imported_name)
				_ = sqlite.bind_text(&istmt, 6, e.exported_name)
				_ = sqlite.bind_text(&istmt, 7, target_kind_name(.Virtual))
				_ = sqlite.bind_int64(&istmt, 8, 1 if e.is_type_only else 0)
				_ = sqlite.bind_int64(&istmt, 9, i64(e.line))
				_ = sqlite.bind_int64(&istmt, 10, i64(e.col))
				_ = sqlite.step(&istmt)
			} else {
				for dst_fid in glob_dsts {
					_ = sqlite.reset(&istmt)
					_ = sqlite.bind_int64(&istmt, 1, owner.file_id)
					_ = sqlite.bind_int64(&istmt, 2, dst_fid)
					_ = sqlite.bind_text(&istmt, 3, edge_kind_name(e.kind))
					_ = sqlite.bind_text(&istmt, 4, e.specifier)
					_ = sqlite.bind_text(&istmt, 5, e.imported_name)
					_ = sqlite.bind_text(&istmt, 6, e.exported_name)
					_ = sqlite.bind_text(&istmt, 7, target_kind_name(.Workspace_File))
					_ = sqlite.bind_int64(&istmt, 8, 1 if e.is_type_only else 0)
					_ = sqlite.bind_int64(&istmt, 9, i64(e.line))
					_ = sqlite.bind_int64(&istmt, 10, i64(e.col))
					_ = sqlite.step(&istmt)
				}
			}
		}
		out_changed_srcs^[owner.file_id] = {}
	}
	return true
}

@(private = "file", require_results)
_refresh_entry_test_flags :: proc(
	db: ^sqlite.DB,
	scratch: ^arena.Arena,
	eo: ^_Effective_Opts,
	env: ^Workspace_Graph_Env,
	all_files: []_DB_File_Path_Entry,
) -> bool {
	ustmt, _, urc := sqlite.prepare(db, "UPDATE files SET is_entry = ?, is_test = ? WHERE id = ?;")
	if urc != .OK {
		return false
	}
	defer _ = sqlite.finalize(&ustmt)
	for &f in all_files {
		is_t := _classify_file_test(f.rel_path, eo.test_patterns)
		is_e := _classify_file_entry(scratch, env, f.rel_path, f.abs_path, is_t, eo.entry_points)
		_ = sqlite.reset(&ustmt)
		_ = sqlite.bind_int64(&ustmt, 1, 1 if is_e else 0)
		_ = sqlite.bind_int64(&ustmt, 2, 1 if is_t else 0)
		_ = sqlite.bind_int64(&ustmt, 3, f.id)
		_ = sqlite.step(&ustmt)
	}
	return true
}

// Computes reverse-edge barrel closure using indexed `idx_edges_dst_file` BFS (M15):
// every file importing (directly or through re-export barrels) any file in `seeds` is added
// to `out_closure` so it is re-linked without re-parsing or full-table scanning `edges`!
@(private = "file")
_expand_reverse_edge_closure :: proc(
	db: ^sqlite.DB,
	scratch: ^arena.Arena,
	seeds: map[i64]struct{},
	out_closure: ^map[i64]struct{},
) {
	salloc := arena.allocator(scratch)

	qstmt, _, qrc := sqlite.prepare(db, "SELECT src_file_id, kind FROM edges WHERE dst_file_id = ?;")
	if qrc != .OK {
		return
	}
	defer _ = sqlite.finalize(&qstmt)

	queue := make([dynamic]i64, 0, 32, salloc)
	visited := make(map[i64]struct{}, 32, salloc)
	for fid in seeds {
		visited[fid] = {}
		out_closure^[fid] = {}
		_, _ = append(&queue, fid)
	}

	head := 0
	for head < len(queue) {
		cur := queue[head]
		head += 1

		_ = sqlite.reset(&qstmt)
		_ = sqlite.bind_int64(&qstmt, 1, cur)
		for sqlite.step(&qstmt) == .ROW {
			sfid := sqlite.column_int64(&qstmt, 0)
			k := sqlite.column_text(&qstmt, 1)
			out_closure^[sfid] = {}
			is_re := k == "reexport_named" || k == "reexport_all" || k == "reexport_ns"
			// Keep propagating through re-export barrels!
			if is_re && (sfid not_in visited) {
				visited[sfid] = {}
				_, _ = append(&queue, sfid)
			}
		}
	}
}

// =============================================================================
// DB Metadata, Manifests, Diff & Caveat Helpers
// =============================================================================

@(private = "package", require_results)
_load_db_file_stats :: proc(db: ^sqlite.DB, a: ^arena.Arena) -> map[string]_DB_File_Row {
	out := make(map[string]_DB_File_Row, 64, arena.allocator(a))
	stmt, _, rc := sqlite.prepare(db, "SELECT id, rel_path, size_bytes, mtime_ns, ctime_ns, dev, ino, content_hash, export_hash, skipped_reason FROM files;")
	if rc != .OK {
		return out
	}
	defer _ = sqlite.finalize(&stmt)

	for sqlite.step(&stmt) == .ROW {
		rel := _clone_arena_str(a, sqlite.column_text(&stmt, 1))
		out[rel] = _DB_File_Row{
			id             = sqlite.column_int64(&stmt, 0),
			rel_path       = rel,
			skipped_reason = _clone_arena_str(a, sqlite.column_text(&stmt, 9)),
			size_bytes     = sqlite.column_int64(&stmt, 2),
			mtime_ns       = sqlite.column_int64(&stmt, 3),
			ctime_ns       = sqlite.column_int64(&stmt, 4),
			dev            = u64(sqlite.column_int64(&stmt, 5)),
			ino            = u64(sqlite.column_int64(&stmt, 6)),
			content_hash   = u64(sqlite.column_int64(&stmt, 7)),
			export_hash    = u64(sqlite.column_int64(&stmt, 8)),
		}
	}
	return out
}

@(private = "file", require_results)
_entry_stat_matches_db_row :: #force_inline proc "contextless" (ent: workspace.Walk_Entry, row: _DB_File_Row) -> bool {
	return ent.has_stat &&
		row.mtime_ns != 0 &&
		row.size_bytes == ent.size_bytes &&
		row.mtime_ns == ent.mtime_ns &&
		row.ctime_ns == ent.ctime_ns &&
		row.dev == ent.dev &&
		row.ino == ent.ino
}

@(private = "file", require_results)
_verify_entry_matches_db_row :: proc(
	ent: workspace.Walk_Entry,
	row: _DB_File_Row,
	max_file_size: i64,
	alloc: mem.Allocator,
) -> bool {
	data, st, _, skip := _read_file_verified(ent.abs_path, max_file_size, alloc)
	#partial switch skip {
	case .None:
		defer delete(data, alloc)
		if len(row.skipped_reason) != 0 {
			return false
		}
		return _xxh3_64_bytes(data) == row.content_hash
	case .Too_Large:
		return row.skipped_reason == "large" && st.size_bytes == row.size_bytes
	case .Binary:
		return row.skipped_reason == "binary" && st.size_bytes == row.size_bytes
	}
	return false
}

@(private = "package", require_results)
_compute_file_diff :: proc(
	a: ^arena.Arena,
	walk_entries: []workspace.Walk_Entry,
	db_files: map[string]_DB_File_Row,
	now_ns: i64,
) -> _File_Diff {
	alloc := arena.allocator(a)
	diff := _File_Diff{
		added    = make([dynamic]int, 0, 16, alloc),
		modified = make([dynamic]int, 0, 16, alloc),
		deleted  = make([dynamic]i64, 0, 16, alloc),
	}
	seen := make(map[string]struct{}, len(walk_entries) + 8, alloc)

	for ent, wi in walk_entries {
		seen[ent.rel_path] = {}
		row, exists := db_files[ent.rel_path]
		if !exists {
			_, _ = append(&diff.added, wi)
			continue
		}
		if !ent.has_stat ||
		   row.mtime_ns == 0 ||
		   row.size_bytes != ent.size_bytes ||
		   row.mtime_ns != ent.mtime_ns ||
		   row.ctime_ns != ent.ctime_ns ||
		   row.dev != ent.dev ||
		   row.ino != ent.ino ||
		   (now_ns - ent.mtime_ns < RACY_WINDOW_NS && now_ns >= ent.mtime_ns) {
			_, _ = append(&diff.modified, wi)
		} else {
			diff.unchanged += 1
		}
	}

	for rel, row in db_files {
		if rel not_in seen {
			_, _ = append(&diff.deleted, row.id)
		}
	}
	return diff
}

@(private = "file", require_results)
_manifests_differ :: proc(db: ^sqlite.DB, cur: []Manifest_Record, scratch: ^arena.Arena) -> bool {
	salloc := arena.allocator(scratch)
	db_map := make(map[string]u64, len(cur) + 8, salloc)

	stmt, _, rc := sqlite.prepare(db, "SELECT rel_path, content_hash FROM manifests;")
	if rc != .OK {
		return true
	}
	defer _ = sqlite.finalize(&stmt)

	db_cnt := 0
	for sqlite.step(&stmt) == .ROW {
		rel := _clone_arena_str(scratch, sqlite.column_text(&stmt, 0))
		h := u64(sqlite.column_int64(&stmt, 1))
		db_map[rel] = h
		db_cnt += 1
	}
	if db_cnt != len(cur) {
		return true
	}
	for m in cur {
		h, exists := db_map[m.rel_path]
		if !exists || h != m.content_hash {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_replace_manifests_table :: proc(db: ^sqlite.DB, manifests: []Manifest_Record) -> bool {
	{
		dstmt, _, drc := sqlite.prepare(db, "DELETE FROM manifests;")
		if drc != .OK {
			return false
		}
		_ = sqlite.step(&dstmt)
		_ = sqlite.finalize(&dstmt)
	}
	if len(manifests) == 0 {
		return true
	}
	istmt, _, irc := sqlite.prepare(db, "INSERT INTO manifests (rel_path, kind, size_bytes, mtime_ns, ctime_ns, content_hash) VALUES (?, ?, ?, ?, ?, ?);")
	if irc != .OK {
		return false
	}
	defer _ = sqlite.finalize(&istmt)
	for m in manifests {
		_ = sqlite.reset(&istmt)
		_ = sqlite.bind_text(&istmt, 1, m.rel_path)
		_ = sqlite.bind_text(&istmt, 2, m.kind)
		_ = sqlite.bind_int64(&istmt, 3, m.size_bytes)
		_ = sqlite.bind_int64(&istmt, 4, m.mtime_ns)
		_ = sqlite.bind_int64(&istmt, 5, m.ctime_ns)
		_ = sqlite.bind_int64(&istmt, 6, i64(m.content_hash))
		if sqlite.step(&istmt) != .DONE {
			return false
		}
	}
	return true
}

@(private = "package", require_results)
_read_meta_i64 :: proc(db: ^sqlite.DB, key: string) -> (i64, bool) {
	stmt, _, rc := sqlite.prepare(db, "SELECT value FROM meta WHERE key = ?;")
	if rc != .OK {
		return 0, false
	}
	defer _ = sqlite.finalize(&stmt)
	_ = sqlite.bind_text(&stmt, 1, key)
	if sqlite.step(&stmt) != .ROW {
		return 0, false
	}
	val, ok := strconv.parse_i64(sqlite.column_text(&stmt, 0))
	return val, ok
}

@(private = "package", require_results)
_read_meta_u64 :: proc(db: ^sqlite.DB, key: string) -> (u64, bool) {
	stmt, _, rc := sqlite.prepare(db, "SELECT value FROM meta WHERE key = ?;")
	if rc != .OK {
		return 0, false
	}
	defer _ = sqlite.finalize(&stmt)
	_ = sqlite.bind_text(&stmt, 1, key)
	if sqlite.step(&stmt) != .ROW {
		return 0, false
	}
	val, ok := strconv.parse_u64(sqlite.column_text(&stmt, 0))
	return val, ok
}

@(private = "package", require_results)
_write_meta_i64 :: proc(db: ^sqlite.DB, key: string, val: i64) -> bool {
	buf: [32]u8 = ---
	s := strconv.write_int(buf[:], val, 10)
	stmt, _, rc := sqlite.prepare(db, "INSERT INTO meta (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value;")
	if rc != .OK {
		return false
	}
	defer _ = sqlite.finalize(&stmt)
	_ = sqlite.bind_text(&stmt, 1, key)
	_ = sqlite.bind_text(&stmt, 2, s)
	return sqlite.step(&stmt) == .DONE
}

@(private = "file", require_results)
_write_meta_u64 :: proc(db: ^sqlite.DB, key: string, val: u64) -> bool {
	buf: [32]u8 = ---
	s := strconv.write_uint(buf[:], val, 10)
	stmt, _, rc := sqlite.prepare(db, "INSERT INTO meta (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value;")
	if rc != .OK {
		return false
	}
	defer _ = sqlite.finalize(&stmt)
	_ = sqlite.bind_text(&stmt, 1, key)
	_ = sqlite.bind_text(&stmt, 2, s)
	return sqlite.step(&stmt) == .DONE
}

@(private = "package", require_results)
_query_count :: proc(db: ^sqlite.DB, sql: string) -> i64 {
	stmt, _, rc := sqlite.prepare(db, sql)
	if rc != .OK {
		return 0
	}
	defer _ = sqlite.finalize(&stmt)
	if sqlite.step(&stmt) != .ROW {
		return 0
	}
	return sqlite.column_int64(&stmt, 0)
}

// Recomputes exact caveat counters inside the active write transaction and caches them in
// `meta` so all read queries (`find`, `outline`, `refs`, `status`, etc.) read caveats in O(1)!
@(private = "file", require_results)
_write_cached_caveats :: proc(db: ^sqlite.DB) -> bool {
	parse_errors := i64(0)
	skipped_large := i64(0)
	skipped_binary := i64(0)
	{
		stmt, _, rc := sqlite.prepare(
			db,
			`SELECT COALESCE(SUM(parse_errors), 0),
				COALESCE(SUM(CASE WHEN skipped_reason = 'large' THEN 1 ELSE 0 END), 0),
				COALESCE(SUM(CASE WHEN skipped_reason = 'binary' THEN 1 ELSE 0 END), 0)
			FROM files;`,
		)
		if rc != .OK {
			return false
		}
		defer _ = sqlite.finalize(&stmt)
		if sqlite.step(&stmt) == .ROW {
			parse_errors = sqlite.column_int64(&stmt, 0)
			skipped_large = sqlite.column_int64(&stmt, 1)
			skipped_binary = sqlite.column_int64(&stmt, 2)
		}
	}

	unresolved_edges := i64(0)
	dynamic_imports := i64(0)
	{
		// Both `'unresolved'` and `'dynamic'` edges always have `dst_file_id IS NULL`, so this
		// query uses `idx_edges_unresolved` instead of scanning resolved workspace edges!
		stmt, _, rc := sqlite.prepare(
			db,
			`SELECT COALESCE(SUM(CASE WHEN target_kind = 'unresolved' THEN 1 ELSE 0 END), 0),
				COALESCE(SUM(CASE WHEN target_kind = 'dynamic' THEN 1 ELSE 0 END), 0)
			FROM edges WHERE dst_file_id IS NULL;`,
		)
		if rc != .OK {
			return false
		}
		defer _ = sqlite.finalize(&stmt)
		if sqlite.step(&stmt) == .ROW {
			unresolved_edges = sqlite.column_int64(&stmt, 0)
			dynamic_imports = sqlite.column_int64(&stmt, 1)
		}
	}

	return _write_meta_i64(db, "caveat_parse_errors", parse_errors) &&
		_write_meta_i64(db, "caveat_unresolved_edges", unresolved_edges) &&
		_write_meta_i64(db, "caveat_dynamic_imports", dynamic_imports) &&
		_write_meta_i64(db, "caveat_skipped_large", skipped_large) &&
		_write_meta_i64(db, "caveat_skipped_binary", skipped_binary)
}

@(private = "package", require_results)
_read_caveats :: proc(db: ^sqlite.DB, readonly_immutable: bool) -> Caveats {
	c := Caveats{
		readonly_immutable = readonly_immutable,
	}
	has_parse := false
	has_unres := false
	has_dyn := false
	has_large := false
	has_bin := false

	{
		stmt, _, rc := sqlite.prepare(
			db,
			`SELECT key, value FROM meta WHERE key IN (
				'caveat_parse_errors',
				'caveat_unresolved_edges',
				'caveat_dynamic_imports',
				'caveat_skipped_large',
				'caveat_skipped_binary',
				'ambiguous_reexports'
			);`,
		)
		if rc == .OK {
			defer _ = sqlite.finalize(&stmt)
			for sqlite.step(&stmt) == .ROW {
				k := sqlite.column_text(&stmt, 0)
				v, ok := strconv.parse_i64(sqlite.column_text(&stmt, 1))
				if !ok {
					continue
				}
				switch k {
				case "caveat_parse_errors":
					c.parse_errors = v
					has_parse = true
				case "caveat_unresolved_edges":
					c.unresolved_edges = v
					has_unres = true
				case "caveat_dynamic_imports":
					c.dynamic_imports = v
					has_dyn = true
				case "caveat_skipped_large":
					c.skipped_large = v
					has_large = true
				case "caveat_skipped_binary":
					c.skipped_binary = v
					has_bin = true
				case "ambiguous_reexports":
					c.ambiguous_reexports = v
				}
			}
		}
	}

	// Fallback to SQL aggregates only for older DBs missing cached caveat meta keys.
	if !has_parse {
		c.parse_errors = _query_count(db, "SELECT COALESCE(SUM(parse_errors), 0) FROM files;")
	}
	if !has_unres {
		c.unresolved_edges = _query_count(db, "SELECT COUNT(*) FROM edges WHERE target_kind = 'unresolved';")
	}
	if !has_dyn {
		c.dynamic_imports = _query_count(db, "SELECT COUNT(*) FROM edges WHERE target_kind = 'dynamic';")
	}
	if !has_large {
		c.skipped_large = _query_count(db, "SELECT COUNT(*) FROM files WHERE skipped_reason = 'large';")
	}
	if !has_bin {
		c.skipped_binary = _query_count(db, "SELECT COUNT(*) FROM files WHERE skipped_reason = 'binary';")
	}
	return c
}
