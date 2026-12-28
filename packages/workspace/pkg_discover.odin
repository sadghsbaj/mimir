#+vet explicit-allocators
package mimir_workspace

import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"

// Returns true iff `canon_path` equals `canon_root` or lies strictly underneath `canon_root`
// on an exact `/` path-segment boundary (rejects sibling prefix collisions like `/repo` vs `/repo-evil`).
@(require_results)
is_within_or_eq_canonical :: proc "contextless" (canon_path: string, canon_root: string) -> bool {
	p := _trim_trailing_slashes(canon_path)
	r := _trim_trailing_slashes(canon_root)
	if len(p) == 0 || len(r) == 0 {
		return false
	}
	if p == r {
		return true
	}
	if len(p) <= len(r) {
		return false
	}
	if p[:len(r)] != r {
		return false
	}
	return r == "/" || p[len(r)] == '/'
}

// Canonicalizes `rel_or_abs` relative to `project_root` (or as an absolute path) and verifies it
// resolves to an existing directory strictly within (or equal to) `realpath(project_root)`.
// Rejects empty paths, NUL bytes, `..` traversal segments, escaping symlinks, and non-directories.
// Caller owns `canon_dir` on `alloc` when `ok == true`.
@(require_results)
confine_subdir_in_root :: proc(
	project_root: string,
	rel_or_abs: string,
	alloc: mem.Allocator,
) -> (
	canon_dir: string,
	ok: bool,
) {
	if len(project_root) == 0 || len(rel_or_abs) == 0 {
		return "", false
	}
	if _pkg_has_nul(project_root) || _pkg_has_nul(rel_or_abs) {
		return "", false
	}
	if _has_dotdot_segment(rel_or_abs) {
		return "", false
	}

	canon_root, root_ok := _pkg_resolve_realpath(project_root, alloc)
	if !root_ok {
		return "", false
	}
	defer delete(canon_root, alloc)

	if !_is_existing_dir(canon_root, alloc) {
		return "", false
	}

	candidate := rel_or_abs
	owns_candidate := false
	if !_is_abs_path(rel_or_abs) {
		joined, jerr := _join_temp_path(canon_root, rel_or_abs, alloc)
		if jerr != .None {
			return "", false
		}
		candidate = joined
		owns_candidate = true
	}
	defer if owns_candidate {
		delete(candidate, alloc)
	}

	canon_cand, cand_ok := _pkg_resolve_realpath(candidate, alloc)
	if !cand_ok {
		return "", false
	}

	if !is_within_or_eq_canonical(canon_cand, canon_root) || !_is_existing_dir(canon_cand, alloc) {
		delete(canon_cand, alloc)
		return "", false
	}

	return canon_cand, true
}

// Finds the nearest ancestor directory (starting at `file_or_dir_abs` if it is a directory,
// else its parent directory) containing a regular non-symlink `package.json`, stopping strictly
// at `realpath(project_root)` inclusive.
// Respects nested `mimir.toml` boundaries: stops before escaping above a nested `mimir.toml`
// directory that has no `package.json`.
// Caller owns `pkg_root_abs` on `alloc` when `found == true`.
@(require_results)
discover_owning_package_root :: proc(
	file_or_dir_abs: string,
	project_root: string,
	alloc: mem.Allocator,
) -> (
	pkg_root_abs: string,
	found: bool,
) {
	if len(file_or_dir_abs) == 0 || len(project_root) == 0 {
		return "", false
	}
	if _pkg_has_nul(file_or_dir_abs) || _pkg_has_nul(project_root) {
		return "", false
	}
	if _has_dotdot_segment(file_or_dir_abs) {
		return "", false
	}

	canon_root, root_ok := _pkg_resolve_realpath(project_root, alloc)
	if !root_ok {
		return "", false
	}
	defer delete(canon_root, alloc)

	if !_is_existing_dir(canon_root, alloc) {
		return "", false
	}

	target_input := file_or_dir_abs
	owns_target_input := false
	if !_is_abs_path(file_or_dir_abs) {
		joined, jerr := _join_temp_path(canon_root, file_or_dir_abs, alloc)
		if jerr != .None {
			return "", false
		}
		target_input = joined
		owns_target_input = true
	}
	defer if owns_target_input {
		delete(target_input, alloc)
	}

	canon_target, target_ok := _pkg_resolve_realpath(target_input, alloc)
	if !target_ok {
		return "", false
	}
	defer delete(canon_target, alloc)

	if !is_within_or_eq_canonical(canon_target, canon_root) {
		return "", false
	}

	fi, st_err := os.stat(canon_target, alloc)
	if st_err != nil {
		return "", false
	}
	is_dir := fi.type == .Directory
	os.file_info_delete(fi, alloc)

	cur := canon_target
	if !is_dir {
		cur = _parent_dir(canon_target)
		if !is_within_or_eq_canonical(cur, canon_root) {
			return "", false
		}
	}

	for _ in 0 ..< MAX_ALLOWED_WALK_DEPTH {
		if !is_within_or_eq_canonical(cur, canon_root) {
			break
		}

		if _has_regular_file_nofollow(cur, "package.json", alloc) {
			canon_cur, cur_ok := _pkg_resolve_realpath(cur, alloc)
			if cur_ok {
				if is_within_or_eq_canonical(canon_cur, canon_root) {
					return canon_cur, true
				}
				delete(canon_cur, alloc)
			}
			return "", false
		}

		// Nested `mimir.toml` guard: do not escape above a nested subproject boundary.
		if cur != canon_root && _has_regular_file_nofollow(cur, "mimir.toml", alloc) {
			return "", false
		}

		if cur == canon_root {
			break
		}

		parent := _parent_dir(cur)
		if len(parent) == 0 || parent == cur {
			break
		}
		cur = parent
	}

	return "", false
}

