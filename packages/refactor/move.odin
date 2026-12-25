#+vet explicit-allocators
package mimir_refactor

import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "mimir:arena"
import "mimir:ast"
import "mimir:parser"
import "mimir:source"
import sp "mimir:span"
import "mimir_check:resolver"
import "mimir_check:tsconfig"
import css_ast "mimir_css:ast"
import css_parser "mimir_css:parser"
import mimir_map "mimir_map:."
import sqlite "mimir_sqlite:."
import astro "../astro"
import config "../config"
import svelte "../svelte"
import workspace "../workspace"

// =============================================================================
// Public Entrypoint: `refactor_move`
// =============================================================================

// Move a single workspace file from `opts.src` to `opts.dst`, rewriting all outgoing
// relative imports (and self-imports) inside the moved file and all incoming imports,
// re-exports, template expressions, `<script src>`, and CSS `@import`s across the
// workspace using AST-exact byte spans, verifying syntax in memory, and committing
// atomically with full rollback on I/O failure.
@(require_results)
refactor_move :: proc(
	opts: Move_Options,
	alloc: mem.Allocator,
) -> (
	res: Move_Result,
	err: Refactor_Error,
) {
	res.allocator = alloc
	res.dry_run = opts.dry_run

	// 1. Strict path, symlink-escape, symlink-src refusal, non-overwrite, and dialect validation.
	paths, p_err, p_detail := _validate_and_resolve_move_paths(opts, alloc)
	defer _resolved_move_paths_destroy(&paths, alloc)
	if p_err != .None {
		res.error_detail = p_detail
		return res, p_err
	}

	src_rel_owned, sr_err := strings.clone(paths.src_rel, alloc)
	dst_rel_owned, dr_err := strings.clone(paths.dst_rel, alloc)
	if sr_err != .None || dr_err != .None {
		if sr_err == .None {
			delete(src_rel_owned, alloc)
		}
		if dr_err == .None {
			delete(dst_rel_owned, alloc)
		}
		return res, .OOM
	}
	res.src_rel = src_rel_owned
	res.dst_rel = dst_rel_owned

	// 2. Sync workspace map index; fall back cleanly to in-memory workspace walk if cache is read-only/stale!
	map_opts := mimir_map.Map_Options{
		project_root = paths.canon_root,
		cfg          = opts.cfg,
		threads      = opts.threads,
	}
	sync_res, sync_err := mimir_map.sync_workspace(map_opts, alloc)
	use_walk_fallback := (sync_err != .None) || sync_res.readonly_immutable || sync_res.caveats.readonly_immutable

	db_info: _Map_Move_Info
	db_err: Refactor_Error
	db_detail: string
	if !use_walk_fallback {
		db_info, db_err, db_detail = _query_map_for_move(paths.canon_root, paths.src_rel, opts.cfg, alloc)
		if db_err == .Map_Sync_Failed {
			if len(db_detail) > 0 {
				delete(db_detail, alloc)
				db_detail = ""
			}
			_map_move_info_destroy(&db_info, alloc)
			use_walk_fallback = true
			db_err = .None
		}
	}
	if use_walk_fallback {
		db_info, db_err, db_detail = _walk_workspace_for_move(paths.canon_root, paths.src_rel, opts.cfg, alloc)
	}
	defer _map_move_info_destroy(&db_info, alloc)
	if db_err != .None {
		res.error_detail = db_detail
		return res, db_err
	}

	// 3. Initialize tsconfig / module resolver cache for the workspace (monorepo-aware!).
	resolve_arena: arena.Arena
	if a_err := arena.init(&resolve_arena, {mode = .Growing_VM, reserve_size = 2 * mem.Megabyte}); a_err != nil {
		return res, .OOM
	}
	defer arena.destroy(&resolve_arena)
	rcache := _resolve_cache_init(&resolve_arena, paths.canon_root, opts.cfg)

	// 4. Read `<src>` and compute outgoing relative & self-import rewrites inside the moved file.
	src_bytes, src_r_err, _ := _read_file_bounded(paths.src_abs, alloc)
	if src_r_err != .None {
		res.error_detail, _ = strings.concatenate({"failed to read source file '", paths.src_rel, "'"}, alloc)
		return res, src_r_err
	}
	res.moved_old_text = string(src_bytes)

	plans_dyn, pl_err := make([dynamic]File_Edit_Plan, 0, len(db_info.importers) + 1, alloc)
	if pl_err != .None {
		return res, .OOM
	}
	plans_transferred := false
	defer if !plans_transferred {
		for &pl in plans_dyn {
			file_edit_plan_destroy(&pl, alloc)
		}
		delete(plans_dyn)
	}

	fmt_sess := _refactor_fmt_session_init(opts.cfg, alloc)
	defer _refactor_fmt_session_destroy(&fmt_sess)

	out_edits, out_err := _plan_outgoing_edits(
		&rcache,
		paths.canon_root,
		paths.src_abs,
		paths.src_rel,
		paths.dst_abs,
		paths.dst_rel,
		res.moved_old_text,
		paths.src_kind,
		alloc,
	)
	if out_err != .None {
		return res, out_err
	}

	moved_new_text, apply_out_err := apply_text_edits(res.moved_old_text, out_edits, alloc)
	if apply_out_err != .None {
		_destroy_text_edits(out_edits, alloc)
		res.error_detail, _ = strings.clone("failed to apply outgoing import edits to moved file", alloc)
		return res, apply_out_err
	}
	if len(out_edits) > 0 {
		if formatted, did_fmt := _refactor_format_buffer_if_enabled(&fmt_sess, paths.dst_rel, moved_new_text, paths.dst_kind, alloc); did_fmt {
			delete(moved_new_text, alloc)
			moved_new_text = formatted
		}
	}
	res.moved_new_text = moved_new_text

	if len(out_edits) > 0 {
		dst_rel_c, c1 := strings.clone(paths.dst_rel, alloc)
		dst_abs_c, c2 := strings.clone(paths.dst_abs, alloc)
		old_c, c3 := strings.clone(res.moved_old_text, alloc)
		new_c, c4 := strings.clone(res.moved_new_text, alloc)
		if c1 != .None || c2 != .None || c3 != .None || c4 != .None {
			if c1 == .None {
				delete(dst_rel_c, alloc)
			}
			if c2 == .None {
				delete(dst_abs_c, alloc)
			}
			if c3 == .None {
				delete(old_c, alloc)
			}
			if c4 == .None {
				delete(new_c, alloc)
			}
			_destroy_text_edits(out_edits, alloc)
			return res, .OOM
		}
		if _, app_err := append(&plans_dyn, File_Edit_Plan{
			rel_path  = dst_rel_c,
			abs_path  = dst_abs_c,
			old_text  = old_c,
			new_text  = new_c,
			edits     = out_edits,
			file_kind = paths.dst_kind,
			is_moved  = true,
		}); app_err != .None {
			delete(dst_rel_c, alloc)
			delete(dst_abs_c, alloc)
			delete(old_c, alloc)
			delete(new_c, alloc)
			_destroy_text_edits(out_edits, alloc)
			return res, .OOM
		}
		res.total_edits += len(out_edits)
	} else {
		_destroy_text_edits(out_edits, alloc)
	}

	// 5. Plan incoming import rewrites across every candidate importing file.
	for imp_rel in db_info.importers {
		if imp_rel == paths.src_rel {
			continue
		}
		imp_abs, j_err := os.join_path({paths.canon_root, imp_rel}, alloc)
		if j_err != .None {
			return res, .OOM
		}
		imp_bytes, ir_err, not_found := _read_file_bounded(imp_abs, alloc)
		if ir_err != .None {
			delete(imp_abs, alloc)
			if not_found {
				continue
			}
			res.error_detail, _ = strings.concatenate({"failed to read importing file '", imp_rel, "'"}, alloc)
			return res, ir_err
		}
		imp_old := string(imp_bytes)
		imp_kind := workspace.classify_path(imp_rel)

		imp_edits, ie_err := _plan_incoming_edits(
			&rcache,
			paths.canon_root,
			imp_abs,
			imp_rel,
			paths.src_abs,
			paths.src_rel,
			paths.dst_abs,
			paths.dst_rel,
			imp_old,
			imp_kind,
			alloc,
		)
		if ie_err != .None {
			delete(imp_abs, alloc)
			delete(imp_bytes, alloc)
			return res, ie_err
		}
		if len(imp_edits) == 0 {
			_destroy_text_edits(imp_edits, alloc)
			delete(imp_abs, alloc)
			delete(imp_bytes, alloc)
			continue
		}

		imp_new, app_err := apply_text_edits(imp_old, imp_edits, alloc)
		if app_err != .None {
			_destroy_text_edits(imp_edits, alloc)
			delete(imp_abs, alloc)
			delete(imp_bytes, alloc)
			res.error_detail, _ = strings.concatenate({"failed to apply edits to '", imp_rel, "'"}, alloc)
			return res, app_err
		}
		if formatted, did_fmt := _refactor_format_buffer_if_enabled(&fmt_sess, imp_rel, imp_new, imp_kind, alloc); did_fmt {
			delete(imp_new, alloc)
			imp_new = formatted
		}

		imp_rel_c, c_err := strings.clone(imp_rel, alloc)
		if c_err != .None {
			_destroy_text_edits(imp_edits, alloc)
			delete(imp_abs, alloc)
			delete(imp_bytes, alloc)
			delete(imp_new, alloc)
			return res, .OOM
		}

		if _, p_app_err := append(&plans_dyn, File_Edit_Plan{
			rel_path  = imp_rel_c,
			abs_path  = imp_abs,
			old_text  = imp_old,
			new_text  = imp_new,
			edits     = imp_edits,
			file_kind = imp_kind,
			is_moved  = false,
		}); p_app_err != .None {
			_destroy_text_edits(imp_edits, alloc)
			delete(imp_rel_c, alloc)
			delete(imp_abs, alloc)
			delete(imp_bytes, alloc)
			delete(imp_new, alloc)
			return res, .OOM
		}
		res.total_edits += len(imp_edits)
	}

	// Deterministic output order: sort edited files by project-relative path.
	if len(plans_dyn) == 0 {
		delete(plans_dyn)
		res.files_edited = nil
	} else {
		if len(plans_dyn) > 1 {
			slice.sort_by(plans_dyn[:], proc(a, b: File_Edit_Plan) -> bool {
				return a.rel_path < b.rel_path
			})
		}
		res.files_edited = plans_dyn[:]
	}
	plans_transferred = true

	// 6. Collect explicit honesty caveats / warnings (dynamic imports, import.meta.glob, mimir.toml).
	warnings, w_err := _collect_move_warnings(
		paths.canon_root,
		paths.src_rel,
		paths.dst_rel,
		opts.cfg,
		&db_info,
		alloc,
	)
	if w_err != .None {
		return res, w_err
	}
	res.warnings = warnings

	// 7. Mandatory in-memory pre-write syntax verification (unless `--no-verify`).
	if !opts.no_verify {
		// Verify moved destination buffer first.
		v_ok, v_detail := verify_buffer_syntax(paths.dst_rel, res.moved_old_text, res.moved_new_text, paths.dst_kind, alloc)
		if !v_ok {
			res.error_detail = v_detail
			return res, .Verify_Failed
		}
		// Verify every modified importer buffer.
		for &plan in res.files_edited {
			if plan.is_moved {
				continue
			}
			iv_ok, iv_detail := verify_buffer_syntax(plan.rel_path, plan.old_text, plan.new_text, plan.file_kind, alloc)
			if !iv_ok {
				res.error_detail = iv_detail
				return res, .Verify_Failed
			}
		}
		res.verified = true
	}

	// 8. Dry-run returns immediately with 0 bytes written to disk.
	if opts.dry_run {
		return res, .None
	}

	// 9. Atomic multi-file commit with backup rollback & root confinement on any I/O failure.
	c_err, rb_done, c_detail := commit_move_atomic(
		paths.src_abs,
		paths.dst_abs,
		res.moved_new_text,
		res.files_edited,
		alloc,
		paths.canon_root,
	)
	if c_err != .None {
		res.rollback_done = rb_done
		res.error_detail = c_detail
		return res, c_err
	}

	return res, .None
}

// =============================================================================
// 1. Strict Path, Symlink-Escape, Symlink-Src Refusal & Dialect Validation
// =============================================================================

@(private = "file")
_Resolved_Move_Paths :: struct {
	canon_root: string,
	src_abs:    string,
	src_rel:    string,
	dst_abs:    string,
	dst_rel:    string,
	src_kind:   workspace.File_Kind,
	dst_kind:   workspace.File_Kind,
}

@(private = "file")
_resolved_move_paths_destroy :: proc(p: ^_Resolved_Move_Paths, alloc: mem.Allocator) {
	if p == nil {
		return
	}
	if len(p.canon_root) > 0 {
		delete(p.canon_root, alloc)
	}
	if len(p.src_abs) > 0 {
		delete(p.src_abs, alloc)
	}
	if len(p.src_rel) > 0 {
		delete(p.src_rel, alloc)
	}
	if len(p.dst_abs) > 0 {
		delete(p.dst_abs, alloc)
	}
	if len(p.dst_rel) > 0 {
		delete(p.dst_rel, alloc)
	}
	p^ = {}
}

