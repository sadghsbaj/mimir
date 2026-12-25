#+vet explicit-allocators
package mimir_cli

import "core:fmt"
import "core:io"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"
import "mimir:arena"
import "mimir:source"
import cdp "mimir_browser:cdp"
import daemon "mimir_browser:daemon"
import driver "mimir_browser:driver"
import bproc "mimir_browser:proc"
import runner "mimir_browser:runner"
import config "../config"
import json "../json"

// =============================================================================
// JSONL Error & Config Helpers for `mimir browser`
// =============================================================================

@(private = "file", require_results)
_args_has_json_flag :: proc(args: []string) -> bool {
	for arg in args {
		if arg == "--" {
			break
		}
		if arg == "--json" {
			return true
		}
	}
	return false
}

// Extract an `X94xx` diagnostic code from a formatted `E[X94xx] ...` message when present.
@(private = "file", require_results)
_extract_diag_code :: proc(msg: string, fallback: string) -> string {
	if len(msg) >= 8 && msg[0] == 'E' && msg[1] == '[' && msg[7] == ']' {
		return msg[2:7]
	}
	if idx := strings.index(msg, "E[X"); idx >= 0 && idx + 8 <= len(msg) && msg[idx + 7] == ']' {
		return msg[idx + 2:idx + 7]
	}
	return fallback
}

// Emit a structured RFC 8259 JSONL error on `stdout` when `--json` is active,
// or a concise human diagnostic on `stderr` otherwise.
@(private = "package")
_emit_browser_error :: proc(
	io_ctx: Run_IO,
	json_mode: bool,
	code: string,
	msg: string,
	session_name: string = "",
	allocator: mem.Allocator = {},
) {
	if json_mode && allocator.procedure != nil {
		jw: cdp.JSON_Writer
		if cdp.jw_init(&jw, 160 + len(msg), allocator) == .None {
			defer cdp.jw_destroy(&jw)
			cdp.jw_begin_object(&jw)
			cdp.jw_kv_string(&jw, "type", "browser_error")
			cdp.jw_kv_bool(&jw, "ok", false)
			if len(code) > 0 {
				cdp.jw_kv_string(&jw, "code", code)
			}
			if len(session_name) > 0 {
				cdp.jw_kv_string(&jw, "session", session_name)
			}
			cdp.jw_kv_string(&jw, "error", msg)
			cdp.jw_end_object(&jw)
			if cdp.jw_ok(&jw) {
				_ = _write_str(io_ctx.stdout, cdp.jw_string(&jw))
				_ = _write_str(io_ctx.stdout, "\n")
				return
			}
		}
	}
	if len(code) > 0 && !strings.has_prefix(msg, "E[") && !strings.has_prefix(msg, "error") {
		_write_err_line(io_ctx.stderr, "error [", code, "]: ", msg)
	} else {
		_write_err_line(io_ctx.stderr, msg)
	}
}

