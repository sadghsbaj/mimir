#+vet explicit-allocators
package mimir_cli

import "core:io"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import libs "mimir_check:libs"
import lint_core "mimir_lint:core"
import lint_plugin "mimir_lint:plugin"
import lint_unused "mimir_lint:unused"
import config "../config"
import mimir_lint "../lint"
import workspace "../workspace"

@(private = "package")
_Lint_Run_Stats :: struct {
	files_linted:   int,
	files_fixed:    int,
	edits_applied:  int,
	total_errors:   int,
	total_warnings: int,
}

// Handle `mimir lint [paths...] [--fix] [--fix-unsafe] [--only <parts>] [--no-type-aware]
// [--no-typos] [--no-unused] [--no-arch] [--list-rules] [--config <path>] [--threads <N>] [--json]`.
@(private = "package", require_results)
_cmd_lint :: proc(
	args: []string,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	explicit_cfg := ""
	list_rules := false
	flag_fix := false
	flag_fix_unsafe := false
	has_only := false
	only_parts: lint_core.Lint_Domain_Mask
	no_type_aware := false
	no_typos := false
	no_unused := false
	no_arch := false
	json_mode := false
	has_threads_override := false
	threads_override := 0
	end_of_flags := false

	pos_paths, pp_err := make([dynamic]string, 0, 8, allocator)
	if pp_err != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	defer delete(pos_paths)

	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if !end_of_flags {
			if arg == "--" {
				end_of_flags = true
				continue
			}
			if arg == "-h" || arg == "--help" {
				_, err := write_command_help(io_ctx.stdout, "lint")
				return .IO_Error if err != .None else .Ok
			}
			if arg == "--list-rules" {
				list_rules = true
				continue
			}
			if arg == "--fix" {
				flag_fix = true
				continue
			}
			if arg == "--fix-unsafe" {
				flag_fix_unsafe = true
				continue
			}
			if arg == "--no-type-aware" {
				no_type_aware = true
				continue
			}
			if arg == "--no-typos" {
				no_typos = true
				continue
			}
			if arg == "--no-unused" {
				no_unused = true
				continue
			}
			if arg == "--no-arch" {
				no_arch = true
				continue
			}
			if arg == "--json" {
				json_mode = true
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--only"); matched {
				if !ok {
					_write_err_line(io_ctx.stderr, "error: '--only' requires a comma-separated list of parts (rules, type-aware, typos, unused, arch, plugins)")
					return .Usage_Or_Config
				}
				parsed_parts, bad_part, parse_ok := _parse_only_parts(val)
				if !parse_ok {
					_write_err_line(io_ctx.stderr, "error: unknown '--only' part '", bad_part, "' (valid: rules, type-aware, typos, unused, arch, plugins)")
					return .Usage_Or_Config
				}
				if has_only {
					only_parts += parsed_parts
				} else {
					only_parts = parsed_parts
					has_only = true
				}
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--config"); matched {
				if !ok {
					_write_err_line(io_ctx.stderr, "error: '--config' requires a non-empty file path")
					return .Usage_Or_Config
				}
				explicit_cfg = val
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--threads"); matched {
				if !ok {
					_write_err_line(io_ctx.stderr, "error: '--threads' requires an integer in 0..256")
					return .Usage_Or_Config
				}
				parsed_n, parse_ok := strconv.parse_int(val, 10)
				if !parse_ok || parsed_n < 0 || parsed_n > config.MAX_THREADS {
					_write_err_line(io_ctx.stderr, "error: invalid '--threads' value '", val, "' (expected integer 0..256)")
					return .Usage_Or_Config
				}
				has_threads_override = true
				threads_override = parsed_n
				continue
			}
			if len(arg) > 0 && arg[0] == '-' {
				_write_err_line(io_ctx.stderr, "error: unknown flag '", arg, "' for 'lint'; run 'mimir help lint'")
				return .Usage_Or_Config
			}
		}

		if _, app_err := append(&pos_paths, arg); app_err != .None {
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return .IO_Error
		}
	}

	// `--list-rules` works standalone without requiring `mimir.toml`.
	if list_rules {
		if lint_core.write_rule_list(io_ctx.stdout) != .None {
			return .IO_Error
		}
		return .Ok
	}

	if flag_fix && flag_fix_unsafe {
		_write_err_line(io_ctx.stderr, "error: '--fix' and '--fix-unsafe' cannot be combined")
		return .Usage_Or_Config
	}

	fix_mode := lint_core.Fix_Mode.None
	if flag_fix_unsafe {
		fix_mode = .Include_Suggestions
	} else if flag_fix {
		fix_mode = .Safe_Only
	}

	// 1. Discover and strictly validate mimir.toml (fail-fast if missing or invalid).
	resolved_cfg, cfg_owned, cfg_res_ok := _resolve_path_from_dir(io_ctx.cwd, explicit_cfg, allocator)
	if !cfg_res_ok {
		_write_err_line(io_ctx.stderr, "error: failed to resolve config path")
		return .IO_Error
	}
	defer if cfg_owned {
		delete(resolved_cfg, allocator)
	}

	start_dir := io_ctx.cwd if len(io_ctx.cwd) > 0 else "."
	cfg, cfg_status := config.load_config_discover(start_dir, resolved_cfg, allocator)
	defer config.config_destroy(&cfg)

	switch cfg_status {
	case .Not_Found:
		_write_err_line(io_ctx.stderr, "error: mimir.toml not found; run 'mimir init' or pass '--config <path>'")
		return .Usage_Or_Config
	case .IO_Error:
		_write_err_line(io_ctx.stderr, "error: failed to read configuration file")
		if len(cfg.diags.items) > 0 {
			_ = diag.format_bag_compact(io_ctx.stderr, &cfg.diags, &cfg.sf)
		}
		return .IO_Error
	case .Too_Large, .Invalid:
		fmt_err := diag.format_bag_jsonl(io_ctx.stdout, &cfg.diags, &cfg.sf) if json_mode else diag.format_bag_compact(io_ctx.stdout, &cfg.diags, &cfg.sf)
		if fmt_err != .None {
			return .IO_Error
		}
		return .Diag_Error
	case .Ok:
	}

	if !cfg.has_lint {
		_write_err_line(io_ctx.stderr, "error: [lint] section not configured in mimir.toml")
		return .Usage_Or_Config
	}

	// Compute effective CLI domain mask.
	cli_parts := only_parts if has_only else lint_core.LINT_PARTS_ALL
	if no_type_aware {
		cli_parts -= {.Type_Aware}
	}
	if no_typos {
		cli_parts -= {.Typos}
	}
	if no_unused {
		cli_parts -= {.Unused}
	}
	if no_arch {
		cli_parts -= {.Arch}
	}

	return _run_lint_with_config(
		&cfg,
		pos_paths[:],
		fix_mode,
		cli_parts,
		json_mode,
		has_threads_override,
		threads_override,
		emit_notices = true,
		suppress_output = false,
		collector = nil,
		stats_out = nil,
		io_ctx = io_ctx,
		allocator = allocator,
	)
}