@(private = "file", require_results)
_str_has_nul :: proc "contextless" (s: string) -> bool {
	for i in 0 ..< len(s) {
		if s[i] == 0 {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_starts_with_dot_rel :: proc "contextless" (p: string) -> bool {
	if p == "." || p == ".." {
		return true
	}
	if len(p) >= 2 && p[0] == '.' && (p[1] == '/' || p[1] == '\\') {
		return true
	}
	if len(p) >= 3 && p[0] == '.' && p[1] == '.' && (p[2] == '/' || p[2] == '\\') {
		return true
	}
	return false
}

@(private = "file", require_results)
_validate_and_resolve_move_paths :: proc(
	opts: Move_Options,
	alloc: mem.Allocator,
) -> (
	out: _Resolved_Move_Paths,
	err: Refactor_Error,
	detail: string,
) {
	if len(opts.project_root) == 0 || len(opts.src) == 0 || len(opts.dst) == 0 {
		detail, _ = strings.clone("source, destination, and project_root must be non-empty", alloc)
		return {}, .Invalid_Options, detail
	}
	if _str_has_nul(opts.project_root) || _str_has_nul(opts.cwd) || _str_has_nul(opts.src) || _str_has_nul(opts.dst) {
		detail, _ = strings.clone("path must not contain NUL bytes", alloc)
		return {}, .Invalid_Options, detail
	}

	abs_root_raw, r_err := os.get_absolute_path(opts.project_root, alloc)
	if r_err != nil {
		detail, _ = strings.clone("failed to resolve project_root", alloc)
		return {}, .Invalid_Options, detail
	}
	defer delete(abs_root_raw, alloc)

	canon_root, cr_ok := _canonicalize_abs_path(abs_root_raw, alloc)
	if !cr_ok {
		detail, _ = strings.clone("failed to canonicalize project_root", alloc)
		return {}, .Invalid_Options, detail
	}
	out.canon_root = canon_root

	raw_cwd := opts.cwd if len(opts.cwd) > 0 else opts.project_root
	abs_cwd_raw, c_err := os.get_absolute_path(raw_cwd, alloc)
	if c_err != nil {
		_resolved_move_paths_destroy(&out, alloc)
		detail, _ = strings.clone("failed to resolve cwd", alloc)
		return {}, .Invalid_Options, detail
	}
	defer delete(abs_cwd_raw, alloc)

	canon_cwd, cc_ok := _canonicalize_abs_path(abs_cwd_raw, alloc)
	if !cc_ok {
		_resolved_move_paths_destroy(&out, alloc)
		detail, _ = strings.clone("failed to canonicalize cwd", alloc)
		return {}, .Invalid_Options, detail
	}
	defer delete(canon_cwd, alloc)

	// Resolve `<src>`: try `cwd` first, then `project_root` fallback if nested `cwd` and non-dot path.
	used_root_fallback := false
	src_cand: string
	if os.is_absolute_path(opts.src) {
		c_s, cs_err := strings.clone(opts.src, alloc)
		if cs_err != .None {
			_resolved_move_paths_destroy(&out, alloc)
			return {}, .OOM, ""
		}
		src_cand = c_s
	} else {
		cwd_joined, cj_err := os.join_path({canon_cwd, opts.src}, alloc)
		if cj_err != .None {
			_resolved_move_paths_destroy(&out, alloc)
			return {}, .OOM, ""
		}
		if _path_exists_or_symlink(cwd_joined, alloc) {
			src_cand = cwd_joined
		} else if canon_cwd != canon_root && !_starts_with_dot_rel(opts.src) {
			root_joined, rj_err := os.join_path({canon_root, opts.src}, alloc)
			if rj_err == .None && _path_exists_or_symlink(root_joined, alloc) {
				delete(cwd_joined, alloc)
				src_cand = root_joined
				used_root_fallback = true
			} else {
				if rj_err == .None {
					delete(root_joined, alloc)
				}
				src_cand = cwd_joined
			}
		} else {
			src_cand = cwd_joined
		}
	}
	defer delete(src_cand, alloc)

	// B2: Canonicalize parent separately from leaf so a symlink `<src>` is NEVER silently
	// followed into its target (which would delete the real target file on move!).
	trimmed_src := _trim_trailing_slash(src_cand)
	src_leaf := _path_basename(trimmed_src)
	if len(src_leaf) == 0 || src_leaf == "." || src_leaf == ".." {
		canon_src, cs_ok := _canonicalize_abs_path(trimmed_src, alloc)
		if !cs_ok {
			_resolved_move_paths_destroy(&out, alloc)
			detail, _ = strings.concatenate({"failed to canonicalize source path '", opts.src, "'"}, alloc)
			return {}, .Path_Escape, detail
		}
		defer delete(canon_src, alloc)
		rel_chk, inside_chk, r_ok := _rel_from_canon_root(canon_src, canon_root, alloc)
		if len(rel_chk) > 0 {
			delete(rel_chk, alloc)
		}
		_resolved_move_paths_destroy(&out, alloc)
		if !r_ok {
			return {}, .OOM, ""
		}
		if !inside_chk || len(rel_chk) == 0 {
			detail, _ = strings.concatenate({"source path '", opts.src, "' escapes project root"}, alloc)
			return {}, .Path_Escape, detail
		}
		detail, _ = strings.concatenate({"source path '", opts.src, "' is a directory; only regular files can be moved"}, alloc)
		return {}, .Source_Not_Regular, detail
	}

	src_parent_raw := os.dir(trimmed_src)
	canon_src_parent, sp_ok := _canonicalize_abs_path(src_parent_raw, alloc)
	if !sp_ok {
		_resolved_move_paths_destroy(&out, alloc)
		detail, _ = strings.concatenate({"failed to canonicalize source directory '", opts.src, "'"}, alloc)
		return {}, .Path_Escape, detail
	}
	defer delete(canon_src_parent, alloc)

	// Verify parent directory is inside (or equal to) `canon_root`.
	parent_rel, parent_inside, pr_ok := _rel_from_canon_root(canon_src_parent, canon_root, alloc)
	if len(parent_rel) > 0 {
		delete(parent_rel, alloc)
	}
	if !pr_ok {
		_resolved_move_paths_destroy(&out, alloc)
		return {}, .OOM, ""
	}
	if !parent_inside {
		_resolved_move_paths_destroy(&out, alloc)
		detail, _ = strings.concatenate({"source path '", opts.src, "' escapes project root"}, alloc)
		return {}, .Path_Escape, detail
	}

	src_no_follow_abs, snf_err := os.join_path({canon_src_parent, src_leaf}, alloc)
	if snf_err != .None {
		_resolved_move_paths_destroy(&out, alloc)
		return {}, .OOM, ""
	}

	// Inspect `<canon_parent>/<leaf>` WITHOUT following a leaf symlink!
	src_fi, src_st_err := os.stat_do_not_follow_links(src_no_follow_abs, alloc)
	if src_st_err != nil {
		delete(src_no_follow_abs, alloc)
		_resolved_move_paths_destroy(&out, alloc)
		if src_st_err == .Not_Exist {
			detail, _ = strings.concatenate({"source file not found: '", opts.src, "'"}, alloc)
			return {}, .Source_Not_Found, detail
		}
		detail, _ = strings.concatenate({"failed to stat source file '", opts.src, "': ", os.error_string(src_st_err)}, alloc)
		return {}, .IO_Error, detail
	}
	src_ftype := src_fi.type
	os.file_info_delete(src_fi, alloc)

	if src_ftype == .Symlink {
		// Check whether symlink target escapes `canon_root` for accurate error classification.
		escaped := true
		if canon_target, ct_ok := _canonicalize_abs_path(src_no_follow_abs, alloc); ct_ok {
			if t_rel, t_inside, tr_ok := _rel_from_canon_root(canon_target, canon_root, alloc); tr_ok {
				if t_inside && len(t_rel) > 0 {
					escaped = false
				}
				if len(t_rel) > 0 {
					delete(t_rel, alloc)
				}
			}
			delete(canon_target, alloc)
		}
		delete(src_no_follow_abs, alloc)
		_resolved_move_paths_destroy(&out, alloc)
		if escaped {
			detail, _ = strings.concatenate({"source symlink '", opts.src, "' escapes project root"}, alloc)
			return {}, .Path_Escape, detail
		}
		detail, _ = strings.concatenate({"source path '", opts.src, "' is a symlink; only regular files can be moved"}, alloc)
		return {}, .Source_Not_Regular, detail
	}

	if src_ftype != .Regular {
		delete(src_no_follow_abs, alloc)
		_resolved_move_paths_destroy(&out, alloc)
		if src_ftype == .Directory {
			detail, _ = strings.concatenate({"source path '", opts.src, "' is a directory; only regular files can be moved"}, alloc)
		} else {
			detail, _ = strings.concatenate({"source path '", opts.src, "' is not a regular file"}, alloc)
		}
		return {}, .Source_Not_Regular, detail
	}

	out.src_abs = src_no_follow_abs

	src_rel, src_inside, sr_ok := _rel_from_canon_root(out.src_abs, canon_root, alloc)
	if !sr_ok {
		_resolved_move_paths_destroy(&out, alloc)
		return {}, .OOM, ""
	}
	if !src_inside || len(src_rel) == 0 {
		if len(src_rel) > 0 {
			delete(src_rel, alloc)
		}
		_resolved_move_paths_destroy(&out, alloc)
		detail, _ = strings.concatenate({"source path '", opts.src, "' escapes project root"}, alloc)
		return {}, .Path_Escape, detail
	}
	out.src_rel = src_rel

	// Resolve `<dst>` (use `canon_root` if `src` used root fallback and `dst` is not dot-relative).
	dst_cand: string
	if os.is_absolute_path(opts.dst) {
		c_d, cd_err := strings.clone(opts.dst, alloc)
		if cd_err != .None {
			_resolved_move_paths_destroy(&out, alloc)
			return {}, .OOM, ""
		}
		dst_cand = c_d
	} else {
		dst_base := canon_root if (used_root_fallback && !_starts_with_dot_rel(opts.dst)) else canon_cwd
		joined, dj_err := os.join_path({dst_base, opts.dst}, alloc)
		if dj_err != .None {
			_resolved_move_paths_destroy(&out, alloc)
			return {}, .OOM, ""
		}
		dst_cand = joined
	}
	defer delete(dst_cand, alloc)

	canon_dst, cd_ok := _canonicalize_abs_path(dst_cand, alloc)
	if !cd_ok {
		_resolved_move_paths_destroy(&out, alloc)
		detail, _ = strings.concatenate({"failed to canonicalize destination path '", opts.dst, "'"}, alloc)
		return {}, .Path_Escape, detail
	}
	out.dst_abs = canon_dst

	dst_rel, dst_inside, dr_ok := _rel_from_canon_root(canon_dst, canon_root, alloc)
	if !dr_ok {
		_resolved_move_paths_destroy(&out, alloc)
		return {}, .OOM, ""
	}
	if !dst_inside || len(dst_rel) == 0 {
		if len(dst_rel) > 0 {
			delete(dst_rel, alloc)
		}
		_resolved_move_paths_destroy(&out, alloc)
		detail, _ = strings.concatenate({"destination path '", opts.dst, "' escapes project root"}, alloc)
		return {}, .Path_Escape, detail
	}
	out.dst_rel = dst_rel

	// Reject `<src> == <dst>`.
	if out.src_rel == out.dst_rel || out.src_abs == out.dst_abs {
		_resolved_move_paths_destroy(&out, alloc)
		detail, _ = strings.concatenate({"source and destination resolve to the same file: '", opts.src, "'"}, alloc)
		return {}, .Same_Path, detail
	}

	// Refuse to overwrite an existing destination (including symlinks or directories).
	if _path_exists_or_symlink(out.dst_abs, alloc) {
		_resolved_move_paths_destroy(&out, alloc)
		detail, _ = strings.concatenate({"destination already exists (refusing to overwrite): '", opts.dst, "'"}, alloc)
		return {}, .Dest_Exists, detail
	}

	// Reject incompatible cross-extension dialect switches.
	out.src_kind = workspace.classify_path(out.src_rel)
	out.dst_kind = workspace.classify_path(out.dst_rel)
	if !_dialects_compatible(out.src_rel, out.src_kind, out.dst_rel, out.dst_kind) {
		s_ext := _path_ext(out.src_rel)
		d_ext := _path_ext(out.dst_rel)
		_resolved_move_paths_destroy(&out, alloc)
		detail, _ = strings.concatenate(
			{"incompatible dialect switch from '", s_ext, "' to '", d_ext, "'; cross-dialect moves are rejected to prevent corruption"},
			alloc,
		)
		return {}, .Dialect_Mismatch, detail
	}

	return out, .None, ""
}

@(private = "file", require_results)
_dialects_compatible :: proc "contextless" (
	src_rel: string,
	src_kind: workspace.File_Kind,
	dst_rel: string,
	dst_kind: workspace.File_Kind,
) -> bool {
	if src_kind == dst_kind {
		if src_kind == .Unknown {
			return _ascii_ieq(_path_ext(src_rel), _path_ext(dst_rel))
		}
		return true
	}
	JS_GROUP :: bit_set[workspace.File_Kind; u32]{.JS, .MJS, .CJS}
	TS_GROUP :: bit_set[workspace.File_Kind; u32]{.TS, .MTS, .CTS}
	if src_kind in JS_GROUP && dst_kind in JS_GROUP {
		return true
	}
	if src_kind in TS_GROUP && dst_kind in TS_GROUP {
		return true
	}
	return false
}

@(private = "file", require_results)
_path_ext :: proc "contextless" (path: string) -> string {
	base := _path_basename(path)
	for i := len(base) - 1; i > 0; i -= 1 {
		if base[i] == '.' {
			return base[i:]
		}
	}
	return ""
}

@(private = "file", require_results)
_path_basename :: proc "contextless" (path: string) -> string {
	for i := len(path) - 1; i >= 0; i -= 1 {
		if path[i] == '/' || path[i] == '\\' {
			return path[i + 1:]
		}
	}
	return path
}

@(private = "file", require_results)
_rel_dirname :: proc "contextless" (rel: string) -> string {
	for i := len(rel) - 1; i >= 0; i -= 1 {
		if rel[i] == '/' {
			return rel[:i]
		}
	}
	return ""
}

@(private = "file", require_results)
_ascii_ieq :: proc "contextless" (a, b: string) -> bool {
	if len(a) != len(b) {
		return false
	}
	for i in 0 ..< len(a) {
		ca := a[i]
		cb := b[i]
		if ca >= 'A' && ca <= 'Z' {
			ca += 'a' - 'A'
		}
		if cb >= 'A' && cb <= 'Z' {
			cb += 'a' - 'A'
		}
		if ca != cb {
			return false
		}
	}
	return true
}

@(private = "file", require_results)
_path_exists_or_symlink :: proc(p: string, alloc: mem.Allocator) -> bool {
	if fi, err := os.stat_do_not_follow_links(p, alloc); err == nil {
		os.file_info_delete(fi, alloc)
		return true
	}
	return os.exists(p)
}

// =============================================================================
// 2. Synced `mimir_map` Query & Read-Only In-Memory Workspace Walk Fallback
// =============================================================================

@(private = "file")
_Dynamic_Edge_Record :: struct {
	rel_path: string,
	line:     u32,
	kind:     string,
}

@(private = "file")
_Map_Move_Info :: struct {
	importers:    []string,
	glob_files:   []string,
	dynamic_refs: []_Dynamic_Edge_Record,
}

@(private = "file")
_map_move_info_destroy :: proc(info: ^_Map_Move_Info, alloc: mem.Allocator) {
	if info == nil {
		return
	}
	for s in info.importers {
		delete(s, alloc)
	}
	if raw_data(info.importers) != nil {
		delete(info.importers, alloc)
	}
	for s in info.glob_files {
		delete(s, alloc)
	}
	if raw_data(info.glob_files) != nil {
		delete(info.glob_files, alloc)
	}
	for r in info.dynamic_refs {
		delete(r.rel_path, alloc)
		delete(r.kind, alloc)
	}
	if raw_data(info.dynamic_refs) != nil {
		delete(info.dynamic_refs, alloc)
	}
	info^ = {}
}

@(private = "file", require_results)
_query_map_for_move :: proc(
	canon_root: string,
	src_rel: string,
	cfg: ^config.Config,
	alloc: mem.Allocator,
) -> (
	info: _Map_Move_Info,
	err: Refactor_Error,
	detail: string,
) {
	cache_rel := config.DEFAULT_WORKSPACE_CACHE_DIR
	if cfg != nil && len(cfg.workspace.cache_dir) > 0 {
		cache_rel = cfg.workspace.cache_dir
	}
	db_path, j_err := os.join_path({canon_root, cache_rel, mimir_map.MAP_SUBDIR, mimir_map.MAP_DB_FILENAME}, alloc)
	if j_err != .None {
		return {}, .OOM, ""
	}
	defer delete(db_path, alloc)

	db, rc := sqlite.open(db_path, {.Read_Only}, alloc)
	if rc != .OK {
		detail, _ = strings.clone("failed to open synced workspace map database", alloc)
		return {}, .Map_Sync_Failed, detail
	}
	defer _ = sqlite.close(&db)

	// 1. Resolve `src_file_id`.
	src_file_id := i64(-1)
	{
		stmt, _, prc := sqlite.prepare(&db, "SELECT id FROM files WHERE rel_path = ?1;")
		if prc != .OK {
			detail, _ = strings.clone("failed to query files table in map database", alloc)
			return {}, .Map_Sync_Failed, detail
		}
		defer _ = sqlite.finalize(&stmt)
		_ = sqlite.bind_text(&stmt, 1, src_rel)
		if sqlite.step(&stmt) == .ROW {
			src_file_id = sqlite.column_int64(&stmt, 0)
		}
	}

	importers_dyn, i_err := make([dynamic]string, 0, 16, alloc)
	glob_dyn, g_err := make([dynamic]string, 0, 4, alloc)
	dyn_dyn, d_err := make([dynamic]_Dynamic_Edge_Record, 0, 4, alloc)
	seen_imp, s_err := make(map[string]struct{}, 32, alloc)
	if i_err != .None || g_err != .None || d_err != .None || s_err != .None {
		delete(importers_dyn)
		delete(glob_dyn)
		delete(dyn_dyn)
		delete(seen_imp)
		return {}, .OOM, ""
	}
	defer delete(seen_imp)

	ok_ret := false
	defer if !ok_ret {
		for s in importers_dyn {
			delete(s, alloc)
		}
		delete(importers_dyn)
		for s in glob_dyn {
			delete(s, alloc)
		}
		delete(glob_dyn)
		for r in dyn_dyn {
			delete(r.rel_path, alloc)
			delete(r.kind, alloc)
		}
		delete(dyn_dyn)
	}

	// 2. Query all files with resolved incoming edges pointing to `src_file_id`.
	if src_file_id >= 0 {
		stmt, _, prc := sqlite.prepare(
			&db,
			"SELECT DISTINCT f.rel_path FROM edges e JOIN files f ON f.id = e.src_file_id WHERE e.dst_file_id = ?1 AND e.kind != 'glob_import' ORDER BY f.rel_path;",
		)
		if prc != .OK {
			detail, _ = strings.clone("failed to query incoming edges in map database", alloc)
			return {}, .Map_Sync_Failed, detail
		}
		defer _ = sqlite.finalize(&stmt)
		_ = sqlite.bind_int64(&stmt, 1, src_file_id)
		for {
			s_rc := sqlite.step(&stmt)
			if s_rc == .DONE {
				break
			}
			if s_rc != .ROW {
				detail, _ = strings.clone("SQLite step error querying incoming edges", alloc)
				return {}, .Map_Sync_Failed, detail
			}
			rp := sqlite.column_text(&stmt, 0)
			if len(rp) > 0 && rp != src_rel && (rp not_in seen_imp) {
				cloned, c_err := strings.clone(rp, alloc)
				if c_err != .None {
					return {}, .OOM, ""
				}
				seen_imp[cloned] = {}
				if _, a_err := append(&importers_dyn, cloned); a_err != .None {
					delete(cloned, alloc)
					return {}, .OOM, ""
				}
			}
		}
	}

	// 3. Also include files with unresolved edges (e.g. bare CSS `@import "tokens.css";`,
	//    Astro `<script src>`, or `$lib`/alias edges that `mimir_map` could not resolve).
	{
		extra_sql := "SELECT DISTINCT f.rel_path FROM edges e JOIN files f ON f.id = e.src_file_id WHERE e.dst_file_id IS NULL AND (e.target_kind = 'unresolved' OR e.kind IN ('css_import', 'script_src')) ORDER BY f.rel_path;"
		stmt, _, prc := sqlite.prepare(&db, extra_sql)
		if prc == .OK {
			defer _ = sqlite.finalize(&stmt)
			for sqlite.step(&stmt) == .ROW {
				rp := sqlite.column_text(&stmt, 0)
				if len(rp) > 0 && rp != src_rel && (rp not_in seen_imp) {
					cloned, c_err := strings.clone(rp, alloc)
					if c_err != .None {
						return {}, .OOM, ""
					}
					seen_imp[cloned] = {}
					if _, a_err := append(&importers_dyn, cloned); a_err != .None {
						delete(cloned, alloc)
						return {}, .OOM, ""
					}
				}
			}
		}
	}

	// 3b. Monorepo subpackage `tsconfig.json` without sibling `package.json`: scoped path aliases
	//     like `@web/*` may be classified as `external_pkg` in `mimir_map`; include same-subpackage
	//     files with `external_pkg` edges whenever `src_rel` sits under a nested tsconfig!
	{
		has_nested_tc := false
		tc_dir_prefix := ""
		mstmt, _, mrc := sqlite.prepare(&db, "SELECT rel_path FROM manifests WHERE kind = 'tsconfig' AND rel_path LIKE '%/%' ORDER BY length(rel_path) DESC;")
		if mrc == .OK {
			defer _ = sqlite.finalize(&mstmt)
			for sqlite.step(&mstmt) == .ROW {
				mrp := sqlite.column_text(&mstmt, 0)
				mdir := _rel_dirname(mrp)
				if len(mdir) > 0 && strings.has_prefix(src_rel, mdir) && len(src_rel) > len(mdir) && src_rel[len(mdir)] == '/' {
					if c, cerr := strings.concatenate({mdir, "/"}, alloc); cerr == .None {
						tc_dir_prefix = c
						has_nested_tc = true
					}
					break
				}
			}
		}
		defer if len(tc_dir_prefix) > 0 {
			delete(tc_dir_prefix, alloc)
		}

		if has_nested_tc {
			estmt, _, erc := sqlite.prepare(
				&db,
				"SELECT DISTINCT f.rel_path FROM edges e JOIN files f ON f.id = e.src_file_id WHERE e.dst_file_id IS NULL AND e.target_kind = 'external_pkg' ORDER BY f.rel_path;",
			)
			if erc == .OK {
				defer _ = sqlite.finalize(&estmt)
				for sqlite.step(&estmt) == .ROW {
					rp := sqlite.column_text(&estmt, 0)
					if len(rp) > 0 && rp != src_rel && strings.has_prefix(rp, tc_dir_prefix) && (rp not_in seen_imp) {
						cloned, c_err := strings.clone(rp, alloc)
						if c_err != .None {
							return {}, .OOM, ""
						}
						seen_imp[cloned] = {}
						if _, a_err := append(&importers_dyn, cloned); a_err != .None {
							delete(cloned, alloc)
							return {}, .OOM, ""
						}
					}
				}
			}
		}
	}

	// 4. Also include Svelte/Astro files that might contain template `{#await import(...)}` expressions
	//    (since `mimir_map` currently indexes `<script>` edges but not template dynamic imports).
	{
		stmt, _, prc := sqlite.prepare(
			&db,
			"SELECT rel_path FROM files WHERE language IN ('svelte', 'astro') ORDER BY rel_path;",
		)
		if prc == .OK {
			defer _ = sqlite.finalize(&stmt)
			for sqlite.step(&stmt) == .ROW {
				rp := sqlite.column_text(&stmt, 0)
				if len(rp) > 0 && rp != src_rel && (rp not_in seen_imp) {
					cloned, c_err := strings.clone(rp, alloc)
					if c_err != .None {
						return {}, .OOM, ""
					}
					seen_imp[cloned] = {}
					if _, a_err := append(&importers_dyn, cloned); a_err != .None {
						delete(cloned, alloc)
						return {}, .OOM, ""
					}
				}
			}
		}
	}

	// 5. Query files containing `import.meta.glob(...)` edges.
	{
		stmt, _, prc := sqlite.prepare(
			&db,
			"SELECT DISTINCT f.rel_path FROM edges e JOIN files f ON f.id = e.src_file_id WHERE e.kind = 'glob_import' ORDER BY f.rel_path;",
		)
		if prc == .OK {
			defer _ = sqlite.finalize(&stmt)
			for sqlite.step(&stmt) == .ROW {
				rp := sqlite.column_text(&stmt, 0)
				if len(rp) > 0 {
					cloned, c_err := strings.clone(rp, alloc)
					if c_err != .None {
						return {}, .OOM, ""
					}
					if _, a_err := append(&glob_dyn, cloned); a_err != .None {
						delete(cloned, alloc)
						return {}, .OOM, ""
					}
				}
			}
		}
	}

	// 6. Query dynamic `import(expr)` / `require(expr)` edges.
	{
		stmt, _, prc := sqlite.prepare(
			&db,
			"SELECT DISTINCT f.rel_path, e.line, e.kind FROM edges e JOIN files f ON f.id = e.src_file_id WHERE e.target_kind = 'dynamic' ORDER BY f.rel_path, e.line;",
		)
		if prc == .OK {
			defer _ = sqlite.finalize(&stmt)
			for sqlite.step(&stmt) == .ROW {
				rp := sqlite.column_text(&stmt, 0)
				ln := u32(max(sqlite.column_int64(&stmt, 1), 0))
				kd := sqlite.column_text(&stmt, 2)
				if len(rp) > 0 {
					rp_c, c1 := strings.clone(rp, alloc)
					kd_c, c2 := strings.clone(kd, alloc)
					if c1 != .None || c2 != .None {
						if c1 == .None {
							delete(rp_c, alloc)
						}
						if c2 == .None {
							delete(kd_c, alloc)
						}
						return {}, .OOM, ""
					}
					if _, a_err := append(&dyn_dyn, _Dynamic_Edge_Record{
						rel_path = rp_c,
						line     = ln,
						kind     = kd_c,
					}); a_err != .None {
						delete(rp_c, alloc)
						delete(kd_c, alloc)
						return {}, .OOM, ""
					}
				}
			}
		}
	}

	if len(importers_dyn) > 1 {
		slice.sort(importers_dyn[:])
	}

	ok_ret = true
	if len(importers_dyn) == 0 {
		delete(importers_dyn)
		info.importers = nil
	} else {
		info.importers = importers_dyn[:]
	}
	if len(glob_dyn) == 0 {
		delete(glob_dyn)
		info.glob_files = nil
	} else {
		info.glob_files = glob_dyn[:]
	}
	if len(dyn_dyn) == 0 {
		delete(dyn_dyn)
		info.dynamic_refs = nil
	} else {
		info.dynamic_refs = dyn_dyn[:]
	}
	return info, .None, ""
}

// B3: Pure in-memory workspace walk fallback when `.mimir/cache` is read-only (`0555`)
// or map sync could not update the SQLite index. Never trusts a stale cache!
@(private = "file", require_results)
_walk_workspace_for_move :: proc(
	canon_root: string,
	src_rel: string,
	cfg: ^config.Config,
	alloc: mem.Allocator,
) -> (
	info: _Map_Move_Info,
	err: Refactor_Error,
	detail: string,
) {
	cache_rel := config.DEFAULT_WORKSPACE_CACHE_DIR
	if cfg != nil && len(cfg.workspace.cache_dir) > 0 {
		cache_rel = cfg.workspace.cache_dir
	}
	skip_dirs := [1]string{cache_rel}

	wopts := workspace.Walk_Options{
		root_dir          = canon_root,
		project_root      = canon_root,
		skip_rel_dirs     = skip_dirs[:],
		respect_gitignore = true,
	}
	if cfg != nil && cfg.has_workspace {
		wopts.include = cfg.workspace.include
		wopts.ignore = cfg.workspace.ignore
		wopts.respect_gitignore = cfg.workspace.respect_gitignore
	}

	wres, werr := workspace.walk_workspace(wopts, alloc)
	if werr != .None {
		detail, _ = strings.clone("failed to walk workspace files for refactor move", alloc)
		return {}, .IO_Error, detail
	}
	defer workspace.walk_result_destroy(&wres)

	importers_dyn, i_err := make([dynamic]string, 0, len(wres.entries), alloc)
	glob_dyn, g_err := make([dynamic]string, 0, 4, alloc)
	dyn_dyn, d_err := make([dynamic]_Dynamic_Edge_Record, 0, 4, alloc)
	if i_err != .None || g_err != .None || d_err != .None {
		delete(importers_dyn)
		delete(glob_dyn)
		delete(dyn_dyn)
		return {}, .OOM, ""
	}
	ok_ret := false
	defer if !ok_ret {
		for s in importers_dyn {
			delete(s, alloc)
		}
		delete(importers_dyn)
		for s in glob_dyn {
			delete(s, alloc)
		}
		delete(glob_dyn)
		for r in dyn_dyn {
			delete(r.rel_path, alloc)
			delete(r.kind, alloc)
		}
		delete(dyn_dyn)
	}

	CAND_KINDS :: bit_set[workspace.File_Kind; u32]{
		.JS, .MJS, .CJS, .JSX, .TS, .MTS, .CTS, .TSX, .D_TS, .Svelte, .Astro, .CSS,
	}

	for ent in wres.entries {
		if ent.kind not_in CAND_KINDS {
			continue
		}
		if ent.rel_path != src_rel {
			c, c_err := strings.clone(ent.rel_path, alloc)
			if c_err != .None {
				return {}, .OOM, ""
			}
			if _, a_err := append(&importers_dyn, c); a_err != .None {
				delete(c, alloc)
				return {}, .OOM, ""
			}
		}

		// Scan for dynamic `import(expr)` / `require(expr)` and `import.meta.glob(...)` caveats.
		if ent.kind != .CSS {
			raw_b, r_err, _ := _read_file_bounded(ent.abs_path, alloc)
			if r_err == .None {
				txt := string(raw_b)
				if strings.contains(txt, "import.meta") && (strings.contains(txt, ".glob") || strings.contains(txt, ".globEager")) {
					gc, gc_err := strings.clone(ent.rel_path, alloc)
					if gc_err != .None {
						delete(raw_b, alloc)
						return {}, .OOM, ""
					}
					if _, a_err := append(&glob_dyn, gc); a_err != .None {
						delete(gc, alloc)
						delete(raw_b, alloc)
						return {}, .OOM, ""
					}
				}
				if strings.contains(txt, "import(") || strings.contains(txt, "require(") {
					if !_scan_file_dynamic_imports_ast(ent.abs_path, ent.rel_path, txt, ent.kind, &dyn_dyn, alloc) {
						delete(raw_b, alloc)
						return {}, .OOM, ""
					}
				}
				delete(raw_b, alloc)
			}
		}
	}

	if len(importers_dyn) > 1 {
		slice.sort(importers_dyn[:])
	}

	ok_ret = true
	if len(importers_dyn) == 0 {
		delete(importers_dyn)
		info.importers = nil
	} else {
		info.importers = importers_dyn[:]
	}
	if len(glob_dyn) == 0 {
		delete(glob_dyn)
		info.glob_files = nil
	} else {
		info.glob_files = glob_dyn[:]
	}
	if len(dyn_dyn) == 0 {
		delete(dyn_dyn)
		info.dynamic_refs = nil
	} else {
		info.dynamic_refs = dyn_dyn[:]
	}
	return info, .None, ""
}

@(private = "file")
_Dyn_Scan_Data :: struct {
	sf:       ^source.Source_File,
	rel_path: string,
	out:      ^[dynamic]_Dynamic_Edge_Record,
	alloc:    mem.Allocator,
	oom:      bool,
}

@(private = "file", require_results)
_scan_file_dynamic_imports_ast :: proc(
	abs_path: string,
	rel_path: string,
	text: string,
	kind: workspace.File_Kind,
	out: ^[dynamic]_Dynamic_Edge_Record,
	alloc: mem.Allocator,
) -> bool {
	scratch: arena.Arena
	if a_err := arena.init(&scratch, {mode = .Growing_VM, reserve_size = 1 * mem.Megabyte}); a_err != nil {
		return false
	}
	defer arena.destroy(&scratch)
	salloc := arena.allocator(&scratch)

	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, abs_path, text, _source_descriptor_for_kind(kind))
	if sf_err != nil {
		return true
	}
	_ = source.line_index_ensure(&sf, salloc)

	ddata := _Dyn_Scan_Data{sf = &sf, rel_path = rel_path, out = out, alloc = alloc}

	#partial switch kind {
	case .JS, .MJS, .CJS, .JSX, .TS, .MTS, .CTS, .TSX, .D_TS:
		pres := parser.parse(&scratch, &sf, nil, parser.Parse_Options{
			recovery_mode      = .Sync_Statements,
			skip_module_record = true,
		})
		if pres.program != nil {
			_walk_prog_for_dyn_imports(&scratch, pres.program, &ddata)
		}
	case .Svelte:
		sres := svelte.parse(&scratch, &sf, nil, svelte.SVELTE_OPTIONS_LOOSE)
		if sres.doc != nil {
			if sres.doc.module_script != nil && sres.doc.module_script.parse.program != nil {
				_walk_prog_for_dyn_imports(&scratch, sres.doc.module_script.parse.program, &ddata)
			}
			if sres.doc.instance_script != nil && sres.doc.instance_script.parse.program != nil {
				_walk_prog_for_dyn_imports(&scratch, sres.doc.instance_script.parse.program, &ddata)
			}
		}
	case .Astro:
		ares := astro.parse(&scratch, &sf, nil, astro.ASTRO_OPTIONS_LOOSE)
		if ares.doc != nil {
			if ares.doc.frontmatter != nil && ares.doc.frontmatter.program != nil {
				_walk_prog_for_dyn_imports(&scratch, ares.doc.frontmatter.program, &ddata)
			}
			for sc in ares.doc.scripts {
				if sc != nil && sc.program != nil {
					_walk_prog_for_dyn_imports(&scratch, sc.program, &ddata)
				}
			}
		}
	}
	return !ddata.oom
}

@(private = "file")
_walk_prog_for_dyn_imports :: proc(scratch: ^arena.Arena, prog: ^ast.Program, ddata: ^_Dyn_Scan_Data) {
	wctx: ast.Walk_Ctx
	ast.walk_ctx_init(&wctx, arena.allocator(scratch), nil)
	defer ast.walk_ctx_destroy(&wctx)
	wctx.user_data = ddata

	v := ast.Visitor{
		enter_node = proc(wc: ^ast.Walk_Ctx, node: ast.Ast_Node) -> ast.Walk_Control {
			dd := (^_Dyn_Scan_Data)(wc.user_data)
			if dd.oom {
				return .Stop
			}
			#partial switch n in node {
			case ^ast.Import_Expr:
				if n != nil && !_expr_is_static_spec(n.source) {
					lc := source.offset_to_line_col(dd.sf, n.span.start)
					rp_c, c1 := strings.clone(dd.rel_path, dd.alloc)
					kd_c, c2 := strings.clone("dynamic_import", dd.alloc)
					if c1 != .None || c2 != .None {
						if c1 == .None {
							delete(rp_c, dd.alloc)
						}
						if c2 == .None {
							delete(kd_c, dd.alloc)
						}
						dd.oom = true
						return .Stop
					}
					if _, a_err := append(dd.out, _Dynamic_Edge_Record{
						rel_path = rp_c,
						line     = lc.line + 1,
						kind     = kd_c,
					}); a_err != .None {
						delete(rp_c, dd.alloc)
						delete(kd_c, dd.alloc)
						dd.oom = true
						return .Stop
					}
				}
			case ^ast.Call_Expr:
				if n != nil && len(n.arguments) > 0 {
					if id, is_id := n.callee.(^ast.Ident_Ref); is_id && id != nil && id.name == "require" {
						if arg0, ok := ast.argument_as_expr(n.arguments[0]); ok && !_expr_is_static_spec(arg0) {
							lc := source.offset_to_line_col(dd.sf, n.span.start)
							rp_c, c1 := strings.clone(dd.rel_path, dd.alloc)
							kd_c, c2 := strings.clone("require", dd.alloc)
							if c1 != .None || c2 != .None {
								if c1 == .None {
									delete(rp_c, dd.alloc)
								}
								if c2 == .None {
									delete(kd_c, dd.alloc)
								}
								dd.oom = true
								return .Stop
							}
							if _, a_err := append(dd.out, _Dynamic_Edge_Record{
								rel_path = rp_c,
								line     = lc.line + 1,
								kind     = kd_c,
							}); a_err != .None {
								delete(rp_c, dd.alloc)
								delete(kd_c, dd.alloc)
								dd.oom = true
								return .Stop
							}
						}
					}
				}
			}
			return .Continue
		},
	}
	ast.walk_program(prog, &v, &wctx)
}

