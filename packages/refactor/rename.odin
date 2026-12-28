#+vet explicit-allocators
package mimir_refactor

import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "mimir:arena"
import mimir_map "mimir_map:."
import sqlite "mimir_sqlite:."
import config "../config"
import workspace "../workspace"

// =============================================================================
// Public Entrypoint: Compiler-Grade Multi-File Symbol Rename
// =============================================================================

@(require_results)
run_rename :: proc(
	opts: Rename_Options,
	alloc: mem.Allocator,
) -> (
	res: Rename_Result,
	err: Rename_Error,
) {
	if len(opts.target) == 0 {
		return {}, .Invalid_Options
	}

	// 1. Early syntactic validation of `<newName>` BEFORE syncing/opening index or touching disk.
	if pre_ok, pre_reason := _rename_precheck_new_name(opts.new_name); !pre_ok {
		if !_rename_init_result_arena(&res) {
			return {}, .OOM
		}
		res.new_name = _rename_arena_clone(&res.arena_mem, opts.new_name)
		res.error_detail = _rename_arena_clone(&res.arena_mem, pre_reason)
		return res, .Invalid_New_Name
	}

	raw_root := opts.project_root
	if len(raw_root) == 0 && opts.cfg != nil {
		raw_root = opts.cfg.project_root
	}
	if len(raw_root) == 0 {
		return {}, .Invalid_Options
	}

	if !_rename_init_result_arena(&res) {
		return {}, .OOM
	}

	res.dry_run = opts.dry_run
	res.new_name = _rename_arena_clone(&res.arena_mem, opts.new_name)

	scratch: arena.Arena
	if aerr := arena.init(&scratch, {mode = .Growing_VM, reserve_size = 4 * mem.Megabyte}); aerr != nil {
		rename_result_destroy(&res)
		return {}, .OOM
	}
	defer arena.destroy(&scratch)

	// 2. Resolve absolute project root and SQLite map DB path.
	abs_root, abs_ok := _rename_abs_root(raw_root, alloc)
	if !abs_ok {
		res.error_detail = _rename_arena_clone(&res.arena_mem, "failed to resolve project root path")
		return res, .Invalid_Options
	}
	defer delete(abs_root, alloc)

	cache_dir_abs, map_dir_abs, db_path, lock_path, db_ok := _rename_resolve_map_paths(abs_root, opts, alloc)
	if !db_ok {
		res.error_detail = _rename_arena_clone(&res.arena_mem, "failed to resolve map index database path")
		return res, .Invalid_Options
	}
	defer delete(cache_dir_abs, alloc)
	defer delete(map_dir_abs, alloc)
	defer delete(db_path, alloc)
	defer delete(lock_path, alloc)

	// 3. Ensure `mimir_map` SQLite index is freshly synced (B1: refuse stale/read-only cache!).
	map_opts := mimir_map.Map_Options{
		project_root = abs_root,
		cfg          = opts.cfg,
		cache_dir    = opts.cache_dir,
		threads      = opts.threads,
	}
	sync_res, sync_err := mimir_map.sync_workspace(map_opts, alloc)
	if sync_err != .None {
		res.error_detail = _rename_arena_clone(&res.arena_mem, "failed to synchronize codebase map index")
		return res, .Index_Error
	}
	if sync_res.readonly_immutable || sync_res.caveats.readonly_immutable {
		res.error_detail = _rename_arena_clone(&res.arena_mem, "workspace map index is read-only/immutable and cannot be synced; refusing stale rename")
		return res, .Index_Error
	}
	// Explicitly verify cache directory, map subdir, AND lockfile are writable (catches `chmod 0555 .mimir/cache`
	// or `chmod 0555 .mimir/cache/map` even when pre-existing 0644 DB/lock files already exist inside it!).
	if !_rename_cache_dir_is_writable(cache_dir_abs, alloc) || !_rename_cache_dir_is_writable(map_dir_abs, alloc) {
		res.error_detail = _rename_arena_clone(&res.arena_mem, "workspace map cache directory is read-only; refusing rename against potentially stale index")
		return res, .Index_Error
	}
	if lk, lk_ok := sqlite.lock_open(lock_path, alloc); !lk_ok {
		res.error_detail = _rename_arena_clone(&res.arena_mem, "workspace map cache directory is read-only; refusing rename against potentially stale index")
		return res, .Index_Error
	} else {
		sqlite.lock_close(&lk)
	}
	if sync_res.fast_path {
		if st, st_err := mimir_map.status_workspace(map_opts, alloc); st_err != .None || !st.exists || !st.schema_ok || st.stale {
			res.error_detail = _rename_arena_clone(&res.arena_mem, "workspace map index is stale and could not be updated; refusing rename")
			return res, .Index_Error
		}
	}

	// 4. Open map SQLite DB read-only for symbol resolution & reference/re-export graph queries.
	db, open_rc := sqlite.open(db_path, {.Read_Only, .No_Mutex}, alloc)
	if open_rc != .OK {
		res.error_detail = _rename_arena_clone(&res.arena_mem, "failed to open codebase map index")
		return res, .Index_Error
	}
	db_open := true
	defer if db_open {
		_ = sqlite.close(&db)
	}

	// 5. Resolve `<target>` (`file#qualname`, `file:line[:col]`, or bare `symbol`) + follow `canonical_symbol_id`.
	canonical, cands, resolve_err := _rename_resolve_target(&db, &res.arena_mem, &scratch, abs_root, opts.target, alloc)
	if resolve_err == .Ambiguous_Target {
		res.candidates = cands
		res.error_detail = _rename_arena_clone(&res.arena_mem, "ambiguous symbol target")
		return res, .Ambiguous_Target
	}
	if resolve_err != .None {
		res.error_detail = _rename_arena_clone(&res.arena_mem, "symbol target not found in workspace map")
		return res, resolve_err
	}

	res.target_path = canonical.rel_path
	res.target_qualname = canonical.qualname
	res.target_kind = canonical.kind
	res.target_line = canonical.start_line
	res.old_name = canonical.name

	// 6. Reject unsupported symbol kinds with clear actionable explanation.
	if !is_supported_rename_kind(canonical.kind) {
		res.error_detail = _rename_arena_fmt(
			&res.arena_mem,
			"renaming symbol kind '%s' is not supported; supported kinds: %s",
			canonical.kind,
			RENAME_SUPPORTED_KINDS_HELP,
		)
		return res, .Unsupported_Kind
	}

	// Synthetic filename-derived default `.astro` / `.svelte` component symbols cannot be renamed
	// in-place without moving/renaming the file itself.
	canonical_fkind := workspace.classify_path(canonical.rel_path)
	if canonical.kind == "component" && canonical.is_default && (canonical_fkind == .Astro || canonical_fkind == .Svelte) {
		res.error_detail = _rename_arena_fmt(
			&res.arena_mem,
			"cannot rename '%s#%s': component name is derived from filename; use 'mimir refactor move' instead",
			canonical.rel_path,
			canonical.qualname,
		)
		return res, .Unsupported_Kind
	}

	// 7. Kind-aware strict validation of `<newName>` against resolved target symbol.
	if v_ok, v_reason := validate_rename_identifier(canonical.kind, canonical.name, opts.new_name); !v_ok {
		res.error_detail = _rename_arena_clone(&res.arena_mem, v_reason)
		return res, .Invalid_New_Name
	}

	// 8. Clean no-op when `<newName> == oldName`.
	if opts.new_name == canonical.name {
		res.no_op = true
		return res, .None
	}

	// 9. Collect ALL affected files (def file + exact ref files + transitive barrel re-export/import graph)
	//    and ALL unverified heuristic refs (reported transparently, NEVER blindly modified).
	tasks, tasks_ok := _rename_collect_affected_files(&db, &res.arena_mem, &scratch, abs_root, &canonical, alloc)
	if !tasks_ok {
		res.error_detail = _rename_arena_clone(&res.arena_mem, "failed to query affected files from codebase map")
		return res, .Index_Error
	}

	// Only query global cross-file heuristic refs for exported symbols, members, and CSS custom props —
	// never pollute non-exported local bindings with unrelated `obj.prop` heuristic matches.
	if _rename_should_collect_heuristics(&db, &canonical) {
		res.skipped_heuristic = _rename_collect_heuristic_refs(&db, &res.arena_mem, &canonical)
	}

	// Done with SQLite DB — close before disk reads & writes.
	_ = sqlite.close(&db)
	db_open = false

	// 9b. For class members, pre-detect `static` vs instance from the definition file so
	//     cross-file importers (static calls, subclasses, typed instances) know exact static-ness.
	is_class_member_target := (canonical.kind == "method" || canonical.kind == "get" || canonical.kind == "set" || canonical.kind == "prop") &&
		canonical.parent_kind == "class"
	if is_class_member_target {
		for &task in tasks {
			if task.is_def_file {
				if def_bytes, r_err := os.read_entire_file(task.abs_path, alloc); r_err == nil {
					canonical.is_static = _rename_detect_class_member_static(&scratch, &task, &canonical, string(def_bytes))
					delete(def_bytes, alloc)
				}
				break
			}
		}
	}

	// 10. Plan AST-exact edits + scope collision checks + in-memory edit application + pre-write parse verification.
	fmt_sess := _refactor_fmt_session_init(opts.cfg, alloc)
	defer _refactor_fmt_session_destroy(&fmt_sess)

	out_alloc := arena.allocator(&res.arena_mem)
	planned_files := make([dynamic]Rename_File_Plan, 0, len(tasks), out_alloc)

	for &task in tasks {
		arena.reset(&scratch)

		file_bytes, r_err := os.read_entire_file(task.abs_path, alloc)
		if r_err != nil {
			res.error_detail = _rename_arena_fmt(&res.arena_mem, "failed to read '%s'", task.rel_path)
			return res, .IO_Error
		}
		old_src := _rename_arena_clone(&res.arena_mem, string(file_bytes))
		delete(file_bytes, alloc)

		outcome := _rename_plan_file_edits(&res.arena_mem, &scratch, &task, &canonical, opts.new_name, old_src)
		// B5: Actionable refusal for unsupported constructs discovered at AST level (e.g. Svelte 4 `export let`).
		if len(outcome.unsupported_reason) > 0 {
			res.error_detail = _rename_arena_clone(&res.arena_mem, outcome.unsupported_reason)
			return res, .Unsupported_Kind
		}
		if len(outcome.collisions) > 0 {
			res.collisions = outcome.collisions
			first := outcome.collisions[0]
			res.error_detail = _rename_arena_fmt(
				&res.arena_mem,
				"scope collision at %s:%d:%d: '%s' %s",
				first.rel_path,
				first.line,
				first.col,
				opts.new_name,
				first.reason,
			)
			return res, .Scope_Collision
		}

		// B4: Refuse editing files with pre-existing syntax errors unless `--no-verify` is passed!
		if !opts.no_verify && outcome.old_parse_errs > 0 {
			res.error_detail = _rename_arena_fmt(
				&res.arena_mem,
				"refusing to rename in '%s': file contains %d pre-existing syntax error(s) (pass --no-verify to override)",
				task.rel_path,
				outcome.old_parse_errs,
			)
			return res, .Verification_Failed
		}

		if len(outcome.edits) == 0 {
			continue
		}

		new_src, final_edits, apply_ok := _rename_apply_edits_in_memory(
			&res.arena_mem,
			&scratch,
			task.abs_path,
			old_src,
			outcome.edits,
		)
		if !apply_ok {
			res.error_detail = _rename_arena_fmt(&res.arena_mem, "overlapping or out-of-bounds edit conflict in '%s'", task.rel_path)
			return res, .Edit_Conflict
		}
		if len(final_edits) == 0 {
			continue
		}

		// Mandatory in-memory pre-write verification (unless `--no-verify`):
		// Re-parse modified file buffer with Mimir's real parser + semantic early-syntax checks and assert ZERO errors!
		if !opts.no_verify {
			new_errs := _rename_verify_modified_buffer(&scratch, task.abs_path, new_src, task.file_kind, old_src)
			if new_errs > 0 {
				res.error_detail = _rename_arena_fmt(
					&res.arena_mem,
					"pre-write verification failed for '%s': modified buffer has %d syntax/semantic error(s); aborted with 0 bytes written",
					task.rel_path,
					new_errs,
				)
				return res, .Verification_Failed
			}
		}

		// Format modified file in-process using the workspace `[fmt]` configuration so
		// an immediate `mimir verify` passes with zero `fmt.not_formatted` errors.
		if formatted, did_fmt := _refactor_format_buffer_if_enabled(&fmt_sess, task.rel_path, new_src, task.file_kind, alloc); did_fmt {
			keep_fmt := true
			if !opts.no_verify {
				fmt_errs := _rename_verify_modified_buffer(&scratch, task.abs_path, formatted, task.file_kind, old_src)
				if fmt_errs > 0 {
					keep_fmt = false
				}
			}
			if keep_fmt {
				new_src = _rename_arena_clone(&res.arena_mem, formatted)
			}
			delete(formatted, alloc)
		}

		_, _ = append(&planned_files, Rename_File_Plan{
			rel_path   = task.rel_path,
			abs_path   = task.abs_path,
			file_kind  = task.file_kind,
			old_source = old_src,
			new_source = new_src,
			edits      = final_edits,
		})
	}

	res.files = planned_files[:]
	res.verified = !opts.no_verify

	// Remove already-rewritten occurrences from `skipped_heuristic` across ALL symbol kinds
	// (matching exact file + line + column so separate unedited heuristic refs on the same line stay intact!).
	if len(res.skipped_heuristic) > 0 && len(res.files) > 0 {
		res.skipped_heuristic = _rename_filter_rewritten_heuristics(&res.arena_mem, res.skipped_heuristic, res.files)
	}

	// 11. Dry-run returns full plan + unified-diff inputs with 0 bytes written to disk!
	if opts.dry_run || len(res.files) == 0 {
		return res, .None
	}

	// 12. Atomic multi-file commit with full in-memory backup rollback on any write error.
	if commit_err := _rename_commit_files_atomic(res.files, &res.arena_mem, &res.error_detail, alloc); commit_err != .None {
		return res, commit_err
	}

	return res, .None
}