@(private = "file", require_results)
_load_browser_cli_config :: proc(
	explicit_cfg: string,
	start_dir: string,
	json_mode: bool,
	session_name: string,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> (
	cfg: config.Config,
	has_disk_cfg: bool,
	code: Exit_Code,
) {
	if json_mode && len(explicit_cfg) > 0 {
		resolved_cfg, cfg_owned, cfg_res_ok := _resolve_path_from_dir(start_dir, explicit_cfg, allocator)
		if !cfg_res_ok {
			_emit_browser_error(io_ctx, true, "IO_ERROR", "failed to resolve config path", session_name, allocator)
			return {}, false, .IO_Error
		}
		defer if cfg_owned {
			delete(resolved_cfg, allocator)
		}
		if !os.exists(resolved_cfg) {
			msg := fmt.aprintf("config file not found: '%s'", explicit_cfg, allocator = allocator)
			_emit_browser_error(io_ctx, true, "CONFIG_NOT_FOUND", msg, session_name, allocator)
			delete(msg, allocator)
			return {}, false, .Usage_Or_Config
		}
	}
	loaded, has_disk, cfg_code := _load_test_cli_config(explicit_cfg, start_dir, json_mode, io_ctx, allocator)
	if cfg_code == .IO_Error && json_mode {
		_emit_browser_error(io_ctx, true, "IO_ERROR", "failed to read configuration file", session_name, allocator)
	}
	return loaded, has_disk, cfg_code
}

// Query live daemon status over IPC to verify whether Chrome is still alive (or daemon is busy).
@(private = "file", require_results)
_query_daemon_browser_status :: proc(
	sock_path: string,
	token: string,
	allocator: mem.Allocator,
) -> (
	browser_running: bool,
	busy: bool,
	status_ok: bool,
) {
	resp, derr := daemon.daemon_status(sock_path, token, 5000, allocator)
	if derr == .Timeout {
		return true, true, false
	}
	if derr != .None {
		return false, false, false
	}
	defer delete(resp, allocator)

	a: arena.Arena
	if arena.init(&a, {mode = .Growing_VM, reserve_size = 256 * mem.Kilobyte}) != nil {
		return false, false, false
	}
	defer arena.destroy(&a)

	sf := source.Source_File{text = resp}
	pr := json.parse(&a, &sf, nil, json.JSON_OPTIONS_STRICT)
	if pr.has_errors || pr.doc == nil || !pr.doc.has_root {
		return false, false, false
	}
	root_obj, rok := json.value_object(&pr.doc.root)
	if !rok {
		return false, false, false
	}
	if ok_flag, has_ok := json.object_get_bool(root_obj, "ok"); !has_ok || !ok_flag {
		return false, false, false
	}
	res_obj, res_ok := json.object_get_object(root_obj, "result")
	if !res_ok {
		return false, false, false
	}
	running, _ := json.object_get_bool(res_obj, "browser_running")
	return running, false, true
}

// Gracefully shut down a running browser daemon for `sanitized_sess` (escalating to SIGKILL if needed)
// and clean stale socket/state artifacts. Returns `true` when stopped cleanly.
@(private = "file", require_results)
_stop_daemon_for_session :: proc(
	workspace_root: string,
	sanitized_sess: string,
	st: ^daemon.Daemon_State,
	allocator: mem.Allocator,
	cache_dir: string = "",
) -> bool {
	if st == nil {
		return true
	}
	self_pid := i32(os.get_pid())
	self_pgid := i32(posix.getpgrp())

	resp, derr := daemon.daemon_shutdown(st.sock_path, st.token, 5000, allocator)
	delete(resp, allocator)
	if derr != .None {
		// Fallback: send SIGTERM directly if IPC timed out while process still alive.
		if st.pid > 1 && st.pid != self_pid {
			_ = bproc.signal_pid(st.pid, .Term)
		}
	}

	// Wait synchronously (up to 3s) for daemon socket & external process to exit cleanly.
	deadline := time.Tick{_nsec = time.tick_now()._nsec + i64(3000) * i64(time.Millisecond)}
	for time.tick_now()._nsec < deadline._nsec {
		sock_gone := !os.exists(st.sock_path)
		proc_gone := st.pid <= 1 || st.pid == self_pid || !daemon.is_pid_non_zombie(st.pid, allocator)
		if sock_gone && proc_gone {
			break
		}
		time.sleep(25 * time.Millisecond)
	}

	// P0-6: Escalate to SIGKILL on -pgid / pid if graceful shutdown + SIGTERM failed to terminate daemon!
	if st.pid > 1 && st.pid != self_pid && daemon.is_pid_non_zombie(st.pid, allocator) {
		if st.pgid > 1 && st.pgid != self_pgid {
			_ = posix.kill(posix.pid_t(-st.pgid), .SIGKILL)
		}
		_ = bproc.signal_pid(st.pid, .Kill)

		kill_deadline := time.Tick{_nsec = time.tick_now()._nsec + i64(2000) * i64(time.Millisecond)}
		for time.tick_now()._nsec < kill_deadline._nsec {
			if !daemon.is_pid_non_zombie(st.pid, allocator) {
				break
			}
			time.sleep(25 * time.Millisecond)
		}
		if daemon.is_pid_non_zombie(st.pid, allocator) {
			return false
		}
	}

	// Clean any lingering stale socket & state file once process is dead.
	if st.pid <= 1 || st.pid != self_pid {
		if st_path, stp_err := daemon.resolve_state_path(workspace_root, sanitized_sess, allocator, cache_dir); stp_err == .None {
			defer delete(st_path, allocator)
			if exp_sock, _, sp_err := daemon.resolve_socket_path(workspace_root, sanitized_sess, allocator, cache_dir); sp_err == .None {
				defer delete(exp_sock, allocator)
				_ = daemon.cleanup_stale_daemon(st_path, exp_sock, allocator)
			}
		}
	}
	return true
}

// =============================================================================
// Command Entry: `mimir browser <start|run|snapshot|screenshot|status|stop>`
// =============================================================================

@(private = "package", require_results)
_cmd_browser :: proc(
	args: []string,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	json_mode := _args_has_json_flag(args)
	for arg in args {
		if _str_has_nul(arg) {
			_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", "error: argument must not contain NUL bytes", "", allocator)
			return .Usage_Or_Config
		}
	}

	if len(args) == 0 {
		_, err := write_command_help(io_ctx.stderr, "browser")
		_ = err
		return .Usage_Or_Config
	}

	sub := args[0]
	rest := args[1:]

	switch sub {
	case "-h", "--help":
		_, err := write_command_help(io_ctx.stdout, "browser")
		return .IO_Error if err != .None else .Ok
	case "start":
		return _cmd_browser_start(rest, io_ctx, allocator)
	case "run":
		return _cmd_browser_run(rest, io_ctx, allocator)
	case "snapshot":
		return _cmd_browser_snapshot(rest, io_ctx, allocator)
	case "screenshot":
		return _cmd_browser_screenshot(rest, io_ctx, allocator)
	case "inspect":
		return _cmd_browser_inspect(rest, io_ctx, allocator)
	case "audit":
		return _cmd_browser_audit(rest, io_ctx, allocator)
	case "status":
		return _cmd_browser_status(rest, io_ctx, allocator)
	case "stop":
		return _cmd_browser_stop(rest, io_ctx, allocator)
	case "_serve":
		// Internal detached daemon process entrypoint invoked by `daemon.spawn_detached_self`.
		return _cmd_browser_serve(rest, io_ctx, allocator)
	}

	if len(sub) > 0 && sub[0] == '-' {
		msg := fmt.aprintf("error: unknown flag '%s' for 'browser'; run 'mimir help browser'", sub, allocator = allocator)
		_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", msg, "", allocator)
		delete(msg, allocator)
	} else {
		msg := fmt.aprintf("error: unknown subcommand '%s' for 'browser'; expected start|run|snapshot|screenshot|inspect|audit|status|stop", sub, allocator = allocator)
		_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", msg, "", allocator)
		delete(msg, allocator)
	}
	return .Usage_Or_Config
}

// =============================================================================
// Subcommand: `mimir browser start`
// =============================================================================

@(private = "file", require_results)
_cmd_browser_start :: proc(
	args: []string,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	session_name := "default"
	cli_url := ""
	cli_browser := ""
	flag_headed := false
	flag_headless := false
	cli_viewport := ""
	has_viewport := false
	has_idle := false
	cli_idle_s := 0
	has_no_sandbox := false
	cli_no_sandbox := config.Test_E2E_No_Sandbox.Auto
	explicit_cfg := ""
	json_mode := _args_has_json_flag(args)

	cli_chrome_args, ca_err := make([dynamic]string, 0, 4, allocator)
	if ca_err != .None {
		_emit_browser_error(io_ctx, json_mode, driver.DIAG_X_ALLOC_FAILED, "error: out of memory", session_name, allocator)
		return .IO_Error
	}
	defer delete(cli_chrome_args)

	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "-h" || arg == "--help" {
			err := _write_str(
				io_ctx.stdout,
				"usage: mimir browser start [flags]\n" +
				"Start a persistent background Chrome-CDP daemon session.\n" +
				"flags:\n" +
				"  --session <name>       Named browser session (default: default)\n" +
				"  --url <url>            Initial URL to open after launch\n" +
				"  --browser <path>       Explicit Chrome/Chromium binary path\n" +
				"  --chrome-arg <flag>    Extra Chrome CLI flag (repeatable; e.g. --use-gl=angle)\n" +
				"  --headed               Run Chrome with visible window\n" +
				"  --headless             Run Chrome headless (default)\n" +
				"  --viewport <preset|WxH> desktop|laptop|tablet|mobile or WxH\n" +
				"  --idle-timeout <sec>   Auto-shutdown idle timeout in seconds (30..86400)\n" +
				"  --no-sandbox <mode>    Chrome sandbox policy: auto|always|never\n" +
				"  --config <path>        Explicit path to mimir.toml\n" +
				"  --json                 Output strict RFC 8259 JSONL\n" +
				"  -h, --help             Show help\n",
			)
			return .IO_Error if err != .None else .Ok
		}
		if arg == "--headed" {
			flag_headed = true
			continue
		}
		if arg == "--headless" {
			flag_headless = true
			continue
		}
		if arg == "--json" {
			json_mode = true
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--session"); matched {
			if !ok {
				_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--session' requires a non-empty name", "", allocator)
				return .Usage_Or_Config
			}
			session_name = val
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--url"); matched {
			if !ok {
				_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--url' requires a non-empty URL", "", allocator)
				return .Usage_Or_Config
			}
			cli_url = val
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--browser"); matched {
			if !ok {
				_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--browser' requires a non-empty path", "", allocator)
				return .Usage_Or_Config
			}
			cli_browser = val
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--chrome-arg"); matched {
			if !ok {
				_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--chrome-arg' requires a Chrome CLI flag starting with '-'", "", allocator)
				return .Usage_Or_Config
			}
			if reason, valid := bproc.validate_chrome_arg(val); !valid {
				msg := fmt.aprintf("error: invalid '--chrome-arg' value '%s': %s", val, reason, allocator = allocator)
				_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", msg, "", allocator)
				delete(msg, allocator)
				return .Usage_Or_Config
			}
			if _, app_err := append(&cli_chrome_args, val); app_err != .None {
				_emit_browser_error(io_ctx, json_mode, driver.DIAG_X_ALLOC_FAILED, "error: out of memory", session_name, allocator)
				return .IO_Error
			}
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--viewport"); matched {
			if !ok {
				_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--viewport' requires preset or WxH", "", allocator)
				return .Usage_Or_Config
			}
			if _, _, _, _, vok := driver.parse_viewport_preset(val); !vok {
				msg := fmt.aprintf("error: invalid '--viewport' value '%s'", val, allocator = allocator)
				_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", msg, "", allocator)
				delete(msg, allocator)
				return .Usage_Or_Config
			}
			cli_viewport = val
			has_viewport = true
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--idle-timeout"); matched {
			if !ok {
				_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--idle-timeout' requires integer seconds (30..86400)", "", allocator)
				return .Usage_Or_Config
			}
			v, pok := strconv.parse_int(val, 10)
			if !pok || v < config.MIN_TEST_E2E_IDLE_TIMEOUT_S || v > config.MAX_TEST_E2E_IDLE_TIMEOUT_S {
				msg := fmt.aprintf("error: invalid '--idle-timeout' value '%s' (expected 30..86400)", val, allocator = allocator)
				_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", msg, "", allocator)
				delete(msg, allocator)
				return .Usage_Or_Config
			}
			has_idle = true
			cli_idle_s = v
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--no-sandbox"); matched {
			if !ok {
				_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--no-sandbox' requires auto|always|never", "", allocator)
				return .Usage_Or_Config
			}
			ns, nok := _parse_no_sandbox_flag(val)
			if !nok {
				msg := fmt.aprintf("error: invalid '--no-sandbox' value '%s' (expected auto|always|never)", val, allocator = allocator)
				_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", msg, "", allocator)
				delete(msg, allocator)
				return .Usage_Or_Config
			}
			has_no_sandbox = true
			cli_no_sandbox = ns
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--config"); matched {
			if !ok {
				_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--config' requires a non-empty path", "", allocator)
				return .Usage_Or_Config
			}
			explicit_cfg = val
			continue
		}
		msg := fmt.aprintf("error: unexpected argument '%s' for 'browser start'", arg, allocator = allocator)
		_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", msg, "", allocator)
		delete(msg, allocator)
		return .Usage_Or_Config
	}

	if flag_headed && flag_headless {
		_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--headed' and '--headless' cannot be combined", "", allocator)
		return .Usage_Or_Config
	}

	start_dir := io_ctx.cwd if len(io_ctx.cwd) > 0 else "."
	cfg, _, cfg_code := _load_browser_cli_config(explicit_cfg, start_dir, json_mode, session_name, io_ctx, allocator)
	if cfg_code != .Ok {
		return cfg_code
	}
	defer config.config_destroy(&cfg)

	e2e_cfg := cfg.test.e2e
	cache_rel := cfg.workspace.cache_dir if len(cfg.workspace.cache_dir) > 0 else config.DEFAULT_WORKSPACE_CACHE_DIR
	sanitized_sess := daemon.sanitize_session_name(session_name, allocator)
	defer delete(sanitized_sess, allocator)

	launch_timeout := e2e_cfg.launch_timeout_ms + 5000

	// Check if a live daemon already owns this session (waiting up to `launch_timeout` if another
	// concurrent `mimir browser start` holds the flock while Chrome is mid-boot!).
	if live_st, live := _load_live_daemon_state(cfg.project_root, sanitized_sess, allocator, launch_timeout, cache_rel); live {
		browser_running, busy, _ := _query_daemon_browser_status(live_st.sock_path, live_st.token, allocator)
		if browser_running || busy {
			defer daemon.daemon_state_destroy(&live_st)
			if len(cli_url) > 0 {
				if nav_code := _exec_initial_goto_over_ipc(live_st.sock_path, live_st.token, cli_url, e2e_cfg.navigation_timeout_ms, sanitized_sess, json_mode, io_ctx, allocator); nav_code != .Ok {
					return nav_code
				}
			}
			return _emit_browser_start_output(io_ctx.stdout, sanitized_sess, live_st.pid, live_st.sock_path, true, json_mode, allocator)
		}

		// H2-3: Daemon is alive but Chrome died (`browser_running == false`) or IPC failed!
		// Cleanly recycle the stale daemon so `mimir browser start` recovers in one command.
		stopped_ok := _stop_daemon_for_session(cfg.project_root, sanitized_sess, &live_st, allocator, cache_rel)
		dead_pid := live_st.pid
		daemon.daemon_state_destroy(&live_st)
		if !stopped_ok {
			msg := fmt.aprintf("error: failed to recycle stale browser daemon pid=%d (session='%s')", dead_pid, sanitized_sess, allocator = allocator)
			_emit_browser_error(io_ctx, json_mode, "IO_ERROR", msg, sanitized_sess, allocator)
			delete(msg, allocator)
			return .IO_Error
		}
	}

	// Pre-discover browser BEFORE spawning daemon so X9451 exits 2 immediately.
	disc, derr := bproc.discover_browser(
		bproc.Discover_Options{
			cli_browser    = cli_browser,
			config_browser = e2e_cfg.browser,
		},
		allocator,
	)
	if derr != .None {
		err_msg := disc.error_msg if len(disc.error_msg) > 0 else `E[X9451] browser_not_found hint="install Chromium/Chrome or set --browser / MIMIR_BROWSER"`
		_emit_browser_error(io_ctx, json_mode, driver.DIAG_X_BROWSER_NOT_FOUND, err_msg, sanitized_sess, allocator)
		bproc.discover_result_destroy(&disc)
		return .Usage_Or_Config
	}
	browser_bin, bb_err := strings.clone(disc.path, allocator)
	bproc.discover_result_destroy(&disc)
	if bb_err != .None {
		_emit_browser_error(io_ctx, json_mode, driver.DIAG_X_ALLOC_FAILED, "error: out of memory", sanitized_sess, allocator)
		return .IO_Error
	}
	defer delete(browser_bin, allocator)

	eff_headed := flag_headed if (flag_headed || flag_headless) else !e2e_cfg.headless
	eff_viewport := cli_viewport if has_viewport else e2e_cfg.viewport
	eff_idle := cli_idle_s if has_idle else e2e_cfg.idle_timeout_s
	eff_no_sandbox := cli_no_sandbox if has_no_sandbox else e2e_cfg.no_sandbox

	idle_buf: [24]u8 = ---
	idle_str := strconv.write_int(idle_buf[:], i64(eff_idle), 10)
	launch_buf: [24]u8 = ---
	launch_str := strconv.write_int(launch_buf[:], i64(e2e_cfg.launch_timeout_ms), 10)
	action_buf: [24]u8 = ---
	action_str := strconv.write_int(action_buf[:], i64(e2e_cfg.action_timeout_ms), 10)
	nav_buf: [24]u8 = ---
	nav_str := strconv.write_int(nav_buf[:], i64(e2e_cfg.navigation_timeout_ms), 10)
	expect_buf: [24]u8 = ---
	expect_str := strconv.write_int(expect_buf[:], i64(e2e_cfg.expect_timeout_ms), 10)

	merged_chrome_args, mca_ok := _merge_chrome_args(e2e_cfg.chrome_args, cli_chrome_args[:], allocator)
	if !mca_ok {
		_emit_browser_error(io_ctx, json_mode, driver.DIAG_X_ALLOC_FAILED, "error: out of memory", sanitized_sess, allocator)
		return .IO_Error
	}
	defer delete(merged_chrome_args, allocator)

	serve_args, sa_err := make([dynamic]string, 0, 28 + len(merged_chrome_args) * 2, allocator)
	if sa_err != .None {
		_emit_browser_error(io_ctx, json_mode, driver.DIAG_X_ALLOC_FAILED, "error: out of memory", sanitized_sess, allocator)
		return .IO_Error
	}
	defer delete(serve_args)

	// P0-4, P1-3 & T7 P1-10: Do NOT pass --url to _serve (initial goto runs over IPC after READY!);
	// forward --launch-timeout, --action-timeout, --navigation-timeout, --expect-timeout, --testid-attr, and --chrome-arg to _serve.
	_, _ = append(&serve_args,
		"browser",
		"_serve",
		"--workspace", cfg.project_root,
		"--cache-dir", cache_rel,
		"--session", sanitized_sess,
		"--browser", browser_bin,
		"--viewport", eff_viewport,
		"--idle-timeout", idle_str,
		"--launch-timeout", launch_str,
		"--action-timeout", action_str,
		"--navigation-timeout", nav_str,
		"--expect-timeout", expect_str,
		"--no-sandbox", _no_sandbox_flag_name(eff_no_sandbox),
		"--headed" if eff_headed else "--headless",
	)
	if len(e2e_cfg.testid_attr) > 0 {
		_, _ = append(&serve_args, "--testid-attr", e2e_cfg.testid_attr)
	}
	for ca in merged_chrome_args {
		_, _ = append(&serve_args, "--chrome-arg", ca)
	}

	_, ready_line, spawn_err := daemon.spawn_detached_self(serve_args[:], launch_timeout, allocator)
	defer delete(ready_line, allocator)
	if spawn_err != .None {
		// P1-3 & T7 P2-3: Concurrent idempotent start race -> wait up to `launch_timeout` for the
		// winning daemon to finish booting Chrome and publish its state file!
		if live_st, live := _load_live_daemon_state(cfg.project_root, sanitized_sess, allocator, launch_timeout, cache_rel); live {
			defer daemon.daemon_state_destroy(&live_st)
			if len(cli_url) > 0 {
				if nav_code := _exec_initial_goto_over_ipc(live_st.sock_path, live_st.token, cli_url, e2e_cfg.navigation_timeout_ms, sanitized_sess, json_mode, io_ctx, allocator); nav_code != .Ok {
					return nav_code
				}
			}
			return _emit_browser_start_output(io_ctx.stdout, sanitized_sess, live_st.pid, live_st.sock_path, true, json_mode, allocator)
		}
		if strings.has_prefix(ready_line, "ERR:") && len(ready_line) > 4 {
			msg := fmt.aprintf("error: failed to start browser daemon (session='%s'): %s", sanitized_sess, ready_line[4:], allocator = allocator)
			_emit_browser_error(io_ctx, json_mode, driver.DIAG_X_LAUNCH_FAILED, msg, sanitized_sess, allocator)
			delete(msg, allocator)
		} else {
			msg := fmt.aprintf("error: failed to start browser daemon (session='%s')", sanitized_sess, allocator = allocator)
			_emit_browser_error(io_ctx, json_mode, driver.DIAG_X_LAUNCH_FAILED, msg, sanitized_sess, allocator)
			delete(msg, allocator)
		}
		return .Diag_Error
	}

	st_path, stp_err := daemon.resolve_state_path(cfg.project_root, sanitized_sess, allocator, cache_rel)
	if stp_err != .None {
		_emit_browser_error(io_ctx, json_mode, "IO_ERROR", "error: failed to resolve daemon state path", sanitized_sess, allocator)
		return .IO_Error
	}
	defer delete(st_path, allocator)

	st, st_err := daemon.state_read(st_path, allocator)
	if st_err != .None {
		_emit_browser_error(io_ctx, json_mode, "IO_ERROR", "error: browser daemon started but state file is unreadable", sanitized_sess, allocator)
		return .IO_Error
	}
	defer daemon.daemon_state_destroy(&st)

	// P0-4: Execute initial --url navigation over IPC AFTER daemon signaled READY and propagate any failure!
	if len(cli_url) > 0 {
		if nav_code := _exec_initial_goto_over_ipc(st.sock_path, st.token, cli_url, e2e_cfg.navigation_timeout_ms, sanitized_sess, json_mode, io_ctx, allocator); nav_code != .Ok {
			return nav_code
		}
	}

	return _emit_browser_start_output(io_ctx.stdout, sanitized_sess, st.pid, st.sock_path, false, json_mode, allocator)
}