@(private = "package", require_results)
_run_lint_with_config :: proc(
	cfg: ^config.Config,
	pos_paths: []string,
	fix_mode: lint_core.Fix_Mode,
	cli_parts: lint_core.Lint_Domain_Mask,
	json_mode: bool,
	has_threads_override: bool,
	threads_override: int,
	emit_notices: bool,
	suppress_output: bool,
	collector: ^_Verify_Diag_Collector,
	stats_out: ^_Lint_Run_Stats,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	// 2. Strictly validate all rule names in [lint.rules] and every [overrides.lint.rules].
	rule_bag: diag.Diag_Bag
	if diag.bag_init(&rule_bag, diag.Bag_Options{unlimited = true}, allocator) != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	defer diag.bag_destroy(&rule_bag)

	if !mimir_lint.validate_config_rules(cfg, &rule_bag) {
		fmt_err := diag.format_bag_jsonl(io_ctx.stdout, &rule_bag, &cfg.sf) if json_mode else diag.format_bag_compact(io_ctx.stdout, &rule_bag, &cfg.sf)
		if fmt_err != .None {
			return .IO_Error
		}
		return .Usage_Or_Config
	}

	// 3. Load registered native Odin plugins and ALWAYS fail-fast on unregistered `.mimir/plugins/*.odin`.
	plug_errs, pe_err := make([dynamic]lint_plugin.Plugin_Load_Error, 0, 4, allocator)
	if pe_err != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	defer lint_plugin.plugin_load_errors_destroy(&plug_errs, allocator)

	plug_opts := lint_plugin.default_plugin_host_options(cfg.project_root, cfg.lint.plugins)
	plugin_host, plug_ok := lint_plugin.plugin_host_load(plug_opts, &plug_errs, allocator)
	defer lint_plugin.plugin_host_destroy(&plugin_host)

	if !plug_ok {
		if _render_plugin_load_errors(plug_errs[:], io_ctx, json_mode) != .None {
			return .IO_Error
		}
		return .Usage_Or_Config
	}

	base_rules := mimir_lint.base_rule_config_from_config(cfg)
	effective_threads := threads_override if has_threads_override else cfg.workspace.threads

	norm_root, norm_root_owned := _lint_normalize_dir_slashes(cfg.project_root, allocator)
	defer if norm_root_owned {
		delete(norm_root, allocator)
	}

	// 5. Collect deterministic, deduplicated target file list with resolved per-file overrides.
	targets_arena: arena.Arena
	if a_err := arena.init(&targets_arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 256 * mem.Kilobyte,
	}); a_err != nil {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	defer arena.destroy(&targets_arena)

	targets, collect_code := _collect_lint_targets(
		pos_paths,
		cfg,
		&base_rules,
		cli_parts,
		norm_root,
		io_ctx,
		&targets_arena,
		allocator,
	)
	if collect_code != .Ok {
		return collect_code
	}
	defer delete(targets)

	// Workspace-level active parts (enable Type_Aware if base or any target override enables it).
	ws_parts := lint_core.Lint_Domain_Mask{.Rules, .Arch, .Plugins}
	if cfg.lint.type_aware {
		ws_parts += {.Type_Aware}
	}
	if cfg.lint.typos {
		ws_parts += {.Typos}
	}
	if cfg.lint.unused {
		ws_parts += {.Unused}
	}
	for t in targets {
		ws_parts += t.opts.parts
	}
	ws_parts &= cli_parts

	if len(targets) == 0 && ((.Unused not_in ws_parts && .Arch not_in ws_parts) || len(pos_paths) > 0) {
		if suppress_output || collector != nil {
			return .Ok
		}
		return _emit_lint_ok_summary(io_ctx.stdout, 0, 0, 0, json_mode)
	}

	// Resolve optional [check].tsconfig & [check].lib_dir for type-aware linting.
	ts_path := ""
	ts_path_owned := false
	defer if ts_path_owned {
		delete(ts_path, allocator)
	}
	lib_dir := ""
	lib_dir_owned := false
	defer if lib_dir_owned {
		delete(lib_dir, allocator)
	}
	if cfg.has_check {
		if len(cfg.check.tsconfig) > 0 {
			if p, owned, ok := _resolve_path_from_dir(cfg.project_root, cfg.check.tsconfig, allocator); ok {
				ts_path = p
				ts_path_owned = owned
			}
		}
		if len(cfg.check.lib_dir) > 0 {
			if p, owned, ok := _resolve_path_from_dir(cfg.project_root, cfg.check.lib_dir, allocator); ok {
				lib_dir = p
				lib_dir_owned = owned
			}
		} else if len(cfg.project_root) > 0 {
			if nm_lib, ok := libs.detect_node_modules_lib_dir(cfg.project_root, allocator); ok {
				lib_dir = nm_lib
				lib_dir_owned = true
			}
		}
	}

	// 6. Execute unified parallel lint workspace pipeline.
	// Always prune [workspace].cache_dir (even when `respect_gitignore = false`) by appending
	// an escaped `<cache_rel>/**` glob to the ignore list forwarded to `unused` / `arch`.
	cache_rel := cfg.workspace.cache_dir if len(cfg.workspace.cache_dir) > 0 else config.DEFAULT_WORKSPACE_CACHE_DIR
	cache_glob, cache_glob_ok := _lint_cache_dir_ignore_glob(cache_rel, allocator)
	defer if cache_glob_ok {
		delete(cache_glob, allocator)
	}
	eff_ignore_buf, ei_err := make([dynamic]string, 0, len(cfg.workspace.ignore) + len(cfg.workspace.include) + 1, allocator)
	if ei_err != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	defer delete(eff_ignore_buf)
	owned_inc_globs, oig_err := make([dynamic]string, 0, len(cfg.workspace.include), allocator)
	if oig_err != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	defer {
		for s in owned_inc_globs {
			delete(s, allocator)
		}
		delete(owned_inc_globs)
	}
	for pat in cfg.workspace.ignore {
		_, _ = append(&eff_ignore_buf, pat)
	}
	if cache_glob_ok && len(cache_glob) > 0 {
		_, _ = append(&eff_ignore_buf, cache_glob)
	}
	for inc in cfg.workspace.include {
		if len(inc) == 0 {
			continue
		}
		tagged, terr := strings.concatenate({lint_unused.INCLUDE_GLOB_PREFIX, inc}, allocator)
		if terr != .None {
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return .IO_Error
		}
		_, _ = append(&owned_inc_globs, tagged)
		_, _ = append(&eff_ignore_buf, tagged)
	}

	ws_res := mimir_lint.lint_workspace(
		mimir_lint.Workspace_Lint_Options{
			targets            = targets[:],
			project_root       = cfg.project_root,
			tsconfig_path      = ts_path,
			lib_dir            = lib_dir,
			entry_points       = cfg.lint.entry_points,
			ignore             = eff_ignore_buf[:],
			boundaries         = cfg.boundaries,
			base_rules         = base_rules,
			parts              = ws_parts,
			fix_mode           = fix_mode,
			threads            = effective_threads,
			plugin_host        = &plugin_host,
			respect_gitignore        = cfg.workspace.respect_gitignore,
			write_fixes              = fix_mode != .None,
			warnings_as_errors       = cfg.lint.warnings_as_errors,
			filter_unused_to_targets = len(pos_paths) > 0,
			use_svelte               = cfg.check.svelte if cfg.has_check else false,
			use_astro          = cfg.check.astro if cfg.has_check else false,
			use_jsx            = cfg.check.jsx if cfg.has_check else false,
			skip_lib_check     = cfg.check.skip_lib_check if cfg.has_check else true,
		},
		allocator,
	)
	defer mimir_lint.workspace_lint_result_destroy(&ws_res)

	// 7. Report any file read/write errors on stderr.
	for &f in ws_res.files {
		if !f.has_io_error {
			continue
		}
		if len(f.write_err) > 0 {
			_write_err_line(io_ctx.stderr, "error: failed to write '", f.rel_path, "': ", f.write_err)
		} else {
			_write_err_line(io_ctx.stderr, "error: failed to read '", f.rel_path, "': ", f.read_err)
		}
	}

	if stats_out != nil {
		stats_out.files_linted = ws_res.files_linted
		stats_out.files_fixed = ws_res.files_fixed
		stats_out.edits_applied = ws_res.edits_applied
		stats_out.total_errors = ws_res.total_errors
		stats_out.total_warnings = ws_res.total_warnings
	}

	// 8. Render diagnostics in deterministic file order (compact AI-agent-first format or JSONL).
	total_diags := 0
	for &f in ws_res.files {
		total_diags += len(f.diags.items)
	}
	for &ef in ws_res.extra_files {
		total_diags += len(ef.diags.items)
	}

	if total_diags > 0 && (!suppress_output || collector != nil) {
		combined: diag.Diag_Bag
		if diag.bag_init(&combined, diag.Bag_Options{unlimited = true, initial_cap = u32(total_diags)}, allocator) != .None {
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return .IO_Error
		}
		defer diag.bag_destroy(&combined)

		sources, s_err := make([dynamic]source.Source_File, 0, len(ws_res.files) + len(ws_res.extra_files), allocator)
		if s_err != .None {
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return .IO_Error
		}
		defer delete(sources)

		for &f in ws_res.files {
			if len(f.diags.items) == 0 {
				continue
			}
			if sf, sf_err := source.from_string(f.source_id, f.rel_path, f.source_text, {}); sf_err == nil {
				_, _ = append(&sources, sf)
			}
			for d in f.diags.items {
				diag.bag_push(&combined, d)
			}
		}
		for &ef in ws_res.extra_files {
			if len(ef.diags.items) == 0 {
				continue
			}
			if sf, sf_err := source.from_string(ef.source_id, ef.rel_path, ef.source_text, {}); sf_err == nil {
				_, _ = append(&sources, sf)
			}
			for d in ef.diags.items {
				diag.bag_push(&combined, d)
			}
		}

		if collector != nil {
			if !_verify_collector_push_bag_multi(collector, .Lint, &combined, sources[:], allocator) {
				_write_err_line(io_ctx.stderr, "error: out of memory")
				return .IO_Error
			}
		} else {
			fmt_err := diag.format_bag_jsonl_multi(io_ctx.stdout, &combined, sources[:]) if json_mode else diag.format_bag_compact_multi(io_ctx.stdout, &combined, sources[:])
			if fmt_err != .None {
				return .IO_Error
			}
		}
	} else if ws_res.io_errors == 0 && !suppress_output && collector == nil {
		if _emit_lint_ok_summary(io_ctx.stdout, ws_res.files_linted, ws_res.files_fixed, ws_res.edits_applied, json_mode) != .Ok {
			return .IO_Error
		}
	}

	if emit_notices && !json_mode && !suppress_output && collector == nil {
		_maybe_emit_css_order_notice(cfg, io_ctx, allocator)
	}

	if ws_res.io_errors > 0 {
		return .IO_Error
	}
	if ws_res.total_errors > 0 {
		return .Diag_Error
	}
	return .Ok
}

