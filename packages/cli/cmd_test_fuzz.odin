#+vet explicit-allocators
package mimir_cli

import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:slice"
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

	// Resolve fuzz cache directory (`<project_root>/<cfg.map_cfg.cache_dir>/fuzz`).
	cache_rel := cfg.map_cfg.cache_dir if len(cfg.map_cfg.cache_dir) > 0 else config.DEFAULT_MAP_CACHE_DIR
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

	// In `--regression` mode with no explicit targets, also discover targets from all saved crash
	// files under `<fuzz_cache_dir>/crashes/` so both Mode A (`file#export`) and Mode B crashes replay!
	if flag_regression && len(resolved_targets) == 0 {
		has_corrupt_crash := _collect_regression_crash_targets(
			fuzz_cache_dir,
			cfg.project_root,
			&resolved_targets,
			io_ctx,
			allocator,
		)
		if has_corrupt_crash {
			return .Diag_Error
		}
		if len(resolved_targets) == 0 {
			// Also check whether Mode B fuzz files exist; if neither saved crashes nor Mode B files exist,
			// regression succeeds cleanly with 0 crashes!
			patterns := cfg.test.fuzz.patterns if len(cfg.test.fuzz.patterns) > 0 else config.DEFAULT_TEST_FUZZ_PATTERNS[:]
			mode_b, _ := test_fuzz.discover_fuzz_files(cfg.project_root, patterns, allocator)
			if len(mode_b) == 0 {
				delete(mode_b)
				empty_report := test_fuzz.Fuzz_Report{passed = true}
				fmt_err := test_fuzz.format_fuzz_report_jsonl(io_ctx.stdout, &empty_report) if json_mode else test_fuzz.format_fuzz_report(io_ctx.stdout, &empty_report)
				return .IO_Error if fmt_err != .None else .Ok
			}
			for f in mode_b {
				_, _ = append(&resolved_targets, f)
			}
			delete(mode_b)
		}
	}

	opts := test_fuzz.Fuzz_Options{
		cfg              = cfg.test.fuzz,
		has_cfg          = true,
		targets          = resolved_targets[:],
		project_root     = cfg.project_root,
		cache_dir        = fuzz_cache_dir,
		tsconfig_path    = tsconfig_path,
		lib_dir          = lib_dir,
		time_ms          = cli_time_ms,
		has_time_ms      = has_time_ms,
		runs             = cli_runs,
		has_runs         = has_runs,
		seed             = cli_seed,
		has_seed         = has_seed,
		timeout_ms       = cli_timeout_ms,
		has_timeout_ms   = has_timeout_ms,
		allow_throws     = cli_allow_throws,
		has_allow_throws = has_allow_throws,
		loader           = cli_loader,
		has_loader       = has_loader,
		stub_assets      = flag_stub_assets,
		has_stub_assets  = flag_stub_assets || flag_no_stub_assets,
		repro_path       = repro_path,
		regression       = flag_regression,
		no_shrink        = flag_no_shrink,
		workers          = cli_workers,
		json             = json_mode,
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

// Resolve a CLI fuzz target (`file#exportName`, file path, or directory) relative to `start_dir`.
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

	resolved, owned, ok := _resolve_path_from_dir(start_dir, raw_path, allocator)
	if !ok {
		return "", false
	}
	defer if owned {
		delete(resolved, allocator)
	}

	abs_p, aerr := os.get_absolute_path(resolved, allocator)
	if aerr != nil {
		return "", false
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

// Scan `<fuzz_cache_dir>/crashes/<target-key>/*.json` and collect deduplicated `file#export` targets.
// Returns `true` if any corrupt crash file was encountered (fails closed!).
@(private = "file", require_results)
_collect_regression_crash_targets :: proc(
	fuzz_cache_dir: string,
	project_root: string,
	out_targets: ^[dynamic]string,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> bool {
	crashes_root, jerr := os.join_path({fuzz_cache_dir, "crashes"}, allocator)
	if jerr != .None {
		return false
	}
	defer delete(crashes_root, allocator)

	if !os.is_directory(crashes_root) {
		return false
	}

	subdirs, derr := os.read_all_directory_by_path(crashes_root, allocator)
	if derr != nil {
		return false
	}
	defer os.file_info_slice_delete(subdirs, allocator)

	seen, serr := make(map[string]struct{}, 16, allocator)
	if serr != .None {
		return false
	}
	defer delete(seen)

	had_corrupt := false
	for sd in subdirs {
		if sd.type != .Directory {
			continue
		}
		files, ferr := os.read_all_directory_by_path(sd.fullpath, allocator)
		if ferr != nil {
			continue
		}
		for fi in files {
			if fi.type != .Regular || !strings.has_suffix(fi.name, ".json") {
				continue
			}
			rec, wire, lok := test_fuzz.load_crash_file(fi.fullpath, allocator)
			if !lok {
				_write_err_line(io_ctx.stderr, "E[X19107]: corrupt or invalid regression crash file: '", fi.fullpath, "'")
				had_corrupt = true
				continue
			}
			delete(wire, allocator)

			file_abs := ""
			if filepath.is_abs(rec.file) {
				file_abs, _ = strings.clone(rec.file, allocator)
			} else if joined, jjerr := os.join_path({project_root, rec.file}, allocator); jjerr == .None {
				file_abs = joined
			}
			target_spec := fmt.aprintf("%s#%s", file_abs, rec.export_name, allocator = allocator)
			delete(file_abs, allocator)
			test_fuzz.crash_record_destroy(&rec, allocator)

			if _, dup := seen[target_spec]; dup {
				delete(target_spec, allocator)
				continue
			}
			seen[target_spec] = {}
			if _, aerr := append(out_targets, target_spec); aerr != .None {
				delete(target_spec, allocator)
			}
		}
		os.file_info_slice_delete(files, allocator)
	}

	if len(out_targets^) > 1 {
		slice.sort(out_targets^[:])
	}
	return had_corrupt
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
		"  --time, --time-ms <d>  Time budget per target (e.g. 5000, 500ms, 5s, 2m; def 5000ms)\n" +
		"  --runs <N>             Max executions per target (0 = time-boxed unlimited; def 5000)\n" +
		"  --seed <u64>           Deterministic PRNG seed (decimal or 0x hex)\n" +
		"  --timeout-ms <N>       Per-execution hang/ReDoS watchdog timeout in ms (50..60000; def 250)\n" +
		"  --allow-throws <csv>   Expected exception policy: none|custom|error|all or CSV error names\n" +
		"  --loader <mode>        Module loader policy: auto|native|tsx|esbuild (def auto)\n" +
		"  --stub-assets          Stub static asset imports (.css/.svg/.png) in worker\n" +
		"  --no-stub-assets       Disable static asset stubbing\n" +
		"  --repro <crash-file>   Deterministically replay a single persisted crash JSON artifact\n" +
		"  --regression           Replay all saved crash files under .mimir/cache/fuzz/crashes/\n" +
		"  --no-shrink            Report raw counterexample without delta shrinking\n" +
		"  --workers <N>          Worker concurrency hint (0..64)\n" +
		"  --tsconfig <path>      Explicit tsconfig.json path for TS schema lowering\n" +
		"  --config <path>        Explicit path to mimir.toml\n" +
		"  --json                 Output strict RFC 8259 JSONL\n" +
		"  -h, --help             Show help\n",
	)
	return .IO_Error if err != .None else .Ok
}
