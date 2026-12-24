#+vet explicit-allocators
package mimir_cli

import "core:c"
import "core:fmt"
import "core:io"
import "core:math"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:sync"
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
@(private = "file")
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
					"  click <sel> | dblclick <sel> | hover <sel> | drag <src> <dst|dx dy> | check <sel> | uncheck <sel>\n" +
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

// =============================================================================
// Persistent Interactive Browser Daemon Server (`mimir browser _serve`)
// =============================================================================

@(private = "file")
g_cli_browser_signal_fd: i32 = -1

@(private = "file")
_cli_browser_sig_handler :: proc "c" (sig: posix.Signal) {
	_ = sig
	fd := sync.atomic_load_explicit(&g_cli_browser_signal_fd, .Acquire)
	if fd >= 0 {
		b: [1]u8 = {'s'}
		_ = posix.write(posix.FD(fd), &b[0], 1)
	}
}

@(private = "package")
_Browser_Daemon_Config :: struct {
	workspace_root:          string,
	cache_dir:               string,
	session_name:            string,
	initial_url:             string,
	viewport:                string,
	testid_attr:             string,
	idle_timeout_s:          int,
	action_timeout_ms:       int,
	navigation_timeout_ms:   int,
	expect_timeout_ms:       int,
	ready_pipe_fd:           i32,
	install_signal_handlers: bool,
	browser_opts:            bproc.Chrome_Options,
}

@(private = "package")
_Browser_Daemon :: struct {
	listen_fd:             posix.FD,
	lock_fd:               posix.FD,
	wake_r:                posix.FD,
	wake_w:                posix.FD,
	workspace_root:        string,
	cache_dir:             string,
	session_name:          string,
	state_path:            string,
	sock_path:             string,
	token:                 string,
	viewport:              string,
	active_recording_dir:  string,
	last_snapshot_text:    string,
	recording_seq:         u64,
	idle_timeout_ns:       i64,
	action_timeout_ms:     int,
	navigation_timeout_ms: int,
	expect_timeout_ms:     int,
	started_unix_ms:       i64,
	last_activity_ns:      i64,
	request_count:         i64,
	browser:               ^driver.Browser,
	session:               ^driver.Session,
	req_arena:             arena.Arena,
	req_arena_inited:      bool,
	sig_installed:         bool,
	old_term:              posix.sigaction_t,
	old_int:               posix.sigaction_t,
	stop:                  bool,
	allocator:             mem.Allocator,
}

@(private = "file")
_write_ready_pipe_error :: proc(fd: i32, msg: string) {
	if fd < 0 {
		return
	}
	buf: [248]u8 = ---
	copy(buf[0:4], "ERR:")
	w := 4
	max_body := len(buf) - 1 // leave room for '\n'
	for i in 0 ..< len(msg) {
		if w >= max_body {
			break
		}
		ch := msg[i]
		if ch == '\n' || ch == '\r' {
			ch = ' '
		}
		buf[w] = ch
		w += 1
	}
	buf[w] = '\n'
	w += 1
	_ = posix.write(posix.FD(fd), &buf[0], c.size_t(w))
	_ = posix.close(posix.FD(fd))
}

@(private = "file")
_wake_pipe_signaled :: proc(wake_r: posix.FD) -> bool {
	if wake_r < 0 {
		return false
	}
	b: [1]u8 = ---
	n := posix.read(wake_r, &b[0], 1)
	return n > 0
}

@(private = "package", require_results)
_browser_daemon_init :: proc(
	cfg: _Browser_Daemon_Config,
	allocator: mem.Allocator,
) -> (
	^_Browser_Daemon,
	string,
	daemon.Daemon_Error,
) {
	daemon.ignore_sigpipe()

	sess_name := daemon.sanitize_session_name(cfg.session_name, allocator)
	cache_root, browser_dir, bc_err := daemon.resolve_browser_cache_dirs(cfg.workspace_root, cfg.cache_dir, allocator)
	if bc_err != .None {
		delete(sess_name, allocator)
		return nil, "", bc_err
	}
	defer delete(cache_root, allocator)
	defer delete(browser_dir, allocator)
	daemon.ensure_cache_root_gitignore(cache_root, allocator)

	sock_path, _, serr := daemon.resolve_socket_path(cfg.workspace_root, sess_name, allocator, cfg.cache_dir)
	if serr != .None {
		delete(sess_name, allocator)
		return nil, "", serr
	}

	state_path, sterr := daemon.resolve_state_path(cfg.workspace_root, sess_name, allocator, cfg.cache_dir)
	if sterr != .None {
		delete(sock_path, allocator)
		delete(sess_name, allocator)
		return nil, "", sterr
	}

	lock_path, lperr := daemon.resolve_lock_path_from_state(state_path, allocator)
	if lperr != .None {
		delete(state_path, allocator)
		delete(sock_path, allocator)
		delete(sess_name, allocator)
		return nil, "", lperr
	}
	lock_fd, lferr := daemon.acquire_lock_file(lock_path, allocator)
	delete(lock_path, allocator)
	if lferr != .None {
		delete(state_path, allocator)
		delete(sock_path, allocator)
		delete(sess_name, allocator)
		return nil, "", lferr
	}

	if !daemon.cleanup_stale_daemon(state_path, sock_path, allocator) {
		daemon.release_lock_file(lock_fd)
		delete(state_path, allocator)
		delete(sock_path, allocator)
		delete(sess_name, allocator)
		return nil, "", .Already_Running
	}

	token, terr := daemon.generate_token(allocator)
	if terr != .None {
		daemon.release_lock_file(lock_fd)
		delete(state_path, allocator)
		delete(sock_path, allocator)
		delete(sess_name, allocator)
		return nil, "", terr
	}

	lfd, lerr := daemon.unix_listen(sock_path, allocator)
	if lerr != .None {
		delete(token, allocator)
		daemon.release_lock_file(lock_fd)
		delete(state_path, allocator)
		delete(sock_path, allocator)
		delete(sess_name, allocator)
		return nil, "", lerr
	}

	// P2: Atomic CLOEXEC+NONBLOCK pipe via Linux pipe2 (fcntl fallback on Darwin/BSD).
	wake_fds, pipe_ok := daemon.create_cloexec_pipe(true)
	if !pipe_ok {
		_ = posix.close(lfd)
		_ = os.remove(sock_path)
		delete(token, allocator)
		daemon.release_lock_file(lock_fd)
		delete(state_path, allocator)
		delete(sock_path, allocator)
		delete(sess_name, allocator)
		return nil, "", .IO_Error
	}

	// P1-7: Install SIGTERM/SIGINT handler BEFORE Chrome launch so early termination tears down Chrome cleanly!
	sig_installed := false
	old_term: posix.sigaction_t
	old_int: posix.sigaction_t
	if cfg.install_signal_handlers && wake_fds[1] >= 0 {
		sync.atomic_store_explicit(&g_cli_browser_signal_fd, i32(wake_fds[1]), .Release)
		act := posix.sigaction_t{sa_handler = _cli_browser_sig_handler}
		_ = posix.sigemptyset(&act.sa_mask)
		_ = posix.sigaction(.SIGTERM, &act, &old_term)
		_ = posix.sigaction(.SIGINT, &act, &old_int)
		sig_installed = true
	}

	restore_early_signals :: proc(installed: bool, wake_w: posix.FD, old_t, old_i: ^posix.sigaction_t) {
		if installed {
			_ = posix.sigaction(.SIGTERM, old_t, nil)
			_ = posix.sigaction(.SIGINT, old_i, nil)
			_ = sync.atomic_compare_exchange_strong_explicit(&g_cli_browser_signal_fd, i32(wake_w), -1, .Acq_Rel, .Acquire)
		}
	}

	// Launch persistent Chrome & persistent Session eagerly on the daemon main thread!
	vw, vh := 1280, 720
	dpr := 1.0
	mob := false
	if len(cfg.viewport) > 0 {
		if pw, ph, pdpr, pmob, pok := driver.parse_viewport_preset(cfg.viewport); pok {
			vw = pw
			vh = ph
			dpr = pdpr
			mob = pmob
		}
	}

	c_opts := cfg.browser_opts
	if c_opts.viewport_width <= 0 {
		c_opts.viewport_width = vw
	}
	if c_opts.viewport_height <= 0 {
		c_opts.viewport_height = vh
	}

	br, detail, berr := driver.browser_launch(c_opts, allocator)
	if berr != .None {
		restore_early_signals(sig_installed, wake_fds[1], &old_term, &old_int)
		_ = posix.close(wake_fds[0])
		_ = posix.close(wake_fds[1])
		_ = posix.close(lfd)
		_ = os.remove(sock_path)
		delete(token, allocator)
		daemon.release_lock_file(lock_fd)
		delete(state_path, allocator)
		delete(sock_path, allocator)
		delete(sess_name, allocator)
		return nil, detail, .Spawn_Failed
	}
	delete(detail, allocator)

	if sig_installed && _wake_pipe_signaled(wake_fds[0]) {
		driver.browser_close(br)
		restore_early_signals(sig_installed, wake_fds[1], &old_term, &old_int)
		_ = posix.close(wake_fds[0])
		_ = posix.close(wake_fds[1])
		_ = posix.close(lfd)
		_ = os.remove(sock_path)
		delete(token, allocator)
		daemon.release_lock_file(lock_fd)
		delete(state_path, allocator)
		delete(sock_path, allocator)
		delete(sess_name, allocator)
		interrupted, _ := strings.clone("interrupted by signal during Chrome launch", allocator)
		return nil, interrupted, .Spawn_Failed
	}

	action_to := cfg.action_timeout_ms if cfg.action_timeout_ms > 0 else config.DEFAULT_TEST_E2E_ACTION_TIMEOUT_MS
	nav_to := cfg.navigation_timeout_ms if cfg.navigation_timeout_ms > 0 else config.DEFAULT_TEST_E2E_NAVIGATION_TIMEOUT_MS
	expect_to := cfg.expect_timeout_ms if cfg.expect_timeout_ms > 0 else config.DEFAULT_TEST_E2E_EXPECT_TIMEOUT_MS

	// P1-2: Isolate daemon downloads per sanitized session name inside `<cache_dir>/browser/downloads/<session>`!
	session_downloads_dir := ""
	if len(browser_dir) > 0 {
		if dl_dir, djerr := filepath.join({browser_dir, "downloads", sess_name}, allocator); djerr == .None {
			session_downloads_dir = dl_dir
		}
	}
	defer delete(session_downloads_dir, allocator)

	sess, sess_err := driver.session_create(
		br.cdp,
		driver.Session_Options{
			viewport_width      = vw,
			viewport_height     = vh,
			device_scale_factor = dpr,
			mobile              = mob,
			default_timeout_ms  = action_to,
			workspace_root      = cfg.workspace_root,
			cache_dir           = cfg.cache_dir,
			downloads_dir       = session_downloads_dir,
			testid_attr         = cfg.testid_attr,
		},
		allocator,
	)
	if sess_err != .None {
		driver.browser_close(br)
		restore_early_signals(sig_installed, wake_fds[1], &old_term, &old_int)
		_ = posix.close(wake_fds[0])
		_ = posix.close(wake_fds[1])
		_ = posix.close(lfd)
		_ = os.remove(sock_path)
		delete(token, allocator)
		daemon.release_lock_file(lock_fd)
		delete(state_path, allocator)
		delete(sock_path, allocator)
		delete(sess_name, allocator)
		msg := fmt.aprintf("failed to create browser session (%s)", driver.driver_error_code(sess_err), allocator = allocator)
		return nil, msg, .Spawn_Failed
	}

	if sig_installed && _wake_pipe_signaled(wake_fds[0]) {
		driver.session_close(sess)
		driver.browser_close(br)
		restore_early_signals(sig_installed, wake_fds[1], &old_term, &old_int)
		_ = posix.close(wake_fds[0])
		_ = posix.close(wake_fds[1])
		_ = posix.close(lfd)
		_ = os.remove(sock_path)
		delete(token, allocator)
		daemon.release_lock_file(lock_fd)
		delete(state_path, allocator)
		delete(sock_path, allocator)
		delete(sess_name, allocator)
		interrupted, _ := strings.clone("interrupted by signal during session creation", allocator)
		return nil, interrupted, .Spawn_Failed
	}

	d, aerr := new(_Browser_Daemon, allocator)
	if aerr != .None {
		driver.session_close(sess)
		driver.browser_close(br)
		restore_early_signals(sig_installed, wake_fds[1], &old_term, &old_int)
		_ = posix.close(wake_fds[0])
		_ = posix.close(wake_fds[1])
		_ = posix.close(lfd)
		_ = os.remove(sock_path)
		delete(token, allocator)
		daemon.release_lock_file(lock_fd)
		delete(state_path, allocator)
		delete(sock_path, allocator)
		delete(sess_name, allocator)
		return nil, "", .Alloc_Failed
	}

	idle_s := cfg.idle_timeout_s if cfg.idle_timeout_s > 0 else daemon.DEFAULT_IDLE_TIMEOUT_S
	ws_clone, _ := strings.clone(cfg.workspace_root, allocator)
	cd_clone, _ := strings.clone(cfg.cache_dir, allocator)
	vp_clone, _ := strings.clone(cfg.viewport, allocator)
	now_tick := time.tick_now()._nsec
	started_ms := time.to_unix_nanoseconds(time.now()) / 1_000_000

	d^ = _Browser_Daemon{
		listen_fd             = lfd,
		lock_fd               = lock_fd,
		wake_r                = wake_fds[0],
		wake_w                = wake_fds[1],
		workspace_root        = ws_clone,
		cache_dir             = cd_clone,
		session_name          = sess_name,
		state_path            = state_path,
		sock_path             = sock_path,
		token                 = token,
		viewport              = vp_clone,
		idle_timeout_ns       = i64(idle_s) * i64(time.Second),
		action_timeout_ms     = action_to,
		navigation_timeout_ms = nav_to,
		expect_timeout_ms     = expect_to,
		started_unix_ms       = started_ms,
		last_activity_ns      = now_tick,
		browser               = br,
		session               = sess,
		sig_installed         = sig_installed,
		old_term              = old_term,
		old_int               = old_int,
		allocator             = allocator,
	}

	if arena.init(&d.req_arena, {mode = .Growing_VM, reserve_size = 1024 * mem.Kilobyte}) == nil {
		d.req_arena_inited = true
	}

	st := daemon.Daemon_State{
		pid             = i32(os.get_pid()),
		pgid            = i32(posix.getpgrp()),
		session_name    = d.session_name,
		sock_path       = d.sock_path,
		token           = d.token,
		ws_url          = br.chrome.ws_url if br.chrome != nil else "",
		started_unix_ms = d.started_unix_ms,
		idle_timeout_s  = idle_s,
	}
	if werr := daemon.state_write(d.state_path, &st, allocator); werr != .None {
		_browser_daemon_destroy(d)
		msg, _ := strings.clone("failed to write daemon state file", allocator)
		return nil, msg, werr
	}

	// P0-4: Signal parent ready pipe IMMEDIATELY once listening + Chrome + session + state file are ready
	// (BEFORE any initial URL navigation — `_cmd_browser_start` executes `--url` over IPC!).
	if cfg.ready_pipe_fd >= 0 {
		ready_msg := "READY\n"
		_ = posix.write(posix.FD(cfg.ready_pipe_fd), raw_data(ready_msg), c.size_t(len(ready_msg)))
		_ = posix.close(posix.FD(cfg.ready_pipe_fd))
	}

	return d, "", .None
}

