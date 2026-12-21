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
// relative imports inside the moved file and all incoming imports/re-exports/CSS `@import`s
// across the workspace using AST-exact byte spans, verifying syntax in memory, and committing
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

	// 1. Strict path, symlink-escape, existence, non-overwrite, and dialect validation.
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

	// 2. Sync workspace map index so incoming edges, dynamic imports, and globs are up-to-date.
	map_opts := mimir_map.Map_Options{
		project_root = paths.canon_root,
		cfg          = opts.cfg,
		threads      = opts.threads,
	}
	if _, sync_err := mimir_map.sync_workspace(map_opts, alloc); sync_err != .None {
		res.error_detail, _ = strings.clone("failed to synchronize workspace map index", alloc)
		return res, .Map_Sync_Failed
	}

	// 3. Query synced map DB for incoming importers, unresolved CSS importers, dynamic imports, and globs.
	db_info, db_err, db_detail := _query_map_for_move(paths.canon_root, paths.src_rel, opts.cfg, alloc)
	defer _map_move_info_destroy(&db_info, alloc)
	if db_err != .None {
		res.error_detail = db_detail
		return res, db_err
	}

	// 4. Initialize tsconfig / module resolver cache for the workspace.
	resolve_arena: arena.Arena
	if a_err := arena.init(&resolve_arena, {mode = .Growing_VM, reserve_size = 2 * mem.Megabyte}); a_err != nil {
		return res, .OOM
	}
	defer arena.destroy(&resolve_arena)
	rcache := _resolve_cache_init(&resolve_arena, paths.canon_root, opts.cfg)

	// 5. Read `<src>` and compute outgoing relative import rewrites inside the moved file.
	src_bytes, r_err := _read_file_bounded(paths.src_abs, alloc)
	if r_err != .None {
		res.error_detail, _ = strings.concatenate({"failed to read source file '", paths.src_rel, "'"}, alloc)
		return res, r_err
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

	out_edits, out_err := _plan_outgoing_edits(
		&rcache,
		paths.canon_root,
		paths.src_abs,
		paths.src_rel,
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
	res.moved_new_text = moved_new_text

	if len(out_edits) > 0 {
		dst_rel_c, _ := strings.clone(paths.dst_rel, alloc)
		dst_abs_c, _ := strings.clone(paths.dst_abs, alloc)
		old_c, _ := strings.clone(res.moved_old_text, alloc)
		new_c, _ := strings.clone(res.moved_new_text, alloc)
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

	// 6. Plan incoming import rewrites across every candidate importing file.
	for imp_rel in db_info.importers {
		if imp_rel == paths.src_rel {
			continue
		}
		imp_abs, j_err := os.join_path({paths.canon_root, imp_rel}, alloc)
		if j_err != .None {
			return res, .OOM
		}
		imp_bytes, ir_err := _read_file_bounded(imp_abs, alloc)
		if ir_err != .None {
			delete(imp_abs, alloc)
			continue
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

	// 7. Collect explicit honesty caveats / warnings (dynamic imports, import.meta.glob, mimir.toml).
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

	// 8. Mandatory in-memory pre-write syntax verification (unless `--no-verify`).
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

	// 9. Dry-run returns immediately with 0 bytes written to disk.
	if opts.dry_run {
		return res, .None
	}

	// 10. Atomic multi-file commit with backup rollback on any I/O failure.
	c_err, rb_done, c_detail := commit_move_atomic(
		paths.src_abs,
		paths.dst_abs,
		res.moved_new_text,
		res.files_edited,
		alloc,
	)
	if c_err != .None {
		res.rollback_done = rb_done
		res.error_detail = c_detail
		return res, c_err
	}

	return res, .None
}

// =============================================================================
// 1. Strict Path, Symlink-Escape, Precondition & Dialect Validation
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

	canon_src, cs_ok := _canonicalize_abs_path(src_cand, alloc)
	if !cs_ok {
		_resolved_move_paths_destroy(&out, alloc)
		detail, _ = strings.concatenate({"failed to canonicalize source path '", opts.src, "'"}, alloc)
		return {}, .Path_Escape, detail
	}
	out.src_abs = canon_src

	src_rel, src_inside, sr_ok := _rel_from_canon_root(canon_src, canon_root, alloc)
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

	// Verify `<src>` exists and is a regular file (never directories).
	// Also check symlink escape: canonicalization above already followed symlinks into `canon_src`!
	src_fi, src_st_err := os.stat(canon_src, alloc)
	if src_st_err != nil {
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
	if src_ftype != .Regular {
		_resolved_move_paths_destroy(&out, alloc)
		if src_ftype == .Directory {
			detail, _ = strings.concatenate({"source path '", opts.src, "' is a directory; only regular files can be moved"}, alloc)
		} else {
			detail, _ = strings.concatenate({"source path '", opts.src, "' is not a regular file"}, alloc)
		}
		return {}, .Source_Not_Regular, detail
	}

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

// Symlink-aware absolute path canonicalizer (handles non-existent leaf/subdirs cleanly).
@(private = "file", require_results)
_canonicalize_abs_path :: proc(abs_path: string, alloc: mem.Allocator) -> (string, bool) {
	if len(abs_path) == 0 {
		return "", false
	}

	drive := ""
	rest := abs_path
	if len(rest) >= 2 && rest[1] == ':' {
		drive = rest[:2]
		rest = rest[2:]
	}
	has_leading_slash := len(rest) > 0 && (rest[0] == '/' || rest[0] == '\\')

	pending, p_err := make([dynamic]string, 0, 16, alloc)
	if p_err != .None {
		return "", false
	}
	defer delete(pending)

	if !_split_path_segments(rest, &pending) {
		return "", false
	}

	resolved_segs, r_err := make([dynamic]string, 0, 16, alloc)
	if r_err != .None {
		return "", false
	}
	defer delete(resolved_segs)

	owned_bufs, o_err := make([dynamic]string, 0, 4, alloc)
	if o_err != .None {
		return "", false
	}
	defer {
		for s in owned_bufs {
			delete(s, alloc)
		}
		delete(owned_bufs)
	}

	hops := 0
	for len(pending) > 0 {
		seg := pending[0]
		ordered_remove(&pending, 0)
		if len(seg) == 0 || seg == "." {
			continue
		}
		if seg == ".." {
			if len(resolved_segs) > 0 {
				pop(&resolved_segs)
			}
			continue
		}

		if _, a_err := append(&resolved_segs, seg); a_err != .None {
			return "", false
		}

		cand, j_ok := _join_canon_path(drive, has_leading_slash, resolved_segs[:], alloc)
		if !j_ok {
			return "", false
		}
		if fi, st_err := os.stat_do_not_follow_links(cand, alloc); st_err == nil {
			is_link := fi.type == .Symlink
			os.file_info_delete(fi, alloc)
			if is_link {
				hops += 1
				if hops > MAX_SYMLINK_HOPS {
					delete(cand, alloc)
					return "", false
				}
				link_target, rl_err := os.read_link(cand, alloc)
				delete(cand, alloc)
				if rl_err != nil {
					return "", false
				}
				if _, ob_err := append(&owned_bufs, link_target); ob_err != .None {
					delete(link_target, alloc)
					return "", false
				}
				pop(&resolved_segs)

				link_rest := link_target
				if os.is_absolute_path(link_target) {
					clear(&resolved_segs)
					if len(link_target) >= 2 && link_target[1] == ':' {
						drive = link_target[:2]
						link_rest = link_target[2:]
					}
					has_leading_slash = len(link_rest) > 0 && (link_rest[0] == '/' || link_rest[0] == '\\')
				}

				link_segs, ls_err := make([dynamic]string, 0, 8, alloc)
				if ls_err != .None {
					return "", false
				}
				defer delete(link_segs)
				if !_split_path_segments(link_rest, &link_segs) {
					return "", false
				}
				for idx := len(link_segs) - 1; idx >= 0; idx -= 1 {
					if !inject_at(&pending, 0, link_segs[idx]) {
						return "", false
					}
				}
				continue
			}
		}
		delete(cand, alloc)
	}

	return _join_canon_path(drive, has_leading_slash, resolved_segs[:], alloc)
}

@(private = "file", require_results)
_split_path_segments :: proc(path: string, out: ^[dynamic]string) -> bool {
	start := 0
	for i := 0; i <= len(path); i += 1 {
		if i == len(path) || path[i] == '/' || path[i] == '\\' {
			if i > start {
				if _, err := append(out, path[start:i]); err != .None {
					return false
				}
			}
			start = i + 1
		}
	}
	return true
}

@(private = "file", require_results)
_join_canon_path :: proc(drive: string, leading_slash: bool, segs: []string, alloc: mem.Allocator) -> (string, bool) {
	sb: strings.Builder
	strings.builder_init(&sb, alloc)
	if len(drive) > 0 {
		strings.write_string(&sb, drive)
	}
	if leading_slash {
		strings.write_byte(&sb, '/')
	}
	for s, i in segs {
		if i > 0 {
			strings.write_byte(&sb, '/')
		}
		strings.write_string(&sb, s)
	}
	return strings.to_string(sb), true
}

@(private = "file", require_results)
_rel_from_canon_root :: proc(
	canon_cand: string,
	canon_root: string,
	alloc: mem.Allocator,
) -> (
	rel: string,
	inside: bool,
	ok: bool,
) {
	if canon_cand == canon_root {
		return "", true, true
	}
	if len(canon_cand) > len(canon_root) && strings.has_prefix(canon_cand, canon_root) {
		if canon_root == "/" {
			cloned, c_err := strings.clone(canon_cand[1:], alloc)
			if c_err != .None {
				return "", false, false
			}
			return cloned, true, true
		}
		if canon_cand[len(canon_root)] == '/' {
			cloned, c_err := strings.clone(canon_cand[len(canon_root) + 1:], alloc)
			if c_err != .None {
				return "", false, false
			}
			return cloned, true, true
		}
	}
	return "", false, true
}

// =============================================================================
// 2. Synced `mimir_map` SQLite Query (Importers, Dynamic Imports, Globs)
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
	delete(info.importers, alloc)
	for s in info.glob_files {
		delete(s, alloc)
	}
	delete(info.glob_files, alloc)
	for r in info.dynamic_refs {
		delete(r.rel_path, alloc)
		delete(r.kind, alloc)
	}
	delete(info.dynamic_refs, alloc)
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
	cache_rel := config.DEFAULT_MAP_CACHE_DIR
	if cfg != nil && len(cfg.map_cfg.cache_dir) > 0 {
		cache_rel = cfg.map_cfg.cache_dir
	}
	db_path, j_err := os.join_path({canon_root, cache_rel, mimir_map.MAP_DB_FILENAME}, alloc)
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

	// 3. Also include files with unresolved CSS `@import` edges (e.g. bare `@import "tokens.css";`).
	if workspace.classify_path(src_rel) == .CSS {
		stmt, _, prc := sqlite.prepare(
			&db,
			"SELECT DISTINCT f.rel_path FROM edges e JOIN files f ON f.id = e.src_file_id WHERE e.kind = 'css_import' AND e.dst_file_id IS NULL ORDER BY f.rel_path;",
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

	// 4. Query files containing `import.meta.glob(...)` edges.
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

	// 5. Query dynamic `import(expr)` / `require(expr)` edges.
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

// =============================================================================
// 3. Cached `tsconfig.json` & Module Resolver Per Directory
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
	a:                  ^arena.Arena,
	canon_root:         string,
	explicit_tsconfig:  string,
	by_tc_path:         map[string]^_Ts_Project_Resolver,
	default_resolver:   ^_Ts_Project_Resolver,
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
			rc.explicit_tsconfig = cand
		}
	}
	return rc
}

@(private = "file", require_results)
_get_resolver_for_file :: proc(rc: ^_Resolve_Cache, file_abs: string) -> ^_Ts_Project_Resolver {
	tc_path := ""
	if len(rc.explicit_tsconfig) > 0 {
		tc_path = rc.explicit_tsconfig
	} else {
		tc_path = _find_nearest_tsconfig(rc.a, os.dir(file_abs), rc.canon_root)
	}

	if len(tc_path) == 0 {
		if rc.default_resolver == nil {
			pr, _ := arena.alloc_clone(rc.a, _Ts_Project_Resolver{
				tc_dir         = rc.canon_root,
				paths_base_dir = rc.canon_root,
			})
			if pr != nil {
				extra := _REFACTOR_EXTRA_EXTS
				resolver.resolver_init(&pr.res, rc.a, resolver.os_fs_hooks(), resolver.Resolve_Options{
					mode                          = .Bundler,
					base_dir                      = rc.canon_root,
					paths_base_dir                = rc.canon_root,
					extra_source_extensions       = extra[:],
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

	extra := _REFACTOR_EXTRA_EXTS
	resolver.resolver_init(&pr.res, rc.a, resolver.os_fs_hooks(), resolver.Resolve_Options{
		mode                          = .Bundler,
		base_dir                      = tc_dir,
		paths_base_dir                = pr.paths_base_dir,
		paths                         = pr.paths,
		extra_source_extensions       = extra[:],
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
_Spec_Occurrence :: struct {
	spec:        string,
	inner_start: u32,
	inner_end:   u32,
	line:        u32,
	col:         u32,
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
		}

	case .Astro:
		ares := astro.parse(scratch, &sf, nil, astro.ASTRO_OPTIONS_LOOSE)
		if ares.doc != nil {
			if ares.doc.frontmatter != nil && ares.doc.frontmatter.program != nil {
				_collect_js_program_specs(scratch, &sf, ares.doc.frontmatter.program, &out)
			}
			for sc in ares.doc.scripts {
				if sc != nil && sc.program != nil {
					_collect_js_program_specs(scratch, &sf, sc.program, &out)
				}
			}
			for sb in ares.doc.styles {
				if sb != nil && sb.stylesheet != nil {
					_collect_css_sheet_specs(&sf, sb.stylesheet, &out)
				}
			}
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

	v := ast.Visitor{
		enter_node = proc(wc: ^ast.Walk_Ctx, node: ast.Ast_Node) -> ast.Walk_Control {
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
					if lit, ok := n.source.(^ast.String_Literal); ok && lit != nil {
						_push_js_string_lit_spec(wd.sf, lit, wd.out)
					}
				}
			case ^ast.Call_Expr:
				if n != nil && len(n.arguments) > 0 {
					if id, is_id := n.callee.(^ast.Ident_Ref); is_id && id != nil && id.name == "require" {
						if arg0, ok := ast.argument_as_expr(n.arguments[0]); ok {
							if lit, is_lit := arg0.(^ast.String_Literal); is_lit && lit != nil {
								_push_js_string_lit_spec(wd.sf, lit, wd.out)
							}
						}
					}
				}
			case ^ast.Ts_Import_Type:
				if n != nil && n.source != nil {
					_push_js_string_lit_spec(wd.sf, n.source, wd.out)
				}
			}
			return .Continue
		},
	}

	ast.walk_program(prog, &v, &wctx)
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
	in_start, in_end, ok := _extract_quoted_inner_span(sf.text, lit.span)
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
		is_css      = false,
	})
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
				in_start, in_end, ok := _extract_css_url_inner_span(sf.text, it.url_span)
				if ok {
					lc := source.offset_to_line_col(sf, it.url_span.start)
					_, _ = append(out, _Spec_Occurrence{
						spec        = it.url,
						inner_start = in_start,
						inner_end   = in_end,
						line        = lc.line + 1,
						col         = lc.col_utf8 + 1,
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
_extract_quoted_inner_span :: proc "contextless" (text: string, raw_span: sp.Span) -> (u32, u32, bool) {
	s := int(raw_span.start)
	e := int(raw_span.end)
	if s < 0 || e > len(text) || e - s < 2 {
		return 0, 0, false
	}
	q := text[s]
	if (q == '"' || q == '\'') && text[e - 1] == q {
		return u32(s + 1), u32(e - 1), true
	}
	return 0, 0, false
}

// Extract inner URL byte span from CSS `@import "..."`, `@import '...'`,
// `@import url("...")`, `@import url('...')`, or `@import url(...)`.
@(private = "file", require_results)
_extract_css_url_inner_span :: proc "contextless" (text: string, url_span: sp.Span) -> (u32, u32, bool) {
	if in_s, in_e, ok := _extract_quoted_inner_span(text, url_span); ok {
		return in_s, in_e, true
	}
	s := int(url_span.start)
	e := int(url_span.end)
	if s < 0 || e > len(text) || e - s < 5 {
		return 0, 0, false
	}
	raw := text[s:e]
	if !_ascii_ieq(raw[:4], "url(") || raw[len(raw) - 1] != ')' {
		return 0, 0, false
	}

	// Skip leading whitespace after `url(`.
	i := 4
	limit := len(raw) - 1
	for i < limit && (raw[i] == ' ' || raw[i] == '\t' || raw[i] == '\n' || raw[i] == '\r') {
		i += 1
	}
	if i >= limit {
		return 0, 0, false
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
				return u32(s + str_start), u32(s + j), true
			}
			j += 1
		}
		return 0, 0, false
	}

	// Unquoted URL inside `url(...)` — trim trailing whitespace before `)`.
	end_idx := limit
	for end_idx > i && (raw[end_idx - 1] == ' ' || raw[end_idx - 1] == '\t' || raw[end_idx - 1] == '\n' || raw[end_idx - 1] == '\r') {
		end_idx -= 1
	}
	if end_idx <= i {
		return 0, 0, false
	}
	return u32(s + i), u32(s + end_idx), true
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

// Plan outgoing relative import rewrites INSIDE the moved file (`src_rel` -> `dst_rel`).
@(private = "file", require_results)
_plan_outgoing_edits :: proc(
	rcache: ^_Resolve_Cache,
	canon_root: string,
	src_abs: string,
	src_rel: string,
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

		// Outgoing rewrites ONLY apply to relative specifiers (never npm packages or tsconfig aliases).
		is_rel := _is_relative_spec(base_spec)
		is_css_bare_rel := false
		if !is_rel && occ.is_css && base_spec[0] != '/' && !strings.contains(base_spec, "://") {
			// CSS allows bare relative `@import "tokens.css";` when resolved in current directory.
			cand := resolver.join_path(&scratch, os.dir(src_abs), base_spec)
			if os.exists(cand) && !os.is_directory(cand) {
				is_css_bare_rel = true
			}
		}
		if !is_rel && !is_css_bare_rel {
			continue
		}

		target_abs, found := _resolve_spec_to_abs(&scratch, pr, canon_root, src_abs, base_spec, occ.is_css, alloc)
		if !found {
			continue
		}
		defer delete(target_abs, alloc)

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

		// If the moved file imported itself, the new target is `dst_rel`.
		new_target_rel := dst_rel if target_rel == src_rel else target_rel

		style := _detect_ext_style(base_spec, target_rel)
		formatted_target, f_ok := _format_target_with_style(new_target_rel, style, alloc)
		if !f_ok {
			return nil, .OOM
		}
		defer delete(formatted_target, alloc)

		want_dot_prefix := !occ.is_css || is_rel
		rel_spec, rel_ok := _compute_posix_rel_path(dst_dir_rel, formatted_target, want_dot_prefix, alloc)
		if !rel_ok {
			return nil, .OOM
		}
		defer delete(rel_spec, alloc)

		new_spec, ns_err := strings.concatenate({rel_spec, suffix}, alloc)
		if ns_err != .None {
			return nil, .OOM
		}
		if new_spec == occ.spec {
			delete(new_spec, alloc)
			continue
		}

		old_spec_c, os_err := strings.clone(occ.spec, alloc)
		if os_err != .None {
			delete(new_spec, alloc)
			return nil, .OOM
		}
		if _, app_err := append(&out_dyn, Text_Edit{
			byte_start = occ.inner_start,
			byte_end   = occ.inner_end,
			new_text   = new_spec,
			old_text   = old_spec_c,
			line       = occ.line,
			col        = occ.col,
		}); app_err != .None {
			delete(new_spec, alloc)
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

		style := _detect_ext_style(base_spec, src_rel)
		new_base := ""
		new_base_ok := false

		// Case 1: Original specifier used a `tsconfig.paths` alias -> try matching an updated alias for `dst_abs`,
		// else fall back cleanly to accurate relative path!
		is_rel := _is_relative_spec(base_spec)
		is_sveltekit_lib := base_spec == "$lib" || strings.has_prefix(base_spec, "$lib/")
		if is_sveltekit_lib {
			if strings.has_prefix(dst_rel, "src/lib/") {
				formatted, f_ok := _format_target_with_style(dst_rel, style, alloc)
				if !f_ok {
					return nil, .OOM
				}
				defer delete(formatted, alloc)
				if formatted == "src/lib" {
					c, cerr := strings.clone("$lib", alloc)
					if cerr != .None {
						return nil, .OOM
					}
					new_base = c
					new_base_ok = true
				} else if strings.has_prefix(formatted, "src/lib/") {
					c, cerr := strings.concatenate({"$lib/", formatted[len("src/lib/"):]}, alloc)
					if cerr != .None {
						return nil, .OOM
					}
					new_base = c
					new_base_ok = true
				}
			}
		} else if !is_rel && !occ.is_css && base_spec[0] != '/' && pr != nil && len(pr.paths) > 0 {
			if alias, has_alias, a_ok := _match_tsconfig_alias_for_dst(&scratch, pr, dst_abs, dst_rel, style, base_spec, alloc); !a_ok {
				return nil, .OOM
			} else if has_alias {
				new_base = alias
				new_base_ok = true
			}
		}

		// Case 2: Relative path (either originally relative or fallback when no alias covers `dst`).
		if !new_base_ok {
			formatted_target, f_ok := _format_target_with_style(dst_rel, style, alloc)
			if !f_ok {
				return nil, .OOM
			}
			defer delete(formatted_target, alloc)

			want_dot_prefix := !occ.is_css || is_rel
			rel_spec, rel_ok := _compute_posix_rel_path(imp_dir_rel, formatted_target, want_dot_prefix, alloc)
			if !rel_ok {
				return nil, .OOM
			}
			new_base = rel_spec
		}

		new_spec, ns_err := strings.concatenate({new_base, suffix}, alloc)
		delete(new_base, alloc)
		if ns_err != .None {
			return nil, .OOM
		}
		if new_spec == occ.spec {
			delete(new_spec, alloc)
			continue
		}

		old_spec_c, os_err := strings.clone(occ.spec, alloc)
		if os_err != .None {
			delete(new_spec, alloc)
			return nil, .OOM
		}
		if _, app_err := append(&out_dyn, Text_Edit{
			byte_start = occ.inner_start,
			byte_end   = occ.inner_end,
			new_text   = new_spec,
			old_text   = old_spec_c,
			line       = occ.line,
			col        = occ.col,
		}); app_err != .None {
			delete(new_spec, alloc)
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

	// JS/TS/Svelte/Astro module resolution via Mimir's real resolver (handles relative, NodeNext `.js`->`.ts`,
	// directory `index.*` barrels, `tsconfig.paths`, and extra extensions `.svelte`/`.astro`/`.css`).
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

	// Direct relative asset / file fallback (e.g. `./logo.svg`, `./data.json`, `./types`).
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
	// NodeNext `.js`/`.mjs`/`.cjs` -> `.ts`/`.tsx`/`.mts`/`.cts`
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

	for ext in ([?]string{".ts", ".tsx", ".mts", ".cts", ".js", ".jsx", ".mjs", ".cjs", ".d.ts", ".svelte", ".astro", ".css", ".json"}) {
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

	// Format `dst_abs` with the same extension/barrel style as the original specifier.
	dst_formatted_rel, f_ok := _format_target_with_style(dst_rel, style, alloc)
	if !f_ok {
		return "", false, false
	}
	defer delete(dst_formatted_rel, alloc)

	// Recompute formatted absolute path by replacing the trailing `dst_rel` inside `dst_abs`.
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
		// Skip catch-all `"*"` rules for alias synthesis — they aren't named path aliases.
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
				// Exact alias (no wildcard).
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

				// Match formatted destination against `t_pre + <captured> + t_suf`.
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

	// 2. NodeNext `.js`/`.mjs`/`.cjs` pointing to `.ts`/`.tsx`/`.mts`/`.cts`.
	old_kind := workspace.classify_path(old_target_rel)
	if (old_kind == .TS || old_kind == .TSX || old_kind == .MTS || old_kind == .CTS) {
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
@(private = "file", require_results)
_compute_posix_rel_path :: proc(
	from_dir_rel: string,
	target_rel: string,
	ensure_dot_prefix: bool,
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

	common := 0
	min_len := min(len(from_segs), len(tgt_segs))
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

	// B. Dynamic `import(expr)` / `require(expr)` caveats from synced map index.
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
		gf_bytes, r_err := _read_file_bounded(gf_abs, alloc)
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
	// If the entry is a glob (other than catch-all `**/*`), check if it explicitly matches `rel`.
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
			mem_expr, is_mem := call.callee.(^ast.Static_Member_Expr)
			if !is_mem || mem_expr == nil {
				return .Continue
			}
			if _, is_meta := mem_expr.object.(^ast.Import_Meta); !is_meta {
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
_read_file_bounded :: proc(abs_path: string, alloc: mem.Allocator) -> ([]u8, Refactor_Error) {
	fi, st_err := os.stat(abs_path, alloc)
	if st_err != nil {
		return nil, .IO_Error
	}
	size := fi.size
	os.file_info_delete(fi, alloc)
	if size > MAX_REFACTOR_FILE_BYTES {
		return nil, .IO_Error
	}
	data, r_err := os.read_entire_file(abs_path, alloc)
	if r_err != nil {
		return nil, .IO_Error
	}
	return data, .None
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