// =============================================================================
// SQLite Symbol Target Resolution (Matching `mimir_map` Canonical Rules)
// =============================================================================

@(private = "file")
_Rename_DB_Sym_Row :: struct {
	id:                  i64,
	canonical_symbol_id: i64,
	file_id:             i64,
	rel_path:            string,
	name:                string,
	qualname:            string,
	kind:                string,
	start_line:          i64,
}

@(private = "file", require_results)
_rename_resolve_target :: proc(
	db: ^sqlite.DB,
	out_arena: ^arena.Arena,
	scratch: ^arena.Arena,
	abs_root: string,
	raw_target: string,
	alloc: mem.Allocator,
) -> (
	canonical: _Rename_Canonical_Sym,
	candidates: []Rename_Candidate,
	err: Rename_Error,
) {
	salloc := arena.allocator(scratch)

	// Form 1: `file#qualname` (guard against JS private member syntax like `Class.#secret`).
	if hash_idx := strings.index_byte(raw_target, '#'); hash_idx > 0 && raw_target[hash_idx - 1] != '.' && hash_idx + 1 < len(raw_target) {
		f_raw := raw_target[:hash_idx]
		q_raw := raw_target[hash_idx + 1:]
		f_norm, ok := _rename_norm_rel_path(f_raw, alloc)
		if !ok {
			return {}, nil, .OOM
		}
		defer if len(f_norm) > 0 {
			delete(f_norm, alloc)
		}

		stmt, _, rc := sqlite.prepare(
			db,
			`SELECT s.id, COALESCE(s.canonical_symbol_id, 0), s.file_id, f.rel_path, s.name, s.qualname, s.kind, s.start_line
			FROM symbols s JOIN files f ON f.id = s.file_id
			WHERE f.rel_path = ? AND (s.qualname = ? OR s.name = ?)
			ORDER BY (s.qualname = ?) DESC, s.start_line ASC;`,
		)
		if rc != .OK {
			return {}, nil, .Index_Error
		}
		defer _ = sqlite.finalize(&stmt)
		_ = sqlite.bind_text(&stmt, 1, f_norm)
		_ = sqlite.bind_text(&stmt, 2, q_raw)
		_ = sqlite.bind_text(&stmt, 3, q_raw)
		_ = sqlite.bind_text(&stmt, 4, q_raw)

		rows := _rename_read_sym_rows(&stmt, scratch, salloc)
		if len(rows) == 0 {
			return {}, nil, .Not_Found
		}
		// B8b: Disambiguate when multiple distinct symbols share the same short name in one file
		// (e.g. `class A { foo() {} }` and `class B { foo() {} }` targeted via `file.ts#foo`!),
		// while still allowing TypeScript declaration merging (`interface Merged` + `const Merged`,
		// which share the exact same `qualname` in the same file!).
		if len(rows) > 1 {
			exact_qual_cnt := 0
			exact_qual_idx := 0
			for r, i in rows {
				if r.qualname == q_raw {
					if exact_qual_cnt == 0 {
						exact_qual_idx = i
					}
					exact_qual_cnt += 1
				}
			}
			if exact_qual_cnt >= 1 {
				return _rename_load_canonical_sym(db, out_arena, rows[exact_qual_idx].id, rows[exact_qual_idx].canonical_symbol_id)
			}
			// Check if all rows resolve to the same canonical target (e.g. export_alias + declaration).
			first_cid := rows[0].canonical_symbol_id if rows[0].canonical_symbol_id > 0 else rows[0].id
			all_same_canonical := true
			for i in 1 ..< len(rows) {
				cid := rows[i].canonical_symbol_id if rows[i].canonical_symbol_id > 0 else rows[i].id
				if cid != first_cid {
					all_same_canonical = false
					break
				}
			}
			if !all_same_canonical {
				return {}, _rename_rows_to_candidates(out_arena, rows), .Ambiguous_Target
			}
		}
		return _rename_load_canonical_sym(db, out_arena, rows[0].id, rows[0].canonical_symbol_id)
	}

	// Form 2: `file:line` or `file:line:col` (compiler-grade AST + semantic resolution;
	// NEVER hijacks an enclosing function when targeting a local variable or non-binding token!).
	if file_part, line_num, col_num, has_loc := _rename_parse_file_line_col(raw_target); has_loc {
		f_norm, ok := _rename_norm_rel_path(file_part, alloc)
		if !ok {
			return {}, nil, .OOM
		}
		defer if len(f_norm) > 0 {
			delete(f_norm, alloc)
		}
		return _rename_resolve_file_loc_target(db, out_arena, scratch, abs_root, f_norm, line_num, col_num, alloc)
	}

	// Form 3: Bare `symbol` (prefer non-module/non-reexport/non-alias; disambiguate cleanly if > 1).
	stmt, _, rc := sqlite.prepare(
		db,
		`SELECT s.id, COALESCE(s.canonical_symbol_id, 0), s.file_id, f.rel_path, s.name, s.qualname, s.kind, s.start_line
		FROM symbols s JOIN files f ON f.id = s.file_id
		WHERE s.kind NOT IN ('module', 'reexport', 'export_alias') AND (s.qualname = ? OR s.name = ?)
		ORDER BY (s.qualname = ?) DESC, (s.export_name IS NOT NULL) DESC, f.rel_path ASC, s.start_line ASC LIMIT 16;`,
	)
	if rc != .OK {
		return {}, nil, .Index_Error
	}
	defer _ = sqlite.finalize(&stmt)
	_ = sqlite.bind_text(&stmt, 1, raw_target)
	_ = sqlite.bind_text(&stmt, 2, raw_target)
	_ = sqlite.bind_text(&stmt, 3, raw_target)

	rows := _rename_read_sym_rows(&stmt, scratch, salloc)
	if len(rows) == 0 {
		// Fallback: resolve `export_alias` or `reexport` name to its canonical symbol.
		astmt, _, arc := sqlite.prepare(
			db,
			`SELECT s.id, COALESCE(s.canonical_symbol_id, 0), s.file_id, f.rel_path, s.name, s.qualname, s.kind, s.start_line
			FROM symbols s JOIN files f ON f.id = s.file_id
			WHERE s.kind IN ('export_alias', 'reexport') AND (s.qualname = ? OR s.name = ?)
			ORDER BY (s.kind = 'export_alias') DESC, f.rel_path ASC, s.start_line ASC LIMIT 16;`,
		)
		if arc != .OK {
			return {}, nil, .Index_Error
		}
		defer _ = sqlite.finalize(&astmt)
		_ = sqlite.bind_text(&astmt, 1, raw_target)
		_ = sqlite.bind_text(&astmt, 2, raw_target)

		arows := _rename_read_sym_rows(&astmt, scratch, salloc)
		if len(arows) == 0 {
			return {}, nil, .Not_Found
		}
		if len(arows) == 1 {
			return _rename_load_canonical_sym(db, out_arena, arows[0].id, arows[0].canonical_symbol_id)
		}
		return {}, _rename_rows_to_candidates(out_arena, arows), .Ambiguous_Target
	}

	if len(rows) == 1 {
		return _rename_load_canonical_sym(db, out_arena, rows[0].id, rows[0].canonical_symbol_id)
	}

	exact_qual_cnt := 0
	exact_qual_idx := 0
	for r, i in rows {
		if r.qualname == raw_target {
			exact_qual_cnt += 1
			exact_qual_idx = i
		}
	}
	if exact_qual_cnt == 1 {
		return _rename_load_canonical_sym(db, out_arena, rows[exact_qual_idx].id, rows[exact_qual_idx].canonical_symbol_id)
	}

	return {}, _rename_rows_to_candidates(out_arena, rows), .Ambiguous_Target
}