@(private = "package")
_browser_daemon_request_stop :: proc(d: ^_Browser_Daemon) {
	if d == nil {
		return
	}
	sync.atomic_store_explicit(&d.stop, true, .Release)
	if d.wake_w >= 0 {
		b: [1]u8 = {'x'}
		_ = posix.write(d.wake_w, &b[0], 1)
	}
}

@(private = "package")
_browser_daemon_destroy :: proc(d: ^_Browser_Daemon) {
	if d == nil {
		return
	}
	_browser_daemon_request_stop(d)
	if d.sig_installed {
		_ = posix.sigaction(.SIGTERM, &d.old_term, nil)
		_ = posix.sigaction(.SIGINT, &d.old_int, nil)
		d.sig_installed = false
	}
	_ = sync.atomic_compare_exchange_strong_explicit(&g_cli_browser_signal_fd, i32(d.wake_w), -1, .Acq_Rel, .Acquire)

	if d.session != nil {
		driver.session_close(d.session)
		d.session = nil
	}
	if d.browser != nil {
		driver.browser_close(d.browser)
		d.browser = nil
	}
	if d.listen_fd >= 0 {
		_ = posix.close(d.listen_fd)
		d.listen_fd = -1
	}
	if d.wake_r >= 0 {
		_ = posix.close(d.wake_r)
		d.wake_r = -1
	}
	if d.wake_w >= 0 {
		_ = posix.close(d.wake_w)
		d.wake_w = -1
	}
	if len(d.sock_path) > 0 {
		_ = os.remove(d.sock_path)
	}
	if len(d.state_path) > 0 {
		_ = os.remove(d.state_path)
	}
	if d.lock_fd >= 0 {
		daemon.release_lock_file(d.lock_fd)
		d.lock_fd = -1
	}
	if d.req_arena_inited {
		arena.destroy(&d.req_arena)
		d.req_arena_inited = false
	}
	a := d.allocator
	delete(d.workspace_root, a)
	delete(d.cache_dir, a)
	delete(d.session_name, a)
	delete(d.state_path, a)
	delete(d.sock_path, a)
	delete(d.token, a)
	delete(d.viewport, a)
	delete(d.active_recording_dir, a)
	delete(d.last_snapshot_text, a)
	free(d, a)
}

@(private = "package")
_browser_daemon_run :: proc(d: ^_Browser_Daemon, install_signal_handlers: bool = false) {
	if d == nil {
		return
	}
	old_term: posix.sigaction_t
	old_int: posix.sigaction_t
	installed := false
	if install_signal_handlers && !d.sig_installed && d.wake_w >= 0 {
		sync.atomic_store_explicit(&g_cli_browser_signal_fd, i32(d.wake_w), .Release)
		act := posix.sigaction_t{sa_handler = _cli_browser_sig_handler}
		_ = posix.sigemptyset(&act.sa_mask)
		_ = posix.sigaction(.SIGTERM, &act, &old_term)
		_ = posix.sigaction(.SIGINT, &act, &old_int)
		installed = true
	}
	defer if installed {
		_ = posix.sigaction(.SIGTERM, &old_term, nil)
		_ = posix.sigaction(.SIGINT, &old_int, nil)
		_ = sync.atomic_compare_exchange_strong_explicit(&g_cli_browser_signal_fd, i32(d.wake_w), -1, .Acq_Rel, .Acquire)
	}

	for !sync.atomic_load_explicit(&d.stop, .Acquire) {
		now := time.tick_now()._nsec
		last := sync.atomic_load_explicit(&d.last_activity_ns, .Acquire)
		elapsed := now - last
		if d.idle_timeout_ns > 0 && elapsed >= d.idle_timeout_ns {
			break
		}

		poll_ms := 250
		if d.idle_timeout_ns > 0 {
			rem_ms := int((d.idle_timeout_ns - elapsed) / i64(time.Millisecond))
			if rem_ms <= 0 {
				break
			}
			poll_ms = min(poll_ms, rem_ms)
		}

		fds := [2]posix.pollfd{
			{fd = d.listen_fd, events = {.IN}},
			{fd = d.wake_r, events = {.IN}},
		}
		rc := posix.poll(&fds[0], 2, c.int(poll_ms))
		if rc < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			break
		}
		if rc == 0 {
			continue
		}
		if .IN in fds[1].revents || .HUP in fds[1].revents {
			break
		}
		if .IN in fds[0].revents {
			cfd := posix.accept(d.listen_fd, nil, nil)
			if cfd >= 0 {
				_ = posix.fcntl(cfd, .SETFD, c.int(posix.FD_CLOEXEC))
				daemon.set_socket_nosigpipe(cfd)
				_handle_daemon_client(d, cfd)
			}
		}
	}
}

@(private = "file", require_results)
_cmd_browser_serve :: proc(
	args: []string,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	ws_root := io_ctx.cwd if len(io_ctx.cwd) > 0 else "."
	cache_dir := config.DEFAULT_WORKSPACE_CACHE_DIR
	session_name := "default"
	browser_bin := ""
	viewport := config.DEFAULT_TEST_E2E_VIEWPORT
	testid_attr := config.DEFAULT_TEST_E2E_TESTID_ATTR
	idle_timeout_s := daemon.DEFAULT_IDLE_TIMEOUT_S
	launch_timeout_ms := config.DEFAULT_TEST_E2E_LAUNCH_TIMEOUT_MS
	action_timeout_ms := config.DEFAULT_TEST_E2E_ACTION_TIMEOUT_MS
	navigation_timeout_ms := config.DEFAULT_TEST_E2E_NAVIGATION_TIMEOUT_MS
	expect_timeout_ms := config.DEFAULT_TEST_E2E_EXPECT_TIMEOUT_MS
	headed := false
	no_sandbox := config.Test_E2E_No_Sandbox.Auto

	chrome_args, ca_err := make([dynamic]string, 0, 4, allocator)
	if ca_err != .None {
		return .IO_Error
	}
	defer delete(chrome_args)

	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "--headed" {
			headed = true
			continue
		}
		if arg == "--headless" {
			headed = false
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--workspace"); matched {
			if ok { ws_root = val }
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--cache-dir"); matched {
			if ok { cache_dir = val }
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--session"); matched {
			if ok { session_name = val }
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--browser"); matched {
			if ok { browser_bin = val }
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--viewport"); matched {
			if ok { viewport = val }
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--testid-attr"); matched {
			if ok { testid_attr = val }
			continue
		}
		if _, matched, _ := _parse_flag_value(args, &i, "--url"); matched {
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--idle-timeout"); matched {
			if ok {
				if v, pok := strconv.parse_int(val, 10); pok && v > 0 {
					idle_timeout_s = v
				}
			}
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--launch-timeout"); matched {
			if ok {
				if v, pok := strconv.parse_int(val, 10); pok && v > 0 {
					launch_timeout_ms = v
				}
			}
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--action-timeout"); matched {
			if ok {
				if v, pok := strconv.parse_int(val, 10); pok && v > 0 {
					action_timeout_ms = v
				}
			}
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--navigation-timeout"); matched {
			if ok {
				if v, pok := strconv.parse_int(val, 10); pok && v > 0 {
					navigation_timeout_ms = v
				}
			}
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--expect-timeout"); matched {
			if ok {
				if v, pok := strconv.parse_int(val, 10); pok && v > 0 {
					expect_timeout_ms = v
				}
			}
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--no-sandbox"); matched {
			if ok {
				if ns, nok := _parse_no_sandbox_flag(val); nok {
					no_sandbox = ns
				}
			}
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--chrome-arg"); matched {
			if ok {
				_, _ = append(&chrome_args, val)
			}
			continue
		}
	}

	ready_fd := i32(-1)
	if env_fd, has_fd := os.lookup_env_alloc("MIMIR_DAEMON_READY_FD", allocator); has_fd {
		if v, pok := strconv.parse_int(env_fd, 10); pok && v >= 3 {
			ready_fd = i32(v)
		}
		delete(env_fd, allocator)
	}

	d, init_detail, derr := _browser_daemon_init(
		_Browser_Daemon_Config{
			workspace_root          = ws_root,
			cache_dir               = cache_dir,
			session_name            = session_name,
			viewport                = viewport,
			testid_attr             = testid_attr,
			idle_timeout_s          = idle_timeout_s,
			action_timeout_ms       = action_timeout_ms,
			navigation_timeout_ms   = navigation_timeout_ms,
			expect_timeout_ms       = expect_timeout_ms,
			ready_pipe_fd           = ready_fd,
			install_signal_handlers = true,
			browser_opts            = bproc.Chrome_Options{
				browser_path       = browser_bin,
				extra_args         = chrome_args[:],
				sandbox            = _map_no_sandbox_to_proc_mode(no_sandbox),
				startup_timeout_ms = launch_timeout_ms,
				headed             = headed,
			},
		},
		allocator,
	)
	if derr != .None {
		if ready_fd >= 0 {
			err_msg := init_detail if len(init_detail) > 0 else fmt.tprintf("daemon init failed (%v)", derr)
			_write_ready_pipe_error(ready_fd, err_msg)
		}
		delete(init_detail, allocator)
		return .Diag_Error
	}
	delete(init_detail, allocator)
	defer _browser_daemon_destroy(d)

	_browser_daemon_run(d, install_signal_handlers = true)
	return .Ok
}

// P0-3: Verify Chrome process + CDP transport are still live; reap & clean dead state cleanly.
@(private = "file", require_results)
_daemon_check_browser_alive :: proc(d: ^_Browser_Daemon) -> bool {
	if d == nil {
		return false
	}
	alive := d.browser != nil &&
		d.session != nil &&
		d.browser.cdp != nil &&
		d.browser.chrome != nil &&
		!sync.atomic_load_explicit(&d.browser.cdp.closed, .Acquire) &&
		!bproc.try_wait(&d.browser.chrome.child)
	if !alive && (d.session != nil || d.browser != nil) {
		if d.session != nil {
			driver.session_close(d.session)
			d.session = nil
		}
		if d.browser != nil {
			driver.browser_close(d.browser)
			d.browser = nil
		}
	}
	return alive
}

// =============================================================================
// Daemon IPC Request Handler (Persistent Session Execution)
// =============================================================================

@(private = "file")
_daemon_write_err :: proc(fd: posix.FD, code, msg: string, allocator: mem.Allocator) {
	jw: cdp.JSON_Writer
	if cdp.jw_init(&jw, 160, allocator) != .None {
		return
	}
	defer cdp.jw_destroy(&jw)
	cdp.jw_begin_object(&jw)
	cdp.jw_kv_bool(&jw, "ok", false)
	cdp.jw_kv_string(&jw, "code", code)
	cdp.jw_kv_string(&jw, "error", msg)
	cdp.jw_end_object(&jw)
	_ = daemon.ipc_write_line(fd, cdp.jw_string(&jw), 3000)
}