// Discovers all distinct JS/TS package roots (directories containing `package.json`) owned by
// the workspace defined by `(project_root, include_globs, ignore_globs, respect_gitignore)`.
// Uses `walk_workspace` (with sound include-glob directory pruning) AND probes static non-glob
// prefixes extracted from `include_globs` so empty/config-only packages resolve as well.
// Skips any package directory at or inside a nested `mimir.toml` subproject (`cur != canon_root`).
// Returns a lexicographically sorted, deduplicated slice of canonical absolute paths.
// Caller owns each string and the returned slice on `alloc`.
@(require_results)
discover_workspace_package_roots :: proc(
	project_root: string,
	include_globs: []string,
	ignore_globs: []string,
	respect_gitignore: bool,
	alloc: mem.Allocator,
) -> (
	[]string,
	bool,
) {
	if len(project_root) == 0 || _pkg_has_nul(project_root) {
		return nil, false
	}

	canon_root, root_ok := _pkg_resolve_realpath(project_root, alloc)
	if !root_ok {
		return nil, false
	}
	defer delete(canon_root, alloc)

	if !_is_existing_dir(canon_root, alloc) {
		return nil, false
	}

	walk_res, walk_err := walk_workspace(Walk_Options{
		root_dir          = canon_root,
		include           = include_globs,
		ignore            = ignore_globs,
		respect_gitignore = respect_gitignore,
		follow_symlinks   = false,
	}, alloc)
	if walk_err != .None {
		return nil, false
	}
	defer walk_result_destroy(&walk_res)

	include_set, inc_ok := glob_set_init(include_globs, alloc)
	if !inc_ok {
		return nil, false
	}
	defer glob_set_destroy(&include_set)

	ignore_set, ign_ok := glob_set_init(ignore_globs, alloc)
	if !ign_ok {
		return nil, false
	}
	defer glob_set_destroy(&ignore_set)

	pkgs, pkgs_err := make([dynamic]string, 0, 8, alloc)
	if pkgs_err != .None {
		return nil, false
	}
	success := false
	defer if !success {
		for p in pkgs {
			delete(p, alloc)
		}
		delete(pkgs)
	}

	seen_pkgs, sp_err := make(map[string]struct{}, 8, alloc)
	if sp_err != .None {
		return nil, false
	}
	defer delete(seen_pkgs)

	// Cache parent directories already probed during walk iteration (slices into walk_res arena).
	seen_probed_dirs, sd_err := make(map[string]struct{}, 32, alloc)
	if sd_err != .None {
		return nil, false
	}
	defer delete(seen_probed_dirs)

	// 1. Map every discovered file's parent directory to its owning package root.
	for ent in walk_res.entries {
		parent := _parent_dir(ent.abs_path)
		if len(parent) == 0 {
			continue
		}
		if parent in seen_probed_dirs {
			continue
		}
		seen_probed_dirs[parent] = {}

		if pkg_root, found := discover_owning_package_root(parent, canon_root, alloc); found {
			if !_try_add_discovered_pkg(pkg_root, canon_root, &pkgs, &seen_pkgs, alloc) {
				return nil, false
			}
		}
	}

	// 2. Also probe static non-glob directory prefixes from `include_globs` (or `canon_root` when
	//    `include_globs` is empty / has a root-level wildcard pattern) so empty/config-only packages resolve.
	if len(include_set.entries) == 0 {
		if pkg_root, found := discover_owning_package_root(canon_root, canon_root, alloc); found {
			if !_try_add_discovered_pkg(pkg_root, canon_root, &pkgs, &seen_pkgs, alloc) {
				return nil, false
			}
		}
	} else {
		for e in include_set.entries {
			prefix, pfx_ok := _extract_static_glob_prefix(e.pattern, alloc)
			if !pfx_ok {
				return nil, false
			}
			defer delete(prefix, alloc)

			if len(prefix) == 0 {
				if pkg_root, found := discover_owning_package_root(canon_root, canon_root, alloc); found {
					if !_try_add_discovered_pkg(pkg_root, canon_root, &pkgs, &seen_pkgs, alloc) {
						return nil, false
					}
				}
				continue
			}

			if !_probe_static_prefix_for_pkg(prefix, canon_root, &ignore_set, &pkgs, &seen_pkgs, alloc) {
				return nil, false
			}
		}
	}

	if len(pkgs) > 1 {
		slice.sort(pkgs[:])
	}

	success = true
	return pkgs[:], true
}