// =============================================================================
// Shared Plugin Error Renderer (used by both `lint` and `validate`)
// =============================================================================

@(private = "package", require_results)
_render_plugin_load_errors :: proc(
	errors: []lint_plugin.Plugin_Load_Error,
	io_ctx: Run_IO,
	json_mode: bool,
) -> io.Error {
	for e in errors {
		if json_mode {
			d := diag.Diagnostic{
				span      = sp.SPAN_EMPTY,
				source_id = sp.SOURCE_ID_FIRST,
				code      = e.code,
				severity  = .Error,
				tag       = _plugin_error_tag(e.code),
				found     = e.plugin_path,
				hint      = e.message,
			}
			sf, _ := source.from_string(sp.SOURCE_ID_FIRST, e.plugin_path, "", {})
			diag.format_jsonl(io_ctx.stdout, &d, &sf) or_return
		} else {
			_write_str(io_ctx.stderr, "E ") or_return
			diag.code_write(io_ctx.stderr, e.code) or_return
			_write_str(io_ctx.stderr, " ") or_return
			_write_str(io_ctx.stderr, _plugin_error_tag(e.code)) or_return
			_write_str(io_ctx.stderr, ": ") or_return
			_write_str(io_ctx.stderr, e.message) or_return
			_write_str(io_ctx.stderr, "\n") or_return
		}
	}
	return .None
}