@(private = "file")
_handle_daemon_client :: proc(d: ^_Browser_Daemon, client_fd: posix.FD) {
	defer _ = posix.close(client_fd)

	if !daemon.verify_peer_uid(client_fd) {
		_daemon_write_err(client_fd, "PEER_UID_MISMATCH", "peer UID rejected", d.allocator)
		return
	}

	line, rerr := daemon.ipc_read_line(client_fd, 5000, d.allocator)
	if rerr != .None {
		_daemon_write_err(client_fd, "READ_ERROR", "failed to read IPC request", d.allocator)
		return
	}
	defer delete(line, d.allocator)

	// P2: Reuse resettable daemon arena across IPC requests!
	if !d.req_arena_inited {
		if arena.init(&d.req_arena, {mode = .Growing_VM, reserve_size = 1024 * mem.Kilobyte}) != nil {
			_daemon_write_err(client_fd, "OOM", "arena init failed", d.allocator)
			return
		}
		d.req_arena_inited = true
	}
	arena.reset(&d.req_arena)

	sf := source.Source_File{text = line}
	pr := json.parse(&d.req_arena, &sf, nil, json.JSON_OPTIONS_STRICT)
	if pr.has_errors || pr.doc == nil || !pr.doc.has_root {
		_daemon_write_err(client_fd, "INVALID_JSON", "malformed JSON request", d.allocator)
		return
	}
	root_obj, rok := json.value_object(&pr.doc.root)
	if !rok {
		_daemon_write_err(client_fd, "INVALID_JSON", "expected JSON object", d.allocator)
		return
	}

	provided_token, has_tok := json.object_get_string(root_obj, "token")
	if !has_tok || !daemon.verify_token_constant_time(d.token, provided_token) {
		_daemon_write_err(client_fd, "UNAUTHORIZED", "invalid auth token", d.allocator)
		return
	}

	sync.atomic_store_explicit(&d.last_activity_ns, time.tick_now()._nsec, .Release)
	d.request_count += 1

	cmd, has_cmd := json.object_get_string(root_obj, "cmd")
	if !has_cmd || len(cmd) == 0 {
		_daemon_write_err(client_fd, "INVALID_CMD", "missing 'cmd'", d.allocator)
		return
	}

	jw: cdp.JSON_Writer
	if cdp.jw_init(&jw, 512, d.allocator) != .None {
		return
	}
	defer cdp.jw_destroy(&jw)

	switch cmd {
	case "ping":
		cdp.jw_begin_object(&jw)
		cdp.jw_kv_bool(&jw, "ok", true)
		cdp.jw_key(&jw, "result")
		cdp.jw_begin_object(&jw)
		cdp.jw_kv_bool(&jw, "pong", true)
		cdp.jw_kv_int(&jw, "pid", i64(os.get_pid()))
		cdp.jw_end_object(&jw)
		cdp.jw_end_object(&jw)
		_ = daemon.ipc_write_line(client_fd, cdp.jw_string(&jw), 3000)

	case "status":
		// P0-3 & P2: Verify Chrome/CDP liveness and reuse `list_tabs` metadata (avoiding duplicate location.href RPCs!).
		browser_alive := _daemon_check_browser_alive(d)
		cur_url := ""
		tabs_json := ""
		tab_count := 0
		if browser_alive {
			tabs, active_idx, terr := driver.list_tabs(d.session, d.allocator)
			if terr == .None {
				tab_count = len(tabs)
				if active_idx >= 0 && active_idx < len(tabs) {
					cur_url, _ = strings.clone(tabs[active_idx].url, d.allocator)
				}
				tw: cdp.JSON_Writer
				if cdp.jw_init(&tw, 256, d.allocator) == .None {
					cdp.jw_begin_array(&tw)
					for tab, i in tabs {
						cdp.jw_begin_object(&tw)
						cdp.jw_kv_int(&tw, "index", i64(i))
						cdp.jw_kv_bool(&tw, "active", i == active_idx)
						cdp.jw_kv_string(&tw, "target_id", tab.target_id)
						cdp.jw_kv_string(&tw, "url", tab.url)
						cdp.jw_kv_string(&tw, "title", tab.title)
						cdp.jw_end_object(&tw)
					}
					cdp.jw_end_array(&tw)
					if cdp.jw_ok(&tw) {
						tabs_json, _ = strings.clone(cdp.jw_string(&tw), d.allocator)
					}
					cdp.jw_destroy(&tw)
				}
				driver.tab_info_slice_destroy(tabs, d.allocator)
			}
			browser_alive = _daemon_check_browser_alive(d)
			if browser_alive && len(cur_url) == 0 {
				if u, uerr := driver.eval_string(d.session, "location.href", d.allocator, 2000); uerr == .None {
					cur_url = u
				} else {
					browser_alive = _daemon_check_browser_alive(d)
				}
			}
		}
		defer delete(cur_url, d.allocator)
		defer delete(tabs_json, d.allocator)

		cdp.jw_begin_object(&jw)
		cdp.jw_kv_bool(&jw, "ok", true)
		cdp.jw_key(&jw, "result")
		cdp.jw_begin_object(&jw)
		cdp.jw_kv_int(&jw, "pid", i64(os.get_pid()))
		cdp.jw_kv_string(&jw, "session_name", d.session_name)
		cdp.jw_kv_string(&jw, "sock_path", d.sock_path)
		cdp.jw_kv_bool(&jw, "browser_running", browser_alive)
		cdp.jw_kv_int(&jw, "requests", d.request_count)
		cdp.jw_kv_string(&jw, "url", cur_url)
		if tab_count > 0 {
			cdp.jw_kv_int(&jw, "tab_count", i64(tab_count))
		}
		if len(tabs_json) > 0 {
			cdp.jw_kv_raw(&jw, "tabs", tabs_json)
		}
		cdp.jw_end_object(&jw)
		cdp.jw_end_object(&jw)
		_ = daemon.ipc_write_line(client_fd, cdp.jw_string(&jw), 3000)

	case "shutdown":
		cdp.jw_begin_object(&jw)
		cdp.jw_kv_bool(&jw, "ok", true)
		cdp.jw_key(&jw, "result")
		cdp.jw_begin_object(&jw)
		cdp.jw_kv_bool(&jw, "stopping", true)
		cdp.jw_end_object(&jw)
		cdp.jw_end_object(&jw)
		_ = daemon.ipc_write_line(client_fd, cdp.jw_string(&jw), 3000)
		_browser_daemon_request_stop(d)

	case "snapshot":
		if !_daemon_check_browser_alive(d) {
			_daemon_write_err(client_fd, driver.DIAG_X_CDP_FAILED, "Chrome exited unexpectedly; restart with 'mimir browser start'", d.allocator)
			return
		}
		opts := driver.Snapshot_Options{}
		want_diff := false
		if p_obj, has_p := json.object_get_object(root_obj, "params"); has_p {
			if sc, ok := json.object_get_string(p_obj, "scope"); ok {
				opts.scope = sc
			}
			if io_b, ok := json.object_get_bool(p_obj, "interactive_only"); ok {
				opts.interactive_only = io_b
			}
			if db, ok := json.object_get_bool(p_obj, "diff"); ok {
				want_diff = db
			}
			if md, ok := json.object_get_int(p_obj, "max_depth"); ok && md > 0 {
				opts.max_depth = int(md)
			}
			if mb, ok := json.object_get_int(p_obj, "max_bytes"); ok && mb > 0 {
				opts.max_bytes = int(mb)
			}
		}
		snap, serr := driver.snapshot(d.session, opts, d.allocator)
		if serr != .None {
			detail := d.session.last_error_detail if len(d.session.last_error_detail) > 0 else "snapshot failed"
			_daemon_write_err(client_fd, driver.driver_error_code(serr), detail, d.allocator)
			return
		}
		defer delete(snap, d.allocator)

		if want_diff {
			if len(d.last_snapshot_text) == 0 {
				_daemon_set_last_snapshot(d, snap)
				cdp.jw_begin_object(&jw)
				cdp.jw_kv_bool(&jw, "ok", true)
				cdp.jw_key(&jw, "result")
				cdp.jw_begin_object(&jw)
				cdp.jw_kv_bool(&jw, "diff", false)
				cdp.jw_kv_bool(&jw, "changed", true)
				cdp.jw_kv_bool(&jw, "initial", true)
				cdp.jw_kv_string(&jw, "snapshot", snap)
				cdp.jw_end_object(&jw)
				cdp.jw_end_object(&jw)
				_ = daemon.ipc_write_line(client_fd, cdp.jw_string(&jw), 10_000)
			} else {
				diff_text, changed := _compute_compact_line_diff(d.last_snapshot_text, snap, d.allocator)
				defer delete(diff_text, d.allocator)
				_daemon_set_last_snapshot(d, snap)
				cdp.jw_begin_object(&jw)
				cdp.jw_kv_bool(&jw, "ok", true)
				cdp.jw_key(&jw, "result")
				cdp.jw_begin_object(&jw)
				cdp.jw_kv_bool(&jw, "diff", true)
				cdp.jw_kv_bool(&jw, "changed", changed)
				cdp.jw_kv_string(&jw, "snapshot", diff_text)
				cdp.jw_end_object(&jw)
				cdp.jw_end_object(&jw)
				_ = daemon.ipc_write_line(client_fd, cdp.jw_string(&jw), 10_000)
			}
		} else {
			_daemon_set_last_snapshot(d, snap)
			cdp.jw_begin_object(&jw)
			cdp.jw_kv_bool(&jw, "ok", true)
			cdp.jw_key(&jw, "result")
			cdp.jw_begin_object(&jw)
			cdp.jw_kv_string(&jw, "snapshot", snap)
			cdp.jw_end_object(&jw)
			cdp.jw_end_object(&jw)
			_ = daemon.ipc_write_line(client_fd, cdp.jw_string(&jw), 10_000)
		}

	case "screenshot":
		if !_daemon_check_browser_alive(d) {
			_daemon_write_err(client_fd, driver.DIAG_X_CDP_FAILED, "Chrome exited unexpectedly; restart with 'mimir browser start'", d.allocator)
			return
		}
		req_out := ""
		selector := ""
		full_page := false
		img_fmt := driver.Screenshot_Format.PNG
		quality := 0
		if p_obj, has_p := json.object_get_object(root_obj, "params"); has_p {
			if o, ok := json.object_get_string(p_obj, "out"); ok {
				req_out = o
			}
			if sel, ok := json.object_get_string(p_obj, "selector"); ok {
				selector = sel
			}
			if fp, ok := json.object_get_bool(p_obj, "full_page"); ok {
				full_page = fp
			}
			if fm, ok := json.object_get_string(p_obj, "format"); ok && (fm == "jpeg" || fm == "jpg") {
				img_fmt = .JPEG
			}
			if q, ok := json.object_get_int(p_obj, "quality"); ok && q > 0 {
				quality = int(q)
			}
		}

		final_out := ""
		if len(req_out) > 0 {
			c, _ := strings.clone(req_out, d.allocator)
			final_out = c
		} else {
			ext := "jpg" if img_fmt == .JPEG else "png"
			now_ms := time.to_unix_nanoseconds(time.now()) / 1_000_000
			fname := fmt.aprintf("shot-%d.%s", now_ms, ext, allocator = d.allocator)
			defer delete(fname, d.allocator)
			croot, bdir, berr := daemon.resolve_browser_cache_dirs(d.workspace_root, d.cache_dir, d.allocator)
			if berr != .None {
				_daemon_write_err(client_fd, driver.DIAG_X_ALLOC_FAILED, "out of memory", d.allocator)
				return
			}
			daemon.ensure_cache_root_gitignore(croot, d.allocator)
			delete(croot, d.allocator)
			joined, jerr := filepath.join({bdir, "screenshots", fname}, d.allocator)
			delete(bdir, d.allocator)
			if jerr != .None {
				_daemon_write_err(client_fd, driver.DIAG_X_ALLOC_FAILED, "out of memory", d.allocator)
				return
			}
			final_out = joined
		}
		defer delete(final_out, d.allocator)

		mode := driver.Screenshot_Mode.Viewport
		if full_page {
			mode = .Full_Page
		} else if len(selector) > 0 {
			mode = .Selector
		}
		serr := driver.screenshot(
			d.session,
			final_out,
			driver.Screenshot_Options{
				mode     = mode,
				format   = img_fmt,
				selector = selector,
				quality  = quality,
			},
		)
		if serr != .None {
			detail := d.session.last_error_detail if len(d.session.last_error_detail) > 0 else "screenshot failed"
			_daemon_write_err(client_fd, driver.driver_error_code(serr), detail, d.allocator)
			return
		}

		cdp.jw_begin_object(&jw)
		cdp.jw_kv_bool(&jw, "ok", true)
		cdp.jw_key(&jw, "result")
		cdp.jw_begin_object(&jw)
		cdp.jw_kv_string(&jw, "path", final_out)
		cdp.jw_end_object(&jw)
		cdp.jw_end_object(&jw)
		_ = daemon.ipc_write_line(client_fd, cdp.jw_string(&jw), 10_000)

	case "inspect":
		if !_daemon_check_browser_alive(d) {
			_daemon_write_err(client_fd, driver.DIAG_X_CDP_FAILED, "Chrome exited unexpectedly; restart with 'mimir browser start'", d.allocator)
			return
		}
		selector := ""
		opts := driver.Inspect_Options{}
		out_fmt := "text"
		if p_obj, has_p := json.object_get_object(root_obj, "params"); has_p {
			selector, _ = json.object_get_string(p_obj, "selector")
			opts.props, _ = json.object_get_string(p_obj, "props")
			opts.matched, _ = json.object_get_bool(p_obj, "matched")
			opts.vars, _ = json.object_get_bool(p_obj, "vars")
			opts.include_ua, _ = json.object_get_bool(p_obj, "include_ua")
			if to_i, has_to := json.object_get_int(p_obj, "timeout_ms"); has_to && to_i > 0 {
				opts.timeout_ms = int(to_i)
			}
			if fm, has_fm := json.object_get_string(p_obj, "format"); has_fm && len(fm) > 0 {
				out_fmt = fm
			}
		}
		if len(strings.trim_space(selector)) == 0 {
			_daemon_write_err(client_fd, "INVALID_PARAMS", "missing 'selector'", d.allocator)
			return
		}
		if out_fmt != "text" && out_fmt != "json" {
			_daemon_write_err(client_fd, "INVALID_PARAMS", "invalid 'format' (expected text|json)", d.allocator)
			return
		}
		ir, ierr := driver.inspect_element(d.session, selector, opts, d.allocator)
		if ierr != .None {
			detail := d.session.last_error_detail if len(d.session.last_error_detail) > 0 else "inspect failed"
			_daemon_write_err(client_fd, driver.driver_error_code(ierr), detail, d.allocator)
			return
		}
		defer driver.inspect_result_destroy(&ir)

		cdp.jw_begin_object(&jw)
		cdp.jw_kv_bool(&jw, "ok", true)
		cdp.jw_key(&jw, "result")
		cdp.jw_begin_object(&jw)
		cdp.jw_kv_string(&jw, "format", out_fmt)
		if out_fmt == "json" {
			js := driver.format_inspect_json(&ir, d.allocator)
			defer delete(js, d.allocator)
			cdp.jw_kv_raw(&jw, "data", js)
		} else {
			txt := driver.format_inspect_text(&ir, d.allocator)
			defer delete(txt, d.allocator)
			cdp.jw_kv_string(&jw, "text", txt)
		}
		cdp.jw_end_object(&jw)
		cdp.jw_end_object(&jw)
		_ = daemon.ipc_write_line(client_fd, cdp.jw_string(&jw), 10_000)

	case "audit":
		if !_daemon_check_browser_alive(d) {
			_daemon_write_err(client_fd, driver.DIAG_X_CDP_FAILED, "Chrome exited unexpectedly; restart with 'mimir browser start'", d.allocator)
			return
		}
		opts := driver.Audit_Options{}
		out_fmt := "text"
		if p_obj, has_p := json.object_get_object(root_obj, "params"); has_p {
			opts.selector, _ = json.object_get_string(p_obj, "selector")
			opts.checks, _ = json.object_get_string(p_obj, "checks")
			if mi, has_mi := json.object_get_int(p_obj, "max_issues"); has_mi && mi > 0 {
				opts.max_issues = int(mi)
			}
			if to_i, has_to := json.object_get_int(p_obj, "timeout_ms"); has_to && to_i > 0 {
				opts.timeout_ms = int(to_i)
			}
			if fm, has_fm := json.object_get_string(p_obj, "format"); has_fm && len(fm) > 0 {
				out_fmt = fm
			}
		}
		if out_fmt != "text" && out_fmt != "json" {
			_daemon_write_err(client_fd, "INVALID_PARAMS", "invalid 'format' (expected text|json)", d.allocator)
			return
		}
		ar, aerr := driver.audit_layout(d.session, opts, d.allocator)
		if aerr != .None {
			detail := d.session.last_error_detail if len(d.session.last_error_detail) > 0 else "audit failed"
			_daemon_write_err(client_fd, driver.driver_error_code(aerr), detail, d.allocator)
			return
		}
		defer driver.audit_result_destroy(&ar)

		cdp.jw_begin_object(&jw)
		cdp.jw_kv_bool(&jw, "ok", true)
		cdp.jw_key(&jw, "result")
		cdp.jw_begin_object(&jw)
		cdp.jw_kv_string(&jw, "format", out_fmt)
		cdp.jw_kv_int(&jw, "total_issues", i64(ar.total_issues))
		if out_fmt == "json" {
			js := driver.format_audit_json(&ar, d.allocator)
			defer delete(js, d.allocator)
			cdp.jw_kv_raw(&jw, "data", js)
		} else {
			txt := driver.format_audit_text(&ar, d.allocator)
			defer delete(txt, d.allocator)
			cdp.jw_kv_string(&jw, "text", txt)
		}
		cdp.jw_end_object(&jw)
		cdp.jw_end_object(&jw)
		_ = daemon.ipc_write_line(client_fd, cdp.jw_string(&jw), 10_000)

	case "run_steps":
		if !_daemon_check_browser_alive(d) {
			_daemon_write_err(client_fd, driver.DIAG_X_CDP_FAILED, "Chrome exited unexpectedly; restart with 'mimir browser start'", d.allocator)
			return
		}
		params_val, has_p := json.object_get(root_obj, "params")
		if !has_p {
			_daemon_write_err(client_fd, "INVALID_PARAMS", "missing 'params'", d.allocator)
			return
		}
		pspan := params_val.value.span
		if int(pspan.start) >= int(pspan.end) || int(pspan.end) > len(line) {
			_daemon_write_err(client_fd, "INVALID_PARAMS", "invalid params span", d.allocator)
			return
		}
		params_raw := line[pspan.start:pspan.end]
		sc, msg, perr := runner.parse_scenario_json(params_raw, d.allocator)
		if perr != .None {
			_daemon_write_err(client_fd, "VALIDATION_ERROR", msg, d.allocator)
			delete(msg, d.allocator)
			return
		}
		delete(msg, d.allocator)
		defer runner.scenario_destroy(&sc)

		_exec_daemon_steps_and_reply(d, &sc, client_fd)

	case:
		_daemon_write_err(client_fd, "UNKNOWN_CMD", cmd, d.allocator)
	}
}