@(private = "file", require_results)
_rename_load_canonical_sym :: proc(
	db: ^sqlite.DB,
	out_arena: ^arena.Arena,
	start_id: i64,
	initial_canonical_id: i64,
) -> (
	canonical: _Rename_Canonical_Sym,
	candidates: []Rename_Candidate,
	err: Rename_Error,
) {
	// Iteratively follow `canonical_symbol_id` (bounded at 32 hops to prevent cycles).
	cur_id := initial_canonical_id if initial_canonical_id > 0 else start_id
	for _ in 0 ..< 32 {
		stmt, _, rc := sqlite.prepare(
			db,
			`SELECT s.id, COALESCE(s.canonical_symbol_id, 0), s.file_id, f.rel_path,
			        s.name, s.qualname, s.kind, COALESCE(s.export_name, ''),
			        COALESCE(s.parent_id, 0), COALESCE(p.name, ''), COALESCE(p.kind, ''),
			        COALESCE(p.export_name, ''), COALESCE(p.is_default, 0),
			        s.start_line, s.start_col, s.end_line, s.end_col,
			        s.byte_start, s.byte_end, s.is_default
			FROM symbols s
			JOIN files f ON f.id = s.file_id
			LEFT JOIN symbols p ON p.id = s.parent_id
			WHERE s.id = ?;`,
		)
		if rc != .OK {
			return {}, nil, .Index_Error
		}
		_ = sqlite.bind_int64(&stmt, 1, cur_id)
		step_rc := sqlite.step(&stmt)
		if step_rc != .ROW {
			_ = sqlite.finalize(&stmt)
			return {}, nil, .Not_Found
		}

		next_cid := sqlite.column_int64(&stmt, 1)
		if next_cid > 0 && next_cid != cur_id {
			_ = sqlite.finalize(&stmt)
			cur_id = next_cid
			continue
		}

		canonical = _Rename_Canonical_Sym{
			id                 = sqlite.column_int64(&stmt, 0),
			file_id            = sqlite.column_int64(&stmt, 2),
			rel_path           = _rename_arena_clone(out_arena, sqlite.column_text(&stmt, 3)),
			name               = _rename_arena_clone(out_arena, sqlite.column_text(&stmt, 4)),
			qualname           = _rename_arena_clone(out_arena, sqlite.column_text(&stmt, 5)),
			kind               = _rename_arena_clone(out_arena, sqlite.column_text(&stmt, 6)),
			export_name        = _rename_arena_clone(out_arena, sqlite.column_text(&stmt, 7)),
			parent_id          = sqlite.column_int64(&stmt, 8),
			parent_name        = _rename_arena_clone(out_arena, sqlite.column_text(&stmt, 9)),
			parent_kind        = _rename_arena_clone(out_arena, sqlite.column_text(&stmt, 10)),
			parent_export_name = _rename_arena_clone(out_arena, sqlite.column_text(&stmt, 11)),
			parent_is_default  = sqlite.column_int64(&stmt, 12) != 0,
			start_line         = sqlite.column_int64(&stmt, 13),
			start_col          = sqlite.column_int64(&stmt, 14),
			end_line           = sqlite.column_int64(&stmt, 15),
			end_col            = sqlite.column_int64(&stmt, 16),
			byte_start         = u32(max(sqlite.column_int64(&stmt, 17), 0)),
			byte_end           = u32(max(sqlite.column_int64(&stmt, 18), 0)),
			is_default         = sqlite.column_int64(&stmt, 19) != 0,
		}
		_ = sqlite.finalize(&stmt)
		return canonical, nil, .None
	}

	return {}, nil, .Index_Error
}

@(private = "file", require_results)
_rename_read_sym_rows :: proc(
	stmt: ^sqlite.Stmt,
	scratch: ^arena.Arena,
	salloc: mem.Allocator,
) -> []_Rename_DB_Sym_Row {
	out := make([dynamic]_Rename_DB_Sym_Row, 0, 8, salloc)
	for sqlite.step(stmt) == .ROW {
		_, _ = append(&out, _Rename_DB_Sym_Row{
			id                  = sqlite.column_int64(stmt, 0),
			canonical_symbol_id = sqlite.column_int64(stmt, 1),
			file_id             = sqlite.column_int64(stmt, 2),
			rel_path            = _rename_arena_clone(scratch, sqlite.column_text(stmt, 3)),
			name                = _rename_arena_clone(scratch, sqlite.column_text(stmt, 4)),
			qualname            = _rename_arena_clone(scratch, sqlite.column_text(stmt, 5)),
			kind                = _rename_arena_clone(scratch, sqlite.column_text(stmt, 6)),
			start_line          = sqlite.column_int64(stmt, 7),
		})
	}
	return out[:]
}

@(private = "file", require_results)
_rename_rows_to_candidates :: proc(
	out_arena: ^arena.Arena,
	rows: []_Rename_DB_Sym_Row,
) -> []Rename_Candidate {
	out_alloc := arena.allocator(out_arena)
	cands, err := make([]Rename_Candidate, len(rows), out_alloc)
	if err != .None {
		return nil
	}
	for r, i in rows {
		cands[i] = Rename_Candidate{
			rel_path = _rename_arena_clone(out_arena, r.rel_path),
			qualname = _rename_arena_clone(out_arena, r.qualname),
			kind     = _rename_arena_clone(out_arena, r.kind),
			line     = r.start_line,
		}
	}
	return cands
}

// =============================================================================
// Affected File Graph Discovery (Def + Exact Refs + Transitive Barrel Re-Exports)
// =============================================================================

