#+vet explicit-allocators
package mimir_cli

import "core:fmt"
import "core:io"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "mimir:arena"
import "mimir:diag"
import mimir_map "mimir_map:."
import test_core "mimir_test:core"
import test_coverage "mimir_test:coverage"
import config "../config"
import workspace "../workspace"

// =============================================================================
// Shared Optional Config Loader for `test`, `test e2e`, and `browser`
// =============================================================================

// Discover and strictly validate `mimir.toml` when present or explicitly passed via `--config`.
// When no `--config` is passed and no `mimir.toml` exists upward, returns a zero-allocation
// fallback `Config` rooted at `start_dir` with canonical `[test]` and `[map]` defaults so
// ad-hoc commands (`mimir test e2e --steps ...`, `mimir browser ...`) work anywhere.
@(private = "package", require_results)
_load_test_cli_config :: proc(
	explicit_cfg: string,
	start_dir: string,
	json_mode: bool,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> (
	cfg: config.Config,
	has_disk_cfg: bool,
	code: Exit_Code,
) {
	resolved_cfg, cfg_owned, cfg_res_ok := _resolve_path_from_dir(start_dir, explicit_cfg, allocator)
	if !cfg_res_ok {
		_write_err_line(io_ctx.stderr, "error: failed to resolve config path")
		return {}, false, .IO_Error
	}
	defer if cfg_owned {
		delete(resolved_cfg, allocator)
	}

	loaded, status := config.load_config_discover(start_dir, resolved_cfg, allocator)
	switch status {
	case .Ok:
		return loaded, true, .Ok
	case .Not_Found:
		config.config_destroy(&loaded)
		if len(explicit_cfg) > 0 {
			_write_err_line(io_ctx.stderr, "error: config file not found: '", explicit_cfg, "'")
			return {}, false, .Usage_Or_Config
		}
		fallback := config.Config{
			project_root = start_dir,
			map_cfg      = config.default_map_config(),
			test         = config.default_test_config(),
			valid        = true,
		}
		if abs_root, abs_err := os.get_absolute_path(start_dir, allocator); abs_err == nil && len(abs_root) > 0 {
			defer delete(abs_root, allocator)
			if arena.init(&fallback.arena, arena.Arena_Options{
				mode         = .Growing_VM,
				reserve_size = 16 * mem.Kilobyte,
				commit_size  = 4 * mem.Kilobyte,
			}) == nil {
				if cloned_root, cerr := arena.alloc_string(&fallback.arena, abs_root); cerr == nil {
					fallback.project_root = cloned_root
				}
			}
		}
		return fallback, false, .Ok
	case .IO_Error:
		_write_err_line(io_ctx.stderr, "error: failed to read configuration file")
		if len(loaded.diags.items) > 0 {
			_ = diag.format_bag_compact(io_ctx.stderr, &loaded.diags, &loaded.sf)
		}
		config.config_destroy(&loaded)
		return {}, false, .IO_Error
	case .Too_Large, .Invalid:
		fmt_err := diag.format_bag_jsonl(io_ctx.stdout, &loaded.diags, &loaded.sf) if json_mode else diag.format_bag_compact(io_ctx.stdout, &loaded.diags, &loaded.sf)
		config.config_destroy(&loaded)
		if fmt_err != .None {
			return {}, false, .IO_Error
		}
		return {}, false, .Diag_Error
	}
	config.config_destroy(&loaded)
	return {}, false, .IO_Error
}

// =============================================================================
// Top-Level Command Entry: `mimir test [e2e|mutate|fuzz|paths...] [flags]`
// =============================================================================

@(private = "package", require_results)
_cmd_test :: proc(
	args: []string,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	for arg in args {
		if _str_has_nul(arg) {
			_write_err_line(io_ctx.stderr, "error: argument must not contain NUL bytes")
			return .Usage_Or_Config
		}
	}

	if len(args) > 0 {
		switch args[0] {
		case "e2e":
			return _cmd_test_e2e(args[1:], io_ctx, allocator)
		case "mutate":
			return _cmd_test_mutate(args[1:], io_ctx, allocator)
		case "fuzz":
			return _cmd_test_fuzz(args[1:], io_ctx, allocator)
		}
	}

	return _cmd_test_unit(args, io_ctx, allocator)
}

// =============================================================================
// Unit Test Runner: `mimir test [paths...] [flags]`
// =============================================================================

@(private = "file", require_results)
_parse_test_runner_flag :: proc "contextless" (val: string) -> (config.Test_Runner, bool) {
	switch val {
	case "auto":
		return .Auto, true
	case "vitest":
		return .Vitest, true
	case "node":
		return .Node, true
	case "custom":
		return .Custom, true
	}
	return .Auto, false
}

@(private = "file", require_results)
_parse_coverage_provider_flag :: proc "contextless" (val: string) -> (config.Test_Coverage_Provider, bool) {
	switch val {
	case "auto":
		return .Auto, true
	case "v8":
		return .V8, true
	case "istanbul":
		return .Istanbul, true
	case "mimir-v8":
		return .Mimir_V8, true
	}
	return .Auto, false
}

@(private = "file", require_results)
_map_config_runner_kind :: proc "contextless" (r: config.Test_Runner) -> test_core.Runner_Kind {
	switch r {
	case .Auto:
		return .Auto
	case .Vitest:
		return .Vitest
	case .Node:
		return .Node
	case .Custom:
		return .Custom
	}
	return .Auto
}

// Resolve effective coverage provider for `mimir test --coverage`:
// - `.Mimir_V8` and `.Auto` both prefer Mimir's native zero-dep Odin AST-aware `mimir-v8` engine first.
// - Explicit `.V8` / `.Istanbul` select Path A (`@vitest/coverage-v8` / `@vitest/coverage-istanbul`)
//   when installed in `node_modules`, falling back cleanly to `.Mimir_V8` with `fell_back_from` set
//   so the caller emits an `X9405` warning.
@(private = "package", require_results)
_resolve_cli_coverage_provider :: proc(
	project_root: string,
	pref_cfg: config.Test_Coverage_Provider,
	allocator: mem.Allocator,
) -> (
	provider: test_core.Coverage_Provider_Kind,
	fell_back_from: test_core.Coverage_Provider_Kind,
) {
	switch pref_cfg {
	case .Mimir_V8, .Auto:
		return .Mimir_V8, .None
	case .V8:
		if !test_core.is_coverage_provider_installed(project_root, .Vitest_V8, allocator) {
			return .Mimir_V8, .Vitest_V8
		}
		return .Vitest_V8, .None
	case .Istanbul:
		if !test_core.is_coverage_provider_installed(project_root, .Vitest_Istanbul, allocator) {
			return .Mimir_V8, .Vitest_Istanbul
		}
		return .Vitest_Istanbul, .None
	}
	return .Mimir_V8, .None
}

@(private = "file", require_results)
_cmd_test_unit :: proc(
	args: []string,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	explicit_cfg := ""
	flag_changed := false
	has_base := false
	base_ref := ""
	flag_coverage := false
	has_cov_provider := false
	cli_cov_provider := config.Test_Coverage_Provider.Mimir_V8
	filter_pattern := ""
	flag_bail := false
	has_timeout := false
	cli_timeout_ms := 0
	has_runner := false
	cli_runner := config.Test_Runner.Auto
	json_mode := false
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
				_, err := write_command_help(io_ctx.stdout, "test")
				return .IO_Error if err != .None else .Ok
			}
			if arg == "--changed" {
				flag_changed = true
				continue
			}
			if arg == "--coverage" {
				flag_coverage = true
				continue
			}
			if arg == "--bail" {
				flag_bail = true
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
			if val, matched, ok := _parse_flag_value(args, &i, "--coverage-provider"); matched {
				if !ok {
					_write_err_line(io_ctx.stderr, "error: '--coverage-provider' requires one of: auto, v8, istanbul, mimir-v8")
					return .Usage_Or_Config
				}
				prov, pok := _parse_coverage_provider_flag(val)
				if !pok {
					_write_err_line(io_ctx.stderr, "error: invalid '--coverage-provider' value '", val, "' (expected: auto, v8, istanbul, mimir-v8)")
					return .Usage_Or_Config
				}
				has_cov_provider = true
				cli_cov_provider = prov
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--filter"); matched {
				if !ok {
					_write_err_line(io_ctx.stderr, "error: '--filter' requires a non-empty pattern")
					return .Usage_Or_Config
				}
				filter_pattern = val
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "-t"); matched {
				if !ok {
					_write_err_line(io_ctx.stderr, "error: '-t' requires a non-empty pattern")
					return .Usage_Or_Config
				}
				filter_pattern = val
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--timeout-ms"); matched {
				if !ok {
					_write_err_line(io_ctx.stderr, "error: '--timeout-ms' requires a positive integer")
					return .Usage_Or_Config
				}
				parsed_ms, parse_ok := strconv.parse_int(val, 10)
				if !parse_ok || parsed_ms <= 0 || parsed_ms > config.MAX_TEST_TIMEOUT_MS {
					_write_err_line(io_ctx.stderr, "error: invalid '--timeout-ms' value '", val, "' (expected 1..3600000)")
					return .Usage_Or_Config
				}
				has_timeout = true
				cli_timeout_ms = parsed_ms
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--runner"); matched {
				if !ok {
					_write_err_line(io_ctx.stderr, "error: '--runner' requires one of: auto, vitest, node, custom")
					return .Usage_Or_Config
				}
				rk, rok := _parse_test_runner_flag(val)
				if !rok {
					_write_err_line(io_ctx.stderr, "error: invalid '--runner' value '", val, "' (expected: auto, vitest, node, custom)")
					return .Usage_Or_Config
				}
				has_runner = true
				cli_runner = rk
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
			if len(arg) > 0 && arg[0] == '-' {
				_write_err_line(io_ctx.stderr, "error: unknown flag '", arg, "' for 'test'; run 'mimir help test'")
				return .Usage_Or_Config
			}
		}

		if _, app_err := append(&pos_paths, arg); app_err != .None {
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return .IO_Error
		}
	}

	if has_base && !flag_changed {
		_write_err_line(io_ctx.stderr, "error: '--base' requires '--changed'")
		return .Usage_Or_Config
	}
	if flag_changed && len(pos_paths) > 0 {
		_write_err_line(io_ctx.stderr, "error: '--changed' cannot be combined with positional paths")
		return .Usage_Or_Config
	}

	start_dir := io_ctx.cwd if len(io_ctx.cwd) > 0 else "."
	cfg, has_disk_cfg, cfg_code := _load_test_cli_config(explicit_cfg, start_dir, json_mode, io_ctx, allocator)
	if cfg_code != .Ok {
		return cfg_code
	}
	defer config.config_destroy(&cfg)

	eff_runner := cli_runner if has_runner else cfg.test.runner
	if eff_runner == .Custom && len(cfg.test.runner_cmd) == 0 {
		_write_err_line(io_ctx.stderr, "error: runner='custom' requires non-empty [test].runner_cmd in mimir.toml")
		return .Usage_Or_Config
	}

	eff_timeout_ms := i64(cli_timeout_ms) if has_timeout else i64(cfg.test.timeout_ms)
	if eff_timeout_ms <= 0 {
		eff_timeout_ms = test_core.DEFAULT_TEST_TIMEOUT_MS
	}

	// Scope resolution (all tests by default, explicit paths, or --changed via git + mimir_map).
	scope_arena: arena.Arena
	if a_err := arena.init(&scope_arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 256 * mem.Kilobyte,
	}); a_err != nil {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	defer arena.destroy(&scope_arena)

	target_rels, tr_err := make([dynamic]string, 0, 16, allocator)
	if tr_err != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	defer delete(target_rels)

	changed_rels_scope, cr_err := make([dynamic]string, 0, 16, allocator)
	if cr_err != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	defer delete(changed_rels_scope)

	has_scope := false
	scope_summary: test_core.Scope_Summary

	if flag_changed {
		has_scope = true
		ch_res, ch_code := _resolve_test_changed_scope(
			&cfg,
			has_disk_cfg,
			has_base,
			base_ref,
			&scope_arena,
			&changed_rels_scope,
			&target_rels,
			io_ctx,
			allocator,
		)
		if ch_code != .Ok {
			return ch_code
		}

		if ch_res.escalated {
			clear(&target_rels)
			scope_summary = test_core.Scope_Summary{
				scope             = "all",
				escalated         = true,
				escalation_reason = ch_res.escalation_reason,
				changed_files     = changed_rels_scope[:],
			}
		} else {
			scope_summary = test_core.Scope_Summary{
				scope          = "changed",
				escalated      = false,
				changed_files  = changed_rels_scope[:],
				impacted_tests = target_rels[:],
			}
			if len(target_rels) == 0 {
				return _emit_zero_affected_tests(
					io_ctx.stdout,
					_map_config_runner_kind(eff_runner),
					&scope_summary,
					json_mode,
				)
			}
		}
	} else if len(pos_paths) > 0 {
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

			abs_check := cfg.project_root
			abs_owned := false
			if len(rel) > 0 {
				joined, j_err := os.join_path({cfg.project_root, rel}, allocator)
				if j_err != .None {
					_write_err_line(io_ctx.stderr, "error: out of memory")
					return .IO_Error
				}
				abs_check = joined
				abs_owned = true
			}
			defer if abs_owned {
				delete(abs_check, allocator)
			}
			if !os.exists(abs_check) {
				_write_err_line(io_ctx.stderr, "error: test path not found: '", raw_arg, "'")
				return .Usage_Or_Config
			}

			if len(rel) > 0 {
				owned_rel, o_err := arena.alloc_string(&scope_arena, rel)
				if o_err != nil {
					_write_err_line(io_ctx.stderr, "error: out of memory")
					return .IO_Error
				}
				if _, a_err := append(&target_rels, owned_rel); a_err != .None {
					_write_err_line(io_ctx.stderr, "error: out of memory")
					return .IO_Error
				}
			}
		}
	}

	// Resolve cache directory (`<project_root>/<cfg.map_cfg.cache_dir>`).
	cache_rel := cfg.map_cfg.cache_dir if len(cfg.map_cfg.cache_dir) > 0 else config.DEFAULT_MAP_CACHE_DIR
	cache_dir, cd_owned, cd_ok := _resolve_path_from_dir(cfg.project_root, cache_rel, allocator)
	if !cd_ok {
		_write_err_line(io_ctx.stderr, "error: failed to resolve cache directory")
		return .IO_Error
	}
	defer if cd_owned {
		delete(cache_dir, allocator)
	}

	runner_kind := _map_config_runner_kind(eff_runner)
	is_non_vitest := runner_kind == .Node || (runner_kind == .Custom && !_cmd_looks_like_vitest(cfg.test.runner_cmd))

	// Coverage setup (dual-path: Path A Vitest v8/istanbul vs Path B zero-dep mimir-v8).
	cov_provider := test_core.Coverage_Provider_Kind.None
	cov_sb: test_core.Run_Sandbox
	has_cov_sb := false
	defer if has_cov_sb {
		test_core.destroy_run_sandbox(&cov_sb)
	}
	wf: test_coverage.Wrapper_Files
	has_wf := false
	defer if has_wf {
		test_coverage.wrapper_files_destroy(&wf)
	}

	if flag_coverage {
		pref_cfg := cli_cov_provider if has_cov_provider else cfg.test.coverage_provider
		if runner_kind == .Node {
			if pref_cfg == .V8 || pref_cfg == .Istanbul {
				req_name := "v8" if pref_cfg == .V8 else "istanbul"
				_write_err_line(
					io_ctx.stderr,
					"warning: X9405: coverage provider '",
					req_name,
					"' is not supported with '--runner node'; using native NODE_V8_COVERAGE (mimir-v8)",
				)
			}
			cov_provider = .Mimir_V8
		} else if is_non_vitest {
			_write_err_line(
				io_ctx.stderr,
				"warning: X9405: coverage is not supported with non-Vitest custom runners; continuing without coverage",
			)
		} else {
			selected, fell_back_from := _resolve_cli_coverage_provider(cfg.project_root, pref_cfg, allocator)
			if fell_back_from != .None {
				_write_err_line(
					io_ctx.stderr,
					"warning: X9405: requested coverage provider '",
					test_core.coverage_provider_name(fell_back_from),
					"' is not installed in node_modules; falling back to mimir-v8",
				)
			}
			cov_provider = selected
		}

		if cov_provider != .None {
			sb, sb_ok := test_core.create_run_sandbox(cache_dir, cfg.project_root, allocator)
			if sb_ok {
				cov_sb = sb
				has_cov_sb = true
			} else {
				_write_err_line(io_ctx.stderr, "warning: X9405: failed to create coverage sandbox; continuing without coverage")
				cov_provider = .None
			}
		}
	}

	out_fmt := test_core.Output_Format.Jsonl if json_mode else test_core.Output_Format.Compact

	// Native `node --test` or non-Vitest custom command execution.
	if is_non_vitest {
		return _run_non_vitest_runner(
			&cfg,
			cache_dir,
			runner_kind,
			target_rels[:],
			filter_pattern,
			eff_timeout_ms,
			has_scope,
			&scope_summary,
			flag_coverage && has_cov_sb,
			cov_sb.run_dir if has_cov_sb else "",
			json_mode,
			io_ctx,
			allocator,
		)
	}

	// Vitest execution (default `.Auto`, `.Vitest`, or Vitest-based `.Custom`).
	run_opts := test_core.Run_Options{
		project_root       = cfg.project_root,
		cache_dir          = cache_dir,
		runner_kind        = runner_kind,
		runner_cmd         = cfg.test.runner_cmd,
		targets            = target_rels[:],
		filter             = filter_pattern,
		timeout_ms         = eff_timeout_ms,
		bail               = flag_bail,
		pass_with_no_tests = false,
	}

	if flag_coverage && has_cov_sb && cov_provider != .None {
		if cov_provider == .Mimir_V8 {
			gen_wf, wf_ok := test_coverage.generate_mimir_v8_wrapper(
				test_coverage.Wrapper_Config{
					project_root = cfg.project_root,
					run_dir      = cov_sb.run_dir,
				},
				allocator,
			)
			if wf_ok {
				wf = gen_wf
				has_wf = true
				run_opts.config_path = wf.config_path
				run_opts.coverage_enabled = false
			} else {
				_write_err_line(io_ctx.stderr, "warning: X9405: failed to generate mimir-v8 coverage wrapper")
				cov_provider = .None
			}
		} else {
			run_opts.coverage_enabled = true
			run_opts.coverage_provider = cov_provider
			run_opts.coverage_dir = cov_sb.run_dir
		}
	}

	res := test_core.run_vitest(run_opts, allocator)
	defer test_core.test_run_result_destroy(&res)

	if has_scope {
		_ = test_core.test_run_result_set_scope(&res, scope_summary)
	}

	test_core.format_run_result(io_ctx.stdout, &res, out_fmt)

	// Informative-only coverage parsing + read-only map export join (NEVER alters exit code!).
	if flag_coverage && has_cov_sb && cov_provider != .None && res.status != .Runner_Error {
		_emit_informative_coverage(
			cov_provider,
			cov_sb.run_dir,
			cfg.project_root,
			cache_dir,
			json_mode,
			io_ctx,
			allocator,
		)
	}

	return _exit_code_for_test_result(&res)
}

