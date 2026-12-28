#+vet explicit-allocators
package mimir_cli

import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"
import chaos "mimir_browser:chaos"
import driver "mimir_browser:driver"
import bproc "mimir_browser:proc"
import runner "mimir_browser:runner"
import config "../config"
import workspace "../workspace"

// =============================================================================
// Shared Browser Config Mapping Helpers (reused by `cmd_browser.odin`)
// =============================================================================

@(private = "package", require_results)
_parse_no_sandbox_flag :: proc "contextless" (val: string) -> (config.Test_E2E_No_Sandbox, bool) {
	switch val {
	case "auto":
		return .Auto, true
	case "always":
		return .Always, true
	case "never":
		return .Never, true
	}
	return .Auto, false
}

// Map `[test.e2e].no_sandbox` / `--no-sandbox` policy to `browser_proc.Sandbox_Mode`:
//   - .Auto   -> .Auto   (auto-detect container/root)
//   - .Always -> .Never  (always pass --no-sandbox => Chrome sandbox disabled)
//   - .Never  -> .Always (never pass --no-sandbox => Chrome sandbox enabled)
@(private = "package", require_results)
_map_no_sandbox_to_proc_mode :: proc "contextless" (m: config.Test_E2E_No_Sandbox) -> bproc.Sandbox_Mode {
	switch m {
	case .Auto:
		return .Auto
	case .Always:
		return .Never
	case .Never:
		return .Always
	}
	return .Auto
}

@(private = "package", require_results)
_no_sandbox_flag_name :: proc "contextless" (m: config.Test_E2E_No_Sandbox) -> string {
	switch m {
	case .Auto:
		return "auto"
	case .Always:
		return "always"
	case .Never:
		return "never"
	}
	return "auto"
}

@(private = "package", require_results)
_merge_chrome_args :: proc(
	cfg_args: []string,
	cli_args: []string,
	allocator: mem.Allocator,
) -> ([]string, bool) {
	total := len(cfg_args) + len(cli_args)
	if total == 0 {
		return nil, true
	}
	out, err := make([]string, total, allocator)
	if err != .None {
		return nil, false
	}
	idx := 0
	for a in cfg_args {
		out[idx] = a
		idx += 1
	}
	for a in cli_args {
		out[idx] = a
		idx += 1
	}
	return out, true
}

@(private = "file", require_results)
_extract_e2e_diag_code :: proc(msg: string, fallback: string) -> string {
	if len(msg) >= 8 && msg[0] == 'E' && msg[1] == '[' && msg[7] == ']' {
		return msg[2:7]
	}
	if idx := strings.index(msg, "E[X"); idx >= 0 && idx + 8 <= len(msg) && msg[idx + 7] == ']' {
		return msg[idx + 2:idx + 7]
	}
	return fallback
}

@(private = "file")
_emit_e2e_error :: proc(
	io_ctx: Run_IO,
	json_mode: bool,
	code: string,
	msg: string,
) {
	if json_mode {
		_ = _write_str(io_ctx.stdout, `{"type":"e2e_error","ok":false,"code":`)
		_ = _write_json_string(io_ctx.stdout, code)
		_ = _write_str(io_ctx.stdout, `,"error":`)
		_ = _write_json_string(io_ctx.stdout, msg)
		_ = _write_str(io_ctx.stdout, "}\n")
		return
	}
	_write_err_line(io_ctx.stderr, msg)
}

// =============================================================================
// Command Entry: `mimir test e2e [files/dirs...] [flags]`
// =============================================================================