@(private = "file")
_exec_daemon_steps_and_reply :: proc(
	d: ^_Browser_Daemon,
	sc: ^runner.Scenario,
	client_fd: posix.FD,
) {
	alloc := d.allocator
	t0 := time.tick_now()
	def_to := sc.timeout_ms if sc.timeout_ms > 0 else d.action_timeout_ms
	nav_to := sc.timeout_ms if sc.timeout_ms > 0 else d.navigation_timeout_ms
	exp_to := sc.timeout_ms if sc.timeout_ms > 0 else d.expect_timeout_ms

	// P1-1: Apply scenario-level viewport and media emulation overrides when specified!
	if len(sc.viewport) > 0 {
		if verr := driver.set_viewport_preset(d.session, sc.viewport); verr != .None {
			detail := d.session.last_error_detail if len(d.session.last_error_detail) > 0 else "failed to apply scenario viewport"
			_daemon_write_err(client_fd, driver.driver_error_code(verr), detail, alloc)
			return
		}
	}
	if len(sc.color_scheme) > 0 || len(sc.reduced_motion) > 0 {
		if merr := driver.set_media(d.session, sc.color_scheme, sc.reduced_motion); merr != .None {
			detail := d.session.last_error_detail if len(d.session.last_error_detail) > 0 else "failed to apply scenario media emulation"
			_daemon_write_err(client_fd, driver.driver_error_code(merr), detail, alloc)
			return
		}
	}

	// P1-4 & T7 P1-5: Capture per-tab monotonic ring sequence baselines BEFORE executing steps
	// so `fail_on_console_error` / `fail_on_network_error` aggregate delta errors across ALL tabs
	// (including Tab 0, popups opened mid-run, and tabs closed mid-run)!
	tel_baseline := driver.capture_telemetry_baseline(d.session, alloc)
	defer driver.telemetry_baseline_destroy(&tel_baseline)

	step_results, sr_err := make([dynamic]runner.Step_Result, 0, len(sc.steps), alloc)
	if sr_err != .None {
		_daemon_write_err(client_fd, driver.DIAG_X_ALLOC_FAILED, "out of memory", alloc)
		return
	}
	defer {
		for st in step_results {
			delete(st.action, alloc)
			delete(st.name, alloc)
			delete(st.error_code, alloc)
			delete(st.error_msg, alloc)
			delete(st.output, alloc)
			delete(st.artifact_path, alloc)
		}
		delete(step_results)
	}

	passed := true
	passed_steps := 0
	failed_step := -1
	run_err_code := ""
	run_err_msg := ""
	defer delete(run_err_msg, alloc)

	for &st in sc.steps {
		sr := _daemon_exec_single_step(
			d,
			&st,
			sc.base_url,
			def_to,
			nav_to,
			exp_to,
			sc.ignore_console_errors,
			sc.ignore_network_urls,
			alloc,
		)
		_, _ = append(&step_results, sr)
		if sr.ok {
			passed_steps += 1
		} else {
			passed = false
			failed_step = st.index
			break
		}
	}

	// Always compute delta JS & network telemetry across ALL tabs (applying ignore filters)
	// so every `mimir browser run` surfaces inline `js_errors`/`net_errors` immediately!
	js_err_total := 0
	net_err_total := 0
	js_error_tail, _ := make([dynamic]string, 0, 3, alloc)
	net_error_tail, _ := make([dynamic]string, 0, 3, alloc)
	defer {
		for s_it in js_error_tail { delete(s_it, alloc) }
		delete(js_error_tail)
		for s_it in net_error_tail { delete(s_it, alloc) }
		delete(net_error_tail)
	}

	if _daemon_check_browser_alive(d) {
		delta_cons, delta_excs, delta_nets := driver.collect_session_telemetry_since(d.session, &tel_baseline, alloc)
		defer cdp.console_snapshot_destroy(delta_cons, alloc)
		defer cdp.exception_snapshot_destroy(delta_excs, alloc)
		defer cdp.network_snapshot_destroy(delta_nets, alloc)

		delta_con_err_cnt := 0
		delta_exc_cnt := 0
		fail_con_err_cnt := 0
		first_js_err := ""
		first_fail_con_err := ""
		for ce in delta_cons {
			if ce.level != "error" {
				continue
			}
			if runner.is_console_entry_ignored(ce, sc.ignore_console_errors, sc.ignore_network_urls) {
				continue
			}
			fail_con_err_cnt += 1
			if len(first_fail_con_err) == 0 {
				first_fail_con_err = ce.text
			}
			// Do not double-count Chrome's synthetic `Log.entryAdded(source="network")` 404/500 messages
			// inside inline `js_errors` (those are surfaced with method+URL+status in `net_errors`!).
			if ce.source == "network" {
				continue
			}
			delta_con_err_cnt += 1
			if len(first_js_err) == 0 {
				first_js_err = ce.text
			}
			if len(js_error_tail) < 3 {
				_, _ = append(&js_error_tail, _compact_error_snippet(ce.text, alloc))
			}
		}
		for ex in delta_excs {
			if runner.matches_any_ignore_pattern(ex.text, sc.ignore_console_errors) {
				continue
			}
			delta_exc_cnt += 1
			if len(first_js_err) == 0 {
				first_js_err = ex.text
			}
			if len(first_fail_con_err) == 0 {
				first_fail_con_err = ex.text
			}
			if len(js_error_tail) < 3 {
				_, _ = append(&js_error_tail, _compact_error_snippet(ex.text, alloc))
			}
		}
		js_err_total = delta_con_err_cnt + delta_exc_cnt

		first_net_url := ""
		first_net_status := i64(0)
		for ne in delta_nets {
			if runner.matches_any_ignore_pattern(ne.url, sc.ignore_network_urls) {
				continue
			}
			net_err_total += 1
			if len(first_net_url) == 0 {
				first_net_url = ne.url
				first_net_status = ne.status
			}
			if len(net_error_tail) < 3 {
				entry_s := ""
				if ne.status > 0 {
					entry_s = fmt.aprintf("%s %s status=%d", ne.method, ne.url, ne.status, allocator = alloc)
				} else if len(ne.error_text) > 0 {
					entry_s = fmt.aprintf("%s %s err=%s", ne.method, ne.url, ne.error_text, allocator = alloc)
				} else {
					entry_s = fmt.aprintf("%s %s failed", ne.method, ne.url, allocator = alloc)
				}
				compact_net := _compact_error_snippet(entry_s, alloc)
				delete(entry_s, alloc)
				_, _ = append(&net_error_tail, compact_net)
			}
		}

		// P1-4: Enforce `fail_on_console_error` and `fail_on_network_error` across ALL attached + closed tabs!
		if passed && sc.fail_on_console_error && (fail_con_err_cnt > 0 || delta_exc_cnt > 0) {
			passed = false
			run_err_code = runner.DIAG_X_CONSOLE_ERROR
			run_err_msg = fmt.aprintf(
				"fail_on_console_error: %d console error(s), %d exception(s); first=%q",
				fail_con_err_cnt,
				delta_exc_cnt,
				first_fail_con_err,
				allocator = alloc,
			)
		}

		if passed && sc.fail_on_network_error && net_err_total > 0 {
			passed = false
			run_err_code = runner.DIAG_X_NETWORK_ERROR
			run_err_msg = fmt.aprintf(
				"fail_on_network_error: %d failed/4xx+ request(s); first=%s (status=%d)",
				net_err_total,
				first_net_url,
				first_net_status,
				allocator = alloc,
			)
		}
	}

	cur_url := ""
	if _daemon_check_browser_alive(d) {
		if u, uerr := driver.eval_string(d.session, "location.href", alloc, 2000); uerr == .None {
			cur_url = u
		}
	}
	defer delete(cur_url, alloc)

	dur_ms := f64(time.tick_since(t0)) / f64(time.Millisecond)

	jw: cdp.JSON_Writer
	if cdp.jw_init(&jw, 1024, alloc) != .None {
		return
	}
	defer cdp.jw_destroy(&jw)

	cdp.jw_begin_object(&jw)
	cdp.jw_kv_bool(&jw, "ok", passed)
	cdp.jw_key(&jw, "result")
	cdp.jw_begin_object(&jw)
	cdp.jw_kv_bool(&jw, "passed", passed)
	cdp.jw_kv_int(&jw, "passed_steps", i64(passed_steps))
	cdp.jw_kv_int(&jw, "total_steps", i64(len(sc.steps)))
	cdp.jw_kv_int(&jw, "failed_step", i64(failed_step))
	cdp.jw_kv_float(&jw, "duration_ms", dur_ms)
	cdp.jw_kv_string(&jw, "url", cur_url)
	cdp.jw_kv_int(&jw, "js_errors", i64(js_err_total))
	cdp.jw_kv_int(&jw, "net_errors", i64(net_err_total))
	if len(js_error_tail) > 0 {
		cdp.jw_key(&jw, "js_error_tail")
		cdp.jw_begin_array(&jw)
		for s_it in js_error_tail { cdp.jw_string_val(&jw, s_it) }
		cdp.jw_end_array(&jw)
	}
	if len(net_error_tail) > 0 {
		cdp.jw_key(&jw, "net_error_tail")
		cdp.jw_begin_array(&jw)
		for s_it in net_error_tail { cdp.jw_string_val(&jw, s_it) }
		cdp.jw_end_array(&jw)
	}
	if !passed && len(run_err_code) > 0 {
		cdp.jw_kv_string(&jw, "error_code", run_err_code)
		cdp.jw_kv_string(&jw, "error", run_err_msg)
	}
	cdp.jw_key(&jw, "steps")
	cdp.jw_begin_array(&jw)
	for sr in step_results {
		cdp.jw_begin_object(&jw)
		cdp.jw_kv_int(&jw, "index", i64(sr.index))
		cdp.jw_kv_string(&jw, "action", sr.action)
		if len(sr.name) > 0 {
			cdp.jw_kv_string(&jw, "name", sr.name)
		}
		cdp.jw_kv_bool(&jw, "ok", sr.ok)
		cdp.jw_kv_float(&jw, "duration_ms", sr.duration_ms)
		if len(sr.output) > 0 {
			cdp.jw_kv_string(&jw, "output", sr.output)
		}
		if len(sr.artifact_path) > 0 {
			cdp.jw_kv_string(&jw, "artifact", sr.artifact_path)
		}
		if !sr.ok {
			cdp.jw_kv_string(&jw, "error_code", sr.error_code)
			cdp.jw_kv_string(&jw, "error", sr.error_msg)
		}
		cdp.jw_end_object(&jw)
	}
	cdp.jw_end_array(&jw)
	cdp.jw_end_object(&jw)
	cdp.jw_end_object(&jw)

	_ = daemon.ipc_write_line(client_fd, cdp.jw_string(&jw), 10_000)
}

// Interruptible sleep for daemon `wait` steps: polls `d.wake_r` up to `ms` (capped at MAX_WAIT_MS)
// so SIGTERM/SIGINT or daemon stop wakes immediately without freezing the daemon.
// Returns true if full duration elapsed, false if interrupted by stop/signal.
@(private = "package", require_results)
_daemon_interruptible_sleep_ms :: proc(d: ^_Browser_Daemon, ms: int) -> bool {
	if ms <= 0 {
		return true
	}
	clamped := min(ms, runner.MAX_WAIT_MS)
	deadline := time.tick_add(time.tick_now(), time.Duration(clamped) * time.Millisecond)
	for {
		if d != nil && sync.atomic_load_explicit(&d.stop, .Acquire) {
			return false
		}
		rem_ns := time.tick_diff(time.tick_now(), deadline)
		if rem_ns <= 0 {
			return true
		}
		wait_ms := c.int(min(max(i64(1), i64(rem_ns / time.Millisecond)), i64(250)))
		if d != nil && d.wake_r >= 0 {
			pfd := posix.pollfd{fd = d.wake_r, events = {.IN}}
			rc := posix.poll(&pfd, 1, wait_ms)
			if rc > 0 {
				sync.atomic_store_explicit(&d.stop, true, .Release)
				return false
			}
			if rc < 0 && posix.errno() != .EINTR {
				return false
			}
		} else {
			time.sleep(time.Duration(wait_ms) * time.Millisecond)
		}
	}
}