// Execute an initial `goto` over daemon IPC and surface any navigation failure with crisp diagnostics.
@(private = "file", require_results)
_exec_initial_goto_over_ipc :: proc(
	sock_path: string,
	token: string,
	url: string,
	nav_timeout_ms: int,
	session_name: string,
	json_mode: bool,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	nav_json := _build_goto_step_json(url, allocator)
	defer delete(nav_json, allocator)
	if len(nav_json) == 0 {
		_emit_browser_error(io_ctx, json_mode, driver.DIAG_X_ALLOC_FAILED, "error: out of memory", session_name, allocator)
		return .IO_Error
	}

	eff_to := nav_timeout_ms if nav_timeout_ms > 0 else 30_000
	resp, rerr := daemon.daemon_send_request(sock_path, token, "run_steps", nav_json, eff_to + 5000, allocator)
	if rerr != .None {
		msg := fmt.aprintf("error: failed to navigate to '%s' (daemon IPC failed)", url, allocator = allocator)
		_emit_browser_error(io_ctx, json_mode, "IPC_ERROR", msg, session_name, allocator)
		delete(msg, allocator)
		return .IO_Error
	}
	defer delete(resp, allocator)

	a: arena.Arena
	if arena.init(&a, {mode = .Growing_VM, reserve_size = 256 * mem.Kilobyte}) != nil {
		_emit_browser_error(io_ctx, json_mode, driver.DIAG_X_ALLOC_FAILED, "error: out of memory", session_name, allocator)
		return .IO_Error
	}
	defer arena.destroy(&a)

	sf := source.Source_File{text = resp}
	pr := json.parse(&a, &sf, nil, json.JSON_OPTIONS_STRICT)
	if pr.has_errors || pr.doc == nil || !pr.doc.has_root {
		msg := fmt.aprintf("error: invalid JSON response navigating to '%s'", url, allocator = allocator)
		_emit_browser_error(io_ctx, json_mode, "IPC_ERROR", msg, session_name, allocator)
		delete(msg, allocator)
		return .IO_Error
	}
	root_obj, rok := json.value_object(&pr.doc.root)
	if !rok {
		msg := fmt.aprintf("error: invalid JSON response navigating to '%s'", url, allocator = allocator)
		_emit_browser_error(io_ctx, json_mode, "IPC_ERROR", msg, session_name, allocator)
		delete(msg, allocator)
		return .IO_Error
	}
	ok_flag, _ := json.object_get_bool(root_obj, "ok")
	if ok_flag {
		if res_obj, has_res := json.object_get_object(root_obj, "result"); has_res {
			if passed, has_p := json.object_get_bool(res_obj, "passed"); !has_p || passed {
				return .Ok
			}
		} else {
			return .Ok
		}
	}

	err_code := ""
	err_msg := ""
	if res_obj, has_res := json.object_get_object(root_obj, "result"); has_res {
		if steps_arr, has_s := json.object_get_array(res_obj, "steps"); has_s && len(steps_arr) > 0 {
			if sobj, sok := json.value_object(&steps_arr[0]); sok {
				err_code, _ = json.object_get_string(sobj, "error_code")
				err_msg, _ = json.object_get_string(sobj, "error")
			}
		}
		if len(err_msg) == 0 {
			err_code, _ = json.object_get_string(res_obj, "error_code")
			err_msg, _ = json.object_get_string(res_obj, "error")
		}
	}
	if len(err_msg) == 0 {
		err_code, _ = json.object_get_string(root_obj, "code")
		err_msg, _ = json.object_get_string(root_obj, "error")
	}
	final_code := err_code if len(err_code) > 0 else driver.DIAG_X_CDP_FAILED
	detail := fmt.aprintf(
		"initial navigation to '%s' failed%s%s",
		url,
		": " if len(err_msg) > 0 else "",
		err_msg,
		allocator = allocator,
	)
	_emit_browser_error(io_ctx, json_mode, final_code, detail, session_name, allocator)
	delete(detail, allocator)
	return .Diag_Error
}

@(private = "file", require_results)
_emit_browser_start_output :: proc(
	w: io.Writer,
	session_name: string,
	pid: i32,
	sock_path: string,
	already_running: bool,
	json_mode: bool,
	allocator: mem.Allocator,
) -> Exit_Code {
	if json_mode {
		jw: cdp.JSON_Writer
		if cdp.jw_init(&jw, 256, allocator) != .None {
			return .IO_Error
		}
		defer cdp.jw_destroy(&jw)
		cdp.jw_begin_object(&jw)
		cdp.jw_kv_string(&jw, "type", "browser_start")
		cdp.jw_kv_bool(&jw, "ok", true)
		cdp.jw_kv_bool(&jw, "already_running", already_running)
		cdp.jw_kv_string(&jw, "session", session_name)
		cdp.jw_kv_int(&jw, "pid", i64(pid))
		cdp.jw_kv_string(&jw, "sock_path", sock_path)
		cdp.jw_end_object(&jw)
		if _write_str(w, cdp.jw_string(&jw)) != .None || _write_str(w, "\n") != .None {
			return .IO_Error
		}
		return .Ok
	}

	msg := fmt.aprintf(
		"ok: browser %s session=%s pid=%d\n",
		"already running" if already_running else "started",
		session_name,
		pid,
		allocator = allocator,
	)
	defer delete(msg, allocator)
	return .IO_Error if _write_str(w, msg) != .None else .Ok
}

// =============================================================================
// Subcommand: `mimir browser run [--steps <json> | --file <path> | <action> ...]`
// =============================================================================