@(private = "package", require_results)
_cmd_test_e2e :: proc(
	args: []string,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	explicit_cfg := ""
	cli_url := ""
	has_url := false
	cli_steps := ""
	has_steps := false
	cli_browser := ""
	flag_headed := false
	flag_headless := false
	cli_viewport := ""
	has_viewport := false
	flag_video := false
	has_timeout := false
	cli_timeout_ms := 0
	flag_fail_console := false
	flag_no_fail_console := false
	flag_fail_network := false
	flag_no_screenshot := false
	has_no_sandbox := false
	cli_no_sandbox := config.Test_E2E_No_Sandbox.Auto
	flag_chaos := false
	has_cli_chaos_profiles := false
	chaos_profiles := chaos.DEFAULT_CHAOS_PROFILES
	has_seed := false
	cli_seed: u64 = 0
	has_replay := false
	cli_replay := ""
	flag_no_shrink := false
	json_mode := false
	for a in args {
		if a == "--" {
			break
		}
		if a == "--json" {
			json_mode = true
			break
		}
	}
	end_of_flags := false

	pos_paths, pp_err := make([dynamic]string, 0, 8, allocator)
	if pp_err != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	defer delete(pos_paths)

	cli_chrome_args, ca_err := make([dynamic]string, 0, 4, allocator)
	if ca_err != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	defer delete(cli_chrome_args)

	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if !end_of_flags {
			if arg == "--" {
				end_of_flags = true
				continue
			}
			if arg == "-h" || arg == "--help" {
				return _write_test_e2e_help(io_ctx)
			}
			if arg == "--headed" {
				flag_headed = true
				continue
			}
			if arg == "--headless" {
				flag_headless = true
				continue
			}
			if arg == "--video" {
				flag_video = true
				continue
			}
			if arg == "--fail-on-console-error" {
				flag_fail_console = true
				continue
			}
			if arg == "--no-fail-on-console-error" {
				flag_no_fail_console = true
				continue
			}
			if arg == "--fail-on-network-error" {
				flag_fail_network = true
				continue
			}
			if arg == "--no-screenshot-on-failure" {
				flag_no_screenshot = true
				continue
			}
			if arg == "--json" {
				json_mode = true
				continue
			}
			if arg == "--no-shrink" {
				flag_no_shrink = true
				continue
			}
			if arg == "--chaos" {
				flag_chaos = true
				// Only consume next arg as profile list if it's a valid profile CSV (never eat a positional .e2e.toml path!).
				if i + 1 < len(args) && len(args[i + 1]) > 0 && args[i + 1][0] != '-' {
					if profs, pok := chaos.parse_profile_csv(args[i + 1]); pok {
						chaos_profiles = profs
						has_cli_chaos_profiles = true
						i += 1
					}
				}
				continue
			}
			if strings.has_prefix(arg, "--chaos=") {
				raw_profs := arg[len("--chaos="):]
				profs, pok := chaos.parse_profile_csv(raw_profs)
				if !pok {
					msg := fmt.aprintf("error: invalid '--chaos' profiles '%s' (expected comma-separated: double-click,network-race,network-503,interrupt,input-edge,all)", raw_profs, allocator = allocator)
					_emit_e2e_error(io_ctx, json_mode, driver.DIAG_X_INVALID_ARGUMENT, msg)
					delete(msg, allocator)
					return .Usage_Or_Config
				}
				flag_chaos = true
				chaos_profiles = profs
				has_cli_chaos_profiles = true
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--seed"); matched {
				if !ok {
					_emit_e2e_error(io_ctx, json_mode, driver.DIAG_X_INVALID_ARGUMENT, "error: '--seed' requires a u64 decimal or 0x... hex seed")
					return .Usage_Or_Config
				}
				sv, sok := chaos.parse_seed(val)
				if !sok {
					msg := fmt.aprintf("error: invalid '--seed' value '%s' (expected u64 decimal or 0x... hex)", val, allocator = allocator)
					_emit_e2e_error(io_ctx, json_mode, driver.DIAG_X_INVALID_ARGUMENT, msg)
					delete(msg, allocator)
					return .Usage_Or_Config
				}
				has_seed = true
				cli_seed = sv
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--replay"); matched {
				if !ok {
					_emit_e2e_error(io_ctx, json_mode, driver.DIAG_X_INVALID_ARGUMENT, "error: '--replay' requires a seed or .e2e.toml repro file path")
					return .Usage_Or_Config
				}
				has_replay = true
				cli_replay = val
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--url"); matched {
				if !ok {
					_emit_e2e_error(io_ctx, json_mode, driver.DIAG_X_INVALID_ARGUMENT, "error: '--url' requires a non-empty URL")
					return .Usage_Or_Config
				}
				cli_url = val
				has_url = true
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--steps"); matched {
				if !ok {
					_emit_e2e_error(io_ctx, json_mode, driver.DIAG_X_INVALID_ARGUMENT, "error: '--steps' requires a non-empty JSON string")
					return .Usage_Or_Config
				}
				cli_steps = val
				has_steps = true
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--browser"); matched {
				if !ok {
					_emit_e2e_error(io_ctx, json_mode, driver.DIAG_X_INVALID_ARGUMENT, "error: '--browser' requires a non-empty executable path")
					return .Usage_Or_Config
				}
				cli_browser = val
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--chrome-arg"); matched {
				if !ok {
					_emit_e2e_error(io_ctx, json_mode, driver.DIAG_X_INVALID_ARGUMENT, "error: '--chrome-arg' requires a Chrome CLI flag starting with '-'")
					return .Usage_Or_Config
				}
				if reason, valid := bproc.validate_chrome_arg(val); !valid {
					msg := fmt.aprintf("error: invalid '--chrome-arg' value '%s': %s", val, reason, allocator = allocator)
					_emit_e2e_error(io_ctx, json_mode, driver.DIAG_X_INVALID_ARGUMENT, msg)
					delete(msg, allocator)
					return .Usage_Or_Config
				}
				if _, app_err := append(&cli_chrome_args, val); app_err != .None {
					_emit_e2e_error(io_ctx, json_mode, driver.DIAG_X_ALLOC_FAILED, "error: out of memory")
					return .IO_Error
				}
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--viewport"); matched {
				if !ok {
					_emit_e2e_error(io_ctx, json_mode, driver.DIAG_X_INVALID_ARGUMENT, "error: '--viewport' requires a preset (desktop|laptop|tablet|mobile) or WxH")
					return .Usage_Or_Config
				}
				if _, _, _, _, vok := driver.parse_viewport_preset(val); !vok {
					msg := fmt.aprintf("error: invalid '--viewport' value '%s' (expected desktop|laptop|tablet|mobile or WxH)", val, allocator = allocator)
					_emit_e2e_error(io_ctx, json_mode, driver.DIAG_X_INVALID_ARGUMENT, msg)
					delete(msg, allocator)
					return .Usage_Or_Config
				}
				cli_viewport = val
				has_viewport = true
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--timeout-ms"); matched {
				if !ok {
					_emit_e2e_error(io_ctx, json_mode, driver.DIAG_X_INVALID_ARGUMENT, "error: '--timeout-ms' requires a positive integer")
					return .Usage_Or_Config
				}
				parsed_ms, parse_ok := strconv.parse_int(val, 10)
				if !parse_ok || parsed_ms <= 0 || parsed_ms > config.MAX_TEST_E2E_NAVIGATION_TIMEOUT_MS {
					msg := fmt.aprintf("error: invalid '--timeout-ms' value '%s' (expected 1..300000)", val, allocator = allocator)
					_emit_e2e_error(io_ctx, json_mode, driver.DIAG_X_INVALID_ARGUMENT, msg)
					delete(msg, allocator)
					return .Usage_Or_Config
				}
				has_timeout = true
				cli_timeout_ms = parsed_ms
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--no-sandbox"); matched {
				if !ok {
					_emit_e2e_error(io_ctx, json_mode, driver.DIAG_X_INVALID_ARGUMENT, "error: '--no-sandbox' requires one of: auto, always, never")
					return .Usage_Or_Config
				}
				ns, nok := _parse_no_sandbox_flag(val)
				if !nok {
					msg := fmt.aprintf("error: invalid '--no-sandbox' value '%s' (expected: auto, always, never)", val, allocator = allocator)
					_emit_e2e_error(io_ctx, json_mode, driver.DIAG_X_INVALID_ARGUMENT, msg)
					delete(msg, allocator)
					return .Usage_Or_Config
				}
				has_no_sandbox = true
				cli_no_sandbox = ns
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--config"); matched {
				if !ok {
					_emit_e2e_error(io_ctx, json_mode, driver.DIAG_X_INVALID_ARGUMENT, "error: '--config' requires a non-empty file path")
					return .Usage_Or_Config
				}
				explicit_cfg = val
				continue
			}
			if len(arg) > 0 && arg[0] == '-' {
				msg := fmt.aprintf("error: unknown flag '%s' for 'test e2e'; run 'mimir test e2e --help'", arg, allocator = allocator)
				_emit_e2e_error(io_ctx, json_mode, driver.DIAG_X_INVALID_ARGUMENT, msg)
				delete(msg, allocator)
				return .Usage_Or_Config
			}
		}

		if _, app_err := append(&pos_paths, arg); app_err != .None {
			_emit_e2e_error(io_ctx, json_mode, driver.DIAG_X_ALLOC_FAILED, "error: out of memory")
			return .IO_Error
		}
	}

	if flag_headed && flag_headless {
		_emit_e2e_error(io_ctx, json_mode, driver.DIAG_X_INVALID_ARGUMENT, "error: '--headed' and '--headless' cannot be combined")
		return .Usage_Or_Config
	}
	if flag_fail_console && flag_no_fail_console {
		_emit_e2e_error(io_ctx, json_mode, driver.DIAG_X_INVALID_ARGUMENT, "error: '--fail-on-console-error' and '--no-fail-on-console-error' cannot be combined")
		return .Usage_Or_Config
	}
	if has_steps && len(pos_paths) > 0 {
		_emit_e2e_error(io_ctx, json_mode, driver.DIAG_X_INVALID_ARGUMENT, "error: '--steps' cannot be combined with positional scenario files/dirs")
		return .Usage_Or_Config
	}

	start_dir := io_ctx.cwd if len(io_ctx.cwd) > 0 else "."
	cfg, has_disk_cfg, cfg_code := _load_test_cli_config(explicit_cfg, start_dir, json_mode, io_ctx, allocator)
	if cfg_code != .Ok {
		return cfg_code
	}
	defer config.config_destroy(&cfg)

	e2e_cfg := cfg.test.e2e

	e2e_cwd, owns_e2e_cwd, cwd_err, cwd_ok := _resolve_e2e_dev_server_cwd(&cfg, allocator)
	if !cwd_ok {
		if has_replay {
			_emit_chaos_cli_error(io_ctx, json_mode, "X9114", cwd_err, allocator)
		} else {
			_emit_e2e_error(io_ctx, json_mode, "X9114", cwd_err)
		}
		delete(cwd_err, allocator)
		return .Usage_Or_Config
	}
	defer if owns_e2e_cwd {
		delete(e2e_cwd, allocator)
	}

	merged_chrome_args, mca_ok := _merge_chrome_args(e2e_cfg.chrome_args, cli_chrome_args[:], allocator)
	if !mca_ok {
		_emit_e2e_error(io_ctx, json_mode, driver.DIAG_X_ALLOC_FAILED, "error: out of memory")
		return .IO_Error
	}
	defer delete(merged_chrome_args, allocator)

	// Fail-fast validation for `--replay <seed|file>` BEFORE discovering scenarios or launching dev server / Chrome.
	if has_replay {
		cache_rel := cfg.workspace.cache_dir if len(cfg.workspace.cache_dir) > 0 else config.DEFAULT_WORKSPACE_CACHE_DIR
		repro_path, rfound := chaos.resolve_repro_path(cli_replay, cfg.project_root, cache_rel, start_dir, allocator)
		if !rfound {
			msg := fmt.aprintf("E[%s] chaos repro not found for %q", chaos.DIAG_X_CHAOS_REPRO_NOT_FOUND, cli_replay, allocator = allocator)
			if json_mode {
				err_line := chaos.format_chaos_error_jsonl(chaos.DIAG_X_CHAOS_REPRO_NOT_FOUND, msg, allocator)
				_ = _write_str(io_ctx.stdout, err_line)
				delete(err_line, allocator)
			} else {
				_write_err_line(io_ctx.stderr, msg)
			}
			delete(msg, allocator)
			return .Usage_Or_Config
		}
		defer delete(repro_path, allocator)

		check_sc, check_msg, check_err := runner.load_scenario_file(repro_path, allocator)
		if check_err != .None {
			msg := fmt.aprintf("E[%s] invalid chaos repro %q: %s", chaos.DIAG_X_CHAOS_REPRO_NOT_FOUND, repro_path, check_msg, allocator = allocator)
			delete(check_msg, allocator)
			if json_mode {
				err_line := chaos.format_chaos_error_jsonl(chaos.DIAG_X_CHAOS_REPRO_NOT_FOUND, msg, allocator)
				_ = _write_str(io_ctx.stdout, err_line)
				delete(err_line, allocator)
			} else {
				_write_err_line(io_ctx.stderr, msg)
			}
			delete(msg, allocator)
			return .Usage_Or_Config
		}
		delete(check_msg, allocator)
		runner.scenario_destroy(&check_sc)

		// Pre-discover browser before launching dev server.
		disc_r, derr_r := bproc.discover_browser(
			bproc.Discover_Options{cli_browser = cli_browser, config_browser = e2e_cfg.browser},
			allocator,
		)
		if derr_r != .None {
			err_msg := disc_r.error_msg if len(disc_r.error_msg) > 0 else "E[X9451] browser_not_found hint=\"install Chromium/Chrome or set --browser / MIMIR_BROWSER\""
			if json_mode {
				err_line := chaos.format_chaos_error_jsonl(bproc.DIAG_X_BROWSER_NOT_FOUND, err_msg, allocator)
				_ = _write_str(io_ctx.stdout, err_line)
				delete(err_line, allocator)
			} else {
				_write_err_line(io_ctx.stderr, err_msg)
			}
			bproc.discover_result_destroy(&disc_r)
			return .Usage_Or_Config
		}
		browser_bin_r, _ := strings.clone(disc_r.path, allocator)
		bproc.discover_result_destroy(&disc_r)
		defer delete(browser_bin_r, allocator)

		eff_url_r := cli_url if has_url else e2e_cfg.url
		cli_url_tpl_r := has_url && (cli_url == "auto" || strings.contains(cli_url, "{port}"))
		dev_srv_r: ^bproc.Dev_Server
		if len(e2e_cfg.start_command) > 0 && (!has_url || cli_url_tpl_r) {
			ds, detail, ds_err := bproc.dev_server_start(
				bproc.Dev_Server_Options{
					url                = eff_url_r,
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
				msg := detail if len(detail) > 0 else "error: failed to start E2E dev server for --replay"
				_emit_chaos_cli_error(io_ctx, json_mode, "X9477", msg, allocator)
				delete(detail, allocator)
				return .Usage_Or_Config
			}
			delete(detail, allocator)
			dev_srv_r = ds
		}
		defer if dev_srv_r != nil {
			bproc.dev_server_stop(dev_srv_r)
		}

		eff_headed_r := flag_headed if (flag_headed || flag_headless) else !e2e_cfg.headless
		eff_no_sandbox_r := cli_no_sandbox if has_no_sandbox else e2e_cfg.no_sandbox
		eff_vp_r := cli_viewport if has_viewport else e2e_cfg.viewport
		vw_r, vh_r := 1280, 720
		if len(eff_vp_r) > 0 {
			if pw, ph, _, _, pok := driver.parse_viewport_preset(eff_vp_r); pok {
				vw_r, vh_r = pw, ph
			}
		}

		replay_base := dev_srv_r.url if dev_srv_r != nil else (cli_url if has_url else "")
		replay_opts := _apply_chaos_config_to_options(
			chaos.Chaos_Options{
				seed                  = cli_seed,
				has_seed              = has_seed,
				workspace_root        = cfg.project_root,
				cache_dir             = cache_rel,
				base_url_override     = replay_base,
				browser_opts          = bproc.Chrome_Options{
					browser_path       = browser_bin_r,
					extra_args         = merged_chrome_args,
					sandbox            = _map_no_sandbox_to_proc_mode(eff_no_sandbox_r),
					startup_timeout_ms = e2e_cfg.launch_timeout_ms,
					viewport_width     = vw_r,
					viewport_height    = vh_r,
					headed             = eff_headed_r,
				},
				default_timeout_ms    = cli_timeout_ms if has_timeout else e2e_cfg.action_timeout_ms,
				navigation_timeout_ms = cli_timeout_ms if has_timeout else e2e_cfg.navigation_timeout_ms,
				expect_timeout_ms     = cli_timeout_ms if has_timeout else e2e_cfg.expect_timeout_ms,
				testid_attr           = e2e_cfg.testid_attr,
				ignore_console_errors = e2e_cfg.ignore_console_errors,
				ignore_network_urls   = e2e_cfg.ignore_network_urls,
			},
			e2e_cfg.chaos,
			has_disk_cfg,
			has_cli_chaos_profiles,
			chaos_profiles,
			false,
			0,
			e2e_cfg.chaos.ignore_selectors,
		)
		replay_res, _ := chaos.replay_repro(
			repro_path,
			replay_opts,
			start_dir,
			allocator,
		)
		defer chaos.chaos_result_destroy(&replay_res)

		rep := chaos.format_chaos_report_jsonl(&replay_res, allocator) if json_mode else chaos.format_chaos_report_text(&replay_res, allocator)
		werr := _write_str(io_ctx.stdout, rep)
		delete(rep, allocator)
		if werr != .None {
			return .IO_Error
		}
		if len(replay_res.error_code) > 0 {
			return .Usage_Or_Config if replay_res.error_code == chaos.DIAG_X_CHAOS_REPRO_NOT_FOUND else .Diag_Error
		}
		return .Ok if replay_res.passed else .Diag_Error
	}

	// 1. Load and validate all scenarios BEFORE launching dev server or Chrome (fail-fast).
	scenarios, sc_err := make([dynamic]runner.Scenario, 0, 8, allocator)
	if sc_err != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	defer {
		for &sc in scenarios {
			runner.scenario_destroy(&sc)
		}
		delete(scenarios)
	}

	if has_steps {
		sc, msg, perr := runner.parse_scenario_json(cli_steps, allocator)
		if perr != .None {
			if len(msg) > 0 {
				_emit_e2e_error(io_ctx, json_mode, _extract_e2e_diag_code(msg, runner.DIAG_X_DSL_PARSE), msg)
				delete(msg, allocator)
			} else {
				_emit_e2e_error(io_ctx, json_mode, runner.DIAG_X_DSL_PARSE, "error: invalid '--steps' JSON")
			}
			return .Usage_Or_Config
		}
		delete(msg, allocator)
		if _, a_err := append(&scenarios, sc); a_err != .None {
			runner.scenario_destroy(&sc)
			_emit_e2e_error(io_ctx, json_mode, driver.DIAG_X_ALLOC_FAILED, "error: out of memory")
			return .IO_Error
		}
	} else {
		scenario_files, sf_err := make([dynamic]string, 0, 16, allocator)
		if sf_err != .None {
			_emit_e2e_error(io_ctx, json_mode, driver.DIAG_X_ALLOC_FAILED, "error: out of memory")
			return .IO_Error
		}
		defer {
			for f in scenario_files {
				delete(f, allocator)
			}
			delete(scenario_files)
		}

		if len(pos_paths) > 0 {
			if code := _collect_e2e_explicit_paths(pos_paths[:], start_dir, &scenario_files, json_mode, io_ctx, allocator); code != .Ok {
				return code
			}
		} else {
			if code := _discover_e2e_dir_scenarios(&cfg, e2e_cwd, &scenario_files, json_mode, io_ctx, allocator); code != .Ok {
				return code
			}
		}

		if len(scenario_files) == 0 {
			_emit_e2e_error(io_ctx, json_mode, runner.DIAG_X_DSL_VALIDATION, "error: no E2E scenario files (*.e2e.toml) found")
			return .Usage_Or_Config
		}

		for path in scenario_files {
			sc, msg, lerr := runner.load_scenario_file(path, allocator)
			if lerr != .None {
				if len(msg) > 0 {
					full_msg := fmt.aprintf("%s: %s", path, msg, allocator = allocator)
					_emit_e2e_error(io_ctx, json_mode, _extract_e2e_diag_code(msg, runner.DIAG_X_DSL_PARSE), full_msg)
					delete(full_msg, allocator)
					delete(msg, allocator)
				} else {
					full_msg := fmt.aprintf("error: failed to load scenario '%s'", path, allocator = allocator)
					_emit_e2e_error(io_ctx, json_mode, runner.DIAG_X_DSL_PARSE, full_msg)
					delete(full_msg, allocator)
				}
				return .Usage_Or_Config
			}
			delete(msg, allocator)
			if len(sc.name) == 0 {
				sc.name, _ = strings.clone(os.base(path), allocator)
			}
			if _, a_err := append(&scenarios, sc); a_err != .None {
				runner.scenario_destroy(&sc)
				_emit_e2e_error(io_ctx, json_mode, driver.DIAG_X_ALLOC_FAILED, "error: out of memory")
				return .IO_Error
			}
		}
	}

	// Apply effective viewport & optional --video wrapping to every scenario.
	eff_viewport := cli_viewport if has_viewport else e2e_cfg.viewport
	vw, vh := 1280, 720
	if len(eff_viewport) > 0 {
		if pw, ph, _, _, pok := driver.parse_viewport_preset(eff_viewport); pok {
			vw = pw
			vh = ph
		}
	}

	for &sc in scenarios {
		if has_viewport || len(sc.viewport) == 0 {
			delete(sc.viewport, sc.allocator)
			sc.viewport, _ = strings.clone(eff_viewport, sc.allocator)
		}
		if flag_video {
			if !_wrap_scenario_with_video(&sc) {
				_emit_e2e_error(io_ctx, json_mode, driver.DIAG_X_ALLOC_FAILED, "error: out of memory")
				return .IO_Error
			}
		}
	}

	// 2. Pre-discover Chrome/Chromium BEFORE starting any dev server so X9451 exits 2 immediately.
	disc, derr := bproc.discover_browser(
		bproc.Discover_Options{
			cli_browser    = cli_browser,
			config_browser = e2e_cfg.browser,
		},
		allocator,
	)
	if derr != .None {
		err_msg := disc.error_msg if len(disc.error_msg) > 0 else "E[X9451] browser_not_found hint=\"install Chromium/Chrome or set --browser / MIMIR_BROWSER\""
		_emit_e2e_error(io_ctx, json_mode, bproc.DIAG_X_BROWSER_NOT_FOUND, err_msg)
		bproc.discover_result_destroy(&disc)
		return .Usage_Or_Config
	}
	browser_bin, bb_err := strings.clone(disc.path, allocator)
	bproc.discover_result_destroy(&disc)
	if bb_err != .None {
		_emit_e2e_error(io_ctx, json_mode, driver.DIAG_X_ALLOC_FAILED, "error: out of memory")
		return .IO_Error
	}
	defer delete(browser_bin, allocator)

	// 3. Managed dev-server lifecycle:
	//    - Concrete `--url <url>` (neither `"auto"` nor containing `"{port}"`) ALWAYS targets that
	//      external URL directly without spawning `start_command`.
	//    - Template `--url auto` / `--url http://127.0.0.1:{port}` or omitted `--url` spawns `start_command`.
	eff_url := cli_url if has_url else e2e_cfg.url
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
			if json_mode {
				err_msg := fmt.aprintf(
					"dev server failed to start for '%s'%s%s",
					eff_url,
					": " if len(detail) > 0 else "",
					detail,
					allocator = allocator,
				)
				_emit_e2e_error(io_ctx, true, "X9477", err_msg)
				delete(err_msg, allocator)
			} else {
				_write_err_line(io_ctx.stderr, "error: dev server failed to start for '", eff_url, "'")
				if len(detail) > 0 {
					_write_err_line(io_ctx.stderr, detail)
				}
			}
			delete(detail, allocator)
			return .Usage_Or_Config
		}
		delete(detail, allocator)
		dev_srv = ds
	}
	defer if dev_srv != nil {
		bproc.dev_server_stop(dev_srv)
	}

	// Fail fast BEFORE launching Chrome on any unresolved `"auto"` / `"{port}"` template URL.
	resolved_base_url := dev_srv.url if dev_srv != nil else eff_url
	base_is_unresolved := resolved_base_url == "auto" || strings.contains(resolved_base_url, "{port}")
	if dev_srv == nil {
		if has_url && base_is_unresolved {
			msg := fmt.aprintf(
				"error: '--url %s' requires [test.e2e].start_command to allocate/detect a live server URL",
				resolved_base_url,
				allocator = allocator,
			)
			_emit_e2e_error(io_ctx, json_mode, runner.DIAG_X_DSL_VALIDATION, msg)
			delete(msg, allocator)
			return .Usage_Or_Config
		}
		for sc in scenarios {
			sc_has_port := strings.contains(sc.base_url, "{port}")
			sc_is_auto := sc.base_url == "auto"
			sc_needs_base := len(sc.base_url) == 0 || sc_is_auto
			if sc_has_port {
				msg := fmt.aprintf(
					"error: scenario '%s' base_url='%s' requires [test.e2e].start_command to resolve '{port}'",
					sc.name,
					sc.base_url,
					allocator = allocator,
				)
				_emit_e2e_error(io_ctx, json_mode, runner.DIAG_X_DSL_VALIDATION, msg)
				delete(msg, allocator)
				return .Usage_Or_Config
			}
			if (base_is_unresolved && sc_needs_base) || (sc_is_auto && len(resolved_base_url) == 0) {
				unresolved := resolved_base_url if len(resolved_base_url) > 0 else sc.base_url
				msg := fmt.aprintf(
					"error: [test.e2e].url='%s' requires [test.e2e].start_command or explicit '--url <url>'",
					unresolved,
					allocator = allocator,
				)
				_emit_e2e_error(io_ctx, json_mode, runner.DIAG_X_DSL_VALIDATION, msg)
				delete(msg, allocator)
				return .Usage_Or_Config
			}
		}
	}

	// Fail closed when reusing a static external URL whose body fails `ready_contains`.
	if dev_srv == nil && !has_url && e2e_cfg.reuse_existing_server && len(e2e_cfg.ready_contains) > 0 &&
	   len(eff_url) > 0 && !base_is_unresolved {
		_, probe_status, body_mismatch := bproc.probe_dev_server_ready(
			eff_url,
			e2e_cfg.ready_path,
			2000,
			allocator,
			e2e_cfg.ready_contains,
		)
		if probe_status >= 200 && probe_status <= 399 && body_mismatch {
			msg := fmt.aprintf(
				"error: existing server at '%s%s' returned HTTP %d but body did not contain ready_contains=%q; refusing to reuse wrong server (pass --url <url> to target a specific server)",
				eff_url,
				e2e_cfg.ready_path,
				probe_status,
				e2e_cfg.ready_contains,
				allocator = allocator,
			)
			_emit_e2e_error(io_ctx, json_mode, "X9477", msg)
			delete(msg, allocator)
			return .Usage_Or_Config
		}
	}

	// 4. Launch ONE shared Chrome process on the supervising main thread (each scenario runs in an isolated BrowserContext).
	eff_headed := flag_headed if (flag_headed || flag_headless) else !e2e_cfg.headless
	eff_no_sandbox := cli_no_sandbox if has_no_sandbox else e2e_cfg.no_sandbox

	chrome_opts := bproc.Chrome_Options{
		browser_path       = browser_bin,
		extra_args         = merged_chrome_args,
		sandbox            = _map_no_sandbox_to_proc_mode(eff_no_sandbox),
		startup_timeout_ms = e2e_cfg.launch_timeout_ms,
		viewport_width     = vw,
		viewport_height    = vh,
		headed             = eff_headed,
	}

	br, launch_detail, b_err := driver.browser_launch(chrome_opts, allocator)
	if b_err != .None {
		code_s := driver.driver_error_code(b_err)
		msg := fmt.aprintf("E[%s] failed to launch Chrome: %s", code_s, launch_detail, allocator = allocator)
		_emit_e2e_error(io_ctx, json_mode, code_s, msg)
		delete(msg, allocator)
		delete(launch_detail, allocator)
		return .Usage_Or_Config if b_err == .Browser_Not_Found else .Diag_Error
	}
	delete(launch_detail, allocator)
	defer driver.browser_close(br)

	// 5. Execute scenarios sequentially against shared Chrome (each in its own isolated BrowserContext).
	eff_fail_console := false if flag_no_fail_console else (flag_fail_console || e2e_cfg.fail_on_console_error)
	eff_fail_network := flag_fail_network || e2e_cfg.fail_on_network_error
	eff_screenshot_on_failure := !flag_no_screenshot && e2e_cfg.screenshot_on_failure

	passed_count := 0
	failed_count := 0

	for &sc, sc_idx in scenarios {
		if flag_no_fail_console {
			sc.fail_on_console_error = false
		}

		// P0-9: In shared-Chrome mode, check liveness before each scenario i > 0 and relaunch once if dead!
		if sc_idx > 0 {
			chrome_dead := br == nil ||
				br.cdp == nil ||
				sync.atomic_load_explicit(&br.cdp.closed, .Acquire) ||
				(br.chrome != nil && bproc.try_wait(&br.chrome.child))
			if chrome_dead {
				driver.browser_close(br)
				br = nil
				relaunched, rel_detail, rel_err := driver.browser_launch(chrome_opts, allocator)
				if rel_err != .None {
					code_s := driver.driver_error_code(rel_err)
					msg := fmt.aprintf("E[%s] shared Chrome exited and relaunch failed: %s", code_s, rel_detail, allocator = allocator)
					_emit_e2e_error(io_ctx, json_mode, code_s, msg)
					delete(msg, allocator)
					delete(rel_detail, allocator)
					return .Usage_Or_Config if rel_err == .Browser_Not_Found else .Diag_Error
				}
				delete(rel_detail, allocator)
				br = relaunched
			}
		}

		// P0-8 & P0-11: Preserve scenario-level base_url and timeout_ms over mimir.toml defaults,
		// while CLI --url / --timeout-ms always take top precedence, and never overwrite dev_srv.url!
		sc_base_url := resolved_base_url
		sc_base_url_owned := false
		if has_url {
			sc_base_url = dev_srv.url if dev_srv != nil else cli_url
		} else if len(sc.base_url) > 0 && sc.base_url != "auto" {
			if dev_srv != nil && dev_srv.port > 0 && strings.contains(sc.base_url, "{port}") {
				port_s := fmt.aprintf("%d", dev_srv.port, allocator = allocator)
				expanded, was_alloc := strings.replace_all(sc.base_url, "{port}", port_s, allocator)
				delete(port_s, allocator)
				sc_base_url = expanded
				sc_base_url_owned = was_alloc
			} else {
				sc_base_url = sc.base_url
			}
		}
		defer if sc_base_url_owned {
			delete(sc_base_url, allocator)
		}
		sc_action_to := cli_timeout_ms if has_timeout else (sc.timeout_ms if sc.timeout_ms > 0 else e2e_cfg.action_timeout_ms)
		sc_expect_to := cli_timeout_ms if has_timeout else (sc.timeout_ms if sc.timeout_ms > 0 else e2e_cfg.expect_timeout_ms)
		sc_nav_to := cli_timeout_ms if has_timeout else (sc.timeout_ms if sc.timeout_ms > 0 else e2e_cfg.navigation_timeout_ms)

		cache_rel := cfg.workspace.cache_dir if len(cfg.workspace.cache_dir) > 0 else config.DEFAULT_WORKSPACE_CACHE_DIR

		if flag_chaos {
			sc_ephemeral_base := _is_chaos_base_url_ephemeral(
				dev_srv != nil,
				dev_srv.ephemeral_port if dev_srv != nil else false,
				has_url,
				cli_url_is_template,
				sc.base_url,
				eff_url,
				e2e_cfg.start_command,
			)
			sc_chaos_opts := _apply_chaos_config_to_options(
				chaos.Chaos_Options{
					seed                  = cli_seed,
					has_seed              = has_seed,
					no_shrink             = flag_no_shrink,
					workspace_root        = cfg.project_root,
					cache_dir             = cache_rel,
					base_url_override     = sc_base_url,
					ephemeral_base_url    = sc_ephemeral_base,
					existing_browser      = br,
					default_timeout_ms    = sc_action_to,
					navigation_timeout_ms = sc_nav_to,
					expect_timeout_ms     = sc_expect_to,
					testid_attr           = e2e_cfg.testid_attr,
					viewport              = sc.viewport,
					ignore_console_errors = e2e_cfg.ignore_console_errors,
					ignore_network_urls   = e2e_cfg.ignore_network_urls,
				},
				e2e_cfg.chaos,
				has_disk_cfg,
				has_cli_chaos_profiles,
				chaos_profiles,
				false,
				0,
				e2e_cfg.chaos.ignore_selectors,
			)
			cr := chaos.run_scenario_chaos(&sc, sc_chaos_opts, allocator)
			defer chaos.chaos_result_destroy(&cr)

			if cr.passed && len(cr.error_code) == 0 {
				passed_count += 1
			} else {
				failed_count += 1
			}

			crep := chaos.format_chaos_report_jsonl(&cr, allocator) if json_mode else chaos.format_chaos_report_text(&cr, allocator)
			werr := _write_str(io_ctx.stdout, crep)
			delete(crep, allocator)
			if werr != .None {
				return .IO_Error
			}
			continue
		}

		rr, rerr := runner.run_scenario(
			&sc,
			runner.Run_Options{
				workspace_root                = cfg.project_root,
				cache_dir                     = cache_rel,
				base_url_override             = sc_base_url,
				existing_browser              = br,
				default_timeout_ms            = sc_action_to,
				navigation_timeout_ms         = sc_nav_to,
				expect_timeout_ms             = sc_expect_to,
				testid_attr                   = e2e_cfg.testid_attr,
				max_runs                      = e2e_cfg.max_runs,
				fail_on_console_error         = eff_fail_console,
				fail_on_network_error         = eff_fail_network,
				ignore_console_errors         = e2e_cfg.ignore_console_errors,
				ignore_network_urls           = e2e_cfg.ignore_network_urls,
				disable_screenshot_on_failure = !eff_screenshot_on_failure,
			},
			allocator,
		)
		defer runner.run_result_destroy(&rr)

		if rerr == .None && rr.passed {
			passed_count += 1
		} else {
			failed_count += 1
		}

		// Never emit a silent empty `FAIL scenario="" steps=0/0` summary when `run_scenario` failed pre-execution.
		if rerr != .None && len(rr.scenario_name) == 0 && len(rr.steps) == 0 {
			sc_label := sc.name if len(sc.name) > 0 else "unnamed"
			err_code := runner.DIAG_X_DSL_VALIDATION
			#partial switch rerr {
			case .Path_Escape:
				err_code = driver.DIAG_X_PATH_ESCAPE
			case .IO_Error:
				err_code = driver.DIAG_X_IO_ERROR
			case .Alloc_Failed:
				err_code = driver.DIAG_X_ALLOC_FAILED
			case .Browser_Failed:
				err_code = runner.DIAG_X_BROWSER_LAUNCH
			}
			msg := fmt.aprintf(
				"error: E[%s] scenario '%s' failed before execution (%v)",
				err_code,
				sc_label,
				rerr,
				allocator = allocator,
			)
			_emit_e2e_error(io_ctx, json_mode, err_code, msg)
			delete(msg, allocator)
			continue
		}

		report := runner.format_report_jsonl(&rr, allocator) if json_mode else runner.format_report_text(&rr, allocator)
		write_err := _write_str(io_ctx.stdout, report)
		delete(report, allocator)
		if write_err != .None {
			return .IO_Error
		}
	}

	if len(scenarios) > 1 {
		if json_mode {
			line := fmt.aprintf(
				`{{"type":"e2e_summary","passed":%s,"scenarios_passed":%d,"scenarios_failed":%d,"scenarios_total":%d}}` + "\n",
				"true" if failed_count == 0 else "false",
				passed_count,
				failed_count,
				len(scenarios),
				allocator = allocator,
			)
			defer delete(line, allocator)
			if _write_str(io_ctx.stdout, line) != .None {
				return .IO_Error
			}
		} else {
			status_str := "pass" if failed_count == 0 else "fail"
			line := fmt.aprintf(
				"e2e: %s scenarios=%d/%d\n",
				status_str,
				passed_count,
				len(scenarios),
				allocator = allocator,
			)
			defer delete(line, allocator)
			if _write_str(io_ctx.stdout, line) != .None {
				return .IO_Error
			}
		}
	}

	return .Ok if failed_count == 0 else .Diag_Error
}