// =============================================================================
// `--changed` Scoping for `mimir test`
// =============================================================================

@(private = "file")
_Test_Changed_Result :: struct {
	escalated:         bool,
	escalation_reason: string,
}

@(private = "file", require_results)
_resolve_test_changed_scope :: proc(
	cfg: ^config.Config,
	has_disk_cfg: bool,
	has_base: bool,
	base_ref: string,
	scope_arena: ^arena.Arena,
	out_changed_rels: ^[dynamic]string,
	out_test_targets: ^[dynamic]string,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> (
	res: _Test_Changed_Result,
	code: Exit_Code,
) {
	git_res, git_code := _collect_git_changed_files(
		cfg,
		_Git_Changed_Options{
			has_base                       = has_base,
			base_ref                       = base_ref,
			escalate_on_test_configs       = true,
			skip_workspace_include         = true,
			preserve_changed_on_escalation = true,
		},
		scope_arena,
		out_changed_rels,
		io_ctx,
		allocator,
	)
	if git_code != .Ok {
		return {}, git_code
	}

	if git_res.escalated {
		reason := "config_or_manifest"
		if git_res.escalation_reason == .Deleted_Or_Renamed {
			reason = "deleted_or_renamed"
		}
		return _Test_Changed_Result{
			escalated         = true,
			escalation_reason = reason,
		}, .Ok
	}

	if len(out_changed_rels^) == 0 {
		return {}, .Ok
	}

	// Build test pattern matcher from `[test].test_patterns` (or `[map].test_patterns` if configured).
	patterns := cfg.test.test_patterns
	if !cfg.has_test && cfg.has_map && len(cfg.map_cfg.test_patterns) > 0 {
		patterns = cfg.map_cfg.test_patterns
	}
	test_glob_set, tg_ok := workspace.glob_set_init(patterns, allocator)
	if !tg_ok {
		_write_err_line(io_ctx.stderr, "error: invalid test_patterns glob")
		return {}, .Usage_Or_Config
	}
	defer workspace.glob_set_destroy(&test_glob_set)

	ignore_set, ign_ok := workspace.glob_set_init(cfg.workspace.ignore, allocator)
	if !ign_ok {
		_write_err_line(io_ctx.stderr, "error: invalid workspace ignore glob")
		return {}, .Usage_Or_Config
	}
	defer workspace.glob_set_destroy(&ignore_set)

	// Expand reverse dependents via `mimir map` when `mimir.toml` is available.
	seen_candidates, sc_err := make(map[string]struct{}, max(16, len(out_changed_rels^) * 4), allocator)
	if sc_err != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return {}, .IO_Error
	}
	defer delete(seen_candidates)

	for r in out_changed_rels^ {
		seen_candidates[r] = {}
	}

	if has_disk_cfg {
		map_opts := mimir_map.Map_Options{
			project_root = cfg.project_root,
			cfg          = cfg,
			threads      = cfg.workspace.threads,
		}
		raw_impacted, readonly_stale, map_err := mimir_map.collect_impacted_files(
			map_opts,
			out_changed_rels^[:],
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
				"warning: mimir map cache unavailable or read-only; escalating test --changed to full suite",
			)
			return _Test_Changed_Result{
				escalated         = true,
				escalation_reason = "map_unavailable",
			}, .Ok
		}
		if map_err != .None {
			_write_err_line(io_ctx.stderr, "error: failed to compute test blast radius via mimir map")
			return {}, .IO_Error
		}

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
			if _, dup := seen_candidates[norm_imp]; dup {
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
			seen_candidates[owned_imp] = {}
		}
	} else {
		// Without mimir.toml, check whether any non-test source file changed; if so, escalate cleanly
		// because reverse dependents cannot be computed without a workspace map.
		non_test_changed := false
		for r in out_changed_rels^ {
			if !workspace.glob_set_matches(&test_glob_set, r, false) {
				non_test_changed = true
				break
			}
		}
		if non_test_changed {
			return _Test_Changed_Result{
				escalated         = true,
				escalation_reason = "map_unavailable",
			}, .Ok
		}
	}

	// Keep ONLY candidate files matching `test_patterns`, sorted deterministically.
	for cand in seen_candidates {
		if workspace.glob_set_matches(&test_glob_set, cand, false) {
			if _, a_err := append(out_test_targets, cand); a_err != .None {
				_write_err_line(io_ctx.stderr, "error: out of memory")
				return {}, .IO_Error
			}
		}
	}
	if len(out_test_targets^) > 1 {
		slice.sort(out_test_targets^[:])
	}

	return {}, .Ok
}