@(private = "file", require_results)
_daemon_exec_single_step :: proc(
	d: ^_Browser_Daemon,
	st: ^runner.Step,
	base_url: string,
	action_timeout_ms: int,
	nav_timeout_ms: int,
	expect_timeout_ms: int,
	ignore_console_errors: []string,
	ignore_network_urls: []string,
	allocator: mem.Allocator,
) -> runner.Step_Result {
	s := d.session
	driver.clear_session_error(s)

	t0 := time.tick_now()
	act_c, _ := strings.clone(runner.step_kind_name(st.kind), allocator)
	name_c, _ := strings.clone(st.name, allocator)
	res := runner.Step_Result{
		index  = st.index,
		action = act_c,
		name   = name_c,
	}

	def_for_kind := action_timeout_ms
	#partial switch st.kind {
	case .Goto, .Reload, .Back, .Forward:
		def_for_kind = nav_timeout_ms
	case .Expect:
		def_for_kind = expect_timeout_ms
	}
	timeout := st.timeout_ms if st.timeout_ms > 0 else def_for_kind
	derr := driver.Driver_Error.None
	custom_code := ""
	custom_err := ""

	switch st.kind {
	case .Goto:
		full_url := runner.resolve_url(base_url, st.url, allocator)
		defer delete(full_url, allocator)
		derr = driver.goto(s, full_url, _parse_wait_until_str(st.wait_until), timeout)
	case .Reload:
		derr = driver.reload(s, _parse_wait_until_str(st.wait_until), timeout)
	case .Back:
		derr = driver.back(s, timeout)
	case .Forward:
		derr = driver.forward(s, timeout)
	case .Viewport:
		if len(st.preset) > 0 {
			derr = driver.set_viewport_preset(s, st.preset)
		} else {
			derr = driver.set_viewport(s, st.width, st.height)
		}
	case .Media:
		derr = driver.set_media(s, st.color_scheme, st.reduced_motion)
	case .Click:
		derr = driver.click(s, st.selector, timeout)
	case .Dblclick:
		derr = driver.dblclick(s, st.selector, timeout)
	case .Hover:
		derr = driver.hover(s, st.selector, timeout)
	case .Drag:
		btn, _ := driver.parse_drag_button(st.button)
		dopts := driver.Drag_Options{
			button = btn,
			steps  = st.drag_steps,
		}
		if len(st.target) > 0 {
			derr = driver.drag_and_drop(s, st.selector, st.target, timeout, dopts)
		} else {
			derr = driver.drag_by_offset(s, st.selector, st.dx, st.dy, timeout, dopts)
		}
	case .Fill:
		val := st.value if len(st.value) > 0 else st.text
		derr = driver.fill(s, st.selector, val, timeout)
	case .Type:
		txt := st.text if len(st.text) > 0 else st.value
		derr = driver.type_text(s, st.selector, txt, st.delay_ms, timeout)
	case .Press:
		derr = driver.press(s, st.key, st.selector, timeout)
	case .Select:
		derr = driver.select_option(s, st.selector, st.value, timeout)
	case .Check:
		derr = driver.check(s, st.selector, timeout)
	case .Uncheck:
		derr = driver.uncheck(s, st.selector, timeout)
	case .Upload:
		derr = driver.upload(s, st.selector, st.files, timeout)
	case .Scroll:
		derr = driver.scroll(s, st.dx, st.dy, st.selector, timeout)
	case .Dialog:
		accept := st.accept if st.has_accept else true
		driver.dialog(s, accept, st.prompt_text, st.has_prompt_text)
	case .Wait:
		if st.state == "networkidle" {
			derr = driver.wait_for_network_idle(s, 500, timeout)
		} else if len(st.selector) > 0 {
			derr = driver.wait_for_selector(s, st.selector, _parse_sel_wait_state(st.state), timeout)
		} else if len(st.url) > 0 {
			derr = driver.wait_for_url(s, st.url, !st.exact, timeout)
		} else if len(st.text) > 0 {
			derr = driver.wait_for_text(s, st.text, timeout)
		} else if st.ms > 0 {
			if !_daemon_interruptible_sleep_ms(d, st.ms) {
				derr = .Timeout
				custom_code = "E_BROWSER_INTERRUPTED"
				custom_err = "wait interrupted by daemon shutdown signal"
			}
		}
	case .Wait_Download:
		dl, dl_err := driver.wait_download(s, st.filename_contains, i64(st.min_bytes), timeout, allocator)
		if dl_err != .None {
			derr = dl_err
		} else {
			res.output = runner.format_download_result_json(&dl, allocator)
			res.artifact_path, _ = strings.clone(dl.saved_path, allocator)
		}
		driver.download_result_destroy(&dl)
	case .Wait_Popup:
		tab, perr := driver.wait_popup(s, timeout, allocator)
		if perr != .None {
			derr = perr
		} else {
			res.output = runner.format_tab_info_json(&tab, allocator)
		}
		driver.tab_info_destroy(&tab, allocator)
	case .Switch_Tab:
		derr = driver.switch_tab(
			s,
			driver.Switch_Tab_Options{
				index          = st.tab_index,
				has_index      = st.has_tab_index,
				url_contains   = st.url_contains,
				title_contains = st.title_contains,
				latest         = st.latest,
			},
		)
	case .Close_Tab:
		derr = driver.close_tab(s)
	case .Tabs:
		tabs_json, terr := driver.list_tabs_json(s, allocator)
		if terr != .None {
			derr = terr
		} else {
			res.output = tabs_json
		}
	case .Set_Cookie:
		cookie_url := ""
		if len(st.url) > 0 {
			cookie_url = runner.resolve_url(base_url, st.url, allocator)
		}
		defer delete(cookie_url, allocator)
		derr = driver.set_cookie(
			s,
			driver.Cookie_Input{
				name        = st.name,
				value       = st.value,
				url         = cookie_url,
				domain      = st.domain,
				path        = st.cookie_path,
				same_site   = st.same_site,
				expires     = st.expires,
				http_only   = st.http_only,
				secure      = st.secure,
				has_expires = st.has_expires,
			},
		)
	case .Clear_Cookies:
		derr = driver.clear_cookies(s)
	case .Get_Cookies:
		urls_arr: [1]string
		urls_slice: []string
		owned_u := ""
		if len(st.url) > 0 {
			owned_u = runner.resolve_url(base_url, st.url, allocator)
			urls_arr[0] = owned_u
			urls_slice = urls_arr[:]
		}
		defer delete(owned_u, allocator)
		cjson, cerr := driver.get_cookies(s, urls_slice, allocator)
		if cerr != .None {
			derr = cerr
		} else {
			res.output = cjson
		}
	case .Set_Storage:
		derr = driver.set_storage(s, st.storage_kind, st.key, st.value)
	case .Remove_Storage:
		derr = driver.remove_storage(s, st.storage_kind, st.key)
	case .Clear_Storage:
		derr = driver.clear_storage(s, st.storage_kind)
	case .Expect:
		// P0-2: Reuse hardened runner.exec_expect_auto_retry (hard_err + ambiguous .Hidden + negate guards)!
		ok, code, msg := runner.exec_expect_auto_retry(s, st, timeout, allocator, ignore_console_errors, ignore_network_urls)
		if !ok {
			derr = .Timeout
			custom_code = code
			custom_err = msg
		}
	case .Mock:
		derr = driver.mock_add(
			s,
			driver.Mock_Rule{
				url_pattern  = st.url,
				method       = st.method,
				content_type = st.content_type,
				body         = st.body,
				body_json    = st.body_json,
				body_file    = st.body_file,
				fail_reason  = st.fail_reason,
				headers      = st.headers,
				status       = st.status if st.status > 0 else 200,
				delay_ms     = st.delay_ms,
				times        = st.times,
			},
		)
	case .Unmock:
		derr = driver.mock_clear(s, st.url)
	case .Eval:
		out, eerr := driver.eval_json(s, st.expr, allocator, timeout)
		if eerr != .None {
			derr = eerr
		} else {
			res.output = out
		}
	case .Snapshot:
		snap, serr := driver.snapshot(
			s,
			driver.Snapshot_Options{
				interactive_only = st.interactive_only,
				scope            = st.scope,
				max_depth        = st.max_depth,
				max_bytes        = st.max_bytes,
			},
			allocator,
		)
		if serr != .None {
			derr = serr
		} else {
			_daemon_set_last_snapshot(d, snap)
			res.output = snap
		}
	case .Screenshot:
		fmt_k := driver.Screenshot_Format.JPEG if (st.format == "jpeg" || st.format == "jpg") else .PNG
		out_path := ""
		if len(st.out) > 0 {
			out_path, _ = strings.clone(st.out, allocator)
		} else {
			if croot, bdir, berr := daemon.resolve_browser_cache_dirs(d.workspace_root, d.cache_dir, allocator); berr == .None {
				daemon.ensure_cache_root_gitignore(croot, allocator)
				delete(croot, allocator)
				ext := "jpg" if fmt_k == .JPEG else "png"
				now_ms := time.to_unix_nanoseconds(time.now()) / 1_000_000
				fname := fmt.aprintf("step-%02d-%d.%s", st.index + 1, now_ms, ext, allocator = allocator)
				defer delete(fname, allocator)
				joined, _ := filepath.join({bdir, "screenshots", fname}, allocator)
				delete(bdir, allocator)
				out_path = joined
			}
		}
		mode := driver.Screenshot_Mode.Viewport
		if st.mode == "full_page" {
			mode = .Full_Page
		} else if st.mode == "selector" || len(st.selector) > 0 {
			mode = .Selector
		}
		derr = driver.screenshot(
			s,
			out_path,
			driver.Screenshot_Options{
				mode     = mode,
				format   = fmt_k,
				selector = st.selector,
				quality  = st.quality,
			},
		)
		if derr == .None {
			res.artifact_path = out_path
		} else {
			delete(out_path, allocator)
		}
	case .Record_Start:
		out_dir := ""
		run_rec_dir := ""
		if len(st.out) > 0 {
			out_dir, _ = strings.clone(st.out, allocator)
		} else {
			if croot, bdir, berr := daemon.resolve_browser_cache_dirs(d.workspace_root, d.cache_dir, allocator); berr == .None {
				daemon.ensure_cache_root_gitignore(croot, allocator)
				delete(croot, allocator)
				d.recording_seq += 1
				now_ms := time.to_unix_nanoseconds(time.now()) / 1_000_000
				run_name := fmt.aprintf("run-%d-%d", now_ms, d.recording_seq, allocator = allocator)
				defer delete(run_name, allocator)
				run_rec_dir, _ = filepath.join({bdir, "recordings", run_name}, allocator)
				delete(bdir, allocator)
				out_dir, _ = filepath.join({run_rec_dir, "frames"}, allocator)
			}
		}
		derr = driver.record_start(s, out_dir, driver.Screencast_Options{quality = st.quality})
		if derr == .None {
			res.artifact_path = out_dir
			delete(d.active_recording_dir, d.allocator)
			d.active_recording_dir = ""
			if len(run_rec_dir) > 0 {
				d.active_recording_dir, _ = strings.clone(run_rec_dir, d.allocator)
			}
		} else {
			delete(out_dir, allocator)
		}
		delete(run_rec_dir, allocator)
	case .Record_Stop:
		mp4_path := ""
		if len(st.out) > 0 {
			mp4_path, _ = strings.clone(st.out, allocator)
		} else if len(d.active_recording_dir) > 0 {
			joined, _ := filepath.join({d.active_recording_dir, "recording.mp4"}, allocator)
			mp4_path = joined
		} else {
			if croot, bdir, berr := daemon.resolve_browser_cache_dirs(d.workspace_root, d.cache_dir, allocator); berr == .None {
				daemon.ensure_cache_root_gitignore(croot, allocator)
				delete(croot, allocator)
				now_ms := time.to_unix_nanoseconds(time.now()) / 1_000_000
				fname := fmt.aprintf("recording-%d.mp4", now_ms, allocator = allocator)
				defer delete(fname, allocator)
				joined, _ := filepath.join({bdir, "recordings", fname}, allocator)
				delete(bdir, allocator)
				mp4_path = joined
			}
		}
		defer delete(mp4_path, allocator)
		rec, rerr := driver.record_stop(s, mp4_path, allocator)
		delete(d.active_recording_dir, d.allocator)
		d.active_recording_dir = ""
		if rerr != .None {
			derr = rerr
		} else {
			if rec.mp4_assembled && len(rec.mp4_path) > 0 {
				res.artifact_path, _ = strings.clone(rec.mp4_path, allocator)
			} else if len(rec.ffconcat_path) > 0 {
				res.artifact_path, _ = strings.clone(rec.ffconcat_path, allocator)
			}
			if len(rec.warning) > 0 {
				res.output, _ = strings.clone(rec.warning, allocator)
			}
		}
		driver.recording_result_destroy(&rec)
	}

	res.duration_ms = f64(time.tick_since(t0)) / f64(time.Millisecond)
	if derr == .None {
		res.ok = true
	} else {
		res.ok = false
		code := custom_code if len(custom_code) > 0 else driver.driver_error_code(derr)
		res.error_code, _ = strings.clone(code, allocator)
		if len(custom_err) > 0 {
			res.error_msg = custom_err
		} else if len(s.last_error_detail) > 0 {
			res.error_msg, _ = strings.clone(s.last_error_detail, allocator)
		} else {
			res.error_msg = fmt.aprintf("step %s failed (%s)", res.action, code, allocator = allocator)
		}
	}
	return res
}

// =============================================================================
// Client Helpers: State Lookup, Shorthand Builder, Scenario JSON Serialization
// =============================================================================

// P0-10 & T7 P2-3: Acquire non-blocking flock BEFORE ever calling cleanup_stale_daemon!
//   - If flock returns `.Already_Running`, the daemon IS alive -> NEVER unlink socket/state or open a throwaway probe connection!
//   - Poll up to `wait_timeout_ms` for state publication (allowing concurrent `browser start` calls to converge cleanly
//     while Chrome is mid-boot, yet failing fast if the booting daemon exits and releases the lock).
//   - Only run stale cleanup when flock succeeds (proving daemon is genuinely dead), releasing immediately after.
@(private = "package", require_results)
_load_live_daemon_state :: proc(
	workspace_root: string,
	session_name: string,
	allocator: mem.Allocator,
	wait_timeout_ms: int = 200,
	cache_dir: string = "",
) -> (
	st: daemon.Daemon_State,
	live: bool,
) {
	st_path, stp_err := daemon.resolve_state_path(workspace_root, session_name, allocator, cache_dir)
	if stp_err != .None {
		return {}, false
	}
	defer delete(st_path, allocator)

	expected_sock, _, sp_err := daemon.resolve_socket_path(workspace_root, session_name, allocator, cache_dir)
	if sp_err != .None {
		return {}, false
	}
	defer delete(expected_sock, allocator)

	lock_path, lperr := daemon.resolve_lock_path_from_state(st_path, allocator)
	if lperr != .None {
		return {}, false
	}
	defer delete(lock_path, allocator)

	// Avoid creating `<cache_dir>/browser` on read-only status checks when no daemon artifacts exist yet.
	if !os.exists(st_path) && !os.exists(expected_sock) && !os.exists(lock_path) {
		return {}, false
	}

	lock_fd, lferr := daemon.acquire_lock_file(lock_path, allocator)
	if lferr == .Already_Running {
		eff_wait := wait_timeout_ms if wait_timeout_ms > 0 else 200
		deadline := time.Tick{_nsec = time.tick_now()._nsec + i64(eff_wait) * i64(time.Millisecond)}
		for {
			loaded, rerr := daemon.state_read(st_path, allocator)
			if rerr == .None {
				// When waiting on a concurrent boot, skip any pre-cleanup stale state belonging to a dead PID.
				if eff_wait <= 200 || (loaded.pid > 0 && daemon.is_pid_non_zombie(loaded.pid, allocator)) {
					return loaded, true
				}
				daemon.daemon_state_destroy(&loaded)
			}
			if time.tick_now()._nsec >= deadline._nsec {
				break
			}
			// Fail fast if the booting daemon exited and released its exclusive flock.
			if probe_fd, probe_err := daemon.acquire_lock_file(lock_path, allocator); probe_err == .None {
				defer daemon.release_lock_file(probe_fd)
				_ = daemon.cleanup_stale_daemon(st_path, expected_sock, allocator)
				return {}, false
			}
			time.sleep(25 * time.Millisecond)
		}
		return {}, false
	}
	if lferr != .None {
		return {}, false
	}
	defer daemon.release_lock_file(lock_fd)

	// Exclusive flock succeeded: no live daemon holds this session -> safe to clean stale socket/state.
	_ = daemon.cleanup_stale_daemon(st_path, expected_sock, allocator)
	return {}, false
}

@(private = "file", require_results)
_build_goto_step_json :: proc(url: string, allocator: mem.Allocator) -> string {
	jw: cdp.JSON_Writer
	if cdp.jw_init(&jw, len(url) + 64, allocator) != .None {
		return ""
	}
	defer cdp.jw_destroy(&jw)
	cdp.jw_begin_array(&jw)
	cdp.jw_begin_object(&jw)
	cdp.jw_kv_string(&jw, "action", "goto")
	cdp.jw_kv_string(&jw, "url", url)
	cdp.jw_end_object(&jw)
	cdp.jw_end_array(&jw)
	out, _ := strings.clone(cdp.jw_string(&jw), allocator)
	return out
}

@(private = "file", require_results)
_is_all_ascii_digits :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 {
		return false
	}
	for i in 0 ..< len(s) {
		if s[i] < '0' || s[i] > '9' {
			return false
		}
	}
	return true
}