// =============================================================================
// Scenario Discovery & Helpers
// =============================================================================

@(private = "file", require_results)
_write_test_e2e_help :: proc(io_ctx: Run_IO) -> Exit_Code {
	err := _write_str(
		io_ctx.stdout,
		"usage: mimir test e2e [files/dirs...] [flags]\n" +
		"Run declarative .e2e.toml E2E scenarios (or inline --steps JSON) via native Chrome-CDP.\n" +
		"flags:\n" +
		"  --url <url>                  Override base URL\n" +
		"  --steps <json>               Run inline JSON step array or scenario object\n" +
		"  --browser <path>             Explicit Chrome/Chromium binary path\n" +
		"  --chrome-arg <flag>          Extra Chrome CLI flag (repeatable; e.g. --use-gl=angle)\n" +
		"  --headed                     Run Chrome with visible window\n" +
		"  --headless                   Run Chrome headless (default)\n" +
		"  --viewport <preset|WxH>      desktop|laptop|tablet|mobile or WxH (default: 1280x720)\n" +
		"  --video                      Record screencast (MP4 via ffmpeg or JPEG frames)\n" +
		"  --timeout-ms <N>             Default step/action timeout in ms\n" +
		"  --fail-on-console-error      Fail scenario on console.error or uncaught pageerror\n" +
		"  --no-fail-on-console-error   Do not fail scenario on console.error or uncaught pageerror\n" +
		"  --fail-on-network-error      Fail scenario on failed or 4xx/5xx HTTP responses\n" +
		"  --no-screenshot-on-failure   Disable failure screenshot artifact capture\n" +
		"  --chaos [profiles]           Run UI chaos profiles (double-click,network-race,network-503,interrupt,input-edge,all)\n" +
		"  --seed <u64|0x...>           Deterministic PRNG seed for --chaos\n" +
		"  --replay <seed|file>         Replay a saved .e2e.toml chaos repro\n" +
		"  --no-shrink                  Skip ddmin shrinking on chaos failure\n" +
		"  --no-sandbox <mode>          Chrome sandbox policy: auto|always|never\n" +
		"  --config <path>              Explicit path to mimir.toml\n" +
		"  --json                       Output strict RFC 8259 JSONL\n" +
		"  -h, --help                   Show help\n",
	)
	return .IO_Error if err != .None else .Ok
}

