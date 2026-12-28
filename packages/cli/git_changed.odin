#+vet explicit-allocators
package mimir_cli

import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "mimir:arena"
import config "../config"
import workspace "../workspace"

// Escalation trigger returned by `_collect_git_changed_files` when incremental scoping is unsafe.
@(private = "package")
_Git_Changed_Escalation_Reason :: enum u8 {
	None = 0,
	Config_Or_Manifest,
	Deleted_Or_Renamed,
}

// Caller-configurable options for git changed-file collection and safety escalation.
@(private = "package")
_Git_Changed_Options :: struct {
	has_base:                       bool,
	base_ref:                       string,
	extra_escalation_files:         []string, // caller-supplied project-relative paths forcing full-run escalation
	escalate_on_test_configs:       bool,     // also escalate on test/bundler configs, lockfiles, .env*, and test.setup_files
	skip_workspace_include:         bool,     // when true, skip cfg.workspace.include filtering (still honors workspace.ignore)
	preserve_changed_on_escalation: bool,     // when true, keep filtered (non-ignored, existing) changed paths in out_changed_rels on escalation
}

// Outcome of `_collect_git_changed_files`.
@(private = "package")
_Git_Changed_Result :: struct {
	changed_files:     int, // non-ignored included existing files, or total seen in-root files when escalated
	escalated:         bool,
	escalation_reason: _Git_Changed_Escalation_Reason,
}

