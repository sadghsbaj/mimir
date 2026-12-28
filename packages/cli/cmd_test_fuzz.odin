#+vet explicit-allocators
package mimir_cli

import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import test_fuzz "mimir_test:fuzz"
import config "../config"

// =============================================================================
// Command Entry: `mimir test fuzz [targets...] [flags]`
// =============================================================================

@(private = "package", require_results)
_cmd_test_fuzz :: proc(
	args: []string,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	explicit_cfg := ""
	cli_tsconfig := ""
	has_time_ms := false
	cli_time_ms := 0
	has_runs := false
	cli_runs := 0
	has_seed := false
	cli_seed: u64 = 0
	has_timeout_ms := false
	cli_timeout_ms := 0
	has_allow_throws := false
	cli_allow_throws := ""
	has_loader := false
	cli_loader := config.Test_Fuzz_Loader.Auto
	flag_stub_assets := false
	flag_no_stub_assets := false
	cli_repro := ""
	flag_regression := false
	flag_no_shrink := false
	cli_workers := 0
	json_mode := false
	end_of_flags := false

	pos_targets, pt_err := make([dynamic]string, 0, 8, allocator)
	if pt_err != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	defer delete(pos_targets)

	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if !end_of_flags {
			if arg == "--" {
				end_of_flags = true
				continue
			}
			if arg == "-h" || arg == "--help" {
				return _write_test_fuzz_help(io_ctx)
			}
			if arg == "--stub-assets" {
				flag_stub_assets = true
				continue
			}
			if arg == "--no-stub-assets" {
				flag_no_stub_assets = true
				continue
			}
			if arg == "--regression" {
				flag_regression = true
				continue
			}
			if arg == "--no-shrink" {
				flag_no_shrink = true
				continue
			}
			if arg == "--json" {
				json_mode = true
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--time"); matched {
				if !ok {
					_write_err_line(io_ctx.stderr, "error: '--time' requires a duration (e.g. 5000, 500ms, 5s, 2m)")
					return .Usage_Or_Config
				}
				ms, pok := _parse_fuzz_duration_ms(val)
				if !pok || ms < config.MIN_TEST_FUZZ_TIME_MS || ms > config.MAX_TEST_FUZZ_TIME_MS {
					_write_err_line(io_ctx.stderr, "error: invalid '--time' value '", val, "' (expected 100ms..3600000ms)")
					return .Usage_Or_Config
				}
				has_time_ms = true
				cli_time_ms = ms
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--time-ms"); matched {
				if !ok {
					_write_err_line(io_ctx.stderr, "error: '--time-ms' requires a duration (e.g. 5000, 5s)")
					return .Usage_Or_Config
				}
				ms, pok := _parse_fuzz_duration_ms(val)
				if !pok || ms < config.MIN_TEST_FUZZ_TIME_MS || ms > config.MAX_TEST_FUZZ_TIME_MS {
					_write_err_line(io_ctx.stderr, "error: invalid '--time-ms' value '", val, "' (expected 100..3600000)")
					return .Usage_Or_Config
				}
				has_time_ms = true
				cli_time_ms = ms
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--runs"); matched {
				if !ok {
					_write_err_line(io_ctx.stderr, "error: '--runs' requires an integer in 0..10000000")
					return .Usage_Or_Config
				}
				v, pok := strconv.parse_int(val, 10)
				if !pok || v < config.MIN_TEST_FUZZ_RUNS || v > config.MAX_TEST_FUZZ_RUNS {
					_write_err_line(io_ctx.stderr, "error: invalid '--runs' value '", val, "' (expected 0..10000000)")
					return .Usage_Or_Config
				}
				has_runs = true
				cli_runs = v
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--seed"); matched {
				if !ok {
					_write_err_line(io_ctx.stderr, "error: '--seed' requires an unsigned 64-bit integer")
					return .Usage_Or_Config
				}
				v, pok := strconv.parse_u64(val)
				if !pok {
					_write_err_line(io_ctx.stderr, "error: invalid '--seed' value '", val, "' (expected u64 decimal or 0x hex)")
					return .Usage_Or_Config
				}
				has_seed = true
				cli_seed = v
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--timeout-ms"); matched {
				if !ok {
					_write_err_line(io_ctx.stderr, "error: '--timeout-ms' requires an integer in 50..60000")
					return .Usage_Or_Config
				}
				v, pok := strconv.parse_int(val, 10)
				if !pok || v < config.MIN_TEST_FUZZ_TIMEOUT_MS || v > config.MAX_TEST_FUZZ_TIMEOUT_MS {
					_write_err_line(io_ctx.stderr, "error: invalid '--timeout-ms' value '", val, "' (expected 50..60000)")
					return .Usage_Or_Config
				}
				has_timeout_ms = true
				cli_timeout_ms = v
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--allow-throws"); matched {
				if !ok {
					_write_err_line(io_ctx.stderr, "error: '--allow-throws' requires a policy (none|custom|error|all or CSV error names)")
					return .Usage_Or_Config
				}
				if !_validate_cli_fuzz_allow_throws(val) {
					_write_err_line(io_ctx.stderr, "error: invalid '--allow-throws' value '", val, "' (expected: none|custom|error|all or CSV error class identifiers)")
					return .Usage_Or_Config
				}
				has_allow_throws = true
				cli_allow_throws = val
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--loader"); matched {
				if !ok {
					_write_err_line(io_ctx.stderr, "error: '--loader' requires one of: auto, native, tsx, esbuild")
					return .Usage_Or_Config
				}
				ld, lok := _parse_fuzz_loader_flag(val)
				if !lok {
					_write_err_line(io_ctx.stderr, "error: invalid '--loader' value '", val, "' (expected: auto, native, tsx, esbuild)")
					return .Usage_Or_Config
				}
				has_loader = true
				cli_loader = ld
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--repro"); matched {
				if !ok {
					_write_err_line(io_ctx.stderr, "error: '--repro' requires a non-empty crash file path")
					return .Usage_Or_Config
				}
				cli_repro = val
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--workers"); matched {
				if !ok {
					_write_err_line(io_ctx.stderr, "error: '--workers' requires an integer in 0..64")
					return .Usage_Or_Config
				}
				v, pok := strconv.parse_int(val, 10)
				if !pok || v < 0 || v > 64 {
					_write_err_line(io_ctx.stderr, "error: invalid '--workers' value '", val, "' (expected 0..64)")
					return .Usage_Or_Config
				}
				cli_workers = v
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--tsconfig"); matched {
				if !ok {
					_write_err_line(io_ctx.stderr, "error: '--tsconfig' requires a non-empty path")
					return .Usage_Or_Config
				}
				cli_tsconfig = val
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
				_write_err_line(io_ctx.stderr, "error: unknown flag '", arg, "' for 'test fuzz'; run 'mimir test fuzz --help'")
				return .Usage_Or_Config
			}
		}

		if _, a_err := append(&pos_targets, arg); a_err != .None {
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return .IO_Error
		}
	}

	if flag_stub_assets && flag_no_stub_assets {
		_write_err_line(io_ctx.stderr, "error: '--stub-assets' and '--no-stub-assets' cannot be combined")
		return .Usage_Or_Config
	}
	if len(cli_repro) > 0 && flag_regression {
		_write_err_line(io_ctx.stderr, "error: '--repro' and '--regression' cannot be combined")
		return .Usage_Or_Config
	}
	if len(cli_repro) > 0 && len(pos_targets) > 0 {
		_write_err_line(io_ctx.stderr, "error: '--repro' cannot be combined with positional targets")
		return .Usage_Or_Config
	}

	start_dir := io_ctx.cwd if len(io_ctx.cwd) > 0 else "."
	cfg, _, cfg_code := _load_test_cli_config(explicit_cfg, start_dir, json_mode, io_ctx, allocator)
	if cfg_code != .Ok {
		return cfg_code
	}
	defer config.config_destroy(&cfg)

	// Resolve optional tsconfig path (explicit CLI --tsconfig > mimir.toml [check].tsconfig > auto-probe).
	tsconfig_path := ""
	owns_tsconfig := false
	defer if owns_tsconfig {
		delete(tsconfig_path, allocator)
	}
	if len(cli_tsconfig) > 0 {
		resolved, owned, ok := _resolve_path_from_dir(start_dir, cli_tsconfig, allocator)
		if !ok {
			_write_err_line(io_ctx.stderr, "error: failed to resolve '--tsconfig' path")
			return .IO_Error
		}
		if !os.is_file(resolved) {
			if owned {
				delete(resolved, allocator)
			}
			_write_err_line(io_ctx.stderr, "error: tsconfig not found: '", cli_tsconfig, "'")
			return .Usage_Or_Config
		}
		tsconfig_path = resolved
		owns_tsconfig = owned
	} else if cfg.has_check && len(cfg.check.tsconfig) > 0 {
		resolved, owned, ok := _resolve_path_from_dir(cfg.project_root, cfg.check.tsconfig, allocator)
		if ok {
			if os.is_file(resolved) {
				tsconfig_path = resolved
				owns_tsconfig = owned
			} else if owned {
				delete(resolved, allocator)
			}
		}
	}

	// Resolve optional TypeScript lib_dir from [check].lib_dir (falls back cleanly to auto-probe when omitted).
	lib_dir := ""
	owns_lib_dir := false
	defer if owns_lib_dir {
		delete(lib_dir, allocator)
	}
	if cfg.has_check && len(cfg.check.lib_dir) > 0 {
		resolved, owned, ok := _resolve_path_from_dir(cfg.project_root, cfg.check.lib_dir, allocator)
		if ok {
			if os.is_directory(resolved) {
				lib_dir = resolved
				owns_lib_dir = owned
			} else if owned {
				delete(resolved, allocator)
			}
		}
	}

	// Resolve fuzz cache directory (`<project_root>/<cfg.workspace.cache_dir>/fuzz`).
	cache_rel := cfg.workspace.cache_dir if len(cfg.workspace.cache_dir) > 0 else config.DEFAULT_WORKSPACE_CACHE_DIR
	base_cache, bc_owned, bc_ok := _resolve_path_from_dir(cfg.project_root, cache_rel, allocator)
	if !bc_ok {
		_write_err_line(io_ctx.stderr, "error: failed to resolve cache directory")
		return .IO_Error
	}
	defer if bc_owned {
		delete(base_cache, allocator)
	}

	fuzz_cache_dir, fc_err := os.join_path({base_cache, "fuzz"}, allocator)
	if fc_err != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	defer delete(fuzz_cache_dir, allocator)

	// Resolve `--repro` relative to start_dir when provided.
	repro_path := ""
	owns_repro := false
	defer if owns_repro {
		delete(repro_path, allocator)
	}
	if len(cli_repro) > 0 {
		resolved, owned, ok := _resolve_path_from_dir(start_dir, cli_repro, allocator)
		if !ok {
			_write_err_line(io_ctx.stderr, "error: failed to resolve '--repro' path")
			return .IO_Error
		}
		repro_path = resolved
		owns_repro = owned
	}

	// Resolve positional targets relative to client cwd (preserving `#exportName` suffix).
	resolved_targets, rt_err := make([dynamic]string, 0, len(pos_targets), allocator)
	if rt_err != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	defer {
		for s in resolved_targets {
			delete(s, allocator)
		}
		delete(resolved_targets)
	}

	for raw_t in pos_targets {
		norm_t, nok := _resolve_fuzz_target_arg(raw_t, start_dir, allocator)
		if !nok {
			_write_err_line(io_ctx.stderr, "error: invalid fuzz target specifier: '", raw_t, "'")
			return .Usage_Or_Config
		}
		if _, a_err := append(&resolved_targets, norm_t); a_err != .None {
			delete(norm_t, allocator)
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return .IO_Error
		}
	}

	// Note: when `--time` / `--time-ms` is passed without `--runs`, `engine.odin` defaults
	// `eff_runs = 0` (time-boxed unlimited) unless JSDoc `@mimir-fuzz runs=...` specifies a cap,
	// while explicit CLI `--runs` always takes precedence over both config and JSDoc.
	opts := test_fuzz.Fuzz_Options{
		cfg                         = cfg.test.fuzz,
		has_cfg                     = true,
		workspace_include           = cfg.workspace.include,
		workspace_ignore            = cfg.workspace.ignore,
		workspace_respect_gitignore = cfg.workspace.respect_gitignore,
		has_workspace_gitignore     = true,
		targets                     = resolved_targets[:],
		project_root                = cfg.project_root,
		cache_dir                   = fuzz_cache_dir,
		tsconfig_path               = tsconfig_path,
		lib_dir                     = lib_dir,
		time_ms                     = cli_time_ms,
		has_time_ms                 = has_time_ms,
		runs                        = cli_runs,
		has_runs                    = has_runs,
		seed                        = cli_seed,
		has_seed                    = has_seed,
		timeout_ms                  = cli_timeout_ms,
		has_timeout_ms              = has_timeout_ms,
		allow_throws                = cli_allow_throws,
		has_allow_throws            = has_allow_throws,
		loader                      = cli_loader,
		has_loader                  = has_loader,
		stub_assets                 = flag_stub_assets,
		has_stub_assets             = flag_stub_assets || flag_no_stub_assets,
		repro_path                  = repro_path,
		regression                  = flag_regression,
		no_shrink                   = flag_no_shrink,
		workers                     = cli_workers,
		json                        = json_mode,
	}

	report, ok := test_fuzz.run_fuzz(opts, allocator)
	defer test_fuzz.fuzz_report_destroy(&report)

	fmt_err := test_fuzz.format_fuzz_report_jsonl(io_ctx.stdout, &report) if json_mode else test_fuzz.format_fuzz_report(io_ctx.stdout, &report)
	if fmt_err != .None {
		return .IO_Error
	}

	return _exit_code_for_fuzz_report(&report, ok)
}