@(private = "file", require_results)
_is_e2e_scenario_filename :: proc(name: string) -> bool {
	return strings.has_suffix(name, ".e2e.toml")
}

@(private = "file", require_results)
_collect_e2e_explicit_paths :: proc(
	raw_paths: []string,
	start_dir: string,
	out_files: ^[dynamic]string,
	json_mode: bool,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	seen, s_err := make(map[string]struct{}, 16, allocator)
	if s_err != .None {
		_emit_e2e_error(io_ctx, json_mode, driver.DIAG_X_ALLOC_FAILED, "error: out of memory")
		return .IO_Error
	}
	defer delete(seen)

	for raw in raw_paths {
		resolved, owned, ok := _resolve_path_from_dir(start_dir, raw, allocator)
		if !ok {
			msg := fmt.aprintf("error: failed to resolve path '%s'", raw, allocator = allocator)
			_emit_e2e_error(io_ctx, json_mode, driver.DIAG_X_IO_ERROR, msg)
			delete(msg, allocator)
			return .IO_Error
		}
		defer if owned {
			delete(resolved, allocator)
		}
		if !os.exists(resolved) {
			msg := fmt.aprintf("error: E2E path not found: '%s'", raw, allocator = allocator)
			_emit_e2e_error(io_ctx, json_mode, runner.DIAG_X_DSL_PARSE, msg)
			delete(msg, allocator)
			return .Usage_Or_Config
		}
		canon := resolved
		owns_canon := false
		if abs_p, aerr := os.get_absolute_path(resolved, allocator); aerr == nil && len(abs_p) > 0 {
			canon = abs_p
			owns_canon = true
		} else if cl_p, cerr := filepath.clean(resolved, allocator); cerr == .None && len(cl_p) > 0 {
			canon = cl_p
			owns_canon = true
		}
		defer if owns_canon {
			delete(canon, allocator)
		}
		if os.is_directory(canon) {
			if !_walk_e2e_dir(canon, canon, nil, &seen, out_files, allocator) {
				msg := fmt.aprintf("error: failed to scan E2E directory '%s'", raw, allocator = allocator)
				_emit_e2e_error(io_ctx, json_mode, driver.DIAG_X_IO_ERROR, msg)
				delete(msg, allocator)
				return .IO_Error
			}
		} else {
			if _, dup := seen[canon]; !dup {
				cloned, cerr := strings.clone(canon, allocator)
				if cerr != .None {
					_emit_e2e_error(io_ctx, json_mode, driver.DIAG_X_ALLOC_FAILED, "error: out of memory")
					return .IO_Error
				}
				seen[cloned] = {}
				if _, a_err := append(out_files, cloned); a_err != .None {
					delete(cloned, allocator)
					_emit_e2e_error(io_ctx, json_mode, driver.DIAG_X_ALLOC_FAILED, "error: out of memory")
					return .IO_Error
				}
			}
		}
	}

	if len(out_files^) > 1 {
		slice.sort(out_files^[:])
	}
	return .Ok
}