@(private = "file", require_results)
_rename_collect_affected_files :: proc(
	db: ^sqlite.DB,
	out_arena: ^arena.Arena,
	scratch: ^arena.Arena,
	abs_root: string,
	canonical: ^_Rename_Canonical_Sym,
	alloc: mem.Allocator,
) -> (
	tasks: []_Rename_File_Task,
	ok: bool,
) {
	out_alloc := arena.allocator(out_arena)
	salloc := arena.allocator(scratch)

	task_idx_by_fid := make(map[i64]int, 32, salloc)
	task_list := make([dynamic]_Rename_File_Task, 0, 16, out_alloc)

	ensure_task :: proc(
		db: ^sqlite.DB,
		out_arena: ^arena.Arena,
		abs_root: string,
		fid: i64,
		is_def: bool,
		idx_map: ^map[i64]int,
		list: ^[dynamic]_Rename_File_Task,
	) -> (int, bool) {
		if idx, found := idx_map[fid]; found {
			if is_def {
				list[idx].is_def_file = true
			}
			return idx, true
		}
		rel, r_ok := _rename_lookup_file_rel_path(db, out_arena, fid)
		if !r_ok || len(rel) == 0 {
			return -1, false
		}
		abs_p, a_ok := _rename_join_arena_path(out_arena, abs_root, rel)
		if !a_ok {
			return -1, false
		}
		fkind := workspace.classify_path(rel)
		out_alloc := arena.allocator(out_arena)
		new_idx := len(list)
		_, _ = append(list, _Rename_File_Task{
			file_id        = fid,
			rel_path       = rel,
			abs_path       = abs_p,
			file_kind      = fkind,
			is_def_file    = is_def,
			import_sites   = make([dynamic]_Rename_Import_Site, 0, 4, out_alloc),
			reexport_sites = make([dynamic]_Rename_Reexport_Site, 0, 4, out_alloc),
		})
		idx_map[fid] = new_idx
		return new_idx, true
	}

	// 1. Definition file is always included.
	if _, def_ok := ensure_task(db, out_arena, abs_root, canonical.file_id, true, &task_idx_by_fid, &task_list); !def_ok {
		return nil, false
	}

	// File-local synthetic binding (resolved via AST at `file:line[:col]` under `include_locals = false`):
	// strictly scoped to its single defining file!
	if canonical.is_local_only {
		return task_list[:], true
	}

	// 2. CSS custom property cross-file propagation across explicit transitive `@import` (`css_import`)
	//    AND JS/TS/Svelte/Astro ES `import "../styles/tokens.css"` (`import`) edges!
	if canonical.kind == "cssvar" {
		css_queue := make([dynamic]i64, 0, 16, salloc)
		css_visited := make(map[i64]struct{}, 32, salloc)
		_, _ = append(&css_queue, canonical.file_id)
		css_visited[canonical.file_id] = {}

		cstmt, _, crc := sqlite.prepare(
			db,
			`SELECT DISTINCT src_file_id FROM edges WHERE dst_file_id = ? AND kind IN ('css_import', 'import', 'side_effect');`,
		)
		if crc != .OK {
			return nil, false
		}
		defer _ = sqlite.finalize(&cstmt)

		chead := 0
		for chead < len(css_queue) && chead < 4096 {
			cur_fid := css_queue[chead]
			chead += 1

			_ = sqlite.reset(&cstmt)
			_ = sqlite.clear_bindings(&cstmt)
			_ = sqlite.bind_int64(&cstmt, 1, cur_fid)

			for sqlite.step(&cstmt) == .ROW {
				src_fid := sqlite.column_int64(&cstmt, 0)
				if _, seen := css_visited[src_fid]; seen {
					continue
				}
				css_visited[src_fid] = {}
				_, _ = append(&css_queue, src_fid)

				if tidx, tok := ensure_task(db, out_arena, abs_root, src_fid, src_fid == canonical.file_id, &task_idx_by_fid, &task_list); tok {
					fk := task_list[tidx].file_kind
					if fk == .CSS || fk == .Svelte || fk == .Astro {
						task_list[tidx].is_css_importer = true
					}
				}
			}
		}

		slice.sort_by(task_list[:], proc(a, b: _Rename_File_Task) -> bool {
			return a.rel_path < b.rel_path
		})
		return task_list[:], true
	}

	// 2b. Exact ref files (`refs.dst_symbol_id == canonical.id` OR merged TS sibling declarations
	//    sharing `(file_id, qualname)` with `confidence == 'exact'`).
	{
		stmt, _, rc := sqlite.prepare(
			db,
			`SELECT DISTINCT r.src_file_id
			FROM refs r
			JOIN symbols s ON s.id = r.dst_symbol_id
			WHERE r.confidence = 'exact'
			  AND (r.dst_symbol_id = ? OR (s.file_id = ? AND s.qualname = ?));`,
		)
		if rc != .OK {
			return nil, false
		}
		defer _ = sqlite.finalize(&stmt)
		_ = sqlite.bind_int64(&stmt, 1, canonical.id)
		_ = sqlite.bind_int64(&stmt, 2, canonical.file_id)
		_ = sqlite.bind_text(&stmt, 3, canonical.qualname)
		for sqlite.step(&stmt) == .ROW {
			fid := sqlite.column_int64(&stmt, 0)
			_, _ = ensure_task(db, out_arena, abs_root, fid, fid == canonical.file_id, &task_idx_by_fid, &task_list)
		}
	}

	// 3. Transitive barrel re-export & import graph BFS!
	is_class_member := (canonical.kind == "method" || canonical.kind == "get" || canonical.kind == "set" || canonical.kind == "prop") &&
		canonical.parent_kind == "class"
	is_iface_member := (canonical.kind == "method" || canonical.kind == "get" || canonical.kind == "set" || canonical.kind == "prop") &&
		canonical.parent_kind == "iface"
	is_object_member := (canonical.kind == "method" || canonical.kind == "get" || canonical.kind == "set" || canonical.kind == "prop") &&
		(canonical.parent_kind == "const" || canonical.parent_kind == "var") &&
		len(canonical.parent_name) > 0
	is_private_member := is_class_member && len(canonical.name) > 0 && canonical.name[0] == '#'

	BFS_Item :: struct {
		file_id:         i64,
		export_name:     string,
		is_container_ns: bool,
	}
	push_bfs :: proc(scratch: ^arena.Arena, q: ^[dynamic]BFS_Item, vis: ^map[string]struct{}, item: BFS_Item) {
		key := _rename_arena_fmt(scratch, "%d:%d:%s:%d", item.file_id, len(item.export_name), item.export_name, 1 if item.is_container_ns else 0)
		if _, seen := vis[key]; seen {
			return
		}
		vis[key] = {}
		_, _ = append(q, item)
	}
	queue := make([dynamic]BFS_Item, 0, 16, salloc)
	visited := make(map[string]struct{}, 32, salloc)

	if (canonical.kind == "enummem" || canonical.parent_kind == "ns") && len(canonical.parent_name) > 0 {
		// B9d: For enum & TS namespace members, discover files importing the parent container
		// so `Enum.OldMember` / `Namespace.oldHelper()` get renamed without renaming the container!
		push_bfs(scratch, &queue, &visited, BFS_Item{
			file_id         = canonical.file_id,
			export_name     = canonical.parent_name,
			is_container_ns = true,
		})
	} else if is_object_member {
		// Compound object / React compound component members (`Tabs.Trigger`, `Card.Header`):
		// propagate the parent container (`Tabs` / `Card`) through named, aliased, default, barrel, and namespace imports.
		push_bfs(scratch, &queue, &visited, BFS_Item{
			file_id         = canonical.file_id,
			export_name     = canonical.parent_name,
			is_container_ns = true,
		})
		if canonical.parent_is_default {
			push_bfs(scratch, &queue, &visited, BFS_Item{
				file_id         = canonical.file_id,
				export_name     = "default",
				is_container_ns = true,
			})
		}
		if canonical.parent_id > 0 {
			astmt, _, arc := sqlite.prepare(
				db,
				`SELECT DISTINCT export_name FROM symbols
				WHERE file_id = ? AND canonical_symbol_id = ? AND export_name IS NOT NULL AND export_name != '';`,
			)
			if arc == .OK {
				defer _ = sqlite.finalize(&astmt)
				_ = sqlite.bind_int64(&astmt, 1, canonical.file_id)
				_ = sqlite.bind_int64(&astmt, 2, canonical.parent_id)
				for sqlite.step(&astmt) == .ROW {
					en := _rename_arena_clone(out_arena, sqlite.column_text(&astmt, 0))
					if len(en) > 0 {
						push_bfs(scratch, &queue, &visited, BFS_Item{
							file_id         = canonical.file_id,
							export_name     = en,
							is_container_ns = true,
						})
					}
				}
			}
		}
	} else if ((is_class_member && !is_private_member) || is_iface_member) && len(canonical.parent_name) > 0 {
		// BUG-4A-1 & BUG-4A-6: Propagate enclosing class / interface (and transitive subclasses,
		// sub-interfaces, and implementing classes) through the import/re-export BFS!
		push_bfs(scratch, &queue, &visited, BFS_Item{
			file_id         = canonical.file_id,
			export_name     = canonical.parent_name,
			is_container_ns = true,
		})
		if canonical.parent_is_default {
			push_bfs(scratch, &queue, &visited, BFS_Item{
				file_id         = canonical.file_id,
				export_name     = "default",
				is_container_ns = true,
			})
		}
		if canonical.parent_id > 0 {
			astmt, _, arc := sqlite.prepare(
				db,
				`SELECT DISTINCT export_name FROM symbols
				WHERE file_id = ? AND canonical_symbol_id = ? AND export_name IS NOT NULL AND export_name != '';`,
			)
			if arc == .OK {
				defer _ = sqlite.finalize(&astmt)
				_ = sqlite.bind_int64(&astmt, 1, canonical.file_id)
				_ = sqlite.bind_int64(&astmt, 2, canonical.parent_id)
				for sqlite.step(&astmt) == .ROW {
					en := _rename_arena_clone(out_arena, sqlite.column_text(&astmt, 0))
					if len(en) > 0 {
						push_bfs(scratch, &queue, &visited, BFS_Item{
							file_id         = canonical.file_id,
							export_name     = en,
							is_container_ns = true,
						})
					}
				}
			}

			sub_q := make([dynamic]i64, 0, 8, salloc)
			sub_seen := make(map[i64]struct{}, 16, salloc)
			_, _ = append(&sub_q, canonical.parent_id)
			sub_seen[canonical.parent_id] = {}

			sstmt, _, src := sqlite.prepare(
				db,
				`SELECT DISTINCT s.id, s.file_id, s.name, s.is_default
				FROM refs r
				JOIN symbols s ON s.id = r.src_symbol_id
				WHERE r.dst_symbol_id = ?
				  AND r.kind IN ('extends', 'implements')
				  AND r.confidence = 'exact'
				  AND s.kind IN ('class', 'iface');`,
			)
			if src == .OK {
				defer _ = sqlite.finalize(&sstmt)
				shead := 0
				for shead < len(sub_q) && shead < 512 {
					cur_pid := sub_q[shead]
					shead += 1

					_ = sqlite.reset(&sstmt)
					_ = sqlite.clear_bindings(&sstmt)
					_ = sqlite.bind_int64(&sstmt, 1, cur_pid)

					for sqlite.step(&sstmt) == .ROW {
						sub_id := sqlite.column_int64(&sstmt, 0)
						sub_fid := sqlite.column_int64(&sstmt, 1)
						sub_name := _rename_arena_clone(out_arena, sqlite.column_text(&sstmt, 2))
						sub_def := sqlite.column_int64(&sstmt, 3) != 0
						if _, already := sub_seen[sub_id]; already {
							continue
						}
						sub_seen[sub_id] = {}
						_, _ = append(&sub_q, sub_id)
						_, _ = ensure_task(db, out_arena, abs_root, sub_fid, sub_fid == canonical.file_id, &task_idx_by_fid, &task_list)
						if len(sub_name) > 0 {
							push_bfs(scratch, &queue, &visited, BFS_Item{
								file_id         = sub_fid,
								export_name     = sub_name,
								is_container_ns = true,
							})
						}
						if sub_def {
							push_bfs(scratch, &queue, &visited, BFS_Item{
								file_id         = sub_fid,
								export_name     = "default",
								is_container_ns = true,
							})
						}
					}
				}
			}
		}
	} else if !is_class_member && !is_iface_member && !is_object_member && canonical.kind != "cssvar" {
		// B7b: Check BOTH direct named export AND same-file `export { foo }` alias even when `is_default` is true
		// (e.g. `export default function foo() {} export { foo };`)!
		if len(canonical.export_name) > 0 && canonical.export_name == canonical.name && canonical.export_name != "default" {
			push_bfs(scratch, &queue, &visited, BFS_Item{file_id = canonical.file_id, export_name = canonical.export_name})
		} else {
			// Check if `export { foo }` in the same file created an `export_alias` with `export_name == canonical.name`.
			astmt, _, arc := sqlite.prepare(
				db,
				`SELECT export_name FROM symbols
				WHERE file_id = ? AND canonical_symbol_id = ? AND export_name = ?;`,
			)
			if arc == .OK {
				defer _ = sqlite.finalize(&astmt)
				_ = sqlite.bind_int64(&astmt, 1, canonical.file_id)
				_ = sqlite.bind_int64(&astmt, 2, canonical.id)
				_ = sqlite.bind_text(&astmt, 3, canonical.name)
				if sqlite.step(&astmt) == .ROW {
					push_bfs(scratch, &queue, &visited, BFS_Item{file_id = canonical.file_id, export_name = canonical.name})
				}
			}
		}
	}

	// Prepare edge lookup query once.
	if len(queue) > 0 {
		estmt, _, erc := sqlite.prepare(
			db,
			`SELECT src_file_id, kind, specifier, imported_name, exported_name, line
			FROM edges
			WHERE dst_file_id = ? AND kind IN ('import', 'import_type', 'dynamic_import', 'reexport_named', 'reexport_all');`,
		)
		if erc != .OK {
			return nil, false
		}
		defer _ = sqlite.finalize(&estmt)

		head := 0
		for head < len(queue) && head < 4096 {
			cur := queue[head]
			head += 1

			_ = sqlite.reset(&estmt)
			_ = sqlite.clear_bindings(&estmt)
			_ = sqlite.bind_int64(&estmt, 1, cur.file_id)

			for sqlite.step(&estmt) == .ROW {
				src_fid := sqlite.column_int64(&estmt, 0)
				ekind := sqlite.column_text(&estmt, 1)
				spec := _rename_arena_clone(out_arena, sqlite.column_text(&estmt, 2))
				iname := _rename_arena_clone(out_arena, sqlite.column_text(&estmt, 3))
				ename := _rename_arena_clone(out_arena, sqlite.column_text(&estmt, 4))
				eline := u32(max(sqlite.column_int64(&estmt, 5), 1))

				switch ekind {
				case "import", "import_type", "dynamic_import":
					allow_ns_container := cur.is_container_ns && (is_iface_member || is_object_member)
					if iname == cur.export_name || (!cur.is_container_ns && iname == "*") || (allow_ns_container && iname == "*") {
						eff_imported := cur.export_name if (allow_ns_container && iname == "*") else iname
						tidx, tok := ensure_task(db, out_arena, abs_root, src_fid, src_fid == canonical.file_id, &task_idx_by_fid, &task_list)
						if tok {
							_ = _append_unique_import_site(&task_list[tidx].import_sites, _Rename_Import_Site{
								specifier       = spec,
								imported_name   = eff_imported,
								line            = eline,
								is_namespace    = iname == "*",
								is_container_ns = cur.is_container_ns,
								is_dynamic      = ekind == "dynamic_import",
							})
						}
					}

				case "reexport_named":
					if iname == cur.export_name {
						if cur.is_container_ns {
							// Parent enum/namespace/container re-exported: propagate under `ename` as container without editing barrel!
							push_bfs(scratch, &queue, &visited, BFS_Item{file_id = src_fid, export_name = ename, is_container_ns = true})
							continue
						}
						tidx, tok := ensure_task(db, out_arena, abs_root, src_fid, src_fid == canonical.file_id, &task_idx_by_fid, &task_list)
						if tok {
							_append_unique_reexport_site(&task_list[tidx].reexport_sites, _Rename_Reexport_Site{
								specifier     = spec,
								imported_name = iname,
								exported_name = ename,
								line          = eline,
							})
							// B7c: Propagate downstream ONLY if this barrel's exported name actually changes!
							// Direct `export { foo } from "./a"` or unaliased `import { foo }; export { foo };` propagates;
							// indirect `import { foo as localFoo }; export { localFoo as foo };` preserves `"foo"`!
							if ename == cur.export_name {
								should_prop := true
								if b_bytes, b_err := os.read_entire_file(task_list[tidx].abs_path, alloc); b_err == nil {
									should_prop = _rename_reexport_propagates_export_name(
										scratch,
										task_list[tidx].abs_path,
										task_list[tidx].file_kind,
										string(b_bytes),
										spec,
										iname,
										ename,
									)
									delete(b_bytes, alloc)
								}
								if should_prop {
									push_bfs(scratch, &queue, &visited, BFS_Item{file_id = src_fid, export_name = ename})
								}
							}
						}
					}

				case "reexport_all":
					// `export * from "./a"` needs no textual edit itself, but transparently re-exports non-default `cur.export_name`!
					if cur.export_name != "default" {
						push_bfs(scratch, &queue, &visited, BFS_Item{file_id = src_fid, export_name = cur.export_name, is_container_ns = cur.is_container_ns})
					}
				}
			}
		}
	}

	// 3b. For interface member renames, discover across all files referencing the interface:
	//     - React components & compound sub-components taking this props interface (`<Comp prop=... />`, `<Tabs.Trigger prop=... />`)
	//     - Typed functions accepting this interface (or array of it) (`renderCols([{ header: "A" }])`)
	//     - Container interfaces/type-aliases with properties of this interface (or array of it) (`TableConfig<T>`)
	//     and propagate all three through the import/re-export graph!
	if is_iface_member {
		Comp_BFS_Item :: struct {
			file_id:         i64,
			export_name:     string,
			compound_member: string,
		}
		Fn_BFS_Item :: struct {
			file_id:     i64,
			export_name: string,
			param_idx:   int,
			is_array:    bool,
		}
		Container_Prop_BFS_Item :: struct {
			file_id:     i64,
			export_name: string,
			prop_name:   string,
			is_array:    bool,
		}
		push_comp_bfs :: proc(scratch: ^arena.Arena, q: ^[dynamic]Comp_BFS_Item, vis: ^map[string]struct{}, item: Comp_BFS_Item) {
			key := _rename_arena_fmt(scratch, "%d:%d:%s:%d:%s", item.file_id, len(item.export_name), item.export_name, len(item.compound_member), item.compound_member)
			if _, seen := vis[key]; seen {
				return
			}
			vis[key] = {}
			_, _ = append(q, item)
		}
		push_fn_bfs :: proc(scratch: ^arena.Arena, q: ^[dynamic]Fn_BFS_Item, vis: ^map[string]struct{}, item: Fn_BFS_Item) {
			key := _rename_arena_fmt(scratch, "%d:%d:%s:%d:%d", item.file_id, len(item.export_name), item.export_name, item.param_idx, 1 if item.is_array else 0)
			if _, seen := vis[key]; seen {
				return
			}
			vis[key] = {}
			_, _ = append(q, item)
		}
		push_cprop_bfs :: proc(scratch: ^arena.Arena, q: ^[dynamic]Container_Prop_BFS_Item, vis: ^map[string]struct{}, item: Container_Prop_BFS_Item) {
			key := _rename_arena_fmt(scratch, "%d:%d:%s:%d:%s:%d", item.file_id, len(item.export_name), item.export_name, len(item.prop_name), item.prop_name, 1 if item.is_array else 0)
			if _, seen := vis[key]; seen {
				return
			}
			vis[key] = {}
			_, _ = append(q, item)
		}

		comp_queue := make([dynamic]Comp_BFS_Item, 0, 8, salloc)
		comp_visited := make(map[string]struct{}, 16, salloc)
		fn_queue := make([dynamic]Fn_BFS_Item, 0, 8, salloc)
		fn_visited := make(map[string]struct{}, 16, salloc)
		cprop_queue := make([dynamic]Container_Prop_BFS_Item, 0, 8, salloc)
		cprop_visited := make(map[string]struct{}, 16, salloc)

		initial_task_count := len(task_list)
		for i in 0 ..< initial_task_count {
			t := &task_list[i]
			if !_rename_is_js_ts_kind(t.file_kind) {
				continue
			}
			if src_bytes, r_err := os.read_entire_file(t.abs_path, alloc); r_err == nil {
				exps := _rename_discover_iface_exports(out_arena, scratch, t, canonical, string(src_bytes))
				delete(src_bytes, alloc)
				for rc in exps.react_comps {
					push_comp_bfs(scratch, &comp_queue, &comp_visited, Comp_BFS_Item{
						file_id         = t.file_id,
						export_name     = rc.export_name,
						compound_member = rc.compound_member,
					})
				}
				for tf in exps.typed_fns {
					push_fn_bfs(scratch, &fn_queue, &fn_visited, Fn_BFS_Item{
						file_id     = t.file_id,
						export_name = tf.export_name,
						param_idx   = tf.param_idx,
						is_array    = tf.is_array,
					})
				}
				for cp in exps.container_props {
					push_cprop_bfs(scratch, &cprop_queue, &cprop_visited, Container_Prop_BFS_Item{
						file_id     = t.file_id,
						export_name = cp.export_name,
						prop_name   = cp.prop_name,
						is_array    = cp.is_array,
					})
				}
			}
		}

		has_imp_stmt, _, hirc := sqlite.prepare(
			db,
			`SELECT 1 FROM edges WHERE dst_file_id = ? AND kind IN ('import', 'import_type', 'reexport_named', 'reexport_all') LIMIT 1;`,
		)
		defer if hirc == .OK {
			_ = sqlite.finalize(&has_imp_stmt)
		}

		// 3b-i. Propagate React components & compound sub-components.
		if len(comp_queue) > 0 {
			cstmt, _, crc := sqlite.prepare(
				db,
				`SELECT src_file_id, kind, specifier, imported_name, exported_name, line
				FROM edges
				WHERE dst_file_id = ? AND kind IN ('import', 'reexport_named', 'reexport_all');`,
			)
			if crc == .OK {
				defer _ = sqlite.finalize(&cstmt)

				chead := 0
				for chead < len(comp_queue) && chead < 4096 {
					cur := comp_queue[chead]
					chead += 1

					_ = sqlite.reset(&cstmt)
					_ = sqlite.clear_bindings(&cstmt)
					_ = sqlite.bind_int64(&cstmt, 1, cur.file_id)

					for sqlite.step(&cstmt) == .ROW {
						src_fid := sqlite.column_int64(&cstmt, 0)
						ekind := sqlite.column_text(&cstmt, 1)
						spec := _rename_arena_clone(out_arena, sqlite.column_text(&cstmt, 2))
						iname := _rename_arena_clone(out_arena, sqlite.column_text(&cstmt, 3))
						ename := _rename_arena_clone(out_arena, sqlite.column_text(&cstmt, 4))
						eline := u32(max(sqlite.column_int64(&cstmt, 5), 1))

						switch ekind {
						case "import":
							if iname == cur.export_name || iname == "*" {
								tidx, tok := ensure_task(db, out_arena, abs_root, src_fid, src_fid == canonical.file_id, &task_idx_by_fid, &task_list)
								if tok {
									eff_imported := cur.export_name if iname == "*" else iname
									new_site := _Rename_Import_Site{
										specifier          = spec,
										imported_name      = eff_imported,
										line               = eline,
										is_namespace       = iname == "*",
										is_react_component = true,
										compound_member    = cur.compound_member,
									}
									added := _append_unique_import_site(&task_list[tidx].import_sites, new_site)
									// If this consumer file is itself imported by other files, check if it
									// re-exports a wrapped/aliased/compound component (e.g. `export const MemoTable = memo(DataTable)`,
									// `export const MyTabs = Object.assign(Base, { Trigger: TabsTrigger })`, or `export default DataTable`).
									if added && hirc == .OK && _rename_is_js_ts_kind(task_list[tidx].file_kind) {
										_ = sqlite.reset(&has_imp_stmt)
										_ = sqlite.clear_bindings(&has_imp_stmt)
										_ = sqlite.bind_int64(&has_imp_stmt, 1, src_fid)
										if sqlite.step(&has_imp_stmt) == .ROW {
											if src_bytes, r_err := os.read_entire_file(task_list[tidx].abs_path, alloc); r_err == nil {
												new_sites := [1]_Rename_Import_Site{new_site}
												re_exps := _rename_discover_reexported_react_components(out_arena, scratch, &task_list[tidx], new_sites[:], string(src_bytes))
												delete(src_bytes, alloc)
												for re_comp in re_exps {
													push_comp_bfs(scratch, &comp_queue, &comp_visited, Comp_BFS_Item{
														file_id         = src_fid,
														export_name     = re_comp.export_name,
														compound_member = re_comp.compound_member,
													})
												}
											}
										}
									}
								}
							}

						case "reexport_named":
							if iname == cur.export_name {
								push_comp_bfs(scratch, &comp_queue, &comp_visited, Comp_BFS_Item{
									file_id         = src_fid,
									export_name     = ename,
									compound_member = cur.compound_member,
								})
							}

						case "reexport_all":
							if cur.export_name != "default" {
								push_comp_bfs(scratch, &comp_queue, &comp_visited, Comp_BFS_Item{
									file_id         = src_fid,
									export_name     = cur.export_name,
									compound_member = cur.compound_member,
								})
							}
						}
					}
				}
			}
		}

		// 3b-ii. Propagate exported functions taking the target interface (or array of it) as parameter.
		if len(fn_queue) > 0 {
			fstmt, _, frc := sqlite.prepare(
				db,
				`SELECT src_file_id, kind, specifier, imported_name, exported_name, line
				FROM edges
				WHERE dst_file_id = ? AND kind IN ('import', 'reexport_named', 'reexport_all');`,
			)
			if frc == .OK {
				defer _ = sqlite.finalize(&fstmt)

				fhead := 0
				for fhead < len(fn_queue) && fhead < 4096 {
					cur := fn_queue[fhead]
					fhead += 1

					_ = sqlite.reset(&fstmt)
					_ = sqlite.clear_bindings(&fstmt)
					_ = sqlite.bind_int64(&fstmt, 1, cur.file_id)

					for sqlite.step(&fstmt) == .ROW {
						src_fid := sqlite.column_int64(&fstmt, 0)
						ekind := sqlite.column_text(&fstmt, 1)
						spec := _rename_arena_clone(out_arena, sqlite.column_text(&fstmt, 2))
						iname := _rename_arena_clone(out_arena, sqlite.column_text(&fstmt, 3))
						ename := _rename_arena_clone(out_arena, sqlite.column_text(&fstmt, 4))
						eline := u32(max(sqlite.column_int64(&fstmt, 5), 1))

						switch ekind {
						case "import":
							if iname == cur.export_name || iname == "*" {
								tidx, tok := ensure_task(db, out_arena, abs_root, src_fid, src_fid == canonical.file_id, &task_idx_by_fid, &task_list)
								if tok {
									eff_imported := cur.export_name if iname == "*" else iname
									_ = _append_unique_import_site(&task_list[tidx].import_sites, _Rename_Import_Site{
										specifier         = spec,
										imported_name     = eff_imported,
										line              = eline,
										is_namespace      = iname == "*",
										is_typed_fn       = true,
										fn_param_idx      = cur.param_idx,
										fn_param_is_array = cur.is_array,
									})
								}
							}

						case "reexport_named":
							if iname == cur.export_name {
								push_fn_bfs(scratch, &fn_queue, &fn_visited, Fn_BFS_Item{
									file_id     = src_fid,
									export_name = ename,
									param_idx   = cur.param_idx,
									is_array    = cur.is_array,
								})
							}

						case "reexport_all":
							if cur.export_name != "default" {
								push_fn_bfs(scratch, &fn_queue, &fn_visited, Fn_BFS_Item{
									file_id     = src_fid,
									export_name = cur.export_name,
									param_idx   = cur.param_idx,
									is_array    = cur.is_array,
								})
							}
						}
					}
				}
			}
		}

		// 3b-iii. Propagate exported container interfaces/type-aliases with properties of target interface (or array).
		if len(cprop_queue) > 0 {
			cpstmt, _, cprc := sqlite.prepare(
				db,
				`SELECT src_file_id, kind, specifier, imported_name, exported_name, line
				FROM edges
				WHERE dst_file_id = ? AND kind IN ('import', 'import_type', 'reexport_named', 'reexport_all');`,
			)
			if cprc == .OK {
				defer _ = sqlite.finalize(&cpstmt)

				cphead := 0
				for cphead < len(cprop_queue) && cphead < 4096 {
					cur := cprop_queue[cphead]
					cphead += 1

					_ = sqlite.reset(&cpstmt)
					_ = sqlite.clear_bindings(&cpstmt)
					_ = sqlite.bind_int64(&cpstmt, 1, cur.file_id)

					for sqlite.step(&cpstmt) == .ROW {
						src_fid := sqlite.column_int64(&cpstmt, 0)
						ekind := sqlite.column_text(&cpstmt, 1)
						spec := _rename_arena_clone(out_arena, sqlite.column_text(&cpstmt, 2))
						iname := _rename_arena_clone(out_arena, sqlite.column_text(&cpstmt, 3))
						ename := _rename_arena_clone(out_arena, sqlite.column_text(&cpstmt, 4))
						eline := u32(max(sqlite.column_int64(&cpstmt, 5), 1))

						switch ekind {
						case "import", "import_type":
							if iname == cur.export_name || iname == "*" {
								tidx, tok := ensure_task(db, out_arena, abs_root, src_fid, src_fid == canonical.file_id, &task_idx_by_fid, &task_list)
								if tok {
									eff_imported := cur.export_name if iname == "*" else iname
									new_site := _Rename_Import_Site{
										specifier          = spec,
										imported_name      = eff_imported,
										line               = eline,
										is_namespace       = iname == "*",
										is_container_prop  = true,
										container_prop     = cur.prop_name,
										container_is_array = cur.is_array,
									}
									added := _append_unique_import_site(&task_list[tidx].import_sites, new_site)
									// If this consumer file is itself imported by other files, check if it exports
									// sub-interfaces / type aliases extending or aliasing the imported container type.
									if added && hirc == .OK && _rename_is_js_ts_kind(task_list[tidx].file_kind) {
										_ = sqlite.reset(&has_imp_stmt)
										_ = sqlite.clear_bindings(&has_imp_stmt)
										_ = sqlite.bind_int64(&has_imp_stmt, 1, src_fid)
										if sqlite.step(&has_imp_stmt) == .ROW {
											if src_bytes, r_err := os.read_entire_file(task_list[tidx].abs_path, alloc); r_err == nil {
												new_sites := [1]_Rename_Import_Site{new_site}
												re_cps := _rename_discover_reexported_container_props(out_arena, scratch, &task_list[tidx], new_sites[:], string(src_bytes))
												delete(src_bytes, alloc)
												for re_cp in re_cps {
													push_cprop_bfs(scratch, &cprop_queue, &cprop_visited, Container_Prop_BFS_Item{
														file_id     = src_fid,
														export_name = re_cp.export_name,
														prop_name   = re_cp.prop_name,
														is_array    = re_cp.is_array,
													})
												}
											}
										}
									}
								}
							}

						case "reexport_named":
							if iname == cur.export_name {
								push_cprop_bfs(scratch, &cprop_queue, &cprop_visited, Container_Prop_BFS_Item{
									file_id     = src_fid,
									export_name = ename,
									prop_name   = cur.prop_name,
									is_array    = cur.is_array,
								})
							}

						case "reexport_all":
							if cur.export_name != "default" {
								push_cprop_bfs(scratch, &cprop_queue, &cprop_visited, Container_Prop_BFS_Item{
									file_id     = src_fid,
									export_name = cur.export_name,
									prop_name   = cur.prop_name,
									is_array    = cur.is_array,
								})
							}
						}
					}
				}
			}
		}
	}

	// Sort deterministically by rel_path so output, diffs, and verification order are 100% reproducible.
	slice.sort_by(task_list[:], proc(a, b: _Rename_File_Task) -> bool {
		return a.rel_path < b.rel_path
	})

	return task_list[:], true
}