// =============================================================================
// Helpers
// =============================================================================

// Parse a duration string into milliseconds: supports raw ms (`5000`), `500ms`, `5s`, `2m`.
@(private = "package", require_results)
_parse_fuzz_duration_ms :: proc(raw: string) -> (ms: int, ok: bool) {
	if len(raw) == 0 {
		return 0, false
	}
	num_str := raw
	mult := 1
	if len(raw) > 2 && raw[len(raw) - 2:] == "ms" {
		num_str = raw[:len(raw) - 2]
		mult = 1
	} else if len(raw) > 1 && raw[len(raw) - 1] == 's' {
		num_str = raw[:len(raw) - 1]
		mult = 1000
	} else if len(raw) > 1 && raw[len(raw) - 1] == 'm' {
		num_str = raw[:len(raw) - 1]
		mult = 60_000
	}
	if len(num_str) == 0 {
		return 0, false
	}
	v, pok := strconv.parse_int(num_str, 10)
	if !pok || v <= 0 {
		return 0, false
	}
	if v > config.MAX_TEST_FUZZ_TIME_MS / mult {
		return 0, false
	}
	return v * mult, true
}

@(private = "file", require_results)
_parse_fuzz_loader_flag :: proc "contextless" (val: string) -> (config.Test_Fuzz_Loader, bool) {
	switch val {
	case "auto":
		return .Auto, true
	case "native":
		return .Native, true
	case "tsx":
		return .Tsx, true
	case "esbuild":
		return .Esbuild, true
	}
	return .Auto, false
}