// Resolve `[test.e2e].cwd` strictly inside `cfg.project_root`.
// When `cfg.test.e2e.cwd` is empty, preserves `cfg.project_root` verbatim so existing
// commands (e.g. `pnpm --dir apps/web ...`) keep exact compatibility.
@(private = "package", require_results)
_resolve_e2e_dev_server_cwd :: proc(
	cfg: ^config.Config,
	allocator: mem.Allocator,
) -> (
	cwd: string,
	owned: bool,
	err_msg: string,
	ok: bool,
) {
	if len(cfg.test.e2e.cwd) == 0 {
		return cfg.project_root, false, "", true
	}
	canon_cwd, confined := workspace.confine_subdir_in_root(cfg.project_root, cfg.test.e2e.cwd, allocator)
	if !confined {
		msg := fmt.aprintf(
			"E[X9114] invalid [test.e2e].cwd '%s': must resolve to an existing directory strictly inside project root",
			cfg.test.e2e.cwd,
			allocator = allocator,
		)
		return "", false, msg, false
	}
	return canon_cwd, true, "", true
}

// Resolve the scenario directory for auto-discovery:
// - Existing `<project_root>/<dir>` or any explicit non-default `dir` is kept 100% literal.
// - When `dir == "tests/e2e"` (default) and `<project_root>/tests/e2e` does not exist:
//   1. If `[test.e2e].cwd` is set and `<e2e_cwd>/tests/e2e` exists inside `project_root`, use it.
//   2. Else if `<project_root>/package.json` does not exist and workspace discovery finds a single
//      JS package root `<pkg_root>` containing `tests/e2e`, use `<pkg_root>/tests/e2e`.
@(private = "package", require_results)
_resolve_e2e_scenario_dir :: proc(
	cfg: ^config.Config,
	e2e_cwd: string,
	allocator: mem.Allocator,
) -> (
	dir_path: string,
	owned: bool,
	ok: bool,
) {
	rel_dir := cfg.test.e2e.dir
	resolved, res_owned, res_ok := _resolve_path_from_dir(cfg.project_root, rel_dir, allocator)
	if !res_ok {
		return "", false, false
	}
	if os.is_directory(resolved) || rel_dir != config.DEFAULT_TEST_E2E_DIR {
		return resolved, res_owned, true
	}

	if len(cfg.test.e2e.cwd) > 0 && len(e2e_cwd) > 0 {
		if cand, jerr := os.join_path({e2e_cwd, config.DEFAULT_TEST_E2E_DIR}, allocator); jerr == .None {
			canon_cand, confined := workspace.confine_subdir_in_root(cfg.project_root, cand, allocator)
			delete(cand, allocator)
			if confined {
				if res_owned {
					delete(resolved, allocator)
				}
				return canon_cand, true, true
			}
		}
	}

	has_root_pkg := false
	if root_pkg, rerr := os.join_path({cfg.project_root, "package.json"}, allocator); rerr == .None {
		has_root_pkg = os.exists(root_pkg)
		delete(root_pkg, allocator)
	}
	if !has_root_pkg {
		pkgs, pkgs_ok := workspace.discover_workspace_package_roots(
			cfg.project_root,
			cfg.workspace.include,
			cfg.workspace.ignore,
			cfg.workspace.respect_gitignore,
			allocator,
		)
		if pkgs_ok {
			defer {
				for p in pkgs {
					delete(p, allocator)
				}
				delete(pkgs, allocator)
			}
			if len(pkgs) == 1 {
				if cand, jerr := os.join_path({pkgs[0], config.DEFAULT_TEST_E2E_DIR}, allocator); jerr == .None {
					canon_cand, confined := workspace.confine_subdir_in_root(cfg.project_root, cand, allocator)
					delete(cand, allocator)
					if confined {
						if res_owned {
							delete(resolved, allocator)
						}
						return canon_cand, true, true
					}
				}
			}
		}
	}

	return resolved, res_owned, true
}