@(private = "file")
_append_unique_import_site :: proc(list: ^[dynamic]_Rename_Import_Site, site: _Rename_Import_Site) -> bool {
	for ex in list {
		if ex.specifier == site.specifier &&
		   ex.imported_name == site.imported_name &&
		   ex.is_namespace == site.is_namespace &&
		   ex.is_container_ns == site.is_container_ns &&
		   ex.is_react_component == site.is_react_component &&
		   ex.is_dynamic == site.is_dynamic &&
		   ex.is_typed_fn == site.is_typed_fn &&
		   ex.fn_param_idx == site.fn_param_idx &&
		   ex.fn_param_is_array == site.fn_param_is_array &&
		   ex.is_container_prop == site.is_container_prop &&
		   ex.container_prop == site.container_prop &&
		   ex.container_is_array == site.container_is_array &&
		   ex.compound_member == site.compound_member {
			return false
		}
	}
	_, _ = append(list, site)
	return true
}

@(private = "file")
_append_unique_reexport_site :: proc(list: ^[dynamic]_Rename_Reexport_Site, site: _Rename_Reexport_Site) {
	for ex in list {
		if ex.specifier == site.specifier && ex.imported_name == site.imported_name && ex.exported_name == site.exported_name {
			return
		}
	}
	_, _ = append(list, site)
}