@(private = "file", require_results)
_is_fuzz_js_ident_start :: #force_inline proc "contextless" (c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_' || c == '$'
}

@(private = "file", require_results)
_is_fuzz_js_ident_cont :: #force_inline proc "contextless" (c: u8) -> bool {
	return _is_fuzz_js_ident_start(c) || (c >= '0' && c <= '9')
}

// Validate `--allow-throws` fail-fast matching `packages/config/validate.odin:_validate_fuzz_allow_throws`.
@(private = "file", require_results)
_validate_cli_fuzz_allow_throws :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 {
		return false
	}
	for i in 0 ..< len(s) {
		if s[i] == 0 {
			return false
		}
	}
	if s == "custom" || s == "none" || s == "error" || s == "all" {
		return true
	}

	n := len(s)
	seg_start := 0
	seg_count := 0
	for i := 0; i <= n; i += 1 {
		if i == n || s[i] == ',' {
			a := seg_start
			b := i
			for a < b && (s[a] == ' ' || s[a] == '\t') {
				a += 1
			}
			for b > a && (s[b - 1] == ' ' || s[b - 1] == '\t') {
				b -= 1
			}
			if a >= b {
				return false
			}
			if !_is_fuzz_js_ident_start(s[a]) {
				return false
			}
			for k := a + 1; k < b; k += 1 {
				if !_is_fuzz_js_ident_cont(s[k]) {
					return false
				}
			}
			seg_count += 1
			seg_start = i + 1
		}
	}
	return seg_count > 0
}