// Convert ergonomic CLI shorthand (`goto <url>`, `click <sel>`, `fill <sel> <val>`, etc.)
// into a strict RFC 8259 1-step JSON array accepted by the daemon `run_steps` endpoint.
@(private = "package", require_results)
_build_shorthand_step_json :: proc(
	pos: []string,
	allocator: mem.Allocator,
) -> (
	out_json: string,
	err_msg: string,
	ok: bool,
) {
	if len(pos) == 0 {
		return "", fmt.aprintf("error: missing shorthand action", allocator = allocator), false
	}
	act := pos[0]
	rest := pos[1:]

	jw: cdp.JSON_Writer
	if cdp.jw_init(&jw, 256, allocator) != .None {
		return "", fmt.aprintf("error: out of memory", allocator = allocator), false
	}
	defer cdp.jw_destroy(&jw)

	cdp.jw_begin_array(&jw)
	cdp.jw_begin_object(&jw)
	cdp.jw_kv_string(&jw, "action", act)

	switch act {
	case "goto":
		if len(rest) != 1 {
			return "", fmt.aprintf("error: usage: mimir browser run goto <url>", allocator = allocator), false
		}
		cdp.jw_kv_string(&jw, "url", rest[0])
	case "reload", "back", "forward":
		if len(rest) != 0 {
			return "", fmt.aprintf("error: usage: mimir browser run %s", act, allocator = allocator), false
		}
	case "click", "dblclick", "hover", "check", "uncheck":
		if len(rest) != 1 {
			return "", fmt.aprintf("error: usage: mimir browser run %s <selector>", act, allocator = allocator), false
		}
		cdp.jw_kv_string(&jw, "selector", rest[0])
	case "drag":
		if len(rest) < 2 {
			return "", fmt.aprintf("error: usage: mimir browser run drag <src_selector> (<dst_selector> | <dx> <dy> | dx=<px> [dy=<px>]) [button=left|right|middle] [steps=<N>]", allocator = allocator), false
		}
		cdp.jw_kv_string(&jw, "selector", rest[0])

		parse_finite_f64 :: proc(raw: string) -> (f64, bool) {
			v, ok := strconv.parse_f64(raw)
			if !ok || math.is_nan(v) || math.is_inf(v) {
				return 0, false
			}
			return v, true
		}

		is_drag_kv_or_flag :: proc(tok: string) -> bool {
			return strings.has_prefix(tok, "dx=") ||
			       strings.has_prefix(tok, "dy=") ||
			       strings.has_prefix(tok, "button=") ||
			       strings.has_prefix(tok, "steps=") ||
			       tok == "--dx" || tok == "--dy" || tok == "--button" || tok == "--steps" ||
			       strings.has_prefix(tok, "--dx=") ||
			       strings.has_prefix(tok, "--dy=") ||
			       strings.has_prefix(tok, "--button=") ||
			       strings.has_prefix(tok, "--steps=")
		}

		drag_target := ""
		drag_dx: f64 = 0
		drag_dy: f64 = 0
		has_dx := false
		has_dy := false
		drag_button := ""
		drag_steps := 0
		has_steps := false
		opt_start := 1

		if len(rest) >= 3 && !is_drag_kv_or_flag(rest[1]) && !is_drag_kv_or_flag(rest[2]) {
			dx_v, dx_ok := parse_finite_f64(rest[1])
			dy_v, dy_ok := parse_finite_f64(rest[2])
			if dx_ok && dy_ok {
				drag_dx = dx_v
				drag_dy = dy_v
				has_dx = true
				has_dy = true
				opt_start = 3
			} else {
				return "", fmt.aprintf("error: usage: mimir browser run drag <src_selector> (<dst_selector> | <dx> <dy> | dx=<px> [dy=<px>]) [button=left|right|middle] [steps=<N>]", allocator = allocator), false
			}
		} else if !is_drag_kv_or_flag(rest[1]) {
			if _, is_num := parse_finite_f64(rest[1]); is_num {
				return "", fmt.aprintf("error: drag received single numeric offset %q without dy; use 'drag <sel> <dx> <dy>' or 'drag <sel> dx=%s'", rest[1], rest[1], allocator = allocator), false
			}
			drag_target = rest[1]
			opt_start = 2
		}

		for j := opt_start; j < len(rest); j += 1 {
			tok := rest[j]
			if strings.has_prefix(tok, "dx=") || strings.has_prefix(tok, "--dx=") {
				if has_dx {
					return "", fmt.aprintf("error: duplicate drag 'dx' argument", allocator = allocator), false
				}
				raw := tok[3:] if strings.has_prefix(tok, "dx=") else tok[5:]
				v, vok := parse_finite_f64(raw)
				if !vok {
					return "", fmt.aprintf("error: invalid drag dx %q", raw, allocator = allocator), false
				}
				drag_dx = v
				has_dx = true
			} else if tok == "--dx" {
				if has_dx {
					return "", fmt.aprintf("error: duplicate drag 'dx' argument", allocator = allocator), false
				}
				if j + 1 >= len(rest) {
					return "", fmt.aprintf("error: '--dx' requires a numeric pixel offset", allocator = allocator), false
				}
				j += 1
				v, vok := parse_finite_f64(rest[j])
				if !vok {
					return "", fmt.aprintf("error: invalid drag dx %q", rest[j], allocator = allocator), false
				}
				drag_dx = v
				has_dx = true
			} else if strings.has_prefix(tok, "dy=") || strings.has_prefix(tok, "--dy=") {
				if has_dy {
					return "", fmt.aprintf("error: duplicate drag 'dy' argument", allocator = allocator), false
				}
				raw := tok[3:] if strings.has_prefix(tok, "dy=") else tok[5:]
				v, vok := parse_finite_f64(raw)
				if !vok {
					return "", fmt.aprintf("error: invalid drag dy %q", raw, allocator = allocator), false
				}
				drag_dy = v
				has_dy = true
			} else if tok == "--dy" {
				if has_dy {
					return "", fmt.aprintf("error: duplicate drag 'dy' argument", allocator = allocator), false
				}
				if j + 1 >= len(rest) {
					return "", fmt.aprintf("error: '--dy' requires a numeric pixel offset", allocator = allocator), false
				}
				j += 1
				v, vok := parse_finite_f64(rest[j])
				if !vok {
					return "", fmt.aprintf("error: invalid drag dy %q", rest[j], allocator = allocator), false
				}
				drag_dy = v
				has_dy = true
			} else if strings.has_prefix(tok, "button=") || strings.has_prefix(tok, "--button=") {
				if len(drag_button) > 0 {
					return "", fmt.aprintf("error: duplicate drag 'button' argument", allocator = allocator), false
				}
				drag_button = tok[7:] if strings.has_prefix(tok, "button=") else tok[9:]
			} else if tok == "--button" {
				if len(drag_button) > 0 {
					return "", fmt.aprintf("error: duplicate drag 'button' argument", allocator = allocator), false
				}
				if j + 1 >= len(rest) {
					return "", fmt.aprintf("error: '--button' requires left|right|middle", allocator = allocator), false
				}
				j += 1
				drag_button = rest[j]
			} else if strings.has_prefix(tok, "steps=") || strings.has_prefix(tok, "--steps=") {
				if has_steps {
					return "", fmt.aprintf("error: duplicate drag 'steps' argument", allocator = allocator), false
				}
				raw := tok[6:] if strings.has_prefix(tok, "steps=") else tok[8:]
				iv, iok := strconv.parse_int(raw, 10)
				if !iok || iv <= 0 || iv > driver.MAX_DRAG_STEPS {
					return "", fmt.aprintf("error: invalid drag steps %q (expected 1..200)", raw, allocator = allocator), false
				}
				drag_steps = iv
				has_steps = true
			} else if tok == "--steps" {
				if has_steps {
					return "", fmt.aprintf("error: duplicate drag 'steps' argument", allocator = allocator), false
				}
				if j + 1 >= len(rest) {
					return "", fmt.aprintf("error: '--steps' requires an integer in 1..200", allocator = allocator), false
				}
				j += 1
				iv, iok := strconv.parse_int(rest[j], 10)
				if !iok || iv <= 0 || iv > driver.MAX_DRAG_STEPS {
					return "", fmt.aprintf("error: invalid drag steps %q (expected 1..200)", rest[j], allocator = allocator), false
				}
				drag_steps = iv
				has_steps = true
			} else {
				return "", fmt.aprintf("error: unexpected drag argument %q; usage: mimir browser run drag <src_selector> (<dst_selector> | <dx> <dy> | dx=<px> [dy=<px>]) [button=left|right|middle] [steps=<N>]", tok, allocator = allocator), false
			}
		}

		if len(drag_target) > 0 && (has_dx || has_dy) {
			return "", fmt.aprintf("error: drag cannot combine destination selector %q with relative dx/dy", drag_target, allocator = allocator), false
		}
		if len(drag_target) == 0 && !has_dx && !has_dy {
			return "", fmt.aprintf("error: usage: mimir browser run drag <src_selector> (<dst_selector> | <dx> <dy> | dx=<px> [dy=<px>]) [button=left|right|middle] [steps=<N>]", allocator = allocator), false
		}
		if len(drag_target) == 0 && drag_dx == 0 && drag_dy == 0 {
			return "", fmt.aprintf("error: drag requires at least one non-zero dx or dy", allocator = allocator), false
		}
		if len(drag_button) > 0 {
			if _, bok := driver.parse_drag_button(drag_button); !bok {
				return "", fmt.aprintf("error: invalid drag button %q (expected left|right|middle)", drag_button, allocator = allocator), false
			}
		}

		if len(drag_target) > 0 {
			cdp.jw_kv_string(&jw, "target", drag_target)
		} else {
			if has_dx { cdp.jw_kv_float(&jw, "dx", drag_dx) }
			if has_dy { cdp.jw_kv_float(&jw, "dy", drag_dy) }
		}
		if len(drag_button) > 0 {
			cdp.jw_kv_string(&jw, "button", drag_button)
		}
		if has_steps {
			cdp.jw_kv_int(&jw, "steps", i64(drag_steps))
		}
	case "set_cookie":
		if len(rest) < 2 || len(rest) > 3 {
			return "", fmt.aprintf("error: usage: mimir browser run set_cookie <name> <value> [url]", allocator = allocator), false
		}
		cdp.jw_kv_string(&jw, "name", rest[0])
		cdp.jw_kv_string(&jw, "value", rest[1])
		if len(rest) == 3 {
			cdp.jw_kv_string(&jw, "url", rest[2])
		}
	case "clear_cookies", "get_cookies", "wait_popup", "close_tab", "tabs":
		if len(rest) != 0 {
			return "", fmt.aprintf("error: usage: mimir browser run %s", act, allocator = allocator), false
		}
	case "set_storage":
		if len(rest) != 3 {
			return "", fmt.aprintf("error: usage: mimir browser run set_storage <local|session> <key> <value>", allocator = allocator), false
		}
		cdp.jw_kv_string(&jw, "kind", rest[0])
		cdp.jw_kv_string(&jw, "key", rest[1])
		cdp.jw_kv_string(&jw, "value", rest[2])
	case "remove_storage":
		if len(rest) != 2 {
			return "", fmt.aprintf("error: usage: mimir browser run remove_storage <local|session> <key>", allocator = allocator), false
		}
		cdp.jw_kv_string(&jw, "kind", rest[0])
		cdp.jw_kv_string(&jw, "key", rest[1])
	case "clear_storage":
		if len(rest) > 1 {
			return "", fmt.aprintf("error: usage: mimir browser run clear_storage [local|session|all]", allocator = allocator), false
		}
		if len(rest) == 1 {
			cdp.jw_kv_string(&jw, "kind", rest[0])
		}
	case "wait_download":
		if len(rest) > 1 {
			return "", fmt.aprintf("error: usage: mimir browser run wait_download [filename_contains]", allocator = allocator), false
		}
		if len(rest) == 1 {
			cdp.jw_kv_string(&jw, "filename_contains", rest[0])
		}
	case "switch_tab":
		if len(rest) != 1 {
			return "", fmt.aprintf("error: usage: mimir browser run switch_tab <index|latest|url_substr|url=...|title=...>", allocator = allocator), false
		}
		if rest[0] == "latest" {
			cdp.jw_kv_bool(&jw, "latest", true)
		} else if len(rest[0]) >= 2 && rest[0][0] == '-' && _is_all_ascii_digits(rest[0][1:]) {
			return "", fmt.aprintf("error: invalid tab index %q (must be >= 0)", rest[0], allocator = allocator), false
		} else if _is_all_ascii_digits(rest[0]) {
			idx, iok := strconv.parse_int(rest[0], 10)
			if !iok || idx < 0 {
				return "", fmt.aprintf("error: invalid tab index %q", rest[0], allocator = allocator), false
			}
			cdp.jw_kv_int(&jw, "index", i64(idx))
		} else if strings.has_prefix(rest[0], "title=") {
			cdp.jw_kv_string(&jw, "title_contains", rest[0][6:])
		} else if strings.has_prefix(rest[0], "url=") {
			cdp.jw_kv_string(&jw, "url_contains", rest[0][4:])
		} else {
			cdp.jw_kv_string(&jw, "url_contains", rest[0])
		}
	case "fill":
		if len(rest) != 2 {
			return "", fmt.aprintf("error: usage: mimir browser run fill <selector> <value>", allocator = allocator), false
		}
		cdp.jw_kv_string(&jw, "selector", rest[0])
		cdp.jw_kv_string(&jw, "value", rest[1])
	case "type":
		if len(rest) != 2 {
			return "", fmt.aprintf("error: usage: mimir browser run type <selector> <text>", allocator = allocator), false
		}
		cdp.jw_kv_string(&jw, "selector", rest[0])
		cdp.jw_kv_string(&jw, "text", rest[1])
	case "press":
		if len(rest) < 1 || len(rest) > 2 {
			return "", fmt.aprintf("error: usage: mimir browser run press <key> [selector]", allocator = allocator), false
		}
		cdp.jw_kv_string(&jw, "key", rest[0])
		if len(rest) == 2 {
			cdp.jw_kv_string(&jw, "selector", rest[1])
		}
	case "select":
		if len(rest) != 2 {
			return "", fmt.aprintf("error: usage: mimir browser run select <selector> <value>", allocator = allocator), false
		}
		cdp.jw_kv_string(&jw, "selector", rest[0])
		cdp.jw_kv_string(&jw, "value", rest[1])
	case "wait":
		if len(rest) != 1 {
			return "", fmt.aprintf("error: usage: mimir browser run wait <ms|networkidle|selector>", allocator = allocator), false
		}
		if _is_all_ascii_digits(rest[0]) {
			ms, mok := strconv.parse_int(rest[0], 10)
			if !mok || ms < 0 {
				return "", fmt.aprintf("error: invalid wait duration %q", rest[0], allocator = allocator), false
			}
			cdp.jw_kv_int(&jw, "ms", i64(ms))
		} else if rest[0] == "networkidle" {
			cdp.jw_kv_string(&jw, "state", "networkidle")
		} else {
			cdp.jw_kv_string(&jw, "selector", rest[0])
		}
	case "eval":
		if len(rest) != 1 {
			return "", fmt.aprintf("error: usage: mimir browser run eval <expr>", allocator = allocator), false
		}
		cdp.jw_kv_string(&jw, "expr", rest[0])
	case "viewport":
		if len(rest) != 1 {
			return "", fmt.aprintf("error: usage: mimir browser run viewport <preset|WxH>", allocator = allocator), false
		}
		w, h, _, _, vok := driver.parse_viewport_preset(rest[0])
		if !vok {
			return "", fmt.aprintf("error: invalid viewport %q", rest[0], allocator = allocator), false
		}
		if rest[0] == "desktop" || rest[0] == "laptop" || rest[0] == "tablet" || rest[0] == "mobile" {
			cdp.jw_kv_string(&jw, "preset", rest[0])
		} else {
			cdp.jw_kv_int(&jw, "width", i64(w))
			cdp.jw_kv_int(&jw, "height", i64(h))
		}
	case "snapshot":
		if len(rest) > 1 {
			return "", fmt.aprintf("error: usage: mimir browser run snapshot [scope]", allocator = allocator), false
		}
		if len(rest) == 1 {
			cdp.jw_kv_string(&jw, "scope", rest[0])
		}
	case "screenshot":
		if len(rest) > 1 {
			return "", fmt.aprintf("error: usage: mimir browser run screenshot [out]", allocator = allocator), false
		}
		if len(rest) == 1 {
			cdp.jw_kv_string(&jw, "out", rest[0])
		}
	case "expect":
		if len(rest) < 1 {
			return "", fmt.aprintf("error: usage: mimir browser run expect <assert_kind> [args...]", allocator = allocator), false
		}
		kind := rest[0]
		eargs := rest[1:]
		cdp.jw_kv_string(&jw, "assert", kind)
		switch kind {
		case "visible", "hidden", "checked", "unchecked", "enabled", "disabled":
			if len(eargs) != 1 {
				return "", fmt.aprintf("error: usage: mimir browser run expect %s <selector>", kind, allocator = allocator), false
			}
			cdp.jw_kv_string(&jw, "selector", eargs[0])
		case "text", "text_contains":
			if len(eargs) == 1 {
				cdp.jw_kv_string(&jw, "text", eargs[0])
			} else if len(eargs) == 2 {
				cdp.jw_kv_string(&jw, "selector", eargs[0])
				cdp.jw_kv_string(&jw, "text", eargs[1])
			} else {
				return "", fmt.aprintf("error: usage: mimir browser run expect %s [selector] <text>", kind, allocator = allocator), false
			}
		case "value":
			if len(eargs) != 2 {
				return "", fmt.aprintf("error: usage: mimir browser run expect value <selector> <value>", allocator = allocator), false
			}
			cdp.jw_kv_string(&jw, "selector", eargs[0])
			cdp.jw_kv_string(&jw, "value", eargs[1])
		case "count":
			if len(eargs) != 2 {
				return "", fmt.aprintf("error: usage: mimir browser run expect count <selector> <N>", allocator = allocator), false
			}
			n, nok := strconv.parse_int(eargs[1], 10)
			if !nok || n < 0 {
				return "", fmt.aprintf("error: invalid count %q", eargs[1], allocator = allocator), false
			}
			cdp.jw_kv_string(&jw, "selector", eargs[0])
			cdp.jw_kv_int(&jw, "count", i64(n))
		case "attr", "attribute":
			if len(eargs) < 2 || len(eargs) > 3 {
				return "", fmt.aprintf("error: usage: mimir browser run expect attr <selector> <attr> [value]", allocator = allocator), false
			}
			cdp.jw_kv_string(&jw, "selector", eargs[0])
			cdp.jw_kv_string(&jw, "attr", eargs[1])
			if len(eargs) == 3 {
				cdp.jw_kv_string(&jw, "value", eargs[2])
			}
		case "url", "url_contains":
			if len(eargs) != 1 {
				return "", fmt.aprintf("error: usage: mimir browser run expect %s <url>", kind, allocator = allocator), false
			}
			cdp.jw_kv_string(&jw, "url", eargs[0])
		case "title", "title_contains":
			if len(eargs) != 1 {
				return "", fmt.aprintf("error: usage: mimir browser run expect %s <title>", kind, allocator = allocator), false
			}
			cdp.jw_kv_string(&jw, "text", eargs[0])
		case "eval", "truthy":
			if len(eargs) != 1 {
				return "", fmt.aprintf("error: usage: mimir browser run expect %s <expr>", kind, allocator = allocator), false
			}
			cdp.jw_kv_string(&jw, "expr", eargs[0])
		case "console_clean", "network_ok":
			if len(eargs) != 0 {
				return "", fmt.aprintf("error: usage: mimir browser run expect %s", kind, allocator = allocator), false
			}
		case "style":
			if len(eargs) != 3 {
				return "", fmt.aprintf("error: usage: mimir browser run expect style <selector> <prop> <value>", allocator = allocator), false
			}
			cdp.jw_kv_string(&jw, "selector", eargs[0])
			cdp.jw_kv_string(&jw, "prop", eargs[1])
			cdp.jw_kv_string(&jw, "value", eargs[2])
		case "no_overflow":
			if len(eargs) == 1 {
				if eargs[0] == "x" || eargs[0] == "y" || eargs[0] == "both" {
					cdp.jw_kv_string(&jw, "axis", eargs[0])
				} else {
					cdp.jw_kv_string(&jw, "selector", eargs[0])
				}
			} else if len(eargs) == 2 {
				cdp.jw_kv_string(&jw, "selector", eargs[0])
				cdp.jw_kv_string(&jw, "axis", eargs[1])
			} else if len(eargs) > 2 {
				return "", fmt.aprintf("error: usage: mimir browser run expect no_overflow [selector] [x|y|both]", allocator = allocator), false
			}
		case:
			return "", fmt.aprintf("error: unknown expect kind %q", kind, allocator = allocator), false
		}
	case:
		return "", fmt.aprintf("error: unknown browser shorthand action %q; run 'mimir browser run --help'", act, allocator = allocator), false
	}

	cdp.jw_end_object(&jw)
	cdp.jw_end_array(&jw)
	if !cdp.jw_ok(&jw) {
		return "", fmt.aprintf("error: out of memory", allocator = allocator), false
	}
	res, cerr := strings.clone(cdp.jw_string(&jw), allocator)
	if cerr != .None {
		return "", fmt.aprintf("error: out of memory", allocator = allocator), false
	}
	return res, "", true
}