@(private = "file", require_results)
_rename_collect_heuristic_refs :: proc(
	db: ^sqlite.DB,
	out_arena: ^arena.Arena,
	canonical: ^_Rename_Canonical_Sym,
) -> []Rename_Skipped_Heuristic {
	out_alloc := arena.allocator(out_arena)
	out := make([dynamic]Rename_Skipped_Heuristic, 0, 8, out_alloc)

	stmt, _, rc := sqlite.prepare(
		db,
		`SELECT f.rel_path, COALESCE(src.qualname, '<module>'), r.kind, r.line, r.col
		FROM refs r
		JOIN files f ON f.id = r.src_file_id
		LEFT JOIN symbols src ON src.id = r.src_symbol_id
		WHERE r.confidence = 'heuristic' AND r.target_name = ?
		ORDER BY f.rel_path ASC, r.line ASC, r.col ASC;`,
	)
	if rc != .OK {
		return nil
	}
	defer _ = sqlite.finalize(&stmt)
	_ = sqlite.bind_text(&stmt, 1, canonical.name)

	for sqlite.step(&stmt) == .ROW {
		_, _ = append(&out, Rename_Skipped_Heuristic{
			rel_path = _rename_arena_clone(out_arena, sqlite.column_text(&stmt, 0)),
			from     = _rename_arena_clone(out_arena, sqlite.column_text(&stmt, 1)),
			kind     = _rename_arena_clone(out_arena, sqlite.column_text(&stmt, 2)),
			line     = sqlite.column_int64(&stmt, 3),
			col      = sqlite.column_int64(&stmt, 4),
		})
	}
	return out[:]
}

@(private = "file", require_results)
_rename_lookup_file_rel_path :: proc(
	db: ^sqlite.DB,
	out_arena: ^arena.Arena,
	file_id: i64,
) -> (string, bool) {
	stmt, _, rc := sqlite.prepare(db, "SELECT rel_path FROM files WHERE id = ?;")
	if rc != .OK {
		return "", false
	}
	defer _ = sqlite.finalize(&stmt)
	_ = sqlite.bind_int64(&stmt, 1, file_id)
	if sqlite.step(&stmt) != .ROW {
		return "", false
	}
	return _rename_arena_clone(out_arena, sqlite.column_text(&stmt, 0)), true
}

// =============================================================================
// Atomic Multi-File Commit + Symlink Safety + Rollback
// =============================================================================