@(private = "file", require_results)
_cmd_browser_run :: proc(
	args: []string,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	session_name := "default"
	explicit_cfg := ""
	steps_json := ""
	has_steps := false
	file_path := ""
	has_file := false
	has_timeout := false
	cli_timeout_ms := 0
	json_mode := _args_has_json_flag(args)
	end_of_flags := false

	pos, p_err := make([dynamic]string, 0, 8, allocator)
	if p_err != .None {
		_emit_browser_error(io_ctx, json_mode, driver.DIAG_X_ALLOC_FAILED, "error: out of memory", "", allocator)
		return .IO_Error
	}
	defer delete(pos)

	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		// Stop flag parsing once a positional shorthand action starts (so expressions/selectors
		// containing `-` or flags after action arguments don't collide).
		if !end_of_flags && len(pos) == 0 {
			if arg == "--" {
				end_of_flags = true
				continue
			}
			if arg == "-h" || arg == "--help" {
				err := _write_str(
					io_ctx.stdout,
					"usage: mimir browser run [flags] (--steps <json> | --file <path> | <action> [args...])\n" +
					"Execute steps on the live persistent browser session.\n" +
					"shorthand actions:\n" +
					"  goto <url> | reload | back | forward | viewport <preset|WxH>\n" +
					"  click <sel> | dblclick <sel> | hover <sel> | drag <src> <dst|dx dy> | scroll [sel] <dx> <dy> | check <sel> | uncheck <sel>\n" +
					"  fill <sel> <value> | type <sel> <text> | press <key> [sel] | select <sel> <val>\n" +
					"  set_cookie <name> <val> [url] | clear_cookies | get_cookies\n" +
					"  set_storage <local|session> <key> <val> | remove_storage <local|session> <key> | clear_storage [local|session|all]\n" +
					"  wait <ms|networkidle|sel> | wait_download [substr] | wait_popup | switch_tab <idx|latest|url_substr|url=...|title=...> | close_tab | tabs\n" +
					"  eval <expr> | snapshot [scope] | screenshot [out]\n" +
					"  expect <visible|hidden|text|text_contains|value|checked|unchecked|enabled|disabled|count|attr|url|url_contains|title|title_contains|eval|console_clean|network_ok|style|no_overflow> ...\n" +
					"flags:\n" +
					"  --session <name>   Named session (default: default)\n" +
					"  --steps <json>     Inline JSON step array or scenario object\n" +
					"  --file <path>      Run steps from a .e2e.toml file\n" +
					"  --timeout-ms <N>   IPC / step timeout override in ms\n" +
					"  --config <path>    Explicit path to mimir.toml\n" +
					"  --json             Output strict RFC 8259 JSONL\n" +
					"  -h, --help         Show help\n",
				)
				return .IO_Error if err != .None else .Ok
			}
			if arg == "--json" {
				json_mode = true
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--session"); matched {
				if !ok {
					_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--session' requires a non-empty name", "", allocator)
					return .Usage_Or_Config
				}
				session_name = val
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--steps"); matched {
				if !ok {
					_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--steps' requires a non-empty JSON string", "", allocator)
					return .Usage_Or_Config
				}
				steps_json = val
				has_steps = true
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--file"); matched {
				if !ok {
					_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--file' requires a non-empty scenario path", "", allocator)
					return .Usage_Or_Config
				}
				file_path = val
				has_file = true
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--timeout-ms"); matched {
				if !ok {
					_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--timeout-ms' requires a positive integer", "", allocator)
					return .Usage_Or_Config
				}
				v, pok := strconv.parse_int(val, 10)
				if !pok || v <= 0 || v > config.MAX_TEST_E2E_NAVIGATION_TIMEOUT_MS {
					msg := fmt.aprintf("error: invalid '--timeout-ms' value '%s'", val, allocator = allocator)
					_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", msg, "", allocator)
					delete(msg, allocator)
					return .Usage_Or_Config
				}
				has_timeout = true
				cli_timeout_ms = v
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--config"); matched {
				if !ok {
					_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--config' requires a non-empty path", "", allocator)
					return .Usage_Or_Config
				}
				explicit_cfg = val
				continue
			}
			if len(arg) > 0 && arg[0] == '-' {
				msg := fmt.aprintf("error: unknown flag '%s' for 'browser run'; run 'mimir browser run --help'", arg, allocator = allocator)
				_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", msg, "", allocator)
				delete(msg, allocator)
				return .Usage_Or_Config
			}
		} else if len(pos) > 0 && !end_of_flags {
			// Allow trailing `--json`, `--session`, `--timeout-ms`, or `--config` after shorthand arguments.
			if arg == "--json" {
				json_mode = true
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--session"); matched {
				if !ok {
					_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--session' requires a non-empty name", "", allocator)
					return .Usage_Or_Config
				}
				session_name = val
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--timeout-ms"); matched {
				if !ok {
					_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--timeout-ms' requires a positive integer", "", allocator)
					return .Usage_Or_Config
				}
				v, pok := strconv.parse_int(val, 10)
				if !pok || v <= 0 || v > config.MAX_TEST_E2E_NAVIGATION_TIMEOUT_MS {
					msg := fmt.aprintf("error: invalid '--timeout-ms' value '%s'", val, allocator = allocator)
					_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", msg, "", allocator)
					delete(msg, allocator)
					return .Usage_Or_Config
				}
				has_timeout = true
				cli_timeout_ms = v
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--config"); matched {
				if !ok {
					_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--config' requires a non-empty path", "", allocator)
					return .Usage_Or_Config
				}
				explicit_cfg = val
				continue
			}
		}

		if _, a_err := append(&pos, arg); a_err != .None {
			_emit_browser_error(io_ctx, json_mode, driver.DIAG_X_ALLOC_FAILED, "error: out of memory", "", allocator)
			return .IO_Error
		}
	}

	mode_count := (1 if has_steps else 0) + (1 if has_file else 0) + (1 if len(pos) > 0 else 0)
	if mode_count == 0 {
		_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", "error: 'browser run' requires --steps <json>, --file <path>, or a shorthand action (run 'mimir browser run --help')", "", allocator)
		return .Usage_Or_Config
	}
	if mode_count > 1 {
		_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", "error: cannot combine --steps, --file, and positional shorthand action", "", allocator)
		return .Usage_Or_Config
	}

	start_dir := io_ctx.cwd if len(io_ctx.cwd) > 0 else "."
	cfg, _, cfg_code := _load_browser_cli_config(explicit_cfg, start_dir, json_mode, session_name, io_ctx, allocator)
	if cfg_code != .Ok {
		return cfg_code
	}
	defer config.config_destroy(&cfg)

	// Parse & validate Scenario locally across ALL 3 modes, inject CLI --timeout-ms (P0-5),
	// resolve shorthand screenshot path relative to client cwd (P1-5), and always re-serialize
	// canonical single-line JSON before newline-delimited daemon IPC (P0-1)!
	sc: runner.Scenario
	if has_steps {
		parsed, msg, perr := runner.parse_scenario_json(steps_json, allocator)
		if perr != .None {
			err_s := msg if len(msg) > 0 else "error: invalid --steps JSON"
			_emit_browser_error(io_ctx, json_mode, _extract_diag_code(err_s, "VALIDATION_ERROR"), err_s, "", allocator)
			delete(msg, allocator)
			return .Usage_Or_Config
		}
		delete(msg, allocator)
		sc = parsed
	} else if has_file {
		resolved, owned, rok := _resolve_path_from_dir(start_dir, file_path, allocator)
		if !rok {
			msg := fmt.aprintf("error: failed to resolve file path '%s'", file_path, allocator = allocator)
			_emit_browser_error(io_ctx, json_mode, driver.DIAG_X_IO_ERROR, msg, "", allocator)
			delete(msg, allocator)
			return .IO_Error
		}
		defer if owned {
			delete(resolved, allocator)
		}
		loaded, msg, lerr := runner.load_scenario_file(resolved, allocator)
		if lerr != .None {
			err_s := msg if len(msg) > 0 else "error: failed to load scenario file"
			_emit_browser_error(io_ctx, json_mode, _extract_diag_code(err_s, "VALIDATION_ERROR"), err_s, "", allocator)
			delete(msg, allocator)
			return .Usage_Or_Config
		}
		delete(msg, allocator)
		sc = loaded
	} else {
		built, err_msg, bok := _build_shorthand_step_json(pos[:], allocator)
		if !bok {
			_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", err_msg, "", allocator)
			delete(err_msg, allocator)
			return .Usage_Or_Config
		}
		defer delete(built, allocator)

		// P1-5: Validate shorthand JSON through strict DSL parser locally (exit 2 on invalid args!).
		parsed, msg, perr := runner.parse_scenario_json(built, allocator)
		if perr != .None {
			err_s := msg if len(msg) > 0 else "error: invalid shorthand arguments"
			_emit_browser_error(io_ctx, json_mode, _extract_diag_code(err_s, "VALIDATION_ERROR"), err_s, "", allocator)
			delete(msg, allocator)
			return .Usage_Or_Config
		}
		delete(msg, allocator)
		sc = parsed

		// P1-5: Resolve `mimir browser run screenshot <path>` relative to client cwd!
		if len(sc.steps) == 1 && sc.steps[0].kind == .Screenshot && len(sc.steps[0].out) > 0 {
			res_out, owns_out, rok := _resolve_path_from_dir(start_dir, sc.steps[0].out, allocator)
			if !rok {
				runner.scenario_destroy(&sc)
				_emit_browser_error(io_ctx, json_mode, driver.DIAG_X_IO_ERROR, "error: failed to resolve screenshot output path", "", allocator)
				return .IO_Error
			}
			if owns_out {
				delete(sc.steps[0].out, sc.allocator)
				sc.steps[0].out = res_out
			}
		}
	}
	defer runner.scenario_destroy(&sc)

	// P0-5: Inject CLI --timeout-ms into scenario before serialization!
	if has_timeout {
		sc.timeout_ms = cli_timeout_ms
	}

	// Merge [test.e2e].ignore_console_errors and ignore_network_urls into scenario before daemon IPC.
	_merge_scenario_ignore_patterns(&sc.ignore_console_errors, cfg.test.e2e.ignore_console_errors, sc.allocator)
	_merge_scenario_ignore_patterns(&sc.ignore_network_urls, cfg.test.e2e.ignore_network_urls, sc.allocator)

	payload_json, sok := _serialize_scenario_to_json(&sc, allocator)
	if !sok {
		_emit_browser_error(io_ctx, json_mode, driver.DIAG_X_ALLOC_FAILED, "error: out of memory serializing scenario", "", allocator)
		return .IO_Error
	}
	defer delete(payload_json, allocator)

	sanitized_sess := daemon.sanitize_session_name(session_name, allocator)
	defer delete(sanitized_sess, allocator)

	cache_rel := cfg.workspace.cache_dir if len(cfg.workspace.cache_dir) > 0 else config.DEFAULT_WORKSPACE_CACHE_DIR
	st, live := _load_live_daemon_state(cfg.project_root, sanitized_sess, allocator, cache_dir = cache_rel)
	if !live {
		msg := fmt.aprintf("error: browser daemon is not running for session '%s'; run 'mimir browser start' first", sanitized_sess, allocator = allocator)
		_emit_browser_error(io_ctx, json_mode, "DAEMON_NOT_RUNNING", msg, sanitized_sess, allocator)
		delete(msg, allocator)
		return .Diag_Error
	}
	defer daemon.daemon_state_destroy(&st)

	// P0-5 & T7 P1-10: Scale IPC timeout cleanly so step timeouts fire on the daemon (exit 1)
	// rather than IPC disconnect (exit 3), taking `max` with canonical defaults when `sc.timeout_ms == 0`!
	step_to := cli_timeout_ms if has_timeout else (sc.timeout_ms if sc.timeout_ms > 0 else max(cfg.test.e2e.action_timeout_ms, config.DEFAULT_TEST_E2E_ACTION_TIMEOUT_MS))
	nav_to := cli_timeout_ms if has_timeout else (sc.timeout_ms if sc.timeout_ms > 0 else max(cfg.test.e2e.navigation_timeout_ms, config.DEFAULT_TEST_E2E_NAVIGATION_TIMEOUT_MS))
	exp_to := cli_timeout_ms if has_timeout else (sc.timeout_ms if sc.timeout_ms > 0 else max(cfg.test.e2e.expect_timeout_ms, config.DEFAULT_TEST_E2E_EXPECT_TIMEOUT_MS))
	total_step_ms := 0
	for &st_item in sc.steps {
		if st_item.timeout_ms > 0 {
			total_step_ms += st_item.timeout_ms
		} else if st_item.kind == .Goto || st_item.kind == .Reload || st_item.kind == .Back || st_item.kind == .Forward {
			total_step_ms += nav_to
		} else if st_item.kind == .Expect {
			total_step_ms += exp_to
		} else if st_item.kind == .Wait && st_item.ms > 0 {
			total_step_ms += st_item.ms
		} else {
			total_step_ms += step_to
		}
	}
	ipc_timeout := min(max(total_step_ms, max(nav_to, max(step_to, exp_to))) + 10_000, 600_000)

	resp, derr := daemon.daemon_send_request(st.sock_path, st.token, "run_steps", payload_json, ipc_timeout, allocator)
	if derr != .None {
		_emit_browser_error(io_ctx, json_mode, "IPC_ERROR", "error: browser daemon IPC failed", sanitized_sess, allocator)
		return .IO_Error
	}
	defer delete(resp, allocator)

	return _render_browser_run_response(resp, sanitized_sess, json_mode, io_ctx, allocator)
}

// =============================================================================
// Subcommand: `mimir browser snapshot`
// =============================================================================

