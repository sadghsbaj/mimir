#+vet explicit-allocators
package mimir_cli

import "core:fmt"
import "core:math"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import driver "mimir_browser:driver"
import bproc "mimir_browser:proc"
import config "../config"
import perf "../perf"

// =============================================================================
// Top-Level Command Entry: `mimir perf [run|e2e|list|delete] [args...] [flags]`
// =============================================================================

@(private = "package", require_results)
_cmd_perf :: proc(
	args: []string,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	sig_guard := bproc.install_pgid_cleanup_signal_handlers()
	defer bproc.restore_pgid_cleanup_signal_handlers(&sig_guard)

	if len(args) == 0 {
		return _cmd_perf_run(nil, io_ctx, allocator)
	}
	first := args[0]
	if first == "-h" || first == "--help" {
		if len(args) > 1 {
			_write_err_line(io_ctx.stderr, "error: unexpected argument '", args[1], "' after '", first, "'")
			return .Usage_Or_Config
		}
		return _write_perf_help(io_ctx)
	}
	switch first {
	case "run":
		return _cmd_perf_run(args[1:], io_ctx, allocator)
	case "e2e":
		return _cmd_perf_e2e(args[1:], io_ctx, allocator)
	case "list":
		return _cmd_perf_list(args[1:], io_ctx, allocator)
	case "delete":
		return _cmd_perf_delete(args[1:], io_ctx, allocator)
	}
	// Default subcommand is `run` (e.g. `mimir perf src/foo.ts#fn` or `mimir perf --json`).
	return _cmd_perf_run(args, io_ctx, allocator)
}

@(private = "file")
_emit_perf_error :: proc(io_ctx: Run_IO, json_mode: bool, code: string, msg: string) {
	if json_mode {
		_ = _write_str(io_ctx.stdout, `{"type":"perf_error","ok":false,"code":`)
		_ = _write_json_string(io_ctx.stdout, code)
		_ = _write_str(io_ctx.stdout, `,"error":`)
		_ = _write_json_string(io_ctx.stdout, msg)
		_ = _write_str(io_ctx.stdout, "}\n")
		return
	}
	_write_err_line(io_ctx.stderr, msg)
}

@(private = "file", require_results)
_best_effort_git_sha :: proc(cwd: string, allocator: mem.Allocator) -> string {
	desc := os.Process_Desc{
		working_dir = cwd,
		command     = {"git", "rev-parse", "--short", "HEAD"},
	}
	state, stdout, stderr, err := os.process_exec(desc, allocator)
	defer delete(stderr, allocator)
	if err != nil || !state.exited || state.exit_code != 0 {
		delete(stdout, allocator)
		return ""
	}
	trimmed := strings.trim_space(string(stdout))
	out, _ := strings.clone(trimmed, allocator)
	delete(stdout, allocator)
	return out
}

@(private = "file", require_results)
_store_err_code :: proc "contextless" (err: perf.Store_Error) -> string {
	if err == .Not_Found {
		return "X19207"
	}
	return "X19208"
}

@(private = "file", require_results)
_store_err_message :: proc(err: perf.Store_Error, name: string, allocator: mem.Allocator) -> string {
	switch err {
	case .None:
		return ""
	case .Invalid_Name:
		return fmt.aprintf("E[X19208] invalid baseline name '%s' (expected [A-Za-z0-9._-]{{1,64}})", name, allocator = allocator)
	case .Path_Escape:
		return strings.clone("E[X19208] cache_dir escapes project root or traverses symlink", allocator)
	case .Not_Found:
		return fmt.aprintf("E[X19207] baseline '%s' not found", name, allocator = allocator)
	case .Schema_Mismatch:
		return strings.clone("E[X19208] perf baseline database schema version mismatch", allocator)
	case .SQLite_Error:
		return strings.clone("E[X19208] SQLite baseline store error", allocator)
	case .IO_Error:
		return strings.clone("E[X19208] baseline store I/O error", allocator)
	case .Alloc_Failed:
		return strings.clone("E[X19208] out of memory", allocator)
	}
	return strings.clone("E[X19208] store error", allocator)
}

@(private = "file", require_results)
_has_json_flag :: proc "contextless" (args: []string) -> bool {
	for a in args {
		if a == "--" {
			break
		}
		if a == "--json" {
			return true
		}
	}
	return false
}

// =============================================================================
// Subcommand: `mimir perf [run] [targets...] [flags]` (Stufe 1: Node / Library)
// =============================================================================

