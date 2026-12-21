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
import ir "mimir_fmt:ir"
import lint_core "mimir_lint:core"
import lint_plugin "mimir_lint:plugin"
import mimir_map "mimir_map:."
import config "../config"
import mimir_lint "../lint"
import workspace "../workspace"

// =============================================================================
// Shared Diagnostic Collector (reused across fmt, check, and lint phases)
// =============================================================================

@(private = "package")
_Verify_Phase :: enum u8 {
	Fmt   = 0,
	Check = 1,
	Lint  = 2,
}

@(private = "package")
_Verify_Diag_Item :: struct {
	phase:    _Verify_Phase,
	file:     string,
	line:     u32,
	col:      u32,
	code:     diag.Diag_Code,
	severity: diag.Severity,
	rendered: string,
}

@(private = "package")
_Verify_Diag_Collector :: struct {
	text_arena: arena.Arena,
	items:      [dynamic]_Verify_Diag_Item,
	json_mode:  bool,
}

@(private = "file")
_Verify_Scope :: enum u8 {
	Full    = 0,
	Changed = 1,
	Paths   = 2,
}

@(private = "file")
_Verify_Escalation_Reason :: enum u8 {
	None = 0,
	Config_Or_Manifest,
	Deleted_Or_Renamed,
	Map_Unavailable,
}

@(private = "file")
_Verify_Parse_Domain :: enum u8 {
	None    = 0,
	JS_TS   = 1,
	Host    = 2,
	CSS     = 3,
	Data    = 4,
	Generic = 5,
}

@(private = "package")
_Verify_Summary :: struct {
	ok:                bool,
	scope:             _Verify_Scope,
	escalated:         bool,
	escalation_reason: _Verify_Escalation_Reason,
	zero_changed:      bool,
	changed_files:     int,
	impacted_files:    int,
	fmt_unformatted:   int,
	fmt_errors:        int,
	check_errors:      int,
	lint_errors:       int,
	lint_warnings:     int,
	total_errors:      int,
	total_warnings:    int,
	fixed_lint:        int,
	fixed_fmt:         int,
	unused_skipped:    bool,
}

@(private = "file")
_Verify_Exact_Key :: struct {
	file:     string,
	line:     u32,
	col:      u32,
	code:     diag.Diag_Code,
	rendered: string,
}

@(private = "file")
_Verify_File_Line_Domain_Key :: struct {
	file:   string,
	line:   u32,
	domain: _Verify_Parse_Domain,
}

@(private = "package", require_results)
_verify_collector_init :: proc(
	c: ^_Verify_Diag_Collector,
	json_mode: bool,
	allocator: mem.Allocator,
) -> bool {
	if a_err := arena.init(&c.text_arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 256 * mem.Kilobyte,
	}); a_err != nil {
		return false
	}
	items, i_err := make([dynamic]_Verify_Diag_Item, 0, 32, allocator)
	if i_err != .None {
		arena.destroy(&c.text_arena)
		return false
	}
	c.items = items
	c.json_mode = json_mode
	return true
}

@(private = "package")
_verify_collector_destroy :: proc(c: ^_Verify_Diag_Collector) {
	delete(c.items)
	arena.destroy(&c.text_arena)
	c^ = {}
}

@(private = "file", require_results)
_verify_lookup_source :: proc "contextless" (
	sources: []source.Source_File,
	sid: sp.Source_Id,
) -> ^source.Source_File {
	if sid == sp.SOURCE_ID_NONE {
		return nil
	}
	for i in 0 ..< len(sources) {
		if sources[i].id == sid {
			return &sources[i]
		}
	}
	return nil
}

@(private = "package", require_results)
_verify_collector_push_diag :: proc(
	c: ^_Verify_Diag_Collector,
	phase: _Verify_Phase,
	d: ^diag.Diagnostic,
	sf: ^source.Source_File,
	sources: []source.Source_File,
	allocator: mem.Allocator,
) -> bool {
	if c == nil || d == nil {
		return true
	}

	primary_sf := sf
	if primary_sf == nil && len(sources) > 0 {
		primary_sf = _verify_lookup_source(sources, d.source_id)
	}

	line: u32 = 0
	col: u32 = 0
	file_path := ""
	if primary_sf != nil {
		file_path = primary_sf.path
		if !sp.is_none(d.span) {
			lc := source.offset_to_line_col(primary_sf, d.span.start)
			line = lc.line + 1
			col = lc.col_utf16 + 1
		}
	}

	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	defer strings.builder_destroy(&sb)
	w := strings.to_writer(&sb)

	fmt_err: io.Error
	if len(sources) > 0 {
		fmt_err = diag.format_jsonl_multi(w, d, sources) if c.json_mode else diag.format_compact_multi(w, d, sources)
	} else {
		fmt_err = diag.format_jsonl(w, d, primary_sf) if c.json_mode else diag.format_compact(w, d, primary_sf)
	}
	if fmt_err != .None {
		return false
	}

	owned_file := ""
	if len(file_path) > 0 {
		f_copy, f_err := arena.alloc_string(&c.text_arena, file_path)
		if f_err != nil {
			return false
		}
		owned_file = f_copy
	}

	owned_rendered, r_err := arena.alloc_string(&c.text_arena, strings.to_string(sb))
	if r_err != nil {
		return false
	}

	if _, a_err := append(&c.items, _Verify_Diag_Item{
		phase    = phase,
		file     = owned_file,
		line     = line,
		col      = col,
		code     = d.code,
		severity = d.severity,
		rendered = owned_rendered,
	}); a_err != .None {
		return false
	}
	return true
}