@(private = "file", require_results)
_cmd_browser_snapshot :: proc(
	args: []string,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	session_name := "default"
	scope := ""
	interactive_only := false
	want_diff := false
	max_depth := 0
	max_bytes := 0
	explicit_cfg := ""
	json_mode := _args_has_json_flag(args)

	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "-h" || arg == "--help" {
			err := _write_str(
				io_ctx.stdout,
				"usage: mimir browser snapshot [flags]\n" +
				"Capture a compact Accessibility tree snapshot with @eN element refs.\n" +
				"flags:\n" +
				"  --session <name>       Named session (default: default)\n" +
				"  --scope <selector>     Scope snapshot to matching subtree\n" +
				"  -i, --interactive-only Include only interactive controls\n" +
				"  --diff                 Show compact line diff against previous snapshot in session\n" +
				"  --max-depth <N>        Maximum tree depth\n" +
				"  --max-bytes <N>        Maximum snapshot byte budget (default: 4096)\n" +
				"  --config <path>        Explicit path to mimir.toml\n" +
				"  --json                 Output strict RFC 8259 JSONL\n" +
				"  -h, --help             Show help\n",
			)
			return .IO_Error if err != .None else .Ok
		}
		if arg == "-i" || arg == "--interactive-only" {
			interactive_only = true
			continue
		}
		if arg == "--diff" {
			want_diff = true
			continue
		}
		if arg == "--json" {
			json_mode = true
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--session"); matched {
			if !ok {
				_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--session' requires a non-empty name", "", allocator)
				return .Usage_Or_Config
			}
			session_name = val
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--scope"); matched {
			if !ok {
				_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--scope' requires a non-empty selector", "", allocator)
				return .Usage_Or_Config
			}
			scope = val
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--max-depth"); matched {
			if !ok {
				_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--max-depth' requires a positive integer", "", allocator)
				return .Usage_Or_Config
			}
			v, pok := strconv.parse_int(val, 10)
			if !pok || v <= 0 || v > 256 {
				msg := fmt.aprintf("error: invalid '--max-depth' value '%s'", val, allocator = allocator)
				_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", msg, "", allocator)
				delete(msg, allocator)
				return .Usage_Or_Config
			}
			max_depth = v
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--max-bytes"); matched {
			if !ok {
				_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--max-bytes' requires a positive integer", "", allocator)
				return .Usage_Or_Config
			}
			v, pok := strconv.parse_int(val, 10)
			if !pok || v <= 0 || v > 1024 * 1024 {
				msg := fmt.aprintf("error: invalid '--max-bytes' value '%s'", val, allocator = allocator)
				_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", msg, "", allocator)
				delete(msg, allocator)
				return .Usage_Or_Config
			}
			max_bytes = v
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--config"); matched {
			if !ok {
				_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--config' requires a non-empty path", "", allocator)
				return .Usage_Or_Config
			}
			explicit_cfg = val
			continue
		}
		msg := fmt.aprintf("error: unexpected argument '%s' for 'browser snapshot'", arg, allocator = allocator)
		_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", msg, "", allocator)
		delete(msg, allocator)
		return .Usage_Or_Config
	}

	start_dir := io_ctx.cwd if len(io_ctx.cwd) > 0 else "."
	cfg, _, cfg_code := _load_browser_cli_config(explicit_cfg, start_dir, json_mode, session_name, io_ctx, allocator)
	if cfg_code != .Ok {
		return cfg_code
	}
	defer config.config_destroy(&cfg)

	sanitized_sess := daemon.sanitize_session_name(session_name, allocator)
	defer delete(sanitized_sess, allocator)

	cache_rel := cfg.workspace.cache_dir if len(cfg.workspace.cache_dir) > 0 else config.DEFAULT_WORKSPACE_CACHE_DIR
	st, live := _load_live_daemon_state(cfg.project_root, sanitized_sess, allocator, cache_dir = cache_rel)
	if !live {
		msg := fmt.aprintf("error: browser daemon is not running for session '%s'; run 'mimir browser start' first", sanitized_sess, allocator = allocator)
		_emit_browser_error(io_ctx, json_mode, "DAEMON_NOT_RUNNING", msg, sanitized_sess, allocator)
		delete(msg, allocator)
		return .Diag_Error
	}
	defer daemon.daemon_state_destroy(&st)

	jw: cdp.JSON_Writer
	if cdp.jw_init(&jw, 128, allocator) != .None {
		_emit_browser_error(io_ctx, json_mode, driver.DIAG_X_ALLOC_FAILED, "error: out of memory", sanitized_sess, allocator)
		return .IO_Error
	}
	defer cdp.jw_destroy(&jw)
	cdp.jw_begin_object(&jw)
	if len(scope) > 0 {
		cdp.jw_kv_string(&jw, "scope", scope)
	}
	if interactive_only {
		cdp.jw_kv_bool(&jw, "interactive_only", true)
	}
	if want_diff {
		cdp.jw_kv_bool(&jw, "diff", true)
	}
	if max_depth > 0 {
		cdp.jw_kv_int(&jw, "max_depth", i64(max_depth))
	}
	if max_bytes > 0 {
		cdp.jw_kv_int(&jw, "max_bytes", i64(max_bytes))
	}
	cdp.jw_end_object(&jw)

	resp, derr := daemon.daemon_send_request(st.sock_path, st.token, "snapshot", cdp.jw_string(&jw), 15_000, allocator)
	if derr != .None {
		_emit_browser_error(io_ctx, json_mode, "IPC_ERROR", "error: browser daemon IPC failed", sanitized_sess, allocator)
		return .IO_Error
	}
	defer delete(resp, allocator)

	a: arena.Arena
	if arena.init(&a, {mode = .Growing_VM, reserve_size = 512 * mem.Kilobyte}) != nil {
		_emit_browser_error(io_ctx, json_mode, driver.DIAG_X_ALLOC_FAILED, "error: out of memory", sanitized_sess, allocator)
		return .IO_Error
	}
	defer arena.destroy(&a)

	sf := source.Source_File{text = resp}
	pr := json.parse(&a, &sf, nil, json.JSON_OPTIONS_STRICT)
	if pr.has_errors || pr.doc == nil || !pr.doc.has_root {
		_emit_browser_error(io_ctx, json_mode, "IPC_ERROR", "error: invalid JSON response from browser daemon", sanitized_sess, allocator)
		return .IO_Error
	}
	root_obj, rok := json.value_object(&pr.doc.root)
	if !rok {
		_emit_browser_error(io_ctx, json_mode, "IPC_ERROR", "error: invalid JSON response from browser daemon", sanitized_sess, allocator)
		return .IO_Error
	}
	ok_flag, _ := json.object_get_bool(root_obj, "ok")
	if !ok_flag {
		err_code, _ := json.object_get_string(root_obj, "code")
		err_msg, _ := json.object_get_string(root_obj, "error")
		_emit_browser_error(io_ctx, json_mode, err_code, err_msg, sanitized_sess, allocator)
		return .Diag_Error
	}
	res_obj, res_ok := json.object_get_object(root_obj, "result")
	if !res_ok {
		_emit_browser_error(io_ctx, json_mode, "IPC_ERROR", "error: missing result from browser daemon", sanitized_sess, allocator)
		return .IO_Error
	}
	snap, _ := json.object_get_string(res_obj, "snapshot")
	is_diff, has_diff := json.object_get_bool(res_obj, "diff")
	changed, has_changed := json.object_get_bool(res_obj, "changed")
	is_initial, _ := json.object_get_bool(res_obj, "initial")
	if json_mode {
		ow: cdp.JSON_Writer
		if cdp.jw_init(&ow, len(snap) + 160, allocator) != .None {
			return .IO_Error
		}
		defer cdp.jw_destroy(&ow)
		cdp.jw_begin_object(&ow)
		cdp.jw_kv_string(&ow, "type", "snapshot")
		cdp.jw_kv_bool(&ow, "ok", true)
		cdp.jw_kv_string(&ow, "session", sanitized_sess)
		if want_diff || has_diff {
			cdp.jw_kv_bool(&ow, "diff", is_diff)
			cdp.jw_kv_bool(&ow, "changed", changed if has_changed else true)
			if is_initial {
				cdp.jw_kv_bool(&ow, "initial", true)
			}
		}
		cdp.jw_kv_string(&ow, "snapshot", snap)
		cdp.jw_end_object(&ow)
		if _write_str(io_ctx.stdout, cdp.jw_string(&ow)) != .None || _write_str(io_ctx.stdout, "\n") != .None {
			return .IO_Error
		}
		return .Ok
	}
	if want_diff && is_initial {
		if _write_str(io_ctx.stdout, "(initial snapshot)\n") != .None {
			return .IO_Error
		}
	}
	if _write_str(io_ctx.stdout, snap) != .None {
		return .IO_Error
	}
	if len(snap) > 0 && snap[len(snap) - 1] != '\n' {
		if _write_str(io_ctx.stdout, "\n") != .None {
			return .IO_Error
		}
	}
	return .Ok
}

// =============================================================================
// Subcommand: `mimir browser screenshot`
// =============================================================================