// Rebases a `project_root`-relative path (e.g. `"apps/desktop/frontend/src/a.test.ts"`)
// into a `pkg_root`-relative path (`"src/a.test.ts"`). Handles `pkg_root == project_root`
// cleanly (`"src/a.test.ts"` -> `"src/a.test.ts"`).
// Rejects empty paths, NUL bytes, absolute `rel_path`, `..` traversal, and paths outside `pkg_root`.
// Caller owns `pkg_rel` on `alloc` when `ok == true`.
@(require_results)
rebase_rel_path_to_pkg :: proc(
	project_root: string,
	pkg_root: string,
	rel_path: string,
	alloc: mem.Allocator,
) -> (
	pkg_rel: string,
	ok: bool,
) {
	if len(project_root) == 0 || len(pkg_root) == 0 || len(rel_path) == 0 {
		return "", false
	}
	if _pkg_has_nul(project_root) || _pkg_has_nul(pkg_root) || _pkg_has_nul(rel_path) {
		return "", false
	}
	if _is_abs_path(rel_path) || _has_dotdot_segment(rel_path) {
		return "", false
	}

	// Prefer canonical realpaths when both roots exist on disk (handles symlinks & macOS /var -> /private/var);
	// otherwise fall back cleanly to normalized POSIX lexical paths.
	norm_root: string
	norm_pkg: string
	rp_root, rr_ok := _pkg_resolve_realpath(project_root, alloc)
	rp_pkg, rp_ok := _pkg_resolve_realpath(pkg_root, alloc)
	if rr_ok && rp_ok {
		norm_root = rp_root
		norm_pkg = rp_pkg
	} else {
		if rr_ok {
			delete(rp_root, alloc)
		}
		if rp_ok {
			delete(rp_pkg, alloc)
		}
		clean_r, cr_ok := _clean_posix_path(project_root, alloc)
		if !cr_ok {
			return "", false
		}
		clean_p, cp_ok := _clean_posix_path(pkg_root, alloc)
		if !cp_ok {
			delete(clean_r, alloc)
			return "", false
		}
		norm_root = clean_r
		norm_pkg = clean_p
	}
	defer delete(norm_root, alloc)
	defer delete(norm_pkg, alloc)

	if !is_within_or_eq_canonical(norm_pkg, norm_root) {
		return "", false
	}

	norm_rel, nr_ok := _normalize_rel_path(rel_path, alloc)
	if !nr_ok {
		return "", false
	}
	defer delete(norm_rel, alloc)

	if len(norm_rel) == 0 {
		return "", false
	}

	if norm_pkg == norm_root {
		cloned, cerr := strings.clone(norm_rel, alloc)
		return cloned, cerr == .None
	}

	pkg_prefix := norm_pkg[1:] if norm_root == "/" else norm_pkg[len(norm_root) + 1:]
	if len(pkg_prefix) == 0 {
		cloned, cerr := strings.clone(norm_rel, alloc)
		return cloned, cerr == .None
	}

	if norm_rel == pkg_prefix {
		cloned, cerr := strings.clone(".", alloc)
		return cloned, cerr == .None
	}

	if len(norm_rel) <= len(pkg_prefix) + 1 ||
		!strings.has_prefix(norm_rel, pkg_prefix) ||
		norm_rel[len(pkg_prefix)] != '/' {
		return "", false
	}

	rebased := norm_rel[len(pkg_prefix) + 1:]
	cloned, cerr := strings.clone(rebased, alloc)
	return cloned, cerr == .None
}

// =============================================================================
// Internal Helpers
// =============================================================================