// Resolve a CLI fuzz target (`file#exportName`, file path, or directory) relative to `start_dir`.
// Falls back to lexical `filepath.clean` when the file does not exist so missing files reach
// `load_target_specs` and emit crisp `DIAG_X_FUZZ_TARGET_NOT_FOUND` (X19100) JSONL (T7 P1-8).
@(private = "file", require_results)
_resolve_fuzz_target_arg :: proc(
	raw: string,
	start_dir: string,
	allocator: mem.Allocator,
) -> (string, bool) {
	if len(raw) == 0 {
		return "", false
	}
	hash_idx := strings.last_index_byte(raw, '#')
	last_slash := max(strings.last_index_byte(raw, '/'), strings.last_index_byte(raw, '\\'))
	raw_path := raw
	export_suffix := ""
	if hash_idx >= 0 && hash_idx > last_slash {
		raw_path = raw[:hash_idx]
		export_name := strings.trim_space(raw[hash_idx + 1:])
		if len(raw_path) == 0 || len(export_name) == 0 {
			return "", false
		}
		export_suffix = raw[hash_idx:]
	}

	eff_start := start_dir if len(start_dir) > 0 else "."
	abs_start := eff_start
	owns_abs_start := false
	defer if owns_abs_start {
		delete(abs_start, allocator)
	}
	if !filepath.is_abs(eff_start) {
		if ab, err := os.get_absolute_path(eff_start, allocator); err == nil {
			abs_start = ab
			owns_abs_start = true
		} else if cwd, cerr := os.get_working_directory(allocator); cerr == nil {
			defer delete(cwd, allocator)
			if j, jerr := os.join_path({cwd, eff_start}, allocator); jerr == .None {
				defer delete(j, allocator)
				if cl, cl_err := filepath.clean(j, allocator); cl_err == .None {
					abs_start = cl
					owns_abs_start = true
				}
			}
		}
	}

	resolved, owned, ok := _resolve_path_from_dir(abs_start, raw_path, allocator)
	if !ok {
		return "", false
	}
	defer if owned {
		delete(resolved, allocator)
	}

	abs_p: string
	if p, aerr := os.get_absolute_path(resolved, allocator); aerr == nil {
		abs_p = p
	} else {
		cl, cl_err := filepath.clean(resolved, allocator)
		if cl_err != .None {
			return "", false
		}
		abs_p = cl
	}
	if len(export_suffix) == 0 {
		return abs_p, true
	}
	defer delete(abs_p, allocator)
	joined, jerr := strings.concatenate({abs_p, export_suffix}, allocator)
	if jerr != .None {
		return "", false
	}
	return joined, true
}