@(private = "file", require_results)
_cmd_browser_screenshot :: proc(
	args: []string,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	session_name := "default"
	out_path := ""
	selector := ""
	full_page := false
	img_format := "png"
	quality := 0
	explicit_cfg := ""
	json_mode := _args_has_json_flag(args)

	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "-h" || arg == "--help" {
			err := _write_str(
				io_ctx.stdout,
				"usage: mimir browser screenshot [flags]\n" +
				"Capture a PNG or JPEG screenshot from the live browser session.\n" +
				"flags:\n" +
				"  --session <name>     Named session (default: default)\n" +
				"  --out <path>         Workspace-confined output path (default: <cache_dir>/browser/screenshots/...)\n" +
				"  --selector <sel>     Capture clipped bounding box of matching element\n" +
				"  --full-page          Capture full scrollable document beyond viewport\n" +
				"  --format <png|jpeg>  Image format (default: png)\n" +
				"  --quality <1..100>   JPEG quality (default: 80)\n" +
				"  --config <path>      Explicit path to mimir.toml\n" +
				"  --json               Output strict RFC 8259 JSONL\n" +
				"  -h, --help           Show help\n",
			)
			return .IO_Error if err != .None else .Ok
		}
		if arg == "--full-page" {
			full_page = true
			continue
		}
		if arg == "--json" {
			json_mode = true
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--session"); matched {
			if !ok {
				_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--session' requires a non-empty name", "", allocator)
				return .Usage_Or_Config
			}
			session_name = val
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--out"); matched {
			if !ok {
				_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--out' requires a non-empty file path", "", allocator)
				return .Usage_Or_Config
			}
			out_path = val
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--selector"); matched {
			if !ok {
				_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--selector' requires a non-empty selector", "", allocator)
				return .Usage_Or_Config
			}
			selector = val
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--format"); matched {
			if !ok || (val != "png" && val != "jpeg" && val != "jpg") {
				_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--format' must be png or jpeg", "", allocator)
				return .Usage_Or_Config
			}
			img_format = val
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--quality"); matched {
			if !ok {
				_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--quality' requires integer 1..100", "", allocator)
				return .Usage_Or_Config
			}
			v, pok := strconv.parse_int(val, 10)
			if !pok || v < 1 || v > 100 {
				msg := fmt.aprintf("error: invalid '--quality' value '%s' (expected 1..100)", val, allocator = allocator)
				_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", msg, "", allocator)
				delete(msg, allocator)
				return .Usage_Or_Config
			}
			quality = v
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--config"); matched {
			if !ok {
				_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--config' requires a non-empty path", "", allocator)
				return .Usage_Or_Config
			}
			explicit_cfg = val
			continue
		}
		msg := fmt.aprintf("error: unexpected argument '%s' for 'browser screenshot'", arg, allocator = allocator)
		_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", msg, "", allocator)
		delete(msg, allocator)
		return .Usage_Or_Config
	}

	if full_page && len(selector) > 0 {
		_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--full-page' and '--selector' cannot be combined", "", allocator)
		return .Usage_Or_Config
	}

	start_dir := io_ctx.cwd if len(io_ctx.cwd) > 0 else "."
	cfg, _, cfg_code := _load_browser_cli_config(explicit_cfg, start_dir, json_mode, session_name, io_ctx, allocator)
	if cfg_code != .Ok {
		return cfg_code
	}
	defer config.config_destroy(&cfg)

	// Resolve relative `--out` against cwd cleanly before sending to daemon (which enforces confinement).
	resolved_out := ""
	owns_out := false
	if len(out_path) > 0 {
		r, o, ok := _resolve_path_from_dir(start_dir, out_path, allocator)
		if !ok {
			_emit_browser_error(io_ctx, json_mode, driver.DIAG_X_IO_ERROR, "error: failed to resolve '--out' path", "", allocator)
			return .IO_Error
		}
		resolved_out = r
		owns_out = o
	}
	defer if owns_out {
		delete(resolved_out, allocator)
	}

	sanitized_sess := daemon.sanitize_session_name(session_name, allocator)
	defer delete(sanitized_sess, allocator)

	cache_rel := cfg.workspace.cache_dir if len(cfg.workspace.cache_dir) > 0 else config.DEFAULT_WORKSPACE_CACHE_DIR
	st, live := _load_live_daemon_state(cfg.project_root, sanitized_sess, allocator, cache_dir = cache_rel)
	if !live {
		msg := fmt.aprintf("error: browser daemon is not running for session '%s'; run 'mimir browser start' first", sanitized_sess, allocator = allocator)
		_emit_browser_error(io_ctx, json_mode, "DAEMON_NOT_RUNNING", msg, sanitized_sess, allocator)
		delete(msg, allocator)
		return .Diag_Error
	}
	defer daemon.daemon_state_destroy(&st)

	jw: cdp.JSON_Writer
	if cdp.jw_init(&jw, 256, allocator) != .None {
		_emit_browser_error(io_ctx, json_mode, driver.DIAG_X_ALLOC_FAILED, "error: out of memory", sanitized_sess, allocator)
		return .IO_Error
	}
	defer cdp.jw_destroy(&jw)
	cdp.jw_begin_object(&jw)
	if len(resolved_out) > 0 {
		cdp.jw_kv_string(&jw, "out", resolved_out)
	}
	if len(selector) > 0 {
		cdp.jw_kv_string(&jw, "selector", selector)
	}
	if full_page {
		cdp.jw_kv_bool(&jw, "full_page", true)
	}
	cdp.jw_kv_string(&jw, "format", img_format)
	if quality > 0 {
		cdp.jw_kv_int(&jw, "quality", i64(quality))
	}
	cdp.jw_end_object(&jw)

	resp, derr := daemon.daemon_send_request(st.sock_path, st.token, "screenshot", cdp.jw_string(&jw), 20_000, allocator)
	if derr != .None {
		_emit_browser_error(io_ctx, json_mode, "IPC_ERROR", "error: browser daemon IPC failed", sanitized_sess, allocator)
		return .IO_Error
	}
	defer delete(resp, allocator)

	a: arena.Arena
	if arena.init(&a, {mode = .Growing_VM, reserve_size = 256 * mem.Kilobyte}) != nil {
		_emit_browser_error(io_ctx, json_mode, driver.DIAG_X_ALLOC_FAILED, "error: out of memory", sanitized_sess, allocator)
		return .IO_Error
	}
	defer arena.destroy(&a)

	sf := source.Source_File{text = resp}
	pr := json.parse(&a, &sf, nil, json.JSON_OPTIONS_STRICT)
	if pr.has_errors || pr.doc == nil || !pr.doc.has_root {
		_emit_browser_error(io_ctx, json_mode, "IPC_ERROR", "error: invalid JSON response from browser daemon", sanitized_sess, allocator)
		return .IO_Error
	}
	root_obj, rok := json.value_object(&pr.doc.root)
	if !rok {
		_emit_browser_error(io_ctx, json_mode, "IPC_ERROR", "error: invalid JSON response from browser daemon", sanitized_sess, allocator)
		return .IO_Error
	}
	ok_flag, _ := json.object_get_bool(root_obj, "ok")
	if !ok_flag {
		err_code, _ := json.object_get_string(root_obj, "code")
		err_msg, _ := json.object_get_string(root_obj, "error")
		_emit_browser_error(io_ctx, json_mode, err_code, err_msg, sanitized_sess, allocator)
		return .Diag_Error
	}
	res_obj, res_ok := json.object_get_object(root_obj, "result")
	if !res_ok {
		_emit_browser_error(io_ctx, json_mode, "IPC_ERROR", "error: missing result from browser daemon", sanitized_sess, allocator)
		return .IO_Error
	}
	saved_path, _ := json.object_get_string(res_obj, "path")

	if json_mode {
		ow: cdp.JSON_Writer
		if cdp.jw_init(&ow, len(saved_path) + 128, allocator) != .None {
			return .IO_Error
		}
		defer cdp.jw_destroy(&ow)
		cdp.jw_begin_object(&ow)
		cdp.jw_kv_string(&ow, "type", "screenshot")
		cdp.jw_kv_bool(&ow, "ok", true)
		cdp.jw_kv_string(&ow, "session", sanitized_sess)
		cdp.jw_kv_string(&ow, "path", saved_path)
		cdp.jw_end_object(&ow)
		if _write_str(io_ctx.stdout, cdp.jw_string(&ow)) != .None || _write_str(io_ctx.stdout, "\n") != .None {
			return .IO_Error
		}
		return .Ok
	}

	if _write_str(io_ctx.stdout, "ok: screenshot saved -> ") != .None ||
	   _write_str(io_ctx.stdout, saved_path) != .None ||
	   _write_str(io_ctx.stdout, "\n") != .None {
		return .IO_Error
	}
	return .Ok
}

// =============================================================================
// Subcommand: `mimir browser inspect <selector>`
// =============================================================================

@(private = "file", require_results)
_cmd_browser_inspect :: proc(
	args: []string,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	session_name := "default"
	selector := ""
	props := ""
	want_matched := false
	want_vars := false
	include_ua := false
	timeout_ms := 0
	explicit_cfg := ""
	json_mode := _args_has_json_flag(args)
	end_of_flags := false

	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if !end_of_flags {
			if arg == "--" {
				end_of_flags = true
				continue
			}
			if arg == "-h" || arg == "--help" {
				err := _write_str(
					io_ctx.stdout,
					"usage: mimir browser inspect <selector> [flags]\n" +
					"Inspect computed CSS styles, box model, overflow, matched cascade rules, and CSS variables.\n" +
					"flags:\n" +
					"  --props <preset|csv>   default|layout|box|type|colors|all or comma-separated CSS props (supports --*)\n" +
					"  --matched              Include matched CSS rules with source locations & cascade overrides\n" +
					"  --vars                 Include resolved CSS custom properties (--*)\n" +
					"  --include-ua           Include user-agent stylesheet rules in --matched output\n" +
					"  --session <name>       Named session (default: default)\n" +
					"  --timeout-ms <N>       CDP / IPC timeout override in ms\n" +
					"  --config <path>        Explicit path to mimir.toml\n" +
					"  --json                 Output strict RFC 8259 JSONL\n" +
					"  -h, --help             Show help\n",
				)
				return .IO_Error if err != .None else .Ok
			}
			if arg == "--matched" {
				want_matched = true
				continue
			}
			if arg == "--vars" {
				want_vars = true
				continue
			}
			if arg == "--include-ua" {
				include_ua = true
				continue
			}
			if arg == "--json" {
				json_mode = true
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--props"); matched {
				if !ok {
					_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--props' requires a preset or CSV property list", "", allocator)
					return .Usage_Or_Config
				}
				props = val
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--session"); matched {
				if !ok {
					_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--session' requires a non-empty name", "", allocator)
					return .Usage_Or_Config
				}
				session_name = val
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--timeout-ms"); matched {
				if !ok {
					_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--timeout-ms' requires a positive integer", "", allocator)
					return .Usage_Or_Config
				}
				v, pok := strconv.parse_int(val, 10)
				if !pok || v <= 0 || v > config.MAX_TEST_E2E_NAVIGATION_TIMEOUT_MS {
					msg := fmt.aprintf("error: invalid '--timeout-ms' value '%s'", val, allocator = allocator)
					_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", msg, "", allocator)
					delete(msg, allocator)
					return .Usage_Or_Config
				}
				timeout_ms = v
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--config"); matched {
				if !ok {
					_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--config' requires a non-empty path", "", allocator)
					return .Usage_Or_Config
				}
				explicit_cfg = val
				continue
			}
			if len(arg) > 0 && arg[0] == '-' {
				msg := fmt.aprintf("error: unexpected argument '%s' for 'browser inspect'", arg, allocator = allocator)
				_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", msg, "", allocator)
				delete(msg, allocator)
				return .Usage_Or_Config
			}
		}

		if len(selector) > 0 {
			msg := fmt.aprintf("error: unexpected extra positional argument '%s' for 'browser inspect'", arg, allocator = allocator)
			_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", msg, "", allocator)
			delete(msg, allocator)
			return .Usage_Or_Config
		}
		selector = arg
	}

	if len(strings.trim_space(selector)) == 0 {
		_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", "error: 'browser inspect' requires a <selector> argument", "", allocator)
		return .Usage_Or_Config
	}

	if len(props) > 0 {
		plist, _, pok := driver.parse_inspect_props_spec(props, allocator)
		for p in plist { delete(p, allocator) }
		delete(plist, allocator)
		if !pok {
			msg := fmt.aprintf("error: invalid '--props' value '%s'", props, allocator = allocator)
			_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", msg, "", allocator)
			delete(msg, allocator)
			return .Usage_Or_Config
		}
	}

	start_dir := io_ctx.cwd if len(io_ctx.cwd) > 0 else "."
	cfg, _, cfg_code := _load_browser_cli_config(explicit_cfg, start_dir, json_mode, session_name, io_ctx, allocator)
	if cfg_code != .Ok {
		return cfg_code
	}
	defer config.config_destroy(&cfg)

	sanitized_sess := daemon.sanitize_session_name(session_name, allocator)
	defer delete(sanitized_sess, allocator)

	cache_rel := cfg.workspace.cache_dir if len(cfg.workspace.cache_dir) > 0 else config.DEFAULT_WORKSPACE_CACHE_DIR
	st, live := _load_live_daemon_state(cfg.project_root, sanitized_sess, allocator, cache_dir = cache_rel)
	if !live {
		msg := fmt.aprintf("error: browser daemon is not running for session '%s'; run 'mimir browser start' first", sanitized_sess, allocator = allocator)
		_emit_browser_error(io_ctx, json_mode, "DAEMON_NOT_RUNNING", msg, sanitized_sess, allocator)
		delete(msg, allocator)
		return .Diag_Error
	}
	defer daemon.daemon_state_destroy(&st)

	ipc_timeout := (timeout_ms + 5000) if timeout_ms > 0 else 15_000
	resp, derr := daemon.daemon_inspect(
		st.sock_path,
		st.token,
		daemon.Inspect_Request{
			selector   = selector,
			props      = props,
			matched    = want_matched,
			vars       = want_vars,
			include_ua = include_ua,
			timeout_ms = timeout_ms,
			format     = "json" if json_mode else "text",
		},
		ipc_timeout,
		allocator,
	)
	if derr != .None {
		_emit_browser_error(io_ctx, json_mode, "IPC_ERROR", "error: browser daemon IPC failed", sanitized_sess, allocator)
		return .IO_Error
	}
	defer delete(resp, allocator)

	a: arena.Arena
	if arena.init(&a, {mode = .Growing_VM, reserve_size = 512 * mem.Kilobyte}) != nil {
		_emit_browser_error(io_ctx, json_mode, driver.DIAG_X_ALLOC_FAILED, "error: out of memory", sanitized_sess, allocator)
		return .IO_Error
	}
	defer arena.destroy(&a)

	sf := source.Source_File{text = resp}
	pr := json.parse(&a, &sf, nil, json.JSON_OPTIONS_STRICT)
	if pr.has_errors || pr.doc == nil || !pr.doc.has_root {
		_emit_browser_error(io_ctx, json_mode, "IPC_ERROR", "error: invalid JSON response from browser daemon", sanitized_sess, allocator)
		return .IO_Error
	}
	root_obj, rok := json.value_object(&pr.doc.root)
	if !rok {
		_emit_browser_error(io_ctx, json_mode, "IPC_ERROR", "error: invalid JSON response from browser daemon", sanitized_sess, allocator)
		return .IO_Error
	}
	ok_flag, _ := json.object_get_bool(root_obj, "ok")
	if !ok_flag {
		err_code, _ := json.object_get_string(root_obj, "code")
		err_msg, _ := json.object_get_string(root_obj, "error")
		_emit_browser_error(io_ctx, json_mode, err_code, err_msg, sanitized_sess, allocator)
		return .Diag_Error
	}
	res_obj, res_ok := json.object_get_object(root_obj, "result")
	if !res_ok {
		_emit_browser_error(io_ctx, json_mode, "IPC_ERROR", "error: missing result from browser daemon", sanitized_sess, allocator)
		return .IO_Error
	}

	if json_mode {
		data_raw := "{}"
		if dm, has_d := json.object_get(res_obj, "data"); has_d {
			sp := dm.value.span
			if int(sp.start) < int(sp.end) && int(sp.end) <= len(resp) {
				data_raw = resp[sp.start:sp.end]
			}
		}
		ow: cdp.JSON_Writer
		if cdp.jw_init(&ow, len(data_raw) + 128, allocator) != .None {
			return .IO_Error
		}
		defer cdp.jw_destroy(&ow)
		cdp.jw_begin_object(&ow)
		cdp.jw_kv_string(&ow, "type", "browser_inspect")
		cdp.jw_kv_bool(&ow, "ok", true)
		cdp.jw_kv_string(&ow, "session", sanitized_sess)
		cdp.jw_kv_raw(&ow, "result", data_raw)
		cdp.jw_end_object(&ow)
		if _write_str(io_ctx.stdout, cdp.jw_string(&ow)) != .None || _write_str(io_ctx.stdout, "\n") != .None {
			return .IO_Error
		}
		return .Ok
	}

	txt, _ := json.object_get_string(res_obj, "text")
	if _write_str(io_ctx.stdout, txt) != .None {
		return .IO_Error
	}
	if len(txt) > 0 && txt[len(txt) - 1] != '\n' {
		if _write_str(io_ctx.stdout, "\n") != .None {
			return .IO_Error
		}
	}
	return .Ok
}