@(private = "file", require_results)
_expr_is_static_spec :: proc "contextless" (expr: ast.Expr) -> bool {
	if lit, ok := expr.(^ast.String_Literal); ok && lit != nil {
		return true
	}
	if tl, ok := expr.(^ast.Template_Literal); ok && tl != nil && len(tl.expressions) == 0 && len(tl.quasis) == 1 {
		return true
	}
	return false
}

// =============================================================================
// 3. Cached `tsconfig.json` & Module Resolver Per Directory (Monorepo-Aware B4)
// =============================================================================

@(private = "file")
_Ts_Project_Resolver :: struct {
	tc_dir:         string,
	paths_base_dir: string,
	has_base_url:   bool,
	paths:          []resolver.Path_Rule,
	res:            resolver.Resolver,
}

@(private = "file")
_Resolve_Cache :: struct {
	a:                 ^arena.Arena,
	canon_root:        string,
	explicit_tsconfig: string,
	by_tc_path:        map[string]^_Ts_Project_Resolver,
	default_resolver:  ^_Ts_Project_Resolver,
}

@(private = "file", rodata)
_REFACTOR_EXTRA_EXTS := [3]string{".svelte", ".astro", ".css"}

@(private = "file", require_results)
_resolve_cache_init :: proc(a: ^arena.Arena, canon_root: string, cfg: ^config.Config) -> _Resolve_Cache {
	alloc := arena.allocator(a)
	rc := _Resolve_Cache{
		a          = a,
		canon_root = canon_root,
		by_tc_path = make(map[string]^_Ts_Project_Resolver, 8, alloc),
	}
	if cfg != nil && cfg.has_check && len(cfg.check.tsconfig) > 0 {
		cand := cfg.check.tsconfig
		if !os.is_absolute_path(cand) {
			if joined, j_err := os.join_path({canon_root, cand}, alloc); j_err == .None {
				cand = joined
			}
		}
		if os.exists(cand) && !os.is_directory(cand) {
			if canon_tc, ok := _canonicalize_abs_path(cand, alloc); ok {
				rc.explicit_tsconfig = canon_tc
			} else {
				rc.explicit_tsconfig = cand
			}
		}
	}
	return rc
}