@(private = "file", require_results)
_expect_kind_to_str :: proc "contextless" (k: runner.Expect_Kind) -> string {
	switch k {
	case .None:
		return ""
	case .Visible:
		return "visible"
	case .Hidden:
		return "hidden"
	case .Text:
		return "text"
	case .Text_Contains:
		return "text_contains"
	case .Value:
		return "value"
	case .Checked:
		return "checked"
	case .Unchecked:
		return "unchecked"
	case .Enabled:
		return "enabled"
	case .Disabled:
		return "disabled"
	case .Count:
		return "count"
	case .Attr:
		return "attr"
	case .URL:
		return "url"
	case .URL_Contains:
		return "url_contains"
	case .Title:
		return "title"
	case .Title_Contains:
		return "title_contains"
	case .Eval_Truthy:
		return "eval"
	case .Console_Clean:
		return "console_clean"
	case .Network_Ok:
		return "network_ok"
	case .Style:
		return "style"
	case .No_Overflow:
		return "no_overflow"
	}
	return ""
}

// Serialize a loaded TOML/JSON `runner.Scenario` into canonical JSON for daemon IPC.
@(private = "package", require_results)
_serialize_scenario_to_json :: proc(sc: ^runner.Scenario, allocator: mem.Allocator) -> (string, bool) {
	jw: cdp.JSON_Writer
	if cdp.jw_init(&jw, 512, allocator) != .None {
		return "", false
	}
	defer cdp.jw_destroy(&jw)

	cdp.jw_begin_object(&jw)
	if len(sc.name) > 0 { cdp.jw_kv_string(&jw, "name", sc.name) }
	if len(sc.base_url) > 0 { cdp.jw_kv_string(&jw, "base_url", sc.base_url) }
	if len(sc.viewport) > 0 { cdp.jw_kv_string(&jw, "viewport", sc.viewport) }
	if len(sc.color_scheme) > 0 { cdp.jw_kv_string(&jw, "color_scheme", sc.color_scheme) }
	if len(sc.reduced_motion) > 0 { cdp.jw_kv_string(&jw, "reduced_motion", sc.reduced_motion) }
	if sc.timeout_ms > 0 { cdp.jw_kv_int(&jw, "timeout_ms", i64(sc.timeout_ms)) }
	if sc.fail_on_console_error { cdp.jw_kv_bool(&jw, "fail_on_console_error", true) }
	if sc.fail_on_network_error { cdp.jw_kv_bool(&jw, "fail_on_network_error", true) }
	if len(sc.ignore_console_errors) > 0 {
		cdp.jw_key(&jw, "ignore_console_errors")
		cdp.jw_begin_array(&jw)
		for p in sc.ignore_console_errors { cdp.jw_string_val(&jw, p) }
		cdp.jw_end_array(&jw)
	}
	if len(sc.ignore_network_urls) > 0 {
		cdp.jw_key(&jw, "ignore_network_urls")
		cdp.jw_begin_array(&jw)
		for p in sc.ignore_network_urls { cdp.jw_string_val(&jw, p) }
		cdp.jw_end_array(&jw)
	}

	cdp.jw_key(&jw, "steps")
	cdp.jw_begin_array(&jw)
	for &st in sc.steps {
		cdp.jw_begin_object(&jw)
		cdp.jw_kv_string(&jw, "action", runner.step_kind_name(st.kind))
		if len(st.name) > 0 { cdp.jw_kv_string(&jw, "name", st.name) }
		if st.expect_kind != .None { cdp.jw_kv_string(&jw, "assert", _expect_kind_to_str(st.expect_kind)) }
		if len(st.url) > 0 { cdp.jw_kv_string(&jw, "url", st.url) }
		if len(st.selector) > 0 { cdp.jw_kv_string(&jw, "selector", st.selector) }
		if len(st.target) > 0 { cdp.jw_kv_string(&jw, "target", st.target) }
		if len(st.button) > 0 { cdp.jw_kv_string(&jw, "button", st.button) }
		if len(st.value) > 0 { cdp.jw_kv_string(&jw, "value", st.value) }
		if len(st.text) > 0 { cdp.jw_kv_string(&jw, "text", st.text) }
		if len(st.key) > 0 { cdp.jw_kv_string(&jw, "key", st.key) }
		if len(st.preset) > 0 { cdp.jw_kv_string(&jw, "preset", st.preset) }
		if len(st.color_scheme) > 0 { cdp.jw_kv_string(&jw, "color_scheme", st.color_scheme) }
		if len(st.reduced_motion) > 0 { cdp.jw_kv_string(&jw, "reduced_motion", st.reduced_motion) }
		if len(st.expr) > 0 { cdp.jw_kv_string(&jw, "expr", st.expr) }
		if len(st.out) > 0 { cdp.jw_kv_string(&jw, "out", st.out) }
		if len(st.domain) > 0 { cdp.jw_kv_string(&jw, "domain", st.domain) }
		if len(st.cookie_path) > 0 { cdp.jw_kv_string(&jw, "path", st.cookie_path) }
		if len(st.same_site) > 0 { cdp.jw_kv_string(&jw, "same_site", st.same_site) }
		if len(st.storage_kind) > 0 { cdp.jw_kv_string(&jw, "kind", st.storage_kind) }
		if len(st.filename_contains) > 0 { cdp.jw_kv_string(&jw, "filename_contains", st.filename_contains) }
		if len(st.url_contains) > 0 { cdp.jw_kv_string(&jw, "url_contains", st.url_contains) }
		if len(st.title_contains) > 0 { cdp.jw_kv_string(&jw, "title_contains", st.title_contains) }
		if len(st.mode) > 0 { cdp.jw_kv_string(&jw, "mode", st.mode) }
		if len(st.format) > 0 { cdp.jw_kv_string(&jw, "format", st.format) }
		if len(st.wait_until) > 0 { cdp.jw_kv_string(&jw, "wait_until", st.wait_until) }
		if len(st.state) > 0 { cdp.jw_kv_string(&jw, "state", st.state) }
		if len(st.attr) > 0 { cdp.jw_kv_string(&jw, "attr", st.attr) }
		if len(st.prop) > 0 { cdp.jw_kv_string(&jw, "prop", st.prop) }
		if len(st.contains) > 0 { cdp.jw_kv_string(&jw, "contains", st.contains) }
		if len(st.axis) > 0 { cdp.jw_kv_string(&jw, "axis", st.axis) }
		if st.has_prompt_text { cdp.jw_kv_string(&jw, "prompt_text", st.prompt_text) }
		if len(st.scope) > 0 { cdp.jw_kv_string(&jw, "scope", st.scope) }
		if len(st.method) > 0 { cdp.jw_kv_string(&jw, "method", st.method) }
		if len(st.content_type) > 0 { cdp.jw_kv_string(&jw, "content_type", st.content_type) }
		if len(st.body) > 0 { cdp.jw_kv_string(&jw, "body", st.body) }
		if len(st.body_json) > 0 { cdp.jw_kv_string(&jw, "body_json", st.body_json) }
		if len(st.body_file) > 0 { cdp.jw_kv_string(&jw, "body_file", st.body_file) }
		if len(st.fail_reason) > 0 { cdp.jw_kv_string(&jw, "fail_reason", st.fail_reason) }
		if st.width > 0 { cdp.jw_kv_int(&jw, "width", i64(st.width)) }
		if st.height > 0 { cdp.jw_kv_int(&jw, "height", i64(st.height)) }
		if st.timeout_ms > 0 { cdp.jw_kv_int(&jw, "timeout_ms", i64(st.timeout_ms)) }
		if st.delay_ms > 0 { cdp.jw_kv_int(&jw, "delay_ms", i64(st.delay_ms)) }
		if st.ms > 0 { cdp.jw_kv_int(&jw, "ms", i64(st.ms)) }
		if st.status > 0 { cdp.jw_kv_int(&jw, "status", i64(st.status)) }
		if st.times > 0 { cdp.jw_kv_int(&jw, "times", i64(st.times)) }
		if st.has_count { cdp.jw_kv_int(&jw, "count", i64(st.count)) }
		if st.max_depth > 0 { cdp.jw_kv_int(&jw, "max_depth", i64(st.max_depth)) }
		if st.max_bytes > 0 { cdp.jw_kv_int(&jw, "max_bytes", i64(st.max_bytes)) }
		if st.quality > 0 { cdp.jw_kv_int(&jw, "quality", i64(st.quality)) }
		if st.min_bytes > 0 { cdp.jw_kv_int(&jw, "min_bytes", i64(st.min_bytes)) }
		if st.has_tab_index { cdp.jw_kv_int(&jw, "index", i64(st.tab_index)) }
		if st.has_drag_steps { cdp.jw_kv_int(&jw, "steps", i64(st.drag_steps)) }
		if st.has_dx || st.dx != 0 { cdp.jw_kv_float(&jw, "dx", st.dx) }
		if st.has_dy || st.dy != 0 { cdp.jw_kv_float(&jw, "dy", st.dy) }
		if st.has_expires { cdp.jw_kv_float(&jw, "expires", st.expires) }
		if st.has_accept { cdp.jw_kv_bool(&jw, "accept", st.accept) }
		if st.interactive_only { cdp.jw_kv_bool(&jw, "interactive_only", true) }
		if st.exact { cdp.jw_kv_bool(&jw, "exact", true) }
		if st.negate { cdp.jw_kv_bool(&jw, "negate", true) }
		if st.http_only { cdp.jw_kv_bool(&jw, "http_only", true) }
		if st.secure { cdp.jw_kv_bool(&jw, "secure", true) }
		if st.latest { cdp.jw_kv_bool(&jw, "latest", true) }
		if len(st.files) > 0 {
			cdp.jw_key(&jw, "files")
			cdp.jw_begin_array(&jw)
			for f in st.files { cdp.jw_string_val(&jw, f) }
			cdp.jw_end_array(&jw)
		}
		if len(st.headers) > 0 {
			cdp.jw_key(&jw, "headers")
			cdp.jw_begin_object(&jw)
			for h in st.headers { cdp.jw_kv_string(&jw, h[0], h[1]) }
			cdp.jw_end_object(&jw)
		}
		cdp.jw_end_object(&jw)
	}
	cdp.jw_end_array(&jw)
	cdp.jw_end_object(&jw)
	if !cdp.jw_ok(&jw) {
		return "", false
	}
	out, err := strings.clone(cdp.jw_string(&jw), allocator)
	return out, err == .None
}

