#+vet explicit-allocators
package mimir_cli

import "core:fmt"
import "core:mem"
import "core:strconv"
import "core:strings"
import chaos "mimir_browser:chaos"
import driver "mimir_browser:driver"
import bproc "mimir_browser:proc"
import runner "mimir_browser:runner"
import config "../config"

// Parse a human duration flag (e.g. "30s", "500ms", "2m", or bare integer seconds) into milliseconds.
@(private = "file", require_results)
_parse_chaos_duration_ms :: proc(raw: string) -> (int, bool) {
	s := strings.trim_space(raw)
	if len(s) == 0 {
		return 0, false
	}
	if strings.has_suffix(s, "ms") {
		n, ok := strconv.parse_int(s[:len(s) - 2], 10)
		return n, ok && n > 0 && n <= 3_600_000
	}
	if strings.has_suffix(s, "s") {
		n, ok := strconv.parse_int(s[:len(s) - 1], 10)
		return n * 1000, ok && n > 0 && n <= 3600
	}
	if strings.has_suffix(s, "m") {
		n, ok := strconv.parse_int(s[:len(s) - 1], 10)
		return n * 60_000, ok && n > 0 && n <= 60
	}
	n, ok := strconv.parse_int(s, 10)
	return n * 1000, ok && n > 0 && n <= 3600
}

@(private = "package")
_emit_chaos_cli_error :: proc(
	io_ctx: Run_IO,
	json_mode: bool,
	code: string,
	msg: string,
	allocator: mem.Allocator,
) {
	if json_mode {
		line := chaos.format_chaos_error_jsonl(code, msg, allocator)
		_ = _write_str(io_ctx.stdout, line)
		delete(line, allocator)
		return
	}
	_write_err_line(io_ctx.stderr, msg)
}

@(private = "file", require_results)
_write_test_chaos_help :: proc(io_ctx: Run_IO) -> Exit_Code {
	err := _write_str(
		io_ctx.stdout,
		"usage: mimir test chaos [url] [flags]\n" +
		"Run coverage-guided autonomous UI chaos exploration (or --replay a saved repro) via native Chrome-CDP.\n" +
		"flags:\n" +
		"  --url <url>                  Target URL (alias for positional [url])\n" +
		"  --seed <u64|0x...>           Deterministic PRNG seed (default: random, always reported)\n" +
		"  --steps <N>                  Maximum exploration steps (default: 40)\n" +
		"  --time <dur>                 Exploration time budget, e.g. 30s, 1m, 5000ms (default: 30s)\n" +
		"  --profile <csv>              Comma-separated profiles: double-click,network-race,network-503,interrupt,input-edge,all\n" +
		"  --ignore-selector <sel>      CSS selector to skip during exploration (repeatable)\n" +
		"  --replay <seed|file>         Replay a saved .e2e.toml chaos repro\n" +
		"  --no-shrink                  Skip ddmin shrinking on finding\n" +
		"  --viewport <preset|WxH>      desktop|laptop|tablet|mobile or WxH (default: 1280x720)\n" +
		"  --browser <path>             Explicit Chrome/Chromium binary path\n" +
		"  --chrome-arg <flag>          Extra Chrome CLI flag (repeatable; e.g. --use-gl=angle)\n" +
		"  --headed                     Run Chrome with visible window\n" +
		"  --headless                   Run Chrome headless (default)\n" +
		"  --no-sandbox <mode>          Chrome sandbox policy: auto|always|never\n" +
		"  --config <path>              Explicit path to mimir.toml\n" +
		"  --json                       Output strict RFC 8259 JSONL\n" +
		"  -h, --help                   Show help\n",
	)
	return .IO_Error if err != .None else .Ok
}

// =============================================================================
// Shared `[test.e2e.chaos]` Config -> `chaos.Chaos_Options` Mapping Helpers
// =============================================================================

@(private = "package", require_results)
_chaos_profiles_from_config :: proc "contextless" (profiles: []string) -> chaos.Chaos_Profile_Set {
	out: chaos.Chaos_Profile_Set
	for raw in profiles {
		if p, ok := chaos.parse_single_profile(raw); ok {
			out += {p}
		}
	}
	if card(out) == 0 {
		return chaos.DEFAULT_CHAOS_PROFILES
	}
	return out
}