@(private = "file", require_results)
_discover_e2e_dir_scenarios :: proc(
	cfg: ^config.Config,
	e2e_cwd: string,
	out_files: ^[dynamic]string,
	json_mode: bool,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	rel_dir := cfg.test.e2e.dir
	patterns := cfg.test.e2e.pattern
	dir_path, owned, ok := _resolve_e2e_scenario_dir(cfg, e2e_cwd, allocator)
	if !ok {
		msg := fmt.aprintf("error: failed to resolve E2E directory '%s'", rel_dir, allocator = allocator)
		_emit_e2e_error(io_ctx, json_mode, driver.DIAG_X_IO_ERROR, msg)
		delete(msg, allocator)
		return .IO_Error
	}
	defer if owned {
		delete(dir_path, allocator)
	}

	if !os.is_directory(dir_path) {
		msg := fmt.aprintf("error: E2E scenario directory not found: '%s' (pass scenario paths or '--steps <json>')", rel_dir, allocator = allocator)
		_emit_e2e_error(io_ctx, json_mode, runner.DIAG_X_DSL_VALIDATION, msg)
		delete(msg, allocator)
		return .Usage_Or_Config
	}

	glob_set, g_ok := workspace.glob_set_init(patterns, allocator)
	if !g_ok {
		_emit_e2e_error(io_ctx, json_mode, runner.DIAG_X_DSL_VALIDATION, "error: invalid [test.e2e].pattern glob")
		return .Usage_Or_Config
	}
	defer workspace.glob_set_destroy(&glob_set)

	seen, s_err := make(map[string]struct{}, 16, allocator)
	if s_err != .None {
		_emit_e2e_error(io_ctx, json_mode, driver.DIAG_X_ALLOC_FAILED, "error: out of memory")
		return .IO_Error
	}
	defer delete(seen)

	if !_walk_e2e_dir(dir_path, dir_path, &glob_set, &seen, out_files, allocator) {
		msg := fmt.aprintf("error: failed to scan E2E directory '%s'", rel_dir, allocator = allocator)
		_emit_e2e_error(io_ctx, json_mode, driver.DIAG_X_IO_ERROR, msg)
		delete(msg, allocator)
		return .IO_Error
	}
	if len(out_files^) > 1 {
		slice.sort(out_files^[:])
	}
	return .Ok
}