// Collect git-changed files (staged, unstaged, untracked, and optionally `<base_ref>...HEAD`)
// confined symlink-safely to `cfg.project_root`.
//
// Populates `out_changed_rels` with deduplicated, workspace-filtered, existing project-relative
// paths allocated in `scope_arena`. When safety escalation triggers (config/manifest/test-config
// edit or deleted/renamed workspace file), sets `res.escalated = true` and leaves `out_changed_rels`
// empty so the caller runs a full-workspace pass.
@(private = "package", require_results)
_collect_git_changed_files :: proc(
	cfg: ^config.Config,
	opts: _Git_Changed_Options,
	scope_arena: ^arena.Arena,
	out_changed_rels: ^[dynamic]string,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> (
	res: _Git_Changed_Result,
	code: Exit_Code,
) {
	// 1. Verify git repo and obtain repository top-level directory.
	top_state, top_stdout, top_stderr, top_err := os.process_exec(os.Process_Desc{
		working_dir = cfg.project_root,
		command     = []string{"git", "rev-parse", "--show-toplevel"},
	}, allocator)
	defer delete(top_stdout, allocator)
	defer delete(top_stderr, allocator)

	if top_err != nil {
		_write_err_line(io_ctx.stderr, "error: failed to execute 'git': ", os.error_string(top_err))
		return {}, .IO_Error
	}
	if !top_state.exited || top_state.exit_code != 0 {
		_write_err_line(io_ctx.stderr, "error: '--changed' requires a git repository")
		return {}, .Usage_Or_Config
	}
	git_root := _git_trim_trailing_newlines(string(top_stdout))
	if len(git_root) == 0 {
		_write_err_line(io_ctx.stderr, "error: failed to determine git repository root")
		return {}, .IO_Error
	}

	raw_git_paths, rgp_err := make([dynamic]string, 0, 16, allocator)
	if rgp_err != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return {}, .IO_Error
	}
	defer delete(raw_git_paths)

	// 2. Collect staged, unstaged, and untracked files via `git status --porcelain=v1 -z -uall`.
	st_state, st_stdout, st_stderr, st_err := os.process_exec(os.Process_Desc{
		working_dir = cfg.project_root,
		command     = []string{"git", "status", "--porcelain=v1", "-z", "-uall"},
	}, allocator)
	defer delete(st_stdout, allocator)
	defer delete(st_stderr, allocator)

	if st_err != nil {
		_write_err_line(io_ctx.stderr, "error: failed to run 'git status': ", os.error_string(st_err))
		return {}, .IO_Error
	}
	if !st_state.exited || st_state.exit_code != 0 {
		err_msg := _git_trim_trailing_newlines(string(st_stderr))
		if len(err_msg) > 0 {
			_write_err_line(io_ctx.stderr, "error: 'git status' failed: ", err_msg)
		} else {
			_write_err_line(io_ctx.stderr, "error: 'git status' failed")
		}
		return {}, .IO_Error
	}
	if !_parse_git_status_porcelain_z(st_stdout, &raw_git_paths) {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return {}, .IO_Error
	}

	// 3. Optionally collect committed changes in `<base>...HEAD` via `git diff`.
	// Always pass `--no-relative` (immune to `git config diff.relative true` in monorepos)
	// and `--no-renames` (always emits old paths of committed renames so deletions escalate cleanly).
	diff_stdout: []u8
	diff_stderr: []u8
	defer delete(diff_stdout, allocator)
	defer delete(diff_stderr, allocator)

	if opts.has_base {
		if len(opts.base_ref) == 0 || opts.base_ref[0] == '-' {
			_write_err_line(io_ctx.stderr, "error: invalid '--base' ref '", opts.base_ref, "' (must be non-empty and not start with '-')")
			return {}, .Usage_Or_Config
		}
		diff_range, dr_err := strings.concatenate({opts.base_ref, "...HEAD"}, allocator)
		if dr_err != .None {
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return {}, .IO_Error
		}
		defer delete(diff_range, allocator)

		d_state, d_out, d_err_bytes, d_err := os.process_exec(os.Process_Desc{
			working_dir = cfg.project_root,
			command     = []string{"git", "diff", "--no-relative", "--no-renames", "--name-only", "-z", diff_range, "--"},
		}, allocator)
		diff_stdout = d_out
		diff_stderr = d_err_bytes

		if d_err != nil {
			_write_err_line(io_ctx.stderr, "error: failed to run 'git diff': ", os.error_string(d_err))
			return {}, .IO_Error
		}
		if !d_state.exited || d_state.exit_code != 0 {
			err_msg := _git_trim_trailing_newlines(string(diff_stderr))
			if len(err_msg) > 0 {
				_write_err_line(io_ctx.stderr, "error: 'git diff' failed for base '", opts.base_ref, "': ", err_msg)
			} else {
				_write_err_line(io_ctx.stderr, "error: 'git diff' failed for base '", opts.base_ref, "'")
			}
			return {}, .Usage_Or_Config
		}
		if !_parse_nul_delimited_paths(diff_stdout, &raw_git_paths) {
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return {}, .IO_Error
		}
	}

	// 4. Normalize paths into project_root, check full-workspace safety escalation, and filter.
	ignore_set, ign_ok := workspace.glob_set_init(cfg.workspace.ignore, allocator)
	if !ign_ok {
		_write_err_line(io_ctx.stderr, "error: invalid workspace ignore glob")
		return {}, .Usage_Or_Config
	}
	defer workspace.glob_set_destroy(&ignore_set)

	include_set, inc_ok := workspace.glob_set_init(cfg.workspace.include, allocator)
	if !inc_ok {
		_write_err_line(io_ctx.stderr, "error: invalid workspace include glob")
		return {}, .Usage_Or_Config
	}
	defer workspace.glob_set_destroy(&include_set)
	has_include := !opts.skip_workspace_include && len(cfg.workspace.include) > 0

	seen_all, sa_err := make(map[string]struct{}, max(16, len(raw_git_paths) * 2), allocator)
	if sa_err != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return {}, .IO_Error
	}
	defer delete(seen_all)

	for gp in raw_git_paths {
		if len(gp) == 0 {
			continue
		}
		full_path, jp_err := os.join_path({git_root, gp}, allocator)
		if jp_err != .None {
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return {}, .IO_Error
		}
		defer delete(full_path, allocator)

		rel, escaped, norm_ok := _normalize_path_within_root(full_path, cfg.project_root, cfg.project_root, allocator)
		if !norm_ok {
			_write_err_line(io_ctx.stderr, "error: failed to resolve changed path '", gp, "'")
			return {}, .IO_Error
		}
		defer if len(rel) > 0 {
			delete(rel, allocator)
		}
		if escaped || len(rel) == 0 {
			continue
		}

		if _, dup := seen_all[rel]; dup {
			continue
		}
		owned_rel, o_err := arena.alloc_string(scope_arena, rel)
		if o_err != nil {
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return {}, .IO_Error
		}
		seen_all[owned_rel] = {}

		// Safety escalation checked BEFORE include/ignore filters so config/manifest/plugin/test-config edits always escalate.
		if _is_git_changed_escalation_file(cfg, owned_rel, opts) {
			res.escalated = true
			res.escalation_reason = .Config_Or_Manifest
		}

		if workspace.glob_set_matches(&ignore_set, owned_rel, false) {
			continue
		}
		if has_include && !workspace.glob_set_matches(&include_set, owned_rel, false) {
			continue
		}

		abs_candidate, ac_err := os.join_path({cfg.project_root, owned_rel}, allocator)
		if ac_err != .None {
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return {}, .IO_Error
		}
		is_existing_file := os.is_file(abs_candidate)
		delete(abs_candidate, allocator)
		if !is_existing_file {
			// A workspace-included file was deleted or renamed away: escalate to full workspace
			// so broken importers/tests are ALWAYS caught even on a cold `.mimir/cache`.
			// When `skip_workspace_include` is enabled (e.g. `mimir test --changed`), avoid
			// spuriously escalating JS/TS tests on deletion of non-JS files outside `[workspace].include`
			// (such as `crates/foo/Cargo.toml` or `apps/android/build.gradle`).
			should_escalate_del := true
			if opts.skip_workspace_include && len(cfg.workspace.include) > 0 {
				if !workspace.glob_set_matches(&include_set, owned_rel, false) &&
				   !_is_js_ts_web_path(owned_rel) {
					should_escalate_del = false
				}
			}
			if should_escalate_del {
				res.escalated = true
				if res.escalation_reason == .None {
					res.escalation_reason = .Deleted_Or_Renamed
				}
			}
			continue
		}

		if _, a_err := append(out_changed_rels, owned_rel); a_err != .None {
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return {}, .IO_Error
		}
	}

	if res.escalated {
		res.changed_files = len(seen_all)
		if !opts.preserve_changed_on_escalation {
			clear(out_changed_rels)
		} else if len(out_changed_rels^) > 1 {
			slice.sort(out_changed_rels^[:])
		}
		return res, .Ok
	}

	res.changed_files = len(out_changed_rels)
	return res, .Ok
}