@(private = "package", require_results)
_map_chaos_duplicate_post_policy :: proc "contextless" (raw: string) -> chaos.Duplicate_Post_Policy {
	switch raw {
	case "off":
		return .Off
	case "warn":
		return .Warn
	case "error":
		return .Error
	}
	return .Error
}

@(private = "package", require_results)
_merge_chaos_ignore_selectors :: proc(
	cfg_sels: []string,
	cli_sels: []string,
	allocator: mem.Allocator,
) -> []string {
	total := len(cfg_sels) + len(cli_sels)
	if total == 0 {
		return nil
	}
	out, err := make([dynamic]string, 0, total, allocator)
	if err != .None {
		return nil
	}
	for s in cfg_sels {
		_, _ = append(&out, s)
	}
	for s in cli_sels {
		dup := false
		for existing in out {
			if existing == s {
				dup = true
				break
			}
		}
		if !dup {
			_, _ = append(&out, s)
		}
	}
	return out[:]
}

@(private = "package", require_results)
_resolve_chaos_profiles :: proc "contextless" (
	has_cli_profiles: bool,
	cli_profiles: chaos.Chaos_Profile_Set,
	has_disk_cfg: bool,
	chaos_cfg: config.Test_E2E_Chaos_Config,
) -> chaos.Chaos_Profile_Set {
	if has_cli_profiles {
		return cli_profiles
	}
	if has_disk_cfg {
		return _chaos_profiles_from_config(chaos_cfg.profiles)
	}
	return chaos.DEFAULT_CHAOS_PROFILES
}

@(private = "package", require_results)
_apply_chaos_config_to_options :: proc "contextless" (
	base: chaos.Chaos_Options,
	chaos_cfg: config.Test_E2E_Chaos_Config,
	has_disk_cfg: bool,
	has_cli_profiles: bool,
	cli_profiles: chaos.Chaos_Profile_Set,
	has_cli_steps: bool,
	cli_steps: int,
	effective_ignore_selectors: []string,
) -> chaos.Chaos_Options {
	opts := base
	opts.profiles = _resolve_chaos_profiles(has_cli_profiles, cli_profiles, has_disk_cfg, chaos_cfg)
	opts.max_steps = cli_steps if has_cli_steps else chaos_cfg.steps
	opts.network_hold_ms = chaos_cfg.hold_ms
	opts.duplicate_post_policy = _map_chaos_duplicate_post_policy(chaos_cfg.duplicate_post)
	opts.duplicate_post_window_ms = chaos_cfg.duplicate_post_window_ms
	opts.ignore_selectors = effective_ignore_selectors
	opts.ignore_duplicate_post_urls = chaos_cfg.ignore_duplicate_post_urls
	return opts
}

// =============================================================================
// Command Entry: `mimir test chaos [url] [flags]`
// =============================================================================

