#+vet explicit-allocators
package mimir_cli

import "core:io"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "mimir:diag"
import config "../config"
import workspace "../workspace"

// Compile-time embedded agent skill file descriptor.
Embedded_Skill_File :: struct {
	rel_path: string,
	content:  string,
}

// Single source of truth for Mimir's embedded agent skill files.
@(rodata)
EMBEDDED_SKILL_FILES := [12]Embedded_Skill_File{
	{
		rel_path = "SKILL.md",
		content  = #load("../../skills/mimir/SKILL.md", string),
	},
	{
		rel_path = "references/config.md",
		content  = #load("../../skills/mimir/references/config.md", string),
	},
	{
		rel_path = "references/check.md",
		content  = #load("../../skills/mimir/references/check.md", string),
	},
	{
		rel_path = "references/fmt.md",
		content  = #load("../../skills/mimir/references/fmt.md", string),
	},
	{
		rel_path = "references/lint.md",
		content  = #load("../../skills/mimir/references/lint.md", string),
	},
	{
		rel_path = "references/plugins.md",
		content  = #load("../../skills/mimir/references/plugins.md", string),
	},
	{
		rel_path = "references/map.md",
		content  = #load("../../skills/mimir/references/map.md", string),
	},
	{
		rel_path = "references/refactor.md",
		content  = #load("../../skills/mimir/references/refactor.md", string),
	},
	{
		rel_path = "references/test.md",
		content  = #load("../../skills/mimir/references/test.md", string),
	},
	{
		rel_path = "references/browser.md",
		content  = #load("../../skills/mimir/references/browser.md", string),
	},
	{
		rel_path = "references/perf.md",
		content  = #load("../../skills/mimir/references/perf.md", string),
	},
	{
		rel_path = "references/report.md",
		content  = #load("../../skills/mimir/references/report.md", string),
	},
}

// Single source of truth for the embedded Odin `dev-2026-12` agent skill files.
@(rodata)
EMBEDDED_ODIN_SKILL_FILES := [3]Embedded_Skill_File{
	{
		rel_path = "SKILL.md",
		content  = #load("../../.agents/skills/odin-modern/SKILL.md", string),
	},
	{
		rel_path = "references/dev-2026-12.md",
		content  = #load("../../.agents/skills/odin-modern/references/dev-2026-12.md", string),
	},
	{
		rel_path = "references/perf-patterns.md",
		content  = #load("../../.agents/skills/odin-modern/references/perf-patterns.md", string),
	},
}

@(private = "file")
SKILL_DIR_NAME :: "mimir"

@(private = "file")
ODIN_SKILL_DIR_NAME :: "odin-modern"

@(private = "file")
SKILL_MANIFEST_FILENAME :: ".mimir-skill-manifest"

@(private = "file")
MAX_SKILL_MANIFEST_BYTES :: 64 * 1024 // 64 KiB guard

@(private = "file")
_SKILL_USAGE :: "mimir skill [sync|status|path] [--dir <path>] [--no-odin] [--prune] [--config <path>] [--json]"

@(private = "file")
_Skill_Subcmd :: enum u8 {
	Sync   = 0,
	Status = 1,
	Path   = 2,
}

@(private = "file")
_Skill_Context :: struct {
	project_root:         string,
	resolved_base:        string,
	resolved_base_owned:  bool,
	display_base:         string,
	source:               string, // "flag" | "config" | "default"
	base_walk_root:       string,
	base_walk_root_owned: bool,
	base_walk_rel:        string,
	base_walk_rel_owned:  bool,
	cfg_packs:            []string,
	eff_packs:            [2]string,
	eff_pack_count:       int,
	has_config:           bool,
	has_skill_section:    bool,
	has_explicit_dir:     bool,
}

@(private = "file")
_Stale_Skill_Pack :: struct {
	pack_name:    string,
	base_dir:     string,
	pack_dir:     string,
	display_path: string,
	reason:       string, // "legacy_dir" | "disabled_pack"
	is_legacy:    bool,
}

@(private = "file")
_Pack_Status_Info :: struct {
	name:         string,
	status:       string, // "synced" | "outdated" | "missing" | "kept_user"
	display_path: string,
}

// Handle `mimir skill [sync|status|path] [--dir <path>] [--no-odin] [--prune] [--config <path>] [--json]`.
@(private = "package", require_results)
_cmd_skill :: proc(
	args: []string,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	subcmd := _Skill_Subcmd.Sync
	seen_subcmd := false
	explicit_dir := ""
	explicit_cfg := ""
	no_odin := false
	prune := false
	json_mode := false

	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "-h" || arg == "--help" {
			_, err := write_command_help(io_ctx.stdout, "skill")
			return .IO_Error if err != .None else .Ok
		}
		if arg == "--no-odin" {
			no_odin = true
			continue
		}
		if arg == "--prune" {
			prune = true
			continue
		}
		if arg == "--json" {
			json_mode = true
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--dir"); matched {
			if !ok {
				_write_err_line(io_ctx.stderr, "error: '--dir' requires a non-empty directory path")
				return .Usage_Or_Config
			}
			if _string_has_nul(val) {
				_write_err_line(io_ctx.stderr, "error: '--dir' path must not contain NUL bytes")
				return .Usage_Or_Config
			}
			explicit_dir = val
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--config"); matched {
			if !ok {
				_write_err_line(io_ctx.stderr, "error: '--config' requires a non-empty file path")
				return .Usage_Or_Config
			}
			if _string_has_nul(val) {
				_write_err_line(io_ctx.stderr, "error: '--config' path must not contain NUL bytes")
				return .Usage_Or_Config
			}
			explicit_cfg = val
			continue
		}
		if len(arg) > 0 && arg[0] == '-' {
			_write_err_line(io_ctx.stderr, "error: unknown flag '", arg, "' for 'skill'; run 'mimir help skill'")
			return .Usage_Or_Config
		}
		if seen_subcmd {
			_write_err_line(io_ctx.stderr, "error: unexpected argument '", arg, "' for 'skill'; usage: ", _SKILL_USAGE)
			return .Usage_Or_Config
		}
		switch arg {
		case "sync":
			subcmd = .Sync
		case "status":
			subcmd = .Status
		case "path":
			subcmd = .Path
		case:
			_write_err_line(io_ctx.stderr, "error: unknown subcommand '", arg, "' for 'skill'; usage: ", _SKILL_USAGE)
			return .Usage_Or_Config
		}
		seen_subcmd = true
	}

	// Validate subcommand-specific flag combinations.
	switch subcmd {
	case .Sync:
		if json_mode {
			_write_err_line(io_ctx.stderr, "error: '--json' is only supported with 'mimir skill status'")
			return .Usage_Or_Config
		}
	case .Status:
		if prune {
			_write_err_line(io_ctx.stderr, "error: '--prune' is only supported with 'mimir skill sync'")
			return .Usage_Or_Config
		}
	case .Path:
		if prune {
			_write_err_line(io_ctx.stderr, "error: '--prune' is not supported with 'mimir skill path'")
			return .Usage_Or_Config
		}
		if json_mode {
			_write_err_line(io_ctx.stderr, "error: '--json' is not supported with 'mimir skill path'")
			return .Usage_Or_Config
		}
		if no_odin {
			_write_err_line(io_ctx.stderr, "error: '--no-odin' is not supported with 'mimir skill path'")
			return .Usage_Or_Config
		}
	}

	// Discover or load explicit mimir.toml.
	cwd := io_ctx.cwd if len(io_ctx.cwd) > 0 else "."
	resolved_cfg, cfg_owned, cfg_res_ok := _resolve_path_from_dir(cwd, explicit_cfg, allocator)
	if !cfg_res_ok {
		_write_err_line(io_ctx.stderr, "error: failed to resolve config path")
		return .IO_Error
	}
	defer if cfg_owned {
		delete(resolved_cfg, allocator)
	}

	cfg, cfg_status := config.load_config_discover(cwd, resolved_cfg, allocator)
	defer config.config_destroy(&cfg)

	has_config := false
	switch cfg_status {
	case .Ok:
		has_config = true
	case .Not_Found:
		if len(explicit_cfg) > 0 {
			_write_err_line(io_ctx.stderr, "error: config file not found: '", explicit_cfg, "'")
			return .Usage_Or_Config
		}
		has_config = false
	case .IO_Error:
		_write_err_line(io_ctx.stderr, "error: failed to read configuration file")
		if len(cfg.diags.items) > 0 {
			_ = diag.format_bag_compact(io_ctx.stderr, &cfg.diags, &cfg.sf)
		}
		return .IO_Error
	case .Too_Large, .Invalid:
		if len(cfg.diags.items) > 0 {
			_ = diag.format_bag_compact(io_ctx.stderr, &cfg.diags, &cfg.sf)
		} else {
			_write_err_line(io_ctx.stderr, "error: invalid mimir.toml")
		}
		return .Diag_Error
	}

	// Resolve effective skill target directory and packs.
	skill_cfg := cfg.skill if has_config else config.default_skill_config()
	project_root := cfg.project_root if (has_config && len(cfg.project_root) > 0) else cwd

	ctx := _Skill_Context{
		project_root      = project_root,
		cfg_packs         = skill_cfg.packs,
		has_config        = has_config,
		has_skill_section = has_config && cfg.has_skill,
		has_explicit_dir  = len(explicit_dir) > 0,
	}

	if len(explicit_dir) > 0 {
		norm_explicit := _normalize_display_base(explicit_dir)
		resolved_base, base_owned, base_ok := _resolve_path_from_dir(cwd, norm_explicit, allocator)
		if !base_ok {
			_write_err_line(io_ctx.stderr, "error: failed to resolve skills directory")
			return .IO_Error
		}
		ctx.resolved_base = resolved_base
		ctx.resolved_base_owned = base_owned
		ctx.display_base = norm_explicit
		ctx.source = "flag"
		w_root, w_root_owned, w_rel, w_rel_owned := _compute_explicit_dir_walk_plan(
			norm_explicit,
			resolved_base,
			cwd,
			project_root,
			has_config,
			allocator,
		)
		ctx.base_walk_root = w_root
		ctx.base_walk_root_owned = w_root_owned
		ctx.base_walk_rel = w_rel
		ctx.base_walk_rel_owned = w_rel_owned
	} else {
		dir_val := skill_cfg.dir if len(skill_cfg.dir) > 0 else config.DEFAULT_SKILL_DIR
		norm_dir := _normalize_display_base(dir_val)
		resolved_base, base_owned, base_ok := _resolve_path_from_dir(project_root, norm_dir, allocator)
		if !base_ok {
			_write_err_line(io_ctx.stderr, "error: failed to resolve skills directory")
			return .IO_Error
		}
		ctx.resolved_base = resolved_base
		ctx.resolved_base_owned = base_owned
		ctx.display_base = norm_dir
		ctx.source = "config" if (has_config && cfg.has_skill) else "default"
		if _can_walk_relative_segments(ctx.display_base) {
			ctx.base_walk_root = project_root
			ctx.base_walk_rel = ctx.display_base
		}
	}
	defer {
		if ctx.resolved_base_owned {
			delete(ctx.resolved_base, allocator)
		}
		if ctx.base_walk_root_owned {
			delete(ctx.base_walk_root, allocator)
		}
		if ctx.base_walk_rel_owned {
			delete(ctx.base_walk_rel, allocator)
		}
	}

	// Build effective pack list preserving configured order while honoring `--no-odin`.
	for p in ctx.cfg_packs {
		if p != SKILL_DIR_NAME && p != ODIN_SKILL_DIR_NAME {
			continue
		}
		if p == ODIN_SKILL_DIR_NAME && no_odin {
			continue
		}
		if !_slice_contains(ctx.eff_packs[:ctx.eff_pack_count], p) && ctx.eff_pack_count < len(ctx.eff_packs) {
			ctx.eff_packs[ctx.eff_pack_count] = p
			ctx.eff_pack_count += 1
		}
	}

	switch subcmd {
	case .Path:
		if _write_str(io_ctx.stdout, ctx.display_base) != .None || _write_str(io_ctx.stdout, "\n") != .None {
			return .IO_Error
		}
		return .Ok
	case .Status:
		return _run_skill_status(&ctx, &cfg, json_mode, io_ctx, allocator)
	case .Sync:
		return _run_skill_sync(&ctx, &cfg, prune, io_ctx, allocator)
	}

	return .Usage_Or_Config
}