// =============================================================================
// Internal Helpers
// =============================================================================

@(private = "file", require_results)
_plugin_error_tag :: proc "contextless" (code: diag.Diag_Code) -> string {
	switch code {
	case lint_core.DIAG_X_LINT_UNREGISTERED_PLUGIN:
		return "plugin/unregistered"
	case lint_core.DIAG_X_LINT_PLUGIN_PATH_ESCAPE:
		return "plugin/path-escape"
	case lint_core.DIAG_X_LINT_PLUGIN_NOT_FOUND:
		return "plugin/not-found"
	case lint_core.DIAG_X_LINT_PLUGIN_BUILD_FAILED:
		return "plugin/build-failed"
	case lint_core.DIAG_X_LINT_PLUGIN_LOAD_FAILED:
		return "plugin/load-failed"
	case lint_core.DIAG_X_LINT_PLUGIN_ABI_MISMATCH:
		return "plugin/abi-mismatch"
	}
	return "plugin/error"
}

@(private = "file", require_results)
_parse_only_parts :: proc "contextless" (raw: string) -> (mask: lint_core.Lint_Domain_Mask, bad_part: string, ok: bool) {
	if len(raw) == 0 {
		return {}, "", false
	}
	start := 0
	for i := 0; i <= len(raw); i += 1 {
		if i < len(raw) && raw[i] != ',' {
			continue
		}
		part := _trim_ascii_ws(raw[start:i])
		start = i + 1
		switch part {
		case "rules":
			mask += {.Rules}
		case "type-aware":
			mask += {.Type_Aware}
		case "typos":
			mask += {.Typos}
		case "unused":
			mask += {.Unused}
		case "arch":
			mask += {.Arch}
		case "plugins":
			mask += {.Plugins}
		case:
			return {}, part, false
		}
	}
	if mask == {} {
		return {}, raw, false
	}
	return mask, "", true
}