@(private = "package", require_results)
_cmd_test_chaos :: proc(
	args: []string,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	explicit_cfg := ""
	cli_url := ""
	has_url := false
	has_seed := false
	cli_seed: u64 = 0
	has_cli_steps := false
	cli_steps := config.DEFAULT_TEST_E2E_CHAOS_STEPS
	time_budget_ms := chaos.DEFAULT_EXPLORER_TIME_MS
	has_cli_profiles := false
	cli_profiles := chaos.DEFAULT_CHAOS_PROFILES
	has_replay := false
	cli_replay := ""
	flag_no_shrink := false
	cli_viewport := ""
	has_viewport := false
	cli_browser := ""
	flag_headed := false
	flag_headless := false
	has_no_sandbox := false
	cli_no_sandbox := config.Test_E2E_No_Sandbox.Auto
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

	ignore_selectors, is_err := make([dynamic]string, 0, 4, allocator)
	if is_err != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	defer delete(ignore_selectors)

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
				return _write_test_chaos_help(io_ctx)
			}
			if arg == "--headed" {
				flag_headed = true
				continue
			}
			if arg == "--headless" {
				flag_headless = true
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
			if val, matched, ok := _parse_flag_value(args, &i, "--seed"); matched {
				if !ok {
					_emit_chaos_cli_error(io_ctx, json_mode, driver.DIAG_X_INVALID_ARGUMENT, "error: '--seed' requires a u64 decimal or 0x... hex seed", allocator)
					return .Usage_Or_Config
				}
				sv, sok := chaos.parse_seed(val)
				if !sok {
					msg := fmt.aprintf("error: invalid '--seed' value '%s' (expected u64 decimal or 0x... hex)", val, allocator = allocator)
					_emit_chaos_cli_error(io_ctx, json_mode, driver.DIAG_X_INVALID_ARGUMENT, msg, allocator)
					delete(msg, allocator)
					return .Usage_Or_Config
				}
				has_seed = true
				cli_seed = sv
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--steps"); matched {
				if !ok {
					_emit_chaos_cli_error(io_ctx, json_mode, driver.DIAG_X_INVALID_ARGUMENT, "error: '--steps' requires a positive integer", allocator)
					return .Usage_Or_Config
				}
				n, nok := strconv.parse_int(val, 10)
				if !nok || n < config.MIN_TEST_E2E_CHAOS_STEPS || n > config.MAX_TEST_E2E_CHAOS_STEPS {
					msg := fmt.aprintf("error: invalid '--steps' value '%s' (expected 1..500)", val, allocator = allocator)
					_emit_chaos_cli_error(io_ctx, json_mode, driver.DIAG_X_INVALID_ARGUMENT, msg, allocator)
					delete(msg, allocator)
					return .Usage_Or_Config
				}
				cli_steps = n
				has_cli_steps = true
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--time"); matched {
				if !ok {
					_emit_chaos_cli_error(io_ctx, json_mode, driver.DIAG_X_INVALID_ARGUMENT, "error: '--time' requires a duration (e.g. 30s, 1m, 5000ms)", allocator)
					return .Usage_Or_Config
				}
				ms, mok := _parse_chaos_duration_ms(val)
				if !mok {
					msg := fmt.aprintf("error: invalid '--time' value '%s' (expected e.g. 30s, 1m, 5000ms)", val, allocator = allocator)
					_emit_chaos_cli_error(io_ctx, json_mode, driver.DIAG_X_INVALID_ARGUMENT, msg, allocator)
					delete(msg, allocator)
					return .Usage_Or_Config
				}
				time_budget_ms = ms
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--profile"); matched {
				if !ok {
					_emit_chaos_cli_error(io_ctx, json_mode, driver.DIAG_X_INVALID_ARGUMENT, "error: '--profile' requires a comma-separated profile list", allocator)
					return .Usage_Or_Config
				}
				ps, pok := chaos.parse_profile_csv(val)
				if !pok {
					msg := fmt.aprintf("error: invalid '--profile' value '%s' (expected: double-click,network-race,network-503,interrupt,input-edge,all)", val, allocator = allocator)
					_emit_chaos_cli_error(io_ctx, json_mode, driver.DIAG_X_INVALID_ARGUMENT, msg, allocator)
					delete(msg, allocator)
					return .Usage_Or_Config
				}
				cli_profiles = ps
				has_cli_profiles = true
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--profiles"); matched {
				if !ok {
					_emit_chaos_cli_error(io_ctx, json_mode, driver.DIAG_X_INVALID_ARGUMENT, "error: '--profiles' requires a comma-separated profile list", allocator)
					return .Usage_Or_Config
				}
				ps, pok := chaos.parse_profile_csv(val)
				if !pok {
					msg := fmt.aprintf("error: invalid '--profiles' value '%s' (expected: double-click,network-race,network-503,interrupt,input-edge,all)", val, allocator = allocator)
					_emit_chaos_cli_error(io_ctx, json_mode, driver.DIAG_X_INVALID_ARGUMENT, msg, allocator)
					delete(msg, allocator)
					return .Usage_Or_Config
				}
				cli_profiles = ps
				has_cli_profiles = true
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--ignore-selector"); matched {
				if !ok {
					_emit_chaos_cli_error(io_ctx, json_mode, driver.DIAG_X_INVALID_ARGUMENT, "error: '--ignore-selector' requires a non-empty CSS selector", allocator)
					return .Usage_Or_Config
				}
				_, _ = append(&ignore_selectors, val)
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--replay"); matched {
				if !ok {
					_emit_chaos_cli_error(io_ctx, json_mode, driver.DIAG_X_INVALID_ARGUMENT, "error: '--replay' requires a seed or .e2e.toml repro path", allocator)
					return .Usage_Or_Config
				}
				has_replay = true
				cli_replay = val
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--viewport"); matched {
				if !ok {
					_emit_chaos_cli_error(io_ctx, json_mode, driver.DIAG_X_INVALID_ARGUMENT, "error: '--viewport' requires a preset (desktop|laptop|tablet|mobile) or WxH", allocator)
					return .Usage_Or_Config
				}
				if _, _, _, _, vok := driver.parse_viewport_preset(val); !vok {
					msg := fmt.aprintf("error: invalid '--viewport' value '%s' (expected desktop|laptop|tablet|mobile or WxH)", val, allocator = allocator)
					_emit_chaos_cli_error(io_ctx, json_mode, driver.DIAG_X_INVALID_ARGUMENT, msg, allocator)
					delete(msg, allocator)
					return .Usage_Or_Config
				}
				cli_viewport = val
				has_viewport = true
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--browser"); matched {
				if !ok {
					_emit_chaos_cli_error(io_ctx, json_mode, driver.DIAG_X_INVALID_ARGUMENT, "error: '--browser' requires a non-empty executable path", allocator)
					return .Usage_Or_Config
				}
				cli_browser = val
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--chrome-arg"); matched {
				if !ok {
					_emit_chaos_cli_error(io_ctx, json_mode, driver.DIAG_X_INVALID_ARGUMENT, "error: '--chrome-arg' requires a Chrome CLI flag starting with '-'", allocator)
					return .Usage_Or_Config
				}
				if reason, valid := bproc.validate_chrome_arg(val); !valid {
					msg := fmt.aprintf("error: invalid '--chrome-arg' value '%s': %s", val, reason, allocator = allocator)
					_emit_chaos_cli_error(io_ctx, json_mode, driver.DIAG_X_INVALID_ARGUMENT, msg, allocator)
					delete(msg, allocator)
					return .Usage_Or_Config
				}
				if _, app_err := append(&cli_chrome_args, val); app_err != .None {
					_emit_chaos_cli_error(io_ctx, json_mode, driver.DIAG_X_ALLOC_FAILED, "error: out of memory", allocator)
					return .IO_Error
				}
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--no-sandbox"); matched {
				if !ok {
					_emit_chaos_cli_error(io_ctx, json_mode, driver.DIAG_X_INVALID_ARGUMENT, "error: '--no-sandbox' requires one of: auto, always, never", allocator)
					return .Usage_Or_Config
				}
				ns, nok := _parse_no_sandbox_flag(val)
				if !nok {
					msg := fmt.aprintf("error: invalid '--no-sandbox' value '%s' (expected: auto, always, never)", val, allocator = allocator)
					_emit_chaos_cli_error(io_ctx, json_mode, driver.DIAG_X_INVALID_ARGUMENT, msg, allocator)
					delete(msg, allocator)
					return .Usage_Or_Config
				}
				has_no_sandbox = true
				cli_no_sandbox = ns
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--url"); matched {
				if !ok {
					_emit_chaos_cli_error(io_ctx, json_mode, driver.DIAG_X_INVALID_ARGUMENT, "error: '--url' requires a non-empty URL", allocator)
					return .Usage_Or_Config
				}
				if has_url {
					_emit_chaos_cli_error(io_ctx, json_mode, driver.DIAG_X_INVALID_ARGUMENT, "error: '--url' cannot be combined with an already-specified target URL", allocator)
					return .Usage_Or_Config
				}
				cli_url = val
				has_url = true
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--config"); matched {
				if !ok {
					_emit_chaos_cli_error(io_ctx, json_mode, driver.DIAG_X_INVALID_ARGUMENT, "error: '--config' requires a non-empty file path", allocator)
					return .Usage_Or_Config
				}
				explicit_cfg = val
				continue
			}
			if len(arg) > 0 && arg[0] == '-' {
				msg := fmt.aprintf("error: unknown flag '%s' for 'test chaos'; run 'mimir test chaos --help'", arg, allocator = allocator)
				_emit_chaos_cli_error(io_ctx, json_mode, driver.DIAG_X_INVALID_ARGUMENT, msg, allocator)
				delete(msg, allocator)
				return .Usage_Or_Config
			}
		}

		if has_url {
			msg := fmt.aprintf("error: unexpected extra positional argument '%s' (expected at most one target URL)", arg, allocator = allocator)
			_emit_chaos_cli_error(io_ctx, json_mode, driver.DIAG_X_INVALID_ARGUMENT, msg, allocator)
			delete(msg, allocator)
			return .Usage_Or_Config
		}
		cli_url = arg
		has_url = true
	}

	if flag_headed && flag_headless {
		_emit_chaos_cli_error(io_ctx, json_mode, driver.DIAG_X_INVALID_ARGUMENT, "error: '--headed' and '--headless' cannot be combined", allocator)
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
		_emit_chaos_cli_error(io_ctx, json_mode, "X9114", cwd_err, allocator)
		delete(cwd_err, allocator)
		return .Usage_Or_Config
	}
	defer if owns_e2e_cwd {
		delete(e2e_cwd, allocator)
	}

	// Fail-fast validation for `--replay` before launching dev server or Chrome!
	resolved_repro_path := ""
	if has_replay {
		rp, rfound := chaos.resolve_repro_path(cli_replay, cfg.project_root, cache_rel, start_dir, allocator)
		if !rfound {
			msg := fmt.aprintf("E[%s] chaos repro not found for %q", chaos.DIAG_X_CHAOS_REPRO_NOT_FOUND, cli_replay, allocator = allocator)
			_emit_chaos_cli_error(io_ctx, json_mode, chaos.DIAG_X_CHAOS_REPRO_NOT_FOUND, msg, allocator)
			delete(msg, allocator)
			return .Usage_Or_Config
		}
		check_sc, check_msg, check_err := runner.load_scenario_file(rp, allocator)
		if check_err != .None {
			msg := fmt.aprintf("E[%s] invalid chaos repro %q: %s", chaos.DIAG_X_CHAOS_REPRO_NOT_FOUND, rp, check_msg, allocator = allocator)
			delete(check_msg, allocator)
			delete(rp, allocator)
			_emit_chaos_cli_error(io_ctx, json_mode, chaos.DIAG_X_CHAOS_REPRO_NOT_FOUND, msg, allocator)
			delete(msg, allocator)
			return .Usage_Or_Config
		}
		delete(check_msg, allocator)
		runner.scenario_destroy(&check_sc)
		resolved_repro_path = rp
	}
	defer if len(resolved_repro_path) > 0 {
		delete(resolved_repro_path, allocator)
	}

	// Pre-validate URL availability (when not replaying) before launching Chrome or dev server.
	eff_url := cli_url if has_url else (e2e_cfg.url if has_disk_cfg else "")
	cli_url_is_template := has_url && (cli_url == "auto" || strings.contains(cli_url, "{port}"))
	if !has_replay {
		if len(eff_url) == 0 {
			_emit_chaos_cli_error(
				io_ctx,
				json_mode,
				runner.DIAG_X_DSL_VALIDATION,
				"error: 'mimir test chaos' requires a target URL or [test.e2e].url in mimir.toml",
				allocator,
			)
			return .Usage_Or_Config
		}
		if (eff_url == "auto" || strings.contains(eff_url, "{port}")) && len(e2e_cfg.start_command) == 0 {
			msg := fmt.aprintf(
				"error: URL %q requires [test.e2e].start_command or an explicit concrete URL",
				eff_url,
				allocator = allocator,
			)
			_emit_chaos_cli_error(io_ctx, json_mode, runner.DIAG_X_DSL_VALIDATION, msg, allocator)
			delete(msg, allocator)
			return .Usage_Or_Config
		}
	}

	// Pre-discover Chrome/Chromium BEFORE starting dev server so X9451 exits 2 immediately.
	disc, derr := bproc.discover_browser(
		bproc.Discover_Options{
			cli_browser    = cli_browser,
			config_browser = e2e_cfg.browser,
		},
		allocator,
	)
	if derr != .None {
		err_msg := disc.error_msg if len(disc.error_msg) > 0 else "E[X9451] browser_not_found hint=\"install Chromium/Chrome or set --browser / MIMIR_BROWSER\""
		_emit_chaos_cli_error(io_ctx, json_mode, bproc.DIAG_X_BROWSER_NOT_FOUND, err_msg, allocator)
		bproc.discover_result_destroy(&disc)
		return .Usage_Or_Config
	}
	browser_bin, bb_err := strings.clone(disc.path, allocator)
	bproc.discover_result_destroy(&disc)
	if bb_err != .None {
		_emit_chaos_cli_error(io_ctx, json_mode, driver.DIAG_X_ALLOC_FAILED, "error: out of memory", allocator)
		return .IO_Error
	}
	defer delete(browser_bin, allocator)

	// Managed dev-server lifecycle when [url] is omitted (or template) and [test.e2e].start_command is configured.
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
			msg := fmt.aprintf(
				"dev server failed to start for '%s'%s%s",
				eff_url,
				": " if len(detail) > 0 else "",
				detail,
				allocator = allocator,
			)
			_emit_chaos_cli_error(io_ctx, json_mode, "X9477", msg, allocator)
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

	eff_viewport := cli_viewport if has_viewport else e2e_cfg.viewport
	vw, vh := 1280, 720
	if len(eff_viewport) > 0 {
		if pw, ph, _, _, pok := driver.parse_viewport_preset(eff_viewport); pok {
			vw, vh = pw, ph
		}
	}
	eff_headed := flag_headed if (flag_headed || flag_headless) else !e2e_cfg.headless
	eff_no_sandbox := cli_no_sandbox if has_no_sandbox else e2e_cfg.no_sandbox

	merged_chrome_args, mca_ok := _merge_chrome_args(e2e_cfg.chrome_args, cli_chrome_args[:], allocator)
	if !mca_ok {
		_emit_chaos_cli_error(io_ctx, json_mode, driver.DIAG_X_ALLOC_FAILED, "error: out of memory", allocator)
		return .IO_Error
	}
	defer delete(merged_chrome_args, allocator)

	chrome_opts := bproc.Chrome_Options{
		browser_path       = browser_bin,
		extra_args         = merged_chrome_args,
		sandbox            = _map_no_sandbox_to_proc_mode(eff_no_sandbox),
		startup_timeout_ms = e2e_cfg.launch_timeout_ms,
		viewport_width     = vw,
		viewport_height    = vh,
		headed             = eff_headed,
	}

	merged_ignore_selectors := _merge_chaos_ignore_selectors(e2e_cfg.chaos.ignore_selectors, ignore_selectors[:], allocator)
	defer delete(merged_ignore_selectors, allocator)

	resolved_url := dev_srv.url if dev_srv != nil else eff_url
	is_ephemeral_base := dev_srv != nil && (eff_url == "auto" || strings.contains(eff_url, "{port}"))
	chaos_opts := _apply_chaos_config_to_options(
		chaos.Chaos_Options{
			seed                  = cli_seed,
			has_seed              = has_seed,
			no_shrink             = flag_no_shrink,
			ignore_console_errors = e2e_cfg.ignore_console_errors,
			ignore_network_urls   = e2e_cfg.ignore_network_urls,
			workspace_root        = cfg.project_root,
			cache_dir             = cache_rel,
			base_url_override     = dev_srv.url if dev_srv != nil else (cli_url if has_url else ""),
			ephemeral_base_url    = is_ephemeral_base,
			browser_opts          = chrome_opts,
			default_timeout_ms    = e2e_cfg.action_timeout_ms,
			navigation_timeout_ms = e2e_cfg.navigation_timeout_ms,
			expect_timeout_ms     = e2e_cfg.expect_timeout_ms,
			testid_attr           = e2e_cfg.testid_attr,
			viewport              = eff_viewport,
			time_budget_ms        = time_budget_ms,
		},
		e2e_cfg.chaos,
		has_disk_cfg,
		has_cli_profiles,
		cli_profiles,
		has_cli_steps,
		cli_steps,
		merged_ignore_selectors,
	)

	if has_replay {
		res, _ := chaos.replay_repro(resolved_repro_path, chaos_opts, start_dir, allocator)
		defer chaos.chaos_result_destroy(&res)

		rep := chaos.format_chaos_report_jsonl(&res, allocator) if json_mode else chaos.format_chaos_report_text(&res, allocator)
		werr := _write_str(io_ctx.stdout, rep)
		delete(rep, allocator)
		if werr != .None {
			return .IO_Error
		}
		if len(res.error_code) > 0 {
			return .Usage_Or_Config if res.error_code == chaos.DIAG_X_CHAOS_REPRO_NOT_FOUND else .Diag_Error
		}
		return .Ok if res.passed else .Diag_Error
	}

	res := chaos.run_explorer_chaos(resolved_url, chaos_opts, allocator)
	defer chaos.chaos_result_destroy(&res)

	rep := chaos.format_chaos_report_jsonl(&res, allocator) if json_mode else chaos.format_chaos_report_text(&res, allocator)
	werr := _write_str(io_ctx.stdout, rep)
	delete(rep, allocator)
	if werr != .None {
		return .IO_Error
	}
	if len(res.error_code) > 0 {
		return .Usage_Or_Config if res.error_code == bproc.DIAG_X_BROWSER_NOT_FOUND else .Diag_Error
	}
	return .Ok if res.passed else .Diag_Error
}