@(private = "package", require_results)
_verify_collector_push_bag :: proc(
	c: ^_Verify_Diag_Collector,
	phase: _Verify_Phase,
	bag: ^diag.Diag_Bag,
	sf: ^source.Source_File,
	allocator: mem.Allocator,
) -> bool {
	if c == nil || bag == nil {
		return true
	}
	for &d in bag.items {
		if !_verify_collector_push_diag(c, phase, &d, sf, nil, allocator) {
			return false
		}
	}
	return true
}

@(private = "package", require_results)
_verify_collector_push_bag_multi :: proc(
	c: ^_Verify_Diag_Collector,
	phase: _Verify_Phase,
	bag: ^diag.Diag_Bag,
	sources: []source.Source_File,
	allocator: mem.Allocator,
) -> bool {
	if c == nil || bag == nil {
		return true
	}
	for &d in bag.items {
		primary_sf := _verify_lookup_source(sources, d.source_id)
		if !_verify_collector_push_diag(c, phase, &d, primary_sf, sources, allocator) {
			return false
		}
	}
	return true
}

// =============================================================================
// Command Entry: `mimir verify [paths...] [flags]`
// =============================================================================

@(private = "package", require_results)
_cmd_verify :: proc(
	args: []string,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	// Reject NUL bytes in any CLI argument upfront.
	for arg in args {
		if _str_has_nul(arg) {
			_write_err_line(io_ctx.stderr, "error: argument must not contain NUL bytes")
			return .Usage_Or_Config
		}
	}

	explicit_cfg := ""
	flag_fix := false
	flag_fix_unsafe := false
	flag_changed := false
	has_base := false
	base_ref := ""
	no_fmt := false
	no_check := false
	no_lint := false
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
				_, err := write_command_help(io_ctx.stdout, "verify")
				return .IO_Error if err != .None else .Ok
			}
			if arg == "--fix" {
				flag_fix = true
				continue
			}
			if arg == "--fix-unsafe" {
				flag_fix_unsafe = true
				continue
			}
			if arg == "--changed" {
				flag_changed = true
				continue
			}
			if arg == "--no-fmt" {
				no_fmt = true
				continue
			}
			if arg == "--no-check" {
				no_check = true
				continue
			}
			if arg == "--no-lint" {
				no_lint = true
				continue
			}
			if arg == "--json" {
				json_mode = true
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--base"); matched {
				if !ok {
					_write_err_line(io_ctx.stderr, "error: '--base' requires a non-empty git ref")
					return .Usage_Or_Config
				}
				if val[0] == '-' {
					_write_err_line(io_ctx.stderr, "error: invalid '--base' ref '", val, "' (must not start with '-')")
					return .Usage_Or_Config
				}
				has_base = true
				base_ref = val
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
				_write_err_line(io_ctx.stderr, "error: unknown flag '", arg, "' for 'verify'; run 'mimir help verify'")
				return .Usage_Or_Config
			}
		}

		if _, app_err := append(&pos_paths, arg); app_err != .None {
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return .IO_Error
		}
	}

	// Strict flag combination validation (exit 2).
	if flag_fix && flag_fix_unsafe {
		_write_err_line(io_ctx.stderr, "error: '--fix' and '--fix-unsafe' cannot be combined")
		return .Usage_Or_Config
	}
	if has_base && !flag_changed {
		_write_err_line(io_ctx.stderr, "error: '--base' requires '--changed'")
		return .Usage_Or_Config
	}
	if flag_changed && len(pos_paths) > 0 {
		_write_err_line(io_ctx.stderr, "error: '--changed' cannot be combined with positional paths")
		return .Usage_Or_Config
	}
	if no_fmt && no_check && no_lint {
		_write_err_line(io_ctx.stderr, "error: nothing to verify ('--no-fmt', '--no-check', and '--no-lint' cannot all be set)")
		return .Usage_Or_Config
	}

	// 1. Discover and strictly validate mimir.toml ONCE.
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

	run_fmt := !no_fmt && cfg.has_fmt
	run_check := !no_check && cfg.has_check
	run_lint := !no_lint && cfg.has_lint

	if !run_fmt && !run_check && !run_lint {
		if !cfg.has_fmt && !cfg.has_check && !cfg.has_lint {
			_write_err_line(io_ctx.stderr, "error: none of [fmt], [check], or [lint] are configured in mimir.toml")
		} else {
			_write_err_line(io_ctx.stderr, "error: nothing to verify (all configured phases disabled by flags)")
		}
		return .Usage_Or_Config
	}

	// Pre-validate all enabled sub-phase configurations (fmt order files, check tsconfig/lib_dir,
	// lint rules/plugins) BEFORE Phase 1 `--fix` writes any files to disk!
	if pre_code := _prevalidate_verify_phases(&cfg, run_fmt, run_check, run_lint, json_mode, io_ctx, allocator); pre_code != .Ok {
		return pre_code
	}

	effective_threads := threads_override if has_threads_override else cfg.workspace.threads

	// 2. Resolve verification scope (Full / Changed + blast-radius / Explicit Paths).
	scope_arena: arena.Arena
	if a_err := arena.init(&scope_arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 256 * mem.Kilobyte,
	}); a_err != nil {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	defer arena.destroy(&scope_arena)

	scoped_paths, sp_err := make([dynamic]string, 0, 16, allocator)
	if sp_err != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	defer delete(scoped_paths)

	summary := _Verify_Summary{
		scope = .Full,
	}

	if flag_changed {
		changed_res, changed_code := _resolve_changed_scope(
			&cfg,
			has_base,
			base_ref,
			effective_threads,
			&scope_arena,
			&scoped_paths,
			io_ctx,
			allocator,
		)
		if changed_code != .Ok {
			return changed_code
		}
		summary.changed_files = changed_res.changed_files
		summary.impacted_files = changed_res.impacted_files
		summary.escalated = changed_res.escalated
		summary.escalation_reason = changed_res.escalation_reason

		if changed_res.escalated {
			summary.scope = .Full
			clear(&scoped_paths)
		} else {
			summary.scope = .Changed
			if len(scoped_paths) == 0 {
				summary.ok = true
				summary.zero_changed = true
				summary.unused_skipped = run_lint
				if _write_verify_summary(io_ctx.stdout, &summary, json_mode) != .None {
					return .IO_Error
				}
				return .Ok
			}
		}
	} else if len(pos_paths) > 0 {
		summary.scope = .Paths
		seen_pos, seen_err := make(map[string]struct{}, max(16, len(pos_paths) * 2), allocator)
		if seen_err != .None {
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return .IO_Error
		}
		defer delete(seen_pos)

		for raw_arg in pos_paths {
			rel, escaped, norm_ok := _normalize_path_within_root(raw_arg, start_dir, cfg.project_root, allocator)
			if !norm_ok {
				_write_err_line(io_ctx.stderr, "error: failed to resolve path '", raw_arg, "'")
				return .IO_Error
			}
			defer if len(rel) > 0 {
				delete(rel, allocator)
			}
			if escaped {
				_write_err_line(io_ctx.stderr, "error: path '", raw_arg, "' escapes project root")
				return .Usage_Or_Config
			}

			abs_target := cfg.project_root
			abs_owned := false
			if len(rel) > 0 {
				joined, j_err := os.join_path({cfg.project_root, rel}, allocator)
				if j_err != .None {
					_write_err_line(io_ctx.stderr, "error: out of memory")
					return .IO_Error
				}
				abs_target = joined
				abs_owned = true
			}
			defer if abs_owned {
				delete(abs_target, allocator)
			}

			if !os.exists(abs_target) {
				_write_err_line(io_ctx.stderr, "error: path not found: '", raw_arg, "'")
				return .Usage_Or_Config
			}

			if _, dup := seen_pos[abs_target]; dup {
				continue
			}
			owned_abs, c_err := arena.alloc_string(&scope_arena, abs_target)
			if c_err != nil {
				_write_err_line(io_ctx.stderr, "error: out of memory")
				return .IO_Error
			}
			seen_pos[owned_abs] = {}
			if _, a_err := append(&scoped_paths, owned_abs); a_err != .None {
				_write_err_line(io_ctx.stderr, "error: out of memory")
				return .IO_Error
			}
		}
	}

	// Build filtered check paths when scoped so non-TS/JS/Svelte/Astro files (e.g. CSS/JSON)
	// are not passed directly to `program_load_files`.
	check_paths, cp_err := make([dynamic]string, 0, len(scoped_paths), allocator)
	if cp_err != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	defer delete(check_paths)

	if run_check && len(scoped_paths) > 0 {
		norm_root, norm_root_owned := _verify_normalize_dir_slashes(cfg.project_root, allocator)
		defer if norm_root_owned {
			delete(norm_root, allocator)
		}
		for p in scoped_paths {
			if os.is_directory(p) {
				if _, a_err := append(&check_paths, p); a_err != .None {
					_write_err_line(io_ctx.stderr, "error: out of memory")
					return .IO_Error
				}
				continue
			}
			rel_p := _verify_rel_or_orig_path(norm_root, p)
			kind := workspace.classify_path(p)
			if _is_checkable_kind(&cfg, rel_p, kind) {
				if _, a_err := append(&check_paths, p); a_err != .None {
					_write_err_line(io_ctx.stderr, "error: out of memory")
					return .IO_Error
				}
			}
		}
	}

	phase_io := io_ctx
	phase_io.cwd = cfg.project_root

	unused_skipped := summary.scope == .Changed && run_lint
	summary.unused_skipped = unused_skipped

	lint_parts := lint_core.LINT_PARTS_ALL
	if unused_skipped {
		lint_parts -= {.Unused}
	}

	// 3. Phase 1 (Fix pass): ONLY when `--fix` or `--fix-unsafe`.
	// Order: lint auto-fixes FIRST, then fmt --write so fixed code is formatted cleanly.
	if flag_fix || flag_fix_unsafe {
		if run_lint {
			fix_mode := lint_core.Fix_Mode.Include_Suggestions if flag_fix_unsafe else lint_core.Fix_Mode.Safe_Only
			lint_fix_stats: _Lint_Run_Stats
			fix_code := _run_lint_with_config(
				&cfg,
				scoped_paths[:],
				fix_mode,
				lint_parts,
				json_mode,
				has_threads_override,
				threads_override,
				emit_notices = false,
				suppress_output = true,
				collector = nil,
				stats_out = &lint_fix_stats,
				io_ctx = phase_io,
				allocator = allocator,
			)
			if fix_code == .Usage_Or_Config || fix_code == .IO_Error {
				return fix_code
			}
			summary.fixed_lint = lint_fix_stats.files_fixed
		}

		if run_fmt {
			fmt_fix_stats: _Fmt_Run_Stats
			fmt_fix_code := _run_fmt_with_config(
				&cfg,
				scoped_paths[:],
				.Write,
				json_mode,
				has_threads_override,
				threads_override,
				has_stdin = false,
				stdin_filename = "",
				emit_notices = false,
				suppress_output = true,
				collector = nil,
				stats_out = &fmt_fix_stats,
				io_ctx = phase_io,
				allocator = allocator,
			)
			if fmt_fix_code == .Usage_Or_Config || fmt_fix_code == .IO_Error {
				return fmt_fix_code
			}
			summary.fixed_fmt = fmt_fix_stats.changed_count
		}
	}

	// 4. Phase 2 (Verify pass): ALWAYS runs on the final on-disk state.
	collector: _Verify_Diag_Collector
	if !_verify_collector_init(&collector, json_mode, allocator) {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	defer _verify_collector_destroy(&collector)

	if run_fmt {
		fmt_code := _run_fmt_with_config(
			&cfg,
			scoped_paths[:],
			.Check,
			json_mode,
			has_threads_override,
			threads_override,
			has_stdin = false,
			stdin_filename = "",
			emit_notices = false,
			suppress_output = true,
			collector = &collector,
			stats_out = nil,
			io_ctx = phase_io,
			allocator = allocator,
		)
		if fmt_code == .Usage_Or_Config || fmt_code == .IO_Error {
			return fmt_code
		}
	}

	if run_check && (len(scoped_paths) == 0 || len(check_paths) > 0) {
		target_check_paths := check_paths[:] if len(scoped_paths) > 0 else nil
		chk_code := _run_check_with_config(
			&cfg,
			target_check_paths,
			json_mode,
			has_threads_override,
			threads_override,
			collector = &collector,
			stats_out = nil,
			io_ctx = phase_io,
			allocator = allocator,
		)
		if chk_code == .Usage_Or_Config || chk_code == .IO_Error {
			return chk_code
		}
	}

	if run_lint {
		lnt_code := _run_lint_with_config(
			&cfg,
			scoped_paths[:],
			.None,
			lint_parts,
			json_mode,
			has_threads_override,
			threads_override,
			emit_notices = false,
			suppress_output = true,
			collector = &collector,
			stats_out = nil,
			io_ctx = phase_io,
			allocator = allocator,
		)
		if lnt_code == .Usage_Or_Config || lnt_code == .IO_Error {
			return lnt_code
		}
	}

	// 5. Deduplicate across fmt/check/lint, emit diagnostics, and emit final summary.
	emit_code := _verify_dedup_and_emit(&collector, &summary, io_ctx.stdout, json_mode, allocator)
	if emit_code != .Ok {
		return emit_code
	}

	return .Diag_Error if !summary.ok else .Ok
}

// =============================================================================
// Sub-Phase Pre-Validation (Fail-Fast Before Any `--fix` Writes to Disk)
// =============================================================================

@(private = "file", require_results)
_prevalidate_verify_phases :: proc(
	cfg: ^config.Config,
	run_fmt: bool,
	run_check: bool,
	run_lint: bool,
	json_mode: bool,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	if run_fmt {
		order_reg, order_code := _load_and_validate_fmt_orders(
			cfg,
			io_ctx,
			json_mode,
			emit_notices = false,
			allocator = allocator,
		)
		_fmt_order_registry_destroy(&order_reg)
		if order_code != .Ok {
			return order_code
		}
	}

	if run_check {
		if len(cfg.check.tsconfig) > 0 {
			ts_path, ts_owned, ts_ok := _resolve_path_from_dir(cfg.project_root, cfg.check.tsconfig, allocator)
			if !ts_ok {
				_write_err_line(io_ctx.stderr, "error: failed to resolve check.tsconfig path")
				return .IO_Error
			}
			defer if ts_owned {
				delete(ts_path, allocator)
			}
			if !os.is_file(ts_path) {
				_write_err_line(io_ctx.stderr, "error: tsconfig not found: '", ts_path, "'")
				return .Usage_Or_Config
			}
		}
		if len(cfg.check.lib_dir) > 0 {
			lib_path, lib_owned, lib_ok := _resolve_path_from_dir(cfg.project_root, cfg.check.lib_dir, allocator)
			if !lib_ok {
				_write_err_line(io_ctx.stderr, "error: failed to resolve check.lib_dir")
				return .IO_Error
			}
			defer if lib_owned {
				delete(lib_path, allocator)
			}
			if !os.is_directory(lib_path) {
				_write_err_line(io_ctx.stderr, "error: check.lib_dir does not exist or is not a directory: '", lib_path, "'")
				return .Usage_Or_Config
			}
		}
	}

	if run_lint {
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

		plug_errs, pe_err := make([dynamic]lint_plugin.Plugin_Load_Error, 0, 4, allocator)
		if pe_err != .None {
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return .IO_Error
		}
		defer lint_plugin.plugin_load_errors_destroy(&plug_errs, allocator)

		plug_opts := lint_plugin.default_plugin_host_options(cfg.project_root, cfg.lint.plugins)
		plugin_host, plug_ok := lint_plugin.plugin_host_load(plug_opts, &plug_errs, allocator)
		lint_plugin.plugin_host_destroy(&plugin_host)
		if !plug_ok {
			if _render_plugin_load_errors(plug_errs[:], io_ctx, json_mode) != .None {
				return .IO_Error
			}
			return .Usage_Or_Config
		}
	}

	return .Ok
}

// =============================================================================
// Git `--changed` + `mimir map` Blast-Radius Scoping
// =============================================================================

@(private = "file")
_Changed_Scope_Result :: struct {
	changed_files:     int,
	impacted_files:    int,
	escalated:         bool,
	escalation_reason: _Verify_Escalation_Reason,
}

@(private = "file", require_results)
_resolve_changed_scope :: proc(
	cfg: ^config.Config,
	has_base: bool,
	base_ref: string,
	effective_threads: int,
	scope_arena: ^arena.Arena,
	out_scoped_paths: ^[dynamic]string,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> (
	res: _Changed_Scope_Result,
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
	git_root := _trim_trailing_newlines(string(top_stdout))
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
		err_msg := _trim_trailing_newlines(string(st_stderr))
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

	if has_base {
		diff_range, dr_err := strings.concatenate({base_ref, "...HEAD"}, allocator)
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
			err_msg := _trim_trailing_newlines(string(diff_stderr))
			if len(err_msg) > 0 {
				_write_err_line(io_ctx.stderr, "error: 'git diff' failed for base '", base_ref, "': ", err_msg)
			} else {
				_write_err_line(io_ctx.stderr, "error: 'git diff' failed for base '", base_ref, "'")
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
	has_include := len(cfg.workspace.include) > 0

	seen_all, sa_err := make(map[string]struct{}, max(16, len(raw_git_paths) * 2), allocator)
	if sa_err != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return {}, .IO_Error
	}
	defer delete(seen_all)

	changed_set, cs_err := make(map[string]struct{}, max(16, len(raw_git_paths) * 2), allocator)
	if cs_err != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return {}, .IO_Error
	}
	defer delete(changed_set)

	changed_rels, cr_err := make([dynamic]string, 0, len(raw_git_paths), allocator)
	if cr_err != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return {}, .IO_Error
	}
	defer delete(changed_rels)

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

		// Safety escalation checked BEFORE include/ignore filters so config/manifest/plugin edits always escalate.
		if _is_escalation_file(cfg, owned_rel) {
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
			// so broken importers are ALWAYS caught even on a cold `.mimir/cache`.
			res.escalated = true
			if res.escalation_reason == .None {
				res.escalation_reason = .Deleted_Or_Renamed
			}
			continue
		}

		changed_set[owned_rel] = {}
		if _, a_err := append(&changed_rels, owned_rel); a_err != .None {
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return {}, .IO_Error
		}
	}

	if res.escalated {
		res.changed_files = len(seen_all)
		return res, .Ok
	}

	res.changed_files = len(changed_rels)
	if len(changed_rels) == 0 {
		return res, .Ok
	}

	// 5. Expand reverse dependents (blast radius) in ONE synced session via `mimir_map.collect_impacted_files`.
	map_opts := mimir_map.Map_Options{
		project_root = cfg.project_root,
		cfg          = cfg,
		threads      = effective_threads,
	}

	raw_impacted, readonly_stale, map_err := mimir_map.collect_impacted_files(
		map_opts,
		changed_rels[:],
		10,
		allocator,
	)
	defer {
		for s in raw_impacted {
			delete(s, allocator)
		}
		delete(raw_impacted, allocator)
	}

	if map_err == .DB_Error || map_err == .Lock_Error || map_err == .Schema_Invalid || readonly_stale {
		_write_err_line(
			io_ctx.stderr,
			"warning: mimir map cache unavailable or read-only; escalating verify to full workspace",
		)
		res.escalated = true
		res.escalation_reason = .Map_Unavailable
		return res, .Ok
	}
	if map_err != .None {
		_write_err_line(io_ctx.stderr, "error: failed to compute blast radius via mimir map")
		return {}, .IO_Error
	}

	impacted_set, is_err := make(map[string]struct{}, max(16, len(raw_impacted) * 2), allocator)
	if is_err != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return {}, .IO_Error
	}
	defer delete(impacted_set)

	impacted_rels, ir_err := make([dynamic]string, 0, len(raw_impacted), allocator)
	if ir_err != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return {}, .IO_Error
	}
	defer delete(impacted_rels)

	for imp_path in raw_impacted {
		if len(imp_path) == 0 {
			continue
		}
		norm_imp, imp_escaped, imp_ok := _normalize_path_within_root(imp_path, cfg.project_root, cfg.project_root, allocator)
		if !imp_ok {
			_write_err_line(io_ctx.stderr, "error: failed to resolve impacted path '", imp_path, "'")
			return {}, .IO_Error
		}
		defer if len(norm_imp) > 0 {
			delete(norm_imp, allocator)
		}
		if imp_escaped || len(norm_imp) == 0 {
			continue
		}
		if _, in_changed := changed_set[norm_imp]; in_changed {
			continue
		}
		if _, in_imp := impacted_set[norm_imp]; in_imp {
			continue
		}
		if workspace.glob_set_matches(&ignore_set, norm_imp, false) {
			continue
		}

		abs_imp, ai_err := os.join_path({cfg.project_root, norm_imp}, allocator)
		if ai_err != .None {
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return {}, .IO_Error
		}
		imp_exists := os.is_file(abs_imp)
		delete(abs_imp, allocator)
		if !imp_exists {
			continue
		}

		owned_imp, oi_err := arena.alloc_string(scope_arena, norm_imp)
		if oi_err != nil {
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return {}, .IO_Error
		}
		impacted_set[owned_imp] = {}
		if _, a_err := append(&impacted_rels, owned_imp); a_err != .None {
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return {}, .IO_Error
		}
	}

	res.impacted_files = len(impacted_rels)

	// 6. Combine changed + impacted files into deterministic sorted absolute paths.
	all_rels, ar_err := make([dynamic]string, 0, len(changed_rels) + len(impacted_rels), allocator)
	if ar_err != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return {}, .IO_Error
	}
	defer delete(all_rels)

	for r in changed_rels {
		if _, a_err := append(&all_rels, r); a_err != .None {
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return {}, .IO_Error
		}
	}
	for r in impacted_rels {
		if _, a_err := append(&all_rels, r); a_err != .None {
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return {}, .IO_Error
		}
	}
	if len(all_rels) > 1 {
		slice.sort(all_rels[:])
	}

	for r in all_rels {
		joined, j_err := os.join_path({cfg.project_root, r}, allocator)
		if j_err != .None {
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return {}, .IO_Error
		}
		owned_abs, oa_err := arena.alloc_string(scope_arena, joined)
		delete(joined, allocator)
		if oa_err != nil {
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return {}, .IO_Error
		}
		if _, a_err := append(out_scoped_paths, owned_abs); a_err != .None {
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return {}, .IO_Error
		}
	}

	return res, .Ok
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
_cfg_rel_path_matches :: proc "contextless" (cfg_path: string, rel_path: string) -> bool {
	if len(cfg_path) == 0 || len(rel_path) == 0 {
		return false
	}
	start := 0
	for start + 1 < len(cfg_path) && cfg_path[start] == '.' && (cfg_path[start + 1] == '/' || cfg_path[start + 1] == '\\') {
		start += 2
	}
	trimmed := cfg_path[start:]
	if len(trimmed) != len(rel_path) {
		return false
	}
	for i in 0 ..< len(trimmed) {
		c := '/' if trimmed[i] == '\\' else trimmed[i]
		if c != rel_path[i] {
			return false
		}
	}
	return true
}