@(private = "file", require_results)
_trim_ascii_ws :: proc "contextless" (s: string) -> string {
	lo := 0
	hi := len(s)
	for lo < hi && (s[lo] == ' ' || s[lo] == '\t') {
		lo += 1
	}
	for hi > lo && (s[hi - 1] == ' ' || s[hi - 1] == '\t') {
		hi -= 1
	}
	return s[lo:hi]
}

@(private = "file", require_results)
_emit_lint_ok_summary :: proc(
	w: io.Writer,
	files_linted: int,
	files_fixed: int,
	edits_applied: int,
	json_mode: bool,
) -> Exit_Code {
	if json_mode {
		return .Ok
	}
	n_buf: [24]u8 = ---
	f_buf: [24]u8 = ---
	e_buf: [24]u8 = ---
	if _write_str(w, "ok: linted ") != .None ||
		_write_str(w, strconv.write_int(n_buf[:], i64(files_linted), 10)) != .None ||
		_write_str(w, " files") != .None {
		return .IO_Error
	}
	if files_fixed > 0 {
		if _write_str(w, ", fixed ") != .None ||
			_write_str(w, strconv.write_int(f_buf[:], i64(files_fixed), 10)) != .None ||
			_write_str(w, " files (") != .None ||
			_write_str(w, strconv.write_int(e_buf[:], i64(edits_applied), 10)) != .None ||
			_write_str(w, " edits)") != .None {
			return .IO_Error
		}
	}
	if _write_str(w, " (0 errors, 0 warnings)\n") != .None {
		return .IO_Error
	}
	return .Ok
}