// --- Subcommand Runners ---

@(private = "file", require_results)
_run_skill_sync :: proc(
	ctx: ^_Skill_Context,
	cfg: ^config.Config,
	prune: bool,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	// 1. Always verify existing target base segments have no symlinks before doing any work.
	if code := _verify_base_dir_no_symlinks(ctx, io_ctx, allocator); code != .Ok {
		return code
	}

	// 2. Sync effective packs (or report 0 packs cleanly when packs = [] or skipped by --no-odin).
	if ctx.eff_pack_count == 0 {
		reason_suffix := " (skipped by --no-odin)\n" if len(ctx.cfg_packs) > 0 else " (packs = [])\n"
		if _write_str(io_ctx.stdout, "ok: synced 0 skill packs -> ") != .None ||
			_write_str(io_ctx.stdout, ctx.display_base) != .None ||
			_write_str(io_ctx.stdout, reason_suffix) != .None {
			return .IO_Error
		}
	} else {
		if code := _ensure_base_dir_no_symlinks(ctx, io_ctx, allocator); code != .Ok {
			return code
		}
		mimir_files := EMBEDDED_SKILL_FILES
		for i in 0 ..< ctx.eff_pack_count {
			pack_name := ctx.eff_packs[i]
			switch pack_name {
			case SKILL_DIR_NAME:
				if code := _sync_embedded_skill_dir(ctx.resolved_base, ctx.display_base, SKILL_DIR_NAME, mimir_files[:], io_ctx, allocator); code != .Ok {
					return code
				}
			case ODIN_SKILL_DIR_NAME:
				if code := _sync_odin_skill_if_needed(ctx.resolved_base, ctx.display_base, io_ctx, allocator); code != .Ok {
					return code
				}
			}
		}
	}

	// 3. Detect stale Mimir-managed packs (legacy `.agents/skills` + config-disabled packs).
	stale, stale_code := _collect_stale_packs(ctx, prune, io_ctx, allocator)
	defer _stale_packs_destroy(&stale, allocator)
	if stale_code != .Ok {
		return stale_code
	}

	if len(stale) > 0 {
		if !prune {
			for sp in stale {
				_write_err_line(
					io_ctx.stderr,
					"warning: stale Mimir-managed skill pack found at '",
					sp.display_path,
					"' (",
					sp.reason,
					"); run 'mimir skill sync --prune' to remove Mimir-managed files",
				)
			}
		} else {
			pruned_legacy_base := ""
			for i in 0 ..< len(stale) {
				if code := _prune_stale_pack(&stale[i], io_ctx, allocator); code != .Ok {
					return code
				}
				if stale[i].is_legacy {
					pruned_legacy_base = stale[i].base_dir
				}
			}
			if len(pruned_legacy_base) > 0 {
				_remove_dir_if_empty_no_symlink(pruned_legacy_base, allocator)
			}
		}
	}

	// 4. Warn if active skill directory overlaps [workspace].include without being ignored.
	if ctx.has_config {
		skill_rel, rel_owned, in_root := _resolve_skill_rel_for_workspace(ctx, cfg, allocator)
		defer if rel_owned {
			delete(skill_rel, allocator)
		}
		if in_root && _check_workspace_overlap(cfg, skill_rel, ctx.eff_packs[:ctx.eff_pack_count], allocator) {
			_write_err_line(
				io_ctx.stderr,
				"warning: skill dir '",
				skill_rel,
				"' is matched by [workspace].include; add '",
				skill_rel,
				"/**' to [workspace].ignore to keep lint/fmt out of skill docs",
			)
		}
	}

	return .Ok
}

@(private = "file", require_results)
_run_skill_status :: proc(
	ctx: ^_Skill_Context,
	cfg: ^config.Config,
	json_mode: bool,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	if code := _verify_base_dir_no_symlinks(ctx, io_ctx, allocator); code != .Ok {
		return code
	}

	statuses: [2]_Pack_Status_Info
	status_count := 0
	defer {
		for i in 0 ..< status_count {
			delete(statuses[i].display_path, allocator)
		}
	}

	for i in 0 ..< ctx.eff_pack_count {
		pack_name := ctx.eff_packs[i]
		info, ok := _inspect_pack_status(ctx.resolved_base, ctx.display_base, pack_name, allocator)
		if !ok {
			_write_err_line(io_ctx.stderr, "error: failed to inspect skill status for pack '", pack_name, "'")
			return .IO_Error
		}
		statuses[status_count] = info
		status_count += 1
	}

	stale, stale_code := _collect_stale_packs(ctx, false, io_ctx, allocator)
	defer _stale_packs_destroy(&stale, allocator)
	if stale_code != .Ok {
		return stale_code
	}

	overlap := false
	overlap_rel := ""
	overlap_rel_owned := false
	defer if overlap_rel_owned {
		delete(overlap_rel, allocator)
	}
	if ctx.has_config {
		rel, owned, in_root := _resolve_skill_rel_for_workspace(ctx, cfg, allocator)
		overlap_rel = rel
		overlap_rel_owned = owned
		if in_root {
			overlap = _check_workspace_overlap(cfg, overlap_rel, ctx.eff_packs[:ctx.eff_pack_count], allocator)
		}
	}

	if json_mode {
		if _write_skill_status_json(io_ctx.stdout, ctx.display_base, ctx.source, statuses[:status_count], stale[:], overlap) != .None {
			return .IO_Error
		}
		return .Ok
	}

	if _write_skill_status_text(io_ctx.stdout, ctx.display_base, ctx.source, statuses[:status_count], stale[:], overlap, overlap_rel) != .None {
		return .IO_Error
	}
	return .Ok
}

// --- Symlink Traversal Hardening Helpers ---

@(private = "file", require_results)
_can_walk_relative_segments :: proc "contextless" (rel: string) -> bool {
	n := len(rel)
	if n == 0 || rel[0] == '/' || rel[0] == '\\' {
		return false
	}
	if n >= 2 && rel[1] == ':' {
		return false
	}
	seg_start := 0
	for i := 0; i <= n; i += 1 {
		if i < n {
			b := rel[i]
			if b == 0 || b == '\\' {
				return false
			}
			if b != '/' {
				continue
			}
		}
		seg := rel[seg_start:i]
		if seg == ".." {
			return false
		}
		seg_start = i + 1
	}
	return true
}

// Verify existing directory segments from `root_dir` down `rel_path` contain no symlinks and are directories.
@(private = "file", require_results)
_verify_relative_segments_no_symlink :: proc(
	root_dir: string,
	rel_path: string,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	cur := root_dir
	cur_owned := false
	defer if cur_owned {
		delete(cur, allocator)
	}

	n := len(rel_path)
	seg_start := 0
	for i := 0; i <= n; i += 1 {
		if i < n && rel_path[i] != '/' {
			continue
		}
		seg := rel_path[seg_start:i]
		seg_start = i + 1
		if len(seg) == 0 || seg == "." {
			continue
		}

		next, j_err := os.join_path({cur, seg}, allocator)
		if j_err != .None {
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return .IO_Error
		}
		if cur_owned {
			delete(cur, allocator)
		}
		cur = next
		cur_owned = true

		fi, st_err := os.stat_do_not_follow_links(cur, allocator)
		if st_err == .Not_Exist {
			return .Ok
		}
		if st_err != nil {
			_write_err_line(io_ctx.stderr, "error: failed to stat skills directory '", cur, "': ", os.error_string(st_err))
			return .IO_Error
		}
		ftype := fi.type
		os.file_info_delete(fi, allocator)
		if ftype == .Symlink {
			_write_err_line(io_ctx.stderr, "error: refusing to traverse symlinked skills directory: '", cur, "'")
			return .IO_Error
		}
		if ftype != .Directory {
			_write_err_line(io_ctx.stderr, "error: skills path exists and is not a directory: '", cur, "'")
			return .IO_Error
		}
	}
	return .Ok
}

// Determine safe ancestor segment walk plan for an explicit `--dir` argument.
// 1. Relative without `..`: walk from `cwd`.
// 2. Absolute or `..` resolving lexically inside `project_root` (if config loaded) or `cwd`: walk below that anchor.
// 3. Relative with leading `..` stepping outside `cwd`: resolve only the leading `..` segments against `abs_cwd`
//    and walk all forward segments below that parent (never walking OS-level ancestors like `/var` or `/tmp`).
@(private = "file", require_results)
_compute_explicit_dir_walk_plan :: proc(
	explicit_dir_norm: string,
	resolved_base: string,
	cwd: string,
	project_root: string,
	has_config: bool,
	allocator: mem.Allocator,
) -> (
	walk_root: string,
	walk_root_owned: bool,
	walk_rel: string,
	walk_rel_owned: bool,
) {
	if _can_walk_relative_segments(explicit_dir_norm) {
		return cwd, false, explicit_dir_norm, false
	}

	if has_config && len(project_root) > 0 {
		if rel, ok := _lexical_rel_under(project_root, resolved_base, cwd, allocator); ok {
			return project_root, false, rel, true
		}
	}
	if len(cwd) > 0 {
		if rel, ok := _lexical_rel_under(cwd, resolved_base, cwd, allocator); ok {
			return cwd, false, rel, true
		}
	}

	// Relative `--dir` containing `..` that steps outside `project_root` / `cwd`.
	is_abs := os.is_absolute_path(explicit_dir_norm) ||
		(len(explicit_dir_norm) >= 2 && explicit_dir_norm[1] == ':') ||
		(len(explicit_dir_norm) > 0 && (explicit_dir_norm[0] == '/' || explicit_dir_norm[0] == '\\'))
	if !is_abs {
		fwd, f_err := make([dynamic]string, 0, 8, allocator)
		if f_err != .None {
			return "", false, "", false
		}
		defer delete(fwd)

		up_count := 0
		n := len(explicit_dir_norm)
		seg_start := 0
		for i := 0; i <= n; i += 1 {
			if i < n && explicit_dir_norm[i] != '/' && explicit_dir_norm[i] != '\\' {
				continue
			}
			seg := explicit_dir_norm[seg_start:i]
			seg_start = i + 1
			if len(seg) == 0 || seg == "." {
				continue
			}
			if seg == ".." {
				if len(fwd) > 0 {
					pop(&fwd)
				} else {
					up_count += 1
				}
				continue
			}
			if _, a_err := append(&fwd, seg); a_err != .None {
				return "", false, "", false
			}
		}

		if len(fwd) > 0 {
			lex_cwd, cwd_ok := _lexical_abs_clean(cwd, "", allocator)
			if cwd_ok {
				defer delete(lex_cwd, allocator)
				anchor := _normalize_display_base(lex_cwd)
				for _ in 0 ..< up_count {
					parent := os.dir(anchor)
					if len(parent) == 0 || parent == anchor {
						break
					}
					anchor = _normalize_display_base(parent)
				}
				root_clone, rc_err := strings.clone(anchor, allocator)
				if rc_err == .None {
					sb: strings.Builder
					strings.builder_init(&sb, allocator)
					for s, idx in fwd {
						if idx > 0 {
							strings.write_byte(&sb, '/')
						}
						strings.write_string(&sb, s)
					}
					rel_str := strings.to_string(sb)
					return root_clone, true, rel_str, true
				}
			}
		}
	}

	return "", false, "", false
}