@(private = "file", require_results)
_render_browser_run_response :: proc(
	resp: string,
	session_name: string,
	json_mode: bool,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	a: arena.Arena
	if arena.init(&a, {mode = .Growing_VM, reserve_size = 512 * mem.Kilobyte}) != nil {
		_emit_browser_error(io_ctx, json_mode, driver.DIAG_X_ALLOC_FAILED, "error: out of memory", session_name, allocator)
		return .IO_Error
	}
	defer arena.destroy(&a)

	sf := source.Source_File{text = resp}
	pr := json.parse(&a, &sf, nil, json.JSON_OPTIONS_STRICT)
	if pr.has_errors || pr.doc == nil || !pr.doc.has_root {
		_emit_browser_error(io_ctx, json_mode, "IPC_ERROR", "error: invalid JSON response from browser daemon", session_name, allocator)
		return .IO_Error
	}
	root_obj, rok := json.value_object(&pr.doc.root)
	if !rok {
		_emit_browser_error(io_ctx, json_mode, "IPC_ERROR", "error: invalid JSON response from browser daemon", session_name, allocator)
		return .IO_Error
	}

	ok_flag, _ := json.object_get_bool(root_obj, "ok")
	res_member, has_res_m := json.object_get(root_obj, "result")
	res_obj, has_res := json.object_get_object(root_obj, "result")
	if !has_res || !has_res_m {
		err_code, _ := json.object_get_string(root_obj, "code")
		err_msg, _ := json.object_get_string(root_obj, "error")
		_emit_browser_error(io_ctx, json_mode, err_code, err_msg, session_name, allocator)
		return .Diag_Error
	}

	js_errors, _ := json.object_get_int(res_obj, "js_errors")
	net_errors, _ := json.object_get_int(res_obj, "net_errors")

	if json_mode {
		// P1-5: Emit consistent JSONL envelope with `"type":"browser_run"`, `"session"`,
		// and additive `"js_errors"` / `"net_errors"` (+ optional tails when non-empty).
		rspan := res_member.value.span
		if int(rspan.start) < int(rspan.end) && int(rspan.end) <= len(resp) {
			ow: cdp.JSON_Writer
			if cdp.jw_init(&ow, len(resp) + 192, allocator) != .None {
				return .IO_Error
			}
			defer cdp.jw_destroy(&ow)
			cdp.jw_begin_object(&ow)
			cdp.jw_kv_string(&ow, "type", "browser_run")
			cdp.jw_kv_bool(&ow, "ok", ok_flag)
			cdp.jw_kv_string(&ow, "session", session_name)
			cdp.jw_kv_int(&ow, "js_errors", js_errors)
			cdp.jw_kv_int(&ow, "net_errors", net_errors)
			if jt, has_jt := json.object_get_array(res_obj, "js_error_tail"); has_jt && len(jt) > 0 {
				cdp.jw_key(&ow, "js_error_tail")
				cdp.jw_begin_array(&ow)
				for &ev in jt {
					if sv, sok := json.value_string(&ev); sok {
						cdp.jw_string_val(&ow, sv)
					}
				}
				cdp.jw_end_array(&ow)
			}
			if nt, has_nt := json.object_get_array(res_obj, "net_error_tail"); has_nt && len(nt) > 0 {
				cdp.jw_key(&ow, "net_error_tail")
				cdp.jw_begin_array(&ow)
				for &ev in nt {
					if sv, sok := json.value_string(&ev); sok {
						cdp.jw_string_val(&ow, sv)
					}
				}
				cdp.jw_end_array(&ow)
			}
			cdp.jw_kv_raw(&ow, "result", resp[rspan.start:rspan.end])
			cdp.jw_end_object(&ow)
			if _write_str(io_ctx.stdout, cdp.jw_string(&ow)) != .None || _write_str(io_ctx.stdout, "\n") != .None {
				return .IO_Error
			}
			return .Ok if ok_flag else .Diag_Error
		}
		if _write_str(io_ctx.stdout, resp) != .None || _write_str(io_ctx.stdout, "\n") != .None {
			return .IO_Error
		}
		return .Ok if ok_flag else .Diag_Error
	}

	passed, _ := json.object_get_bool(res_obj, "passed")
	passed_steps, _ := json.object_get_int(res_obj, "passed_steps")
	total_steps, _ := json.object_get_int(res_obj, "total_steps")
	cur_url, _ := json.object_get_string(res_obj, "url")
	run_ecode, _ := json.object_get_string(res_obj, "error_code")
	run_emsg, _ := json.object_get_string(res_obj, "error")

	hdr := fmt.aprintf(
		"%s steps=%d/%d%s%s js_errors=%d net_errors=%d\n",
		"PASS" if passed else "FAIL",
		passed_steps,
		total_steps,
		" url=" if len(cur_url) > 0 else "",
		cur_url,
		js_errors,
		net_errors,
		allocator = allocator,
	)
	defer delete(hdr, allocator)
	if _write_str(io_ctx.stdout, hdr) != .None {
		return .IO_Error
	}

	if js_errors > 0 {
		if jt, has_jt := json.object_get_array(res_obj, "js_error_tail"); has_jt {
			limit := min(len(jt), 3)
			for i in 0 ..< limit {
				if sv, sok := json.value_string(&jt[i]); sok && len(sv) > 0 {
					if _write_str(io_ctx.stdout, "  js_error: ") != .None ||
					   _write_str(io_ctx.stdout, sv) != .None ||
					   _write_str(io_ctx.stdout, "\n") != .None {
						return .IO_Error
					}
				}
			}
		}
	}
	if net_errors > 0 {
		if nt, has_nt := json.object_get_array(res_obj, "net_error_tail"); has_nt {
			limit := min(len(nt), 3)
			for i in 0 ..< limit {
				if sv, sok := json.value_string(&nt[i]); sok && len(sv) > 0 {
					if _write_str(io_ctx.stdout, "  net_error: ") != .None ||
					   _write_str(io_ctx.stdout, sv) != .None ||
					   _write_str(io_ctx.stdout, "\n") != .None {
						return .IO_Error
					}
				}
			}
		}
	}

	if steps_arr, has_steps := json.object_get_array(res_obj, "steps"); has_steps {
		for &sv in steps_arr {
			sobj, sok := json.value_object(&sv)
			if !sok { continue }
			idx, _ := json.object_get_int(sobj, "index")
			act, _ := json.object_get_string(sobj, "action")
			s_ok, _ := json.object_get_bool(sobj, "ok")
			out_s, _ := json.object_get_string(sobj, "output")
			art_s, _ := json.object_get_string(sobj, "artifact")
			ecode, _ := json.object_get_string(sobj, "error_code")
			emsg, _ := json.object_get_string(sobj, "error")

			line := fmt.aprintf(
				"  [%d] %s %s%s%s%s%s%s%s\n",
				idx,
				"OK" if s_ok else "ERR",
				act,
				" artifact=" if len(art_s) > 0 else "",
				art_s,
				" code=" if (!s_ok && len(ecode) > 0) else "",
				ecode if !s_ok else "",
				" msg=" if (!s_ok && len(emsg) > 0) else "",
				emsg if !s_ok else "",
				allocator = allocator,
			)
			werr := _write_str(io_ctx.stdout, line)
			delete(line, allocator)
			if werr != .None {
				return .IO_Error
			}
			if len(out_s) > 0 {
				if _write_str(io_ctx.stdout, "    output: ") != .None ||
				   _write_str(io_ctx.stdout, out_s) != .None ||
				   _write_str(io_ctx.stdout, "\n") != .None {
					return .IO_Error
				}
			}
		}
	}

	if !passed && len(run_emsg) > 0 {
		eline := fmt.aprintf(
			"  ERR %s%s%s\n",
			run_ecode,
			": " if len(run_ecode) > 0 else "",
			run_emsg,
			allocator = allocator,
		)
		werr := _write_str(io_ctx.stdout, eline)
		delete(eline, allocator)
		if werr != .None {
			return .IO_Error
		}
	}

	return .Ok if (ok_flag && passed) else .Diag_Error
}

@(private = "file")
_daemon_set_last_snapshot :: proc(d: ^_Browser_Daemon, snap: string) {
	if d == nil {
		return
	}
	delete(d.last_snapshot_text, d.allocator)
	d.last_snapshot_text = ""
	if len(snap) > 0 {
		c, _ := strings.clone(snap, d.allocator)
		d.last_snapshot_text = c
	}
}

@(private = "file")
_merge_scenario_ignore_patterns :: proc(dst: ^[]string, extra: []string, allocator: mem.Allocator) {
	if dst == nil || len(extra) == 0 || allocator.procedure == nil {
		return
	}
	merged, merr := make([dynamic]string, 0, len(dst^) + len(extra), allocator)
	if merr != .None {
		return
	}
	defer delete(merged)
	for existing in dst^ {
		_, _ = append(&merged, existing)
	}
	added := 0
	for pat in extra {
		if len(pat) == 0 {
			continue
		}
		dup := false
		for cur in merged {
			if cur == pat {
				dup = true
				break
			}
		}
		if dup {
			continue
		}
		if cloned, cerr := strings.clone(pat, allocator); cerr == .None {
			_, _ = append(&merged, cloned)
			added += 1
		}
	}
	if added == 0 {
		return
	}
	exact, aerr := make([]string, len(merged), allocator)
	if aerr != .None {
		// Free newly cloned patterns past original len(dst^).
		for i in len(dst^) ..< len(merged) {
			delete(merged[i], allocator)
		}
		return
	}
	copy(exact, merged[:])
	delete(dst^, allocator)
	dst^ = exact
}

@(private = "file", require_results)
_compact_error_snippet :: proc(raw: string, allocator: mem.Allocator) -> string {
	trimmed := strings.trim_space(raw)
	if len(trimmed) == 0 {
		c, _ := strings.clone("", allocator)
		return c
	}
	MAX_SNIPPET :: 200
	b := strings.builder_make(0, min(len(trimmed), MAX_SNIPPET + 4), allocator)
	defer strings.builder_destroy(&b)
	prev_ws := false
	written := 0
	for i := 0; i < len(trimmed); i += 1 {
		ch := trimmed[i]
		if ch == '\r' || ch == '\n' || ch == '\t' || ch == ' ' {
			if !prev_ws {
				strings.write_byte(&b, ' ')
				written += 1
				prev_ws = true
			}
		} else {
			strings.write_byte(&b, ch)
			written += 1
			prev_ws = false
		}
		if written >= MAX_SNIPPET {
			// Avoid cutting in the middle of a UTF-8 continuation sequence.
			for i + 1 < len(trimmed) && (trimmed[i + 1] & 0xC0) == 0x80 {
				i += 1
				strings.write_byte(&b, trimmed[i])
			}
			if i + 1 < len(trimmed) {
				strings.write_string(&b, "...")
			}
			break
		}
	}
	out, _ := strings.clone(strings.trim_space(strings.to_string(b)), allocator)
	return out
}

// Compute a compact, token-efficient line-level diff showing ONLY `- <removed>` and `+ <added>` lines
// (or `(no changes)` when identical). Uses common prefix/suffix trimming + exact LCS DP on the changed window.
@(private = "package", require_results)
_compute_compact_line_diff :: proc(
	old_text: string,
	new_text: string,
	allocator: mem.Allocator,
) -> (
	diff_text: string,
	changed: bool,
) {
	old_t := strings.trim_right(old_text, "\r\n")
	new_t := strings.trim_right(new_text, "\r\n")
	if old_t == new_t {
		c, _ := strings.clone("(no changes)", allocator)
		return c, false
	}

	old_lines := strings.split(old_t, "\n", allocator) if len(old_t) > 0 else nil
	defer delete(old_lines, allocator)
	new_lines := strings.split(new_t, "\n", allocator) if len(new_t) > 0 else nil
	defer delete(new_lines, allocator)

	n := len(old_lines)
	m := len(new_lines)

	prefix := 0
	for prefix < n && prefix < m && old_lines[prefix] == new_lines[prefix] {
		prefix += 1
	}

	suffix := 0
	for suffix < (n - prefix) && suffix < (m - prefix) &&
	    old_lines[n - 1 - suffix] == new_lines[m - 1 - suffix] {
		suffix += 1
	}

	a := old_lines[prefix : n - suffix]
	b := new_lines[prefix : m - suffix]
	la := len(a)
	lb := len(b)

	sb := strings.builder_make(0, 256, allocator)
	defer strings.builder_destroy(&sb)

	if la == 0 && lb == 0 {
		c, _ := strings.clone("(no changes)", allocator)
		return c, false
	}

	if la > 0 && lb > 0 && la * lb <= 250_000 {
		cols := lb + 1
		dp, dperr := make([]u32, (la + 1) * cols, allocator)
		if dperr == .None {
			defer delete(dp, allocator)
			for i := la - 1; i >= 0; i -= 1 {
				for j := lb - 1; j >= 0; j -= 1 {
					if a[i] == b[j] {
						dp[i * cols + j] = dp[(i + 1) * cols + (j + 1)] + 1
					} else {
						down := dp[(i + 1) * cols + j]
						right := dp[i * cols + (j + 1)]
						dp[i * cols + j] = down if down >= right else right
					}
				}
			}
			i, j := 0, 0
			for i < la && j < lb {
				if a[i] == b[j] {
					i += 1
					j += 1
				} else if dp[(i + 1) * cols + j] >= dp[i * cols + (j + 1)] {
					strings.write_string(&sb, "- ")
					strings.write_string(&sb, a[i])
					strings.write_byte(&sb, '\n')
					i += 1
				} else {
					strings.write_string(&sb, "+ ")
					strings.write_string(&sb, b[j])
					strings.write_byte(&sb, '\n')
					j += 1
				}
			}
			for i < la {
				strings.write_string(&sb, "- ")
				strings.write_string(&sb, a[i])
				strings.write_byte(&sb, '\n')
				i += 1
			}
			for j < lb {
				strings.write_string(&sb, "+ ")
				strings.write_string(&sb, b[j])
				strings.write_byte(&sb, '\n')
				j += 1
			}
		} else {
			for ln in a {
				strings.write_string(&sb, "- ")
				strings.write_string(&sb, ln)
				strings.write_byte(&sb, '\n')
			}
			for ln in b {
				strings.write_string(&sb, "+ ")
				strings.write_string(&sb, ln)
				strings.write_byte(&sb, '\n')
			}
		}
	} else {
		for ln in a {
			strings.write_string(&sb, "- ")
			strings.write_string(&sb, ln)
			strings.write_byte(&sb, '\n')
		}
		for ln in b {
			strings.write_string(&sb, "+ ")
			strings.write_string(&sb, ln)
			strings.write_byte(&sb, '\n')
		}
	}

	res := strings.trim_right(strings.to_string(sb), "\n")
	if len(res) == 0 {
		c, _ := strings.clone("(no changes)", allocator)
		return c, false
	}
	out, _ := strings.clone(res, allocator)
	return out, true
}

@(private = "file", require_results)
_parse_wait_until_str :: proc "contextless" (s: string) -> driver.Wait_Until {
	switch s {
	case "domcontentloaded", "dcl":
		return .DOM_Content_Loaded
	case "networkidle":
		return .Network_Idle
	case "commit":
		return .Commit
	}
	return .Load
}

@(private = "file", require_results)
_parse_sel_wait_state :: proc "contextless" (s: string) -> driver.Selector_Wait_State {
	switch s {
	case "attached":
		return .Attached
	case "hidden":
		return .Hidden
	case "detached":
		return .Detached
	}
	return .Visible
}