@(private = "file", require_results)
_collect_lint_targets :: proc(
	pos_paths: []string,
	cfg: ^config.Config,
	base_rules: ^lint_core.Rule_Config,
	cli_parts: lint_core.Lint_Domain_Mask,
	norm_root: string,
	io_ctx: Run_IO,
	targets_arena: ^arena.Arena,
	allocator: mem.Allocator,
) -> (
	targets: [dynamic]mimir_lint.Workspace_Target,
	code: Exit_Code,
) {
	if len(pos_paths) > 0 {
		out, o_err := make([dynamic]mimir_lint.Workspace_Target, 0, max(16, len(pos_paths)), allocator)
		if o_err != .None {
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return {}, .IO_Error
		}
		ok_out := false
		defer if !ok_out {
			delete(out)
		}

		seen, s_err := make(map[string]struct{}, max(16, len(pos_paths) * 2), allocator)
		if s_err != .None {
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return {}, .IO_Error
		}
		defer delete(seen)

		for raw_arg in pos_paths {
			resolved, res_owned, res_ok := _resolve_path_from_dir(io_ctx.cwd, raw_arg, allocator)
			if !res_ok {
				_write_err_line(io_ctx.stderr, "error: failed to resolve path '", raw_arg, "'")
				return {}, .IO_Error
			}
			defer if res_owned {
				delete(resolved, allocator)
			}

			if !os.exists(resolved) {
				_write_err_line(io_ctx.stderr, "error: path not found: '", raw_arg, "'")
				return {}, .Usage_Or_Config
			}

			if os.is_directory(resolved) {
				cache_rel := cfg.workspace.cache_dir if len(cfg.workspace.cache_dir) > 0 else config.DEFAULT_WORKSPACE_CACHE_DIR
				skip_dirs := [1]string{cache_rel}
				wres, werr := workspace.walk_workspace(workspace.Walk_Options{
					root_dir          = resolved,
					project_root      = cfg.project_root,
					ignore            = cfg.workspace.ignore,
					skip_rel_dirs     = skip_dirs[:],
					respect_gitignore = cfg.workspace.respect_gitignore,
				}, allocator)
				if werr != .None {
					_write_err_line(io_ctx.stderr, "error: failed to walk directory '", raw_arg, "'")
					return {}, .Usage_Or_Config if werr == .Invalid_Glob else .IO_Error
				}
				defer workspace.walk_result_destroy(&wres)

				for entry in wres.entries {
					dialect := mimir_lint.detect_dialect(entry.abs_path)
					if !mimir_lint.is_lintable_dialect(dialect) {
						continue
					}
					if _, dup := seen[entry.abs_path]; dup {
						continue
					}
					owned_abs, abs_err := arena.alloc_string(targets_arena, entry.abs_path)
					if abs_err != nil {
						_write_err_line(io_ctx.stderr, "error: out of memory")
						return {}, .IO_Error
					}
					rel := _lint_rel_or_orig_path(norm_root, owned_abs)
					seen[owned_abs] = {}
					if _, a_err := append(&out, mimir_lint.Workspace_Target{
						abs_path = owned_abs,
						rel_path = rel,
						dialect  = dialect,
						opts     = mimir_lint.resolve_file_options(cfg, base_rules, rel, cli_parts),
					}); a_err != .None {
						_write_err_line(io_ctx.stderr, "error: out of memory")
						return {}, .IO_Error
					}
				}
			} else {
				abs_raw, abs_err := os.get_absolute_path(resolved, allocator)
				if abs_err != nil {
					_write_err_line(io_ctx.stderr, "error: failed to resolve absolute path for '", raw_arg, "'")
					return {}, .IO_Error
				}
				defer delete(abs_raw, allocator)

				owned_abs, norm_ok := _lint_alloc_norm_slashes_arena(targets_arena, abs_raw)
				if !norm_ok {
					_write_err_line(io_ctx.stderr, "error: out of memory")
					return {}, .IO_Error
				}
				dialect := mimir_lint.detect_dialect(owned_abs)
				if !mimir_lint.is_lintable_dialect(dialect) {
					continue
				}
				if _, dup := seen[owned_abs]; dup {
					continue
				}
				rel := _lint_rel_or_orig_path(norm_root, owned_abs)
				seen[owned_abs] = {}
				if _, a_err := append(&out, mimir_lint.Workspace_Target{
					abs_path = owned_abs,
					rel_path = rel,
					dialect  = dialect,
					opts     = mimir_lint.resolve_file_options(cfg, base_rules, rel, cli_parts),
				}); a_err != .None {
					_write_err_line(io_ctx.stderr, "error: out of memory")
					return {}, .IO_Error
				}
			}
		}

		if len(out) > 1 {
			slice.sort_by(out[:], proc(a, b: mimir_lint.Workspace_Target) -> bool {
				if a.rel_path != b.rel_path {
					return a.rel_path < b.rel_path
				}
				return a.abs_path < b.abs_path
			})
		}

		ok_out = true
		return out, .Ok
	}

	// Full workspace walk using [workspace] config.
	cache_rel := cfg.workspace.cache_dir if len(cfg.workspace.cache_dir) > 0 else config.DEFAULT_WORKSPACE_CACHE_DIR
	skip_dirs := [1]string{cache_rel}
	wres, werr := workspace.walk_workspace(workspace.Walk_Options{
		root_dir          = cfg.project_root,
		include           = cfg.workspace.include,
		ignore            = cfg.workspace.ignore,
		skip_rel_dirs     = skip_dirs[:],
		respect_gitignore = cfg.workspace.respect_gitignore,
	}, allocator)
	if werr != .None {
		_write_err_line(io_ctx.stderr, "error: failed to walk workspace root '", cfg.project_root, "'")
		return {}, .Usage_Or_Config if werr == .Invalid_Glob else .IO_Error
	}
	defer workspace.walk_result_destroy(&wres)

	out, o_err := make([dynamic]mimir_lint.Workspace_Target, 0, len(wres.entries), allocator)
	if o_err != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return {}, .IO_Error
	}
	ok_out := false
	defer if !ok_out {
		delete(out)
	}

	for entry in wres.entries {
		dialect := mimir_lint.detect_dialect(entry.abs_path)
		if !mimir_lint.is_lintable_dialect(dialect) {
			continue
		}
		owned_abs, abs_err := arena.alloc_string(targets_arena, entry.abs_path)
		if abs_err != nil {
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return {}, .IO_Error
		}
		owned_rel, rel_err := arena.alloc_string(targets_arena, entry.rel_path)
		if rel_err != nil {
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return {}, .IO_Error
		}
		if _, a_err := append(&out, mimir_lint.Workspace_Target{
			abs_path = owned_abs,
			rel_path = owned_rel,
			dialect  = dialect,
			opts     = mimir_lint.resolve_file_options(cfg, base_rules, owned_rel, cli_parts),
		}); a_err != .None {
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return {}, .IO_Error
		}
	}

	ok_out = true
	return out, .Ok
}