@(private = "file", require_results)
_emit_zero_affected_tests :: proc(
	w: io.Writer,
	runner_kind: test_core.Runner_Kind,
	scope: ^test_core.Scope_Summary,
	json_mode: bool,
) -> Exit_Code {
	if json_mode {
		res := test_core.Test_Run_Result{
			status       = .Pass,
			runner       = runner_kind,
			exit_code    = 0,
			report_valid = true,
			scope        = scope^,
			has_scope    = true,
		}
		test_core.format_run_result_jsonl(w, &res)
		return .Ok
	}

	num_buf: [24]u8 = ---
	if _write_str(w, "scope: changed changed=") != .None ||
	   _write_str(w, strconv.write_int(num_buf[:], i64(len(scope.changed_files)), 10)) != .None ||
	   _write_str(w, " impacted=0\ntest: pass (0 affected test files)\n") != .None {
		return .IO_Error
	}
	return .Ok
}

// =============================================================================
// Informative Coverage Reporting & Map Export Join
// =============================================================================

@(private = "file")
_emit_informative_coverage :: proc(
	provider: test_core.Coverage_Provider_Kind,
	cov_dir: string,
	project_root: string,
	cache_dir: string,
	json_mode: bool,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) {
	rep: test_coverage.Coverage_Report
	cov_err := test_coverage.Coverage_Error.IO_Error

	if provider == .Mimir_V8 {
		rep, cov_err = test_coverage.parse_v8_coverage_dir(cov_dir, project_root, allocator)
	} else {
		cov_json_path, j_err := os.join_path({cov_dir, "coverage-final.json"}, allocator)
		if j_err == .None {
			defer delete(cov_json_path, allocator)
			prov := test_coverage.Provider_Kind.Vitest_V8 if provider == .Vitest_V8 else test_coverage.Provider_Kind.Vitest_Istanbul
			rep, cov_err = test_coverage.parse_istanbul_coverage_file(cov_json_path, project_root, prov, allocator)
		}
	}

	if cov_err != .None {
		_write_err_line(
			io_ctx.stderr,
			"warning: X9405: informative coverage report unavailable (provider=",
			test_core.coverage_provider_name(provider),
			")",
		)
		return
	}
	defer test_coverage.coverage_report_destroy(&rep)

	// Best-effort read-only join against `.mimir/cache/index.v1.sqlite` (silently degrades if absent).
	if db_path, j_err := os.join_path({cache_dir, mimir_map.MAP_DB_FILENAME}, allocator); j_err == .None {
		defer delete(db_path, allocator)
		_ = test_coverage.join_uncovered_exports(&rep, db_path, allocator)
	}

	cov_fmt := test_coverage.Output_Format.Jsonl if json_mode else test_coverage.Output_Format.Compact
	test_coverage.format_coverage(io_ctx.stdout, &rep, cov_fmt)
}