// Lexically resolve `raw` against `base_dir` (or process cwd if `base_dir` is empty),
// normalizing `\` -> `/`, collapsing `.` and `..`, and stripping trailing `/` without calling `realpath`
// (never dereferences symlinks and never fails with ENOENT for nonexistent leaves).
@(private = "file", require_results)
_lexical_abs_clean :: proc(
	raw: string,
	base_dir: string,
	allocator: mem.Allocator,
) -> (
	string,
	bool,
) {
	if len(raw) == 0 {
		return "", false
	}

	is_abs_path :: proc "contextless" (p: string) -> bool {
		if len(p) == 0 {
			return false
		}
		if p[0] == '/' || p[0] == '\\' {
			return true
		}
		return len(p) >= 2 && p[1] == ':'
	}

	combined := raw
	combined_owned := false
	defer if combined_owned {
		delete(combined, allocator)
	}

	if !is_abs_path(raw) {
		anchor := base_dir
		anchor_owned := false
		if len(anchor) == 0 || !is_abs_path(anchor) {
			proc_cwd, wd_err := os.get_working_directory(allocator)
			if wd_err != nil {
				return "", false
			}
			if len(anchor) > 0 && anchor != "." {
				joined_anchor, ja_err := os.join_path({proc_cwd, anchor}, allocator)
				delete(proc_cwd, allocator)
				if ja_err != .None {
					return "", false
				}
				anchor = joined_anchor
				anchor_owned = true
			} else {
				anchor = proc_cwd
				anchor_owned = true
			}
		}
		defer if anchor_owned {
			delete(anchor, allocator)
		}

		joined, j_err := os.join_path({anchor, raw}, allocator)
		if j_err != .None {
			return "", false
		}
		combined = joined
		combined_owned = true
	}

	// Preserve POSIX leading `/` or Windows drive prefix (`C:`).
	prefix := ""
	rest := combined
	if len(rest) >= 2 && rest[1] == ':' {
		prefix = rest[:2]
		rest = rest[2:]
		if len(rest) > 0 && (rest[0] == '/' || rest[0] == '\\') {
			rest = rest[1:]
		}
	} else if len(rest) > 0 && (rest[0] == '/' || rest[0] == '\\') {
		prefix = "/"
		rest = rest[1:]
	}

	segs, s_err := make([dynamic]string, 0, 16, allocator)
	if s_err != .None {
		return "", false
	}
	defer delete(segs)

	seg_start := 0
	for i := 0; i <= len(rest); i += 1 {
		if i < len(rest) && rest[i] != '/' && rest[i] != '\\' {
			continue
		}
		seg := rest[seg_start:i]
		seg_start = i + 1
		if len(seg) == 0 || seg == "." {
			continue
		}
		if seg == ".." {
			if len(segs) > 0 {
				pop(&segs)
			}
			continue
		}
		if _, a_err := append(&segs, seg); a_err != .None {
			return "", false
		}
	}

	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	if len(prefix) > 0 {
		strings.write_string(&sb, prefix)
		if len(prefix) == 2 && prefix[1] == ':' {
			strings.write_byte(&sb, '/')
		}
	}
	for s, idx in segs {
		if idx > 0 {
			strings.write_byte(&sb, '/')
		}
		strings.write_string(&sb, s)
	}
	return strings.to_string(sb), true
}

// Compute the `/`-separated relative suffix of `target_path` strictly inside `anchor_dir` using pure lexical paths
// (never calls `realpath` on `target_path`, so symlinks along `target_path` and nonexistent leaves are preserved).
@(private = "file", require_results)
_lexical_rel_under :: proc(
	anchor_dir: string,
	target_path: string,
	cwd: string,
	allocator: mem.Allocator,
) -> (
	rel: string,
	ok: bool,
) {
	norm_anchor, na_ok := _lexical_abs_clean(anchor_dir, cwd, allocator)
	if !na_ok {
		return "", false
	}
	defer delete(norm_anchor, allocator)

	norm_target, nt_ok := _lexical_abs_clean(target_path, cwd, allocator)
	if !nt_ok {
		return "", false
	}
	defer delete(norm_target, allocator)

	if len(norm_target) <= len(norm_anchor) || !strings.has_prefix(norm_target, norm_anchor) {
		return "", false
	}
	if norm_anchor != "/" && norm_target[len(norm_anchor)] != '/' {
		return "", false
	}
	start := len(norm_anchor) if norm_anchor == "/" else len(norm_anchor) + 1
	if start >= len(norm_target) {
		return "", false
	}
	cloned, c_err := strings.clone(norm_target[start:], allocator)
	if c_err != .None {
		return "", false
	}
	return cloned, true
}

// Verify existing target base directory (and any relative ancestor segments under root) has no symlinks.
@(private = "file", require_results)
_verify_base_dir_no_symlinks :: proc(
	ctx: ^_Skill_Context,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	if len(ctx.base_walk_root) > 0 && len(ctx.base_walk_rel) > 0 {
		return _verify_relative_segments_no_symlink(ctx.base_walk_root, ctx.base_walk_rel, io_ctx, allocator)
	}

	base_stat_path := _normalize_display_base(ctx.resolved_base)
	fi, st_err := os.stat_do_not_follow_links(base_stat_path, allocator)
	if st_err == .Not_Exist {
		return .Ok
	}
	if st_err != nil {
		_write_err_line(io_ctx.stderr, "error: failed to stat skills directory '", base_stat_path, "': ", os.error_string(st_err))
		return .IO_Error
	}
	ftype := fi.type
	os.file_info_delete(fi, allocator)
	if ftype == .Symlink {
		_write_err_line(io_ctx.stderr, "error: refusing to traverse symlinked skills directory: '", base_stat_path, "'")
		return .IO_Error
	}
	if ftype != .Directory {
		_write_err_line(io_ctx.stderr, "error: skills path exists and is not a directory: '", base_stat_path, "'")
		return .IO_Error
	}
	return .Ok
}

// Create `<resolved_base>` safely segment-by-segment without following any symlinks.
@(private = "file", require_results)
_ensure_base_dir_no_symlinks :: proc(
	ctx: ^_Skill_Context,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	if len(ctx.base_walk_root) > 0 && len(ctx.base_walk_rel) > 0 {
		cur := ctx.base_walk_root
		cur_owned := false
		defer if cur_owned {
			delete(cur, allocator)
		}

		n := len(ctx.base_walk_rel)
		seg_start := 0
		for i := 0; i <= n; i += 1 {
			if i < n && ctx.base_walk_rel[i] != '/' {
				continue
			}
			seg := ctx.base_walk_rel[seg_start:i]
			seg_start = i + 1
			if len(seg) == 0 || seg == "." {
				continue
			}

			next, j_err := os.join_path({cur, seg}, allocator)
			if j_err != .None {
				_write_err_line(io_ctx.stderr, "error: out of memory")
				return .IO_Error
			}
			if cur_owned {
				delete(cur, allocator)
			}
			cur = next
			cur_owned = true

			fi, st_err := os.stat_do_not_follow_links(cur, allocator)
			if st_err == .Not_Exist {
				if mk_err := os.make_directory(cur); mk_err != nil {
					_write_err_line(io_ctx.stderr, "error: failed to create skills directory '", cur, "': ", os.error_string(mk_err))
					return .IO_Error
				}
				continue
			}
			if st_err != nil {
				_write_err_line(io_ctx.stderr, "error: failed to stat skills directory '", cur, "': ", os.error_string(st_err))
				return .IO_Error
			}
			ftype := fi.type
			os.file_info_delete(fi, allocator)
			if ftype == .Symlink {
				_write_err_line(io_ctx.stderr, "error: refusing to traverse symlinked skills directory: '", cur, "'")
				return .IO_Error
			}
			if ftype != .Directory {
				_write_err_line(io_ctx.stderr, "error: skills path exists and is not a directory: '", cur, "'")
				return .IO_Error
			}
		}
		return .Ok
	}

	base_stat_path := _normalize_display_base(ctx.resolved_base)
	fi, st_err := os.stat_do_not_follow_links(base_stat_path, allocator)
	if st_err == .Not_Exist {
		if mk_err := os.make_directory_all(base_stat_path); mk_err != nil {
			_write_err_line(io_ctx.stderr, "error: failed to create skills directory '", base_stat_path, "': ", os.error_string(mk_err))
			return .IO_Error
		}
		post_fi, post_err := os.stat_do_not_follow_links(base_stat_path, allocator)
		if post_err != nil {
			_write_err_line(io_ctx.stderr, "error: failed to stat created skills directory '", base_stat_path, "': ", os.error_string(post_err))
			return .IO_Error
		}
		ftype := post_fi.type
		os.file_info_delete(post_fi, allocator)
		if ftype != .Directory {
			_write_err_line(io_ctx.stderr, "error: skills path is not a directory: '", base_stat_path, "'")
			return .IO_Error
		}
		return .Ok
	}
	if st_err != nil {
		_write_err_line(io_ctx.stderr, "error: failed to stat skills directory '", base_stat_path, "': ", os.error_string(st_err))
		return .IO_Error
	}
	ftype := fi.type
	os.file_info_delete(fi, allocator)
	if ftype == .Symlink {
		_write_err_line(io_ctx.stderr, "error: refusing to traverse symlinked skills directory: '", base_stat_path, "'")
		return .IO_Error
	}
	if ftype != .Directory {
		_write_err_line(io_ctx.stderr, "error: skills path exists and is not a directory: '", base_stat_path, "'")
		return .IO_Error
	}
	return .Ok
}