@(private = "file", require_results)
_lint_normalize_dir_slashes :: proc(dir: string, allocator: mem.Allocator) -> (norm: string, owned: bool) {
	if len(dir) == 0 {
		return "", false
	}
	has_bs := false
	for i in 0 ..< len(dir) {
		if dir[i] == '\\' {
			has_bs = true
			break
		}
	}
	if !has_bs {
		end := len(dir)
		for end > 1 && dir[end - 1] == '/' {
			end -= 1
		}
		return dir[:end], false
	}
	buf, err := make([]u8, len(dir), allocator)
	if err != .None {
		return dir, false
	}
	for i in 0 ..< len(dir) {
		buf[i] = '/' if dir[i] == '\\' else dir[i]
	}
	end := len(buf)
	for end > 1 && buf[end - 1] == '/' {
		end -= 1
	}
	return string(buf[:end]), true
}

@(private = "file", require_results)
_lint_alloc_norm_slashes_arena :: proc(a: ^arena.Arena, raw: string) -> (string, bool) {
	buf, err := arena.alloc_slice(a, u8, len(raw))
	if err != nil {
		return "", false
	}
	for i in 0 ..< len(raw) {
		buf[i] = '/' if raw[i] == '\\' else raw[i]
	}
	return string(buf), true
}