@(private = "package", require_results)
_pkg_has_nul :: proc "contextless" (s: string) -> bool {
	for i in 0 ..< len(s) {
		if s[i] == 0 {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_trim_trailing_slashes :: proc "contextless" (s: string) -> string {
	end := len(s)
	for end > 1 && s[end - 1] == '/' {
		end -= 1
	}
	return s[:end]
}

@(private = "file", require_results)
_is_abs_path :: proc "contextless" (p: string) -> bool {
	if len(p) == 0 {
		return false
	}
	if p[0] == '/' || p[0] == '\\' {
		return true
	}
	if len(p) >= 2 && ((p[0] >= 'A' && p[0] <= 'Z') || (p[0] >= 'a' && p[0] <= 'z')) && p[1] == ':' {
		return true
	}
	return false
}

@(private = "file", require_results)
_has_dotdot_segment :: proc "contextless" (p: string) -> bool {
	n := len(p)
	seg_start := 0
	for i := 0; i <= n; i += 1 {
		if i == n || p[i] == '/' || p[i] == '\\' {
			if i - seg_start == 2 && p[seg_start] == '.' && p[seg_start + 1] == '.' {
				return true
			}
			seg_start = i + 1
		}
	}
	return false
}

@(private = "file", require_results)
_parent_dir :: proc "contextless" (p: string) -> string {
	trimmed := _trim_trailing_slashes(p)
	if len(trimmed) == 0 || trimmed == "/" {
		return ""
	}
	for i := len(trimmed) - 1; i >= 0; i -= 1 {
		if trimmed[i] == '/' {
			if i == 0 {
				return "/"
			}
			return trimmed[:i]
		}
	}
	return ""
}

@(private = "file", require_results)
_is_existing_dir :: proc(path: string, alloc: mem.Allocator) -> bool {
	fi, err := os.stat(path, alloc)
	if err != nil {
		return false
	}
	is_dir := fi.type == .Directory
	os.file_info_delete(fi, alloc)
	return is_dir
}

@(private = "file", require_results)
_has_regular_file_nofollow :: proc(dir: string, filename: string, alloc: mem.Allocator) -> bool {
	full, jerr := _join_temp_path(dir, filename, alloc)
	if jerr != .None {
		return false
	}
	defer delete(full, alloc)

	fi, st_err := os.stat_do_not_follow_links(full, alloc)
	if st_err != nil {
		return false
	}
	is_reg := fi.type == .Regular
	os.file_info_delete(fi, alloc)
	return is_reg
}

// Returns true iff `pkg_dir` is strictly inside `canon_root` and either `pkg_dir` itself or any
// intermediate ancestor strictly inside `canon_root` contains a regular `mimir.toml` file.
@(private = "file", require_results)
_is_inside_nested_mimir_project :: proc(pkg_dir: string, canon_root: string, alloc: mem.Allocator) -> bool {
	cur := pkg_dir
	for _ in 0 ..< MAX_ALLOWED_WALK_DEPTH {
		if len(cur) == 0 || cur == canon_root || !is_within_or_eq_canonical(cur, canon_root) {
			return false
		}
		if _has_regular_file_nofollow(cur, "mimir.toml", alloc) {
			return true
		}
		parent := _parent_dir(cur)
		if len(parent) == 0 || parent == cur {
			break
		}
		cur = parent
	}
	return false
}

// Takes ownership of `pkg_root` (either stores in `pkgs` or frees it). Returns false only on OOM.
@(private = "file", require_results)
_try_add_discovered_pkg :: proc(
	pkg_root: string,
	canon_root: string,
	pkgs: ^[dynamic]string,
	seen_pkgs: ^map[string]struct{},
	alloc: mem.Allocator,
) -> bool {
	if pkg_root in seen_pkgs^ {
		delete(pkg_root, alloc)
		return true
	}
	if _is_inside_nested_mimir_project(pkg_root, canon_root, alloc) {
		delete(pkg_root, alloc)
		return true
	}
	if _, app_err := append(pkgs, pkg_root); app_err != .None {
		delete(pkg_root, alloc)
		return false
	}
	seen_pkgs^[pkg_root] = {}
	return true
}

@(private = "file", require_results)
_segment_has_glob_meta :: proc "contextless" (seg: string) -> bool {
	for i in 0 ..< len(seg) {
		c := seg[i]
		if c == '*' || c == '?' || c == '[' || c == ']' || c == '\\' {
			return true
		}
	}
	return false
}

// Extracts the longest static (non-glob) leading directory prefix from a brace-expanded pattern.
// E.g. `"apps/desktop/frontend/src/**"` -> `"apps/desktop/frontend/src"`, `"**/*.ts"` -> `""`.
@(private = "file", require_results)
_extract_static_glob_prefix :: proc(pattern: string, alloc: mem.Allocator) -> (string, bool) {
	buf, berr := make([dynamic]u8, 0, len(pattern), alloc)
	if berr != .None {
		return "", false
	}
	pos := 0
	for {
		seg, next_pos, ok := _next_segment(pattern, pos)
		if !ok {
			break
		}
		if seg == "**" || seg == ".." || _segment_has_glob_meta(seg) {
			break
		}
		if len(buf) > 0 {
			if _, aerr := append(&buf, '/'); aerr != .None {
				delete(buf)
				return "", false
			}
		}
		if _, aerr := append(&buf, seg); aerr != .None {
			delete(buf)
			return "", false
		}
		pos = next_pos
	}
	return string(buf[:]), true
}

@(private = "file", require_results)
_probe_static_prefix_for_pkg :: proc(
	prefix: string,
	canon_root: string,
	ignore_set: ^Glob_Set,
	pkgs: ^[dynamic]string,
	seen_pkgs: ^map[string]struct{},
	alloc: mem.Allocator,
) -> bool {
	cur := prefix
	for len(cur) > 0 {
		if glob_set_can_prune_dir(ignore_set, cur) {
			return true
		}

		// Try as an existing confined directory first.
		if canon_sub, sub_ok := confine_subdir_in_root(canon_root, cur, alloc); sub_ok {
			pkg_root, found := discover_owning_package_root(canon_sub, canon_root, alloc)
			delete(canon_sub, alloc)
			if found {
				return _try_add_discovered_pkg(pkg_root, canon_root, pkgs, seen_pkgs, alloc)
			}
			return true
		}

		// Check whether `cur` exists on disk (e.g. a regular file or an escaping symlink).
		probe_abs, jerr := _join_temp_path(canon_root, cur, alloc)
		if jerr != .None {
			return false
		}
		fi, lstat_err := os.stat_do_not_follow_links(probe_abs, alloc)
		if lstat_err == nil {
			ftype := fi.type
			os.file_info_delete(fi, alloc)
			if ftype == .Regular {
				pkg_root, found := discover_owning_package_root(probe_abs, canon_root, alloc)
				delete(probe_abs, alloc)
				if found {
					return _try_add_discovered_pkg(pkg_root, canon_root, pkgs, seen_pkgs, alloc)
				}
				return true
			}
			// Existing non-directory/symlink that failed confinement (e.g. escaping symlink): stop!
			delete(probe_abs, alloc)
			return true
		}
		delete(probe_abs, alloc)

		// `cur` does not exist yet (e.g. `apps/desktop/frontend/src/**` before `src/` is created);
		// peel one trailing segment and re-check the parent prefix.
		last_slash := -1
		for i := len(cur) - 1; i >= 0; i -= 1 {
			if cur[i] == '/' {
				last_slash = i
				break
			}
		}
		if last_slash < 0 {
			break
		}
		cur = cur[:last_slash]
	}
	return true
}

@(private = "file", require_results)
_clean_posix_path :: proc(raw: string, alloc: mem.Allocator) -> (string, bool) {
	if len(raw) == 0 {
		return "", false
	}
	buf, berr := make([dynamic]u8, 0, len(raw), alloc)
	if berr != .None {
		return "", false
	}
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
		if _, aerr := append(&buf, ch); aerr != .None {
			delete(buf)
			return "", false
		}
	}
	for len(buf) > 1 && buf[len(buf) - 1] == '/' {
		pop(&buf)
	}
	return string(buf[:]), true
}

@(private = "file", require_results)
_normalize_rel_path :: proc(raw: string, alloc: mem.Allocator) -> (string, bool) {
	buf, berr := make([dynamic]u8, 0, len(raw), alloc)
	if berr != .None {
		return "", false
	}
	n := len(raw)
	seg_start := 0
	for i := 0; i <= n; i += 1 {
		if i == n || raw[i] == '/' || raw[i] == '\\' {
			seg := raw[seg_start:i]
			seg_start = i + 1
			if len(seg) == 0 || seg == "." {
				continue
			}
			if seg == ".." {
				delete(buf)
				return "", false
			}
			if len(buf) > 0 {
				if _, aerr := append(&buf, '/'); aerr != .None {
					delete(buf)
					return "", false
				}
			}
			if _, aerr := append(&buf, ..transmute([]u8)seg); aerr != .None {
				delete(buf)
				return "", false
			}
		}
	}
	return string(buf[:]), true
}