@(private = "file", require_results)
_exit_code_for_fuzz_report :: proc "contextless" (report: ^test_fuzz.Fuzz_Report, ok: bool) -> Exit_Code {
	if report == nil {
		return .IO_Error
	}
	if ok && report.passed && len(report.findings) == 0 && report.diags.error_count == 0 {
		return .Ok
	}
	if len(report.findings) > 0 {
		return .Diag_Error
	}
	has_usage := false
	has_io := false
	for d in report.diags.items {
		switch d.code {
		case test_fuzz.DIAG_X_FUZZ_IO_ERROR:
			has_io = true
		case test_fuzz.DIAG_X_FUZZ_CRASH_FOUND,
		     test_fuzz.DIAG_X_FUZZ_HANG_FOUND,
		     test_fuzz.DIAG_X_FUZZ_PROTO_POLLUTION,
		     test_fuzz.DIAG_X_FUZZ_REPRO_FAILED,
		     test_fuzz.DIAG_X_FUZZ_WORKER_ERROR:
			return .Diag_Error
		case test_fuzz.DIAG_X_FUZZ_TARGET_NOT_FOUND,
		     test_fuzz.DIAG_X_FUZZ_UNSUPPORTED_SIG,
		     test_fuzz.DIAG_X_FUZZ_NODE_UNSUPPORTED,
		     test_fuzz.DIAG_X_FUZZ_INVALID_TARGET:
			has_usage = true
		}
	}
	if has_io {
		return .IO_Error
	}
	if has_usage {
		return .Usage_Or_Config
	}
	return .Diag_Error
}