@(private = "file", require_results)
_lint_cache_dir_ignore_glob :: proc(cache_rel: string, allocator: mem.Allocator) -> (string, bool) {
	trimmed := strings.trim(cache_rel, "/\\")
	for strings.has_prefix(trimmed, "./") {
		trimmed = trimmed[2:]
	}
	if len(trimmed) == 0 || trimmed == "." {
		return "", false
	}
	sb: strings.Builder
	if _, err := strings.builder_init_len_cap(&sb, 0, len(trimmed) + 8, allocator); err != .None {
		return "", false
	}
	for i in 0 ..< len(trimmed) {
		ch := '/' if trimmed[i] == '\\' else trimmed[i]
		switch ch {
		case '*', '?', '[', ']', '{', '}', '\\':
			strings.write_byte(&sb, '\\')
			strings.write_byte(&sb, ch)
		case:
			strings.write_byte(&sb, ch)
		}
	}
	strings.write_string(&sb, "/**")
	return strings.to_string(sb), true
}

@(private = "file", require_results)
_lint_rel_or_orig_path :: proc "contextless" (norm_root: string, path: string) -> string {
	if len(norm_root) > 0 && norm_root != "/" && len(path) > len(norm_root) + 1 {
		if path[:len(norm_root)] == norm_root && path[len(norm_root)] == '/' {
			return path[len(norm_root) + 1:]
		}
	}
	return path
}
