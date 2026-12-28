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
import bproc "mimir_browser:proc"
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
			workspace    = config.Workspace_Config{cache_dir = config.DEFAULT_WORKSPACE_CACHE_DIR},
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
	sig_guard := bproc.install_pgid_cleanup_signal_handlers()
	defer bproc.restore_pgid_cleanup_signal_handlers(&sig_guard)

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
		case "chaos":
			return _cmd_test_chaos(args[1:], io_ctx, allocator)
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
	boundary_root: string = "",
) -> (
	provider: test_core.Coverage_Provider_Kind,
	fell_back_from: test_core.Coverage_Provider_Kind,
) {
	switch pref_cfg {
	case .Mimir_V8, .Auto:
		return .Mimir_V8, .None
	case .V8:
		if !test_core.is_coverage_provider_installed(project_root, .Vitest_V8, allocator, boundary_root) {
			return .Mimir_V8, .Vitest_V8
		}
		return .Vitest_V8, .None
	case .Istanbul:
		if !test_core.is_coverage_provider_installed(project_root, .Vitest_Istanbul, allocator, boundary_root) {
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

	runner_kind := _map_config_runner_kind(eff_runner)
	is_non_vitest := runner_kind == .Node || (runner_kind == .Custom && !_cmd_looks_like_vitest(cfg.test.runner_cmd))
	if flag_bail && is_non_vitest {
		_write_err_line(
			io_ctx.stderr,
			"warning: '--bail' is not supported with '--runner node' or non-Vitest custom runners; continuing without bail",
		)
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

	// Resolve cache directory (`<project_root>/<cfg.workspace.cache_dir>`).
	cache_rel := cfg.workspace.cache_dir if len(cfg.workspace.cache_dir) > 0 else config.DEFAULT_WORKSPACE_CACHE_DIR
	cache_dir, cd_owned, cd_ok := _resolve_path_from_dir(cfg.project_root, cache_rel, allocator)
	if !cd_ok {
		_write_err_line(io_ctx.stderr, "error: failed to resolve cache directory")
		return .IO_Error
	}
	defer if cd_owned {
		delete(cache_dir, allocator)
	}

	// Precedence rule (P2-2): if `cfg.project_root` itself has a root Vitest/Vite config,
	// root `package.json` referencing `vitest`, or root `node_modules/.bin/vitest`, keep the
	// existing single-root Vitest execution path 100% unchanged! Otherwise (polyglot root
	// with no root Vitest), discover nested JS/TS package roots strictly within `cfg.project_root`.
	polyglot_runs: [dynamic]_Polyglot_Pkg_Run
	use_polyglot_vitest := false
	defer {
		for &pr in polyglot_runs {
			delete(pr.targets)
		}
		delete(polyglot_runs)
	}
	if !is_non_vitest && runner_kind != .Custom && !test_core.dir_has_vitest_setup(cfg.project_root, allocator) {
		polyglot_runs, use_polyglot_vitest = _discover_polyglot_vitest_runs(
			&cfg,
			target_rels[:],
			&scope_arena,
			allocator,
		)
	}

	// Coverage setup (dual-path: Path A Vitest v8/istanbul vs Path B zero-dep mimir-v8).
	cov_provider := test_core.Coverage_Provider_Kind.None
	pref_cov_cfg := cli_cov_provider if has_cov_provider else cfg.test.coverage_provider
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
		if runner_kind == .Node {
			if pref_cov_cfg == .V8 || pref_cov_cfg == .Istanbul {
				req_name := "v8" if pref_cov_cfg == .V8 else "istanbul"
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
		} else if use_polyglot_vitest {
			// Polyglot multi-package Vitest resolves Path A vs Path B per package root (bounded to cfg.project_root).
			cov_provider = .Mimir_V8
		} else {
			selected, fell_back_from := _resolve_cli_coverage_provider(cfg.project_root, pref_cov_cfg, allocator)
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
			has_disk_cfg,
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

	// Polyglot multi-package Vitest execution (no root Vitest; 1+ nested JS/TS package roots).
	if use_polyglot_vitest {
		return _run_polyglot_vitest_packages(
			&cfg,
			has_disk_cfg,
			cache_dir,
			runner_kind,
			polyglot_runs[:],
			filter_pattern,
			eff_timeout_ms,
			flag_bail,
			has_scope,
			&scope_summary,
			flag_coverage && has_cov_sb && cov_provider != .None,
			pref_cov_cfg,
			cov_sb.run_dir if has_cov_sb else "",
			json_mode,
			io_ctx,
			allocator,
		)
	}

	// Classic single-root Vitest execution (default `.Auto`, `.Vitest`, or Vitest-based `.Custom`).
	// Security guard (S1): when `cfg.project_root` is a polyglot root (no root `package.json` and
	// no root Vitest setup), strictly confine upward runner discovery to `cfg.project_root` so an
	// empty polyglot repo never escapes into an outer parent directory's `node_modules/.bin/vitest`
	// or `package.json`. Subdirectory `mimir init` inside a hoisted monorepo has its own
	// `package.json` and keeps classic upward hoisted lookup intact.
	classic_boundary := ""
	if !test_core.dir_has_vitest_setup(cfg.project_root, allocator) {
		root_pkg_json, jerr := os.join_path({cfg.project_root, "package.json"}, allocator)
		if jerr == .None {
			if !os.is_file(root_pkg_json) {
				classic_boundary = cfg.project_root
			}
			delete(root_pkg_json, allocator)
		}
	}
	run_opts := test_core.Run_Options{
		project_root       = cfg.project_root,
		boundary_root      = classic_boundary,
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

	// Informative-only coverage parsing + auto-synced map export join (NEVER alters exit code!).
	if flag_coverage && has_cov_sb && cov_provider != .None && res.status != .Runner_Error {
		_emit_informative_coverage(
			&cfg,
			has_disk_cfg,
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
		// Without mimir.toml, check whether any non-test JS/TS/web source file changed; if so,
		// escalate cleanly because reverse dependents cannot be computed without a workspace map.
		// Non-JS manifests/sources (e.g. Cargo.toml, build.gradle) do not escalate JS tests.
		non_test_changed := false
		for r in out_changed_rels^ {
			if !workspace.glob_set_matches(&test_glob_set, r, false) && _is_js_ts_web_path(r) {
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
_join_coverage_map_exports :: proc(
	rep: ^test_coverage.Coverage_Report,
	cfg: ^config.Config,
	has_disk_cfg: bool,
	cache_dir: string,
	allocator: mem.Allocator,
) {
	if has_disk_cfg && cfg != nil {
		// Auto-sync the workspace map incrementally so `uncovered_exports` is never stale
		// after file edits without a manual `mimir map`. Best-effort: gracefully degrades
		// if the cache directory is read-only or unavailable.
		map_opts := mimir_map.Map_Options{
			project_root = cfg.project_root,
			cfg          = cfg,
			threads      = cfg.workspace.threads,
		}
		_, _ = mimir_map.sync_workspace(map_opts, allocator)
	}

	if db_path, j_err := os.join_path({cache_dir, mimir_map.MAP_SUBDIR, mimir_map.MAP_DB_FILENAME}, allocator); j_err == .None {
		defer delete(db_path, allocator)
		_ = test_coverage.join_uncovered_exports(rep, db_path, allocator)
	}
}

@(private = "file")
_emit_informative_coverage :: proc(
	cfg: ^config.Config,
	has_disk_cfg: bool,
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

	_join_coverage_map_exports(&rep, cfg, has_disk_cfg, cache_dir, allocator)

	cov_fmt := test_coverage.Output_Format.Jsonl if json_mode else test_coverage.Output_Format.Compact
	test_coverage.format_coverage(io_ctx.stdout, &rep, cov_fmt)
}

// =============================================================================
// Polyglot Multi-Package Vitest Discovery, Execution & Aggregation
// =============================================================================

@(private = "file")
_Polyglot_Pkg_Run :: struct {
	pkg_root: string,          // Canonical package root (owned by scope_arena)
	targets:  [dynamic]string, // Package-relative targets (each string owned by scope_arena)
	run_all:  bool,
}

@(private = "file")
_Path_A_Cov_Run :: struct {
	dir:      string,
	provider: test_core.Coverage_Provider_Kind,
}

@(private = "file", require_results)
_test_status_rank :: proc "contextless" (s: test_core.Test_Status) -> int {
	switch s {
	case .No_Tests:
		return 0
	case .Pass:
		return 1
	case .Fail:
		return 2
	case .Runner_Error:
		return 3
	case .Timeout:
		return 4
	}
	return 0
}

@(private = "file", require_results)
_effective_test_patterns :: proc(cfg: ^config.Config) -> []string {
	patterns := cfg.test.test_patterns
	if !cfg.has_test && cfg.has_map && len(cfg.map_cfg.test_patterns) > 0 {
		patterns = cfg.map_cfg.test_patterns
	}
	return patterns
}

@(private = "file", require_results)
_canonical_dir_str :: proc(dir: string, alloc: mem.Allocator) -> string {
	if real, err := os.get_absolute_path(dir, alloc); err == nil && len(real) > 0 {
		return real
	}
	if clean, cerr := os.clean_path(dir, alloc); cerr == nil && len(clean) > 0 {
		return clean
	}
	cloned, _ := strings.clone(dir, alloc)
	return cloned
}

@(private = "file", require_results)
_dir_has_package_json :: proc(dir: string, alloc: mem.Allocator) -> bool {
	if len(dir) == 0 {
		return false
	}
	pkg_path, jerr := os.join_path({dir, "package.json"}, alloc)
	if jerr != .None {
		return false
	}
	defer delete(pkg_path, alloc)
	return os.is_file(pkg_path)
}

@(private = "file", rodata)
_NODE_RUNNABLE_TEST_EXTS := [?]string{".js", ".mjs", ".cjs", ".ts", ".mts", ".cts", ".jsx", ".tsx"}

@(private = "file", require_results)
_is_node_runnable_test_ext :: proc(rel_path: string) -> bool {
	for ext in _NODE_RUNNABLE_TEST_EXTS {
		if strings.has_suffix(rel_path, ext) {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_path_has_node_modules :: proc(p: string) -> bool {
	return strings.has_prefix(p, "node_modules/") ||
		strings.has_prefix(p, "node_modules\\") ||
		strings.contains(p, "/node_modules/") ||
		strings.contains(p, "\\node_modules\\") ||
		strings.has_suffix(p, "/node_modules") ||
		strings.has_suffix(p, "\\node_modules")
}

@(private = "file", require_results)
_collect_pkgs_with_matching_tests :: proc(
	cfg: ^config.Config,
	scope_arena: ^arena.Arena,
	out_pkgs: ^map[string]struct{},
	allocator: mem.Allocator,
) -> bool {
	test_glob_set, tg_ok := workspace.glob_set_init(_effective_test_patterns(cfg), allocator)
	if !tg_ok {
		return false
	}
	defer workspace.glob_set_destroy(&test_glob_set)

	walk_res, walk_err := workspace.walk_workspace(workspace.Walk_Options{
		root_dir          = cfg.project_root,
		include           = cfg.workspace.include,
		ignore            = cfg.workspace.ignore,
		respect_gitignore = cfg.workspace.respect_gitignore,
		follow_symlinks   = false,
	}, allocator)
	if walk_err != .None {
		return false
	}
	defer workspace.walk_result_destroy(&walk_res)

	for ent in walk_res.entries {
		if !workspace.glob_set_matches(&test_glob_set, ent.rel_path, false) {
			continue
		}
		if pkg_root, found := workspace.discover_owning_package_root(ent.abs_path, cfg.project_root, allocator); found {
			defer delete(pkg_root, allocator)
			if pkg_root not_in out_pkgs^ {
				if owned, aerr := arena.alloc_string(scope_arena, pkg_root); aerr == nil {
					out_pkgs^[owned] = {}
				}
			}
		}
	}
	return true
}

@(private = "file", require_results)
_get_or_create_pkg_bucket :: proc(
	pkg_root_raw: string,
	buckets: ^[dynamic]_Polyglot_Pkg_Run,
	pkg_to_idx: ^map[string]int,
	scope_arena: ^arena.Arena,
	allocator: mem.Allocator,
) -> (
	idx: int,
	ok: bool,
) {
	if existing, found := pkg_to_idx^[pkg_root_raw]; found {
		return existing, true
	}
	owned_pkg, aerr := arena.alloc_string(scope_arena, pkg_root_raw)
	if aerr != nil {
		return -1, false
	}
	tgts, terr := make([dynamic]string, 0, 4, allocator)
	if terr != .None {
		return -1, false
	}
	new_idx := len(buckets^)
	if _, app_err := append(buckets, _Polyglot_Pkg_Run{pkg_root = owned_pkg, targets = tgts}); app_err != .None {
		delete(tgts)
		return -1, false
	}
	pkg_to_idx^[owned_pkg] = new_idx
	return new_idx, true
}

@(private = "file", require_results)
_discover_polyglot_vitest_runs :: proc(
	cfg: ^config.Config,
	target_rels: []string,
	scope_arena: ^arena.Arena,
	allocator: mem.Allocator,
) -> (
	runs: [dynamic]_Polyglot_Pkg_Run,
	use_polyglot: bool,
) {
	canon_root := _canonical_dir_str(cfg.project_root, allocator)
	defer delete(canon_root, allocator)

	buckets, b_err := make([dynamic]_Polyglot_Pkg_Run, 0, 4, allocator)
	if b_err != .None {
		return nil, false
	}
	cleanup_buckets := true
	defer if cleanup_buckets {
		for &b in buckets {
			delete(b.targets)
		}
		delete(buckets)
	}

	pkg_to_idx, pm_err := make(map[string]int, 8, allocator)
	if pm_err != .None {
		return nil, false
	}
	defer delete(pkg_to_idx)

	if len(target_rels) > 0 {
		// Lazy cache of workspace package roots if a target is a parent directory above a nested package.
		cached_ws_pkgs: []string
		has_cached_ws_pkgs := false
		defer if has_cached_ws_pkgs {
			for p in cached_ws_pkgs {
				delete(p, allocator)
			}
			delete(cached_ws_pkgs, allocator)
		}

		pkgs_with_tests, pwt_err := make(map[string]struct{}, 8, allocator)
		if pwt_err != .None {
			return nil, false
		}
		defer delete(pkgs_with_tests)
		checked_pwt := false

		for rel in target_rels {
			target_abs, jerr := os.join_path({cfg.project_root, rel}, allocator)
			if jerr != .None {
				return nil, false
			}
			defer delete(target_abs, allocator)

			if pkg_root, found := workspace.discover_owning_package_root(target_abs, cfg.project_root, allocator); found {
				defer delete(pkg_root, allocator)
				idx, ok := _get_or_create_pkg_bucket(pkg_root, &buckets, &pkg_to_idx, scope_arena, allocator)
				if !ok {
					return nil, false
				}
				if rebased, rok := workspace.rebase_rel_path_to_pkg(cfg.project_root, pkg_root, rel, allocator); rok {
					defer delete(rebased, allocator)
					if rebased == "." {
						buckets[idx].run_all = true
						clear(&buckets[idx].targets)
					} else if !buckets[idx].run_all {
						dup := false
						for existing in buckets[idx].targets {
							if existing == rebased {
								dup = true
								break
							}
						}
						if !dup {
							if owned_rel, oerr := arena.alloc_string(scope_arena, rebased); oerr == nil {
								_, _ = append(&buckets[idx].targets, owned_rel)
							}
						}
					}
				}
			} else if os.is_directory(target_abs) {
				// Target directory lies above one or more nested JS/TS package roots (e.g. `apps/desktop`).
				if !has_cached_ws_pkgs {
					if ws_pkgs, ws_ok := workspace.discover_workspace_package_roots(
						cfg.project_root,
						cfg.workspace.include,
						cfg.workspace.ignore,
						cfg.workspace.respect_gitignore,
						allocator,
					); ws_ok {
						cached_ws_pkgs = ws_pkgs
						has_cached_ws_pkgs = true
					}
				}
				canon_target := _canonical_dir_str(target_abs, allocator)
				defer delete(canon_target, allocator)

				for pkg in cached_ws_pkgs {
					if _path_has_node_modules(pkg) {
						continue
					}
					if !workspace.is_within_or_eq_canonical(pkg, canon_target) {
						continue
					}
					has_vitest := test_core.pkg_has_vitest_within_boundary(pkg, cfg.project_root, allocator)
					if !has_vitest {
						if !checked_pwt {
							_ = _collect_pkgs_with_matching_tests(cfg, scope_arena, &pkgs_with_tests, allocator)
							checked_pwt = true
						}
						if pkg not_in pkgs_with_tests {
							continue
						}
					}
					if idx, ok := _get_or_create_pkg_bucket(pkg, &buckets, &pkg_to_idx, scope_arena, allocator); ok {
						buckets[idx].run_all = true
						clear(&buckets[idx].targets)
					}
				}
			}
		}
	} else {
		discovered, disc_ok := workspace.discover_workspace_package_roots(
			cfg.project_root,
			cfg.workspace.include,
			cfg.workspace.ignore,
			cfg.workspace.respect_gitignore,
			allocator,
		)
		if !disc_ok || len(discovered) == 0 {
			return nil, false
		}
		defer {
			for p in discovered {
				delete(p, allocator)
			}
			delete(discovered, allocator)
		}

		pkgs_with_tests, pwt_err := make(map[string]struct{}, 8, allocator)
		if pwt_err != .None {
			return nil, false
		}
		defer delete(pkgs_with_tests)
		checked_pwt := false

		for pkg in discovered {
			if _path_has_node_modules(pkg) {
				continue
			}
			has_vitest := test_core.pkg_has_vitest_within_boundary(pkg, cfg.project_root, allocator)
			if !has_vitest {
				if !checked_pwt {
					_ = _collect_pkgs_with_matching_tests(cfg, scope_arena, &pkgs_with_tests, allocator)
					checked_pwt = true
				}
				if pkg not_in pkgs_with_tests {
					continue
				}
			}
			if idx, ok := _get_or_create_pkg_bucket(pkg, &buckets, &pkg_to_idx, scope_arena, allocator); ok {
				buckets[idx].run_all = true
			}
		}
	}

	// Only activate polyglot multi-package dispatch when at least one nested package root
	// strictly inside `cfg.project_root` was selected; classic root or empty falls back cleanly.
	if len(buckets) == 0 || (len(buckets) == 1 && buckets[0].pkg_root == canon_root) {
		return nil, false
	}

	if len(buckets) > 1 {
		slice.sort_by(buckets[:], proc(a, b: _Polyglot_Pkg_Run) -> bool {
			return a.pkg_root < b.pkg_root
		})
	}
	for &b in buckets {
		if b.run_all {
			clear(&b.targets)
		} else if len(b.targets) > 1 {
			slice.sort(b.targets[:])
		}
	}

	cleanup_buckets = false
	return buckets, true
}

@(private = "file", require_results)
_clone_failure_into_arena :: proc(
	a: ^arena.Arena,
	src: test_core.Test_Failure,
) -> (
	dst: test_core.Test_Failure,
	ok: bool,
) {
	dst = src
	e1, e2, e3, e4, e5, e6: mem.Allocator_Error
	dst.file, e1 = arena.alloc_string(a, src.file)
	dst.suite, e2 = arena.alloc_string(a, src.suite)
	dst.name, e3 = arena.alloc_string(a, src.name)
	dst.message, e4 = arena.alloc_string(a, src.message)
	dst.expected, e5 = arena.alloc_string(a, src.expected)
	dst.got, e6 = arena.alloc_string(a, src.got)
	if e1 != nil || e2 != nil || e3 != nil || e4 != nil || e5 != nil || e6 != nil {
		return {}, false
	}
	if len(src.frames) > 0 {
		frames, ferr := arena.alloc_slice(a, test_core.Stack_Frame, len(src.frames))
		if ferr != nil {
			return {}, false
		}
		for fr, i in src.frames {
			ff, ef1 := arena.alloc_string(a, fr.file)
			fn, ef2 := arena.alloc_string(a, fr.func)
			if ef1 != nil || ef2 != nil {
				return {}, false
			}
			frames[i] = test_core.Stack_Frame{
				file = ff,
				line = fr.line,
				col  = fr.col,
				func = fn,
			}
		}
		dst.frames = frames
	} else {
		dst.frames = nil
	}
	return dst, true
}

@(private = "file", require_results)
_clone_diag_into_arena :: proc(
	a: ^arena.Arena,
	src: test_core.Test_Diagnostic,
) -> (
	dst: test_core.Test_Diagnostic,
	ok: bool,
) {
	m, e1 := arena.alloc_string(a, src.message)
	h, e2 := arena.alloc_string(a, src.hint)
	f, e3 := arena.alloc_string(a, src.file)
	if e1 != nil || e2 != nil || e3 != nil {
		return {}, false
	}
	return test_core.Test_Diagnostic{
		code    = src.code,
		message = m,
		hint    = h,
		file    = f,
	}, true
}

@(private = "file", require_results)
_run_polyglot_vitest_packages :: proc(
	cfg: ^config.Config,
	has_disk_cfg: bool,
	cache_dir: string,
	runner_kind: test_core.Runner_Kind,
	pkg_runs: []_Polyglot_Pkg_Run,
	filter_pattern: string,
	timeout_ms: i64,
	flag_bail: bool,
	has_scope: bool,
	scope_summary: ^test_core.Scope_Summary,
	enable_coverage: bool,
	pref_cov_cfg: config.Test_Coverage_Provider,
	cov_run_dir: string,
	json_mode: bool,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	agg_arena: arena.Arena
	if aerr := arena.init(&agg_arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 1 * mem.Megabyte,
		commit_size  = 64 * mem.Kilobyte,
	}); aerr != nil {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	defer arena.destroy(&agg_arena)

	agg_failures, af_err := make([dynamic]test_core.Test_Failure, 0, 16, allocator)
	if af_err != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	defer delete(agg_failures)

	agg_diags, ad_err := make([dynamic]test_core.Test_Diagnostic, 0, 8, allocator)
	if ad_err != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	defer delete(agg_diags)

	path_a_runs, pa_err := make([dynamic]_Path_A_Cov_Run, 0, len(pkg_runs), allocator)
	if pa_err != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	defer {
		for r in path_a_runs {
			delete(r.dir, allocator)
		}
		delete(path_a_runs)
	}

	v8_out_dir := ""
	if enable_coverage && len(cov_run_dir) > 0 {
		if joined, jerr := os.join_path({cov_run_dir, "v8-out"}, allocator); jerr == .None {
			v8_out_dir = joined
		}
	}
	defer if len(v8_out_dir) > 0 {
		delete(v8_out_dir, allocator)
	}

	agg_res := test_core.Test_Run_Result{
		status       = .No_Tests,
		runner       = .Vitest if runner_kind == .Auto else runner_kind,
		report_valid = true,
	}
	has_status := false
	used_mimir_v8 := false
	warned_fallback_v8 := false
	warned_fallback_istanbul := false

	for &pkg_run, pkg_idx in pkg_runs {
		run_opts := test_core.Run_Options{
			project_root       = cfg.project_root,
			working_dir        = pkg_run.pkg_root,
			boundary_root      = cfg.project_root,
			cache_dir          = cache_dir,
			runner_kind        = runner_kind,
			runner_cmd         = cfg.test.runner_cmd,
			targets            = pkg_run.targets[:],
			filter             = filter_pattern,
			timeout_ms         = timeout_ms,
			bail               = flag_bail,
			pass_with_no_tests = false,
		}

		wf: test_coverage.Wrapper_Files
		has_wf := false
		pkg_dir_owned := ""

		if enable_coverage && len(cov_run_dir) > 0 {
			pkg_cov_prov, fell_back_from := _resolve_cli_coverage_provider(
				pkg_run.pkg_root,
				pref_cov_cfg,
				allocator,
				cfg.project_root,
			)
			if fell_back_from == .Vitest_V8 && !warned_fallback_v8 {
				_write_err_line(
					io_ctx.stderr,
					"warning: X9405: requested coverage provider 'vitest-v8' is not installed in node_modules; falling back to mimir-v8",
				)
				warned_fallback_v8 = true
			} else if fell_back_from == .Vitest_Istanbul && !warned_fallback_istanbul {
				_write_err_line(
					io_ctx.stderr,
					"warning: X9405: requested coverage provider 'vitest-istanbul' is not installed in node_modules; falling back to mimir-v8",
				)
				warned_fallback_istanbul = true
			}

			pkg_sub := fmt.aprintf("pkg-%d", pkg_idx, allocator = allocator)
			pkg_cov_dir, jerr := os.join_path({cov_run_dir, pkg_sub}, allocator)
			delete(pkg_sub, allocator)

			if jerr == .None {
				if pkg_cov_prov == .Mimir_V8 {
					gen_wf, wf_ok := test_coverage.generate_mimir_v8_wrapper(
						test_coverage.Wrapper_Config{
							project_root   = pkg_run.pkg_root,
							workspace_root = cfg.project_root,
							run_dir        = pkg_cov_dir,
							v8_out_dir     = v8_out_dir,
						},
						allocator,
					)
					delete(pkg_cov_dir, allocator)
					if wf_ok {
						wf = gen_wf
						has_wf = true
						run_opts.config_path = wf.config_path
						run_opts.coverage_enabled = false
						used_mimir_v8 = true
					} else {
						_write_err_line(io_ctx.stderr, "warning: X9405: failed to generate mimir-v8 coverage wrapper")
					}
				} else {
					_ = os.make_directory_all(pkg_cov_dir)
					run_opts.coverage_enabled = true
					run_opts.coverage_provider = pkg_cov_prov
					run_opts.coverage_dir = pkg_cov_dir
					pkg_dir_owned = pkg_cov_dir
				}
			}
		}

		pkg_res := test_core.run_vitest(run_opts, allocator)
		pkg_status := pkg_res.status

		if len(pkg_dir_owned) > 0 {
			if pkg_status != .Runner_Error {
				if _, aerr := append(&path_a_runs, _Path_A_Cov_Run{
					dir      = pkg_dir_owned,
					provider = run_opts.coverage_provider,
				}); aerr != .None {
					delete(pkg_dir_owned, allocator)
				}
			} else {
				delete(pkg_dir_owned, allocator)
			}
		}

		if pkg_res.runner != .Auto {
			agg_res.runner = pkg_res.runner
		}

		if !has_status || _test_status_rank(pkg_status) > _test_status_rank(agg_res.status) {
			agg_res.status = pkg_status
			agg_res.exit_code = pkg_res.exit_code
			agg_res.signal = pkg_res.signal
			has_status = true
		} else if agg_res.exit_code == 0 && pkg_res.exit_code != 0 {
			agg_res.exit_code = pkg_res.exit_code
			agg_res.signal = pkg_res.signal
		}

		agg_res.timed_out = agg_res.timed_out || pkg_res.timed_out
		agg_res.report_valid = agg_res.report_valid && pkg_res.report_valid
		agg_res.duration_ms += pkg_res.duration_ms
		agg_res.passed += pkg_res.passed
		agg_res.failed += pkg_res.failed
		agg_res.skipped += pkg_res.skipped
		agg_res.todo += pkg_res.todo
		agg_res.total += pkg_res.total
		agg_res.suites_passed += pkg_res.suites_passed
		agg_res.suites_failed += pkg_res.suites_failed
		agg_res.suites_total += pkg_res.suites_total

		for f in pkg_res.failures {
			if cloned, ok := _clone_failure_into_arena(&agg_arena, f); ok {
				_, _ = append(&agg_failures, cloned)
			}
		}
		for d in pkg_res.diagnostics {
			if cloned, ok := _clone_diag_into_arena(&agg_arena, d); ok {
				_, _ = append(&agg_diags, cloned)
			}
		}
		if len(agg_res.stderr_tail) == 0 && len(pkg_res.stderr_tail) > 0 {
			if s, err := arena.alloc_string(&agg_arena, pkg_res.stderr_tail); err == nil {
				agg_res.stderr_tail = s
			}
		}
		if len(agg_res.stdout_tail) == 0 && len(pkg_res.stdout_tail) > 0 {
			if s, err := arena.alloc_string(&agg_arena, pkg_res.stdout_tail); err == nil {
				agg_res.stdout_tail = s
			}
		}

		test_core.test_run_result_destroy(&pkg_res)
		if has_wf {
			test_coverage.wrapper_files_destroy(&wf)
		}

		if flag_bail && (pkg_status == .Fail || pkg_status == .Timeout || pkg_status == .Runner_Error) {
			break
		}
	}

	agg_res.failures = agg_failures[:]
	agg_res.diagnostics = agg_diags[:]
	if has_scope && scope_summary != nil {
		agg_res.scope = scope_summary^
		agg_res.has_scope = true
	}

	out_fmt := test_core.Output_Format.Jsonl if json_mode else test_core.Output_Format.Compact
	test_core.format_run_result(io_ctx.stdout, &agg_res, out_fmt)

	// Informative-only merged coverage across packages (NEVER alters exit code!).
	if enable_coverage && len(cov_run_dir) > 0 && agg_res.status != .Runner_Error {
		if used_mimir_v8 && len(path_a_runs) == 0 {
			_emit_informative_coverage(
				cfg,
				has_disk_cfg,
				.Mimir_V8,
				v8_out_dir,
				cfg.project_root,
				cache_dir,
				json_mode,
				io_ctx,
				allocator,
			)
		} else if len(path_a_runs) > 0 {
			_emit_merged_polyglot_coverage(
				cfg,
				has_disk_cfg,
				path_a_runs[:],
				used_mimir_v8,
				v8_out_dir,
				cache_dir,
				json_mode,
				io_ctx,
				allocator,
			)
		}
	}

	return _exit_code_for_test_result(&agg_res)
}

@(private = "file")
_emit_merged_polyglot_coverage :: proc(
	cfg: ^config.Config,
	has_disk_cfg: bool,
	path_a_runs: []_Path_A_Cov_Run,
	include_mimir_v8: bool,
	v8_out_dir: string,
	cache_dir: string,
	json_mode: bool,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) {
	parsed, perr := make([dynamic]test_coverage.Coverage_Report, 0, len(path_a_runs) + 1, allocator)
	if perr != .None {
		return
	}
	defer {
		for &r in parsed {
			test_coverage.coverage_report_destroy(&r)
		}
		delete(parsed)
	}

	primary_prov := test_coverage.Provider_Kind.Unknown
	for run in path_a_runs {
		cov_json_path, jerr := os.join_path({run.dir, "coverage-final.json"}, allocator)
		if jerr != .None {
			continue
		}
		prov := test_coverage.Provider_Kind.Vitest_V8 if run.provider == .Vitest_V8 else test_coverage.Provider_Kind.Vitest_Istanbul
		if primary_prov == .Unknown {
			primary_prov = prov
		}
		rep, cerr := test_coverage.parse_istanbul_coverage_file(cov_json_path, cfg.project_root, prov, allocator)
		delete(cov_json_path, allocator)
		if cerr == .None {
			if _, aerr := append(&parsed, rep); aerr != .None {
				test_coverage.coverage_report_destroy(&rep)
			}
		}
	}

	if include_mimir_v8 && len(v8_out_dir) > 0 && os.is_directory(v8_out_dir) {
		if rep, cerr := test_coverage.parse_v8_coverage_dir(v8_out_dir, cfg.project_root, allocator); cerr == .None {
			if primary_prov == .Unknown {
				primary_prov = .Mimir_V8
			}
			if _, aerr := append(&parsed, rep); aerr != .None {
				test_coverage.coverage_report_destroy(&rep)
			}
		}
	}

	if len(parsed) == 0 {
		_write_err_line(io_ctx.stderr, "warning: X9405: informative coverage report unavailable (provider=vitest-v8)")
		return
	}

	cov_fmt := test_coverage.Output_Format.Jsonl if json_mode else test_coverage.Output_Format.Compact
	if len(parsed) == 1 {
		_join_coverage_map_exports(&parsed[0], cfg, has_disk_cfg, cache_dir, allocator)
		test_coverage.format_coverage(io_ctx.stdout, &parsed[0], cov_fmt)
		return
	}

	merged, merr := test_coverage.merge_coverage_reports(parsed[:], cfg.project_root, primary_prov, allocator)
	if merr != .None {
		_write_err_line(io_ctx.stderr, "warning: X9405: failed to merge multi-package coverage reports")
		return
	}
	defer test_coverage.coverage_report_destroy(&merged)

	_join_coverage_map_exports(&merged, cfg, has_disk_cfg, cache_dir, allocator)
	test_coverage.format_coverage(io_ctx.stdout, &merged, cov_fmt)
}

@(private = "file", require_results)
_resolve_polyglot_node_scope :: proc(
	cfg: ^config.Config,
	targets: []string,
	node_arena: ^arena.Arena,
	allocator: mem.Allocator,
) -> (
	working_dir: string,
	eff_targets: []string,
	eff_setup_files: []string,
	empty_no_tests: bool,
) {
	working_dir = cfg.project_root
	eff_targets = targets
	eff_setup_files = cfg.test.setup_files

	// Classic root package.json -> preserve existing single-root `node --test` behavior unchanged.
	if _dir_has_package_json(cfg.project_root, allocator) {
		return working_dir, eff_targets, eff_setup_files, false
	}

	canon_root := _canonical_dir_str(cfg.project_root, allocator)
	defer delete(canon_root, allocator)

	rebase_setup_files_to_dir :: proc(
		cfg: ^config.Config,
		pkg_root: string,
		node_arena: ^arena.Arena,
		allocator: mem.Allocator,
	) -> []string {
		if len(cfg.test.setup_files) == 0 {
			return nil
		}
		out, serr := arena.alloc_slice(node_arena, string, len(cfg.test.setup_files))
		if serr != nil {
			return cfg.test.setup_files
		}
		for sf, i in cfg.test.setup_files {
			if rebased, rok := workspace.rebase_rel_path_to_pkg(cfg.project_root, pkg_root, sf, allocator); rok {
				defer delete(rebased, allocator)
				if owned, aerr := arena.alloc_string(node_arena, rebased); aerr == nil {
					out[i] = owned
					continue
				}
			}
			if abs_sf, jerr := os.join_path({cfg.project_root, sf}, allocator); jerr == .None {
				defer delete(abs_sf, allocator)
				if owned, aerr := arena.alloc_string(node_arena, abs_sf); aerr == nil {
					out[i] = owned
					continue
				}
			}
			out[i] = sf
		}
		return out
	}

	// Explicit targets: if all targets share a single nested package root, run from `sole_pkg_root` with rebased targets.
	if len(targets) > 0 {
		sole_pkg := ""
		all_same := true
		for rel in targets {
			abs_t, jerr := os.join_path({cfg.project_root, rel}, allocator)
			if jerr != .None {
				all_same = false
				break
			}
			pkg, found := workspace.discover_owning_package_root(abs_t, cfg.project_root, allocator)
			delete(abs_t, allocator)
			if !found || pkg == canon_root {
				if found {
					delete(pkg, allocator)
				}
				all_same = false
				break
			}
			if len(sole_pkg) == 0 {
				sole_pkg = pkg
			} else if sole_pkg != pkg {
				delete(pkg, allocator)
				all_same = false
				break
			} else {
				delete(pkg, allocator)
			}
		}
		defer if len(sole_pkg) > 0 {
			delete(sole_pkg, allocator)
		}

		if all_same && len(sole_pkg) > 0 {
			rebased_list, rerr := arena.alloc_slice(node_arena, string, len(targets))
			if rerr == nil {
				all_rebased := true
				for rel, i in targets {
					if rb, rok := workspace.rebase_rel_path_to_pkg(cfg.project_root, sole_pkg, rel, allocator); rok {
						defer delete(rb, allocator)
						if owned, oerr := arena.alloc_string(node_arena, rb); oerr == nil {
							rebased_list[i] = owned
						} else {
							all_rebased = false
							break
						}
					} else {
						all_rebased = false
						break
					}
				}
				if all_rebased {
					if owned_wd, werr := arena.alloc_string(node_arena, sole_pkg); werr == nil {
						return owned_wd, rebased_list, rebase_setup_files_to_dir(cfg, sole_pkg, node_arena, allocator), false
					}
				}
			}
		}
		return working_dir, eff_targets, eff_setup_files, false
	}

	// No explicit targets in a polyglot root (no root `package.json`):
	// Discover matching JS/TS test files respecting `[workspace].include`/`ignore` so `node --test`
	// never scans Rust/Android directories.
	test_glob_set, tg_ok := workspace.glob_set_init(_effective_test_patterns(cfg), allocator)
	if !tg_ok {
		return working_dir, eff_targets, eff_setup_files, false
	}
	defer workspace.glob_set_destroy(&test_glob_set)

	walk_res, walk_err := workspace.walk_workspace(workspace.Walk_Options{
		root_dir          = cfg.project_root,
		include           = cfg.workspace.include,
		ignore            = cfg.workspace.ignore,
		respect_gitignore = cfg.workspace.respect_gitignore,
		follow_symlinks   = false,
	}, allocator)
	if walk_err != .None {
		return working_dir, eff_targets, eff_setup_files, false
	}
	defer workspace.walk_result_destroy(&walk_res)

	found_tests, ft_err := make([dynamic]string, 0, 16, allocator)
	if ft_err != .None {
		return working_dir, eff_targets, eff_setup_files, false
	}
	defer delete(found_tests)

	for ent in walk_res.entries {
		if _path_has_node_modules(ent.rel_path) {
			continue
		}
		if !_is_node_runnable_test_ext(ent.rel_path) {
			continue
		}
		if !workspace.glob_set_matches(&test_glob_set, ent.rel_path, false) {
			continue
		}
		if owned, oerr := arena.alloc_string(node_arena, ent.rel_path); oerr == nil {
			_, _ = append(&found_tests, owned)
		}
	}

	// Check if there is a sole nested package root.
	sole_pkg := ""
	if pkgs, pok := workspace.discover_workspace_package_roots(
		cfg.project_root,
		cfg.workspace.include,
		cfg.workspace.ignore,
		cfg.workspace.respect_gitignore,
		allocator,
	); pok {
		non_nm_count := 0
		non_nm_sole := ""
		for p in pkgs {
			if !_path_has_node_modules(p) {
				non_nm_count += 1
				non_nm_sole = p
			}
		}
		if non_nm_count == 1 && non_nm_sole != canon_root {
			sole_pkg, _ = strings.clone(non_nm_sole, allocator)
		}
		for p in pkgs {
			delete(p, allocator)
		}
		delete(pkgs, allocator)
	}
	defer if len(sole_pkg) > 0 {
		delete(sole_pkg, allocator)
	}

	if len(found_tests) > 0 {
		if len(sole_pkg) > 0 {
			rebased_list, rerr := arena.alloc_slice(node_arena, string, len(found_tests))
			if rerr == nil {
				all_in_sole := true
				for rel, i in found_tests {
					if rb, rok := workspace.rebase_rel_path_to_pkg(cfg.project_root, sole_pkg, rel, allocator); rok {
						defer delete(rb, allocator)
						if owned, oerr := arena.alloc_string(node_arena, rb); oerr == nil {
							rebased_list[i] = owned
						} else {
							all_in_sole = false
							break
						}
					} else {
						all_in_sole = false
						break
					}
				}
				if all_in_sole {
					if owned_wd, werr := arena.alloc_string(node_arena, sole_pkg); werr == nil {
						return owned_wd, rebased_list, rebase_setup_files_to_dir(cfg, sole_pkg, node_arena, allocator), false
					}
				}
			}
		}
		if cloned, cerr := arena.alloc_slice_clone(node_arena, found_tests[:]); cerr == nil {
			return cfg.project_root, cloned, cfg.test.setup_files, false
		}
	}

	if len(sole_pkg) > 0 {
		if owned_wd, werr := arena.alloc_string(node_arena, sole_pkg); werr == nil {
			return owned_wd, nil, rebase_setup_files_to_dir(cfg, sole_pkg, node_arena, allocator), false
		}
	}

	if len(cfg.workspace.include) > 0 {
		return cfg.project_root, nil, cfg.test.setup_files, true
	}
	return working_dir, eff_targets, eff_setup_files, false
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
	has_disk_cfg: bool,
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
	node_scope_arena: arena.Arena
	has_node_scope_arena := false
	defer if has_node_scope_arena {
		arena.destroy(&node_scope_arena)
	}

	eff_working_dir := cfg.project_root
	eff_targets := targets
	eff_setup_files := cfg.test.setup_files

	if runner_kind == .Node {
		if arena.init(&node_scope_arena, arena.Arena_Options{
			mode         = .Growing_VM,
			reserve_size = 64 * mem.Kilobyte,
			commit_size  = 16 * mem.Kilobyte,
		}) == nil {
			has_node_scope_arena = true
			wd, tgts, sfs, empty_no_tests := _resolve_polyglot_node_scope(cfg, targets, &node_scope_arena, allocator)
			if empty_no_tests {
				res := test_core.Test_Run_Result{
					status       = .No_Tests,
					runner       = .Node,
					exit_code    = 0,
					report_valid = true,
				}
				if has_scope && scope_summary != nil {
					res.scope = scope_summary^
					res.has_scope = true
				}
				out_fmt := test_core.Output_Format.Jsonl if json_mode else test_core.Output_Format.Compact
				test_core.format_run_result(io_ctx.stdout, &res, out_fmt)
				return _exit_code_for_test_result(&res)
			}
			eff_working_dir = wd
			eff_targets = tgts
			eff_setup_files = sfs
		}
	}

	spec, disc_err := test_core.discover_runner(
		test_core.Run_Options{
			project_root  = cfg.project_root,
			working_dir   = eff_working_dir if eff_working_dir != cfg.project_root else "",
			boundary_root = cfg.project_root if eff_working_dir != cfg.project_root else "",
			runner_kind   = runner_kind,
			runner_cmd    = cfg.test.runner_cmd,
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

	argv, a_err := make([dynamic]string, 0, len(spec.argv) + len(eff_setup_files) * 2 + len(eff_targets) + 8, allocator)
	if a_err != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	defer delete(argv)

	owned_args, ot_err := make([dynamic]string, 0, len(eff_targets) + len(eff_setup_files) + 4, allocator)
	if ot_err != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	defer {
		for s in owned_args {
			delete(s, allocator)
		}
		delete(owned_args)
	}

	if runner_kind == .Node {
		node_opts_env, has_node_opts := os.lookup_env("NODE_OPTIONS", allocator)
		defer if has_node_opts {
			delete(node_opts_env, allocator)
		}
		want_transform := test_core.should_enable_node_transform_types(
			eff_targets,
			eff_setup_files,
			node_opts_env if has_node_opts else "",
		)
		node_bin := spec.argv[0] if len(spec.argv) > 0 else "node"
		enable_transform := want_transform && test_core.node_supports_transform_types(node_bin, allocator)
		node_argv, nav_ok := test_core.build_node_test_args(
			test_core.Node_Test_Arg_Options{
				node_bin               = node_bin,
				setup_files            = eff_setup_files,
				targets                = eff_targets,
				filter_pattern         = filter_pattern,
				enable_transform_types = enable_transform,
			},
			allocator,
		)
		if !nav_ok {
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return .IO_Error
		}
		for s in node_argv {
			_, _ = append(&owned_args, s)
			_, _ = append(&argv, s)
		}
		delete(node_argv, allocator)
	} else {
		for a in spec.argv {
			_, _ = append(&argv, a)
		}
		for t in eff_targets {
			if len(t) > 0 && t[0] == '-' {
				prefixed, p_err := strings.concatenate({"./", t}, allocator)
				if p_err != .None {
					_write_err_line(io_ctx.stderr, "error: out of memory")
					return .IO_Error
				}
				_, _ = append(&owned_args, prefixed)
				_, _ = append(&argv, prefixed)
			} else {
				_, _ = append(&argv, t)
			}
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
			working_dir   = eff_working_dir,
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

	tap_arena: arena.Arena
	has_tap_arena := false
	defer if has_tap_arena {
		arena.destroy(&tap_arena)
	}

	if runner_kind == .Node {
		if arena.init(&tap_arena, arena.Arena_Options{
			mode         = .Growing_VM,
			reserve_size = 512 * mem.Kilobyte,
			commit_size  = 32 * mem.Kilobyte,
		}) == nil {
			has_tap_arena = true
			if raw_tap, tap_ok := _read_bounded_clean_file(sb.stdout_log, _MAX_NODE_TAP_BYTES, allocator); tap_ok {
				defer delete(raw_tap, allocator)
				if len(raw_tap) > 0 {
					_parse_node_tap_report(&tap_arena, raw_tap, cfg.project_root, &res, allocator, stderr_tail)
				}
			}
			// If Node exited non-zero without producing any parsed TAP failure (e.g. broken `--import`
			// setup file or CLI startup error), parse `stderr_tail` into a structured `Test_Failure`!
			if proc_res.exit_code != 0 && len(res.failures) == 0 && len(stderr_tail) > 0 {
				se := test_core.extract_node_stderr_error_from_text(&tap_arena, stderr_tail, cfg.project_root, allocator)
				if se.found {
					if f_slice, ferr := arena.alloc_slice(&tap_arena, test_core.Test_Failure, 1); ferr == nil {
						suite_lbl, _ := arena.alloc_string(&tap_arena, "(node)")
						f_slice[0] = test_core.Test_Failure{
							file    = se.file,
							line    = se.line,
							col     = se.col,
							name    = suite_lbl,
							kind    = se.kind,
							message = se.message,
							frames  = se.frames,
						}
						res.failures = f_slice
						if res.failed == 0 {
							res.failed = 1
						}
					}
				}
			}
		}
	}

	if proc_res.exit_code == 0 {
		res.status = .Fail if res.failed > 0 else .Pass
		res.report_valid = true
	} else {
		res.status = .Fail
		res.stderr_tail = stderr_tail
		res.stdout_tail = stdout_tail
	}

	out_fmt := test_core.Output_Format.Jsonl if json_mode else test_core.Output_Format.Compact
	test_core.format_run_result(io_ctx.stdout, &res, out_fmt)

	if runner_kind == .Node && enable_node_v8_cov && len(cov_dir) > 0 && res.status != .Runner_Error {
		_emit_node_v8_coverage(cfg, has_disk_cfg, cov_dir, cfg.project_root, cache_dir, json_mode, io_ctx, allocator)
	}

	return .Ok if res.status == .Pass else .Diag_Error
}

// Hard caps on V8 coverage JSON reads (64 MiB per file, 256 MiB aggregate) to prevent OOM.
MAX_V8_COV_FILE_BYTES :: 64 * 1024 * 1024
MAX_V8_COV_TOTAL_BYTES :: 256 * 1024 * 1024

@(private = "file")
_emit_node_v8_coverage :: proc(
	cfg: ^config.Config,
	has_disk_cfg: bool,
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

	total_bytes := i64(0)
	cap_exceeded := false
	for fi in entries {
		if fi.type != .Regular || !strings.has_suffix(fi.name, ".json") {
			continue
		}
		full, jerr := os.join_path({cov_dir, fi.name}, allocator)
		if jerr != .None {
			continue
		}
		file_size := fi.size
		if st, st_err := os.stat(full, allocator); st_err == nil {
			file_size = st.size
			os.file_info_delete(st, allocator)
		}
		if file_size > i64(MAX_V8_COV_FILE_BYTES) || total_bytes + file_size > i64(MAX_V8_COV_TOTAL_BYTES) {
			delete(full, allocator)
			cap_exceeded = true
			continue
		}
		data, rerr := os.read_entire_file(full, allocator)
		delete(full, allocator)
		if rerr != nil {
			continue
		}
		if len(data) > MAX_V8_COV_FILE_BYTES || total_bytes + i64(len(data)) > i64(MAX_V8_COV_TOTAL_BYTES) {
			delete(data, allocator)
			cap_exceeded = true
			continue
		}
		total_bytes += i64(len(data))
		if _, aerr := append(&blobs, string(data)); aerr != .None {
			delete(data, allocator)
		}
	}

	if cap_exceeded {
		_write_err_line(io_ctx.stderr, "warning: X9405: coverage output exceeded size cap (64 MiB/file, 256 MiB total); skipping oversized blobs")
	}

	if len(blobs) == 0 {
		if !cap_exceeded {
			_write_err_line(io_ctx.stderr, "warning: X9405: informative coverage report unavailable (provider=mimir-v8)")
		}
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

	_join_coverage_map_exports(&rep, cfg, has_disk_cfg, cache_dir, allocator)

	cov_fmt := test_coverage.Output_Format.Jsonl if json_mode else test_coverage.Output_Format.Compact
	test_coverage.format_coverage(io_ctx.stdout, &rep, cov_fmt)
}

@(private = "file")
_MAX_NODE_TAP_BYTES :: 8 * mem.Megabyte

// Bounded full-file read from start with ANSI stripping for structured `node --test` TAP parsing.
@(private = "file", require_results)
_read_bounded_clean_file :: proc(path: string, max_bytes: int, allocator: mem.Allocator) -> (string, bool) {
	if len(path) == 0 || max_bytes <= 0 || !os.is_file(path) {
		return "", false
	}
	f, oerr := os.open(path)
	if oerr != nil || f == nil {
		return "", false
	}
	defer _ = os.close(f)

	sz, serr := os.file_size(f)
	if serr != nil || sz <= 0 {
		return "", true
	}
	to_read := int(min(sz, i64(max_bytes)))
	buf, berr := make([]u8, to_read, allocator)
	if berr != .None {
		return "", false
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
		return "", true
	}
	cleaned, ok := test_core.strip_ansi(string(buf[:total]), allocator)
	if !ok {
		return "", false
	}
	return cleaned, true
}

@(private = "file")
_Tap_Subtest_Frame :: struct {
	indent:        int,
	name:          string,
	has_children:  bool,
	is_empty_plan: bool,
}

@(private = "file")
_Tap_Yaml_Info :: struct {
	type_str:     string,
	file:         string,
	line:         u32,
	col:          u32,
	failure_type: string,
	error_msg:    string,
	code:         string,
	err_name:     string,
	expected:     string,
	actual:       string,
	frames:       []test_core.Stack_Frame,
}

// Parses Node.js `node --test` TAP v13 output (supporting both flat `test(...)` and nested
// `describe(...)`/`it(...)` suites, `# SKIP`/`# TODO` directives, YAML failure diagnostics,
// stack frames, and authoritative top-level `# tests`/`# suites`/`# pass`/`# fail`/`# cancelled`/
// `# skipped`/`# todo` summary counters). All owned failure strings/slices are allocated in `a`.
@(private = "package")
_parse_node_tap_report :: proc(
	a: ^arena.Arena,
	tap_text: string,
	project_root: string,
	res: ^test_core.Test_Run_Result,
	alloc: mem.Allocator,
	stderr_tail: string = "",
) {
	if a == nil || res == nil || len(tap_text) == 0 {
		return
	}

	lines, l_err := make([dynamic]string, 0, 128, alloc)
	if l_err != .None {
		return
	}
	defer delete(lines)

	rest := tap_text
	for len(rest) > 0 {
		nl := strings.index_byte(rest, '\n')
		ln: string
		if nl < 0 {
			ln = rest
			rest = ""
		} else {
			ln = rest[:nl]
			rest = rest[nl + 1:]
		}
		if len(ln) > 0 && ln[len(ln) - 1] == '\r' {
			ln = ln[:len(ln) - 1]
		}
		_, _ = append(&lines, ln)
	}

	stack, st_err := make([dynamic]_Tap_Subtest_Frame, 0, 16, alloc)
	if st_err != .None {
		return
	}
	defer delete(stack)

	failures, f_err := make([dynamic]test_core.Test_Failure, 0, 8, alloc)
	if f_err != .None {
		return
	}
	defer delete(failures)

	pending_diag, pd_err := make([dynamic]string, 0, 32, alloc)
	if pd_err != .None {
		return
	}
	defer delete(pending_diag)

	saw_tap := false
	has_summary := false
	sum_tests := 0
	sum_suites := 0
	sum_pass := 0
	sum_fail := 0
	sum_cancelled := 0
	sum_skipped := 0
	sum_todo := 0

	fb_passed := 0
	fb_failed := 0
	fb_skipped := 0
	fb_todo := 0
	fb_total := 0

	parsed_suites_total := 0
	parsed_suites_passed := 0
	parsed_suites_failed := 0
	pending_empty_plan := false
	empty_plan_passed := 0

	i := 0
	for i < len(lines) {
		raw_line := lines[i]
		indent := _tap_leading_spaces(raw_line)
		trimmed := strings.trim_right_space(raw_line[indent:])
		i += 1
		if len(trimmed) == 0 {
			continue
		}

		if strings.has_prefix(trimmed, "TAP version ") {
			saw_tap = true
			continue
		}

		// Node.js emits top-level `1..0` right before a synthetic file test point when a test file
		// had 0 matching tests (e.g. under `--test-name-pattern`). Track it so empty-match files
		// are not falsely counted as passed tests.
		if indent == 0 && trimmed == "1..0" {
			saw_tap = true
			pending_empty_plan = true
			continue
		}

		// Authoritative top-level Node TAP summary block (`# tests N`, `# suites N`, ...).
		if indent == 0 && strings.has_prefix(trimmed, "# ") {
			if n, ok := _tap_parse_summary_counter(trimmed, "# tests "); ok {
				sum_tests = n
				has_summary = true
				saw_tap = true
				continue
			}
			if n, ok := _tap_parse_summary_counter(trimmed, "# suites "); ok {
				sum_suites = n
				has_summary = true
				saw_tap = true
				continue
			}
			if n, ok := _tap_parse_summary_counter(trimmed, "# pass "); ok {
				sum_pass = n
				has_summary = true
				saw_tap = true
				continue
			}
			if n, ok := _tap_parse_summary_counter(trimmed, "# fail "); ok {
				sum_fail = n
				has_summary = true
				saw_tap = true
				continue
			}
			if n, ok := _tap_parse_summary_counter(trimmed, "# cancelled "); ok {
				sum_cancelled = n
				has_summary = true
				saw_tap = true
				continue
			}
			if n, ok := _tap_parse_summary_counter(trimmed, "# skipped "); ok {
				sum_skipped = n
				has_summary = true
				saw_tap = true
				continue
			}
			if n, ok := _tap_parse_summary_counter(trimmed, "# todo "); ok {
				sum_todo = n
				has_summary = true
				saw_tap = true
				continue
			}
			if strings.has_prefix(trimmed, "# duration_ms ") {
				continue
			}
			if !strings.has_prefix(trimmed, "# Subtest:") {
				diag_body := strings.trim_space(trimmed[len("# "):])
				if !test_core.is_node_warning_noise_line(diag_body) {
					_, _ = append(&pending_diag, diag_body)
				}
				continue
			}
		}

		// Subtest header (`# Subtest: <name>` at any nesting level).
		if strings.has_prefix(trimmed, "# Subtest:") {
			saw_tap = true
			sub_name := strings.trim_space(trimmed[len("# Subtest:"):])
			for len(stack) > 0 && stack[len(stack) - 1].indent >= indent {
				pop(&stack)
			}
			if len(stack) > 0 {
				stack[len(stack) - 1].has_children = true
			}
			frame_empty_plan := indent == 0 && pending_empty_plan
			if indent == 0 {
				pending_empty_plan = false
			}
			_, _ = append(&stack, _Tap_Subtest_Frame{
				indent        = indent,
				name          = sub_name,
				has_children  = false,
				is_empty_plan = frame_empty_plan,
			})
			continue
		}

		// Test point (`ok N - desc [# SKIP|# TODO]` or `not ok N - desc [# SKIP|# TODO]`).
		is_ok, desc, is_skip, is_todo, is_tp := _tap_parse_test_point(trimmed)
		if !is_tp {
			continue
		}
		saw_tap = true

		// Consume optional indented YAML diagnostic block (`---` ... `...`) right after this test point.
		yaml_info: _Tap_Yaml_Info
		if i < len(lines) {
			next_indent := _tap_leading_spaces(lines[i])
			next_trim := strings.trim_right_space(lines[i][next_indent:])
			if next_indent > indent && next_trim == "---" {
				yaml_info, i = _tap_parse_yaml_block(a, lines[:], i, next_indent, project_root, alloc)
			}
		}

		// Pop matching/deeper subtest frames to determine whether this node had nested subtests
		// and recover its enclosing suite path.
		had_children := false
		is_empty_plan_file := indent == 0 && pending_empty_plan
		if indent == 0 {
			pending_empty_plan = false
		}
		for len(stack) > 0 && stack[len(stack) - 1].indent >= indent {
			popped := pop(&stack)
			if popped.indent == indent {
				if popped.has_children {
					had_children = true
				}
				if popped.is_empty_plan {
					is_empty_plan_file = true
				}
				if len(desc) == 0 && len(popped.name) > 0 {
					desc = popped.name
				}
			}
		}
		if len(stack) > 0 {
			stack[len(stack) - 1].has_children = true
		}

		is_suite := yaml_info.type_str == "suite" || (len(yaml_info.type_str) == 0 && had_children)
		if is_suite {
			parsed_suites_total += 1
			if is_ok || is_skip || is_todo {
				parsed_suites_passed += 1
				clear(&pending_diag)
			} else {
				parsed_suites_failed += 1
				// Only record suite-level failure when it's NOT merely rolling up child `subtestsFailed`.
				if yaml_info.failure_type != "subtestsFailed" {
					f := _tap_build_test_failure(a, stack[:], desc, &yaml_info, true, alloc)
					_tap_enrich_opaque_failure(a, &f, pending_diag[:], stderr_tail, project_root, alloc)
					_, _ = append(&failures, f)
				}
				clear(&pending_diag)
			}
			continue
		}

		// Ignore Node's synthetic passing file entry emitted after `1..0` (0 matched tests).
		if is_empty_plan_file && is_ok && !is_skip && !is_todo && !had_children {
			empty_plan_passed += 1
			clear(&pending_diag)
			continue
		}

		// Leaf test point.
		fb_total += 1
		if is_skip {
			fb_skipped += 1
			clear(&pending_diag)
		} else if is_todo {
			fb_todo += 1
			clear(&pending_diag)
		} else if is_ok {
			fb_passed += 1
			clear(&pending_diag)
		} else {
			fb_failed += 1
			if yaml_info.failure_type != "subtestsFailed" {
				f := _tap_build_test_failure(a, stack[:], desc, &yaml_info, false, alloc)
				_tap_enrich_opaque_failure(a, &f, pending_diag[:], stderr_tail, project_root, alloc)
				_, _ = append(&failures, f)
			}
			clear(&pending_diag)
		}
	}

	if !saw_tap {
		return
	}

	res.report_valid = true
	if has_summary {
		res.passed = max(0, sum_pass - empty_plan_passed)
		res.failed = sum_fail + sum_cancelled
		res.skipped = sum_skipped
		res.todo = sum_todo
		res.total = max(0, sum_tests - empty_plan_passed)
		if res.total == 0 && (res.passed + res.failed + res.skipped + res.todo) > 0 {
			res.total = res.passed + res.failed + res.skipped + res.todo
		}
		if sum_suites > 0 {
			res.suites_total = sum_suites
			sf := min(parsed_suites_failed, sum_suites)
			if res.failed > 0 && sf == 0 && parsed_suites_passed < sum_suites {
				sf = sum_suites - parsed_suites_passed
			}
			res.suites_failed = sf
			res.suites_passed = max(0, sum_suites - sf)
		} else if parsed_suites_total > 0 {
			res.suites_total = parsed_suites_total
			res.suites_failed = parsed_suites_failed
			res.suites_passed = parsed_suites_passed
		}
	} else {
		res.passed = fb_passed
		res.failed = fb_failed
		res.skipped = fb_skipped
		res.todo = fb_todo
		res.total = fb_total
		res.suites_total = parsed_suites_total
		res.suites_passed = parsed_suites_passed
		res.suites_failed = parsed_suites_failed
	}

	if len(failures) > 0 {
		if cloned, cerr := arena.alloc_slice_clone(a, failures[:]); cerr == nil {
			res.failures = cloned
		}
	}
}

@(private = "file", require_results)
_tap_leading_spaces :: proc "contextless" (s: string) -> int {
	n := 0
	for n < len(s) && s[n] == ' ' {
		n += 1
	}
	return n
}

@(private = "file", require_results)
_tap_parse_summary_counter :: proc(line: string, prefix: string) -> (val: int, ok: bool) {
	if !strings.has_prefix(line, prefix) {
		return 0, false
	}
	num_s := strings.trim_space(line[len(prefix):])
	if len(num_s) == 0 {
		return 0, false
	}
	v, vok := strconv.parse_int(num_s, 10)
	if !vok || v < 0 {
		return 0, false
	}
	return v, true
}

@(private = "file", require_results)
_tap_parse_test_point :: proc(
	trimmed: string,
) -> (
	is_ok: bool,
	desc: string,
	is_skip: bool,
	is_todo: bool,
	matched: bool,
) {
	rest := ""
	if strings.has_prefix(trimmed, "ok ") {
		is_ok = true
		rest = trimmed[len("ok "):]
	} else if strings.has_prefix(trimmed, "not ok ") {
		is_ok = false
		rest = trimmed[len("not ok "):]
	} else {
		return false, "", false, false, false
	}

	// Optional numeric test ID right after `ok ` / `not ok `.
	p := 0
	for p < len(rest) && rest[p] == ' ' {
		p += 1
	}
	num_start := p
	for p < len(rest) && rest[p] >= '0' && rest[p] <= '9' {
		p += 1
	}
	if p == num_start {
		// Standard TAP test point may omit number (`ok - desc`), require delimiter.
		if p < len(rest) && rest[p] != '-' && rest[p] != '#' {
			return false, "", false, false, false
		}
	} else {
		if p < len(rest) && rest[p] != ' ' && rest[p] != '#' {
			return false, "", false, false, false
		}
	}

	body := strings.trim_space(rest[p:])
	if strings.has_prefix(body, "- ") {
		body = strings.trim_space(body[2:])
	} else if body == "-" {
		body = ""
	}

	// Scan for TAP directive (`# SKIP` / `# TODO`, case-insensitive).
	// Search from the right for `#` preceded by whitespace (or at index 0) whose token is SKIP/TODO.
	dir_idx := -1
	for j := len(body) - 1; j >= 0; j -= 1 {
		if body[j] != '#' {
			continue
		}
		if j > 0 && body[j - 1] != ' ' && body[j - 1] != '\t' {
			continue
		}
		after := strings.trim_space(body[j + 1:])
		if _tap_has_directive_word(after, "SKIP") {
			is_skip = true
			dir_idx = j
			break
		}
		if _tap_has_directive_word(after, "TODO") {
			is_todo = true
			dir_idx = j
			break
		}
	}
	if dir_idx >= 0 {
		body = strings.trim_space(body[:dir_idx])
	}
	return is_ok, body, is_skip, is_todo, true
}

@(private = "file", require_results)
_tap_has_directive_word :: proc "contextless" (s: string, word: string) -> bool {
	if len(s) < len(word) {
		return false
	}
	for k in 0 ..< len(word) {
		ch := s[k]
		if ch >= 'a' && ch <= 'z' {
			ch -= 32
		}
		if ch != word[k] {
			return false
		}
	}
	if len(s) == len(word) {
		return true
	}
	nxt := s[len(word)]
	return nxt == ' ' || nxt == '\t' || nxt == ':' || nxt == '-'
}

@(private = "file", require_results)
_tap_unquote_yaml :: proc(raw: string) -> string {
	s := strings.trim_space(raw)
	if len(s) >= 2 && ((s[0] == '\'' && s[len(s) - 1] == '\'') || (s[0] == '"' && s[len(s) - 1] == '"')) {
		return s[1 : len(s) - 1]
	}
	return s
}

@(private = "file", require_results)
_tap_parse_yaml_block :: proc(
	a: ^arena.Arena,
	lines: []string,
	start_idx: int,
	yaml_indent: int,
	project_root: string,
	alloc: mem.Allocator,
) -> (
	info: _Tap_Yaml_Info,
	next_idx: int,
) {
	i := start_idx + 1 // skip `---`
	frames_dyn, _ := make([dynamic]test_core.Stack_Frame, 0, test_core.MAX_STACK_FRAMES, alloc)
	defer delete(frames_dyn)

	for i < len(lines) {
		raw := lines[i]
		ind := _tap_leading_spaces(raw)
		trim := strings.trim_right_space(raw[ind:])
		if len(trim) == 0 {
			i += 1
			continue
		}
		if ind < yaml_indent {
			break
		}
		if ind == yaml_indent && trim == "..." {
			i += 1
			break
		}
		if ind > yaml_indent {
			i += 1
			continue
		}

		// Top-level YAML key inside this diagnostic block (`key: value`).
		colon := strings.index_byte(trim, ':')
		if colon <= 0 {
			i += 1
			continue
		}
		key := strings.trim_space(trim[:colon])
		val_raw := strings.trim_space(trim[colon + 1:])
		i += 1

		// Block scalar (`|-`, `|`, `>-`, `>`) or nested mapping/sequence (empty `val_raw`).
		is_block := val_raw == "|-" || val_raw == "|" || val_raw == ">-" || val_raw == ">"
		if is_block || len(val_raw) == 0 {
			blk_b, _ := strings.builder_make(0, 256, alloc)
			defer strings.builder_destroy(&blk_b)
			first_part := true
			for i < len(lines) {
				sub_raw := lines[i]
				sub_ind := _tap_leading_spaces(sub_raw)
				sub_trim := strings.trim_right_space(sub_raw[sub_ind:])
				if len(sub_trim) == 0 {
					i += 1
					continue
				}
				if sub_ind <= yaml_indent {
					break
				}
				i += 1
				if key == "stack" {
					if len(frames_dyn) < test_core.MAX_STACK_FRAMES {
						if fr, ok := _tap_parse_stack_frame(a, sub_trim, project_root); ok {
							_, _ = append(&frames_dyn, fr)
						}
					}
					continue
				}
				if !first_part {
					strings.write_byte(&blk_b, ' ')
				}
				strings.write_string(&blk_b, sub_trim)
				first_part = false
			}
			blk_str := strings.trim_space(strings.to_string(blk_b))
			switch key {
			case "error":
				info.error_msg = _tap_alloc_capped(a, blk_str, test_core.MAX_MESSAGE_BYTES)
			case "expected":
				info.expected = _tap_alloc_capped(a, blk_str, test_core.MAX_DIFF_VALUE_BYTES)
			case "actual":
				info.actual = _tap_alloc_capped(a, blk_str, test_core.MAX_DIFF_VALUE_BYTES)
			}
			continue
		}

		val := _tap_unquote_yaml(val_raw)
		switch key {
		case "type":
			info.type_str = val
		case "failureType":
			info.failure_type = val
		case "code":
			info.code = val
		case "name":
			info.err_name = val
		case "location":
			f, ln, col := _tap_parse_file_line_col(a, val, project_root)
			info.file = f
			info.line = ln
			info.col = col
		case "error":
			info.error_msg = _tap_alloc_capped(a, val, test_core.MAX_MESSAGE_BYTES)
		case "expected":
			info.expected = _tap_alloc_capped(a, val, test_core.MAX_DIFF_VALUE_BYTES)
		case "actual":
			info.actual = _tap_alloc_capped(a, val, test_core.MAX_DIFF_VALUE_BYTES)
		}
	}

	if len(frames_dyn) > 0 {
		if cloned, cerr := arena.alloc_slice_clone(a, frames_dyn[:]); cerr == nil {
			info.frames = cloned
		}
	}
	return info, i
}

@(private = "file", require_results)
_tap_build_test_failure :: proc(
	a: ^arena.Arena,
	suite_stack: []_Tap_Subtest_Frame,
	test_name: string,
	yaml: ^_Tap_Yaml_Info,
	is_suite: bool,
	alloc: mem.Allocator,
) -> test_core.Test_Failure {
	suite_s := ""
	if len(suite_stack) > 0 {
		sb, _ := strings.builder_make(0, 64, alloc)
		defer strings.builder_destroy(&sb)
		for fr, idx in suite_stack {
			if idx > 0 {
				strings.write_string(&sb, " > ")
			}
			strings.write_string(&sb, fr.name)
		}
		suite_s, _ = arena.alloc_string(a, strings.to_string(sb))
	}

	name_s, _ := arena.alloc_string(a, test_name if len(test_name) > 0 else "(anonymous)")

	file := yaml.file
	line := yaml.line
	col := yaml.col
	if len(file) == 0 && len(yaml.frames) > 0 {
		file = yaml.frames[0].file
		line = yaml.frames[0].line
		col = yaml.frames[0].col
	}

	kind := test_core.Failure_Kind.Assertion
	if yaml.code == "ERR_ASSERTION" || yaml.err_name == "AssertionError" ||
	   len(yaml.expected) > 0 || len(yaml.actual) > 0 {
		kind = .Assertion
	} else if strings.contains(yaml.failure_type, "timeout") {
		kind = .Timeout
	} else if is_suite || yaml.failure_type == "hookFailed" {
		kind = .Suite_Error
	} else {
		kind = .Unhandled_Error
	}

	msg := yaml.error_msg
	if len(msg) == 0 {
		fallback_msg := yaml.err_name if len(yaml.err_name) > 0 else (yaml.code if len(yaml.code) > 0 else "test failed")
		msg, _ = arena.alloc_string(a, fallback_msg)
	}

	return test_core.Test_Failure{
		file     = file,
		line     = line,
		col      = col,
		suite    = suite_s,
		name     = name_s,
		kind     = kind,
		message  = msg,
		expected = yaml.expected,
		got      = yaml.actual,
		frames   = yaml.frames,
	}
}

// When Node's TAP reporter emits an opaque `error: 'test failed'` with empty stack frames
// (e.g. child test file crashed at module load time), enrich `f` with the real error message,
// source location, and stack frames captured from TAP `# ` child stderr lines or `stderr_tail`.
@(private = "file")
_tap_enrich_opaque_failure :: proc(
	a: ^arena.Arena,
	f: ^test_core.Test_Failure,
	pending_diag: []string,
	stderr_tail: string,
	project_root: string,
	alloc: mem.Allocator,
) {
	if a == nil || f == nil {
		return
	}
	is_opaque := len(f.message) == 0 || f.message == "test failed" || f.message == "ERR_TEST_FAILURE"
	if !is_opaque && len(f.frames) > 0 {
		return
	}
	se := test_core.extract_node_stderr_error(a, pending_diag, project_root, alloc)
	if !se.found && len(stderr_tail) > 0 {
		se = test_core.extract_node_stderr_error_from_text(a, stderr_tail, project_root, alloc)
	}
	if !se.found {
		return
	}
	if is_opaque && len(se.message) > 0 {
		f.message = se.message
		if se.kind == .Transform_Error || se.kind == .Suite_Error {
			f.kind = se.kind
		}
	}
	if len(f.frames) == 0 && len(se.frames) > 0 {
		f.frames = se.frames
	}
	if (len(f.file) == 0 || (f.line <= 1 && f.col <= 1)) && len(se.file) > 0 && se.line > 0 {
		f.file = se.file
		f.line = se.line
		f.col = se.col
	}
}

@(private = "file", require_results)
_tap_alloc_capped :: proc(a: ^arena.Arena, s: string, max_bytes: int) -> string {
	if len(s) == 0 {
		return ""
	}
	trimmed := s
	if len(trimmed) > max_bytes {
		cut := max_bytes
		for cut > 0 && (trimmed[cut] & 0xc0) == 0x80 {
			cut -= 1
		}
		trimmed = trimmed[:cut]
	}
	out, _ := arena.alloc_string(a, trimmed)
	return out
}

@(private = "file", require_results)
_tap_parse_stack_frame :: proc(
	a: ^arena.Arena,
	line: string,
	project_root: string,
) -> (
	frame: test_core.Stack_Frame,
	ok: bool,
) {
	s := strings.trim_space(line)
	if strings.has_prefix(s, "at ") {
		s = strings.trim_space(s[3:])
	}
	if len(s) == 0 {
		return {}, false
	}

	func_name := ""
	loc_part := s
	if open := strings.last_index_byte(s, '('); open >= 0 && strings.has_suffix(s, ")") {
		func_name = strings.trim_space(s[:open])
		loc_part = strings.trim_space(s[open + 1 : len(s) - 1])
	}

	if strings.has_prefix(loc_part, "node:") || strings.has_prefix(loc_part, "internal/") ||
	   strings.contains(loc_part, "/node_modules/") || strings.contains(loc_part, "\\node_modules\\") ||
	   loc_part == "<anonymous>" {
		return {}, false
	}

	file, ln, col := _tap_parse_file_line_col(a, loc_part, project_root)
	if len(file) == 0 || ln == 0 {
		return {}, false
	}
	fn_a := ""
	if len(func_name) > 0 {
		fn_a, _ = arena.alloc_string(a, func_name)
	}
	return test_core.Stack_Frame{
		file = file,
		line = ln,
		col  = col,
		func = fn_a,
	}, true
}

@(private = "file", require_results)
_tap_parse_file_line_col :: proc(
	a: ^arena.Arena,
	raw_loc: string,
	project_root: string,
) -> (
	file: string,
	line: u32,
	col: u32,
) {
	s := strings.trim_space(raw_loc)
	if len(s) == 0 {
		return "", 0, 0
	}

	// Parse trailing `:line:col` (or `:line`) safely from the right (Windows-drive safe).
	c2 := strings.last_index_byte(s, ':')
	if c2 > 1 {
		if v2, ok2 := strconv.parse_int(s[c2 + 1:], 10); ok2 && v2 > 0 {
			prefix := s[:c2]
			c1 := strings.last_index_byte(prefix, ':')
			if c1 > 1 {
				if v1, ok1 := strconv.parse_int(prefix[c1 + 1:], 10); ok1 && v1 > 0 {
					line = u32(v1)
					col = u32(v2)
					s = prefix[:c1]
				} else {
					line = u32(v2)
					s = prefix
				}
			} else {
				line = u32(v2)
				s = prefix
			}
		}
	}

	if strings.has_prefix(s, "file://localhost/") {
		s = s[len("file://localhost"):]
	} else if strings.has_prefix(s, "file://") {
		s = s[len("file://"):]
	}
	if len(s) >= 3 && s[0] == '/' && s[2] == ':' {
		s = s[1:]
	}

	// Relativize against `project_root` when inside the workspace.
	if len(project_root) > 0 {
		root := project_root
		for len(root) > 1 && (root[len(root) - 1] == '/' || root[len(root) - 1] == '\\') {
			root = root[:len(root) - 1]
		}
		if len(s) > len(root) && strings.has_prefix(s, root) && (s[len(root)] == '/' || s[len(root)] == '\\') {
			s = s[len(root) + 1:]
		}
	}
	file, _ = arena.alloc_string(a, s)
	return file, line, col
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