MAX_E2E_WALK_DEPTH :: 64
MAX_E2E_FILES :: 10_000

@(private = "file", require_results)
_walk_e2e_dir :: proc(
	base_dir: string,
	cur_dir: string,
	glob_set: ^workspace.Glob_Set,
	seen: ^map[string]struct{},
	out_files: ^[dynamic]string,
	allocator: mem.Allocator,
	depth: int = 0,
) -> bool {
	if depth > MAX_E2E_WALK_DEPTH || len(out_files^) >= MAX_E2E_FILES {
		return true
	}
	entries, err := os.read_all_directory_by_path(cur_dir, allocator)
	if err != nil {
		return false
	}
	defer os.file_info_slice_delete(entries, allocator)

	for fi in entries {
		if len(out_files^) >= MAX_E2E_FILES {
			break
		}
		if len(fi.name) == 0 || fi.name == "." || fi.name == ".." {
			continue
		}
		if fi.type == .Directory {
			if fi.name == "node_modules" || fi.name == ".git" || fi.name == ".mimir" {
				continue
			}
			if depth + 1 > MAX_E2E_WALK_DEPTH {
				continue
			}
			child, jerr := os.join_path({cur_dir, fi.name}, allocator)
			if jerr != .None {
				return false
			}
			ok := _walk_e2e_dir(base_dir, child, glob_set, seen, out_files, allocator, depth + 1)
			delete(child, allocator)
			if !ok {
				return false
			}
			continue
		}
		if fi.type != .Regular {
			continue
		}
		full, jerr := os.join_path({cur_dir, fi.name}, allocator)
		if jerr != .None {
			return false
		}
		matched := false
		if glob_set != nil {
			rel := full
			if len(base_dir) > 0 && strings.has_prefix(full, base_dir) {
				rest := full[len(base_dir):]
				for len(rest) > 0 && (rest[0] == '/' || rest[0] == '\\') {
					rest = rest[1:]
				}
				rel = rest
			}
			matched = workspace.glob_set_matches(glob_set, rel, false)
		} else {
			matched = _is_e2e_scenario_filename(fi.name)
		}
		if !matched {
			delete(full, allocator)
			continue
		}
		if _, dup := seen[full]; dup {
			delete(full, allocator)
			continue
		}
		seen[full] = {}
		if _, a_err := append(out_files, full); a_err != .None {
			delete(full, allocator)
			return false
		}
	}
	return true
}