@(private = "file", require_results)
_write_test_fuzz_help :: proc(io_ctx: Run_IO) -> Exit_Code {
	err := _write_str(
		io_ctx.stdout,
		"usage: mimir test fuzz [targets...] [flags]\n" +
		"Run coverage-guided property & fuzz testing (V8 edge feedback + shrinking).\n" +
		"targets:\n" +
		"  file#exportName        Fuzz an exported JS/TS function (auto-derived input schema)\n" +
		"  file | dir             Run *.fuzz.* / *.prop.* property test files (omit for auto-discovery)\n" +
		"flags:\n" +
		"  --time, --time-ms <d>  Time budget per target (e.g. 5000, 500ms, 5s, 2m; def 5000ms; implies --runs 0 unless --runs is set)\n" +
		"  --runs <N>             Max executions per target (0 = time-boxed unlimited; def 5000)\n" +
		"  --seed <u64>           Deterministic PRNG seed (decimal or 0x hex)\n" +
		"  --timeout-ms <N>       Per-execution hang/ReDoS watchdog timeout in ms (50..60000; def 250)\n" +
		"  --allow-throws <csv>   Expected exception policy: none|custom|error|all or CSV error names\n" +
		"  --loader <mode>        Module loader policy: auto|native|tsx|esbuild (def auto)\n" +
		"  --stub-assets          Stub static asset imports (.css/.svg/.png) in worker\n" +
		"  --no-stub-assets       Disable static asset stubbing\n" +
		"  --repro <crash-file>   Deterministically replay a single persisted crash JSON artifact\n" +
		"  --regression           Replay all saved crash files under <cache_dir>/fuzz/crashes/ (default .mimir/cache/fuzz/crashes/)\n" +
		"  --no-shrink            Report raw counterexample without delta shrinking\n" +
		"  --workers <N>          Worker concurrency hint (0..64)\n" +
		"  --tsconfig <path>      Explicit tsconfig.json path for TS schema lowering\n" +
		"  --config <path>        Explicit path to mimir.toml\n" +
		"  --json                 Output strict RFC 8259 JSONL\n" +
		"  -h, --help             Show help\n",
	)
	return .IO_Error if err != .None else .Ok
}