// =============================================================================
// Subcommand: `mimir browser audit`
// =============================================================================

@(private = "file", require_results)
_cmd_browser_audit :: proc(
	args: []string,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	session_name := "default"
	selector := ""
	checks := ""
	max_issues := 0
	timeout_ms := 0
	explicit_cfg := ""
	json_mode := _args_has_json_flag(args)

	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "-h" || arg == "--help" {
			err := _write_str(
				io_ctx.stdout,
				"usage: mimir browser audit [flags]\n" +
				"Run a fast single-pass layout & contrast audit (overflow, zero_size, contrast, offscreen).\n" +
				"flags:\n" +
				"  --selector <sel>   Scope audit to subtree matched by locator\n" +
				"  --checks <csv>     Subset of checks: overflow,zero_size,contrast,offscreen (default: all)\n" +
				"  --max-issues <N>   Max reported issues (1..500, default: 50)\n" +
				"  --session <name>   Named session (default: default)\n" +
				"  --timeout-ms <N>   CDP / IPC timeout override in ms\n" +
				"  --config <path>    Explicit path to mimir.toml\n" +
				"  --json             Output strict RFC 8259 JSONL\n" +
				"  -h, --help         Show help\n",
			)
			return .IO_Error if err != .None else .Ok
		}
		if arg == "--json" {
			json_mode = true
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--selector"); matched {
			if !ok {
				_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--selector' requires a non-empty locator", "", allocator)
				return .Usage_Or_Config
			}
			selector = val
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--checks"); matched {
			if !ok {
				_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--checks' requires a non-empty CSV list", "", allocator)
				return .Usage_Or_Config
			}
			checks = val
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--max-issues"); matched {
			if !ok {
				_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--max-issues' requires an integer in 1..500", "", allocator)
				return .Usage_Or_Config
			}
			v, pok := strconv.parse_int(val, 10)
			if !pok || v < 1 || v > 500 {
				msg := fmt.aprintf("error: invalid '--max-issues' value '%s' (expected 1..500)", val, allocator = allocator)
				_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", msg, "", allocator)
				delete(msg, allocator)
				return .Usage_Or_Config
			}
			max_issues = v
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--session"); matched {
			if !ok {
				_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--session' requires a non-empty name", "", allocator)
				return .Usage_Or_Config
			}
			session_name = val
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--timeout-ms"); matched {
			if !ok {
				_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--timeout-ms' requires a positive integer", "", allocator)
				return .Usage_Or_Config
			}
			v, pok := strconv.parse_int(val, 10)
			if !pok || v <= 0 || v > config.MAX_TEST_E2E_NAVIGATION_TIMEOUT_MS {
				msg := fmt.aprintf("error: invalid '--timeout-ms' value '%s'", val, allocator = allocator)
				_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", msg, "", allocator)
				delete(msg, allocator)
				return .Usage_Or_Config
			}
			timeout_ms = v
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--config"); matched {
			if !ok {
				_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--config' requires a non-empty path", "", allocator)
				return .Usage_Or_Config
			}
			explicit_cfg = val
			continue
		}
		msg := fmt.aprintf("error: unexpected argument '%s' for 'browser audit'", arg, allocator = allocator)
		_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", msg, "", allocator)
		delete(msg, allocator)
		return .Usage_Or_Config
	}

	if len(checks) > 0 {
		_, _, _, _, bad_tok, cok := driver.parse_audit_checks_csv(checks)
		if !cok {
			msg := fmt.aprintf("error: invalid '--checks' entry '%s' (expected overflow,zero_size,contrast,offscreen)", bad_tok, allocator = allocator)
			_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", msg, "", allocator)
			delete(msg, allocator)
			return .Usage_Or_Config
		}
	}

	start_dir := io_ctx.cwd if len(io_ctx.cwd) > 0 else "."
	cfg, _, cfg_code := _load_browser_cli_config(explicit_cfg, start_dir, json_mode, session_name, io_ctx, allocator)
	if cfg_code != .Ok {
		return cfg_code
	}
	defer config.config_destroy(&cfg)

	sanitized_sess := daemon.sanitize_session_name(session_name, allocator)
	defer delete(sanitized_sess, allocator)

	cache_rel := cfg.workspace.cache_dir if len(cfg.workspace.cache_dir) > 0 else config.DEFAULT_WORKSPACE_CACHE_DIR
	st, live := _load_live_daemon_state(cfg.project_root, sanitized_sess, allocator, cache_dir = cache_rel)
	if !live {
		msg := fmt.aprintf("error: browser daemon is not running for session '%s'; run 'mimir browser start' first", sanitized_sess, allocator = allocator)
		_emit_browser_error(io_ctx, json_mode, "DAEMON_NOT_RUNNING", msg, sanitized_sess, allocator)
		delete(msg, allocator)
		return .Diag_Error
	}
	defer daemon.daemon_state_destroy(&st)

	ipc_timeout := (timeout_ms + 5000) if timeout_ms > 0 else 15_000
	resp, derr := daemon.daemon_audit(
		st.sock_path,
		st.token,
		daemon.Audit_Request{
			selector   = selector,
			checks     = checks,
			max_issues = max_issues,
			timeout_ms = timeout_ms,
			format     = "json" if json_mode else "text",
		},
		ipc_timeout,
		allocator,
	)
	if derr != .None {
		_emit_browser_error(io_ctx, json_mode, "IPC_ERROR", "error: browser daemon IPC failed", sanitized_sess, allocator)
		return .IO_Error
	}
	defer delete(resp, allocator)

	a: arena.Arena
	if arena.init(&a, {mode = .Growing_VM, reserve_size = 512 * mem.Kilobyte}) != nil {
		_emit_browser_error(io_ctx, json_mode, driver.DIAG_X_ALLOC_FAILED, "error: out of memory", sanitized_sess, allocator)
		return .IO_Error
	}
	defer arena.destroy(&a)

	sf := source.Source_File{text = resp}
	pr := json.parse(&a, &sf, nil, json.JSON_OPTIONS_STRICT)
	if pr.has_errors || pr.doc == nil || !pr.doc.has_root {
		_emit_browser_error(io_ctx, json_mode, "IPC_ERROR", "error: invalid JSON response from browser daemon", sanitized_sess, allocator)
		return .IO_Error
	}
	root_obj, rok := json.value_object(&pr.doc.root)
	if !rok {
		_emit_browser_error(io_ctx, json_mode, "IPC_ERROR", "error: invalid JSON response from browser daemon", sanitized_sess, allocator)
		return .IO_Error
	}
	ok_flag, _ := json.object_get_bool(root_obj, "ok")
	if !ok_flag {
		err_code, _ := json.object_get_string(root_obj, "code")
		err_msg, _ := json.object_get_string(root_obj, "error")
		_emit_browser_error(io_ctx, json_mode, err_code, err_msg, sanitized_sess, allocator)
		return .Diag_Error
	}
	res_obj, res_ok := json.object_get_object(root_obj, "result")
	if !res_ok {
		_emit_browser_error(io_ctx, json_mode, "IPC_ERROR", "error: missing result from browser daemon", sanitized_sess, allocator)
		return .IO_Error
	}

	if json_mode {
		total_i, _ := json.object_get_int(res_obj, "total_issues")
		data_raw := "{}"
		if dm, has_d := json.object_get(res_obj, "data"); has_d {
			sp := dm.value.span
			if int(sp.start) < int(sp.end) && int(sp.end) <= len(resp) {
				data_raw = resp[sp.start:sp.end]
			}
		}
		ow: cdp.JSON_Writer
		if cdp.jw_init(&ow, len(data_raw) + 128, allocator) != .None {
			return .IO_Error
		}
		defer cdp.jw_destroy(&ow)
		cdp.jw_begin_object(&ow)
		cdp.jw_kv_string(&ow, "type", "browser_audit")
		cdp.jw_kv_bool(&ow, "ok", true)
		cdp.jw_kv_string(&ow, "session", sanitized_sess)
		cdp.jw_kv_int(&ow, "total_issues", total_i)
		cdp.jw_kv_raw(&ow, "result", data_raw)
		cdp.jw_end_object(&ow)
		if _write_str(io_ctx.stdout, cdp.jw_string(&ow)) != .None || _write_str(io_ctx.stdout, "\n") != .None {
			return .IO_Error
		}
		return .Ok
	}

	txt, _ := json.object_get_string(res_obj, "text")
	if _write_str(io_ctx.stdout, txt) != .None {
		return .IO_Error
	}
	if len(txt) > 0 && txt[len(txt) - 1] != '\n' {
		if _write_str(io_ctx.stdout, "\n") != .None {
			return .IO_Error
		}
	}
	return .Ok
}

// =============================================================================
// Subcommand: `mimir browser status`
// =============================================================================