@(private = "package", require_results)
_wrap_scenario_with_video :: proc(sc: ^runner.Scenario) -> bool {
	if sc == nil || sc.allocator.procedure == nil {
		return false
	}
	// P1-2: Do not double-wrap scenarios that already contain an explicit record_start step!
	for st in sc.steps {
		if st.kind == .Record_Start {
			return true
		}
	}
	a := sc.allocator
	new_steps, err := make([]runner.Step, len(sc.steps) + 2, a)
	if err != .None {
		return false
	}
	start_raw, e1 := strings.clone("record_start", a)
	stop_raw, e2 := strings.clone("record_stop", a)
	if e1 != .None || e2 != .None {
		delete(start_raw, a)
		delete(stop_raw, a)
		delete(new_steps, a)
		return false
	}
	new_steps[0] = runner.Step{
		kind       = .Record_Start,
		index      = 0,
		action_raw = start_raw,
	}
	for i in 0 ..< len(sc.steps) {
		new_steps[i + 1] = sc.steps[i]
		new_steps[i + 1].index = i + 1
	}
	new_steps[len(sc.steps) + 1] = runner.Step{
		kind       = .Record_Stop,
		index      = len(sc.steps) + 1,
		action_raw = stop_raw,
	}
	delete(sc.steps, a)
	sc.steps = new_steps
	return true
}

@(private = "package", require_results)
_is_chaos_base_url_ephemeral :: proc(
	has_dev_srv: bool,
	dev_srv_ephemeral: bool,
	has_cli_url: bool,
	cli_url_is_template: bool,
	scenario_base_url: string,
	eff_url: string,
	start_command: []string,
) -> bool {
	if !has_dev_srv {
		return false
	}
	cmd_has_port := false
	for arg in start_command {
		if strings.contains(arg, "{port}") {
			cmd_has_port = true
			break
		}
	}
	if has_cli_url {
		return cli_url_is_template || dev_srv_ephemeral || cmd_has_port
	}
	if len(scenario_base_url) > 0 && scenario_base_url != "auto" {
		return strings.contains(scenario_base_url, "{port}")
	}
	return dev_srv_ephemeral || cmd_has_port || eff_url == "auto" || strings.contains(eff_url, "{port}")
}