// =============================================================================
// Native `node --test` and Custom Non-Vitest Runner Execution
// =============================================================================

@(private = "file", require_results)
_cmd_looks_like_vitest :: proc(cmd: []string) -> bool {
	for arg in cmd {
		if strings.contains(arg, "vitest") {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_run_non_vitest_runner :: proc(
	cfg: ^config.Config,
	cache_dir: string,
	runner_kind: test_core.Runner_Kind,
	targets: []string,
	filter_pattern: string,
	timeout_ms: i64,
	has_scope: bool,
	scope_summary: ^test_core.Scope_Summary,
	enable_node_v8_cov: bool,
	cov_dir: string,
	json_mode: bool,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	spec, disc_err := test_core.discover_runner(
		test_core.Run_Options{
			project_root = cfg.project_root,
			runner_kind  = runner_kind,
			runner_cmd   = cfg.test.runner_cmd,
		},
		allocator,
	)
	if disc_err != .None {
		res: test_core.Test_Run_Result
		res.status = .Runner_Error
		res.runner = runner_kind
		diag_arr := [1]test_core.Test_Diagnostic{{
			code    = test_core.DIAG_X_TEST_RUNNER_NOT_FOUND,
			message = "test runner not found",
			hint    = spec.hint,
			file    = cfg.project_root,
		}}
		res.diagnostics = diag_arr[:]
		if has_scope {
			res.scope = scope_summary^
			res.has_scope = true
		}
		out_fmt := test_core.Output_Format.Jsonl if json_mode else test_core.Output_Format.Compact
		test_core.format_run_result(io_ctx.stdout, &res, out_fmt)
		return .Usage_Or_Config
	}
	defer test_core.runner_spec_destroy(&spec)

	sb, sb_ok := test_core.create_run_sandbox(cache_dir, cfg.project_root, allocator)
	if !sb_ok {
		_write_err_line(io_ctx.stderr, "error: failed to create test sandbox directory")
		return .IO_Error
	}
	defer test_core.destroy_run_sandbox(&sb)

	argv, a_err := make([dynamic]string, 0, len(spec.argv) + len(targets) + 4, allocator)
	if a_err != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	defer delete(argv)

	owned_targets, ot_err := make([dynamic]string, 0, len(targets), allocator)
	if ot_err != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	defer {
		for s in owned_targets {
			delete(s, allocator)
		}
		delete(owned_targets)
	}

	for a in spec.argv {
		_, _ = append(&argv, a)
	}
	if runner_kind == .Node && len(filter_pattern) > 0 {
		_, _ = append(&argv, "--test-name-pattern", filter_pattern)
	}
	for t in targets {
		if len(t) > 0 && t[0] == '-' {
			prefixed, p_err := strings.concatenate({"./", t}, allocator)
			if p_err != .None {
				_write_err_line(io_ctx.stderr, "error: out of memory")
				return .IO_Error
			}
			_, _ = append(&owned_targets, prefixed)
			_, _ = append(&argv, prefixed)
		} else {
			_, _ = append(&argv, t)
		}
	}

	extra_env, ee_err := make([dynamic]test_core.Env_Var, 0, 4, allocator)
	if ee_err != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	defer delete(extra_env)
	_, _ = append(&extra_env,
		test_core.Env_Var{key = "CI", value = "true"},
		test_core.Env_Var{key = "NO_COLOR", value = "1"},
		test_core.Env_Var{key = "FORCE_COLOR", value = "0"},
	)
	if runner_kind == .Node && enable_node_v8_cov && len(cov_dir) > 0 {
		_, _ = append(&extra_env, test_core.Env_Var{key = "NODE_V8_COVERAGE", value = cov_dir})
	}

	proc_res := test_core.run_command_with_pgid_timeout(
		test_core.Proc_Options{
			argv          = argv[:],
			working_dir   = cfg.project_root,
			env_overrides = extra_env[:],
			stdout_path   = sb.stdout_log,
			stderr_path   = sb.stderr_log,
			timeout_ms    = timeout_ms,
		},
		allocator,
	)

	stdout_tail := ""
	stderr_tail := ""
	if proc_res.timed_out || proc_res.err != .None || proc_res.exit_code != 0 {
		stdout_tail = _read_bounded_clean_tail(sb.stdout_log, test_core.MAX_STDIO_TAIL_BYTES, allocator)
		stderr_tail = _read_bounded_clean_tail(sb.stderr_log, test_core.MAX_STDIO_TAIL_BYTES, allocator)
	}
	defer delete(stdout_tail, allocator)
	defer delete(stderr_tail, allocator)

	res := test_core.Test_Run_Result{
		runner      = runner_kind,
		exit_code   = proc_res.exit_code,
		signal      = proc_res.signal,
		timed_out   = proc_res.timed_out,
		duration_ms = proc_res.elapsed_ms,
	}
	if has_scope {
		res.scope = scope_summary^
		res.has_scope = true
	}

	diags_buf: [1]test_core.Test_Diagnostic
	if proc_res.timed_out {
		res.status = .Timeout
		res.stderr_tail = stderr_tail
		res.stdout_tail = stdout_tail
		timeout_msg := fmt.aprintf("test run exceeded timeout of %dms", timeout_ms, allocator = allocator)
		defer delete(timeout_msg, allocator)
		diags_buf[0] = test_core.Test_Diagnostic{
			code    = test_core.DIAG_X_TEST_TIMEOUT,
			message = timeout_msg,
			hint    = "increase --timeout-ms or isolate hanging async handles",
		}
		res.diagnostics = diags_buf[:]
		out_fmt := test_core.Output_Format.Jsonl if json_mode else test_core.Output_Format.Compact
		test_core.format_run_result(io_ctx.stdout, &res, out_fmt)
		return .Diag_Error
	}

	if proc_res.err != .None {
		res.status = .Runner_Error
		res.stderr_tail = stderr_tail
		res.stdout_tail = stdout_tail
		diags_buf[0] = test_core.Test_Diagnostic{
			code    = test_core.DIAG_X_TEST_RUNNER_FAILED,
			message = "failed to spawn test runner process",
			hint    = "verify runner executable permissions and PATH",
			file    = argv[0] if len(argv) > 0 else "",
		}
		res.diagnostics = diags_buf[:]
		out_fmt := test_core.Output_Format.Jsonl if json_mode else test_core.Output_Format.Compact
		test_core.format_run_result(io_ctx.stdout, &res, out_fmt)
		return .Usage_Or_Config if proc_res.err == .Executable_Not_Found else .Diag_Error
	}

	if proc_res.exit_code == 0 {
		res.status = .Pass
		res.report_valid = true
	} else {
		res.status = .Fail
		res.stderr_tail = stderr_tail
		res.stdout_tail = stdout_tail
	}

	out_fmt := test_core.Output_Format.Jsonl if json_mode else test_core.Output_Format.Compact
	test_core.format_run_result(io_ctx.stdout, &res, out_fmt)

	if runner_kind == .Node && enable_node_v8_cov && len(cov_dir) > 0 && res.status != .Runner_Error {
		_emit_node_v8_coverage(cov_dir, cfg.project_root, cache_dir, json_mode, io_ctx, allocator)
	}

	return .Ok if res.status == .Pass else .Diag_Error
}

@(private = "file")
_emit_node_v8_coverage :: proc(
	cov_dir: string,
	project_root: string,
	cache_dir: string,
	json_mode: bool,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) {
	entries, derr := os.read_all_directory_by_path(cov_dir, allocator)
	if derr != nil {
		return
	}
	defer os.file_info_slice_delete(entries, allocator)

	blobs, berr := make([dynamic]string, 0, len(entries), allocator)
	if berr != .None {
		return
	}
	defer {
		for b in blobs {
			delete(b, allocator)
		}
		delete(blobs)
	}

	for fi in entries {
		if fi.type != .Regular || !strings.has_suffix(fi.name, ".json") {
			continue
		}
		full, jerr := os.join_path({cov_dir, fi.name}, allocator)
		if jerr != .None {
			continue
		}
		data, rerr := os.read_entire_file(full, allocator)
		delete(full, allocator)
		if rerr != nil {
			continue
		}
		if _, aerr := append(&blobs, string(data)); aerr != .None {
			delete(data, allocator)
		}
	}

	if len(blobs) == 0 {
		_write_err_line(io_ctx.stderr, "warning: X9405: informative coverage report unavailable (provider=mimir-v8)")
		return
	}

	rep, cerr := test_coverage.parse_v8_coverage(
		blobs[:],
		test_coverage.V8_Parse_Options{project_root = project_root},
		allocator,
	)
	if cerr != .None {
		_write_err_line(io_ctx.stderr, "warning: X9405: informative coverage report unavailable (provider=mimir-v8)")
		return
	}
	defer test_coverage.coverage_report_destroy(&rep)

	if db_path, j_err := os.join_path({cache_dir, mimir_map.MAP_DB_FILENAME}, allocator); j_err == .None {
		defer delete(db_path, allocator)
		_ = test_coverage.join_uncovered_exports(&rep, db_path, allocator)
	}

	cov_fmt := test_coverage.Output_Format.Jsonl if json_mode else test_coverage.Output_Format.Compact
	test_coverage.format_coverage(io_ctx.stdout, &rep, cov_fmt)
}

// Bounded tail read with UTF-8 lead-byte safety and ANSI stripping (never reads runaway logs into RAM).
@(private = "file", require_results)
_read_bounded_clean_tail :: proc(path: string, max_bytes: int, allocator: mem.Allocator) -> string {
	if len(path) == 0 || max_bytes <= 0 || !os.is_file(path) {
		return ""
	}
	f, oerr := os.open(path)
	if oerr != nil || f == nil {
		return ""
	}
	defer _ = os.close(f)

	sz, serr := os.file_size(f)
	if serr != nil || sz <= 0 {
		return ""
	}
	to_read := int(min(sz, i64(max_bytes)))
	start_off := sz - i64(to_read)
	if start_off > 0 {
		if _, seek_err := os.seek(f, start_off, .Start); seek_err != nil {
			return ""
		}
	}

	buf, berr := make([]u8, to_read, allocator)
	if berr != .None {
		return ""
	}
	defer delete(buf, allocator)

	total := 0
	for total < to_read {
		n, rerr := os.read(f, buf[total:])
		if n > 0 {
			total += n
		}
		if rerr != nil || n == 0 {
			break
		}
	}
	if total == 0 {
		return ""
	}

	s := string(buf[:total])
	cut := 0
	if start_off > 0 {
		for cut < len(s) && (s[cut] & 0xc0) == 0x80 {
			cut += 1
		}
	}
	cleaned, ok := test_core.strip_ansi(s[cut:], allocator)
	if !ok {
		return ""
	}
	trimmed := strings.trim_space(cleaned)
	if len(trimmed) == len(cleaned) {
		return cleaned
	}
	out, cerr := strings.clone(trimmed, allocator)
	delete(cleaned, allocator)
	if cerr != .None {
		return ""
	}
	return out
}

@(private = "file", require_results)
_exit_code_for_test_result :: proc "contextless" (res: ^test_core.Test_Run_Result) -> Exit_Code {
	switch res.status {
	case .Pass:
		return .Ok
	case .Fail, .Timeout, .No_Tests:
		return .Diag_Error
	case .Runner_Error:
		for d in res.diagnostics {
			if d.code == test_core.DIAG_X_TEST_RUNNER_NOT_FOUND {
				return .Usage_Or_Config
			}
		}
		return .Diag_Error
	}
	return .Diag_Error
}