// Returns true when changing `rel_path` requires full-workspace safety escalation under `opts`.
@(private = "package", require_results)
_is_git_changed_escalation_file :: proc(
	cfg: ^config.Config,
	rel_path: string,
	opts: _Git_Changed_Options = {},
) -> bool {
	if len(rel_path) == 0 {
		return false
	}

	// Caller-supplied extra escalation files (exact normalized relative path match).
	for extra in opts.extra_escalation_files {
		if _git_cfg_rel_path_matches(extra, rel_path) {
			return true
		}
	}

	if strings.has_prefix(rel_path, ".mimir/fmt/") && strings.has_suffix(rel_path, ".toml") {
		return true
	}
	if strings.has_prefix(rel_path, ".mimir/plugins/") && strings.has_suffix(rel_path, ".odin") {
		return true
	}

	if cfg != nil {
		if cfg.has_check && _git_cfg_rel_path_matches(cfg.check.tsconfig, rel_path) {
			return true
		}
		if cfg.has_fmt {
			if _git_cfg_rel_path_matches(cfg.fmt.css_order, rel_path) ||
			   _git_cfg_rel_path_matches(cfg.fmt.import_order, rel_path) {
				return true
			}
		}
		if cfg.has_lint {
			for p in cfg.lint.plugins {
				if _git_cfg_rel_path_matches(p, rel_path) {
					return true
				}
			}
		}
		for ov in cfg.overrides {
			if !ov.has_fmt {
				continue
			}
			if ov.fmt.has_css_order && _git_cfg_rel_path_matches(ov.fmt.css_order, rel_path) {
				return true
			}
			if ov.fmt.has_import_order && _git_cfg_rel_path_matches(ov.fmt.import_order, rel_path) {
				return true
			}
		}
		if opts.escalate_on_test_configs {
			for sf in cfg.test.setup_files {
				if _git_cfg_rel_path_matches(sf, rel_path) {
					return true
				}
			}
		}
	}

	base := rel_path
	for i := len(rel_path) - 1; i >= 0; i -= 1 {
		if rel_path[i] == '/' {
			base = rel_path[i + 1:]
			break
		}
	}

	if base == "mimir.toml" || base == "package.json" {
		return true
	}
	if strings.has_prefix(base, "tsconfig") && strings.has_suffix(base, ".json") {
		return true
	}
	if strings.has_prefix(base, "jsconfig") && strings.has_suffix(base, ".json") {
		return true
	}

	if opts.escalate_on_test_configs {
		if _is_test_config_basename(base) {
			return true
		}
	}

	return false
}

@(private = "file", rodata)
_JS_TS_WEB_EXTS := [?]string{
	".js", ".mjs", ".cjs", ".jsx",
	".ts", ".mts", ".cts", ".tsx",
	".svelte", ".vue", ".astro",
	".css", ".scss", ".sass", ".less",
	".json", ".jsonc", ".html", ".htm",
}

// Returns true iff `rel_path` has a JS/TS/web-frontend file extension (used to avoid
// spuriously escalating JS tests when Rust/Android/native files change or are deleted).
@(private = "package", require_results)
_is_js_ts_web_path :: proc(rel_path: string) -> bool {
	if len(rel_path) == 0 {
		return false
	}
	for ext in _JS_TS_WEB_EXTS {
		if strings.has_suffix(rel_path, ext) {
			return true
		}
	}
	return false
}