// B4: Always prefer the nearest subpackage `tsconfig.json`/`jsconfig.json` when one exists
// closer than `canon_root`; only use root `[check] tsconfig` when no nearer subpackage
// tsconfig exists (or when the nearest match is already at `canon_root`).
@(private = "file", require_results)
_get_resolver_for_file :: proc(rc: ^_Resolve_Cache, file_abs: string) -> ^_Ts_Project_Resolver {
	nearest := _find_nearest_tsconfig(rc.a, os.dir(file_abs), rc.canon_root)
	tc_path := ""
	if len(nearest) > 0 {
		nearest_dir := _trim_trailing_slash(os.dir(nearest))
		root_dir := _trim_trailing_slash(rc.canon_root)
		if nearest_dir == root_dir && len(rc.explicit_tsconfig) > 0 {
			tc_path = rc.explicit_tsconfig
		} else {
			tc_path = nearest
		}
	} else if len(rc.explicit_tsconfig) > 0 {
		tc_path = rc.explicit_tsconfig
	}

	if len(tc_path) == 0 {
		if rc.default_resolver == nil {
			pr, _ := arena.alloc_clone(rc.a, _Ts_Project_Resolver{
				tc_dir         = rc.canon_root,
				paths_base_dir = rc.canon_root,
			})
			if pr != nil {
				resolver.resolver_init(&pr.res, rc.a, resolver.os_fs_hooks(), resolver.Resolve_Options{
					mode                          = .Bundler,
					base_dir                      = rc.canon_root,
					paths_base_dir                = rc.canon_root,
					extra_source_extensions       = _REFACTOR_EXTRA_EXTS[:],
					resolve_json_module           = true,
					allow_importing_ts_extensions = true,
					preserve_symlinks             = true,
				})
				rc.default_resolver = pr
			}
		}
		return rc.default_resolver
	}

	if cached, ok := rc.by_tc_path[tc_path]; ok {
		return cached
	}

	pr, _ := arena.alloc_clone(rc.a, _Ts_Project_Resolver{})
	if pr == nil {
		return nil
	}

	lres := tsconfig.load_tsconfig(rc.a, tc_path)
	tc_dir := lres.config.config_dir if len(lres.config.config_dir) > 0 else os.dir(tc_path)
	pr.tc_dir = tc_dir
	pr.paths_base_dir = tc_dir

	if .Base_Url in lres.config.options.present && len(lres.config.options.base_url) > 0 {
		pr.has_base_url = true
		if os.is_absolute_path(lres.config.options.base_url) {
			pr.paths_base_dir = resolver.normalize_path(rc.a, lres.config.options.base_url)
		} else {
			pr.paths_base_dir = resolver.join_path(rc.a, tc_dir, lres.config.options.base_url)
		}
	}

	if len(lres.config.options.paths) > 0 {
		if rules, r_err := arena.alloc_slice(rc.a, resolver.Path_Rule, len(lres.config.options.paths)); r_err == nil {
			for pe, i in lres.config.options.paths {
				rules[i] = resolver.Path_Rule{
					pattern = pe.pattern,
					targets = pe.targets,
				}
			}
			pr.paths = rules
		}
	}

	resolver.resolver_init(&pr.res, rc.a, resolver.os_fs_hooks(), resolver.Resolve_Options{
		mode                          = .Bundler,
		base_dir                      = tc_dir,
		paths_base_dir                = pr.paths_base_dir,
		paths                         = pr.paths,
		extra_source_extensions       = _REFACTOR_EXTRA_EXTS[:],
		resolve_json_module           = true,
		allow_importing_ts_extensions = true,
		preserve_symlinks             = true,
	})

	owned_key, _ := arena.alloc_string(rc.a, tc_path)
	rc.by_tc_path[owned_key] = pr
	return pr
}

@(private = "file", require_results)
_find_nearest_tsconfig :: proc(a: ^arena.Arena, start_dir: string, canon_root: string) -> string {
	cur := _trim_trailing_slash(start_dir)
	root := _trim_trailing_slash(canon_root)
	if len(cur) == 0 && len(start_dir) > 0 && start_dir[0] == '/' {
		cur = "/"
	}
	if len(root) == 0 && len(canon_root) > 0 && canon_root[0] == '/' {
		root = "/"
	}

	for _ in 0 ..< 64 {
		if len(cur) == 0 {
			break
		}
		for name in ([?]string{"tsconfig.json", "jsconfig.json"}) {
			cand := resolver.join_path(a, cur, name)
			if os.exists(cand) && !os.is_directory(cand) {
				return cand
			}
		}
		if cur == root {
			break
		}
		parent := _trim_trailing_slash(resolver.dirname(cur))
		if len(parent) == 0 && len(cur) > 1 && cur[0] == '/' {
			parent = "/"
		}
		if len(parent) == 0 || parent == cur {
			break
		}
		if len(root) > 0 && root != "/" {
			if len(parent) < len(root) {
				break
			}
			if parent != root && !(strings.has_prefix(parent, root) && parent[len(root)] == '/') {
				break
			}
		}
		cur = parent
	}
	return ""
}

@(private = "file", require_results)
_trim_trailing_slash :: proc "contextless" (s: string) -> string {
	end := len(s)
	for end > 1 && s[end - 1] == '/' {
		end -= 1
	}
	return s[:end]
}

// =============================================================================
// 4. AST-Exact Specifier Extraction (JS/TS/JSX/TSX, Svelte, Astro, CSS)
// =============================================================================

@(private = "file")
_Spec_Quote_Kind :: enum u8 {
	Single = 0,
	Double,
	Backtick,
	Css_Unquoted_Url,
	Html_Attr_Single,
	Html_Attr_Double,
	Html_Attr_Unquoted,
}

@(private = "file")
_Spec_Occurrence :: struct {
	spec:        string,
	inner_start: u32,
	inner_end:   u32,
	line:        u32,
	col:         u32,
	quote_kind:  _Spec_Quote_Kind,
	is_css:      bool,
}

@(private = "file", require_results)
_extract_file_specifiers :: proc(
	scratch: ^arena.Arena,
	abs_path: string,
	text: string,
	kind: workspace.File_Kind,
) -> []_Spec_Occurrence {
	salloc := arena.allocator(scratch)
	out := make([dynamic]_Spec_Occurrence, 0, 16, salloc)

	desc := _source_descriptor_for_kind(kind)
	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, abs_path, text, desc)
	if sf_err != nil {
		return nil
	}
	_ = source.line_index_ensure(&sf, salloc)

	#partial switch kind {
	case .JS, .MJS, .CJS, .JSX, .TS, .MTS, .CTS, .TSX, .D_TS:
		pres := parser.parse(scratch, &sf, nil, parser.Parse_Options{
			recovery_mode      = .Sync_Statements,
			skip_module_record = true,
		})
		if pres.program != nil {
			_collect_js_program_specs(scratch, &sf, pres.program, &out)
		}

	case .Svelte:
		sres := svelte.parse(scratch, &sf, nil, svelte.SVELTE_OPTIONS_LOOSE)
		if sres.doc != nil {
			if sres.doc.module_script != nil && sres.doc.module_script.parse.program != nil {
				_collect_js_program_specs(scratch, &sf, sres.doc.module_script.parse.program, &out)
			}
			if sres.doc.instance_script != nil && sres.doc.instance_script.parse.program != nil {
				_collect_js_program_specs(scratch, &sf, sres.doc.instance_script.parse.program, &out)
			}
			for es in sres.doc.extra_scripts {
				if es != nil && es.parse.program != nil {
					_collect_js_program_specs(scratch, &sf, es.parse.program, &out)
				}
			}
			if sres.doc.style != nil && sres.doc.style.parse.sheet != nil {
				_collect_css_sheet_specs(&sf, sres.doc.style.parse.sheet, &out)
			}
			for sb in sres.doc.extra_styles {
				if sb != nil && sb.parse.sheet != nil {
					_collect_css_sheet_specs(&sf, sb.parse.sheet, &out)
				}
			}
			// B6: Walk Svelte template expressions (`{#await import('./foo')}`, attrs, directives, blocks).
			_collect_svelte_template_specs(scratch, &sf, sres.doc, &out)
		}

	case .Astro:
		ares := astro.parse(scratch, &sf, nil, astro.ASTRO_OPTIONS_LOOSE)
		if ares.doc != nil {
			if ares.doc.frontmatter != nil && ares.doc.frontmatter.program != nil {
				_collect_js_program_specs(scratch, &sf, ares.doc.frontmatter.program, &out)
			}
			for sc in ares.doc.scripts {
				if sc == nil {
					continue
				}
				// B6: Extract static `<script src="...">` attribute value span!
				_collect_astro_script_src_spec(&sf, sc, &out)
				if sc.program != nil {
					_collect_js_program_specs(scratch, &sf, sc.program, &out)
				}
			}
			for sb in ares.doc.styles {
				if sb != nil && sb.stylesheet != nil {
					_collect_css_sheet_specs(&sf, sb.stylesheet, &out)
				}
			}
			// B6: Walk Astro template expressions (`{import('./foo')}`, attrs, directives, nested Host_Expr).
			_collect_astro_template_specs(scratch, &sf, ares.doc, &out, 0)
		}

	case .CSS:
		cres := css_parser.parse(scratch, &sf, nil, {})
		if cres.sheet != nil {
			_collect_css_sheet_specs(&sf, cres.sheet, &out)
		}
	}

	return out[:]
}

@(private = "file")
_JS_Spec_Walk_Data :: struct {
	sf:  ^source.Source_File,
	out: ^[dynamic]_Spec_Occurrence,
}

@(private = "file")
_js_spec_enter_node :: proc(wc: ^ast.Walk_Ctx, node: ast.Ast_Node) -> ast.Walk_Control {
	wd := (^_JS_Spec_Walk_Data)(wc.user_data)
	#partial switch n in node {
	case ^ast.Import_Declaration:
		if n != nil && n.source != nil {
			_push_js_string_lit_spec(wd.sf, n.source, wd.out)
		}
	case ^ast.Export_From_Declaration:
		if n != nil && n.source != nil {
			_push_js_string_lit_spec(wd.sf, n.source, wd.out)
		}
	case ^ast.Export_All_Declaration:
		if n != nil && n.source != nil {
			_push_js_string_lit_spec(wd.sf, n.source, wd.out)
		}
	case ^ast.Ts_Import_Equals_Declaration:
		if n != nil {
			if ext, ok := n.module_reference.(^ast.Ts_External_Module_Reference); ok && ext != nil && ext.expression != nil {
				_push_js_string_lit_spec(wd.sf, ext.expression, wd.out)
			}
		}
	case ^ast.Import_Expr:
		if n != nil {
			_push_js_static_expr_spec(wd.sf, n.source, wd.out)
		}
	case ^ast.Call_Expr:
		if n != nil && len(n.arguments) > 0 {
			if id, is_id := n.callee.(^ast.Ident_Ref); is_id && id != nil && id.name == "require" {
				if arg0, ok := ast.argument_as_expr(n.arguments[0]); ok {
					_push_js_static_expr_spec(wd.sf, arg0, wd.out)
				}
			}
		}
	case ^ast.Ts_Import_Type:
		if n != nil && n.source != nil {
			_push_js_string_lit_spec(wd.sf, n.source, wd.out)
		}
	}
	return .Continue
}

@(private = "file")
_collect_js_program_specs :: proc(
	scratch: ^arena.Arena,
	sf: ^source.Source_File,
	prog: ^ast.Program,
	out: ^[dynamic]_Spec_Occurrence,
) {
	if prog == nil {
		return
	}
	wctx: ast.Walk_Ctx
	ast.walk_ctx_init(&wctx, arena.allocator(scratch), nil)
	defer ast.walk_ctx_destroy(&wctx)

	wdata := _JS_Spec_Walk_Data{sf = sf, out = out}
	wctx.user_data = &wdata
	v := ast.Visitor{enter_node = _js_spec_enter_node}
	ast.walk_program(prog, &v, &wctx)
}

@(private = "file")
_collect_js_expr_specs :: proc(
	scratch: ^arena.Arena,
	sf: ^source.Source_File,
	expr: ast.Expr,
	out: ^[dynamic]_Spec_Occurrence,
) {
	if expr == nil {
		return
	}
	wctx: ast.Walk_Ctx
	ast.walk_ctx_init(&wctx, arena.allocator(scratch), nil)
	defer ast.walk_ctx_destroy(&wctx)

	wdata := _JS_Spec_Walk_Data{sf = sf, out = out}
	wctx.user_data = &wdata
	v := ast.Visitor{enter_node = _js_spec_enter_node}
	ast.walk_expr(expr, &v, &wctx)
}

// M6: Support both string literals (`"./foo"`, `'./foo'`) AND 0-expression template literals (`` `./foo` ``).
@(private = "file")
_push_js_static_expr_spec :: proc(
	sf: ^source.Source_File,
	expr: ast.Expr,
	out: ^[dynamic]_Spec_Occurrence,
) {
	if lit, ok := expr.(^ast.String_Literal); ok && lit != nil {
		_push_js_string_lit_spec(sf, lit, out)
		return
	}
	if tl, ok := expr.(^ast.Template_Literal); ok && tl != nil && len(tl.expressions) == 0 && len(tl.quasis) == 1 {
		if !sp.is_valid(tl.span) {
			return
		}
		s := int(tl.span.start)
		e := int(tl.span.end)
		if s < 0 || e > len(sf.text) || e - s < 2 {
			return
		}
		if sf.text[s] != '`' || sf.text[e - 1] != '`' {
			return
		}
		spec_val := string(tl.quasis[0].cooked)
		if len(spec_val) == 0 {
			return
		}
		lc := source.offset_to_line_col(sf, tl.span.start)
		_, _ = append(out, _Spec_Occurrence{
			spec        = spec_val,
			inner_start = u32(s + 1),
			inner_end   = u32(e - 1),
			line        = lc.line + 1,
			col         = lc.col_utf8 + 1,
			quote_kind  = .Backtick,
			is_css      = false,
		})
	}
}

@(private = "file")
_push_js_string_lit_spec :: proc(
	sf: ^source.Source_File,
	lit: ^ast.String_Literal,
	out: ^[dynamic]_Spec_Occurrence,
) {
	if lit == nil || !sp.is_valid(lit.span) {
		return
	}
	in_start, in_end, qk, ok := _extract_quoted_inner_span(sf.text, lit.span)
	if !ok {
		return
	}
	spec_val := string(lit.value)
	if len(spec_val) == 0 {
		return
	}
	lc := source.offset_to_line_col(sf, lit.span.start)
	_, _ = append(out, _Spec_Occurrence{
		spec        = spec_val,
		inner_start = in_start,
		inner_end   = in_end,
		line        = lc.line + 1,
		col         = lc.col_utf8 + 1,
		quote_kind  = qk,
		is_css      = false,
	})
}

// B6: Walk Svelte template expressions (`{#await import('./foo')}`, attrs, directives, blocks).
@(private = "file")
_Svelte_Spec_Ctx :: struct {
	scratch: ^arena.Arena,
	sf:      ^source.Source_File,
	out:     ^[dynamic]_Spec_Occurrence,
}

@(private = "file")
_collect_svelte_template_specs :: proc(
	scratch: ^arena.Arena,
	sf: ^source.Source_File,
	doc: ^svelte.Document,
	out: ^[dynamic]_Spec_Occurrence,
) {
	if doc == nil {
		return
	}
	sctx := _Svelte_Spec_Ctx{scratch = scratch, sf = sf, out = out}
	v := svelte.Visitor{
		user_data = &sctx,
		enter     = _svelte_spec_enter,
	}
	svelte.walk_document(doc, &v)
}

@(private = "file")
_svelte_spec_enter :: proc(v: ^svelte.Visitor, node: svelte.Node, depth: u32) -> svelte.Walk_Action {
	_ = depth
	sctx := (^_Svelte_Spec_Ctx)(v.user_data)
	#partial switch n in node {
	case ^svelte.Expression_Tag:
		if n != nil {
			_collect_js_expr_specs(sctx.scratch, sctx.sf, n.expr, sctx.out)
		}
	case ^svelte.Html_Tag:
		if n != nil {
			_collect_js_expr_specs(sctx.scratch, sctx.sf, n.expr, sctx.out)
		}
	case ^svelte.Render_Tag:
		if n != nil {
			_collect_js_expr_specs(sctx.scratch, sctx.sf, n.expr, sctx.out)
		}
	case ^svelte.Attach_Tag:
		if n != nil {
			_collect_js_expr_specs(sctx.scratch, sctx.sf, n.expr, sctx.out)
		}
	case ^svelte.If_Block:
		if n != nil {
			_collect_js_expr_specs(sctx.scratch, sctx.sf, n.test, sctx.out)
		}
	case ^svelte.Each_Block:
		if n != nil {
			_collect_js_expr_specs(sctx.scratch, sctx.sf, n.expr, sctx.out)
			_collect_js_expr_specs(sctx.scratch, sctx.sf, n.key_expr, sctx.out)
		}
	case ^svelte.Await_Block:
		if n != nil {
			_collect_js_expr_specs(sctx.scratch, sctx.sf, n.expr, sctx.out)
		}
	case ^svelte.Key_Block:
		if n != nil {
			_collect_js_expr_specs(sctx.scratch, sctx.sf, n.expr, sctx.out)
		}
	case ^svelte.Svelte_Element:
		if n != nil {
			_collect_svelte_attr_specs(sctx, n.attrs)
			_collect_js_expr_specs(sctx.scratch, sctx.sf, n.tag_expr, sctx.out)
		}
	case ^svelte.Element:
		if n != nil {
			_collect_svelte_attr_specs(sctx, n.attrs)
		}
	case ^svelte.Component:
		if n != nil {
			_collect_svelte_attr_specs(sctx, n.attrs)
		}
	case ^svelte.Slot_Element:
		if n != nil {
			_collect_svelte_attr_specs(sctx, n.attrs)
		}
	}
	return .Continue
}