@(private = "file", require_results)
_rename_commit_files_atomic :: proc(
	files: []Rename_File_Plan,
	out_arena: ^arena.Arena,
	err_detail: ^string,
	alloc: mem.Allocator,
) -> Rename_Error {
	// Pre-flight symlink & permission check for every file BEFORE writing a single byte.
	perms, p_err := make([]os.Permissions, len(files), alloc)
	if p_err != .None {
		return .OOM
	}
	defer delete(perms, alloc)

	for f, i in files {
		fi, s_err := os.stat_do_not_follow_links(f.abs_path, alloc)
		if s_err != nil {
			err_detail^ = _rename_arena_fmt(out_arena, "failed to stat '%s' before commit", f.rel_path)
			return .Write_Error
		}
		is_sym := fi.type == .Symlink
		mode := fi.mode
		os.file_info_delete(fi, alloc)
		if is_sym {
			err_detail^ = _rename_arena_fmt(out_arena, "refusing to overwrite symlink '%s'", f.rel_path)
			return .Write_Error
		}
		perms[i] = mode
	}

	pid := os.get_pid()
	committed := 0

	for f, i in files {
		if !_rename_atomic_replace_one(f.abs_path, f.new_source, perms[i], pid, i, alloc) {
			// M2: Roll back all previously committed files and track rollback success/failure accurately!
			rolled_back := 0
			rollback_failed := 0
			for j := committed - 1; j >= 0; j -= 1 {
				if _rename_atomic_replace_one(files[j].abs_path, files[j].old_source, perms[j], pid, 100_000 + j, alloc) {
					rolled_back += 1
				} else {
					rollback_failed += 1
				}
			}
			if rollback_failed > 0 {
				err_detail^ = _rename_arena_fmt(
					out_arena,
					"failed atomic write for '%s'; rolled back %d file(s), %d rollback(s) failed",
					f.rel_path,
					rolled_back,
					rollback_failed,
				)
			} else {
				err_detail^ = _rename_arena_fmt(
					out_arena,
					"failed atomic write for '%s'; rolled back %d file(s)",
					f.rel_path,
					rolled_back,
				)
			}
			return .Write_Error
		}
		committed += 1
	}

	return .None
}

@(private = "file", require_results)
_rename_atomic_replace_one :: proc(
	abs_path: string,
	content: string,
	perm: os.Permissions,
	pid: int,
	seq: int,
	alloc: mem.Allocator,
) -> bool {
	tmp_path := fmt.aprintf("%s.mimir-rename.%d.%d.tmp", abs_path, pid, seq, allocator = alloc)
	defer delete(tmp_path, alloc)

	eff_perm := perm if perm != {} else (os.Permissions_Read_All + {.Write_User})
	if w_err := os.write_entire_file(tmp_path, content, eff_perm); w_err != nil {
		_ = os.remove(tmp_path)
		return false
	}
	if r_err := os.rename(tmp_path, abs_path); r_err != nil {
		_ = os.remove(tmp_path)
		return false
	}
	return true
}

// =============================================================================
// Path, Arena & Parsing Helpers (Self-Contained, `_rename_*` Prefixed)
// =============================================================================

@(private = "file", require_results)
_rename_init_result_arena :: proc(res: ^Rename_Result) -> bool {
	if aerr := arena.init(&res.arena_mem, {mode = .Growing_VM, reserve_size = 2 * mem.Megabyte}); aerr != nil {
		return false
	}
	res.has_arena = true
	return true
}

@(private = "file", require_results)
_rename_arena_clone :: proc(a: ^arena.Arena, s: string) -> string {
	if len(s) == 0 {
		return ""
	}
	out, err := arena.alloc_string(a, s)
	if err != nil {
		return ""
	}
	return out
}

@(private = "file", require_results)
_rename_arena_fmt :: proc(a: ^arena.Arena, format: string, args: ..any) -> string {
	return fmt.aprintf(format, ..args, allocator = arena.allocator(a))
}

@(private = "file", require_results)
_rename_abs_root :: proc(raw_root: string, alloc: mem.Allocator) -> (string, bool) {
	abs_root, err := os.get_absolute_path(raw_root, alloc)
	if err != nil {
		return "", false
	}
	end := len(abs_root)
	for end > 1 && abs_root[end - 1] == '/' {
		end -= 1
	}
	if end == len(abs_root) {
		return abs_root, true
	}
	trimmed, terr := strings.clone(abs_root[:end], alloc)
	delete(abs_root, alloc)
	if terr != .None {
		return "", false
	}
	return trimmed, true
}

@(private = "file", require_results)
_rename_resolve_map_paths :: proc(
	abs_root: string,
	opts: Rename_Options,
	alloc: mem.Allocator,
) -> (cache_dir_abs: string, map_dir_abs: string, db_path: string, lock_path: string, ok: bool) {
	raw_cache := opts.cache_dir
	if len(raw_cache) == 0 && opts.cfg != nil && len(opts.cfg.workspace.cache_dir) > 0 {
		raw_cache = opts.cfg.workspace.cache_dir
	}
	if len(raw_cache) == 0 {
		raw_cache = config.DEFAULT_WORKSPACE_CACHE_DIR
	}
	norm_cache, nc_ok := _rename_norm_rel_path(raw_cache, alloc)
	if !nc_ok || len(norm_cache) == 0 {
		return "", "", "", "", false
	}
	defer delete(norm_cache, alloc)

	cdir_joined, cdir_err := os.join_path({abs_root, norm_cache}, alloc)
	if cdir_err != nil {
		return "", "", "", "", false
	}
	mdir_joined, mdir_err := os.join_path({cdir_joined, mimir_map.MAP_SUBDIR}, alloc)
	if mdir_err != nil {
		delete(cdir_joined, alloc)
		return "", "", "", "", false
	}
	db_joined, db_err := os.join_path({mdir_joined, mimir_map.MAP_DB_FILENAME}, alloc)
	if db_err != nil {
		delete(mdir_joined, alloc)
		delete(cdir_joined, alloc)
		return "", "", "", "", false
	}
	lk_joined, lk_err := os.join_path({mdir_joined, mimir_map.MAP_LOCK_FILENAME}, alloc)
	if lk_err != nil {
		delete(mdir_joined, alloc)
		delete(cdir_joined, alloc)
		delete(db_joined, alloc)
		return "", "", "", "", false
	}
	return cdir_joined, mdir_joined, db_joined, lk_joined, true
}

@(private = "file", require_results)
_rename_cache_dir_is_writable :: proc(cache_dir_abs: string, alloc: mem.Allocator) -> bool {
	if len(cache_dir_abs) == 0 || !os.is_directory(cache_dir_abs) {
		return false
	}
	probe_name := fmt.aprintf(".mimir-rename-wprobe.%d.tmp", os.get_pid(), allocator = alloc)
	defer delete(probe_name, alloc)
	probe_path, j_err := os.join_path({cache_dir_abs, probe_name}, alloc)
	if j_err != nil {
		return false
	}
	defer delete(probe_path, alloc)

	f, o_err := os.open(probe_path, os.O_CREATE | os.O_EXCL | os.O_WRONLY, os.Permissions_Read_All + {.Write_User})
	if o_err != nil {
		return false
	}
	_ = os.close(f)
	_ = os.remove(probe_path)
	return true
}

@(private = "file", require_results)
_rename_should_collect_heuristics :: proc(db: ^sqlite.DB, canonical: ^_Rename_Canonical_Sym) -> bool {
	if canonical.is_local_only {
		return false
	}
	if canonical.kind == "cssvar" || canonical.kind == "component" {
		return true
	}
	// Class/enum/namespace/interface members can be accessed via `obj.member` in other files.
	switch canonical.kind {
	case "method", "get", "set", "prop", "enummem":
		return true
	}
	if len(canonical.parent_name) > 0 {
		switch canonical.parent_kind {
		case "class", "enum", "ns", "iface":
			return true
		}
	}
	// Exported symbols may have dynamic/heuristic cross-file property references.
	if len(canonical.export_name) > 0 || canonical.is_default {
		return true
	}
	// Check same-file `export { localSym }` alias pointing to this canonical symbol.
	if canonical.id > 0 {
		stmt, _, rc := sqlite.prepare(
			db,
			`SELECT 1 FROM symbols WHERE file_id = ? AND canonical_symbol_id = ? AND export_name IS NOT NULL AND export_name != '' LIMIT 1;`,
		)
		if rc == .OK {
			defer _ = sqlite.finalize(&stmt)
			_ = sqlite.bind_int64(&stmt, 1, canonical.file_id)
			_ = sqlite.bind_int64(&stmt, 2, canonical.id)
			if sqlite.step(&stmt) == .ROW {
				return true
			}
		}
	}
	return false
}

@(private = "file", require_results)
_rename_filter_rewritten_heuristics :: proc(
	out_arena: ^arena.Arena,
	heuristics: []Rename_Skipped_Heuristic,
	planned_files: []Rename_File_Plan,
) -> []Rename_Skipped_Heuristic {
	out_alloc := arena.allocator(out_arena)
	kept := make([dynamic]Rename_Skipped_Heuristic, 0, len(heuristics), out_alloc)
	for h in heuristics {
		rewritten := false
		for &pf in planned_files {
			if pf.rel_path != h.rel_path {
				continue
			}
			for ed in pf.edits {
				if i64(ed.line) != h.line {
					continue
				}
				ed_col := i64(ed.col)
				ed_end_col := ed_col + max(i64(len(ed.old_text)), 1)
				if h.col == ed_col || (h.col >= ed_col && h.col < ed_end_col) {
					rewritten = true
					break
				}
			}
			if rewritten {
				break
			}
		}
		if !rewritten {
			_, _ = append(&kept, h)
		}
	}
	return kept[:]
}

@(private = "file", require_results)
_rename_lookup_file_id :: proc(db: ^sqlite.DB, rel_path: string) -> (i64, bool) {
	stmt, _, rc := sqlite.prepare(db, "SELECT id FROM files WHERE rel_path = ?;")
	if rc != .OK {
		return 0, false
	}
	defer _ = sqlite.finalize(&stmt)
	_ = sqlite.bind_text(&stmt, 1, rel_path)
	if sqlite.step(&stmt) != .ROW {
		return 0, false
	}
	return sqlite.column_int64(&stmt, 0), true
}