// Create or verify every intermediate directory segment of `rel_path` (excluding filename) under `pack_dir`.
@(private = "file", require_results)
_ensure_rel_parent_dirs_no_symlink :: proc(
	pack_dir: string,
	rel_path: string,
	create_missing: bool,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> (
	exists_all: bool,
	code: Exit_Code,
) {
	last_slash := -1
	for i := len(rel_path) - 1; i >= 0; i -= 1 {
		if rel_path[i] == '/' {
			last_slash = i
			break
		}
	}
	if last_slash <= 0 {
		return true, .Ok
	}

	dir_part := rel_path[:last_slash]
	cur := pack_dir
	cur_owned := false
	defer if cur_owned {
		delete(cur, allocator)
	}

	seg_start := 0
	for i := 0; i <= len(dir_part); i += 1 {
		if i < len(dir_part) && dir_part[i] != '/' {
			continue
		}
		seg := dir_part[seg_start:i]
		seg_start = i + 1
		if len(seg) == 0 {
			continue
		}

		next, j_err := os.join_path({cur, seg}, allocator)
		if j_err != .None {
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return false, .IO_Error
		}
		if cur_owned {
			delete(cur, allocator)
		}
		cur = next
		cur_owned = true

		fi, st_err := os.stat_do_not_follow_links(cur, allocator)
		if st_err == .Not_Exist {
			if !create_missing {
				return false, .Ok
			}
			if mk_err := os.make_directory(cur); mk_err != nil {
				_write_err_line(io_ctx.stderr, "error: failed to create directory '", cur, "': ", os.error_string(mk_err))
				return false, .IO_Error
			}
			continue
		}
		if st_err != nil {
			_write_err_line(io_ctx.stderr, "error: failed to stat directory '", cur, "': ", os.error_string(st_err))
			return false, .IO_Error
		}
		ftype := fi.type
		os.file_info_delete(fi, allocator)
		if ftype == .Symlink {
			_write_err_line(io_ctx.stderr, "error: refusing to traverse symlinked directory: '", cur, "'")
			return false, .IO_Error
		}
		if ftype != .Directory {
			_write_err_line(io_ctx.stderr, "error: skill parent path is not a directory: '", cur, "'")
			return false, .IO_Error
		}
	}
	return true, .Ok
}

// Quietly verify every intermediate directory segment of `rel_path` under `pack_dir` is a real directory (no symlinks).
@(private = "file", require_results)
_check_rel_parent_dirs_regular :: proc(
	pack_dir: string,
	rel_path: string,
	allocator: mem.Allocator,
) -> bool {
	last_slash := -1
	for i := len(rel_path) - 1; i >= 0; i -= 1 {
		if rel_path[i] == '/' {
			last_slash = i
			break
		}
	}
	if last_slash <= 0 {
		return true
	}

	dir_part := rel_path[:last_slash]
	cur := pack_dir
	cur_owned := false
	defer if cur_owned {
		delete(cur, allocator)
	}

	seg_start := 0
	for i := 0; i <= len(dir_part); i += 1 {
		if i < len(dir_part) && dir_part[i] != '/' {
			continue
		}
		seg := dir_part[seg_start:i]
		seg_start = i + 1
		if len(seg) == 0 {
			continue
		}

		next, j_err := os.join_path({cur, seg}, allocator)
		if j_err != .None {
			return false
		}
		if cur_owned {
			delete(cur, allocator)
		}
		cur = next
		cur_owned = true

		fi, st_err := os.stat_do_not_follow_links(cur, allocator)
		if st_err != nil {
			return false
		}
		ftype := fi.type
		os.file_info_delete(fi, allocator)
		if ftype != .Directory {
			return false
		}
	}
	return true
}

// --- Internal Skill Sync Helpers ---

@(private = "file", require_results)
_sync_odin_skill_if_needed :: proc(
	resolved_base: string,
	base_arg: string,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	odin_files := EMBEDDED_ODIN_SKILL_FILES

	// Reject symlinked `<base_dir>/odin-modern` pack directory immediately.
	odin_dir, dir_join_err := os.join_path({resolved_base, ODIN_SKILL_DIR_NAME}, allocator)
	if dir_join_err != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	defer delete(odin_dir, allocator)

	if od_fi, od_st_err := os.stat_do_not_follow_links(odin_dir, allocator); od_st_err == nil {
		od_type := od_fi.type
		os.file_info_delete(od_fi, allocator)
		if od_type == .Symlink {
			_write_err_line(io_ctx.stderr, "error: refusing to traverse symlinked skill directory: '", odin_dir, "'")
			return .IO_Error
		}
		if od_type != .Directory {
			_write_err_line(io_ctx.stderr, "error: skill target exists and is not a directory: '", odin_dir, "'")
			return .IO_Error
		}
	} else if od_st_err != .Not_Exist {
		_write_err_line(io_ctx.stderr, "error: failed to stat skill directory '", odin_dir, "': ", os.error_string(od_st_err))
		return .IO_Error
	}

	// If `<base_dir>/odin-modern/.mimir-skill-manifest` exists as a regular file, it is
	// Mimir-managed -> sync/update it cleanly. Reject symlinked/non-regular manifests.
	odin_mf_path, mf_join_err := os.join_path({odin_dir, SKILL_MANIFEST_FILENAME}, allocator)
	if mf_join_err != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	defer delete(odin_mf_path, allocator)

	odin_managed := false
	if om_fi, om_st_err := os.stat_do_not_follow_links(odin_mf_path, allocator); om_st_err == nil {
		om_type := om_fi.type
		os.file_info_delete(om_fi, allocator)
		if om_type != .Regular {
			_write_err_line(io_ctx.stderr, "error: skill manifest is not a regular file: '", odin_mf_path, "'")
			return .IO_Error
		}
		odin_managed = true
	} else if om_st_err != .Not_Exist {
		_write_err_line(io_ctx.stderr, "error: failed to stat skill manifest: ", os.error_string(om_st_err))
		return .IO_Error
	}
	if odin_managed {
		return _sync_embedded_skill_dir(resolved_base, base_arg, ODIN_SKILL_DIR_NAME, odin_files[:], io_ctx, allocator)
	}

	// Otherwise, check if the user already has any Odin skill directory (`odin`, `odin-*`, `odin_*`).
	existing_name, has_existing, scan_ok := _find_existing_user_odin_skill(resolved_base, allocator)
	if !scan_ok {
		_write_err_line(io_ctx.stderr, "error: failed to inspect skills directory for existing Odin skills")
		return .IO_Error
	}
	if has_existing {
		defer delete(existing_name, allocator)
		display_existing, disp_ok := _format_display_target(base_arg, existing_name, allocator)
		if !disp_ok {
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return .IO_Error
		}
		defer delete(display_existing, allocator)
		if _write_kept_odin_summary(io_ctx.stdout, display_existing) != .None {
			return .IO_Error
		}
		return .Ok
	}

	// No Odin skill exists yet -> install and manifest-track `odin-modern`.
	return _sync_embedded_skill_dir(resolved_base, base_arg, ODIN_SKILL_DIR_NAME, odin_files[:], io_ctx, allocator)
}

@(private = "file", require_results)
_sync_embedded_skill_dir :: proc(
	resolved_base: string,
	base_arg: string,
	skill_dir_name: string,
	files: []Embedded_Skill_File,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	fs_target_dir, join_err := os.join_path({resolved_base, skill_dir_name}, allocator)
	if join_err != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	defer delete(fs_target_dir, allocator)

	display_target, disp_ok := _format_display_target(base_arg, skill_dir_name, allocator)
	if !disp_ok {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	defer delete(display_target, allocator)

	// 1. Ensure <base_dir>/<skill_dir_name> exists and is a real directory (never a symlink).
	if td_fi, td_err := os.stat_do_not_follow_links(fs_target_dir, allocator); td_err == nil {
		td_type := td_fi.type
		os.file_info_delete(td_fi, allocator)
		if td_type == .Symlink {
			_write_err_line(io_ctx.stderr, "error: refusing to write into symlinked skill directory: '", fs_target_dir, "'")
			return .IO_Error
		}
		if td_type != .Directory {
			_write_err_line(io_ctx.stderr, "error: skill target exists and is not a directory: '", fs_target_dir, "'")
			return .IO_Error
		}
	} else if td_err == .Not_Exist {
		if mk_err := os.make_directory(fs_target_dir); mk_err != nil {
			_write_err_line(io_ctx.stderr, "error: failed to create skill directory '", fs_target_dir, "': ", os.error_string(mk_err))
			return .IO_Error
		}
	} else {
		_write_err_line(io_ctx.stderr, "error: failed to stat skill directory '", fs_target_dir, "': ", os.error_string(td_err))
		return .IO_Error
	}

	// 2. Read previous manifest (if present) without following symlinks.
	manifest_path, mf_join_err := os.join_path({fs_target_dir, SKILL_MANIFEST_FILENAME}, allocator)
	if mf_join_err != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	defer delete(manifest_path, allocator)

	prev_manifest: []u8
	has_prev_manifest := false
	defer if has_prev_manifest {
		delete(prev_manifest, allocator)
	}

	mf_fi, mf_stat_err := os.stat_do_not_follow_links(manifest_path, allocator)
	if mf_stat_err == nil {
		mf_type := mf_fi.type
		mf_size := mf_fi.size
		os.file_info_delete(mf_fi, allocator)
		if mf_type != .Regular {
			_write_err_line(io_ctx.stderr, "error: skill manifest is not a regular file: '", manifest_path, "'")
			return .IO_Error
		}
		if mf_size > MAX_SKILL_MANIFEST_BYTES {
			_write_err_line(io_ctx.stderr, "error: skill manifest exceeds 64 KiB limit: '", manifest_path, "'")
			return .IO_Error
		}
		data, read_err := os.read_entire_file(manifest_path, allocator)
		if read_err != nil {
			_write_err_line(io_ctx.stderr, "error: failed to read skill manifest: ", os.error_string(read_err))
			return .IO_Error
		}
		prev_manifest = data
		has_prev_manifest = true
	} else if mf_stat_err != .Not_Exist {
		_write_err_line(io_ctx.stderr, "error: failed to stat skill manifest: ", os.error_string(mf_stat_err))
		return .IO_Error
	}

	// 3. Preflight symlink/type safety for all embedded files before writing anything.
	for i in 0 ..< len(files) {
		ef := files[i]
		if !_is_safe_skill_rel_path(ef.rel_path) {
			_write_err_line(io_ctx.stderr, "error: internal invalid embedded skill path: '", ef.rel_path, "'")
			return .IO_Error
		}
		parents_exist, p_code := _ensure_rel_parent_dirs_no_symlink(fs_target_dir, ef.rel_path, false, io_ctx, allocator)
		if p_code != .Ok {
			return p_code
		}
		if !parents_exist {
			continue
		}
		dst_path, dst_ok := _join_skill_rel_path(fs_target_dir, ef.rel_path, allocator)
		if !dst_ok {
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return .IO_Error
		}
		fi, st_err := os.stat_do_not_follow_links(dst_path, allocator)
		if st_err == nil {
			ftype := fi.type
			os.file_info_delete(fi, allocator)
			if ftype != .Regular {
				_write_err_line(io_ctx.stderr, "error: skill file path is not a regular file: '", dst_path, "'")
				delete(dst_path, allocator)
				return .IO_Error
			}
		} else if st_err != .Not_Exist {
			delete(dst_path, allocator)
			_write_err_line(io_ctx.stderr, "error: failed to stat skill file: ", os.error_string(st_err))
			return .IO_Error
		}
		delete(dst_path, allocator)
	}

	// 4. Sync embedded skill files (idempotent: skip rewriting unchanged files; never follow symlinks).
	written := 0
	unchanged := 0
	removed := 0

	for i in 0 ..< len(files) {
		ef := files[i]
		if _, p_code := _ensure_rel_parent_dirs_no_symlink(fs_target_dir, ef.rel_path, true, io_ctx, allocator); p_code != .Ok {
			return p_code
		}

		dst_path, dst_ok := _join_skill_rel_path(fs_target_dir, ef.rel_path, allocator)
		if !dst_ok {
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return .IO_Error
		}

		needs_write := true
		fi, st_err := os.stat_do_not_follow_links(dst_path, allocator)
		if st_err == nil {
			ftype := fi.type
			fsize := fi.size
			os.file_info_delete(fi, allocator)
			if ftype != .Regular {
				_write_err_line(io_ctx.stderr, "error: skill file path is not a regular file: '", dst_path, "'")
				delete(dst_path, allocator)
				return .IO_Error
			}
			if fsize == i64(len(ef.content)) {
				existing, r_err := os.read_entire_file(dst_path, allocator)
				if r_err != nil {
					delete(dst_path, allocator)
					_write_err_line(io_ctx.stderr, "error: failed to read existing skill file: ", os.error_string(r_err))
					return .IO_Error
				}
				if string(existing) == ef.content {
					needs_write = false
				}
				delete(existing, allocator)
			}
		} else if st_err != .Not_Exist {
			delete(dst_path, allocator)
			_write_err_line(io_ctx.stderr, "error: failed to stat skill file: ", os.error_string(st_err))
			return .IO_Error
		}

		if needs_write {
			if w_err := os.write_entire_file(dst_path, ef.content); w_err != nil {
				delete(dst_path, allocator)
				_write_err_line(io_ctx.stderr, "error: failed to write skill file '", ef.rel_path, "': ", os.error_string(w_err))
				return .IO_Error
			}
			written += 1
		} else {
			unchanged += 1
		}
		delete(dst_path, allocator)
	}

	// 4. Remove ONLY previously managed files listed in previous manifest that are no longer embedded.
	//    Strictly reject any unsafe/traversal manifest entry or symlink parent; NEVER delete untracked user files.
	if has_prev_manifest {
		raw := string(prev_manifest)
		pos := 0
		for pos < len(raw) {
			line_start := pos
			for pos < len(raw) && raw[pos] != '\n' {
				pos += 1
			}
			line_end := pos
			if pos < len(raw) && raw[pos] == '\n' {
				pos += 1
			}
			if line_end > line_start && raw[line_end - 1] == '\r' {
				line_end -= 1
			}
			entry := raw[line_start:line_end]
			if len(entry) == 0 {
				continue
			}
			if !_is_safe_skill_rel_path(entry) {
				continue
			}
			if _is_embedded_skill_file(entry, files) {
				continue
			}

			parents_exist, p_code := _ensure_rel_parent_dirs_no_symlink(fs_target_dir, entry, false, io_ctx, allocator)
			if p_code != .Ok {
				return p_code
			}
			if !parents_exist {
				continue
			}

			stale_path, sp_ok := _join_skill_rel_path(fs_target_dir, entry, allocator)
			if !sp_ok {
				_write_err_line(io_ctx.stderr, "error: out of memory")
				return .IO_Error
			}

			s_fi, s_err := os.stat_do_not_follow_links(stale_path, allocator)
			if s_err == nil {
				stype := s_fi.type
				os.file_info_delete(s_fi, allocator)
				if stype == .Regular {
					rm_err := os.remove(stale_path)
					if rm_err == nil {
						removed += 1
					} else if rm_err != .Not_Exist {
						delete(stale_path, allocator)
						_write_err_line(io_ctx.stderr, "error: failed to remove stale skill file '", entry, "': ", os.error_string(rm_err))
						return .IO_Error
					}
				}
			} else if s_err != .Not_Exist {
				delete(stale_path, allocator)
				_write_err_line(io_ctx.stderr, "error: failed to stat stale skill file '", entry, "': ", os.error_string(s_err))
				return .IO_Error
			}
			delete(stale_path, allocator)
		}
	}

	// 5. Write canonical manifest only if newly created or changed.
	mf_sb: strings.Builder
	strings.builder_init(&mf_sb, allocator)
	defer strings.builder_destroy(&mf_sb)
	for i in 0 ..< len(files) {
		strings.write_string(&mf_sb, files[i].rel_path)
		strings.write_byte(&mf_sb, '\n')
	}
	new_manifest := strings.to_string(mf_sb)

	if !has_prev_manifest || string(prev_manifest) != new_manifest {
		if pre_fi, pre_err := os.stat_do_not_follow_links(manifest_path, allocator); pre_err == nil {
			pre_type := pre_fi.type
			os.file_info_delete(pre_fi, allocator)
			if pre_type != .Regular {
				_write_err_line(io_ctx.stderr, "error: skill manifest is not a regular file: '", manifest_path, "'")
				return .IO_Error
			}
		} else if pre_err != .Not_Exist {
			_write_err_line(io_ctx.stderr, "error: failed to stat skill manifest: ", os.error_string(pre_err))
			return .IO_Error
		}
		if w_err := os.write_entire_file(manifest_path, new_manifest); w_err != nil {
			_write_err_line(io_ctx.stderr, "error: failed to write skill manifest: ", os.error_string(w_err))
			return .IO_Error
		}
	}

	// 6. Emit compact summary line on stdout.
	if _write_skill_summary(io_ctx.stdout, skill_dir_name, display_target, len(files), written, unchanged, removed) != .None {
		return .IO_Error
	}
	return .Ok
}

// --- Stale Pack Detection & Explicit Pruning ---

@(private = "file")
_stale_packs_destroy :: proc(stale: ^[dynamic]_Stale_Skill_Pack, allocator: mem.Allocator) {
	if stale == nil {
		return
	}
	for sp in stale^ {
		delete(sp.base_dir, allocator)
		delete(sp.pack_dir, allocator)
		delete(sp.display_path, allocator)
	}
	delete(stale^)
}

@(private = "file", require_results)
_collect_stale_packs :: proc(
	ctx: ^_Skill_Context,
	strict_symlinks: bool,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> (
	stale: [dynamic]_Stale_Skill_Pack,
	code: Exit_Code,
) {
	st, mk_err := make([dynamic]_Stale_Skill_Pack, 0, 4, allocator)
	if mk_err != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return {}, .IO_Error
	}
	success := false
	defer if !success {
		_stale_packs_destroy(&st, allocator)
	}

	// One-off `--dir` invocations never warn about or prune project-configured or legacy dirs.
	if ctx.has_explicit_dir {
		success = true
		return st, .Ok
	}

	known_packs := [2]string{SKILL_DIR_NAME, ODIN_SKILL_DIR_NAME}

	// 1. Legacy default location `<project_root>/.agents/skills/{mimir,odin-modern}` when active dir differs.
	legacy_base, leg_owned, leg_ok := _resolve_path_from_dir(ctx.project_root, config.DEFAULT_SKILL_DIR, allocator)
	if !leg_ok {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return {}, .IO_Error
	}
	defer if leg_owned {
		delete(legacy_base, allocator)
	}

	if !_paths_equal_normalized(ctx.resolved_base, legacy_base, allocator) {
		leg_safe_code := _inspect_dir_for_stale_packs(
			ctx.project_root,
			config.DEFAULT_SKILL_DIR,
			legacy_base,
			config.DEFAULT_SKILL_DIR,
			known_packs[:],
			nil,
			"legacy_dir",
			true,
			strict_symlinks,
			&st,
			io_ctx,
			allocator,
		)
		if leg_safe_code != .Ok {
			return {}, leg_safe_code
		}
	}

	// 2. Config-disabled packs in active target dir (only packs absent from `[skill].packs`).
	if ctx.has_skill_section {
		dis_code := _inspect_dir_for_stale_packs(
			ctx.base_walk_root,
			ctx.base_walk_rel,
			ctx.resolved_base,
			ctx.display_base,
			known_packs[:],
			ctx.cfg_packs,
			"disabled_pack",
			false,
			strict_symlinks,
			&st,
			io_ctx,
			allocator,
		)
		if dis_code != .Ok {
			return {}, dis_code
		}
	}

	success = true
	return st, .Ok
}

@(private = "file", require_results)
_inspect_dir_for_stale_packs :: proc(
	walk_root: string,
	walk_rel: string,
	base_dir: string,
	display_base: string,
	candidate_packs: []string,
	enabled_packs: []string,
	reason: string,
	is_legacy: bool,
	strict_symlinks: bool,
	out: ^[dynamic]_Stale_Skill_Pack,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	// Verify relative ancestor segments from `walk_root` down `walk_rel` have no symlinks.
	if len(walk_root) > 0 && len(walk_rel) > 0 {
		cur := walk_root
		cur_owned := false
		defer if cur_owned {
			delete(cur, allocator)
		}

		seg_start := 0
		for i := 0; i <= len(walk_rel); i += 1 {
			if i < len(walk_rel) && walk_rel[i] != '/' {
				continue
			}
			seg := walk_rel[seg_start:i]
			seg_start = i + 1
			if len(seg) == 0 || seg == "." {
				continue
			}
			next, j_err := os.join_path({cur, seg}, allocator)
			if j_err != .None {
				_write_err_line(io_ctx.stderr, "error: out of memory")
				return .IO_Error
			}
			if cur_owned {
				delete(cur, allocator)
			}
			cur = next
			cur_owned = true

			fi, st_err := os.stat_do_not_follow_links(cur, allocator)
			if st_err == .Not_Exist {
				return .Ok
			}
			if st_err != nil {
				if strict_symlinks {
					_write_err_line(io_ctx.stderr, "error: failed to stat directory '", cur, "': ", os.error_string(st_err))
					return .IO_Error
				}
				return .Ok
			}
			ftype := fi.type
			os.file_info_delete(fi, allocator)
			if ftype == .Symlink {
				if strict_symlinks {
					_write_err_line(io_ctx.stderr, "error: refusing to prune inside symlinked directory: '", cur, "'")
					return .IO_Error
				}
				return .Ok
			}
			if ftype != .Directory {
				return .Ok
			}
		}
	} else {
		fi, st_err := os.stat_do_not_follow_links(base_dir, allocator)
		if st_err != nil {
			return .Ok
		}
		ftype := fi.type
		os.file_info_delete(fi, allocator)
		if ftype == .Symlink {
			if strict_symlinks {
				_write_err_line(io_ctx.stderr, "error: refusing to prune inside symlinked directory: '", base_dir, "'")
				return .IO_Error
			}
			return .Ok
		}
		if ftype != .Directory {
			return .Ok
		}
	}

	for pack_name in candidate_packs {
		if len(enabled_packs) > 0 && _slice_contains(enabled_packs, pack_name) {
			continue
		}

		pack_dir, pd_err := os.join_path({base_dir, pack_name}, allocator)
		if pd_err != .None {
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return .IO_Error
		}

		pd_fi, pd_st_err := os.stat_do_not_follow_links(pack_dir, allocator)
		if pd_st_err == .Not_Exist {
			delete(pack_dir, allocator)
			continue
		}
		if pd_st_err != nil {
			delete(pack_dir, allocator)
			if strict_symlinks {
				_write_err_line(io_ctx.stderr, "error: failed to stat skill directory: ", os.error_string(pd_st_err))
				return .IO_Error
			}
			continue
		}
		pd_type := pd_fi.type
		os.file_info_delete(pd_fi, allocator)

		if pd_type == .Symlink {
			if strict_symlinks {
				_write_err_line(io_ctx.stderr, "error: refusing to prune symlinked skill directory: '", pack_dir, "'")
				delete(pack_dir, allocator)
				return .IO_Error
			}
			delete(pack_dir, allocator)
			continue
		}
		if pd_type != .Directory {
			delete(pack_dir, allocator)
			continue
		}

		mf_path, mf_j_err := os.join_path({pack_dir, SKILL_MANIFEST_FILENAME}, allocator)
		if mf_j_err != .None {
			delete(pack_dir, allocator)
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return .IO_Error
		}
		mf_fi, mf_st_err := os.stat_do_not_follow_links(mf_path, allocator)
		if mf_st_err == .Not_Exist {
			delete(mf_path, allocator)
			delete(pack_dir, allocator)
			continue
		}
		if mf_st_err != nil {
			delete(mf_path, allocator)
			delete(pack_dir, allocator)
			if strict_symlinks {
				_write_err_line(io_ctx.stderr, "error: failed to stat skill manifest: ", os.error_string(mf_st_err))
				return .IO_Error
			}
			continue
		}
		mf_type := mf_fi.type
		os.file_info_delete(mf_fi, allocator)
		delete(mf_path, allocator)

		if mf_type == .Symlink {
			if strict_symlinks {
				_write_err_line(io_ctx.stderr, "error: refusing to prune symlinked skill manifest in: '", pack_dir, "'")
				delete(pack_dir, allocator)
				return .IO_Error
			}
			delete(pack_dir, allocator)
			continue
		}
		if mf_type != .Regular {
			delete(pack_dir, allocator)
			continue
		}

		base_clone, bc_err := strings.clone(base_dir, allocator)
		if bc_err != .None {
			delete(pack_dir, allocator)
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return .IO_Error
		}
		disp, d_ok := _format_display_target(display_base, pack_name, allocator)
		if !d_ok {
			delete(base_clone, allocator)
			delete(pack_dir, allocator)
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return .IO_Error
		}

		if _, app_err := append(out, _Stale_Skill_Pack{
			pack_name    = pack_name,
			base_dir     = base_clone,
			pack_dir     = pack_dir,
			display_path = disp,
			reason       = reason,
			is_legacy    = is_legacy,
		}); app_err != .None {
			delete(disp, allocator)
			delete(base_clone, allocator)
			delete(pack_dir, allocator)
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return .IO_Error
		}
	}

	return .Ok
}

// Prune ONLY regular non-symlink files tracked in `<pack_dir>/.mimir-skill-manifest`,
// then the manifest itself, then empty tracked subdirectories and empty `<pack_dir>`.
@(private = "file", require_results)
_prune_stale_pack :: proc(
	sp: ^_Stale_Skill_Pack,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	// Re-verify pack_dir itself is a real non-symlink directory.
	pd_fi, pd_err := os.stat_do_not_follow_links(sp.pack_dir, allocator)
	if pd_err != nil {
		_write_err_line(io_ctx.stderr, "error: failed to stat stale skill directory '", sp.pack_dir, "': ", os.error_string(pd_err))
		return .IO_Error
	}
	pd_type := pd_fi.type
	os.file_info_delete(pd_fi, allocator)
	if pd_type != .Directory {
		_write_err_line(io_ctx.stderr, "error: refusing to prune non-directory or symlink: '", sp.pack_dir, "'")
		return .IO_Error
	}

	manifest_path, mf_j_err := os.join_path({sp.pack_dir, SKILL_MANIFEST_FILENAME}, allocator)
	if mf_j_err != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	defer delete(manifest_path, allocator)

	mf_fi, mf_st_err := os.stat_do_not_follow_links(manifest_path, allocator)
	if mf_st_err != nil {
		_write_err_line(io_ctx.stderr, "error: failed to stat skill manifest '", manifest_path, "': ", os.error_string(mf_st_err))
		return .IO_Error
	}
	mf_type := mf_fi.type
	mf_size := mf_fi.size
	os.file_info_delete(mf_fi, allocator)
	if mf_type != .Regular {
		_write_err_line(io_ctx.stderr, "error: refusing to prune non-regular or symlinked manifest: '", manifest_path, "'")
		return .IO_Error
	}
	if mf_size > MAX_SKILL_MANIFEST_BYTES {
		_write_err_line(io_ctx.stderr, "error: skill manifest exceeds 64 KiB limit: '", manifest_path, "'")
		return .IO_Error
	}

	mf_bytes, r_err := os.read_entire_file(manifest_path, allocator)
	if r_err != nil {
		_write_err_line(io_ctx.stderr, "error: failed to read skill manifest: ", os.error_string(r_err))
		return .IO_Error
	}
	defer delete(mf_bytes, allocator)

	tracked_subdirs, ts_err := make([dynamic]string, 0, 4, allocator)
	if ts_err != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	defer {
		for sd in tracked_subdirs {
			delete(sd, allocator)
		}
		delete(tracked_subdirs)
	}

	// Phase 1: Preflight verify all manifest entries (non-symlink parent dirs and regular files)
	// before removing anything from disk.
	raw := string(mf_bytes)
	{
		pos := 0
		for pos < len(raw) {
			line_start := pos
			for pos < len(raw) && raw[pos] != '\n' {
				pos += 1
			}
			line_end := pos
			if pos < len(raw) && raw[pos] == '\n' {
				pos += 1
			}
			if line_end > line_start && raw[line_end - 1] == '\r' {
				line_end -= 1
			}
			entry := raw[line_start:line_end]
			if len(entry) == 0 || !_is_safe_skill_rel_path(entry) {
				continue
			}

			parents_exist, p_code := _ensure_rel_parent_dirs_no_symlink(sp.pack_dir, entry, false, io_ctx, allocator)
			if p_code != .Ok {
				return p_code
			}
			if !parents_exist {
				continue
			}

			file_path, fp_ok := _join_skill_rel_path(sp.pack_dir, entry, allocator)
			if !fp_ok {
				_write_err_line(io_ctx.stderr, "error: out of memory")
				return .IO_Error
			}
			fi, st_err := os.stat_do_not_follow_links(file_path, allocator)
			if st_err == .Not_Exist {
				delete(file_path, allocator)
				continue
			}
			if st_err != nil {
				delete(file_path, allocator)
				_write_err_line(io_ctx.stderr, "error: failed to stat skill file '", entry, "': ", os.error_string(st_err))
				return .IO_Error
			}
			ftype := fi.type
			os.file_info_delete(fi, allocator)
			if ftype == .Symlink {
				_write_err_line(io_ctx.stderr, "error: refusing to remove symlinked file during prune: '", file_path, "'")
				delete(file_path, allocator)
				return .IO_Error
			}
			if ftype != .Regular {
				_write_err_line(io_ctx.stderr, "error: refusing to remove non-regular file during prune: '", file_path, "'")
				delete(file_path, allocator)
				return .IO_Error
			}
			delete(file_path, allocator)
		}
	}

	// Phase 2: Remove verified regular manifest-listed files.
	removed := 0
	pos := 0
	for pos < len(raw) {
		line_start := pos
		for pos < len(raw) && raw[pos] != '\n' {
			pos += 1
		}
		line_end := pos
		if pos < len(raw) && raw[pos] == '\n' {
			pos += 1
		}
		if line_end > line_start && raw[line_end - 1] == '\r' {
			line_end -= 1
		}
		entry := raw[line_start:line_end]
		if len(entry) == 0 || !_is_safe_skill_rel_path(entry) {
			continue
		}

		// Re-verify parent dirs and record tracked subdirs for empty-dir cleanup.
		parents_exist, p_code := _ensure_rel_parent_dirs_no_symlink(sp.pack_dir, entry, false, io_ctx, allocator)
		if p_code != .Ok {
			return p_code
		}
		if !parents_exist {
			continue
		}

		_record_rel_parent_subdirs(entry, &tracked_subdirs, allocator)

		file_path, fp_ok := _join_skill_rel_path(sp.pack_dir, entry, allocator)
		if !fp_ok {
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return .IO_Error
		}

		fi, st_err := os.stat_do_not_follow_links(file_path, allocator)
		if st_err == .Not_Exist {
			delete(file_path, allocator)
			continue
		}
		if st_err != nil {
			delete(file_path, allocator)
			_write_err_line(io_ctx.stderr, "error: failed to stat skill file '", entry, "': ", os.error_string(st_err))
			return .IO_Error
		}
		ftype := fi.type
		os.file_info_delete(fi, allocator)
		if ftype != .Regular {
			_write_err_line(io_ctx.stderr, "error: refusing to remove non-regular or symlinked file during prune: '", file_path, "'")
			delete(file_path, allocator)
			return .IO_Error
		}

		rm_err := os.remove(file_path)
		if rm_err == nil {
			removed += 1
		} else if rm_err != .Not_Exist {
			delete(file_path, allocator)
			_write_err_line(io_ctx.stderr, "error: failed to remove skill file '", entry, "': ", os.error_string(rm_err))
			return .IO_Error
		}
		delete(file_path, allocator)
	}

	// Re-verify manifest is still a regular file before removing it.
	post_mf_fi, post_mf_err := os.stat_do_not_follow_links(manifest_path, allocator)
	if post_mf_err == nil {
		post_type := post_mf_fi.type
		os.file_info_delete(post_mf_fi, allocator)
		if post_type != .Regular {
			_write_err_line(io_ctx.stderr, "error: refusing to remove non-regular manifest: '", manifest_path, "'")
			return .IO_Error
		}
		if rm_err := os.remove(manifest_path); rm_err != nil && rm_err != .Not_Exist {
			_write_err_line(io_ctx.stderr, "error: failed to remove skill manifest: ", os.error_string(rm_err))
			return .IO_Error
		}
	}

	// Remove tracked intermediate subdirectories deepest-first (longest rel path first), only if empty & non-symlink.
	for _ in 0 ..< len(tracked_subdirs) {
		best_idx := -1
		best_len := -1
		for j in 0 ..< len(tracked_subdirs) {
			if len(tracked_subdirs[j]) > best_len {
				best_len = len(tracked_subdirs[j])
				best_idx = j
			}
		}
		if best_idx < 0 || best_len == 0 {
			break
		}
		sd_rel := tracked_subdirs[best_idx]
		if sd_full, sd_ok := _join_skill_rel_path(sp.pack_dir, sd_rel, allocator); sd_ok {
			_remove_dir_if_empty_no_symlink(sd_full, allocator)
			delete(sd_full, allocator)
		}
		delete(sd_rel, allocator)
		tracked_subdirs[best_idx] = ""
	}

	// Remove `<pack_dir>` ONLY if completely empty and not a symlink.
	_remove_dir_if_empty_no_symlink(sp.pack_dir, allocator)

	if _write_pruned_summary(io_ctx.stdout, sp.pack_name, sp.display_path, removed) != .None {
		return .IO_Error
	}
	return .Ok
}

@(private = "file")
_record_rel_parent_subdirs :: proc(rel_path: string, out: ^[dynamic]string, allocator: mem.Allocator) {
	for i in 0 ..< len(rel_path) {
		if rel_path[i] != '/' {
			continue
		}
		sub := rel_path[:i]
		if len(sub) == 0 || _slice_contains(out^[:], sub) {
			continue
		}
		if cloned, c_err := strings.clone(sub, allocator); c_err == .None {
			if _, a_err := append(out, cloned); a_err != .None {
				delete(cloned, allocator)
			}
		}
	}
}

// Remove `dir_path` ONLY if it is a real non-symlink `.Directory` containing 0 entries.
@(private = "file")
_remove_dir_if_empty_no_symlink :: proc(dir_path: string, allocator: mem.Allocator) {
	fi, st_err := os.stat_do_not_follow_links(dir_path, allocator)
	if st_err != nil {
		return
	}
	ftype := fi.type
	os.file_info_delete(fi, allocator)
	if ftype != .Directory {
		return
	}

	entries, rd_err := os.read_all_directory_by_path(dir_path, allocator)
	if rd_err != nil {
		return
	}
	is_empty := len(entries) == 0
	os.file_info_slice_delete(entries, allocator)
	if is_empty {
		_ = os.remove(dir_path)
	}
}

// --- Status Inspection Helpers ---

@(private = "file", require_results)
_inspect_pack_status :: proc(
	resolved_base: string,
	display_base: string,
	pack_name: string,
	allocator: mem.Allocator,
) -> (
	info: _Pack_Status_Info,
	ok: bool,
) {
	mimir_files := EMBEDDED_SKILL_FILES
	odin_files := EMBEDDED_ODIN_SKILL_FILES
	files := mimir_files[:] if pack_name == SKILL_DIR_NAME else odin_files[:]

	default_disp, disp_ok := _format_display_target(display_base, pack_name, allocator)
	if !disp_ok {
		return {}, false
	}

	// Check if base dir exists at all (strip trailing slash so lstat never dereferences a symlink).
	base_stat_path := _normalize_display_base(resolved_base)
	base_fi, base_err := os.stat_do_not_follow_links(base_stat_path, allocator)
	if base_err == .Not_Exist {
		return _Pack_Status_Info{
			name         = pack_name,
			status       = "missing",
			display_path = default_disp,
		}, true
	}
	if base_err != nil {
		delete(default_disp, allocator)
		return {}, false
	}
	base_type := base_fi.type
	os.file_info_delete(base_fi, allocator)
	if base_type != .Directory {
		return _Pack_Status_Info{
			name         = pack_name,
			status       = "outdated",
			display_path = default_disp,
		}, true
	}

	pack_dir, pd_err := os.join_path({base_stat_path, pack_name}, allocator)
	if pd_err != .None {
		delete(default_disp, allocator)
		return {}, false
	}
	defer delete(pack_dir, allocator)

	manifest_path, mf_err := os.join_path({pack_dir, SKILL_MANIFEST_FILENAME}, allocator)
	if mf_err != .None {
		delete(default_disp, allocator)
		return {}, false
	}
	defer delete(manifest_path, allocator)

	// Check pack dir without following symlinks.
	pack_exists := false
	pack_is_real_dir := false
	if pd_fi, pd_st_err := os.stat_do_not_follow_links(pack_dir, allocator); pd_st_err == nil {
		pack_exists = true
		pack_is_real_dir = pd_fi.type == .Directory
		os.file_info_delete(pd_fi, allocator)
	} else if pd_st_err != .Not_Exist {
		delete(default_disp, allocator)
		return {}, false
	}

	// Reject/flag non-directory or symlinked pack dirs (including `odin-modern`) before user-skill fallback.
	if pack_exists && !pack_is_real_dir {
		return _Pack_Status_Info{
			name         = pack_name,
			status       = "outdated",
			display_path = default_disp,
		}, true
	}

	// Check manifest without following symlinks (only if pack_dir is a real directory).
	if pack_is_real_dir {
		mf_fi, mf_st_err := os.stat_do_not_follow_links(manifest_path, allocator)
		if mf_st_err == nil {
			mf_type := mf_fi.type
			mf_size := mf_fi.size
			os.file_info_delete(mf_fi, allocator)
			if mf_type != .Regular || mf_size > MAX_SKILL_MANIFEST_BYTES {
				return _Pack_Status_Info{
					name         = pack_name,
					status       = "outdated",
					display_path = default_disp,
				}, true
			}
			synced := _is_pack_fully_synced(pack_dir, manifest_path, files, allocator)
			return _Pack_Status_Info{
				name         = pack_name,
				status       = "synced" if synced else "outdated",
				display_path = default_disp,
			}, true
		} else if mf_st_err != .Not_Exist {
			delete(default_disp, allocator)
			return {}, false
		}
	}

	// No manifest found: for `odin-modern`, detect user-authored `odin`/`odin-*`/`odin_*` dir.
	if pack_name == ODIN_SKILL_DIR_NAME {
		existing_name, has_existing, scan_ok := _find_existing_user_odin_skill(base_stat_path, allocator)
		if !scan_ok {
			delete(default_disp, allocator)
			return {}, false
		}
		if has_existing {
			defer delete(existing_name, allocator)
			user_disp, ud_ok := _format_display_target(display_base, existing_name, allocator)
			if !ud_ok {
				delete(default_disp, allocator)
				return {}, false
			}
			delete(default_disp, allocator)
			return _Pack_Status_Info{
				name         = pack_name,
				status       = "kept_user",
				display_path = user_disp,
			}, true
		}
	}

	if !pack_exists {
		return _Pack_Status_Info{
			name         = pack_name,
			status       = "missing",
			display_path = default_disp,
		}, true
	}

	// Pack dir exists without manifest: if any embedded file exists (e.g. SKILL.md), report outdated; else missing.
	if pack_is_real_dir && len(files) > 0 {
		first_path, fp_ok := _join_skill_rel_path(pack_dir, files[0].rel_path, allocator)
		if fp_ok {
			defer delete(first_path, allocator)
			if f_fi, f_err := os.stat_do_not_follow_links(first_path, allocator); f_err == nil {
				os.file_info_delete(f_fi, allocator)
				return _Pack_Status_Info{
					name         = pack_name,
					status       = "outdated",
					display_path = default_disp,
				}, true
			}
		}
	}

	return _Pack_Status_Info{
		name         = pack_name,
		status       = "missing",
		display_path = default_disp,
	}, true
}

@(private = "file", require_results)
_is_pack_fully_synced :: proc(
	pack_dir: string,
	manifest_path: string,
	files: []Embedded_Skill_File,
	allocator: mem.Allocator,
) -> bool {
	mf_bytes, r_err := os.read_entire_file(manifest_path, allocator)
	if r_err != nil {
		return false
	}
	defer delete(mf_bytes, allocator)

	expected_sb: strings.Builder
	strings.builder_init(&expected_sb, allocator)
	defer strings.builder_destroy(&expected_sb)
	for ef in files {
		strings.write_string(&expected_sb, ef.rel_path)
		strings.write_byte(&expected_sb, '\n')
	}
	if string(mf_bytes) != strings.to_string(expected_sb) {
		return false
	}

	for ef in files {
		if !_check_rel_parent_dirs_regular(pack_dir, ef.rel_path, allocator) {
			return false
		}
		dst_path, dst_ok := _join_skill_rel_path(pack_dir, ef.rel_path, allocator)
		if !dst_ok {
			return false
		}
		fi, st_err := os.stat_do_not_follow_links(dst_path, allocator)
		if st_err != nil {
			delete(dst_path, allocator)
			return false
		}
		ftype := fi.type
		fsize := fi.size
		os.file_info_delete(fi, allocator)
		if ftype != .Regular || fsize != i64(len(ef.content)) {
			delete(dst_path, allocator)
			return false
		}
		existing, rd_err := os.read_entire_file(dst_path, allocator)
		delete(dst_path, allocator)
		if rd_err != nil {
			return false
		}
		matches := string(existing) == ef.content
		delete(existing, allocator)
		if !matches {
			return false
		}
	}

	return true
}

// --- Workspace Overlap Helpers ---

@(private = "file", require_results)
_resolve_skill_rel_for_workspace :: proc(
	ctx: ^_Skill_Context,
	cfg: ^config.Config,
	allocator: mem.Allocator,
) -> (
	rel: string,
	owned: bool,
	in_root: bool,
) {
	if !ctx.has_explicit_dir {
		return ctx.display_base, false, len(ctx.display_base) > 0
	}
	if len(cfg.project_root) == 0 {
		return "", false, false
	}
	if suffix, ok := _lexical_rel_under(cfg.project_root, ctx.resolved_base, ctx.project_root, allocator); ok {
		return suffix, true, true
	}
	return "", false, false
}

@(private = "file", require_results)
_check_workspace_overlap :: proc(
	cfg: ^config.Config,
	skill_rel: string,
	effective_packs: []string,
	allocator: mem.Allocator,
) -> bool {
	if cfg == nil || len(skill_rel) == 0 || len(effective_packs) == 0 {
		return false
	}

	inc_set, inc_ok := workspace.glob_set_init(cfg.workspace.include, allocator)
	if !inc_ok {
		return false
	}
	defer workspace.glob_set_destroy(&inc_set)

	ign_set, ign_ok := workspace.glob_set_init(cfg.workspace.ignore, allocator)
	if !ign_ok {
		return false
	}
	defer workspace.glob_set_destroy(&ign_set)

	// If `skill_rel` or any of its parent directory prefixes is guaranteed pruned by [workspace].ignore, no overlap.
	// Uses `glob_set_can_prune_dir` exclusively (matching `packages/workspace/walk.odin`).
	for i := 0; i <= len(skill_rel); i += 1 {
		if i < len(skill_rel) && skill_rel[i] != '/' {
			continue
		}
		prefix := skill_rel[:i]
		if len(prefix) == 0 {
			continue
		}
		if workspace.glob_set_can_prune_dir(&ign_set, prefix) {
			return false
		}
	}

	probes: [4]string
	probe_count := 0
	if _slice_contains(effective_packs, SKILL_DIR_NAME) {
		probes[probe_count] = "/mimir/SKILL.md"
		probe_count += 1
		probes[probe_count] = "/mimir/references/config.md"
		probe_count += 1
	}
	if _slice_contains(effective_packs, ODIN_SKILL_DIR_NAME) {
		probes[probe_count] = "/odin-modern/SKILL.md"
		probe_count += 1
		probes[probe_count] = "/odin-modern/references/dev-2026-12.md"
		probe_count += 1
	}

	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	defer strings.builder_destroy(&sb)

	for suffix in probes[:probe_count] {
		strings.builder_reset(&sb)
		strings.write_string(&sb, skill_rel)
		strings.write_string(&sb, suffix)
		probe := strings.to_string(sb)

		included := true if len(cfg.workspace.include) == 0 else workspace.glob_set_matches(&inc_set, probe, is_dir = false)
		if !included {
			continue
		}

		if workspace.glob_set_matches(&ign_set, probe, is_dir = false) {
			continue
		}

		// Check intermediate parent dirs of the probe against ignore prune rules.
		parent_ignored := false
		for j := len(skill_rel) + 1; j < len(probe); j += 1 {
			if probe[j] == '/' {
				pdir := probe[:j]
				if workspace.glob_set_can_prune_dir(&ign_set, pdir) {
					parent_ignored = true
					break
				}
			}
		}
		if !parent_ignored {
			return true
		}
	}

	return false
}

// --- Path & General Utilities ---

@(private = "file", require_results)
_slice_contains :: proc "contextless" (items: []string, target: string) -> bool {
	for item in items {
		if item == target {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_normalize_display_base :: proc "contextless" (raw: string) -> string {
	end := len(raw)
	for end > 1 && (raw[end - 1] == '/' || raw[end - 1] == '\\') {
		end -= 1
	}
	return raw[:end]
}

when ODIN_OS == .Windows {
	@(private = "file", require_results)
	_eq_ascii_ci :: proc "contextless" (a: string, b: string) -> bool {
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
}

@(private = "file", require_results)
_paths_equal_normalized :: proc(a: string, b: string, allocator: mem.Allocator) -> bool {
	na, na_ok := _lexical_abs_clean(a, "", allocator)
	if !na_ok {
		return a == b
	}
	defer delete(na, allocator)

	nb, nb_ok := _lexical_abs_clean(b, "", allocator)
	if !nb_ok {
		return a == b
	}
	defer delete(nb, allocator)

	if na == nb {
		return true
	}

	// Guard against case-insensitive filesystems (APFS/NTFS) and bind mounts pointing to the same directory.
	fi_a, err_a := os.stat_do_not_follow_links(na, allocator)
	if err_a == nil {
		defer os.file_info_delete(fi_a, allocator)
		fi_b, err_b := os.stat_do_not_follow_links(nb, allocator)
		if err_b == nil {
			defer os.file_info_delete(fi_b, allocator)
			if fi_a.type == .Directory && fi_b.type == .Directory {
				if fi_a.inode != 0 && fi_a.device == fi_b.device && fi_a.inode == fi_b.inode {
					return true
				}
				when ODIN_OS == .Windows {
					if fi_a.inode == 0 && _eq_ascii_ci(na, nb) {
						return true
					}
				}
			}
		}
	}

	when ODIN_OS == .Windows {
		if _eq_ascii_ci(na, nb) {
			return true
		}
	}

	return false
}

// Match lowercase directory names equal to "odin" or starting with "odin-" / "odin_".
@(private = "package", require_results)
_is_odin_skill_dir_name :: proc "contextless" (name: string) -> bool {
	if len(name) < 4 {
		return false
	}
	to_lower :: #force_inline proc "contextless" (b: u8) -> u8 {
		if b >= 'A' && b <= 'Z' {
			return b + ('a' - 'A')
		}
		return b
	}
	if to_lower(name[0]) != 'o' ||
	   to_lower(name[1]) != 'd' ||
	   to_lower(name[2]) != 'i' ||
	   to_lower(name[3]) != 'n' {
		return false
	}
	if len(name) == 4 {
		return true
	}
	return name[4] == '-' || name[4] == '_'
}

// Inspect `resolved_base` for any existing subdirectory whose lowercase name is "odin"
// or starts with "odin-" / "odin_". Returns the lexicographically first match (owned) if found.
@(private = "file", require_results)
_find_existing_user_odin_skill :: proc(
	resolved_base: string,
	allocator: mem.Allocator,
) -> (
	name: string,
	found: bool,
	ok: bool,
) {
	base_fi, base_err := os.stat_do_not_follow_links(resolved_base, allocator)
	if base_err == .Not_Exist {
		return "", false, true
	}
	if base_err != nil {
		return "", false, false
	}
	base_type := base_fi.type
	os.file_info_delete(base_fi, allocator)
	if base_type != .Directory {
		return "", false, false
	}

	entries, rd_err := os.read_all_directory_by_path(resolved_base, allocator)
	if rd_err != nil {
		return "", false, false
	}
	defer os.file_info_slice_delete(entries, allocator)

	best := ""
	for fi in entries {
		if len(fi.name) == 0 || fi.name == "." || fi.name == ".." {
			continue
		}
		if !_is_odin_skill_dir_name(fi.name) {
			continue
		}
		is_dir := fi.type == .Directory
		if !is_dir && fi.type == .Symlink {
			child_path, join_err := os.join_path({resolved_base, fi.name}, allocator)
			if join_err == .None {
				is_dir = os.is_directory(child_path)
				delete(child_path, allocator)
			}
		}
		if !is_dir {
			continue
		}
		if len(best) == 0 || fi.name < best {
			best = fi.name
		}
	}

	if len(best) == 0 {
		return "", false, true
	}
	cloned, c_err := strings.clone(best, allocator)
	if c_err != .None {
		return "", false, false
	}
	return cloned, true, true
}

@(private = "file", require_results)
_string_has_nul :: proc "contextless" (s: string) -> bool {
	for i in 0 ..< len(s) {
		if s[i] == 0 {
			return true
		}
	}
	return false
}

// Validate that `rel` is a strictly safe relative POSIX path within `<base_dir>/<skill_dir>`.
// Rejects empty paths, leading `/`, any `\`, any NUL byte, empty segments (`//` or trailing `/`),
// `.` or `..` segments, Windows drive prefixes (`C:...`), and the manifest file itself.
@(private = "package", require_results)
_is_safe_skill_rel_path :: proc "contextless" (rel: string) -> bool {
	n := len(rel)
	if n == 0 || rel == SKILL_MANIFEST_FILENAME {
		return false
	}
	if rel[0] == '/' || rel[0] == '\\' {
		return false
	}
	if n >= 2 && rel[1] == ':' {
		return false
	}

	seg_start := 0
	for i := 0; i <= n; i += 1 {
		if i < n {
			b := rel[i]
			if b == 0 || b == '\\' {
				return false
			}
			if b != '/' {
				continue
			}
		}
		seg := rel[seg_start:i]
		if len(seg) == 0 || seg == "." || seg == ".." {
			return false
		}
		seg_start = i + 1
	}
	return true
}

@(private = "file", require_results)
_is_embedded_skill_file :: proc "contextless" (rel: string, files: []Embedded_Skill_File) -> bool {
	for i in 0 ..< len(files) {
		if files[i].rel_path == rel {
			return true
		}
	}
	return false
}

// Join `fs_target_dir` with a validated `/`-separated `rel_path` using OS path separators.
@(private = "file", require_results)
_join_skill_rel_path :: proc(
	fs_target_dir: string,
	rel_path: string,
	allocator: mem.Allocator,
) -> (
	string,
	bool,
) {
	seg_count := 1
	for i in 0 ..< len(rel_path) {
		if rel_path[i] == '/' {
			seg_count += 1
		}
	}

	parts, p_err := make([]string, seg_count + 1, allocator)
	if p_err != .None {
		return "", false
	}
	defer delete(parts, allocator)

	parts[0] = fs_target_dir
	idx := 1
	seg_start := 0
	for i := 0; i <= len(rel_path); i += 1 {
		if i == len(rel_path) || rel_path[i] == '/' {
			parts[idx] = rel_path[seg_start:i]
			idx += 1
			seg_start = i + 1
		}
	}

	joined, j_err := os.join_path(parts, allocator)
	if j_err != .None {
		return "", false
	}
	return joined, true
}

@(private = "file", require_results)
_format_display_target :: proc(base_arg: string, skill_dir_name: string, allocator: mem.Allocator) -> (string, bool) {
	trimmed := _normalize_display_base(base_arg)

	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	if trimmed == "/" || trimmed == "\\" {
		strings.write_string(&sb, trimmed)
		strings.write_string(&sb, skill_dir_name)
	} else {
		strings.write_string(&sb, trimmed)
		strings.write_byte(&sb, '/')
		strings.write_string(&sb, skill_dir_name)
	}
	return strings.to_string(sb), true
}

// --- Output Formatters ---

@(private = "file", require_results)
_write_skill_summary :: proc(
	w: io.Writer,
	skill_name: string,
	target_dir: string,
	total: int,
	written: int,
	unchanged: int,
	removed: int,
) -> io.Error {
	t_buf: [24]u8 = ---
	w_buf: [24]u8 = ---
	u_buf: [24]u8 = ---
	r_buf: [24]u8 = ---

	_write_str(w, "ok: synced ") or_return
	_write_str(w, skill_name) or_return
	_write_str(w, " skill -> ") or_return
	_write_str(w, target_dir) or_return
	_write_str(w, " (") or_return
	_write_str(w, strconv.write_int(t_buf[:], i64(total), 10)) or_return
	_write_str(w, " files: ") or_return
	_write_str(w, strconv.write_int(w_buf[:], i64(written), 10)) or_return
	_write_str(w, " written, ") or_return
	_write_str(w, strconv.write_int(u_buf[:], i64(unchanged), 10)) or_return
	_write_str(w, " unchanged, ") or_return
	_write_str(w, strconv.write_int(r_buf[:], i64(removed), 10)) or_return
	_write_str(w, " removed)\n") or_return
	return .None
}

@(private = "file", require_results)
_write_pruned_summary :: proc(
	w: io.Writer,
	skill_name: string,
	target_dir: string,
	removed: int,
) -> io.Error {
	r_buf: [24]u8 = ---

	_write_str(w, "ok: pruned ") or_return
	_write_str(w, skill_name) or_return
	_write_str(w, " skill <- ") or_return
	_write_str(w, target_dir) or_return
	_write_str(w, " (") or_return
	_write_str(w, strconv.write_int(r_buf[:], i64(removed), 10)) or_return
	_write_str(w, " files removed)\n") or_return
	return .None
}

@(private = "file", require_results)
_write_kept_odin_summary :: proc(w: io.Writer, target_dir: string) -> io.Error {
	_write_str(w, "ok: kept existing user Odin skill -> ") or_return
	_write_str(w, target_dir) or_return
	_write_str(w, "\n") or_return
	return .None
}

@(private = "file", require_results)
_write_skill_status_text :: proc(
	w: io.Writer,
	display_base: string,
	source: string,
	packs: []_Pack_Status_Info,
	stale: []_Stale_Skill_Pack,
	overlap: bool,
	overlap_rel: string,
) -> io.Error {
	_write_str(w, "dir: ") or_return
	_write_str(w, display_base) or_return
	_write_str(w, " (source: ") or_return
	_write_str(w, source) or_return
	_write_str(w, ")\n") or_return

	if len(packs) == 0 {
		_write_str(w, "packs: none\n") or_return
	} else {
		for p in packs {
			_write_str(w, "pack ") or_return
			_write_str(w, p.name) or_return
			_write_str(w, ": ") or_return
			_write_str(w, p.status) or_return
			_write_str(w, " (") or_return
			_write_str(w, p.display_path) or_return
			_write_str(w, ")\n") or_return
		}
	}

	if len(stale) == 0 {
		_write_str(w, "stale: none\n") or_return
	} else {
		for sp in stale {
			_write_str(w, "stale ") or_return
			_write_str(w, sp.pack_name) or_return
			_write_str(w, ": ") or_return
			_write_str(w, sp.display_path) or_return
			_write_str(w, " (") or_return
			_write_str(w, sp.reason) or_return
			_write_str(w, ")\n") or_return
		}
	}

	if overlap {
		_write_str(w, "workspace_overlap: true (add '") or_return
		_write_str(w, overlap_rel) or_return
		_write_str(w, "/**' to [workspace].ignore)\n") or_return
	} else {
		_write_str(w, "workspace_overlap: false\n") or_return
	}
	return .None
}

@(private = "file", require_results)
_write_skill_status_json :: proc(
	w: io.Writer,
	display_base: string,
	source: string,
	packs: []_Pack_Status_Info,
	stale: []_Stale_Skill_Pack,
	overlap: bool,
) -> io.Error {
	_write_str(w, `{"dir":`) or_return
	_write_json_string(w, display_base) or_return
	_write_str(w, `,"source":`) or_return
	_write_json_string(w, source) or_return
	_write_str(w, `,"packs":[`) or_return
	for p, i in packs {
		if i > 0 {
			_write_str(w, ",") or_return
		}
		_write_str(w, `{"name":`) or_return
		_write_json_string(w, p.name) or_return
		_write_str(w, `,"status":`) or_return
		_write_json_string(w, p.status) or_return
		_write_str(w, `,"path":`) or_return
		_write_json_string(w, p.display_path) or_return
		_write_str(w, "}") or_return
	}
	_write_str(w, `],"stale":[`) or_return
	for sp, i in stale {
		if i > 0 {
			_write_str(w, ",") or_return
		}
		_write_str(w, `{"name":`) or_return
		_write_json_string(w, sp.pack_name) or_return
		_write_str(w, `,"path":`) or_return
		_write_json_string(w, sp.display_path) or_return
		_write_str(w, `,"reason":`) or_return
		_write_json_string(w, sp.reason) or_return
		_write_str(w, "}") or_return
	}
	_write_str(w, `],"workspace_overlap":`) or_return
	_write_str(w, "true" if overlap else "false") or_return
	_write_str(w, "}\n") or_return
	return .None
}