// Returns true when changing `rel_path` requires full-workspace verification safety escalation.
@(private = "file", require_results)
_is_escalation_file :: proc(cfg: ^config.Config, rel_path: string) -> bool {
	if len(rel_path) == 0 {
		return false
	}
	if strings.has_prefix(rel_path, ".mimir/fmt/") && strings.has_suffix(rel_path, ".toml") {
		return true
	}
	if strings.has_prefix(rel_path, ".mimir/plugins/") && strings.has_suffix(rel_path, ".odin") {
		return true
	}

	if cfg != nil {
		if cfg.has_check && _cfg_rel_path_matches(cfg.check.tsconfig, rel_path) {
			return true
		}
		if cfg.has_fmt {
			if _cfg_rel_path_matches(cfg.fmt.css_order, rel_path) ||
			   _cfg_rel_path_matches(cfg.fmt.import_order, rel_path) {
				return true
			}
		}
		if cfg.has_lint {
			for p in cfg.lint.plugins {
				if _cfg_rel_path_matches(p, rel_path) {
					return true
				}
			}
		}
		for ov in cfg.overrides {
			if !ov.has_fmt {
				continue
			}
			if ov.fmt.has_css_order && _cfg_rel_path_matches(ov.fmt.css_order, rel_path) {
				return true
			}
			if ov.fmt.has_import_order && _cfg_rel_path_matches(ov.fmt.import_order, rel_path) {
				return true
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
	return false
}

// =============================================================================
// Diagnostic Deduplication & Output Rendering
// =============================================================================

// Classify parser-only diagnostic codes into their language domain so cross-phase
// parse deduplication NEVER suppresses semantic diagnostics (e.g. H5250, H5750+, C8600+)
// and NEVER collides across distinct embedded languages on the same line (e.g. JS vs CSS).
@(private = "file", require_results)
_parse_error_domain :: proc "contextless" (code: diag.Diag_Code) -> _Verify_Parse_Domain {
	raw := u16(code)
	if raw == 0 {
		return .None
	}
	// L0001..L0999 (JS/TS lexer) and P1001..P1999 (JS/TS/JSX parser).
	if raw < 2000 {
		return .JS_TS
	}
	// T3001..T3099 (TS syntax parser errors; excludes T3101+ typechecker errors).
	if raw >= 3000 && raw < 3100 {
		return .JS_TS
	}
	// H5000..H5149 (Svelte parse; excludes H5150..H5299 runes & unused-CSS semantic warnings).
	if raw >= 5000 && raw < 5150 {
		return .Host
	}
	// H5600..H5749 (Astro parse; excludes H5750..H5899 directive & unused-CSS semantic warnings).
	if raw >= 5600 && raw < 5750 {
		return .Host
	}
	// F6001 (formatter generic parse fallback; excludes F6006 not-formatted).
	if code == ir.DIAG_F_PARSE_ERROR {
		return .Generic
	}
	// M7000..M7999 (JSON/TOML/YAML/XML/MD/HTML parser errors).
	if raw >= 7000 && raw < 8000 {
		return .Data
	}
	// C8001..C8299 (CSS lexer/parser errors; excludes C8600..C8899 semantic diagnostics).
	if raw >= 8001 && raw < 8300 {
		return .CSS
	}
	return .None
}

@(private = "file", require_results)
_parse_phase_priority :: proc "contextless" (p: _Verify_Phase) -> u8 {
	switch p {
	case .Check:
		return 3
	case .Lint:
		return 2
	case .Fmt:
		return 1
	}
	return 0
}

@(private = "package", require_results)
_verify_dedup_and_emit :: proc(
	collector: ^_Verify_Diag_Collector,
	summary: ^_Verify_Summary,
	w: io.Writer,
	json_mode: bool,
	allocator: mem.Allocator,
) -> Exit_Code {
	n := len(collector.items)
	if n > 0 {
		// Pass 1: Determine highest-priority phase per (file, line, domain) for parse errors,
		// and detect files with concrete (line > 0, non-generic) parse errors.
		best_parse_phase, bp_err := make(map[_Verify_File_Line_Domain_Key]_Verify_Phase, max(16, n), allocator)
		if bp_err != .None {
			return .IO_Error
		}
		defer delete(best_parse_phase)

		concrete_parse_files, cp_err := make(map[string]struct{}, 16, allocator)
		if cp_err != .None {
			return .IO_Error
		}
		defer delete(concrete_parse_files)

		for &item in collector.items {
			dom := _parse_error_domain(item.code)
			if dom == .None || dom == .Generic {
				continue
			}
			if item.line > 0 {
				concrete_parse_files[item.file] = {}
				fld_key := _Verify_File_Line_Domain_Key{
					file   = item.file,
					line   = item.line,
					domain = dom,
				}
				if prev, exists := best_parse_phase[fld_key]; exists {
					if _parse_phase_priority(item.phase) > _parse_phase_priority(prev) {
						best_parse_phase[fld_key] = item.phase
					}
				} else {
					best_parse_phase[fld_key] = item.phase
				}
			}
		}

		// Pass 2: Emit surviving deduplicated diagnostics and accumulate accurate counts.
		seen_exact, se_err := make(map[_Verify_Exact_Key]struct{}, max(16, n * 2), allocator)
		if se_err != .None {
			return .IO_Error
		}
		defer delete(seen_exact)

		for &item in collector.items {
			dom := _parse_error_domain(item.code)
			if dom == .Generic {
				if _, has_concrete := concrete_parse_files[item.file]; has_concrete {
					continue
				}
			} else if dom != .None && item.line > 0 {
				fld_key := _Verify_File_Line_Domain_Key{
					file   = item.file,
					line   = item.line,
					domain = dom,
				}
				if best_p, ok := best_parse_phase[fld_key]; ok && best_p != item.phase {
					continue
				}
			}

			exact_key := _Verify_Exact_Key{
				file     = item.file,
				line     = item.line,
				col      = item.col,
				code     = item.code,
				rendered = item.rendered,
			}
			if _, dup := seen_exact[exact_key]; dup {
				continue
			}
			seen_exact[exact_key] = {}

			if _write_str(w, item.rendered) != .None {
				return .IO_Error
			}

			switch item.severity {
			case .Error:
				summary.total_errors += 1
				switch item.phase {
				case .Fmt:
					summary.fmt_errors += 1
					if item.code == ir.DIAG_F_NOT_FORMATTED {
						summary.fmt_unformatted += 1
					}
				case .Check:
					summary.check_errors += 1
				case .Lint:
					summary.lint_errors += 1
				}
			case .Warning:
				summary.total_warnings += 1
				if item.phase == .Lint {
					summary.lint_warnings += 1
				}
			case .Hint, .Info:
			}
		}
	}

	summary.ok = summary.total_errors == 0

	if _write_verify_summary(w, summary, json_mode) != .None {
		return .IO_Error
	}
	return .Ok
}

@(private = "file", require_results)
_escalation_reason_text :: proc "contextless" (r: _Verify_Escalation_Reason) -> string {
	switch r {
	case .Config_Or_Manifest:
		return "config/manifest changed"
	case .Deleted_Or_Renamed:
		return "deleted/renamed file"
	case .Map_Unavailable:
		return "map cache unavailable/read-only"
	case .None:
	}
	return "config/manifest changed"
}

@(private = "file", require_results)
_write_verify_summary :: proc(
	w: io.Writer,
	s: ^_Verify_Summary,
	json_mode: bool,
) -> io.Error {
	scope_str := "full"
	switch s.scope {
	case .Full:
		scope_str = "full"
	case .Changed:
		scope_str = "changed"
	case .Paths:
		scope_str = "paths"
	}

	num_buf: [24]u8 = ---

	if json_mode {
		_write_str(w, `{"type":"verify_summary","ok":`) or_return
		_write_str(w, "true" if s.ok else "false") or_return
		_write_str(w, `,"scope":`) or_return
		_write_json_string(w, scope_str) or_return
		_write_str(w, `,"escalated":`) or_return
		_write_str(w, "true" if s.escalated else "false") or_return
		_write_str(w, `,"changed_files":`) or_return
		_write_str(w, strconv.write_int(num_buf[:], i64(s.changed_files), 10)) or_return
		_write_str(w, `,"impacted_files":`) or_return
		_write_str(w, strconv.write_int(num_buf[:], i64(s.impacted_files), 10)) or_return
		_write_str(w, `,"fmt_unformatted":`) or_return
		_write_str(w, strconv.write_int(num_buf[:], i64(s.fmt_unformatted), 10)) or_return
		_write_str(w, `,"fmt_errors":`) or_return
		_write_str(w, strconv.write_int(num_buf[:], i64(s.fmt_errors), 10)) or_return
		_write_str(w, `,"check_errors":`) or_return
		_write_str(w, strconv.write_int(num_buf[:], i64(s.check_errors), 10)) or_return
		_write_str(w, `,"lint_errors":`) or_return
		_write_str(w, strconv.write_int(num_buf[:], i64(s.lint_errors), 10)) or_return
		_write_str(w, `,"lint_warnings":`) or_return
		_write_str(w, strconv.write_int(num_buf[:], i64(s.lint_warnings), 10)) or_return
		_write_str(w, `,"fixed_lint":`) or_return
		_write_str(w, strconv.write_int(num_buf[:], i64(s.fixed_lint), 10)) or_return
		_write_str(w, `,"fixed_fmt":`) or_return
		_write_str(w, strconv.write_int(num_buf[:], i64(s.fixed_fmt), 10)) or_return
		_write_str(w, `,"unused_skipped":`) or_return
		_write_str(w, "true" if s.unused_skipped else "false") or_return
		return _write_str(w, "}\n")
	}

	// Compact mode: 0-file fast path for clean --changed.
	if s.zero_changed && s.ok {
		return _write_str(w, "ok: verify passed (scope=changed, 0 files)\n")
	}

	if s.ok {
		_write_str(w, "ok: verify passed (scope=") or_return
	} else {
		_write_str(w, "verify failed (scope=") or_return
	}
	_write_str(w, scope_str) or_return

	if s.scope == .Changed {
		_write_str(w, " (") or_return
		_write_str(w, strconv.write_int(num_buf[:], i64(s.changed_files), 10)) or_return
		_write_str(w, " changed + ") or_return
		_write_str(w, strconv.write_int(num_buf[:], i64(s.impacted_files), 10)) or_return
		_write_str(w, " impacted)") or_return
	}
	if s.escalated {
		_write_str(w, ", escalated=true (reason: ") or_return
		_write_str(w, _escalation_reason_text(s.escalation_reason)) or_return
		_write_str(w, ")") or_return
	}

	_write_str(w, ", fmt=") or_return
	_write_str(w, strconv.write_int(num_buf[:], i64(s.fmt_errors), 10)) or_return
	_write_str(w, ", check=") or_return
	_write_str(w, strconv.write_int(num_buf[:], i64(s.check_errors), 10)) or_return
	_write_str(w, ", lint=") or_return
	_write_str(w, strconv.write_int(num_buf[:], i64(s.lint_errors), 10)) or_return

	if !s.ok {
		_write_str(w, ", errors=") or_return
		_write_str(w, strconv.write_int(num_buf[:], i64(s.total_errors), 10)) or_return
		_write_str(w, ", warnings=") or_return
		_write_str(w, strconv.write_int(num_buf[:], i64(s.total_warnings), 10)) or_return
	} else if s.total_warnings > 0 {
		_write_str(w, ", warnings=") or_return
		_write_str(w, strconv.write_int(num_buf[:], i64(s.total_warnings), 10)) or_return
	}

	if s.fixed_lint > 0 || s.fixed_fmt > 0 {
		_write_str(w, ", fixed=lint:") or_return
		_write_str(w, strconv.write_int(num_buf[:], i64(s.fixed_lint), 10)) or_return
		_write_str(w, ",fmt:") or_return
		_write_str(w, strconv.write_int(num_buf[:], i64(s.fixed_fmt), 10)) or_return
	}

	if s.unused_skipped {
		_write_str(w, ", unused=skipped") or_return
	}

	return _write_str(w, ")\n")
}

// =============================================================================
// Small Local Path & String Helpers
// =============================================================================

@(private = "file", require_results)
_trim_trailing_newlines :: proc "contextless" (s: string) -> string {
	end := len(s)
	for end > 0 && (s[end - 1] == '\n' || s[end - 1] == '\r') {
		end -= 1
	}
	return s[:end]
}

@(private = "file", require_results)
_verify_normalize_dir_slashes :: proc(dir: string, allocator: mem.Allocator) -> (norm: string, owned: bool) {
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
_verify_rel_or_orig_path :: proc "contextless" (norm_root: string, path: string) -> string {
	if len(norm_root) > 0 && norm_root != "/" && len(path) > len(norm_root) + 1 {
		if path[:len(norm_root)] == norm_root && path[len(norm_root)] == '/' {
			return path[len(norm_root) + 1:]
		}
	}
	return path
}