@(private = "file", require_results)
_cmd_perf_run :: proc(
	args: []string,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	explicit_cfg := ""
	filter := ""
	args_json := ""
	clone_args := false
	iterations := 0
	warmup_ms := -1
	time_ms := 500
	cpu_ms := 500
	alloc_ms := 300
	top_n := 5
	no_profile := false
	no_leak := false
	leak_cycles := 8
	stub_assets := true
	timeout_ms := 60_000
	save_name := ""
	compare_name := ""
	threshold_pct := 5.0
	fail_on_regression := false
	fail_on_leak := false
	node_bin := ""
	json_mode := _has_json_flag(args)
	end_of_flags := false

	targets, terr := make([dynamic]string, 0, 8, allocator)
	if terr != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	defer delete(targets)

	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if !end_of_flags {
			if arg == "--" {
				end_of_flags = true
				continue
			}
			if arg == "-h" || arg == "--help" {
				return _write_perf_run_help(io_ctx)
			}
			if arg == "--json" { json_mode = true; continue }
			if arg == "--clone-args" { clone_args = true; continue }
			if arg == "--no-profile" { no_profile = true; continue }
			if arg == "--no-leak" { no_leak = true; continue }
			if arg == "--no-stub-assets" { stub_assets = false; continue }
			if arg == "--fail-on-regression" { fail_on_regression = true; continue }
			if arg == "--fail-on-leak" { fail_on_leak = true; continue }

			if val, matched, ok := _parse_flag_value(args, &i, "--filter"); matched {
				if !ok { _emit_perf_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--filter' requires a non-empty value"); return .Usage_Or_Config }
				filter = val; continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--args"); matched {
				if !ok { _emit_perf_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--args' requires a JSON string"); return .Usage_Or_Config }
				args_json = val; continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--iterations"); matched {
				v, pok := strconv.parse_int(val, 10)
				if !ok || !pok || v <= 0 || v > 100_000 { _emit_perf_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--iterations' must be 1..100000"); return .Usage_Or_Config }
				iterations = v; continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--warmup-ms"); matched {
				v, pok := strconv.parse_int(val, 10)
				if !ok || !pok || v < 0 || v > 60_000 { _emit_perf_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--warmup-ms' must be 0..60000"); return .Usage_Or_Config }
				warmup_ms = v; continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--time-ms"); matched {
				v, pok := strconv.parse_int(val, 10)
				if !ok || !pok || v <= 0 || v > 300_000 { _emit_perf_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--time-ms' must be 1..300000"); return .Usage_Or_Config }
				time_ms = v; continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--cpu-ms"); matched {
				v, pok := strconv.parse_int(val, 10)
				if !ok || !pok || v <= 0 || v > 300_000 { _emit_perf_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--cpu-ms' must be 1..300000"); return .Usage_Or_Config }
				cpu_ms = v; continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--alloc-ms"); matched {
				v, pok := strconv.parse_int(val, 10)
				if !ok || !pok || v <= 0 || v > 300_000 { _emit_perf_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--alloc-ms' must be 1..300000"); return .Usage_Or_Config }
				alloc_ms = v; continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--top"); matched {
				v, pok := strconv.parse_int(val, 10)
				if !ok || !pok || v <= 0 || v > 50 { _emit_perf_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--top' must be 1..50"); return .Usage_Or_Config }
				top_n = v; continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--leak-cycles"); matched {
				v, pok := strconv.parse_int(val, 10)
				if !ok || !pok || v < 3 || v > 100 { _emit_perf_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--leak-cycles' must be 3..100"); return .Usage_Or_Config }
				leak_cycles = v; continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--timeout-ms"); matched {
				v, pok := strconv.parse_int(val, 10)
				if !ok || !pok || v < 500 || v > 600_000 { _emit_perf_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--timeout-ms' must be 500..600000"); return .Usage_Or_Config }
				timeout_ms = v; continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--save"); matched {
				if !ok || !perf.is_valid_baseline_name(val) {
					_emit_perf_error(io_ctx, json_mode, "X19208", "error: invalid '--save' baseline name (expected [A-Za-z0-9._-]{1,64})")
					return .Usage_Or_Config
				}
				save_name = val; continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--compare"); matched {
				if !ok || !perf.is_valid_baseline_name(val) {
					_emit_perf_error(io_ctx, json_mode, "X19208", "error: invalid '--compare' baseline name (expected [A-Za-z0-9._-]{1,64})")
					return .Usage_Or_Config
				}
				compare_name = val; continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--threshold"); matched {
				v, pok := strconv.parse_f64(val)
				if !ok || !pok || math.is_nan(v) || math.is_inf(v, 0) || v < 0.0 || v > 1000.0 {
					_emit_perf_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--threshold' must be 0..1000")
					return .Usage_Or_Config
				}
				threshold_pct = v; continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--node"); matched {
				if !ok { _emit_perf_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--node' requires a path"); return .Usage_Or_Config }
				node_bin = val; continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--config"); matched {
				if !ok { _emit_perf_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--config' requires a file path"); return .Usage_Or_Config }
				explicit_cfg = val; continue
			}
			if len(arg) > 0 && arg[0] == '-' {
				msg := fmt.aprintf("error: unknown flag '%s' for 'perf run'; run 'mimir perf run --help'", arg, allocator = allocator)
				_emit_perf_error(io_ctx, json_mode, "USAGE_ERROR", msg)
				delete(msg, allocator)
				return .Usage_Or_Config
			}
		}
		_, _ = append(&targets, arg)
	}

	start_dir := io_ctx.cwd if len(io_ctx.cwd) > 0 else "."
	cfg, _, cfg_code := _load_test_cli_config(explicit_cfg, start_dir, json_mode, io_ctx, allocator)
	if cfg_code != .Ok {
		return cfg_code
	}
	defer config.config_destroy(&cfg)

	cache_rel := cfg.workspace.cache_dir if len(cfg.workspace.cache_dir) > 0 else config.DEFAULT_WORKSPACE_CACHE_DIR

	// Fail fast if `--compare` baseline does not exist before running benchmarks.
	base_snap: perf.Baseline_Snapshot
	has_base := false
	defer if has_base {
		perf.baseline_snapshot_destroy(&base_snap)
	}
	if len(compare_name) > 0 {
		loaded, lerr := perf.store_load_baseline(cfg.project_root, cache_rel, compare_name, allocator)
		if lerr != .None {
			msg := _store_err_message(lerr, compare_name, allocator)
			_emit_perf_error(io_ctx, json_mode, _store_err_code(lerr), msg)
			delete(msg, allocator)
			return .Usage_Or_Config if (lerr == .Not_Found || lerr == .Invalid_Name) else .IO_Error
		}
		base_snap = loaded
		has_base = true
	}

	resolved_targets, rt_err := make([dynamic]string, 0, len(targets), allocator)
	if rt_err != .None {
		_emit_perf_error(io_ctx, json_mode, "X19208", "error: out of memory")
		return .IO_Error
	}
	defer {
		for rt in resolved_targets {
			delete(rt, allocator)
		}
		delete(resolved_targets)
	}
	for raw in targets {
		hash_idx := strings.index_byte(raw, '#')
		file_part := raw[:hash_idx] if hash_idx >= 0 else raw
		suffix := raw[hash_idx:] if hash_idx >= 0 else ""
		if len(file_part) > 0 && !os.is_absolute_path(file_part) {
			joined, jerr := os.join_path({start_dir, file_part}, allocator)
			if jerr == .None {
				if len(suffix) > 0 {
					combined, cerr := strings.concatenate({joined, suffix}, allocator)
					delete(joined, allocator)
					if cerr == .None {
						_, _ = append(&resolved_targets, combined)
						continue
					}
				} else {
					_, _ = append(&resolved_targets, joined)
					continue
				}
			}
		}
		cloned, _ := strings.clone(raw, allocator)
		_, _ = append(&resolved_targets, cloned)
	}

	rep := perf.run_node_perf(
		perf.Node_Run_Options{
			project_root      = cfg.project_root,
			cache_dir         = cache_rel,
			workspace_include = cfg.workspace.include,
			workspace_ignore  = cfg.workspace.ignore,
			respect_gitignore = cfg.workspace.respect_gitignore,
			node_binary       = node_bin,
			targets           = resolved_targets[:],
			filter            = filter,
			args_json         = args_json,
			clone_args        = clone_args,
			iterations        = iterations,
			warmup_ms         = warmup_ms,
			time_ms           = time_ms,
			cpu_ms            = cpu_ms,
			alloc_ms          = alloc_ms,
			top_n             = top_n,
			no_profile        = no_profile,
			no_leak           = no_leak,
			leak_cycles       = leak_cycles,
			stub_assets       = stub_assets,
			timeout_ms        = timeout_ms,
			fail_on_leak      = fail_on_leak,
		},
		allocator,
	)
	defer perf.node_run_report_destroy(&rep)

	out_str := perf.format_node_report_jsonl(&rep, allocator) if json_mode else perf.format_node_report_text(&rep, allocator)
	w_err := _write_str(io_ctx.stdout, out_str)
	delete(out_str, allocator)
	if w_err != .None {
		return .IO_Error
	}

	exit_code := Exit_Code.Ok
	if !rep.ok {
		exit_code = .Diag_Error
		has_diag_err := false
		has_usage_err := false
		has_io_err := false
		for d in rep.diags {
			if d.severity != .Error {
				continue
			}
			switch d.code {
			case perf.DIAG_X_PERF_TARGET_NOT_FOUND, perf.DIAG_X_PERF_INVALID_TARGET, perf.DIAG_X_PERF_NODE_UNSUPPORTED:
				has_usage_err = true
			case perf.DIAG_X_PERF_STORE_ERROR:
				has_io_err = true
			case:
				has_diag_err = true
			}
		}
		if has_io_err && !has_diag_err {
			exit_code = .IO_Error
		} else if has_usage_err && !has_diag_err {
			exit_code = .Usage_Or_Config
		}
	}

	// Compare BEFORE saving so failing/regressing/leaking runs NEVER overwrite baselines.
	if len(save_name) > 0 || has_base {
		recs := perf.node_report_to_baseline_records(&rep, allocator)
		defer {
			for &r in recs {
				perf.baseline_record_destroy(&r, allocator)
			}
			delete(recs, allocator)
		}

		if has_base {
			cmp := perf.compare_against_baseline(&base_snap, recs, threshold_pct, allocator)
			defer perf.compare_report_destroy(&cmp)

			cmp_out := perf.format_compare_jsonl(&cmp, allocator) if json_mode else perf.format_compare_text(&cmp, allocator)
			cw_err := _write_str(io_ctx.stdout, cmp_out)
			delete(cmp_out, allocator)
			if cw_err != .None {
				return .IO_Error
			}

			if cmp.regressions > 0 {
				sev_s := "error" if fail_on_regression else "warning"
				if json_mode {
					s := fmt.aprintf(
						`{{"type":"perf_diag","code":"X19206","slug":"regression","severity":"%s","target":"","message":"%d regression(s) detected against baseline '%s'"}}` + "\n",
						sev_s,
						cmp.regressions,
						compare_name,
						allocator = allocator,
					)
					_ = _write_str(io_ctx.stdout, s)
					delete(s, allocator)
				} else {
					prefix := "E" if fail_on_regression else "W"
					s := fmt.aprintf("%s[X19206] regression: %d regression(s) detected against baseline '%s'\n", prefix, cmp.regressions, compare_name, allocator = allocator)
					_ = _write_str(io_ctx.stdout, s)
					delete(s, allocator)
				}
				if fail_on_regression {
					exit_code = .Diag_Error
				}
			}
		}

		if len(save_name) > 0 && exit_code == .Ok && len(recs) > 0 {
			sha := _best_effort_git_sha(cfg.project_root, allocator)
			defer delete(sha, allocator)
			serr := perf.store_save_baseline(cfg.project_root, cache_rel, save_name, "node", sha, rep.node_version, recs, allocator)
			if serr != .None {
				msg := _store_err_message(serr, save_name, allocator)
				_emit_perf_error(io_ctx, json_mode, _store_err_code(serr), msg)
				delete(msg, allocator)
				return .IO_Error
			}
			if json_mode {
				_ = _write_str(io_ctx.stdout, `{"type":"perf_saved","name":`)
				_ = _write_json_string(io_ctx.stdout, save_name)
				s := fmt.aprintf(`,"records":%d`, len(recs), allocator = allocator)
				_ = _write_str(io_ctx.stdout, s)
				_ = _write_str(io_ctx.stdout, "}\n")
				delete(s, allocator)
			} else {
				s := fmt.aprintf("saved baseline '%s' (%d record(s))\n", save_name, len(recs), allocator = allocator)
				_ = _write_str(io_ctx.stdout, s)
				delete(s, allocator)
			}
		}
	}

	return exit_code
}

// =============================================================================
// Subcommand: `mimir perf e2e [scenario.e2e.toml] [flags]` (Stufe 2: Browser)
// =============================================================================

@(private = "file", require_results)
_cmd_perf_e2e :: proc(
	args: []string,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	explicit_cfg := ""
	cli_url := ""
	has_url := false
	scenario_arg := ""
	runs := 1
	cpu_prof := false
	leak_check := false
	leak_cycles := 8
	leak_mode := perf.Browser_Leak_Mode.Auto
	leak_from_step := 0
	top_n := 5
	cli_browser := ""
	cli_viewport := ""
	has_viewport := false
	flag_headed := false
	flag_headless := false
	has_no_sandbox := false
	cli_no_sandbox := config.Test_E2E_No_Sandbox.Auto
	has_timeout := false
	cli_timeout_ms := 0
	save_name := ""
	compare_name := ""
	threshold_pct := 5.0
	fail_on_regression := false
	fail_on_leak := false
	json_mode := _has_json_flag(args)
	end_of_flags := false

	cli_chrome_args, ca_err := make([dynamic]string, 0, 4, allocator)
	if ca_err != .None {
		_emit_perf_error(io_ctx, json_mode, "IO_ERROR", "error: out of memory")
		return .IO_Error
	}
	defer delete(cli_chrome_args)

	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if !end_of_flags {
			if arg == "--" { end_of_flags = true; continue }
			if arg == "-h" || arg == "--help" { return _write_perf_e2e_help(io_ctx) }
			if arg == "--json" { json_mode = true; continue }
			if arg == "--cpu" { cpu_prof = true; continue }
			if arg == "--leak" { leak_check = true; continue }
			if arg == "--headed" { flag_headed = true; continue }
			if arg == "--headless" { flag_headless = true; continue }
			if arg == "--fail-on-regression" { fail_on_regression = true; continue }
			if arg == "--fail-on-leak" { fail_on_leak = true; continue }

			if val, matched, ok := _parse_flag_value(args, &i, "--url"); matched {
				if !ok { _emit_perf_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--url' requires a URL"); return .Usage_Or_Config }
				cli_url = val; has_url = true; continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--runs"); matched {
				v, pok := strconv.parse_int(val, 10)
				if !ok || !pok || v <= 0 || v > 50 { _emit_perf_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--runs' must be 1..50"); return .Usage_Or_Config }
				runs = v; continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--leak-cycles"); matched {
				v, pok := strconv.parse_int(val, 10)
				if !ok || !pok || v < 3 || v > 50 { _emit_perf_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--leak-cycles' must be 3..50"); return .Usage_Or_Config }
				leak_cycles = v; leak_check = true; continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--leak-mode"); matched {
				if !ok { _emit_perf_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--leak-mode' requires auto|full"); return .Usage_Or_Config }
				switch val {
				case "auto": leak_mode = .Auto
				case "full": leak_mode = .Full
				case:
					_emit_perf_error(io_ctx, json_mode, "USAGE_ERROR", "error: invalid '--leak-mode' (expected auto|full)")
					return .Usage_Or_Config
				}
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--leak-from-step"); matched {
				v, pok := strconv.parse_int(val, 10)
				if !ok || !pok || v <= 0 { _emit_perf_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--leak-from-step' must be >= 1"); return .Usage_Or_Config }
				leak_mode = .From; leak_from_step = v; leak_check = true; continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--top"); matched {
				v, pok := strconv.parse_int(val, 10)
				if !ok || !pok || v <= 0 || v > 50 { _emit_perf_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--top' must be 1..50"); return .Usage_Or_Config }
				top_n = v; continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--browser"); matched {
				if !ok { _emit_perf_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--browser' requires a path"); return .Usage_Or_Config }
				cli_browser = val; continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--chrome-arg"); matched {
				if !ok { _emit_perf_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--chrome-arg' requires a Chrome CLI flag starting with '-'"); return .Usage_Or_Config }
				if reason, valid := bproc.validate_chrome_arg(val); !valid {
					msg := fmt.aprintf("error: invalid '--chrome-arg' value '%s': %s", val, reason, allocator = allocator)
					_emit_perf_error(io_ctx, json_mode, "USAGE_ERROR", msg)
					delete(msg, allocator)
					return .Usage_Or_Config
				}
				if _, app_err := append(&cli_chrome_args, val); app_err != .None {
					_emit_perf_error(io_ctx, json_mode, "IO_ERROR", "error: out of memory")
					return .IO_Error
				}
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--viewport"); matched {
				if !ok { _emit_perf_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--viewport' requires preset or WxH"); return .Usage_Or_Config }
				if _, _, _, _, vok := driver.parse_viewport_preset(val); !vok {
					_emit_perf_error(io_ctx, json_mode, "USAGE_ERROR", "error: invalid '--viewport' value")
					return .Usage_Or_Config
				}
				cli_viewport = val; has_viewport = true; continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--no-sandbox"); matched {
				ns, nok := _parse_no_sandbox_flag(val)
				if !ok || !nok { _emit_perf_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--no-sandbox' must be auto|always|never"); return .Usage_Or_Config }
				has_no_sandbox = true; cli_no_sandbox = ns; continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--timeout-ms"); matched {
				v, pok := strconv.parse_int(val, 10)
				if !ok || !pok || v <= 0 || v > config.MAX_TEST_E2E_NAVIGATION_TIMEOUT_MS {
					_emit_perf_error(io_ctx, json_mode, "USAGE_ERROR", "error: invalid '--timeout-ms'")
					return .Usage_Or_Config
				}
				has_timeout = true; cli_timeout_ms = v; continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--save"); matched {
				if !ok || !perf.is_valid_baseline_name(val) {
					_emit_perf_error(io_ctx, json_mode, "X19208", "error: invalid '--save' baseline name")
					return .Usage_Or_Config
				}
				save_name = val; continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--compare"); matched {
				if !ok || !perf.is_valid_baseline_name(val) {
					_emit_perf_error(io_ctx, json_mode, "X19208", "error: invalid '--compare' baseline name")
					return .Usage_Or_Config
				}
				compare_name = val; continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--threshold"); matched {
				v, pok := strconv.parse_f64(val)
				if !ok || !pok || math.is_nan(v) || math.is_inf(v, 0) || v < 0.0 || v > 1000.0 {
					_emit_perf_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--threshold' must be 0..1000")
					return .Usage_Or_Config
				}
				threshold_pct = v; continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--config"); matched {
				if !ok { _emit_perf_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--config' requires a path"); return .Usage_Or_Config }
				explicit_cfg = val; continue
			}
			if len(arg) > 0 && arg[0] == '-' {
				msg := fmt.aprintf("error: unknown flag '%s' for 'perf e2e'; run 'mimir perf e2e --help'", arg, allocator = allocator)
				_emit_perf_error(io_ctx, json_mode, "USAGE_ERROR", msg)
				delete(msg, allocator)
				return .Usage_Or_Config
			}
		}
		if len(scenario_arg) == 0 {
			scenario_arg = arg
		} else {
			_emit_perf_error(io_ctx, json_mode, "USAGE_ERROR", "error: 'perf e2e' accepts at most one scenario file")
			return .Usage_Or_Config
		}
	}

	if flag_headed && flag_headless {
		_emit_perf_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--headed' and '--headless' cannot be combined")
		return .Usage_Or_Config
	}

	start_dir := io_ctx.cwd if len(io_ctx.cwd) > 0 else "."
	cfg, has_disk_cfg, cfg_code := _load_test_cli_config(explicit_cfg, start_dir, json_mode, io_ctx, allocator)
	if cfg_code != .Ok {
		return cfg_code
	}
	defer config.config_destroy(&cfg)

	e2e_cfg := cfg.test.e2e
	cache_rel := cfg.workspace.cache_dir if len(cfg.workspace.cache_dir) > 0 else config.DEFAULT_WORKSPACE_CACHE_DIR

	e2e_cwd, owns_e2e_cwd, cwd_err, cwd_ok := _resolve_e2e_dev_server_cwd(&cfg, allocator)
	if !cwd_ok {
		_emit_perf_error(io_ctx, json_mode, "X9114", cwd_err)
		delete(cwd_err, allocator)
		return .Usage_Or_Config
	}
	defer if owns_e2e_cwd {
		delete(e2e_cwd, allocator)
	}

	if len(scenario_arg) == 0 && !has_url && len(e2e_cfg.start_command) == 0 && (!has_disk_cfg || len(e2e_cfg.url) == 0) {
		_emit_perf_error(io_ctx, json_mode, "X19201", "error: 'perf e2e' requires a .e2e.toml scenario or '--url <url>'")
		return .Usage_Or_Config
	}

	eff_url := cli_url if has_url else e2e_cfg.url
	eff_url_is_template := eff_url == "auto" || strings.contains(eff_url, "{port}")
	if eff_url_is_template && len(e2e_cfg.start_command) == 0 {
		msg := fmt.aprintf("E[X19201] url '%s' requires [test.e2e].start_command in mimir.toml", eff_url, allocator = allocator)
		_emit_perf_error(io_ctx, json_mode, "X19201", msg)
		delete(msg, allocator)
		return .Usage_Or_Config
	}

	// Resolve scenario path if given.
	resolved_scenario := ""
	owns_scenario := false
	if len(scenario_arg) > 0 {
		rs, ro, rok := _resolve_path_from_dir(start_dir, scenario_arg, allocator)
		if !rok || !os.exists(rs) {
			if ro { delete(rs, allocator) }
			msg := fmt.aprintf("E[X19200] scenario file not found: '%s'", scenario_arg, allocator = allocator)
			_emit_perf_error(io_ctx, json_mode, "X19200", msg)
			delete(msg, allocator)
			return .Usage_Or_Config
		}
		resolved_scenario = rs
		owns_scenario = ro
	}
	defer if owns_scenario {
		delete(resolved_scenario, allocator)
	}

	// Fail fast if `--compare` baseline is missing.
	base_snap: perf.Baseline_Snapshot
	has_base := false
	defer if has_base {
		perf.baseline_snapshot_destroy(&base_snap)
	}
	if len(compare_name) > 0 {
		loaded, lerr := perf.store_load_baseline(cfg.project_root, cache_rel, compare_name, allocator)
		if lerr != .None {
			msg := _store_err_message(lerr, compare_name, allocator)
			_emit_perf_error(io_ctx, json_mode, _store_err_code(lerr), msg)
			delete(msg, allocator)
			return .Usage_Or_Config if (lerr == .Not_Found || lerr == .Invalid_Name) else .IO_Error
		}
		base_snap = loaded
		has_base = true
	}

	// Pre-discover browser binary.
	disc, derr := bproc.discover_browser(
		bproc.Discover_Options{
			cli_browser    = cli_browser,
			config_browser = e2e_cfg.browser,
		},
		allocator,
	)
	if derr != .None {
		err_msg := disc.error_msg if len(disc.error_msg) > 0 else "E[X19209] browser not found"
		_emit_perf_error(io_ctx, json_mode, "X19209", err_msg)
		bproc.discover_result_destroy(&disc)
		return .Usage_Or_Config
	}
	browser_bin, _ := strings.clone(disc.path, allocator)
	bproc.discover_result_destroy(&disc)
	defer delete(browser_bin, allocator)

	// Optional managed dev server from `[test.e2e]` when `--url` is absent or template.
	cli_url_is_template := has_url && (cli_url == "auto" || strings.contains(cli_url, "{port}"))
	dev_srv: ^bproc.Dev_Server
	if len(e2e_cfg.start_command) > 0 && (!has_url || cli_url_is_template) {
		ds, detail, ds_err := bproc.dev_server_start(
			bproc.Dev_Server_Options{
				url                = eff_url,
				ready_path         = e2e_cfg.ready_path,
				ready_contains     = e2e_cfg.ready_contains,
				ready_url_pattern  = e2e_cfg.ready_url_pattern,
				start_command      = e2e_cfg.start_command,
				cwd                = e2e_cwd,
				startup_timeout_ms = e2e_cfg.ready_timeout_ms,
				reuse_existing     = e2e_cfg.reuse_existing_server,
			},
			allocator,
		)
		if ds_err != .None {
			msg := fmt.aprintf("E[X19209] dev server failed to start: %s", detail, allocator = allocator)
			_emit_perf_error(io_ctx, json_mode, "X19209", msg)
			delete(msg, allocator)
			delete(detail, allocator)
			return .Usage_Or_Config
		}
		delete(detail, allocator)
		dev_srv = ds
	}
	defer if dev_srv != nil {
		bproc.dev_server_stop(dev_srv)
	}

	resolved_url := dev_srv.url if dev_srv != nil else eff_url
	eff_viewport := cli_viewport if has_viewport else e2e_cfg.viewport
	vw, vh := 1280, 720
	if len(eff_viewport) > 0 {
		if pw, ph, _, _, pok := driver.parse_viewport_preset(eff_viewport); pok {
			vw = pw
			vh = ph
		}
	}

	eff_headed := flag_headed if (flag_headed || flag_headless) else !e2e_cfg.headless
	eff_no_sandbox := cli_no_sandbox if has_no_sandbox else e2e_cfg.no_sandbox

	merged_chrome_args, mca_ok := _merge_chrome_args(e2e_cfg.chrome_args, cli_chrome_args[:], allocator)
	if !mca_ok {
		_emit_perf_error(io_ctx, json_mode, "IO_ERROR", "error: out of memory")
		return .IO_Error
	}
	defer delete(merged_chrome_args, allocator)

	res := perf.run_browser_perf(
		perf.Browser_Perf_Options{
			workspace_root    = cfg.project_root,
			cache_dir         = cache_rel,
			url               = resolved_url if len(resolved_scenario) == 0 else "",
			scenario_path     = resolved_scenario,
			base_url_override = resolved_url if (has_url || dev_srv != nil) else "",
			default_base_url  = resolved_url if len(resolved_url) > 0 else "",
			browser_opts   = bproc.Chrome_Options{
				browser_path       = browser_bin,
				extra_args         = merged_chrome_args,
				sandbox            = _map_no_sandbox_to_proc_mode(eff_no_sandbox),
				startup_timeout_ms = e2e_cfg.launch_timeout_ms,
				viewport_width     = vw,
				viewport_height    = vh,
				headed             = eff_headed,
			},
			viewport              = eff_viewport,
			runs                  = runs,
			cpu                   = cpu_prof,
			leak                  = leak_check,
			leak_cycles           = leak_cycles,
			leak_mode             = leak_mode,
			leak_from_step        = leak_from_step,
			top_n                 = top_n,
			action_timeout_ms     = cli_timeout_ms if has_timeout else e2e_cfg.action_timeout_ms,
			navigation_timeout_ms = cli_timeout_ms if has_timeout else e2e_cfg.navigation_timeout_ms,
			expect_timeout_ms     = cli_timeout_ms if has_timeout else e2e_cfg.expect_timeout_ms,
			testid_attr           = e2e_cfg.testid_attr,
			ignore_console_errors = e2e_cfg.ignore_console_errors,
			ignore_network_urls   = e2e_cfg.ignore_network_urls,
			fail_on_leak          = fail_on_leak,
		},
		allocator,
	)
	defer perf.browser_perf_result_destroy(&res)

	out_str := perf.format_browser_result_jsonl(&res, allocator) if json_mode else perf.format_browser_result_text(&res, allocator)
	w_err := _write_str(io_ctx.stdout, out_str)
	delete(out_str, allocator)
	if w_err != .None {
		return .IO_Error
	}

	exit_code := Exit_Code.Ok
	if !res.ok {
		if res.error_code == perf.DIAG_X_PERF_TARGET_NOT_FOUND ||
		   res.error_code == perf.DIAG_X_PERF_INVALID_TARGET {
			exit_code = .Usage_Or_Config
		} else if res.error_code == perf.DIAG_X_PERF_STORE_ERROR {
			exit_code = .IO_Error
		} else {
			exit_code = .Diag_Error
		}
	}

	// Compare BEFORE saving so failing/regressing/leaking runs NEVER overwrite baselines.
	if (len(save_name) > 0 || has_base) && len(res.duration_ms_arr) > 0 {
		rec := perf.browser_result_to_baseline_record(&res, allocator)
		defer perf.baseline_record_destroy(&rec, allocator)
		recs := [1]perf.Baseline_Record{rec}

		if has_base {
			cmp := perf.compare_against_baseline(&base_snap, recs[:], threshold_pct, allocator)
			defer perf.compare_report_destroy(&cmp)

			cmp_out := perf.format_compare_jsonl(&cmp, allocator) if json_mode else perf.format_compare_text(&cmp, allocator)
			cw_err := _write_str(io_ctx.stdout, cmp_out)
			delete(cmp_out, allocator)
			if cw_err != .None {
				return .IO_Error
			}

			if cmp.regressions > 0 {
				sev_s := "error" if fail_on_regression else "warning"
				if json_mode {
					s := fmt.aprintf(
						`{{"type":"perf_diag","code":"X19206","slug":"regression","severity":"%s","target":"","message":"%d regression(s) detected against baseline '%s'"}}` + "\n",
						sev_s,
						cmp.regressions,
						compare_name,
						allocator = allocator,
					)
					_ = _write_str(io_ctx.stdout, s)
					delete(s, allocator)
				} else {
					prefix := "E" if fail_on_regression else "W"
					s := fmt.aprintf("%s[X19206] regression: %d regression(s) detected against baseline '%s'\n", prefix, cmp.regressions, compare_name, allocator = allocator)
					_ = _write_str(io_ctx.stdout, s)
					delete(s, allocator)
				}
				if fail_on_regression {
					exit_code = .Diag_Error
				}
			}
		}

		if len(save_name) > 0 && exit_code == .Ok {
			sha := _best_effort_git_sha(cfg.project_root, allocator)
			defer delete(sha, allocator)
			serr := perf.store_save_baseline(cfg.project_root, cache_rel, save_name, "e2e", sha, "", recs[:], allocator)
			if serr != .None {
				msg := _store_err_message(serr, save_name, allocator)
				_emit_perf_error(io_ctx, json_mode, _store_err_code(serr), msg)
				delete(msg, allocator)
				return .IO_Error
			}
			if json_mode {
				_ = _write_str(io_ctx.stdout, `{"type":"perf_saved","name":`)
				_ = _write_json_string(io_ctx.stdout, save_name)
				_ = _write_str(io_ctx.stdout, `,"records":1}` + "\n")
			} else {
				s := fmt.aprintf("saved baseline '%s' (1 record)\n", save_name, allocator = allocator)
				_ = _write_str(io_ctx.stdout, s)
				delete(s, allocator)
			}
		}
	}

	return exit_code
}

// =============================================================================
// Subcommands: `mimir perf list` & `mimir perf delete <name>`
// =============================================================================

@(private = "file", require_results)
_cmd_perf_list :: proc(
	args: []string,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	explicit_cfg := ""
	json_mode := _has_json_flag(args)
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "-h" || arg == "--help" {
			err := _write_str(io_ctx.stdout, "usage: mimir perf list [--config <path>] [--json]\nList saved SQLite performance baselines.\n")
			return .IO_Error if err != .None else .Ok
		}
		if arg == "--json" { json_mode = true; continue }
		if val, matched, ok := _parse_flag_value(args, &i, "--config"); matched {
			if !ok { _emit_perf_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--config' requires a path"); return .Usage_Or_Config }
			explicit_cfg = val; continue
		}
		msg := fmt.aprintf("error: unexpected argument '%s' for 'perf list'", arg, allocator = allocator)
		_emit_perf_error(io_ctx, json_mode, "USAGE_ERROR", msg)
		delete(msg, allocator)
		return .Usage_Or_Config
	}

	start_dir := io_ctx.cwd if len(io_ctx.cwd) > 0 else "."
	cfg, _, cfg_code := _load_test_cli_config(explicit_cfg, start_dir, json_mode, io_ctx, allocator)
	if cfg_code != .Ok {
		return cfg_code
	}
	defer config.config_destroy(&cfg)

	cache_rel := cfg.workspace.cache_dir if len(cfg.workspace.cache_dir) > 0 else config.DEFAULT_WORKSPACE_CACHE_DIR
	list, lerr := perf.store_list_baselines(cfg.project_root, cache_rel, allocator)
	if lerr != .None {
		msg := _store_err_message(lerr, "", allocator)
		_emit_perf_error(io_ctx, json_mode, _store_err_code(lerr), msg)
		delete(msg, allocator)
		return .IO_Error
	}
	defer perf.baseline_info_slice_destroy(list, allocator)

	out := perf.format_baselines_list_jsonl(list, allocator) if json_mode else perf.format_baselines_list_text(list, allocator)
	w_err := _write_str(io_ctx.stdout, out)
	delete(out, allocator)
	return .IO_Error if w_err != .None else .Ok
}

@(private = "file", require_results)
_cmd_perf_delete :: proc(
	args: []string,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	explicit_cfg := ""
	json_mode := _has_json_flag(args)
	name := ""
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "-h" || arg == "--help" {
			err := _write_str(io_ctx.stdout, "usage: mimir perf delete <name> [--config <path>] [--json]\nDelete a saved SQLite performance baseline.\n")
			return .IO_Error if err != .None else .Ok
		}
		if arg == "--json" { json_mode = true; continue }
		if val, matched, ok := _parse_flag_value(args, &i, "--config"); matched {
			if !ok { _emit_perf_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--config' requires a path"); return .Usage_Or_Config }
			explicit_cfg = val; continue
		}
		if len(arg) > 0 && arg[0] == '-' {
			msg := fmt.aprintf("error: unknown flag '%s' for 'perf delete'", arg, allocator = allocator)
			_emit_perf_error(io_ctx, json_mode, "USAGE_ERROR", msg)
			delete(msg, allocator)
			return .Usage_Or_Config
		}
		if len(name) == 0 {
			name = arg
		} else {
			_emit_perf_error(io_ctx, json_mode, "USAGE_ERROR", "error: 'perf delete' expects exactly one baseline name")
			return .Usage_Or_Config
		}
	}

	if len(name) == 0 {
		_emit_perf_error(io_ctx, json_mode, "USAGE_ERROR", "error: 'perf delete' requires <name>")
		return .Usage_Or_Config
	}

	start_dir := io_ctx.cwd if len(io_ctx.cwd) > 0 else "."
	cfg, _, cfg_code := _load_test_cli_config(explicit_cfg, start_dir, json_mode, io_ctx, allocator)
	if cfg_code != .Ok {
		return cfg_code
	}
	defer config.config_destroy(&cfg)

	cache_rel := cfg.workspace.cache_dir if len(cfg.workspace.cache_dir) > 0 else config.DEFAULT_WORKSPACE_CACHE_DIR
	derr := perf.store_delete_baseline(cfg.project_root, cache_rel, name, allocator)
	if derr != .None {
		msg := _store_err_message(derr, name, allocator)
		_emit_perf_error(io_ctx, json_mode, _store_err_code(derr), msg)
		delete(msg, allocator)
		return .Usage_Or_Config if (derr == .Not_Found || derr == .Invalid_Name) else .IO_Error
	}

	if json_mode {
		_ = _write_str(io_ctx.stdout, `{"type":"perf_deleted","ok":true,"name":`)
		_ = _write_json_string(io_ctx.stdout, name)
		_ = _write_str(io_ctx.stdout, "}\n")
	} else {
		s := fmt.aprintf("deleted baseline '%s'\n", name, allocator = allocator)
		_ = _write_str(io_ctx.stdout, s)
		delete(s, allocator)
	}
	return .Ok
}

// =============================================================================
// Help Writers
// =============================================================================

@(private = "file", require_results)
_write_perf_help :: proc(io_ctx: Run_IO) -> Exit_Code {
	_, err := write_command_help(io_ctx.stdout, "perf")
	return .IO_Error if err != .None else .Ok
}

@(private = "file", require_results)
_write_perf_run_help :: proc(io_ctx: Run_IO) -> Exit_Code {
	err := _write_str(
		io_ctx.stdout,
		"usage: mimir perf [run] [targets...] [flags]\n" +
		"Profile Node JS/TS targets (Mode A: file.ts#exportName, Mode B: *.bench.{ts,js} / *.perf.{ts,js}).\n" +
		"flags:\n" +
		"  --filter <substr>      Filter Mode B exports by substring\n" +
		"  --args <json>          JSON argument(s) passed to target\n" +
		"  --clone-args           Deep-clone --args per invocation via structuredClone\n" +
		"  --iterations <N>       Exact number of timing samples (default: adaptive >= 30)\n" +
		"  --warmup-ms <N>        Warmup duration in ms (default: 250)\n" +
		"  --time-ms <N>          Timing budget in ms (default: 500)\n" +
		"  --cpu-ms <N>           CPU profiling duration in ms (default: 500)\n" +
		"  --alloc-ms <N>         Heap allocation sampling duration in ms (default: 300)\n" +
		"  --top <N>              Top-N CPU & allocation hotspots (default: 5)\n" +
		"  --no-profile           Skip V8 CPU & sampling heap profiling\n" +
		"  --no-leak              Skip multi-cycle GC leak detection\n" +
		"  --leak-cycles <N>      Measured leak cycles after 2 warmups (default: 8)\n" +
		"  --no-stub-assets       Disable static asset import stubbing\n" +
		"  --timeout-ms <N>       Per-target worker timeout in ms (default: 60000)\n" +
		"  --save <name>          Save baseline to <cache_dir>/perf/perf.v1.sqlite\n" +
		"  --compare <name>       Compare against baseline via Mann-Whitney U\n" +
		"  --threshold <pct>      Min delta % for FASTER/SLOWER verdict (default: 5.0)\n" +
		"  --fail-on-regression   Exit 1 if any target regresses (X19206)\n" +
		"  --fail-on-leak         Exit 1 if any target is a leak suspect (X19205)\n" +
		"  --node <path>          Explicit Node.js binary path\n" +
		"  --config <path>        Explicit path to mimir.toml\n" +
		"  --json                 Output strict RFC 8259 JSONL\n" +
		"  -h, --help             Show help\n",
	)
	return .IO_Error if err != .None else .Ok
}

@(private = "file", require_results)
_write_perf_e2e_help :: proc(io_ctx: Run_IO) -> Exit_Code {
	err := _write_str(
		io_ctx.stdout,
		"usage: mimir perf e2e [scenario.e2e.toml] [flags]\n" +
		"Profile Web Vitals (TTFB/FCP/LCP/CLS/TBT), layout/style metrics, JS CPU, and DOM/heap leaks.\n" +
		"flags:\n" +
		"  --url <url>            Target URL (quick page audit or base_url override)\n" +
		"  --runs <N>             Number of clean Pass 1 runs (default: 1; >=5 enables MWU compare)\n" +
		"  --cpu                  Enable Pass 2 browser JS CPU profiling\n" +
		"  --leak                 Enable Pass 3 DOM, EventListener & JS heap leak loop\n" +
		"  --leak-cycles <N>      Measured leak cycles after 2 warmups (default: 8; implies --leak)\n" +
		"  --leak-mode <m>        Leak loop mode: auto|full (default: auto)\n" +
		"  --leak-from-step <N>   Start leak loop at 1-based step N (implies --leak)\n" +
		"  --top <N>              Top-N CPU hotspots (default: 5)\n" +
		"  --browser <path>       Explicit Chrome/Chromium binary path\n" +
		"  --chrome-arg <flag>    Extra Chrome CLI flag (repeatable; e.g. --use-gl=angle)\n" +
		"  --viewport <preset|W>  desktop|laptop|tablet|mobile or WxH\n" +
		"  --headed|--headless    Visible or headless Chrome (default: headless)\n" +
		"  --no-sandbox <mode>    Chrome sandbox policy: auto|always|never\n" +
		"  --timeout-ms <N>       Step/navigation timeout override in ms\n" +
		"  --save <name>          Save baseline to <cache_dir>/perf/perf.v1.sqlite\n" +
		"  --compare <name>       Compare against saved baseline\n" +
		"  --threshold <pct>      Min delta % for FASTER/SLOWER verdict (default: 5.0)\n" +
		"  --fail-on-regression   Exit 1 on regression (X19206)\n" +
		"  --fail-on-leak         Exit 1 on DOM/listener/heap leak suspect (X19205)\n" +
		"  --config <path>        Explicit path to mimir.toml\n" +
		"  --json                 Output strict RFC 8259 JSONL\n" +
		"  -h, --help             Show help\n",
	)
	return .IO_Error if err != .None else .Ok
}