@(private = "file", require_results)
_cmd_browser_status :: proc(
	args: []string,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	session_name := "default"
	explicit_cfg := ""
	json_mode := _args_has_json_flag(args)

	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "-h" || arg == "--help" {
			err := _write_str(
				io_ctx.stdout,
				"usage: mimir browser status [--session <name>] [--config <path>] [--json]\n" +
				"Report whether a persistent browser daemon session is running.\n",
			)
			return .IO_Error if err != .None else .Ok
		}
		if arg == "--json" {
			json_mode = true
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--session"); matched {
			if !ok {
				_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--session' requires a non-empty name", "", allocator)
				return .Usage_Or_Config
			}
			session_name = val
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--config"); matched {
			if !ok {
				_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--config' requires a non-empty path", "", allocator)
				return .Usage_Or_Config
			}
			explicit_cfg = val
			continue
		}
		msg := fmt.aprintf("error: unexpected argument '%s' for 'browser status'", arg, allocator = allocator)
		_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", msg, "", allocator)
		delete(msg, allocator)
		return .Usage_Or_Config
	}

	start_dir := io_ctx.cwd if len(io_ctx.cwd) > 0 else "."
	cfg, _, cfg_code := _load_browser_cli_config(explicit_cfg, start_dir, json_mode, session_name, io_ctx, allocator)
	if cfg_code != .Ok {
		return cfg_code
	}
	defer config.config_destroy(&cfg)

	sanitized_sess := daemon.sanitize_session_name(session_name, allocator)
	defer delete(sanitized_sess, allocator)

	cache_rel := cfg.workspace.cache_dir if len(cfg.workspace.cache_dir) > 0 else config.DEFAULT_WORKSPACE_CACHE_DIR
	st, live := _load_live_daemon_state(cfg.project_root, sanitized_sess, allocator, cache_dir = cache_rel)
	if !live {
		if json_mode {
			jw: cdp.JSON_Writer
			if cdp.jw_init(&jw, 128, allocator) != .None {
				return .IO_Error
			}
			defer cdp.jw_destroy(&jw)
			cdp.jw_begin_object(&jw)
			cdp.jw_kv_string(&jw, "type", "browser_status")
			cdp.jw_kv_bool(&jw, "running", false)
			cdp.jw_kv_string(&jw, "session", sanitized_sess)
			cdp.jw_end_object(&jw)
			if _write_str(io_ctx.stdout, cdp.jw_string(&jw)) != .None || _write_str(io_ctx.stdout, "\n") != .None {
				return .IO_Error
			}
			return .Ok
		}
		msg := fmt.aprintf("browser: stopped (session=%s)\n", sanitized_sess, allocator = allocator)
		defer delete(msg, allocator)
		return .IO_Error if _write_str(io_ctx.stdout, msg) != .None else .Ok
	}
	defer daemon.daemon_state_destroy(&st)

	resp, derr := daemon.daemon_status(st.sock_path, st.token, 5000, allocator)
	if derr != .None {
		// P1-4: Distinguish `.Timeout` while PID is still alive (non-zombie) (`running: true, busy: true`) from dead/stopped!
		if derr == .Timeout && st.pid > 0 && daemon.is_pid_non_zombie(st.pid, allocator) {
			if json_mode {
				jw: cdp.JSON_Writer
				if cdp.jw_init(&jw, 192, allocator) != .None {
					return .IO_Error
				}
				defer cdp.jw_destroy(&jw)
				cdp.jw_begin_object(&jw)
				cdp.jw_kv_string(&jw, "type", "browser_status")
				cdp.jw_kv_bool(&jw, "running", true)
				cdp.jw_kv_bool(&jw, "busy", true)
				cdp.jw_kv_string(&jw, "session", sanitized_sess)
				cdp.jw_kv_int(&jw, "pid", i64(st.pid))
				cdp.jw_kv_string(&jw, "sock_path", st.sock_path)
				cdp.jw_end_object(&jw)
				if _write_str(io_ctx.stdout, cdp.jw_string(&jw)) != .None || _write_str(io_ctx.stdout, "\n") != .None {
					return .IO_Error
				}
				return .Ok
			}
			msg := fmt.aprintf("browser: running (busy) session=%s pid=%d\n", sanitized_sess, st.pid, allocator = allocator)
			defer delete(msg, allocator)
			return .IO_Error if _write_str(io_ctx.stdout, msg) != .None else .Ok
		}
		if json_mode {
			jw: cdp.JSON_Writer
			if cdp.jw_init(&jw, 128, allocator) != .None {
				return .IO_Error
			}
			defer cdp.jw_destroy(&jw)
			cdp.jw_begin_object(&jw)
			cdp.jw_kv_string(&jw, "type", "browser_status")
			cdp.jw_kv_bool(&jw, "running", false)
			cdp.jw_kv_string(&jw, "session", sanitized_sess)
			cdp.jw_end_object(&jw)
			if _write_str(io_ctx.stdout, cdp.jw_string(&jw)) != .None || _write_str(io_ctx.stdout, "\n") != .None {
				return .IO_Error
			}
			return .Ok
		}
		msg := fmt.aprintf("browser: stopped (session=%s)\n", sanitized_sess, allocator = allocator)
		defer delete(msg, allocator)
		return .IO_Error if _write_str(io_ctx.stdout, msg) != .None else .Ok
	}
	defer delete(resp, allocator)

	a: arena.Arena
	if arena.init(&a, {mode = .Growing_VM, reserve_size = 256 * mem.Kilobyte}) != nil {
		return .IO_Error
	}
	defer arena.destroy(&a)

	sf := source.Source_File{text = resp}
	pr := json.parse(&a, &sf, nil, json.JSON_OPTIONS_STRICT)
	pid := i64(st.pid)
	browser_running := false
	requests := i64(0)
	cur_url := ""
	tab_count := i64(0)
	tabs_raw := ""
	if !pr.has_errors && pr.doc != nil && pr.doc.has_root {
		if root_obj, rok := json.value_object(&pr.doc.root); rok {
			if res_obj, res_ok := json.object_get_object(root_obj, "result"); res_ok {
				if p, pok := json.object_get_int(res_obj, "pid"); pok {
					pid = p
				}
				browser_running, _ = json.object_get_bool(res_obj, "browser_running")
				requests, _ = json.object_get_int(res_obj, "requests")
				cur_url, _ = json.object_get_string(res_obj, "url")
				tab_count, _ = json.object_get_int(res_obj, "tab_count")
				if tm, has_tm := json.object_get(res_obj, "tabs"); has_tm {
					sp := tm.value.span
					if int(sp.start) < int(sp.end) && int(sp.end) <= len(resp) {
						tabs_raw = resp[sp.start:sp.end]
					}
				}
			}
		}
	}

	if json_mode {
		jw: cdp.JSON_Writer
		if cdp.jw_init(&jw, 256 + len(tabs_raw), allocator) != .None {
			return .IO_Error
		}
		defer cdp.jw_destroy(&jw)
		cdp.jw_begin_object(&jw)
		cdp.jw_kv_string(&jw, "type", "browser_status")
		cdp.jw_kv_bool(&jw, "running", true)
		cdp.jw_kv_string(&jw, "session", sanitized_sess)
		cdp.jw_kv_int(&jw, "pid", pid)
		cdp.jw_kv_bool(&jw, "browser_running", browser_running)
		cdp.jw_kv_int(&jw, "requests", requests)
		cdp.jw_kv_string(&jw, "url", cur_url)
		if tab_count > 0 {
			cdp.jw_kv_int(&jw, "tab_count", tab_count)
		}
		if len(tabs_raw) > 0 {
			cdp.jw_kv_raw(&jw, "tabs", tabs_raw)
		}
		cdp.jw_kv_string(&jw, "sock_path", st.sock_path)
		cdp.jw_end_object(&jw)
		if _write_str(io_ctx.stdout, cdp.jw_string(&jw)) != .None || _write_str(io_ctx.stdout, "\n") != .None {
			return .IO_Error
		}
		return .Ok
	}

	tabs_suffix := ""
	if tab_count > 1 {
		tabs_suffix = fmt.aprintf(" tabs=%d", tab_count, allocator = allocator)
	}
	defer delete(tabs_suffix, allocator)

	msg := fmt.aprintf(
		"browser: running session=%s pid=%d chrome=%s requests=%d%s%s%s\n",
		sanitized_sess,
		pid,
		"up" if browser_running else "idle",
		requests,
		tabs_suffix,
		" url=" if len(cur_url) > 0 else "",
		cur_url,
		allocator = allocator,
	)
	defer delete(msg, allocator)
	return .IO_Error if _write_str(io_ctx.stdout, msg) != .None else .Ok
}

// =============================================================================
// Subcommand: `mimir browser stop`
// =============================================================================

@(private = "file", require_results)
_cmd_browser_stop :: proc(
	args: []string,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	session_name := "default"
	explicit_cfg := ""
	json_mode := _args_has_json_flag(args)

	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "-h" || arg == "--help" {
			err := _write_str(
				io_ctx.stdout,
				"usage: mimir browser stop [--session <name>] [--config <path>] [--json]\n" +
				"Gracefully stop the running browser daemon and tear down Chrome.\n",
			)
			return .IO_Error if err != .None else .Ok
		}
		if arg == "--json" {
			json_mode = true
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--session"); matched {
			if !ok {
				_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--session' requires a non-empty name", "", allocator)
				return .Usage_Or_Config
			}
			session_name = val
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--config"); matched {
			if !ok {
				_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", "error: '--config' requires a non-empty path", "", allocator)
				return .Usage_Or_Config
			}
			explicit_cfg = val
			continue
		}
		msg := fmt.aprintf("error: unexpected argument '%s' for 'browser stop'", arg, allocator = allocator)
		_emit_browser_error(io_ctx, json_mode, "USAGE_ERROR", msg, "", allocator)
		delete(msg, allocator)
		return .Usage_Or_Config
	}

	start_dir := io_ctx.cwd if len(io_ctx.cwd) > 0 else "."
	cfg, _, cfg_code := _load_browser_cli_config(explicit_cfg, start_dir, json_mode, session_name, io_ctx, allocator)
	if cfg_code != .Ok {
		return cfg_code
	}
	defer config.config_destroy(&cfg)

	sanitized_sess := daemon.sanitize_session_name(session_name, allocator)
	defer delete(sanitized_sess, allocator)

	cache_rel := cfg.workspace.cache_dir if len(cfg.workspace.cache_dir) > 0 else config.DEFAULT_WORKSPACE_CACHE_DIR
	st, live := _load_live_daemon_state(cfg.project_root, sanitized_sess, allocator, cache_dir = cache_rel)
	if !live {
		if json_mode {
			jw: cdp.JSON_Writer
			if cdp.jw_init(&jw, 128, allocator) != .None {
				return .IO_Error
			}
			defer cdp.jw_destroy(&jw)
			cdp.jw_begin_object(&jw)
			cdp.jw_kv_string(&jw, "type", "browser_stop")
			cdp.jw_kv_bool(&jw, "stopped", true)
			cdp.jw_kv_bool(&jw, "was_running", false)
			cdp.jw_kv_string(&jw, "session", sanitized_sess)
			cdp.jw_end_object(&jw)
			if _write_str(io_ctx.stdout, cdp.jw_string(&jw)) != .None || _write_str(io_ctx.stdout, "\n") != .None {
				return .IO_Error
			}
			return .Ok
		}
		msg := fmt.aprintf("browser: already stopped (session=%s)\n", sanitized_sess, allocator = allocator)
		defer delete(msg, allocator)
		return .IO_Error if _write_str(io_ctx.stdout, msg) != .None else .Ok
	}
	defer daemon.daemon_state_destroy(&st)

	if !_stop_daemon_for_session(cfg.project_root, sanitized_sess, &st, allocator, cache_rel) {
		msg := fmt.aprintf("error: failed to terminate browser daemon pid=%d (session='%s')", st.pid, sanitized_sess, allocator = allocator)
		_emit_browser_error(io_ctx, json_mode, "IO_ERROR", msg, sanitized_sess, allocator)
		delete(msg, allocator)
		return .IO_Error
	}

	if json_mode {
		jw: cdp.JSON_Writer
		if cdp.jw_init(&jw, 128, allocator) != .None {
			return .IO_Error
		}
		defer cdp.jw_destroy(&jw)
		cdp.jw_begin_object(&jw)
		cdp.jw_kv_string(&jw, "type", "browser_stop")
		cdp.jw_kv_bool(&jw, "stopped", true)
		cdp.jw_kv_bool(&jw, "was_running", true)
		cdp.jw_kv_string(&jw, "session", sanitized_sess)
		cdp.jw_end_object(&jw)
		if _write_str(io_ctx.stdout, cdp.jw_string(&jw)) != .None || _write_str(io_ctx.stdout, "\n") != .None {
			return .IO_Error
		}
		return .Ok
	}

	msg := fmt.aprintf("ok: browser stopped (session=%s)\n", sanitized_sess, allocator = allocator)
	defer delete(msg, allocator)
	return .IO_Error if _write_str(io_ctx.stdout, msg) != .None else .Ok
}