// --- Internal Git Output & Path Helpers ---

@(private = "file", require_results)
_is_test_config_basename :: proc(base: string) -> bool {
	if len(base) == 0 {
		return false
	}
	// Test runner, bundler, and framework config files.
	if strings.has_prefix(base, "vitest.config.") ||
	   strings.has_prefix(base, "vite.config.") ||
	   strings.has_prefix(base, "vitest.workspace.") ||
	   strings.has_prefix(base, "svelte.config.") ||
	   strings.has_prefix(base, "astro.config.") ||
	   strings.has_prefix(base, "babel.config.") ||
	   base == ".babelrc" ||
	   strings.has_prefix(base, ".babelrc.") ||
	   strings.has_prefix(base, "jest.config.") {
		return true
	}
	// Package manager lockfiles.
	switch base {
	case "package-lock.json",
	     "pnpm-lock.yaml",
	     "yarn.lock",
	     "bun.lock",
	     "bun.lockb",
	     "npm-shrinkwrap.json":
		return true
	}
	// Environment files (`.env`, `.env.local`, `.env.test`, etc.).
	if strings.has_prefix(base, ".env") {
		return true
	}
	return false
}

// Parse `git status --porcelain=v1 -z` output into raw git-root-relative path slices.
// Handles rename/copy (`R`/`C`) two-path NUL entries cleanly.
@(private = "file", require_results)
_parse_git_status_porcelain_z :: proc(
	data: []u8,
	out: ^[dynamic]string,
) -> bool {
	n := len(data)
	i := 0
	for i < n {
		end := i
		for end < n && data[end] != 0 {
			end += 1
		}
		entry := data[i:end]
		i = end + 1

		if len(entry) < 4 {
			continue
		}
		x := entry[0]
		y := entry[1]
		path_str := string(entry[3:])
		if len(path_str) > 0 {
			if _, a_err := append(out, path_str); a_err != .None {
				return false
			}
		}

		// For rename ('R') or copy ('C'), git emits a second NUL-terminated original path.
		if x == 'R' || x == 'C' || y == 'R' || y == 'C' {
			if i < n {
				orig_end := i
				for orig_end < n && data[orig_end] != 0 {
					orig_end += 1
				}
				orig_path := string(data[i:orig_end])
				i = orig_end + 1
				if len(orig_path) > 0 {
					if _, a_err := append(out, orig_path); a_err != .None {
						return false
					}
				}
			}
		}
	}
	return true
}

@(private = "file", require_results)
_parse_nul_delimited_paths :: proc(
	data: []u8,
	out: ^[dynamic]string,
) -> bool {
	n := len(data)
	i := 0
	for i < n {
		end := i
		for end < n && data[end] != 0 {
			end += 1
		}
		if end > i {
			if _, a_err := append(out, string(data[i:end])); a_err != .None {
				return false
			}
		}
		i = end + 1
	}
	return true
}

@(private = "file", require_results)
_git_next_norm_path_seg :: proc "contextless" (s: string, pos: ^int) -> (seg: string, ok: bool) {
	n := len(s)
	for pos^ < n {
		for pos^ < n && (s[pos^] == '/' || s[pos^] == '\\') {
			pos^ += 1
		}
		start := pos^
		for pos^ < n && s[pos^] != '/' && s[pos^] != '\\' {
			pos^ += 1
		}
		if pos^ > start {
			part := s[start:pos^]
			if part == "." {
				continue
			}
			return part, true
		}
	}
	return "", false
}

@(private = "file", require_results)
_git_cfg_rel_path_matches :: proc "contextless" (cfg_path: string, rel_path: string) -> bool {
	if len(cfg_path) == 0 || len(rel_path) == 0 {
		return false
	}
	pa := 0
	pb := 0
	matched_any := false
	for {
		sa, oka := _git_next_norm_path_seg(cfg_path, &pa)
		sb, okb := _git_next_norm_path_seg(rel_path, &pb)
		if oka != okb {
			return false
		}
		if !oka {
			return matched_any
		}
		if sa != sb {
			return false
		}
		matched_any = true
	}
}

@(private = "file", require_results)
_git_trim_trailing_newlines :: proc "contextless" (s: string) -> string {
	end := len(s)
	for end > 0 && (s[end - 1] == '\n' || s[end - 1] == '\r') {
		end -= 1
	}
	return s[:end]
}