@(private = "file")
_collect_svelte_attr_specs :: proc(sctx: ^_Svelte_Spec_Ctx, attrs: []svelte.Attr_Item) {
	for item in attrs {
		switch a in item {
		case ^svelte.Attribute:
			if a != nil {
				for part in a.parts {
					if et, ok := part.(^svelte.Expression_Tag); ok && et != nil {
						_collect_js_expr_specs(sctx.scratch, sctx.sf, et.expr, sctx.out)
					}
				}
			}
		case ^svelte.Directive:
			if a != nil {
				_collect_js_expr_specs(sctx.scratch, sctx.sf, a.expr, sctx.out)
				for part in a.parts {
					if et, ok := part.(^svelte.Expression_Tag); ok && et != nil {
						_collect_js_expr_specs(sctx.scratch, sctx.sf, et.expr, sctx.out)
					}
				}
			}
		case ^svelte.Spread_Attr:
			if a != nil {
				_collect_js_expr_specs(sctx.scratch, sctx.sf, a.expr, sctx.out)
			}
		case ^svelte.Attach_Tag:
			if a != nil {
				_collect_js_expr_specs(sctx.scratch, sctx.sf, a.expr, sctx.out)
			}
		}
	}
}

// B6: Extract static `<script src="...">` attribute value span in Astro.
@(private = "file")
_collect_astro_script_src_spec :: proc(
	sf: ^source.Source_File,
	sc: ^astro.Script_Block,
	out: ^[dynamic]_Spec_Occurrence,
) {
	if sc == nil || len(sc.src_static) == 0 {
		return
	}
	for item in sc.attrs {
		attr, ok := item.(^astro.Attribute)
		if !ok || attr == nil || attr.name_lower != "src" || !sp.is_valid(attr.value_span) {
			continue
		}
		vs := int(attr.value_span.start)
		ve := int(attr.value_span.end)
		if vs < 0 || ve > len(sf.text) || ve <= vs {
			continue
		}
		in_s := u32(vs)
		in_e := u32(ve)
		qk := _Spec_Quote_Kind.Html_Attr_Unquoted
		if ve - vs >= 2 && (sf.text[vs] == '"' || sf.text[vs] == '\'') && sf.text[ve - 1] == sf.text[vs] {
			in_s = u32(vs + 1)
			in_e = u32(ve - 1)
			qk = .Html_Attr_Double if sf.text[vs] == '"' else .Html_Attr_Single
		} else if attr.quote == '"' {
			qk = .Html_Attr_Double
		} else if attr.quote == '\'' {
			qk = .Html_Attr_Single
		}
		spec_val := attr.decoded_value if len(attr.decoded_value) > 0 else sc.src_static
		lc := source.offset_to_line_col(sf, attr.value_span.start)
		_, _ = append(out, _Spec_Occurrence{
			spec        = spec_val,
			inner_start = in_s,
			inner_end   = in_e,
			line        = lc.line + 1,
			col         = lc.col_utf8 + 1,
			quote_kind  = qk,
			is_css      = false,
		})
	}
}

// B6: Extract static `<link rel="stylesheet" href="...">` attribute value span in Astro.
@(private = "file")
_collect_astro_link_href_spec :: proc(
	sf: ^source.Source_File,
	elem: ^astro.Element,
	out: ^[dynamic]_Spec_Occurrence,
) {
	if elem == nil || elem.name_lower != "link" {
		return
	}
	is_stylesheet := false
	href_attr: ^astro.Attribute = nil
	for item in elem.attrs {
		attr, ok := item.(^astro.Attribute)
		if !ok || attr == nil {
			continue
		}
		is_static_val := attr.value_kind == .Quoted || attr.value_kind == .Unquoted
		if !is_static_val {
			continue
		}
		if attr.name_lower == "rel" {
			val := attr.decoded_value if len(attr.decoded_value) > 0 else attr.raw_value
			rem := val
			for len(rem) > 0 {
				i := 0
				for i < len(rem) && (rem[i] == ' ' || rem[i] == '\t' || rem[i] == '\n' || rem[i] == '\r') {
					i += 1
				}
				rem = rem[i:]
				if len(rem) == 0 {
					break
				}
				j := 0
				for j < len(rem) && rem[j] != ' ' && rem[j] != '\t' && rem[j] != '\n' && rem[j] != '\r' {
					j += 1
				}
				if strings.equal_fold(rem[:j], "stylesheet") {
					is_stylesheet = true
					break
				}
				rem = rem[j:]
			}
		} else if attr.name_lower == "href" && sp.is_valid(attr.value_span) {
			href_attr = attr
		}
	}
	if !is_stylesheet || href_attr == nil {
		return
	}
	vs := int(href_attr.value_span.start)
	ve := int(href_attr.value_span.end)
	if vs < 0 || ve > len(sf.text) || ve <= vs {
		return
	}
	in_s := u32(vs)
	in_e := u32(ve)
	qk := _Spec_Quote_Kind.Html_Attr_Unquoted
	if ve - vs >= 2 && (sf.text[vs] == '"' || sf.text[vs] == '\'') && sf.text[ve - 1] == sf.text[vs] {
		in_s = u32(vs + 1)
		in_e = u32(ve - 1)
		qk = .Html_Attr_Double if sf.text[vs] == '"' else .Html_Attr_Single
	} else if href_attr.quote == '"' {
		qk = .Html_Attr_Double
	} else if href_attr.quote == '\'' {
		qk = .Html_Attr_Single
	}
	spec_val := href_attr.decoded_value if len(href_attr.decoded_value) > 0 else string(sf.text[in_s:in_e])
	if len(spec_val) == 0 {
		return
	}
	lc := source.offset_to_line_col(sf, href_attr.value_span.start)
	_, _ = append(out, _Spec_Occurrence{
		spec        = spec_val,
		inner_start = in_s,
		inner_end   = in_e,
		line        = lc.line + 1,
		col         = lc.col_utf8 + 1,
		quote_kind  = qk,
		is_css      = true,
	})
}

// B6: Walk Astro template expressions and nested `Host_Expr` subtrees for dynamic imports / `require`.
@(private = "file")
_collect_astro_template_specs :: proc(
	scratch: ^arena.Arena,
	sf: ^source.Source_File,
	node: astro.Node,
	out: ^[dynamic]_Spec_Occurrence,
	depth: u32,
) {
	if node == nil || depth > astro.MAX_HARD_DEPTH {
		return
	}
	#partial switch n in node {
	case ^astro.Document:
		if n != nil {
			for child in n.children {
				_collect_astro_template_specs(scratch, sf, child, out, depth + 1)
			}
		}
	case ^astro.Component:
		if n != nil {
			_collect_astro_attr_specs(scratch, sf, n.attrs, out)
			for child in n.children {
				_collect_astro_template_specs(scratch, sf, child, out, depth + 1)
			}
		}
	case ^astro.Element:
		if n != nil {
			_collect_astro_link_href_spec(sf, n, out)
			_collect_astro_attr_specs(scratch, sf, n.attrs, out)
			for child in n.children {
				_collect_astro_template_specs(scratch, sf, child, out, depth + 1)
			}
		}
	case ^astro.Fragment:
		if n != nil {
			for child in n.children {
				_collect_astro_template_specs(scratch, sf, child, out, depth + 1)
			}
		}
	case ^astro.Slot:
		if n != nil {
			_collect_astro_attr_specs(scratch, sf, n.attrs, out)
			for child in n.children {
				_collect_astro_template_specs(scratch, sf, child, out, depth + 1)
			}
		}
	case ^astro.Expression:
		if n != nil {
			for child in n.implicit_children {
				_collect_astro_template_specs(scratch, sf, child, out, depth + 1)
			}
			if n.expr != nil {
				_collect_js_expr_specs(scratch, sf, n.expr, out)
				_collect_astro_host_expr_specs(scratch, sf, n.expr, out, depth + 1)
			}
		}
	}
}

@(private = "file")
_collect_astro_attr_specs :: proc(
	scratch: ^arena.Arena,
	sf: ^source.Source_File,
	attrs: []astro.Attr_Item,
	out: ^[dynamic]_Spec_Occurrence,
) {
	for item in attrs {
		switch a in item {
		case ^astro.Attribute:
			if a != nil && a.expr != nil {
				_collect_js_expr_specs(scratch, sf, a.expr, out)
			}
		case ^astro.Directive:
			if a != nil && a.expr != nil {
				_collect_js_expr_specs(scratch, sf, a.expr, out)
			}
		case ^astro.Spread_Attribute:
			if a != nil && a.expr != nil {
				_collect_js_expr_specs(scratch, sf, a.expr, out)
			}
		case ^astro.Shorthand_Attribute:
			if a != nil && a.expr != nil {
				_collect_js_expr_specs(scratch, sf, a.expr, out)
			}
		case ^astro.Tag_Comment:
		}
	}
}

@(private = "file")
_collect_astro_host_expr_specs :: proc(
	scratch: ^arena.Arena,
	sf: ^source.Source_File,
	expr: ast.Expr,
	out: ^[dynamic]_Spec_Occurrence,
	depth: u32,
) {
	if expr == nil || depth > astro.MAX_HARD_DEPTH {
		return
	}
	Host_Walk_Data :: struct {
		scratch: ^arena.Arena,
		sf:      ^source.Source_File,
		out:     ^[dynamic]_Spec_Occurrence,
		depth:   u32,
	}
	wctx: ast.Walk_Ctx
	ast.walk_ctx_init(&wctx, arena.allocator(scratch), nil)
	defer ast.walk_ctx_destroy(&wctx)
	hdata := Host_Walk_Data{scratch = scratch, sf = sf, out = out, depth = depth}
	wctx.user_data = &hdata

	v := ast.Visitor{
		kind_filter = ast.Ast_Kind_Set{.Host_Expr},
		enter_node = proc(wc: ^ast.Walk_Ctx, node: ast.Ast_Node) -> ast.Walk_Control {
			hd := (^Host_Walk_Data)(wc.user_data)
			if he, ok := node.(^ast.Host_Expr); ok && he != nil {
				if child, c_ok := astro.host_expr_to_node(he); c_ok {
					_collect_astro_template_specs(hd.scratch, hd.sf, child, hd.out, hd.depth + 1)
				}
			}
			return .Continue
		},
	}
	ast.walk_expr(expr, &v, &wctx)
}

@(private = "file")
_collect_css_sheet_specs :: proc(
	sf: ^source.Source_File,
	sheet: ^css_ast.Stylesheet,
	out: ^[dynamic]_Spec_Occurrence,
) {
	if sheet == nil {
		return
	}
	_walk_css_items_for_imports(sf, sheet.items, out, 0)
}

@(private = "file")
_walk_css_items_for_imports :: proc(
	sf: ^source.Source_File,
	items: []css_ast.Block_Item,
	out: ^[dynamic]_Spec_Occurrence,
	depth: int,
) {
	if depth > css_ast.MAX_WALK_DEPTH {
		return
	}
	for item in items {
		#partial switch it in item {
		case ^css_ast.Import_Rule:
			if it != nil && len(it.url) > 0 && sp.is_valid(it.url_span) {
				in_start, in_end, qk, ok := _extract_css_url_inner_span(sf.text, it.url_span)
				if ok {
					lc := source.offset_to_line_col(sf, it.url_span.start)
					_, _ = append(out, _Spec_Occurrence{
						spec        = it.url,
						inner_start = in_start,
						inner_end   = in_end,
						line        = lc.line + 1,
						col         = lc.col_utf8 + 1,
						quote_kind  = qk,
						is_css      = true,
					})
				}
			}
		case ^css_ast.Style_Rule:
			if it != nil && len(it.items) > 0 {
				_walk_css_items_for_imports(sf, it.items, out, depth + 1)
			}
		case ^css_ast.Layer_Block_Rule:
			if it != nil && len(it.items) > 0 {
				_walk_css_items_for_imports(sf, it.items, out, depth + 1)
			}
		case ^css_ast.Media_Rule:
			if it != nil && len(it.items) > 0 {
				_walk_css_items_for_imports(sf, it.items, out, depth + 1)
			}
		case ^css_ast.Supports_Rule:
			if it != nil && len(it.items) > 0 {
				_walk_css_items_for_imports(sf, it.items, out, depth + 1)
			}
		case ^css_ast.Container_Rule:
			if it != nil && len(it.items) > 0 {
				_walk_css_items_for_imports(sf, it.items, out, depth + 1)
			}
		case ^css_ast.Scope_Rule:
			if it != nil && len(it.items) > 0 {
				_walk_css_items_for_imports(sf, it.items, out, depth + 1)
			}
		case ^css_ast.Starting_Style_Rule:
			if it != nil && len(it.items) > 0 {
				_walk_css_items_for_imports(sf, it.items, out, depth + 1)
			}
		case ^css_ast.Document_Rule:
			if it != nil && len(it.items) > 0 {
				_walk_css_items_for_imports(sf, it.items, out, depth + 1)
			}
		case ^css_ast.Tailwind_At_Rule:
			if it != nil && len(it.items) > 0 {
				_walk_css_items_for_imports(sf, it.items, out, depth + 1)
			}
		case ^css_ast.Unknown_At_Rule:
			if it != nil && len(it.items) > 0 {
				_walk_css_items_for_imports(sf, it.items, out, depth + 1)
			}
		}
	}
}

@(private = "file", require_results)
_extract_quoted_inner_span :: proc "contextless" (text: string, raw_span: sp.Span) -> (u32, u32, _Spec_Quote_Kind, bool) {
	s := int(raw_span.start)
	e := int(raw_span.end)
	if s < 0 || e > len(text) || e - s < 2 {
		return 0, 0, .Single, false
	}
	q := text[s]
	if q == '"' && text[e - 1] == '"' {
		return u32(s + 1), u32(e - 1), .Double, true
	}
	if q == '\'' && text[e - 1] == '\'' {
		return u32(s + 1), u32(e - 1), .Single, true
	}
	return 0, 0, .Single, false
}

// Extract inner URL byte span from CSS `@import "..."`, `@import '...'`,
// `@import url("...")`, `@import url('...')`, or `@import url(...)`.
@(private = "file", require_results)
_extract_css_url_inner_span :: proc "contextless" (text: string, url_span: sp.Span) -> (u32, u32, _Spec_Quote_Kind, bool) {
	if in_s, in_e, qk, ok := _extract_quoted_inner_span(text, url_span); ok {
		return in_s, in_e, qk, true
	}
	s := int(url_span.start)
	e := int(url_span.end)
	if s < 0 || e > len(text) || e - s < 5 {
		return 0, 0, .Css_Unquoted_Url, false
	}
	raw := text[s:e]
	if !_ascii_ieq(raw[:4], "url(") || raw[len(raw) - 1] != ')' {
		return 0, 0, .Css_Unquoted_Url, false
	}

	// Skip leading whitespace after `url(`.
	i := 4
	limit := len(raw) - 1
	for i < limit && (raw[i] == ' ' || raw[i] == '\t' || raw[i] == '\n' || raw[i] == '\r') {
		i += 1
	}
	if i >= limit {
		return 0, 0, .Css_Unquoted_Url, false
	}

	// Quoted string inside `url("..." ...)`
	if raw[i] == '"' || raw[i] == '\'' {
		q := raw[i]
		str_start := i + 1
		j := str_start
		for j < limit {
			if raw[j] == '\\' && j + 1 < limit {
				j += 2
				continue
			}
			if raw[j] == q {
				qk := _Spec_Quote_Kind.Double if q == '"' else _Spec_Quote_Kind.Single
				return u32(s + str_start), u32(s + j), qk, true
			}
			j += 1
		}
		return 0, 0, .Css_Unquoted_Url, false
	}

	// Unquoted URL inside `url(...)` — trim trailing whitespace before `)`.
	end_idx := limit
	for end_idx > i && (raw[end_idx - 1] == ' ' || raw[end_idx - 1] == '\t' || raw[end_idx - 1] == '\n' || raw[end_idx - 1] == '\r') {
		end_idx -= 1
	}
	if end_idx <= i {
		return 0, 0, .Css_Unquoted_Url, false
	}
	return u32(s + i), u32(s + end_idx), .Css_Unquoted_Url, true
}

// =============================================================================
// 5. Outgoing & Incoming Import Specifier Planning + Extension/Barrel/Alias Rules
// =============================================================================

@(private = "file")
_Spec_Ext_Style :: enum u8 {
	Extensionless = 0,
	Explicit_Ext,
	NodeNext_JS,
	Barrel_Dir,
}

@(private = "file", require_results)
_split_spec_query :: proc "contextless" (spec: string) -> (base: string, suffix: string) {
	if len(spec) == 0 {
		return "", ""
	}
	start := 1 if spec[0] == '#' else 0
	for i in start ..< len(spec) {
		if spec[i] == '?' || spec[i] == '#' {
			return spec[:i], spec[i:]
		}
	}
	return spec, ""
}