@(private = "file", require_results)
_rename_resolve_file_loc_target :: proc(
	db: ^sqlite.DB,
	out_arena: ^arena.Arena,
	scratch: ^arena.Arena,
	abs_root: string,
	f_norm: string,
	line_num: i64,
	col_num: i64,
	alloc: mem.Allocator,
) -> (
	canonical: _Rename_Canonical_Sym,
	candidates: []Rename_Candidate,
	err: Rename_Error,
) {
	salloc := arena.allocator(scratch)
	file_id, f_ok := _rename_lookup_file_id(db, f_norm)
	if !f_ok {
		return {}, nil, .Not_Found
	}

	file_kind := workspace.classify_path(f_norm)
	is_ast_supported := _rename_is_js_ts_kind(file_kind) || file_kind == .Svelte || file_kind == .Astro || file_kind == .CSS

	// When `col_num == 0` (`file:line`), check DB symbols whose declaration starts on `line_num` first
	// so `file:1` on `export function foo(a, b) {` resolves cleanly to `foo` instead of parameter `a`.
	if col_num == 0 {
		stmt, _, rc := sqlite.prepare(
			db,
			`SELECT s.id, COALESCE(s.canonical_symbol_id, 0), s.file_id, f.rel_path, s.name, s.qualname, s.kind, s.start_line
			FROM symbols s JOIN files f ON f.id = s.file_id
			WHERE f.id = ? AND s.kind != 'module' AND s.start_line = ?
			ORDER BY s.start_col ASC, (s.byte_end - s.byte_start) DESC;`,
		)
		if rc != .OK {
			return {}, nil, .Index_Error
		}
		defer _ = sqlite.finalize(&stmt)
		_ = sqlite.bind_int64(&stmt, 1, file_id)
		_ = sqlite.bind_int64(&stmt, 2, line_num)

		rows := _rename_read_sym_rows(&stmt, scratch, salloc)
		if len(rows) == 1 {
			return _rename_load_canonical_sym(db, out_arena, rows[0].id, rows[0].canonical_symbol_id)
		}
		if len(rows) > 1 {
			first_cid := rows[0].canonical_symbol_id if rows[0].canonical_symbol_id > 0 else rows[0].id
			all_same := true
			for i in 1 ..< len(rows) {
				cid := rows[i].canonical_symbol_id if rows[i].canonical_symbol_id > 0 else rows[i].id
				if cid != first_cid {
					all_same = false
					break
				}
			}
			if all_same {
				return _rename_load_canonical_sym(db, out_arena, rows[0].id, rows[0].canonical_symbol_id)
			}
			return {}, _rename_rows_to_candidates(out_arena, rows), .Ambiguous_Target
		}
		if !is_ast_supported {
			return {}, nil, .Not_Found
		}
	}

	if !is_ast_supported {
		// Non-code indexed files (e.g. `.md` headings): only match symbols starting on `line_num`
		// with exact column range on that line so unsupported kinds still report `.Unsupported_Kind`.
		stmt, _, rc := sqlite.prepare(
			db,
			`SELECT s.id, COALESCE(s.canonical_symbol_id, 0), s.file_id, f.rel_path, s.name, s.qualname, s.kind, s.start_line
			FROM symbols s JOIN files f ON f.id = s.file_id
			WHERE f.id = ? AND s.kind != 'module'
			  AND s.start_line = ? AND s.start_col <= ?
			  AND (s.end_line > ? OR s.end_col >= ?)
			ORDER BY (s.byte_end - s.byte_start) ASC LIMIT 1;`,
		)
		if rc != .OK {
			return {}, nil, .Index_Error
		}
		defer _ = sqlite.finalize(&stmt)
		_ = sqlite.bind_int64(&stmt, 1, file_id)
		_ = sqlite.bind_int64(&stmt, 2, line_num)
		_ = sqlite.bind_int64(&stmt, 3, col_num)
		_ = sqlite.bind_int64(&stmt, 4, line_num)
		_ = sqlite.bind_int64(&stmt, 5, col_num)

		rows := _rename_read_sym_rows(&stmt, scratch, salloc)
		if len(rows) == 0 {
			return {}, nil, .Not_Found
		}
		return _rename_load_canonical_sym(db, out_arena, rows[0].id, rows[0].canonical_symbol_id)
	}

	// Parse the target file directly with Mimir's real AST + semantic analyzer!
	abs_path, ap_ok := _rename_join_arena_path(scratch, abs_root, f_norm)
	if !ap_ok {
		return {}, nil, .OOM
	}
	raw_bytes, r_err := os.read_entire_file(abs_path, alloc)
	if r_err != nil {
		return {}, nil, .IO_Error
	}
	defer delete(raw_bytes, alloc)

	hits := _rename_find_loc_targets(out_arena, scratch, abs_path, file_kind, string(raw_bytes), line_num, col_num)
	if len(hits) == 0 {
		return {}, nil, .Not_Found
	}
	if len(hits) > 1 {
		out_alloc := arena.allocator(out_arena)
		cands, cerr := make([]Rename_Candidate, len(hits), out_alloc)
		if cerr != .None {
			return {}, nil, .OOM
		}
		rel_cloned := _rename_arena_clone(out_arena, f_norm)
		for h, i in hits {
			cands[i] = Rename_Candidate{
				rel_path = rel_cloned,
				qualname = _rename_arena_clone(out_arena, h.name),
				kind     = h.kind,
				line     = h.start_line,
			}
		}
		return {}, cands, .Ambiguous_Target
	}

	hit := hits[0]

	// Match against an indexed DB symbol ONLY if its name equals `hit.name` AND its byte range
	// encloses `hit.span` while staying strictly within `hit.outer_decl_span` (NEVER matching an
	// enclosing function/class!).
	stmt, _, rc := sqlite.prepare(
		db,
		`SELECT s.id, COALESCE(s.canonical_symbol_id, 0), s.file_id, f.rel_path, s.name, s.qualname, s.kind, s.start_line
		FROM symbols s JOIN files f ON f.id = s.file_id
		WHERE f.id = ? AND s.kind != 'module' AND s.name = ?
		  AND s.byte_start >= ? AND s.byte_start <= ?
		  AND s.byte_end >= ? AND s.byte_end <= ?
		ORDER BY (s.byte_end - s.byte_start) ASC LIMIT 1;`,
	)
	if rc != .OK {
		return {}, nil, .Index_Error
	}
	defer _ = sqlite.finalize(&stmt)
	_ = sqlite.bind_int64(&stmt, 1, file_id)
	_ = sqlite.bind_text(&stmt, 2, hit.name)
	_ = sqlite.bind_int64(&stmt, 3, i64(hit.outer_decl_span.start))
	_ = sqlite.bind_int64(&stmt, 4, i64(hit.span.start))
	_ = sqlite.bind_int64(&stmt, 5, i64(hit.span.end))
	_ = sqlite.bind_int64(&stmt, 6, i64(hit.outer_decl_span.end))

	rows := _rename_read_sym_rows(&stmt, scratch, salloc)
	if len(rows) > 0 {
		return _rename_load_canonical_sym(db, out_arena, rows[0].id, rows[0].canonical_symbol_id)
	}

	// Not in `mimir_map` (e.g. local `const`/`let`/destructuring/param/local `function` under
	// default `include_locals = false`) -> synthesize a file-local canonical symbol!
	if hit.is_member {
		return {}, nil, .Not_Found
	}
	cloned_name := _rename_arena_clone(out_arena, hit.name)
	canonical = _Rename_Canonical_Sym{
		id            = 0,
		file_id       = file_id,
		rel_path      = _rename_arena_clone(out_arena, f_norm),
		name          = cloned_name,
		qualname      = cloned_name,
		kind          = hit.kind,
		export_name   = "",
		start_line    = hit.start_line,
		start_col     = hit.start_col,
		end_line      = hit.end_line,
		end_col       = hit.end_col,
		byte_start    = hit.span.start,
		byte_end      = hit.span.end,
		is_default    = false,
		is_local_only = true,
	}
	return canonical, nil, .None
}

@(private = "file", require_results)
_rename_join_arena_path :: proc(a: ^arena.Arena, base: string, rel: string) -> (string, bool) {
	if len(base) == 0 {
		return _rename_arena_clone(a, rel), true
	}
	if len(rel) == 0 {
		return _rename_arena_clone(a, base), true
	}
	base_slash := base[len(base) - 1] == '/'
	rel_part := rel[1:] if rel[0] == '/' else rel
	need_sep := !base_slash
	total := len(base) + len(rel_part) + (1 if need_sep else 0)
	buf, err := make([]u8, total, arena.allocator(a))
	if err != .None {
		return "", false
	}
	copy(buf[:len(base)], base)
	off := len(base)
	if need_sep {
		buf[off] = '/'
		off += 1
	}
	copy(buf[off:], rel_part)
	return string(buf), true
}

@(private = "file", require_results)
_rename_norm_rel_path :: proc(raw: string, alloc: mem.Allocator) -> (string, bool) {
	if len(raw) == 0 {
		return "", true
	}
	buf, err := make([]u8, len(raw), alloc)
	if err != .None {
		return "", false
	}
	w := 0
	prev_slash := false
	for i in 0 ..< len(raw) {
		ch := '/' if raw[i] == '\\' else raw[i]
		if ch == '/' {
			if prev_slash {
				continue
			}
			prev_slash = true
		} else {
			prev_slash = false
		}
		buf[w] = ch
		w += 1
	}
	s := string(buf[:w])
	for len(s) >= 2 && s[0] == '.' && s[1] == '/' {
		s = s[2:]
	}
	for len(s) > 0 && s[0] == '/' {
		s = s[1:]
	}
	for len(s) > 1 && s[len(s) - 1] == '/' {
		s = s[:len(s) - 1]
	}
	if s == "." {
		delete(buf, alloc)
		return "", true
	}
	if raw_data(s) == raw_data(buf) && len(s) == len(buf) {
		return s, true
	}
	out, cerr := make([]u8, len(s), alloc)
	if cerr != .None {
		delete(buf, alloc)
		return "", false
	}
	copy(out, s)
	delete(buf, alloc)
	return string(out), true
}

@(private = "file", require_results)
_rename_parse_file_line_col :: proc "contextless" (raw: string) -> (file_part: string, line: i64, col: i64, ok: bool) {
	last_colon := -1
	prev_colon := -1
	for i := len(raw) - 1; i >= 0; i -= 1 {
		if raw[i] == ':' {
			if last_colon < 0 {
				last_colon = i
			} else {
				prev_colon = i
				break
			}
		}
	}
	if last_colon <= 0 || last_colon + 1 >= len(raw) {
		return "", 0, 0, false
	}
	v1, ok1 := _rename_parse_pos_i64(raw[last_colon + 1:])
	if !ok1 {
		return "", 0, 0, false
	}
	if prev_colon > 0 && prev_colon + 1 < last_colon {
		if v0, ok0 := _rename_parse_pos_i64(raw[prev_colon + 1:last_colon]); ok0 {
			return raw[:prev_colon], v0, v1, true
		}
	}
	return raw[:last_colon], v1, 0, true
}

@(private = "file", require_results)
_rename_parse_pos_i64 :: proc "contextless" (s: string) -> (i64, bool) {
	if len(s) == 0 {
		return 0, false
	}
	val := i64(0)
	for i in 0 ..< len(s) {
		ch := s[i]
		if ch < '0' || ch > '9' {
			return 0, false
		}
		val = val * 10 + i64(ch - '0')
		if val > 1_000_000_000 {
			return 0, false
		}
	}
	return val, val > 0
}