@(private = "file", require_results)
_is_relative_spec :: proc "contextless" (spec: string) -> bool {
	if len(spec) == 0 {
		return false
	}
	if spec[0] == '.' {
		if len(spec) == 1 || spec[1] == '/' {
			return true
		}
		if spec[1] == '.' && (len(spec) == 2 || spec[2] == '/') {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_str_has_prefix :: #force_inline proc "contextless" (s, pre: string) -> bool {
	return len(s) >= len(pre) && s[:len(pre)] == pre
}

@(private = "file", require_results)
_str_has_suffix :: #force_inline proc "contextless" (s, suf: string) -> bool {
	return len(s) >= len(suf) && s[len(s) - len(suf):] == suf
}

@(private = "file", require_results)
_has_glob_meta :: proc "contextless" (s: string) -> bool {
	for i in 0 ..< len(s) {
		switch s[i] {
		case '*', '?', '[':
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_is_virtual_or_url :: proc "contextless" (spec: string) -> bool {
	if len(spec) == 0 {
		return true
	}
	return _str_has_prefix(spec, "$app/") ||
		_str_has_prefix(spec, "$env/") ||
		spec == "$service-worker" ||
		_str_has_prefix(spec, "astro:") ||
		_str_has_prefix(spec, "virtual:") ||
		_str_has_prefix(spec, "node:") ||
		_str_has_prefix(spec, "http://") ||
		_str_has_prefix(spec, "https://") ||
		_str_has_prefix(spec, "data:") ||
		_str_has_prefix(spec, "file:") ||
		_str_has_prefix(spec, "//")
}

// Plan outgoing relative imports AND self-imports (via `tsconfig.paths` / `$lib` / `baseUrl`, B5!)
// INSIDE the moved file (`src_rel` -> `dst_rel`).
@(private = "file", require_results)
_plan_outgoing_edits :: proc(
	rcache: ^_Resolve_Cache,
	canon_root: string,
	src_abs: string,
	src_rel: string,
	dst_abs: string,
	dst_rel: string,
	src_text: string,
	src_kind: workspace.File_Kind,
	alloc: mem.Allocator,
) -> (
	edits: []Text_Edit,
	err: Refactor_Error,
) {
	scratch: arena.Arena
	if a_err := arena.init(&scratch, {mode = .Growing_VM, reserve_size = 2 * mem.Megabyte}); a_err != nil {
		return nil, .OOM
	}
	defer arena.destroy(&scratch)

	specs := _extract_file_specifiers(&scratch, src_abs, src_text, src_kind)
	if len(specs) == 0 {
		return nil, .None
	}

	pr := _get_resolver_for_file(rcache, src_abs)
	dst_dir_rel := _rel_dirname(dst_rel)

	out_dyn, o_err := make([dynamic]Text_Edit, 0, len(specs), alloc)
	if o_err != .None {
		return nil, .OOM
	}
	ok_ret := false
	defer if !ok_ret {
		_destroy_text_edits(out_dyn[:], alloc)
	}

	for occ in specs {
		if _is_virtual_or_url(occ.spec) {
			continue
		}
		base_spec, suffix := _split_spec_query(occ.spec)
		if len(base_spec) == 0 {
			continue
		}

		is_rel := _is_relative_spec(base_spec)
		is_css_bare_rel := false
		if !is_rel && occ.is_css && base_spec[0] != '/' && !strings.contains(base_spec, "://") {
			cand := resolver.join_path(&scratch, os.dir(src_abs), base_spec)
			if os.exists(cand) && !os.is_directory(cand) {
				is_css_bare_rel = true
			}
		}

		// B5: Also check non-relative specifiers matching `$lib`, `tsconfig.paths`, or `baseUrl`
		// ONLY to rewrite self-imports that resolve to `src_abs`!
		is_potential_self_alias := !is_rel && !is_css_bare_rel && !occ.is_css && base_spec[0] != '/' && (
			base_spec == "$lib" ||
			strings.has_prefix(base_spec, "$lib/") ||
			(pr != nil && (len(pr.paths) > 0 || pr.has_base_url))
		)
		if !is_rel && !is_css_bare_rel && !is_potential_self_alias {
			continue
		}

		target_abs, found := _resolve_spec_to_abs(&scratch, pr, canon_root, src_abs, base_spec, occ.is_css, alloc)
		if !found {
			continue
		}
		defer delete(target_abs, alloc)

		is_self := target_abs == src_abs
		if is_potential_self_alias && !is_self {
			// Non-relative import of another module (e.g. `@lib/types`) does NOT depend on dirname(src).
			continue
		}

		target_rel, inside, r_ok := _rel_from_canon_root(target_abs, canon_root, alloc)
		if !r_ok {
			return nil, .OOM
		}
		if !inside || len(target_rel) == 0 {
			if len(target_rel) > 0 {
				delete(target_rel, alloc)
			}
			continue
		}
		defer delete(target_rel, alloc)

		new_spec: string
		if is_self && is_potential_self_alias {
			// Rewrite self-import using alias-or-relative logic (e.g. `@lib/tasks` -> `@domain/tasks/core`).
			dst_pr := _get_resolver_for_file(rcache, dst_abs)
			rew, rew_ok := _rewrite_spec_for_moved_target(
				&scratch,
				dst_pr,
				canon_root,
				dst_dir_rel,
				dst_abs,
				dst_rel,
				src_rel,
				base_spec,
				suffix,
				occ.is_css,
				alloc,
			)
			if !rew_ok {
				return nil, .OOM
			}
			new_spec = rew
		} else {
			new_target_rel := dst_rel if is_self else target_rel
			style := _detect_ext_style(base_spec, target_rel)
			formatted_target, f_ok := _format_target_with_style(new_target_rel, style, alloc)
			if !f_ok {
				return nil, .OOM
			}
			defer delete(formatted_target, alloc)

			want_dot_prefix := !occ.is_css || is_rel
			target_is_dir_barrel := style == .Barrel_Dir && _is_js_ts_index_file(new_target_rel)
			rel_spec, rel_ok := _compute_posix_rel_path(dst_dir_rel, formatted_target, want_dot_prefix, target_is_dir_barrel, alloc)
			if !rel_ok {
				return nil, .OOM
			}
			defer delete(rel_spec, alloc)

			ns, ns_err := strings.concatenate({rel_spec, suffix}, alloc)
			if ns_err != .None {
				return nil, .OOM
			}
			new_spec = ns
		}

		if new_spec == occ.spec {
			delete(new_spec, alloc)
			continue
		}

		escaped_spec, esc_ok := _escape_spec_for_quote_kind(new_spec, occ.quote_kind, alloc)
		delete(new_spec, alloc)
		if !esc_ok {
			return nil, .OOM
		}

		old_spec_c, os_err := strings.clone(occ.spec, alloc)
		if os_err != .None {
			delete(escaped_spec, alloc)
			return nil, .OOM
		}
		if _, app_err := append(&out_dyn, Text_Edit{
			byte_start = occ.inner_start,
			byte_end   = occ.inner_end,
			new_text   = escaped_spec,
			old_text   = old_spec_c,
			line       = occ.line,
			col        = occ.col,
		}); app_err != .None {
			delete(escaped_spec, alloc)
			delete(old_spec_c, alloc)
			return nil, .OOM
		}
	}

	_sort_edits_ascending(out_dyn[:])
	ok_ret = true
	if len(out_dyn) == 0 {
		delete(out_dyn)
		return nil, .None
	}
	return out_dyn[:], .None
}

// Plan incoming import rewrites in one importing file (`imp_rel`) pointing to `src_rel` -> `dst_rel`.
@(private = "file", require_results)
_plan_incoming_edits :: proc(
	rcache: ^_Resolve_Cache,
	canon_root: string,
	imp_abs: string,
	imp_rel: string,
	src_abs: string,
	src_rel: string,
	dst_abs: string,
	dst_rel: string,
	imp_text: string,
	imp_kind: workspace.File_Kind,
	alloc: mem.Allocator,
) -> (
	edits: []Text_Edit,
	err: Refactor_Error,
) {
	scratch: arena.Arena
	if a_err := arena.init(&scratch, {mode = .Growing_VM, reserve_size = 2 * mem.Megabyte}); a_err != nil {
		return nil, .OOM
	}
	defer arena.destroy(&scratch)

	specs := _extract_file_specifiers(&scratch, imp_abs, imp_text, imp_kind)
	if len(specs) == 0 {
		return nil, .None
	}

	pr := _get_resolver_for_file(rcache, imp_abs)
	imp_dir_rel := _rel_dirname(imp_rel)

	out_dyn, o_err := make([dynamic]Text_Edit, 0, 8, alloc)
	if o_err != .None {
		return nil, .OOM
	}
	ok_ret := false
	defer if !ok_ret {
		_destroy_text_edits(out_dyn[:], alloc)
	}

	for occ in specs {
		if _is_virtual_or_url(occ.spec) {
			continue
		}
		base_spec, suffix := _split_spec_query(occ.spec)
		if len(base_spec) == 0 {
			continue
		}

		target_abs, found := _resolve_spec_to_abs(&scratch, pr, canon_root, imp_abs, base_spec, occ.is_css, alloc)
		if !found {
			continue
		}
		matches_src := target_abs == src_abs
		delete(target_abs, alloc)
		if !matches_src {
			continue
		}

		new_spec, rew_ok := _rewrite_spec_for_moved_target(
			&scratch,
			pr,
			canon_root,
			imp_dir_rel,
			dst_abs,
			dst_rel,
			src_rel,
			base_spec,
			suffix,
			occ.is_css,
			alloc,
		)
		if !rew_ok {
			return nil, .OOM
		}
		if new_spec == occ.spec {
			delete(new_spec, alloc)
			continue
		}

		escaped_spec, esc_ok := _escape_spec_for_quote_kind(new_spec, occ.quote_kind, alloc)
		delete(new_spec, alloc)
		if !esc_ok {
			return nil, .OOM
		}

		old_spec_c, os_err := strings.clone(occ.spec, alloc)
		if os_err != .None {
			delete(escaped_spec, alloc)
			return nil, .OOM
		}
		if _, app_err := append(&out_dyn, Text_Edit{
			byte_start = occ.inner_start,
			byte_end   = occ.inner_end,
			new_text   = escaped_spec,
			old_text   = old_spec_c,
			line       = occ.line,
			col        = occ.col,
		}); app_err != .None {
			delete(escaped_spec, alloc)
			delete(old_spec_c, alloc)
			return nil, .OOM
		}
	}

	_sort_edits_ascending(out_dyn[:])
	ok_ret = true
	if len(out_dyn) == 0 {
		delete(out_dyn)
		return nil, .None
	}
	return out_dyn[:], .None
}

// Shared target-specifier rewriter for incoming imports and non-relative self-imports:
// handles SvelteKit `$lib` (monorepo-aware via `pr.tc_dir`, M5), `tsconfig.paths` aliases
// with clean relative fallback, extension/NodeNext/barrel preservation, and B1 file-vs-dir safety.
@(private = "file", require_results)
_rewrite_spec_for_moved_target :: proc(
	scratch: ^arena.Arena,
	pr: ^_Ts_Project_Resolver,
	canon_root: string,
	from_dir_rel: string,
	dst_abs: string,
	dst_rel: string,
	src_rel: string,
	base_spec: string,
	suffix: string,
	is_css: bool,
	alloc: mem.Allocator,
) -> (
	string,
	bool,
) {
	style := _detect_ext_style(base_spec, src_rel)
	new_base := ""
	new_base_ok := false

	is_rel := _is_relative_spec(base_spec)
	is_sveltekit_lib := base_spec == "$lib" || strings.has_prefix(base_spec, "$lib/")

	if is_sveltekit_lib {
		// M5: Derive SvelteKit `<pkg_rel>/src/lib` from `pr.tc_dir` relative to `canon_root`.
		lib_prefix := "src/lib"
		lib_prefix_owned := false
		if pr != nil && len(pr.tc_dir) > 0 {
			if pkg_rel, inside, r_ok := _rel_from_canon_root(pr.tc_dir, canon_root, alloc); r_ok {
				if inside && len(pkg_rel) > 0 {
					if joined, j_err := strings.concatenate({pkg_rel, "/src/lib"}, alloc); j_err == .None {
						lib_prefix = joined
						lib_prefix_owned = true
					}
				}
				if len(pkg_rel) > 0 {
					delete(pkg_rel, alloc)
				}
			}
		}
		defer if lib_prefix_owned {
			delete(lib_prefix, alloc)
		}

		lib_prefix_slash, lps_err := strings.concatenate({lib_prefix, "/"}, alloc)
		if lps_err != .None {
			return "", false
		}
		defer delete(lib_prefix_slash, alloc)

		if strings.has_prefix(dst_rel, lib_prefix_slash) {
			formatted, f_ok := _format_target_with_style(dst_rel, style, alloc)
			if !f_ok {
				return "", false
			}
			defer delete(formatted, alloc)
			if formatted == lib_prefix {
				c, cerr := strings.clone("$lib", alloc)
				if cerr != .None {
					return "", false
				}
				new_base = c
				new_base_ok = true
			} else if strings.has_prefix(formatted, lib_prefix_slash) {
				c, cerr := strings.concatenate({"$lib/", formatted[len(lib_prefix_slash):]}, alloc)
				if cerr != .None {
					return "", false
				}
				new_base = c
				new_base_ok = true
			}
		}
	} else if !is_rel && !is_css && base_spec[0] != '/' && pr != nil && len(pr.paths) > 0 {
		if alias, has_alias, a_ok := _match_tsconfig_alias_for_dst(scratch, pr, dst_abs, dst_rel, style, base_spec, alloc); !a_ok {
			return "", false
		} else if has_alias {
			new_base = alias
			new_base_ok = true
		}
	}

	if !new_base_ok {
		formatted_target, f_ok := _format_target_with_style(dst_rel, style, alloc)
		if !f_ok {
			return "", false
		}
		defer delete(formatted_target, alloc)

		want_dot_prefix := !is_css || is_rel
		target_is_dir_barrel := style == .Barrel_Dir && _is_js_ts_index_file(dst_rel)
		rel_spec, rel_ok := _compute_posix_rel_path(from_dir_rel, formatted_target, want_dot_prefix, target_is_dir_barrel, alloc)
		if !rel_ok {
			return "", false
		}
		new_base = rel_spec
	}

	out, ns_err := strings.concatenate({new_base, suffix}, alloc)
	delete(new_base, alloc)
	if ns_err != .None {
		return "", false
	}
	return out, true
}

// M8: Escape delimiter quotes / backticks / backslashes and quote CSS unquoted `url(...)`
// when the computed destination path contains characters that would break syntax.
@(private = "file", require_results)
_escape_spec_for_quote_kind :: proc(
	spec: string,
	qk: _Spec_Quote_Kind,
	alloc: mem.Allocator,
) -> (
	string,
	bool,
) {
	switch qk {
	case .Single, .Double:
		delim := u8('\'') if qk == .Single else u8('"')
		needs := false
		for i in 0 ..< len(spec) {
			if spec[i] == delim || spec[i] == '\\' {
				needs = true
				break
			}
		}
		if !needs {
			c, err := strings.clone(spec, alloc)
			return c, err == .None
		}
		sb: strings.Builder
		strings.builder_init(&sb, alloc)
		for i in 0 ..< len(spec) {
			ch := spec[i]
			if ch == delim || ch == '\\' {
				strings.write_byte(&sb, '\\')
			}
			strings.write_byte(&sb, ch)
		}
		return strings.to_string(sb), true

	case .Backtick:
		needs := false
		for i in 0 ..< len(spec) {
			ch := spec[i]
			if ch == '`' || ch == '\\' || (ch == '$' && i + 1 < len(spec) && spec[i + 1] == '{') {
				needs = true
				break
			}
		}
		if !needs {
			c, err := strings.clone(spec, alloc)
			return c, err == .None
		}
		sb: strings.Builder
		strings.builder_init(&sb, alloc)
		for i in 0 ..< len(spec) {
			ch := spec[i]
			if ch == '`' || ch == '\\' || (ch == '$' && i + 1 < len(spec) && spec[i + 1] == '{') {
				strings.write_byte(&sb, '\\')
			}
			strings.write_byte(&sb, ch)
		}
		return strings.to_string(sb), true

	case .Css_Unquoted_Url:
		needs_quote := false
		for i in 0 ..< len(spec) {
			switch spec[i] {
			case ' ', '\t', '\n', '\r', '\'', '"', '(', ')', '\\':
				needs_quote = true
			}
			if needs_quote {
				break
			}
		}
		if !needs_quote {
			c, err := strings.clone(spec, alloc)
			return c, err == .None
		}
		sb: strings.Builder
		strings.builder_init(&sb, alloc)
		strings.write_byte(&sb, '"')
		for i in 0 ..< len(spec) {
			ch := spec[i]
			if ch == '"' || ch == '\\' {
				strings.write_byte(&sb, '\\')
			}
			strings.write_byte(&sb, ch)
		}
		strings.write_byte(&sb, '"')
		return strings.to_string(sb), true

	case .Html_Attr_Single:
		if !strings.contains_any(spec, "'&") {
			c, err := strings.clone(spec, alloc)
			return c, err == .None
		}
		sb: strings.Builder
		strings.builder_init(&sb, alloc)
		for i in 0 ..< len(spec) {
			switch spec[i] {
			case '\'':
				strings.write_string(&sb, "&#39;")
			case '&':
				strings.write_string(&sb, "&amp;")
			case:
				strings.write_byte(&sb, spec[i])
			}
		}
		return strings.to_string(sb), true

	case .Html_Attr_Double:
		if !strings.contains_any(spec, "\"&") {
			c, err := strings.clone(spec, alloc)
			return c, err == .None
		}
		sb: strings.Builder
		strings.builder_init(&sb, alloc)
		for i in 0 ..< len(spec) {
			switch spec[i] {
			case '"':
				strings.write_string(&sb, "&quot;")
			case '&':
				strings.write_string(&sb, "&amp;")
			case:
				strings.write_byte(&sb, spec[i])
			}
		}
		return strings.to_string(sb), true

	case .Html_Attr_Unquoted:
		c, err := strings.clone(spec, alloc)
		return c, err == .None
	}
	c, err := strings.clone(spec, alloc)
	return c, err == .None
}

// Resolve `base_spec` imported from `from_abs` to a canonical absolute file path on disk.
@(private = "file", require_results)
_resolve_spec_to_abs :: proc(
	scratch: ^arena.Arena,
	pr: ^_Ts_Project_Resolver,
	canon_root: string,
	from_abs: string,
	base_spec: string,
	is_css: bool,
	alloc: mem.Allocator,
) -> (
	canon_target: string,
	found: bool,
) {
	// SvelteKit `$lib` / `$lib/*`
	if base_spec == "$lib" || strings.has_prefix(base_spec, "$lib/") {
		sub := base_spec[len("$lib/"):] if strings.has_prefix(base_spec, "$lib/") else ""
		base_dir := pr.tc_dir if (pr != nil && len(pr.tc_dir) > 0) else canon_root
		lib_root := resolver.join_path(scratch, base_dir, "src/lib")
		cand := lib_root if len(sub) == 0 else resolver.join_path(scratch, lib_root, sub)
		if resolved, ok := _probe_disk_file_with_exts(scratch, cand); ok {
			return _canonicalize_abs_path(resolved, alloc)
		}
	}

	// CSS relative `@import` (supports `./`, `../`, and bare `tokens.css` relative to importer dir).
	if is_css {
		if _is_relative_spec(base_spec) || (base_spec[0] != '/' && !strings.contains(base_spec, "://")) {
			cand := resolver.join_path(scratch, os.dir(from_abs), base_spec)
			if os.exists(cand) && !os.is_directory(cand) {
				return _canonicalize_abs_path(cand, alloc)
			}
			if !strings.has_suffix(cand, ".css") {
				if cand_css, c_err := arena.alloc_concat(scratch, cand, ".css"); c_err == nil {
					if os.exists(cand_css) && !os.is_directory(cand_css) {
						return _canonicalize_abs_path(cand_css, alloc)
					}
				}
			}
		}
		return "", false
	}

	// JS/TS/Svelte/Astro module resolution via Mimir's real resolver.
	if pr != nil {
		rm := resolver.resolve_module(&pr.res, from_abs, base_spec, .ESM_Import)
		if resolver.resolved_is_found(rm) && len(rm.resolved_path) > 0 && os.exists(rm.resolved_path) {
			return _canonicalize_abs_path(rm.resolved_path, alloc)
		}

		// Manual `tsconfig.paths` fallback for `.svelte`/`.astro`/`.css` targets if resolver missed any.
		if len(pr.paths) > 0 && !_is_relative_spec(base_spec) && base_spec[0] != '/' {
			base := pr.paths_base_dir if len(pr.paths_base_dir) > 0 else pr.tc_dir
			for rule in pr.paths {
				if matched, ok := _match_star_pattern(scratch, rule.pattern, base_spec); ok {
					for tgt in rule.targets {
						mapped := _subst_star_pattern(scratch, tgt, matched)
						cand := resolver.join_path(scratch, base, mapped)
						if resolved, r_ok := _probe_disk_file_with_exts(scratch, cand); r_ok {
							return _canonicalize_abs_path(resolved, alloc)
						}
					}
				}
			}
		}

		// `baseUrl` fallback.
		if pr.has_base_url && len(pr.paths_base_dir) > 0 && !_is_relative_spec(base_spec) && base_spec[0] != '/' {
			cand := resolver.join_path(scratch, pr.paths_base_dir, base_spec)
			if resolved, r_ok := _probe_disk_file_with_exts(scratch, cand); r_ok {
				return _canonicalize_abs_path(resolved, alloc)
			}
		}
	}

	// Direct relative asset / file fallback.
	if _is_relative_spec(base_spec) {
		cand := resolver.join_path(scratch, os.dir(from_abs), base_spec)
		if resolved, ok := _probe_disk_file_with_exts(scratch, cand); ok {
			return _canonicalize_abs_path(resolved, alloc)
		}
	}

	return "", false
}

@(private = "file", require_results)
_probe_disk_file_with_exts :: proc(scratch: ^arena.Arena, base: string) -> (string, bool) {
	if os.exists(base) && !os.is_directory(base) {
		return base, true
	}
	// NodeNext `.js`/`.mjs`/`.cjs` -> `.ts`/`.tsx`/`.mts`/`.cts`/`.d.ts`/`.d.mts`/`.d.cts`
	if strings.has_suffix(base, ".js") {
		stem := base[:len(base) - 3]
		for ext in ([?]string{".ts", ".tsx", ".d.ts"}) {
			if c, e := arena.alloc_concat(scratch, stem, ext); e == nil && os.exists(c) && !os.is_directory(c) {
				return c, true
			}
		}
	} else if strings.has_suffix(base, ".mjs") {
		stem := base[:len(base) - 4]
		for ext in ([?]string{".mts", ".d.mts"}) {
			if c, e := arena.alloc_concat(scratch, stem, ext); e == nil && os.exists(c) && !os.is_directory(c) {
				return c, true
			}
		}
	} else if strings.has_suffix(base, ".cjs") {
		stem := base[:len(base) - 4]
		for ext in ([?]string{".cts", ".d.cts"}) {
			if c, e := arena.alloc_concat(scratch, stem, ext); e == nil && os.exists(c) && !os.is_directory(c) {
				return c, true
			}
		}
	}

	for ext in ([?]string{".ts", ".tsx", ".mts", ".cts", ".js", ".jsx", ".mjs", ".cjs", ".d.ts", ".d.mts", ".d.cts", ".svelte", ".astro", ".css", ".json"}) {
		if c, e := arena.alloc_concat(scratch, base, ext); e == nil && os.exists(c) && !os.is_directory(c) {
			return c, true
		}
	}
	for idx in ([?]string{"/index.ts", "/index.tsx", "/index.mts", "/index.cts", "/index.js", "/index.jsx", "/index.mjs", "/index.cjs", "/index.d.ts"}) {
		if c, e := arena.alloc_concat(scratch, base, idx); e == nil && os.exists(c) && !os.is_directory(c) {
			return c, true
		}
	}
	return "", false
}

// Reverse-match `dst_abs` against `tsconfig.paths` rules to rewrite aliases cleanly
// (e.g. `@lib/tasks` -> `@domain/tasks/core`). Returns `(alias, found, ok)`.
@(private = "file", require_results)
_match_tsconfig_alias_for_dst :: proc(
	scratch: ^arena.Arena,
	pr: ^_Ts_Project_Resolver,
	dst_abs: string,
	dst_rel: string,
	style: _Spec_Ext_Style,
	orig_base_spec: string,
	alloc: mem.Allocator,
) -> (
	alias: string,
	found: bool,
	ok: bool,
) {
	if pr == nil || len(pr.paths) == 0 {
		return "", false, true
	}

	dst_formatted_rel, f_ok := _format_target_with_style(dst_rel, style, alloc)
	if !f_ok {
		return "", false, false
	}
	defer delete(dst_formatted_rel, alloc)

	dst_formatted_abs := dst_abs
	if strings.has_suffix(dst_abs, dst_rel) {
		prefix := dst_abs[:len(dst_abs) - len(dst_rel)]
		if joined, j_err := arena.alloc_concat(scratch, prefix, dst_formatted_rel); j_err == nil {
			dst_formatted_abs = joined
		}
	}

	paths_base := pr.paths_base_dir if len(pr.paths_base_dir) > 0 else pr.tc_dir

	best_alias := ""
	best_score := -1

	for rule in pr.paths {
		if rule.pattern == "*" {
			continue
		}
		pat_star := strings.index_byte(rule.pattern, '*')
		same_rule_bonus := 0
		if _, m_orig := _match_star_pattern(scratch, rule.pattern, orig_base_spec); m_orig {
			same_rule_bonus = 1
		}

		for tgt in rule.targets {
			tgt_norm := resolver.join_path(scratch, paths_base, tgt)
			tgt_star := strings.index_byte(tgt_norm, '*')

			if pat_star < 0 && tgt_star < 0 {
				tgt_stripped := _strip_js_ts_ext(tgt_norm)
				if dst_abs == tgt_norm || dst_formatted_abs == tgt_norm || dst_formatted_abs == tgt_stripped {
					score := len(tgt_norm) * 2 + same_rule_bonus + 1000
					if score > best_score {
						best_score = score
						best_alias = rule.pattern
					}
				}
				continue
			}

			if pat_star >= 0 && tgt_star >= 0 {
				t_pre := tgt_norm[:tgt_star]
				t_suf := tgt_norm[tgt_star + 1:]

				cand_str := dst_formatted_abs
				if len(t_suf) > 0 && strings.has_suffix(dst_abs, t_suf) && !strings.has_suffix(cand_str, t_suf) {
					cand_str = dst_abs
				}
				if len(cand_str) < len(t_pre) + len(t_suf) {
					continue
				}
				if !strings.has_prefix(cand_str, t_pre) || !strings.has_suffix(cand_str, t_suf) {
					continue
				}
				captured := cand_str[len(t_pre):len(cand_str) - len(t_suf)]
				if len(captured) == 0 {
					continue
				}

				cand_alias := _subst_star_pattern(scratch, rule.pattern, captured)
				score := len(t_pre) * 2 + same_rule_bonus
				if score > best_score {
					best_score = score
					best_alias = cand_alias
				}
			}
		}
	}

	if len(best_alias) == 0 {
		return "", false, true
	}
	cloned, c_err := strings.clone(best_alias, alloc)
	if c_err != .None {
		return "", false, false
	}
	return cloned, true, true
}

@(private = "file", require_results)
_detect_ext_style :: proc "contextless" (orig_base: string, old_target_rel: string) -> _Spec_Ext_Style {
	// 1. Check barrel directory import (`old_target_rel` is `.../index.<js/ts>` and `orig_base` omits `index`).
	if _is_js_ts_index_file(old_target_rel) {
		trimmed := _trim_trailing_slash(orig_base)
		base := _path_basename(trimmed)
		base_no_ext := _strip_js_ts_ext(base)
		if base_no_ext != "index" {
			return .Barrel_Dir
		}
	}

	// 2. NodeNext `.js`/`.mjs`/`.cjs` pointing to `.ts`/`.tsx`/`.mts`/`.cts`/`.d.ts` (M7!).
	old_kind := workspace.classify_path(old_target_rel)
	if old_kind == .TS || old_kind == .TSX || old_kind == .MTS || old_kind == .CTS || old_kind == .D_TS {
		if _str_has_suffix(orig_base, ".js") ||
		   _str_has_suffix(orig_base, ".mjs") ||
		   _str_has_suffix(orig_base, ".cjs") {
			return .NodeNext_JS
		}
	}

	// 3. Explicit known extension on `orig_base`.
	if _has_known_import_ext(orig_base) {
		return .Explicit_Ext
	}

	// 4. Extensionless import.
	return .Extensionless
}

@(private = "file", require_results)
_format_target_with_style :: proc(
	new_target_rel: string,
	style: _Spec_Ext_Style,
	alloc: mem.Allocator,
) -> (
	string,
	bool,
) {
	switch style {
	case .Explicit_Ext:
		c, err := strings.clone(new_target_rel, alloc)
		return c, err == .None

	case .Barrel_Dir:
		if _is_js_ts_index_file(new_target_rel) {
			dir := _rel_dirname(new_target_rel)
			c, err := strings.clone(dir, alloc)
			return c, err == .None
		}
		stripped := _strip_js_ts_ext(new_target_rel)
		c, err := strings.clone(stripped, alloc)
		return c, err == .None

	case .NodeNext_JS:
		kind := workspace.classify_path(new_target_rel)
		#partial switch kind {
		case .TS:
			if strings.has_suffix(new_target_rel, ".ts") {
				c, err := strings.concatenate({new_target_rel[:len(new_target_rel) - 3], ".js"}, alloc)
				return c, err == .None
			}
		case .TSX:
			if strings.has_suffix(new_target_rel, ".tsx") {
				c, err := strings.concatenate({new_target_rel[:len(new_target_rel) - 4], ".js"}, alloc)
				return c, err == .None
			}
		case .MTS:
			if strings.has_suffix(new_target_rel, ".mts") {
				c, err := strings.concatenate({new_target_rel[:len(new_target_rel) - 4], ".mjs"}, alloc)
				return c, err == .None
			}
		case .CTS:
			if strings.has_suffix(new_target_rel, ".cts") {
				c, err := strings.concatenate({new_target_rel[:len(new_target_rel) - 4], ".cjs"}, alloc)
				return c, err == .None
			}
		case .D_TS:
			if strings.has_suffix(new_target_rel, ".d.ts") {
				c, err := strings.concatenate({new_target_rel[:len(new_target_rel) - 5], ".js"}, alloc)
				return c, err == .None
			}
			if strings.has_suffix(new_target_rel, ".d.mts") {
				c, err := strings.concatenate({new_target_rel[:len(new_target_rel) - 6], ".mjs"}, alloc)
				return c, err == .None
			}
			if strings.has_suffix(new_target_rel, ".d.cts") {
				c, err := strings.concatenate({new_target_rel[:len(new_target_rel) - 6], ".cjs"}, alloc)
				return c, err == .None
			}
		}
		c, err := strings.clone(new_target_rel, alloc)
		return c, err == .None

	case .Extensionless:
		stripped := _strip_js_ts_ext(new_target_rel)
		c, err := strings.clone(stripped, alloc)
		return c, err == .None
	}
	c, err := strings.clone(new_target_rel, alloc)
	return c, err == .None
}

@(private = "file", require_results)
_is_js_ts_index_file :: proc "contextless" (rel: string) -> bool {
	base := _path_basename(rel)
	switch base {
	case "index.ts", "index.tsx", "index.mts", "index.cts",
	     "index.js", "index.jsx", "index.mjs", "index.cjs",
	     "index.d.ts", "index.d.mts", "index.d.cts":
		return true
	}
	return false
}

@(private = "file", require_results)
_has_known_import_ext :: proc "contextless" (spec: string) -> bool {
	for ext in ([?]string{
		".d.ts", ".d.mts", ".d.cts",
		".ts", ".tsx", ".mts", ".cts",
		".js", ".jsx", ".mjs", ".cjs",
		".svelte", ".astro", ".css", ".json", ".svg", ".png", ".jpg", ".webp",
	}) {
		if _str_has_suffix(spec, ext) {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_strip_js_ts_ext :: proc "contextless" (path: string) -> string {
	for ext in ([?]string{".d.ts", ".d.mts", ".d.cts", ".tsx", ".mts", ".cts", ".jsx", ".mjs", ".cjs", ".ts", ".js"}) {
		if _str_has_suffix(path, ext) && len(path) > len(ext) {
			return path[:len(path) - len(ext)]
		}
	}
	return path
}

// Compute POSIX relative specifier from `from_dir_rel` ("" for project root) to `target_rel`.
// B1: When `!target_is_dir_barrel`, the final segment of `target_rel` is a file stem and is
// NEVER consumed as a shared directory segment (`src/utils/helper.ts` -> `src/utils.ts` is
// ALWAYS `'../utils'`, never `'.'`!).
@(private = "file", require_results)
_compute_posix_rel_path :: proc(
	from_dir_rel: string,
	target_rel: string,
	ensure_dot_prefix: bool,
	target_is_dir_barrel: bool,
	alloc: mem.Allocator,
) -> (
	string,
	bool,
) {
	from_segs, f_err := make([dynamic]string, 0, 8, alloc)
	if f_err != .None {
		return "", false
	}
	defer delete(from_segs)

	tgt_segs, t_err := make([dynamic]string, 0, 8, alloc)
	if t_err != .None {
		return "", false
	}
	defer delete(tgt_segs)

	if !_split_path_segments(from_dir_rel, &from_segs) || !_split_path_segments(target_rel, &tgt_segs) {
		return "", false
	}

	tgt_dir_seg_count := len(tgt_segs) if target_is_dir_barrel else max(len(tgt_segs) - 1, 0)
	common := 0
	min_len := min(len(from_segs), tgt_dir_seg_count)
	for common < min_len && from_segs[common] == tgt_segs[common] {
		common += 1
	}

	ups := len(from_segs) - common
	sb: strings.Builder
	strings.builder_init(&sb, alloc)

	if ups == 0 {
		if common == len(tgt_segs) {
			strings.write_byte(&sb, '.')
			return strings.to_string(sb), true
		}
		if ensure_dot_prefix {
			strings.write_string(&sb, "./")
		}
		for i in common ..< len(tgt_segs) {
			if i > common {
				strings.write_byte(&sb, '/')
			}
			strings.write_string(&sb, tgt_segs[i])
		}
		return strings.to_string(sb), true
	}

	for u in 0 ..< ups {
		if u > 0 {
			strings.write_byte(&sb, '/')
		}
		strings.write_string(&sb, "..")
	}
	for i in common ..< len(tgt_segs) {
		strings.write_byte(&sb, '/')
		strings.write_string(&sb, tgt_segs[i])
	}
	return strings.to_string(sb), true
}

@(private = "file", require_results)
_match_star_pattern :: proc(scratch: ^arena.Arena, pat: string, val: string) -> (string, bool) {
	star := strings.index_byte(pat, '*')
	if star < 0 {
		if pat == val {
			return "", true
		}
		return "", false
	}
	pre := pat[:star]
	suf := pat[star + 1:]
	if len(val) < len(pre) + len(suf) {
		return "", false
	}
	if !strings.has_prefix(val, pre) || !strings.has_suffix(val, suf) {
		return "", false
	}
	matched := val[len(pre):len(val) - len(suf)]
	owned, err := arena.alloc_string(scratch, matched)
	if err != nil {
		return matched, true
	}
	return owned, true
}

@(private = "file", require_results)
_subst_star_pattern :: proc(scratch: ^arena.Arena, tpl: string, replacement: string) -> string {
	star := strings.index_byte(tpl, '*')
	if star < 0 {
		return tpl
	}
	pre := tpl[:star]
	suf := tpl[star + 1:]
	out, err := arena.alloc_concat(scratch, pre, replacement, suf)
	if err != nil {
		return tpl
	}
	return out
}

// =============================================================================
// 6. Explicit Honesty / Caveat Warnings (Dynamic Imports, Globs, `mimir.toml`)
// =============================================================================

@(private = "file", require_results)
_collect_move_warnings :: proc(
	canon_root: string,
	src_rel: string,
	dst_rel: string,
	cfg: ^config.Config,
	db_info: ^_Map_Move_Info,
	alloc: mem.Allocator,
) -> (
	[]Refactor_Warning,
	Refactor_Error,
) {
	out, o_err := make([dynamic]Refactor_Warning, 0, 8, alloc)
	if o_err != .None {
		return nil, .OOM
	}
	ok_ret := false
	defer if !ok_ret {
		for &w in out {
			delete(w.code, alloc)
			delete(w.path, alloc)
			delete(w.message, alloc)
		}
		delete(out)
	}

	// A. `mimir.toml` explicit entries referencing `<src>`.
	if cfg != nil {
		if cfg.has_check && _config_ref_matches_rel(cfg.check.tsconfig, src_rel) {
			if !_push_warning(&out, "mimir_config_ref", "mimir.toml", 0, "check.tsconfig references moved file; update mimir.toml manually", alloc) {
				return nil, .OOM
			}
		}
		if cfg.has_fmt {
			if _config_ref_matches_rel(cfg.fmt.css_order, src_rel) {
				if !_push_warning(&out, "mimir_config_ref", "mimir.toml", 0, "fmt.css_order references moved file; update mimir.toml manually", alloc) {
					return nil, .OOM
				}
			}
			if _config_ref_matches_rel(cfg.fmt.import_order, src_rel) {
				if !_push_warning(&out, "mimir_config_ref", "mimir.toml", 0, "fmt.import_order references moved file; update mimir.toml manually", alloc) {
					return nil, .OOM
				}
			}
		}
		if cfg.has_lint {
			for ep in cfg.lint.entry_points {
				if _config_entry_matches_rel(ep, src_rel) {
					msg, m_err := strings.concatenate({"lint.entry_points entry '", ep, "' references moved file; update mimir.toml"}, alloc)
					if m_err != .None {
						return nil, .OOM
					}
					pushed := _push_warning(&out, "mimir_config_ref", "mimir.toml", 0, msg, alloc)
					delete(msg, alloc)
					if !pushed {
						return nil, .OOM
					}
				}
			}
			for pl in cfg.lint.plugins {
				if _config_ref_matches_rel(pl, src_rel) {
					msg, m_err := strings.concatenate({"lint.plugins entry '", pl, "' references moved file; update mimir.toml"}, alloc)
					if m_err != .None {
						return nil, .OOM
					}
					pushed := _push_warning(&out, "mimir_config_ref", "mimir.toml", 0, msg, alloc)
					delete(msg, alloc)
					if !pushed {
						return nil, .OOM
					}
				}
			}
		}
		for ep in cfg.map_cfg.entry_points {
			if _config_entry_matches_rel(ep, src_rel) {
				msg, m_err := strings.concatenate({"map.entry_points entry '", ep, "' references moved file; update mimir.toml"}, alloc)
				if m_err != .None {
					return nil, .OOM
				}
				pushed := _push_warning(&out, "mimir_config_ref", "mimir.toml", 0, msg, alloc)
				delete(msg, alloc)
				if !pushed {
					return nil, .OOM
				}
			}
		}
	}

	// B. Dynamic `import(expr)` / `require(expr)` caveats.
	for dr in db_info.dynamic_refs {
		msg := "dynamic require(expr) cannot be statically rewritten; verify manually" if dr.kind == "require" else "dynamic import(expr) cannot be statically rewritten; verify manually"
		if !_push_warning(&out, "dynamic_import", dr.rel_path, dr.line, msg, alloc) {
			return nil, .OOM
		}
	}

	// C. `import.meta.glob(...)` calls whose pattern matches `<src>` OR `<dst>`.
	for gf_rel in db_info.glob_files {
		gf_abs, j_err := os.join_path({canon_root, gf_rel}, alloc)
		if j_err != .None {
			return nil, .OOM
		}
		gf_bytes, r_err, _ := _read_file_bounded(gf_abs, alloc)
		if r_err != .None {
			delete(gf_abs, alloc)
			continue
		}
		g_ok := _scan_file_glob_warnings(gf_abs, gf_rel, string(gf_bytes), src_rel, dst_rel, &out, alloc)
		delete(gf_abs, alloc)
		delete(gf_bytes, alloc)
		if !g_ok {
			return nil, .OOM
		}
	}

	ok_ret = true
	if len(out) == 0 {
		delete(out)
		return nil, .None
	}
	return out[:], .None
}

@(private = "file", require_results)
_push_warning :: proc(
	out: ^[dynamic]Refactor_Warning,
	code: string,
	path: string,
	line: u32,
	message: string,
	alloc: mem.Allocator,
) -> bool {
	c1, e1 := strings.clone(code, alloc)
	c2, e2 := strings.clone(path, alloc)
	c3, e3 := strings.clone(message, alloc)
	if e1 != .None || e2 != .None || e3 != .None {
		if e1 == .None {
			delete(c1, alloc)
		}
		if e2 == .None {
			delete(c2, alloc)
		}
		if e3 == .None {
			delete(c3, alloc)
		}
		return false
	}
	if _, a_err := append(out, Refactor_Warning{
		code    = c1,
		path    = c2,
		line    = line,
		message = c3,
	}); a_err != .None {
		delete(c1, alloc)
		delete(c2, alloc)
		delete(c3, alloc)
		return false
	}
	return true
}

@(private = "file", require_results)
_strip_leading_dot_slash :: proc "contextless" (s: string) -> string {
	cur := s
	for len(cur) >= 2 && cur[0] == '.' && cur[1] == '/' {
		cur = cur[2:]
	}
	for len(cur) > 0 && cur[0] == '/' {
		cur = cur[1:]
	}
	return cur
}

@(private = "file", require_results)
_config_ref_matches_rel :: proc "contextless" (cfg_path: string, rel: string) -> bool {
	if len(cfg_path) == 0 {
		return false
	}
	return _strip_leading_dot_slash(cfg_path) == rel
}

@(private = "file", require_results)
_config_entry_matches_rel :: proc "contextless" (entry: string, rel: string) -> bool {
	if len(entry) == 0 {
		return false
	}
	norm := _strip_leading_dot_slash(entry)
	if norm == rel {
		return true
	}
	if norm != "**/*" && norm != "**" && _has_glob_meta(norm) {
		return workspace.glob_match(norm, rel)
	}
	return false
}

@(private = "file")
_Glob_Walk_Data :: struct {
	sf:      ^source.Source_File,
	gf_rel:  string,
	gf_dir:  string,
	src_rel: string,
	dst_rel: string,
	scratch: ^arena.Arena,
	out:     ^[dynamic]Refactor_Warning,
	alloc:   mem.Allocator,
	oom:     bool,
}

@(private = "file", require_results)
_scan_file_glob_warnings :: proc(
	gf_abs: string,
	gf_rel: string,
	text: string,
	src_rel: string,
	dst_rel: string,
	out: ^[dynamic]Refactor_Warning,
	alloc: mem.Allocator,
) -> bool {
	scratch: arena.Arena
	if a_err := arena.init(&scratch, {mode = .Growing_VM, reserve_size = 1 * mem.Megabyte}); a_err != nil {
		return false
	}
	defer arena.destroy(&scratch)
	salloc := arena.allocator(&scratch)

	kind := workspace.classify_path(gf_rel)
	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, gf_abs, text, _source_descriptor_for_kind(kind))
	if sf_err != nil {
		return true
	}
	_ = source.line_index_ensure(&sf, salloc)

	gdata := _Glob_Walk_Data{
		sf      = &sf,
		gf_rel  = gf_rel,
		gf_dir  = _rel_dirname(gf_rel),
		src_rel = src_rel,
		dst_rel = dst_rel,
		scratch = &scratch,
		out     = out,
		alloc   = alloc,
	}

	#partial switch kind {
	case .JS, .MJS, .CJS, .JSX, .TS, .MTS, .CTS, .TSX, .D_TS:
		pres := parser.parse(&scratch, &sf, nil, parser.Parse_Options{
			recovery_mode      = .Sync_Statements,
			skip_module_record = true,
		})
		if pres.program != nil {
			_walk_prog_for_globs(&scratch, pres.program, &gdata)
		}
	case .Svelte:
		sres := svelte.parse(&scratch, &sf, nil, svelte.SVELTE_OPTIONS_LOOSE)
		if sres.doc != nil {
			if sres.doc.module_script != nil && sres.doc.module_script.parse.program != nil {
				_walk_prog_for_globs(&scratch, sres.doc.module_script.parse.program, &gdata)
			}
			if sres.doc.instance_script != nil && sres.doc.instance_script.parse.program != nil {
				_walk_prog_for_globs(&scratch, sres.doc.instance_script.parse.program, &gdata)
			}
		}
	case .Astro:
		ares := astro.parse(&scratch, &sf, nil, astro.ASTRO_OPTIONS_LOOSE)
		if ares.doc != nil {
			if ares.doc.frontmatter != nil && ares.doc.frontmatter.program != nil {
				_walk_prog_for_globs(&scratch, ares.doc.frontmatter.program, &gdata)
			}
			// M9: Also scan `<script>` blocks in Astro for `import.meta.glob(...)`.
			for sc in ares.doc.scripts {
				if sc != nil && sc.program != nil {
					_walk_prog_for_globs(&scratch, sc.program, &gdata)
				}
			}
		}
	}

	return !gdata.oom
}

@(private = "file")
_walk_prog_for_globs :: proc(scratch: ^arena.Arena, prog: ^ast.Program, gdata: ^_Glob_Walk_Data) {
	wctx: ast.Walk_Ctx
	ast.walk_ctx_init(&wctx, arena.allocator(scratch), nil)
	defer ast.walk_ctx_destroy(&wctx)
	wctx.user_data = gdata

	v := ast.Visitor{
		enter_node = proc(wc: ^ast.Walk_Ctx, node: ast.Ast_Node) -> ast.Walk_Control {
			gd := (^_Glob_Walk_Data)(wc.user_data)
			if gd.oom {
				return .Stop
			}
			call, is_call := node.(^ast.Call_Expr)
			if !is_call || call == nil || len(call.arguments) == 0 {
				return .Continue
			}
			mem_expr, is_mem := _unwrap_ts_cast_expr(call.callee).(^ast.Static_Member_Expr)
			if !is_mem || mem_expr == nil {
				return .Continue
			}
			if _, is_meta := _unwrap_ts_cast_expr(mem_expr.object).(^ast.Import_Meta); !is_meta {
				return .Continue
			}
			if mem_expr.property.name != "glob" && mem_expr.property.name != "globEager" {
				return .Continue
			}

			arg0, ok := ast.argument_as_expr(call.arguments[0])
			if !ok {
				return .Continue
			}
			salloc := arena.allocator(gd.scratch)
			pos := make([dynamic]string, 0, 4, salloc)
			neg := make([dynamic]string, 0, 2, salloc)
			if lit, is_lit := arg0.(^ast.String_Literal); is_lit && lit != nil {
				s := string(lit.value)
				if len(s) > 0 && s[0] != '!' {
					_, _ = append(&pos, s)
				}
			} else if arr, is_arr := arg0.(^ast.Array_Expr); is_arr && arr != nil {
				for elem in arr.elements {
					if el, ok_e := ast.array_elem_as_expr(elem); ok_e {
						if el_lit, is_el_lit := el.(^ast.String_Literal); is_el_lit && el_lit != nil {
							s := string(el_lit.value)
							if len(s) > 0 {
								if s[0] == '!' {
									if len(s) > 1 {
										_, _ = append(&neg, s[1:])
									}
								} else {
									_, _ = append(&pos, s)
								}
							}
						}
					}
				}
			}
			if len(pos) == 0 {
				return .Continue
			}

			match_src := _glob_patterns_match_rel(gd.scratch, gd.gf_dir, pos[:], neg[:], gd.src_rel)
			match_dst := _glob_patterns_match_rel(gd.scratch, gd.gf_dir, pos[:], neg[:], gd.dst_rel)
			if match_src || match_dst {
				lc := source.offset_to_line_col(gd.sf, call.span.start)
				which := "source and destination" if (match_src && match_dst) else ("source" if match_src else "destination")
				msg, m_err := strings.concatenate(
					{"import.meta.glob('", pos[0], "') matches moved ", which, " path; verify glob coverage"},
					gd.alloc,
				)
				if m_err != .None {
					gd.oom = true
					return .Stop
				}
				pushed := _push_warning(gd.out, "import_meta_glob", gd.gf_rel, lc.line + 1, msg, gd.alloc)
				delete(msg, gd.alloc)
				if !pushed {
					gd.oom = true
					return .Stop
				}
			}
			return .Continue
		},
	}
	ast.walk_program(prog, &v, &wctx)
}

@(private = "file", require_results)
_unwrap_ts_cast_expr :: proc "contextless" (expr: ast.Expr) -> ast.Expr {
	cur := expr
	for _ in 0 ..< 16 {
		#partial switch e in cur {
		case ^ast.Paren_Expr:
			if e == nil {
				return cur
			}
			cur = e.expression
		case ^ast.Ts_As_Expr:
			if e == nil {
				return cur
			}
			cur = e.expression
		case ^ast.Ts_Satisfies_Expr:
			if e == nil {
				return cur
			}
			cur = e.expression
		case ^ast.Ts_Type_Assertion:
			if e == nil {
				return cur
			}
			cur = e.expression
		case ^ast.Ts_Non_Null_Expr:
			if e == nil {
				return cur
			}
			cur = e.expression
		case:
			return cur
		}
	}
	return cur
}

@(private = "file", require_results)
_glob_patterns_match_rel :: proc(
	scratch: ^arena.Arena,
	from_dir_rel: string,
	positives: []string,
	negatives: []string,
	target_rel: string,
) -> bool {
	matched := false
	for p in positives {
		norm := _resolve_glob_pattern_rel(scratch, from_dir_rel, p)
		if workspace.glob_match(norm, target_rel) {
			matched = true
			break
		}
	}
	if !matched {
		return false
	}
	for n in negatives {
		norm := _resolve_glob_pattern_rel(scratch, from_dir_rel, n)
		if workspace.glob_match(norm, target_rel) {
			return false
		}
	}
	return true
}

@(private = "file", require_results)
_resolve_glob_pattern_rel :: proc(scratch: ^arena.Arena, from_dir_rel: string, pat: string) -> string {
	if len(pat) == 0 {
		return ""
	}
	if pat[0] == '/' {
		return pat[1:]
	}
	if len(from_dir_rel) == 0 {
		return _strip_leading_dot_slash(pat)
	}
	joined := resolver.join_path(scratch, from_dir_rel, pat)
	return _strip_leading_dot_slash(joined)
}

// =============================================================================
// 7. Utility Helpers
// =============================================================================

@(private = "file", require_results)
_read_file_bounded :: proc(abs_path: string, alloc: mem.Allocator) -> (data: []u8, err: Refactor_Error, not_found: bool) {
	fi, st_err := os.stat(abs_path, alloc)
	if st_err != nil {
		return nil, .IO_Error, st_err == .Not_Exist
	}
	size := fi.size
	os.file_info_delete(fi, alloc)
	if size > MAX_REFACTOR_FILE_BYTES {
		return nil, .IO_Error, false
	}
	raw, r_err := os.read_entire_file(abs_path, alloc)
	if r_err != nil {
		return nil, .IO_Error, r_err == .Not_Exist
	}
	return raw, .None, false
}

@(private = "file")
_destroy_text_edits :: proc(edits: []Text_Edit, alloc: mem.Allocator) {
	for &e in edits {
		if len(e.new_text) > 0 {
			delete(e.new_text, alloc)
		}
		if len(e.old_text) > 0 {
			delete(e.old_text, alloc)
		}
	}
	if raw_data(edits) != nil {
		delete(edits, alloc)
	}
}

@(private = "file")
_sort_edits_ascending :: proc(edits: []Text_Edit) {
	if len(edits) <= 1 {
		return
	}
	slice.sort_by(edits, proc(a, b: Text_Edit) -> bool {
		if a.byte_start != b.byte_start {
			return a.byte_start < b.byte_start
		}
		return a.byte_end < b.byte_end
	})
}
