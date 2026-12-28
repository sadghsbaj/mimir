package mimir_cli

import "core:fmt"
import "core:mem"
import "core:net"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"
import "mimir:arena"
import "mimir:source"
import daemon "mimir_browser:daemon"
import bproc "mimir_browser:proc"
import runner "mimir_browser:runner"
import config "../config"
import json "../json"

@(private = "file")
_HB_Capture :: struct {
	code:   Exit_Code,
	stdout: string,
	stderr: string,
	out_sb: strings.Builder,
	err_sb: strings.Builder,
}

@(private = "file", require_results)
_hb_run_capture :: proc(
	args: []string,
	cwd: string,
	allocator: mem.Allocator,
) -> _HB_Capture {
	cap: _HB_Capture
	strings.builder_init(&cap.out_sb, allocator)
	strings.builder_init(&cap.err_sb, allocator)

	io_ctx := Run_IO{
		stdout = strings.to_writer(&cap.out_sb),
		stderr = strings.to_writer(&cap.err_sb),
		cwd    = cwd,
	}
	cap.code = run(args, io_ctx, allocator)
	cap.stdout = strings.to_string(cap.out_sb)
	cap.stderr = strings.to_string(cap.err_sb)
	return cap
}

@(private = "file")
_hb_capture_destroy :: proc(cap: ^_HB_Capture) {
	strings.builder_destroy(&cap.out_sb)
	strings.builder_destroy(&cap.err_sb)
	cap^ = {}
}

@(private = "file")
_hb_expect_browser_error_jsonl :: proc(
	t: ^testing.T,
	raw_stdout: string,
	want_code: string,
	want_substr: string,
	allocator: mem.Allocator,
) {
	trimmed := strings.trim_space(raw_stdout)
	testing.expectf(t, len(trimmed) > 0, "expected JSONL browser_error on stdout, got empty stdout")
	if len(trimmed) == 0 {
		return
	}
	a: arena.Arena
	testing.expect_value(t, arena.init(&a, {mode = .Growing_VM, reserve_size = 256 * mem.Kilobyte}), nil)
	defer arena.destroy(&a)

	sf := source.Source_File{text = trimmed}
	pr := json.parse(&a, &sf, nil, json.JSON_OPTIONS_STRICT)
	testing.expectf(t, !pr.has_errors && pr.doc != nil && pr.doc.has_root, "invalid JSONL error output: %q", trimmed)
	if pr.has_errors || pr.doc == nil || !pr.doc.has_root {
		return
	}
	obj, ok := json.value_object(&pr.doc.root)
	testing.expect(t, ok)
	if !ok {
		return
	}
	typ, _ := json.object_get_string(obj, "type")
	ok_flag, has_ok := json.object_get_bool(obj, "ok")
	code, _ := json.object_get_string(obj, "code")
	err_msg, _ := json.object_get_string(obj, "error")

	testing.expect_value(t, typ, "browser_error")
	testing.expect(t, has_ok && !ok_flag)
	if len(want_code) > 0 {
		testing.expect_value(t, code, want_code)
	}
	if len(want_substr) > 0 {
		testing.expectf(t, strings.contains(err_msg, want_substr), "expected error %q to contain %q", err_msg, want_substr)
	}
}

@(private = "file")
_hb_daemon_thread_proc :: proc(th: ^thread.Thread) {
	d := (^_Browser_Daemon)(th.data)
	_browser_daemon_run(d, install_signal_handlers = false)
}

@(test)
test_browser_json_errors_always_valid_rfc8259_jsonl :: proc(t: ^testing.T) {
	alloc := context.allocator

	tmp_dir, tmp_err := os.make_directory_temp("", "mimir-cli-bjson-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	// 1. Unknown subcommand with --json.
	{
		c := _hb_run_capture({"browser", "bogus", "--json"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		_hb_expect_browser_error_jsonl(t, c.stdout, "USAGE_ERROR", "unknown subcommand", alloc)
	}

	// 2. `browser start`: missing Chrome (X9451) + mutually exclusive flags + missing config with --json.
	{
		c := _hb_run_capture({"browser", "start", "--browser", "/nonexistent/fake-chrome", "--json"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		_hb_expect_browser_error_jsonl(t, c.stdout, "X9451", "", alloc)
	}
	{
		c := _hb_run_capture({"browser", "start", "--headed", "--headless", "--json"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		_hb_expect_browser_error_jsonl(t, c.stdout, "USAGE_ERROR", "cannot be combined", alloc)
	}
	{
		c := _hb_run_capture({"browser", "start", "--config", "does-not-exist.toml", "--json"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		_hb_expect_browser_error_jsonl(t, c.stdout, "CONFIG_NOT_FOUND", "does-not-exist.toml", alloc)
	}

	// 3. `browser run`: daemon not running, bad --steps JSON, and shorthand `wait` usage mentioning `networkidle`.
	{
		c := _hb_run_capture({"browser", "run", "--session", "absent", "click", "#a", "--json"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Diag_Error)
		_hb_expect_browser_error_jsonl(t, c.stdout, "DAEMON_NOT_RUNNING", "not running", alloc)
	}
	{
		c := _hb_run_capture({"browser", "run", "--steps", "{bad-json", "--json"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		_hb_expect_browser_error_jsonl(t, c.stdout, "X9470", "", alloc)
	}
	{
		c := _hb_run_capture({"browser", "run", "wait", "--json"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		_hb_expect_browser_error_jsonl(t, c.stdout, "USAGE_ERROR", "networkidle", alloc)
	}

	// 4. `browser snapshot`, `screenshot`, `status`, `stop` errors with --json.
	{
		c := _hb_run_capture({"browser", "snapshot", "--session", "absent", "--json"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Diag_Error)
		_hb_expect_browser_error_jsonl(t, c.stdout, "DAEMON_NOT_RUNNING", "not running", alloc)
	}
	{
		c := _hb_run_capture({"browser", "screenshot", "--session", "absent", "--json"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Diag_Error)
		_hb_expect_browser_error_jsonl(t, c.stdout, "DAEMON_NOT_RUNNING", "not running", alloc)
	}
	{
		c := _hb_run_capture({"browser", "screenshot", "--full-page", "--selector", "#x", "--json"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		_hb_expect_browser_error_jsonl(t, c.stdout, "USAGE_ERROR", "cannot be combined", alloc)
	}
	{
		c := _hb_run_capture({"browser", "status", "--unknown-flag", "--json"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		_hb_expect_browser_error_jsonl(t, c.stdout, "USAGE_ERROR", "unexpected argument", alloc)
	}
	{
		c := _hb_run_capture({"browser", "stop", "--unknown-flag", "--json"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		_hb_expect_browser_error_jsonl(t, c.stdout, "USAGE_ERROR", "unexpected argument", alloc)
	}
}

@(test)
test_e2e_launch_failure_vs_browser_not_found_exit_codes :: proc(t: ^testing.T) {
	alloc := context.allocator

	tmp_dir, tmp_err := os.make_directory_temp("", "mimir-cli-e2e-exit-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	// 1. Missing binary (X9451) -> Exit_Code.Usage_Or_Config (2).
	{
		c := _hb_run_capture(
			{"test", "e2e", "--browser", "/nonexistent/mimir-missing-chrome", "--steps", `[{"action":"goto","url":"about:blank"}]`},
			tmp_dir,
			alloc,
		)
		defer _hb_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, strings.contains(c.stderr, "X9451"))
	}

	// 2. Existing executable that crashes immediately on launch (X9452) -> Exit_Code.Diag_Error (1)!
	fake_bin, jerr := os.join_path({tmp_dir, "crashing-chrome.sh"}, alloc)
	testing.expect_value(t, jerr, mem.Allocator_Error.None)
	defer delete(fake_bin, alloc)
	testing.expect_value(t, os.write_entire_file(fake_bin, "#!/bin/sh\necho 'simulated crash' >&2\nexit 1\n"), nil)
	fake_c, _ := strings.clone_to_cstring(fake_bin, alloc)
	defer delete(fake_c, alloc)
	testing.expect_value(t, posix.chmod(fake_c, {.IRUSR, .IWUSR, .IXUSR}), posix.result.OK)

	{
		c := _hb_run_capture(
			{"test", "e2e", "--browser", fake_bin, "--steps", `[{"action":"goto","url":"about:blank"}]`},
			tmp_dir,
			alloc,
		)
		defer _hb_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Diag_Error)
		testing.expect(t, strings.contains(c.stderr, "X9452"))
	}
}

@(test)
test_load_live_daemon_state_concurrent_boot_window :: proc(t: ^testing.T) {
	alloc := context.allocator

	tmp_dir, tmp_err := os.make_directory_temp("", "mimir-cli-bootwin-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	st_path, st_err := daemon.resolve_state_path(tmp_dir, "bootrace", alloc)
	testing.expect_value(t, st_err, daemon.Daemon_Error.None)
	defer delete(st_path, alloc)

	lock_path, lp_err := daemon.resolve_lock_path_from_state(st_path, alloc)
	testing.expect_value(t, lp_err, daemon.Daemon_Error.None)
	defer delete(lock_path, alloc)

	// Acquire the exclusive flock on a separate helper (simulated via second lock fd) BEFORE state exists.
	// Note: flock is per open file description on Linux/macOS, so holding lock_fd in-process blocks a second open!
	lock_fd, lerr := daemon.acquire_lock_file(lock_path, alloc)
	testing.expect_value(t, lerr, daemon.Daemon_Error.None)
	defer daemon.release_lock_file(lock_fd)

	Boot_Ctx :: struct {
		st_path: string,
		alloc:   mem.Allocator,
	}
	ctx := Boot_Ctx{st_path = st_path, alloc = alloc}
	th := thread.create(proc(th: ^thread.Thread) {
		c := (^Boot_Ctx)(th.data)
		// Sleep 350ms (longer than the old 200ms retry cap!) before publishing state file.
		time.sleep(350 * time.Millisecond)
		st := daemon.Daemon_State{
			pid          = i32(os.get_pid()),
			pgid         = i32(posix.getpgrp()),
			session_name = "bootrace",
			sock_path    = "/tmp/dummy.sock",
			token        = "0123456789abcdef0123456789abcdef",
		}
		_ = daemon.state_write(c.st_path, &st, c.alloc)
	})
	th.data = &ctx
	thread.start(th)
	defer {
		thread.join(th)
		thread.destroy(th)
	}

	// With widened wait_timeout_ms (2000ms), `_load_live_daemon_state` converges cleanly!
	loaded, live := _load_live_daemon_state(tmp_dir, "bootrace", alloc, 2000)
	defer daemon.daemon_state_destroy(&loaded)
	testing.expect(t, live)
	testing.expect_value(t, loaded.session_name, "bootrace")
	testing.expect_value(t, loaded.pid, i32(os.get_pid()))
}

@(test)
test_browser_daemon_custom_timeouts_and_dead_chrome_json_error :: proc(t: ^testing.T) {
	alloc := context.allocator

	disc, derr := bproc.discover_browser({}, alloc)
	defer bproc.discover_result_destroy(&disc)
	if derr != .None {
		return
	}

	tmp_dir, tmp_err := os.make_directory_temp("", "mimir-cli-h2-live-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	// 1. Verify daemon honors configured `action_timeout_ms` & `expect_timeout_ms` (T7 P1-10)
	//    instead of hardcoded 10s / 5s!
	d, init_detail, init_err := _browser_daemon_init(
		_Browser_Daemon_Config{
			workspace_root        = tmp_dir,
			session_name          = "h2to",
			viewport              = "800x600",
			idle_timeout_s        = 60,
			action_timeout_ms     = 250,
			navigation_timeout_ms = 5000,
			expect_timeout_ms     = 200,
			ready_pipe_fd         = -1,
			browser_opts          = bproc.Chrome_Options{
				browser_path = disc.path,
				sandbox      = .Auto,
				headed       = false,
			},
		},
		alloc,
	)
	delete(init_detail, alloc)
	testing.expect(t, init_err == .None && d != nil)
	if init_err != .None || d == nil {
		return
	}
	testing.expect_value(t, d.action_timeout_ms, 250)
	testing.expect_value(t, d.navigation_timeout_ms, 5000)
	testing.expect_value(t, d.expect_timeout_ms, 200)

	d_th := thread.create(_hb_daemon_thread_proc)
	d_th.data = d
	thread.start(d_th)
	defer {
		_browser_daemon_request_stop(d)
		thread.join(d_th)
		thread.destroy(d_th)
		_browser_daemon_destroy(d)
	}

	// Expect missing element WITHOUT passing `--timeout-ms`: daemon default 200ms fires fast (< 2500ms, not 5000ms!).
	t0 := time.tick_now()
	{
		c := _hb_run_capture(
			{"browser", "run", "--session", "h2to", "expect", "visible", "#never-exists", "--json"},
			tmp_dir,
			alloc,
		)
		defer _hb_capture_destroy(&c)
		elapsed_ms := int(time.tick_since(t0) / time.Millisecond)
		testing.expect_value(t, c.code, Exit_Code.Diag_Error)
		testing.expectf(t, elapsed_ms < 2500, "daemon expect_timeout_ms=200 should fail quickly, took %dms", elapsed_ms)
		testing.expect(t, strings.contains(c.stdout, `"passed":false`))
	}

	// 2. Kill Chrome while daemon remains alive -> verify `status` reports `browser_running: false`
	//    and `snapshot --json` / `run --json` emit valid RFC 8259 JSONL error objects with `X9450`!
	if d.browser != nil && d.browser.chrome != nil && d.browser.chrome.child.pgid > 1 {
		_ = bproc.signal_process_group(d.browser.chrome.child.pgid, .Kill)
		// Wait briefly for CDP transport to detect closed socket.
		for _ in 0 ..< 40 {
			if d.browser == nil || d.browser.cdp == nil || sync.atomic_load_explicit(&d.browser.cdp.closed, .Acquire) {
				break
			}
			time.sleep(25 * time.Millisecond)
		}

		{
			c := _hb_run_capture({"browser", "status", "--session", "h2to", "--json"}, tmp_dir, alloc)
			defer _hb_capture_destroy(&c)
			testing.expect_value(t, c.code, Exit_Code.Ok)
			testing.expect(t, strings.contains(c.stdout, `"running":true`))
			testing.expect(t, strings.contains(c.stdout, `"browser_running":false`))
		}
		{
			c := _hb_run_capture({"browser", "snapshot", "--session", "h2to", "--json"}, tmp_dir, alloc)
			defer _hb_capture_destroy(&c)
			testing.expect_value(t, c.code, Exit_Code.Diag_Error)
			_hb_expect_browser_error_jsonl(t, c.stdout, "X9450", "Chrome exited", alloc)
		}
		{
			c := _hb_run_capture({"browser", "run", "--session", "h2to", "reload", "--json"}, tmp_dir, alloc)
			defer _hb_capture_destroy(&c)
			testing.expect_value(t, c.code, Exit_Code.Diag_Error)
			_hb_expect_browser_error_jsonl(t, c.stdout, "X9450", "Chrome exited", alloc)
		}
	}
}

@(test)
test_live_detached_dead_chrome_recovery_and_concurrent_start :: proc(t: ^testing.T) {
	alloc := context.allocator

	bin_path := ""
	if os.is_file("bin/mimir") {
		if abs_b, aerr := os.get_absolute_path("bin/mimir", alloc); aerr == nil {
			bin_path = abs_b
		}
	} else if os.is_file("../../bin/mimir") {
		if abs_b, aerr := os.get_absolute_path("../../bin/mimir", alloc); aerr == nil {
			bin_path = abs_b
		}
	}
	if len(bin_path) == 0 {
		return
	}
	defer delete(bin_path, alloc)

	disc, derr := bproc.discover_browser({}, alloc)
	defer bproc.discover_result_destroy(&disc)
	if derr != .None {
		return
	}

	tmp_dir, tmp_err := os.make_directory_temp("", "mimir-cli-h2-det-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	// 1. Concurrent `mimir browser start` (2 processes launched simultaneously!) must BOTH exit 0
	//    with valid JSONL and converge onto the same live daemon!
	defer {
		_, so, se, _ := os.process_exec(os.Process_Desc{
			working_dir = tmp_dir,
			command     = []string{bin_path, "browser", "stop", "--session", "conc1"},
		}, alloc)
		delete(so, alloc)
		delete(se, alloc)
	}

	Conc_Ctx :: struct {
		bin_path: string,
		tmp_dir:  string,
		ok:       bool,
		out:      string,
		alloc:    mem.Allocator,
	}
	ctxs: [2]Conc_Ctx
	ths: [2]^thread.Thread
	for i in 0 ..< 2 {
		ctxs[i] = Conc_Ctx{bin_path = bin_path, tmp_dir = tmp_dir, alloc = alloc}
		ths[i] = thread.create(proc(th: ^thread.Thread) {
			c := (^Conc_Ctx)(th.data)
			st, out, err_b, perr := os.process_exec(os.Process_Desc{
				working_dir = c.tmp_dir,
				command     = []string{c.bin_path, "browser", "start", "--session", "conc1", "--json"},
			}, c.alloc)
			delete(err_b, c.alloc)
			c.out = string(out)
			sync.atomic_store_explicit(&c.ok, perr == nil && st.exited && st.exit_code == 0, .Release)
		})
		ths[i].data = &ctxs[i]
		thread.start(ths[i])
	}
	for i in 0 ..< 2 {
		thread.join(ths[i])
		thread.destroy(ths[i])
		defer delete(ctxs[i].out, alloc)
		testing.expectf(t, sync.atomic_load_explicit(&ctxs[i].ok, .Acquire), "concurrent start[%d] failed: out=%q", i, ctxs[i].out)
		testing.expect(t, strings.contains(ctxs[i].out, `"type":"browser_start"`))
		testing.expect(t, strings.contains(ctxs[i].out, `"ok":true`))
	}

	// 2. Dead Chrome recovery trap (H2-3): start detached session, kill ONLY Chrome (leaving daemon alive),
	//    then run `mimir browser start` and verify ONE command recovers cleanly to `browser_running: true`!
	defer {
		_, so, se, _ := os.process_exec(os.Process_Desc{
			working_dir = tmp_dir,
			command     = []string{bin_path, "browser", "stop", "--session", "rec1"},
		}, alloc)
		delete(so, alloc)
		delete(se, alloc)
	}

	{
		st, out, err_b, perr := os.process_exec(os.Process_Desc{
			working_dir = tmp_dir,
			command     = []string{bin_path, "browser", "start", "--session", "rec1", "--json"},
		}, alloc)
		defer delete(out, alloc)
		defer delete(err_b, alloc)
		testing.expectf(t, perr == nil && st.exited && st.exit_code == 0, "start rec1 failed: stderr=%q stdout=%q", string(err_b), string(out))
	}

	// Read daemon PID and kill its child Chrome process(es) via /proc on Linux!
	when ODIN_OS == .Linux {
		st_path, stp_err := daemon.resolve_state_path(tmp_dir, "rec1", alloc)
		testing.expect_value(t, stp_err, daemon.Daemon_Error.None)
		defer delete(st_path, alloc)
		dst, rerr := daemon.state_read(st_path, alloc)
		testing.expect_value(t, rerr, daemon.Daemon_Error.None)
		defer daemon.daemon_state_destroy(&dst)

		// Find direct children of `dst.pid` via `/proc/<pid>/task/<pid>/children` and SIGKILL their PGID.
		format_pid_dec :: proc(buf: []u8, v: i32) -> string {
			if v <= 0 {
				buf[0] = '0'
				return string(buf[:1])
			}
			n := int(v)
			idx := len(buf)
			for n > 0 && idx > 0 {
				idx -= 1
				buf[idx] = u8('0' + (n % 10))
				n /= 10
			}
			return string(buf[idx:])
		}
		parse_pid_dec :: proc(s: string) -> (i32, bool) {
			if len(s) == 0 || len(s) > 10 {
				return 0, false
			}
			val: i64 = 0
			for i in 0 ..< len(s) {
				if s[i] < '0' || s[i] > '9' {
					return 0, false
				}
				val = val * 10 + i64(s[i] - '0')
			}
			return i32(val), val > 0
		}
		pid_buf: [24]u8 = ---
		pid_s := format_pid_dec(pid_buf[:], dst.pid)
		ch_path, ch_err := strings.concatenate({"/proc/", pid_s, "/task/", pid_s, "/children"}, alloc)
		testing.expect_value(t, ch_err, mem.Allocator_Error.None)
		defer delete(ch_path, alloc)
		if ch_bytes, cerr := os.read_entire_file(ch_path, alloc); cerr == nil {
			defer delete(ch_bytes, alloc)
			fields := strings.fields(string(ch_bytes), alloc)
			defer delete(fields, alloc)
			for f in fields {
				if cpid, ok := parse_pid_dec(f); ok && cpid > 1 {
					_ = bproc.signal_process_group(cpid, .Kill)
					_ = bproc.signal_pid(cpid, .Kill)
				}
			}
			// Wait until daemon reports `browser_running: false`.
			for _ in 0 ..< 40 {
				st, out, err_b, perr := os.process_exec(os.Process_Desc{
					working_dir = tmp_dir,
					command     = []string{bin_path, "browser", "status", "--session", "rec1", "--json"},
				}, alloc)
				s_out := string(out)
				dead := perr == nil && st.exited && strings.contains(s_out, `"browser_running":false`)
				delete(out, alloc)
				delete(err_b, alloc)
				if dead {
					break
				}
				time.sleep(50 * time.Millisecond)
			}

			// Now `mimir browser start` MUST recycle the stale daemon and recover cleanly in ONE command!
			st2, out2, err2, perr2 := os.process_exec(os.Process_Desc{
				working_dir = tmp_dir,
				command     = []string{bin_path, "browser", "start", "--session", "rec1", "--json"},
			}, alloc)
			defer delete(out2, alloc)
			defer delete(err2, alloc)
			testing.expectf(t, perr2 == nil && st2.exited && st2.exit_code == 0, "recovery start failed: stderr=%q stdout=%q", string(err2), string(out2))
			testing.expect(t, strings.contains(string(out2), `"already_running":false`))

			// Verify recovered daemon has a healthy live Chrome!
			st3, out3, err3, perr3 := os.process_exec(os.Process_Desc{
				working_dir = tmp_dir,
				command     = []string{bin_path, "browser", "status", "--session", "rec1", "--json"},
			}, alloc)
			defer delete(out3, alloc)
			defer delete(err3, alloc)
			testing.expect(t, perr3 == nil && st3.exited && st3.exit_code == 0)
			testing.expect(t, strings.contains(string(out3), `"browser_running":true`))
		}
	}
}

@(test)
test_browser_run_sota_shorthands_and_serialization :: proc(t: ^testing.T) {
	alloc := context.allocator

	cases := [?][]string{
		{"set_cookie", "sid", "v1"},
		{"set_cookie", "sid", "v1", "http://127.0.0.1:8080/"},
		{"clear_cookies"},
		{"get_cookies"},
		{"set_storage", "local", "k", "v"},
		{"remove_storage", "session", "k"},
		{"clear_storage"},
		{"clear_storage", "local"},
		{"drag", "#src", "#dst"},
		{"wait_download"},
		{"wait_download", "report.csv"},
		{"wait_popup"},
		{"switch_tab", "0"},
		{"switch_tab", "latest"},
		{"switch_tab", "title=Popup"},
		{"switch_tab", "url=/dash"},
		{"close_tab"},
		{"tabs"},
	}

	for pos in cases {
		built, emsg, ok := _build_shorthand_step_json(pos, alloc)
		testing.expectf(t, ok, "shorthand %v failed: %s", pos, emsg)
		delete(emsg, alloc)
		if ok {
			sc, pmsg, perr := runner.parse_scenario_json(built, alloc)
			testing.expectf(t, perr == .None, "DSL parse failed for %v (%s): %s", pos, built, pmsg)
			delete(pmsg, alloc)
			if perr == .None {
				reserialized, sok := _serialize_scenario_to_json(&sc, alloc)
				testing.expect(t, sok)
				sc2, pmsg2, perr2 := runner.parse_scenario_json(reserialized, alloc)
				testing.expectf(t, perr2 == .None, "roundtrip parse failed for %v: %s", pos, pmsg2)
				delete(pmsg2, alloc)
				runner.scenario_destroy(&sc2)
				delete(reserialized, alloc)
				runner.scenario_destroy(&sc)
			}
			delete(built, alloc)
		}
	}

	// Bad argument counts, negative tab indices, & invalid storage kind MUST fail cleanly!
	bad_cases := [?][]string{
		{"drag", "#only-one"},
		{"set_cookie", "only-name"},
		{"set_storage", "local", "only-key"},
		{"remove_storage", "local"},
		{"switch_tab"},
		{"switch_tab", "-1"},
		{"switch_tab", "-42"},
	}
	for bad in bad_cases {
		built, emsg, ok := _build_shorthand_step_json(bad, alloc)
		testing.expect(t, !ok)
		delete(built, alloc)
		delete(emsg, alloc)
	}
}

@(private = "file")
_CLI_SOTA_Srv :: struct {
	listener: net.TCP_Socket,
	port:     int,
	stop:     bool,
}

@(private = "file")
_cli_sota_http_proc :: proc(th: ^thread.Thread) {
	srv := (^_CLI_SOTA_Srv)(th.data)
	for !sync.atomic_load_explicit(&srv.stop, .Acquire) {
		sock, _, err := net.accept_tcp(srv.listener)
		if err != nil {
			break
		}
		_ = net.set_option(sock, .Receive_Timeout, 150 * time.Millisecond)
		_ = net.set_option(sock, .Send_Timeout, 1 * time.Second)
		buf: [1024]u8
		n, rerr := net.recv_tcp(sock, buf[:])
		if rerr == nil && n > 0 {
			req := string(buf[:n])
			if strings.has_prefix(req, "GET /dl") {
				csv := "k,v\nx,42\n"
				hdr := fmt.aprintf(
					"HTTP/1.1 200 OK\r\nContent-Type: text/csv\r\nContent-Disposition: attachment; filename=\"cli-report.csv\"\r\nContent-Length: %d\r\nConnection: close\r\n\r\n",
					len(csv),
					allocator = context.allocator,
				)
				_, _ = net.send_tcp(sock, transmute([]u8)hdr)
				_, _ = net.send_tcp(sock, transmute([]u8)csv)
				delete(hdr, context.allocator)
			} else if strings.has_prefix(req, "GET /pop") {
				pop := `<!doctype html><html><head><meta charset="utf-8"><title>CLI Popup</title></head><body><div id="cp">cli-popup-ok</div></body></html>`
				hdr := fmt.aprintf(
					"HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: %d\r\nConnection: close\r\n\r\n",
					len(pop),
					allocator = context.allocator,
				)
				_, _ = net.send_tcp(sock, transmute([]u8)hdr)
				_, _ = net.send_tcp(sock, transmute([]u8)pop)
				delete(hdr, context.allocator)
			} else {
				html := `<!doctype html><html><head><meta charset="utf-8"><title>CLI SOTA</title>
<style>.row{display:flex;gap:20px;}.b{width:90px;height:44px;border:1px solid #333;}</style></head>
<body>
  <div class="row"><div id="cs" class="b" draggable="true">S</div><div id="cd" class="b">D</div><span id="co">idle</span></div>
  <a id="cdl" download="cli-report.csv" href="/dl">DL</a>
  <a id="cpop" target="_blank" href="/pop">Pop</a>
  <script>
    document.getElementById("cs").addEventListener("dragstart", function(e){ e.dataTransfer.setData("text/plain","cli-dnd"); });
    document.getElementById("cd").addEventListener("dragover", function(e){ e.preventDefault(); });
    document.getElementById("cd").addEventListener("drop", function(e){ e.preventDefault(); document.getElementById("co").textContent=e.dataTransfer.getData("text/plain"); });
  </script>
</body></html>`
				hdr := fmt.aprintf(
					"HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: %d\r\nConnection: close\r\n\r\n",
					len(html),
					allocator = context.allocator,
				)
				_, _ = net.send_tcp(sock, transmute([]u8)hdr)
				_, _ = net.send_tcp(sock, transmute([]u8)html)
				delete(hdr, context.allocator)
			}
		}
		net.close(sock)
	}
}

@(test)
test_live_browser_daemon_sota_shorthands :: proc(t: ^testing.T) {
	alloc := context.allocator

	disc, derr := bproc.discover_browser({}, alloc)
	defer bproc.discover_result_destroy(&disc)
	if derr != .None {
		return
	}

	listener, lerr := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	testing.expect(t, lerr == nil)
	ep, _ := net.bound_endpoint(listener)

	srv := _CLI_SOTA_Srv{listener = listener, port = ep.port}
	srv_th := thread.create(_cli_sota_http_proc)
	srv_th.data = &srv
	thread.start(srv_th)
	defer {
		sync.atomic_store_explicit(&srv.stop, true, .Release)
		_ = net.shutdown(listener, .Both)
		if ws, werr := net.dial_tcp_from_endpoint(net.Endpoint{address = net.IP4_Loopback, port = srv.port}); werr == nil {
			net.close(ws)
		}
		net.close(listener)
		thread.join(srv_th)
		thread.destroy(srv_th)
	}

	tmp_dir, tmp_err := os.make_directory_temp("", "mimir-cli-sota-live-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	d, init_detail, init_err := _browser_daemon_init(
		_Browser_Daemon_Config{
			workspace_root        = tmp_dir,
			session_name          = "sota1",
			viewport              = "1024x720",
			idle_timeout_s        = 60,
			action_timeout_ms     = 5000,
			navigation_timeout_ms = 8000,
			expect_timeout_ms     = 5000,
			ready_pipe_fd         = -1,
			browser_opts          = bproc.Chrome_Options{
				browser_path = disc.path,
				sandbox      = .Auto,
				headed       = false,
			},
		},
		alloc,
	)
	delete(init_detail, alloc)
	testing.expect(t, init_err == .None && d != nil)
	if init_err != .None || d == nil {
		return
	}

	d_th := thread.create(_hb_daemon_thread_proc)
	d_th.data = d
	thread.start(d_th)
	defer {
		_browser_daemon_request_stop(d)
		thread.join(d_th)
		thread.destroy(d_th)
		_browser_daemon_destroy(d)
	}

	url := fmt.aprintf("http://127.0.0.1:%d/", srv.port, allocator = alloc)
	defer delete(url, alloc)

	// 1. goto + set_cookie + get_cookies + clear_cookies
	{
		c := _hb_run_capture({"browser", "run", "--session", "sota1", "goto", url, "--json"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
	}
	{
		c := _hb_run_capture({"browser", "run", "--session", "sota1", "set_cookie", "tok", "abc", "--json"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
	}
	{
		c := _hb_run_capture({"browser", "run", "--session", "sota1", "get_cookies", "--json"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c.stdout, "tok"))
		testing.expect(t, strings.contains(c.stdout, "abc"))
	}
	{
		c := _hb_run_capture({"browser", "run", "--session", "sota1", "clear_cookies", "--json"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
	}

	// 2. set_storage + remove_storage + clear_storage + invalid kind rejected with exit 2!
	{
		c := _hb_run_capture({"browser", "run", "--session", "sota1", "set_storage", "local", "k1", "v1", "--json"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
	}
	{
		c := _hb_run_capture({"browser", "run", "--session", "sota1", "remove_storage", "local", "k1", "--json"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
	}
	{
		c := _hb_run_capture({"browser", "run", "--session", "sota1", "clear_storage", "all", "--json"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
	}
	{
		c := _hb_run_capture({"browser", "run", "--session", "sota1", "set_storage", "bogus", "k1", "v1", "--json"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
	}

	// 3. drag shorthand
	{
		c := _hb_run_capture({"browser", "run", "--session", "sota1", "drag", "#cs", "#cd", "--json"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
	}
	{
		c := _hb_run_capture({"browser", "run", "--session", "sota1", "expect", "text", "#co", "cli-dnd", "--json"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
	}

	// 4. click download + wait_download shorthand (verify per-session downloads_dir confinement!)
	{
		c := _hb_run_capture({"browser", "run", "--session", "sota1", "click", "#cdl", "--json"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
	}
	{
		c := _hb_run_capture({"browser", "run", "--session", "sota1", "wait_download", "cli-report.csv", "--json"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c.stdout, "cli-report.csv"))
		testing.expect(t, strings.contains(c.stdout, "/downloads/sota1/"))
	}

	// P2: Negative tab index MUST exit with code 2 (Usage_Or_Config)!
	{
		c := _hb_run_capture({"browser", "run", "--session", "sota1", "switch_tab", "-1", "--json"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
	}

	// 5. popup + tabs + status (reporting tab_count: 2) + switch_tab + close_tab shorthands!
	{
		c := _hb_run_capture({"browser", "run", "--session", "sota1", "click", "#cpop", "--json"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
	}
	{
		c := _hb_run_capture({"browser", "run", "--session", "sota1", "wait_popup", "--json"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c.stdout, "CLI Popup"))
	}
	{
		c := _hb_run_capture({"browser", "status", "--session", "sota1", "--json"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c.stdout, `"tab_count":2`))
		testing.expect(t, strings.contains(c.stdout, `"tabs":[`))
	}
	{
		c := _hb_run_capture({"browser", "run", "--session", "sota1", "tabs", "--json"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c.stdout, "CLI Popup"))
	}
	{
		c := _hb_run_capture({"browser", "run", "--session", "sota1", "switch_tab", "0", "--json"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
	}
	{
		c := _hb_run_capture({"browser", "run", "--session", "sota1", "switch_tab", "latest", "--json"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
	}
	{
		c := _hb_run_capture({"browser", "run", "--session", "sota1", "close_tab", "--json"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
	}

	// 6. BUG-2A-2: Relative `goto /pop` and `--file <scenario.e2e.toml>` with relative `url = "/"`
	//    MUST derive fallback origin from live daemon's active tab URL instead of failing with X9450!
	{
		c := _hb_run_capture({"browser", "run", "--session", "sota1", "goto", "/pop", "--json"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "relative goto /pop failed: code=%v stdout=%s stderr=%s", c.code, c.stdout, c.stderr)
		testing.expect(t, strings.contains(c.stdout, "/pop"))
	}
	{
		rel_toml := `name = "relative-daemon-file"
[[steps]]
action = "goto"
url = "/"
[[steps]]
action = "expect"
assert = "title"
text = "CLI SOTA"
`
		sc_path, _ := os.join_path({tmp_dir, "rel.e2e.toml"}, alloc)
		defer delete(sc_path, alloc)
		testing.expect_value(t, os.write_entire_file(sc_path, rel_toml), nil)

		c := _hb_run_capture({"browser", "run", "--session", "sota1", "--file", sc_path, "--json"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "--file with relative url failed: code=%v stdout=%s stderr=%s", c.code, c.stdout, c.stderr)
	}

	// 7. BUG-2A-4: `scroll` shorthand executes cleanly on live daemon!
	{
		c := _hb_run_capture({"browser", "run", "--session", "sota1", "scroll", "0", "120", "--json"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "scroll shorthand failed: code=%v stdout=%s stderr=%s", c.code, c.stdout, c.stderr)
	}

	// 8. BUG-2B-3: `mock` `passthrough = true` passes through to the real server instead of returning empty body!
	{
		steps := `[{"action":"mock","url":"*/pop","delay_ms":50,"times":1,"passthrough":true},{"action":"eval","expr":"fetch('/pop').then(r => r.text())"}]`
		c := _hb_run_capture({"browser", "run", "--session", "sota1", "--steps", steps, "--json"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "passthrough mock failed: code=%v stdout=%s stderr=%s", c.code, c.stdout, c.stderr)
		testing.expectf(t, strings.contains(c.stdout, "CLI Popup"), "expected real /pop body via passthrough=true, got: %s", c.stdout)
	}
}

@(test)
test_compact_line_diff_unit :: proc(t: ^testing.T) {
	alloc := context.allocator

	// Identical -> (no changes), changed=false
	d0, ch0 := _compute_compact_line_diff("a\nb\nc\n", "a\nb\nc", alloc)
	testing.expect_value(t, d0, "(no changes)")
	testing.expect(t, !ch0)
	delete(d0, alloc)

	// Added line in middle
	d1, ch1 := _compute_compact_line_diff("line1\nline2\nline4", "line1\nline2\nline3\nline4", alloc)
	testing.expect(t, ch1)
	testing.expect_value(t, d1, "+ line3")
	delete(d1, alloc)

	// Replaced line
	d2, ch2 := _compute_compact_line_diff("hdr\n- button \"Old\" [@e1]\nfoot", "hdr\n- button \"New\" [@e1]\nfoot", alloc)
	testing.expect(t, ch2)
	testing.expect_value(t, d2, "- - button \"Old\" [@e1]\n+ - button \"New\" [@e1]")
	delete(d2, alloc)
}

@(private = "file")
_CLI_Telemetry_Srv :: struct {
	listener: net.TCP_Socket,
	port:     int,
	stop:     bool,
}

@(private = "file")
_cli_telemetry_http_proc :: proc(th: ^thread.Thread) {
	srv := (^_CLI_Telemetry_Srv)(th.data)
	for !sync.atomic_load_explicit(&srv.stop, .Acquire) {
		sock, _, err := net.accept_tcp(srv.listener)
		if err != nil {
			break
		}
		_ = net.set_option(sock, .Receive_Timeout, 150 * time.Millisecond)
		_ = net.set_option(sock, .Send_Timeout, 1 * time.Second)
		buf: [1024]u8
		n, rerr := net.recv_tcp(sock, buf[:])
		if rerr == nil && n > 0 {
			req := string(buf[:n])
			if strings.has_prefix(req, "GET /api/fail") || strings.has_prefix(req, "GET /favicon.ico") {
				body := "missing"
				hdr := fmt.aprintf(
					"HTTP/1.1 404 Not Found\r\nContent-Type: text/plain\r\nContent-Length: %d\r\nConnection: close\r\n\r\n",
					len(body),
					allocator = context.allocator,
				)
				_, _ = net.send_tcp(sock, transmute([]u8)hdr)
				_, _ = net.send_tcp(sock, transmute([]u8)body)
				delete(hdr, context.allocator)
			} else {
				html := `<!doctype html><html><head><meta charset="utf-8"><title>Telemetry & Diff</title></head>` +
					`<body><h1 id="hd">Tasks</h1>` +
					`<button id="add-btn" type="button" onclick="const li=document.createElement('li');li.textContent='New Item';document.getElementById('list').appendChild(li);">Add Task</button>` +
					`<ul id="list"><li>Initial Item</li></ul></body></html>`
				hdr := fmt.aprintf(
					"HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: %d\r\nConnection: close\r\n\r\n",
					len(html),
					allocator = context.allocator,
				)
				_, _ = net.send_tcp(sock, transmute([]u8)hdr)
				_, _ = net.send_tcp(sock, transmute([]u8)html)
				delete(hdr, context.allocator)
			}
		}
		net.close(sock)
	}
}

@(test)
test_live_browser_run_inline_telemetry_and_snapshot_diff :: proc(t: ^testing.T) {
	alloc := context.allocator

	disc, derr := bproc.discover_browser({}, alloc)
	defer bproc.discover_result_destroy(&disc)
	if derr != .None {
		return
	}

	listener, lerr := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	testing.expect(t, lerr == nil)
	ep, _ := net.bound_endpoint(listener)

	srv := _CLI_Telemetry_Srv{listener = listener, port = ep.port}
	srv_th := thread.create(_cli_telemetry_http_proc)
	srv_th.data = &srv
	thread.start(srv_th)
	defer {
		sync.atomic_store_explicit(&srv.stop, true, .Release)
		_ = net.shutdown(listener, .Both)
		if ws, werr := net.dial_tcp_from_endpoint(net.Endpoint{address = net.IP4_Loopback, port = srv.port}); werr == nil {
			net.close(ws)
		}
		net.close(listener)
		thread.join(srv_th)
		thread.destroy(srv_th)
	}

	tmp_dir, tmp_err := os.make_directory_temp("", "mimir-cli-ux-live-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	// Write mimir.toml ignoring /favicon.ico so initial page load has net_errors=0!
	cfg_path, _ := os.join_path({tmp_dir, "mimir.toml"}, alloc)
	defer delete(cfg_path, alloc)
	cfg_body := "[workspace]\ninclude = [\"src/**\"]\nignore = []\nrespect_gitignore = false\nthreads = 1\n\n[test.e2e]\nignore_network_urls = [\"/favicon.ico\"]\nignore_console_errors = [\"IGNORED_NOISE\"]\n"
	testing.expect_value(t, os.write_entire_file(cfg_path, transmute([]u8)cfg_body), nil)

	d, init_detail, init_err := _browser_daemon_init(
		_Browser_Daemon_Config{
			workspace_root        = tmp_dir,
			session_name          = "ux1",
			viewport              = "1024x720",
			idle_timeout_s        = 60,
			action_timeout_ms     = 5000,
			navigation_timeout_ms = 8000,
			expect_timeout_ms     = 5000,
			ready_pipe_fd         = -1,
			browser_opts          = bproc.Chrome_Options{
				browser_path = disc.path,
				sandbox      = .Auto,
				headed       = false,
			},
		},
		alloc,
	)
	delete(init_detail, alloc)
	testing.expect(t, init_err == .None && d != nil)
	if init_err != .None || d == nil {
		return
	}

	d_th := thread.create(_hb_daemon_thread_proc)
	d_th.data = d
	thread.start(d_th)
	defer {
		_browser_daemon_request_stop(d)
		thread.join(d_th)
		thread.destroy(d_th)
		_browser_daemon_destroy(d)
	}

	url := fmt.aprintf("http://127.0.0.1:%d/", srv.port, allocator = alloc)
	defer delete(url, alloc)

	// 1. Clean `browser run goto` emits `js_errors=0 net_errors=0` in text mode!
	{
		c := _hb_run_capture({"browser", "run", "--session", "ux1", "goto", url}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expectf(t, strings.contains(c.stdout, "js_errors=0 net_errors=0"), "expected inline zero telemetry, got: %q", c.stdout)
	}

	// 2. Triggering an ignored console error + ignored /favicon.ico MUST report js_errors=0 net_errors=0!
	{
		c := _hb_run_capture(
			{"browser", "run", "--session", "ux1", "eval", "console.error('IGNORED_NOISE x'); fetch('/favicon.ico').then(r => r.status)", "--json"},
			tmp_dir,
			alloc,
		)
		defer _hb_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expectf(t, strings.contains(c.stdout, `"js_errors":0,"net_errors":0`), "expected ignored errors to stay 0, got: %q", c.stdout)
	}

	// 3. Triggering an unignored console error + unignored 404 MUST emit non-zero inline telemetry in BOTH text and JSON!
	{
		c := _hb_run_capture(
			{"browser", "run", "--session", "ux1", "eval", "console.error('SILENT_BOOM_1'); fetch('/api/fail').then(r => r.status)"},
			tmp_dir,
			alloc,
		)
		defer _hb_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expectf(t, strings.contains(c.stdout, "js_errors=1 net_errors=1"), "expected js_errors=1 net_errors=1, got: %q", c.stdout)
		testing.expectf(t, strings.contains(c.stdout, "js_error: SILENT_BOOM_1"), "expected inline js_error line, got: %q", c.stdout)
		testing.expectf(t, strings.contains(c.stdout, "net_error: GET ") && strings.contains(c.stdout, "/api/fail status=404"), "expected inline net_error line, got: %q", c.stdout)
	}

	// 4. Next clean run MUST be delta-only (`js_errors:0, net_errors:0`) — previous errors do NOT repeat!
	{
		c := _hb_run_capture({"browser", "run", "--session", "ux1", "eval", "1 + 1", "--json"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c.stdout, `"type":"browser_run"`))
		testing.expect(t, strings.contains(c.stdout, `"js_errors":0,"net_errors":0`))
	}

	// 5. Non-zero JSONL run emits additive `"js_errors"`, `"net_errors"`, `"js_error_tail"`, `"net_error_tail"`!
	{
		c := _hb_run_capture(
			{"browser", "run", "--session", "ux1", "eval", "console.error('JSON_BOOM_2'); fetch('/api/fail').then(r => r.status)", "--json"},
			tmp_dir,
			alloc,
		)
		defer _hb_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c.stdout, `"js_errors":1,"net_errors":1`))
		testing.expect(t, strings.contains(c.stdout, `"js_error_tail":["JSON_BOOM_2"]`))
		testing.expect(t, strings.contains(c.stdout, `"net_error_tail":["GET `))
	}

	// 6. `snapshot --diff` first call on fresh session -> returns full snapshot with `(initial snapshot)` / `diff:false`!
	{
		c := _hb_run_capture({"browser", "snapshot", "--session", "ux1", "--diff"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expectf(t, strings.contains(c.stdout, "(initial snapshot)"), "expected initial snapshot note, got: %q", c.stdout)
		testing.expect(t, strings.contains(c.stdout, "Add Task"))
		testing.expect(t, strings.contains(c.stdout, "Initial Item"))
	}

	// 7. Second `snapshot --diff` with NO DOM mutation -> returns `(no changes)` and JSON `"diff":true,"changed":false`!
	{
		c := _hb_run_capture({"browser", "snapshot", "--session", "ux1", "--diff"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect_value(t, strings.trim_space(c.stdout), "(no changes)")
	}
	{
		c := _hb_run_capture({"browser", "snapshot", "--session", "ux1", "--diff", "--json"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c.stdout, `"diff":true,"changed":false`))
		testing.expect(t, strings.contains(c.stdout, `"snapshot":"(no changes)"`))
	}

	// 8. Mutate DOM (`click #add-btn`) -> `snapshot --diff` emits ONLY compact `+ ` diff line with "New Item"
	//    and does NOT repeat unchanged "Tasks" / "Add Task" lines!
	{
		c_clk := _hb_run_capture({"browser", "run", "--session", "ux1", "click", "#add-btn"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c_clk)
		testing.expect_value(t, c_clk.code, Exit_Code.Ok)
	}
	{
		c := _hb_run_capture({"browser", "snapshot", "--session", "ux1", "--diff", "--json"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expectf(t, strings.contains(c.stdout, `"diff":true,"changed":true`), "expected changed diff JSON, got: %q", c.stdout)
		testing.expectf(t, strings.contains(c.stdout, "+ ") && strings.contains(c.stdout, "New Item"), "expected + New Item diff, got: %q", c.stdout)
		testing.expect(t, !strings.contains(c.stdout, "Add Task"))
	}

	// 9. Immediately calling `snapshot --diff` again MUST report `(no changes)` (proving baseline updated)!
	{
		c := _hb_run_capture({"browser", "snapshot", "--session", "ux1", "--diff"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect_value(t, strings.trim_space(c.stdout), "(no changes)")
	}
}

@(test)
test_cli_e2e_toml_only_and_custom_cache_dir_browser_daemon :: proc(t: ^testing.T) {
	alloc := context.allocator

	tmp_dir, tmp_err := os.make_directory_temp("", "mimir-cli-e2e-cache-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	e2e_dir, _ := os.join_path({tmp_dir, "tests", "e2e"}, alloc)
	defer delete(e2e_dir, alloc)
	testing.expect_value(t, os.make_directory_all(e2e_dir), nil)

	cfg_path, _ := os.join_path({tmp_dir, "mimir.toml"}, alloc)
	defer delete(cfg_path, alloc)
	cfg_body := `[workspace]
include = ["src/**"]
ignore = [".git/**"]
cache_dir = ".custom-cache"
respect_gitignore = false
threads = 1

[test.e2e]
dir = "tests/e2e"
url = "http://127.0.0.1:5173"
ignore_network_urls = ["/favicon.ico"]
`
	testing.expect_value(t, os.write_entire_file(cfg_path, transmute([]u8)cfg_body), nil)

	// Plant a legacy `.e2e.json` file in `tests/e2e/`.
	json_sc_path, _ := os.join_path({e2e_dir, "legacy.e2e.json"}, alloc)
	defer delete(json_sc_path, alloc)
	testing.expect_value(t, os.write_entire_file(json_sc_path, transmute([]u8)string(`[{"action":"goto","url":"/"}]`)), nil)

	// 1. Directory discovery MUST ignore `.e2e.json` -> exit 2 with "*.e2e.toml" message!
	{
		c := _hb_run_capture({"test", "e2e"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, strings.contains(c.stderr, "*.e2e.toml"))
		testing.expect(t, !strings.contains(c.stderr, "*.e2e.json"))
	}

	// 2. Explicit `.e2e.json` file to `mimir test e2e` MUST fail cleanly with X9470 and exact hint!
	{
		c := _hb_run_capture({"test", "e2e", "tests/e2e/legacy.e2e.json"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, strings.contains(c.stderr, "X9470"))
		testing.expect(t, strings.contains(c.stderr, "E2E scenario files must use '.e2e.toml'"))
		testing.expect(t, strings.contains(c.stderr, "--steps"))
	}

	// 3. Explicit `.e2e.json` file to `mimir browser run --file` MUST fail cleanly with X9470!
	{
		c := _hb_run_capture({"browser", "run", "--file", "tests/e2e/legacy.e2e.json", "--json"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, strings.contains(c.stdout, `"code":"X9470"`))
		testing.expect(t, strings.contains(c.stdout, "E2E scenario files must use '.e2e.toml'"))
	}

	// 4. Live Chrome check: custom `[workspace].cache_dir = ".custom-cache"` moves BOTH `mimir test e2e`
	//    artifacts (`<cache_dir>/e2e/runs/...`) AND `mimir browser` daemon state/socket/screenshots (`<cache_dir>/browser/...`),
	//    and creates `<cache_dir>/.gitignore` = "*\n" without creating `.mimir/`!
	disc, derr := bproc.discover_browser({}, alloc)
	defer bproc.discover_result_destroy(&disc)
	if derr != .None {
		return
	}

	listener, lerr := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	testing.expect(t, lerr == nil)
	ep, _ := net.bound_endpoint(listener)

	srv := _CLI_Telemetry_Srv{listener = listener, port = ep.port}
	srv_th := thread.create(_cli_telemetry_http_proc)
	srv_th.data = &srv
	thread.start(srv_th)
	defer {
		sync.atomic_store_explicit(&srv.stop, true, .Release)
		_ = net.shutdown(listener, .Both)
		if ws, werr := net.dial_tcp_from_endpoint(net.Endpoint{address = net.IP4_Loopback, port = srv.port}); werr == nil {
			net.close(ws)
		}
		net.close(listener)
		thread.join(srv_th)
		thread.destroy(srv_th)
	}

	base_url := fmt.aprintf("http://127.0.0.1:%d", srv.port, allocator = alloc)
	defer delete(base_url, alloc)

	// 4a. Inline `--steps '[...]'` JSON STILL works cleanly and writes artifacts into `.custom-cache/e2e/runs/`!
	{
		c := _hb_run_capture(
			{"test", "e2e", "--url", base_url, "--steps", `[{"action":"goto","url":"/"},{"action":"expect","selector":"#hd","text":"Tasks"}]`, "--json"},
			tmp_dir,
			alloc,
		)
		defer _hb_capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "inline --steps failed: stdout=%s stderr=%s", c.stdout, c.stderr)
		testing.expect(t, strings.contains(c.stdout, "/.custom-cache/e2e/runs/"))
	}

	// 4b. `.e2e.toml` file runs cleanly and places runs in `.custom-cache/e2e/runs/`!
	toml_sc_path, _ := os.join_path({e2e_dir, "smoke.e2e.toml"}, alloc)
	defer delete(toml_sc_path, alloc)
	testing.expect_value(
		t,
		os.write_entire_file(toml_sc_path, transmute([]u8)string("name = \"smoke\"\n\n[[steps]]\naction = \"goto\"\nurl = \"/\"\n")),
		nil,
	)
	{
		c := _hb_run_capture({"test", "e2e", "--url", base_url, "--json"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "discovered .e2e.toml failed: stdout=%s stderr=%s", c.stdout, c.stderr)
		testing.expect(t, strings.contains(c.stdout, `"passed":true`))
		testing.expect(t, strings.contains(c.stdout, "/.custom-cache/e2e/runs/"))
	}

	// 4c. Browser daemon with `cache_dir = ".custom-cache"` creates socket/state/screenshots under `.custom-cache/browser/`!
	d, init_detail, init_err := _browser_daemon_init(
		_Browser_Daemon_Config{
			workspace_root        = tmp_dir,
			cache_dir             = ".custom-cache",
			session_name          = "cc1",
			viewport              = "1024x720",
			idle_timeout_s        = 60,
			action_timeout_ms     = 5000,
			navigation_timeout_ms = 8000,
			expect_timeout_ms     = 5000,
			ready_pipe_fd         = -1,
			browser_opts          = bproc.Chrome_Options{
				browser_path = disc.path,
				sandbox      = .Auto,
				headed       = false,
			},
		},
		alloc,
	)
	delete(init_detail, alloc)
	testing.expect(t, init_err == .None && d != nil)
	if init_err != .None || d == nil {
		return
	}

	d_th := thread.create(_hb_daemon_thread_proc)
	d_th.data = d
	thread.start(d_th)
	defer {
		_browser_daemon_request_stop(d)
		thread.join(d_th)
		thread.destroy(d_th)
		_browser_daemon_destroy(d)
	}

	testing.expect(t, strings.contains(d.state_path, "/.custom-cache/browser/daemon-cc1.json"))

	// CLI `browser status` & `browser screenshot` find the daemon via `[workspace].cache_dir = ".custom-cache"`!
	{
		c := _hb_run_capture({"browser", "status", "--session", "cc1", "--json"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c.stdout, `"running":true`))
	}
	{
		c := _hb_run_capture({"browser", "screenshot", "--session", "cc1", "--json"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "screenshot failed: stdout=%s stderr=%s", c.stdout, c.stderr)
		testing.expect(t, strings.contains(c.stdout, "/.custom-cache/browser/screenshots/"))
	}

	// Verify `<cache_dir>/.gitignore` == "*\n" AND NO `.mimir` directory was created!
	gi_path, _ := os.join_path({tmp_dir, ".custom-cache", ".gitignore"}, alloc)
	defer delete(gi_path, alloc)
	gi_data, gi_err := os.read_entire_file(gi_path, alloc)
	testing.expect_value(t, gi_err, nil)
	defer delete(gi_data, alloc)
	testing.expect_value(t, string(gi_data), "*\n")

	mimir_dir, _ := os.join_path({tmp_dir, ".mimir"}, alloc)
	defer delete(mimir_dir, alloc)
	testing.expect(t, !os.exists(mimir_dir), "custom [workspace].cache_dir must never create .mimir/")
}

@(test)
test_browser_inspect_and_audit_help_validation_and_live_cli :: proc(t: ^testing.T) {
	alloc := context.allocator

	tmp_dir, tmp_err := os.make_directory_temp("", "mimir-cli-inspect-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	// 1. Help & flag validation (exit 0 / exit 2 with strict JSONL errors).
	{
		c := _hb_run_capture({"browser", "--help"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c.stdout, "inspect "))
		testing.expect(t, strings.contains(c.stdout, "audit "))
	}
	{
		c := _hb_run_capture({"browser", "inspect", "--help"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c.stdout, "--matched"))
		testing.expect(t, strings.contains(c.stdout, "--vars"))
	}
	{
		c := _hb_run_capture({"browser", "audit", "--help"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c.stdout, "--checks"))
	}
	{
		c := _hb_run_capture({"browser", "inspect", "--json"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		_hb_expect_browser_error_jsonl(t, c.stdout, "USAGE_ERROR", "<selector>", alloc)
	}
	{
		c := _hb_run_capture({"browser", "audit", "--checks", "bogus", "--json"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		_hb_expect_browser_error_jsonl(t, c.stdout, "USAGE_ERROR", "bogus", alloc)
	}
	{
		c := _hb_run_capture({"browser", "inspect", "#x", "--session", "absent", "--json"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Diag_Error)
		_hb_expect_browser_error_jsonl(t, c.stdout, "DAEMON_NOT_RUNNING", "not running", alloc)
	}
	{
		c := _hb_run_capture({"browser", "audit", "--session", "absent", "--json"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Diag_Error)
		_hb_expect_browser_error_jsonl(t, c.stdout, "DAEMON_NOT_RUNNING", "not running", alloc)
	}

	// 2. Live Chrome daemon + CLI tests for `browser inspect`, `browser audit`, and `browser run expect style/no_overflow`.
	disc, derr := bproc.discover_browser({}, alloc)
	defer bproc.discover_result_destroy(&disc)
	if derr != .None {
		return
	}

	CLI_Inspect_HTTP :: struct {
		listener: net.TCP_Socket,
		port:     int,
		stop:     bool,
	}
	listener, lerr := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	testing.expect(t, lerr == nil)
	ep, _ := net.bound_endpoint(listener)
	hsrv := CLI_Inspect_HTTP{listener = listener, port = ep.port}
	hth := thread.create(proc(th: ^thread.Thread) {
		s := (^CLI_Inspect_HTTP)(th.data)
		for !sync.atomic_load_explicit(&s.stop, .Acquire) {
			sock, _, err := net.accept_tcp(s.listener)
			if err != nil {
				break
			}
			_ = net.set_option(sock, .Receive_Timeout, 150 * time.Millisecond)
			_ = net.set_option(sock, .Send_Timeout, 1 * time.Second)
			buf: [1024]u8
			n, rerr := net.recv_tcp(sock, buf[:])
			if rerr == nil && n > 0 {
				body := `<!doctype html><html><head><meta charset="utf-8"><style>
					:root { --cli-brand: #2563eb; }
					body { margin: 0; background: #fff; color: #111; font-family: sans-serif; }
					.box { display: flex; gap: 10px; color: gray; }
					#hero { color: rgb(17, 24, 39); padding: 6px 12px; }
					#muted { color: #aaaaaa; font-size: 14px; }
					#zero { width: 0; height: 0; padding: 0; border: 0; overflow: hidden; }
				</style></head><body>
					<div id="hero" class="box">CLI Hero</div>
					<p id="muted">Muted low contrast</p>
					<button id="zero" type="button"></button>
				</body></html>`
				hdr := fmt.aprintf(
					"HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: %d\r\nConnection: close\r\n\r\n",
					len(body),
					allocator = context.allocator,
				)
				_, _ = net.send_tcp(sock, transmute([]u8)hdr)
				_, _ = net.send_tcp(sock, transmute([]u8)body)
				delete(hdr, context.allocator)
			}
			net.close(sock)
		}
	})
	hth.data = &hsrv
	thread.start(hth)
	defer {
		sync.atomic_store_explicit(&hsrv.stop, true, .Release)
		_ = net.shutdown(listener, .Both)
		if ws, werr := net.dial_tcp_from_endpoint(net.Endpoint{address = net.IP4_Loopback, port = hsrv.port}); werr == nil {
			net.close(ws)
		}
		net.close(listener)
		thread.join(hth)
		thread.destroy(hth)
	}

	d, init_detail, init_err := _browser_daemon_init(
		_Browser_Daemon_Config{
			workspace_root        = tmp_dir,
			session_name          = "inspcli",
			viewport              = "1280x720",
			idle_timeout_s        = 60,
			action_timeout_ms     = 5000,
			navigation_timeout_ms = 10_000,
			expect_timeout_ms     = 3000,
			ready_pipe_fd         = -1,
			browser_opts          = bproc.Chrome_Options{
				browser_path = disc.path,
				sandbox      = .Auto,
				headed       = false,
			},
		},
		alloc,
	)
	delete(init_detail, alloc)
	testing.expect(t, init_err == .None && d != nil)
	if init_err != .None || d == nil {
		return
	}
	d_th := thread.create(_hb_daemon_thread_proc)
	d_th.data = d
	thread.start(d_th)
	defer {
		_browser_daemon_request_stop(d)
		thread.join(d_th)
		thread.destroy(d_th)
		_browser_daemon_destroy(d)
	}

	url := fmt.aprintf("http://127.0.0.1:%d/", hsrv.port, allocator = alloc)
	defer delete(url, alloc)
	{
		c := _hb_run_capture({"browser", "run", "--session", "inspcli", "goto", url}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
	}

	// 2a. `mimir browser inspect #hero --matched --vars --props display,gap,--cli-brand` (text)
	{
		c := _hb_run_capture(
			{"browser", "inspect", "#hero", "--matched", "--vars", "--props", "display,gap,--cli-brand", "--session", "inspcli"},
			tmp_dir,
			alloc,
		)
		defer _hb_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c.stdout, "target: <div#hero.box>"))
		testing.expect(t, strings.contains(c.stdout, "display: flex"))
		testing.expect(t, strings.contains(c.stdout, "--cli-brand: #2563eb"))
		testing.expect(t, strings.contains(c.stdout, "[overridden: color]"))
	}

	// 2b. `mimir browser inspect #hero --matched --vars --json` (strict RFC 8259 JSONL!)
	{
		c := _hb_run_capture(
			{"browser", "inspect", "#hero", "--matched", "--vars", "--session", "inspcli", "--json"},
			tmp_dir,
			alloc,
		)
		defer _hb_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		a: arena.Arena
		testing.expect(t, arena.init(&a, {mode = .Growing_VM, reserve_size = 512 * 1024}) == nil)
		defer arena.destroy(&a)
		trimmed := strings.trim_space(c.stdout)
		sf := source.Source_File{text = trimmed}
		pr := json.parse(&a, &sf, nil, json.JSON_OPTIONS_STRICT)
		testing.expect(t, !pr.has_errors && pr.doc != nil && pr.doc.has_root)
		testing.expect(t, strings.contains(trimmed, `"type":"browser_inspect"`))
		testing.expect(t, strings.contains(trimmed, `"--cli-brand":"#2563eb"`))
	}

	// 2c. `mimir browser audit --checks contrast,zero_size` (text & --json!)
	{
		c := _hb_run_capture(
			{"browser", "audit", "--checks", "contrast,zero_size", "--session", "inspcli"},
			tmp_dir,
			alloc,
		)
		defer _hb_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c.stdout, "[contrast] p#muted:"))
		testing.expect(t, strings.contains(c.stdout, "[zero_size] button#zero:"))
	}
	{
		c := _hb_run_capture(
			{"browser", "audit", "--checks", "contrast", "--session", "inspcli", "--json"},
			tmp_dir,
			alloc,
		)
		defer _hb_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		a: arena.Arena
		testing.expect(t, arena.init(&a, {mode = .Growing_VM, reserve_size = 512 * 1024}) == nil)
		defer arena.destroy(&a)
		trimmed := strings.trim_space(c.stdout)
		sf := source.Source_File{text = trimmed}
		pr := json.parse(&a, &sf, nil, json.JSON_OPTIONS_STRICT)
		testing.expect(t, !pr.has_errors && pr.doc != nil && pr.doc.has_root)
		testing.expect(t, strings.contains(trimmed, `"type":"browser_audit"`))
		testing.expect(t, strings.contains(trimmed, `"p#muted"`))
	}

	// 2d. `mimir browser run expect style` & `mimir browser run expect no_overflow`!
	{
		c := _hb_run_capture({"browser", "run", "--session", "inspcli", "expect", "style", "#hero", "display", "flex"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c.stdout, "PASS"))
	}
	{
		c := _hb_run_capture({"browser", "run", "--session", "inspcli", "expect", "no_overflow"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c.stdout, "PASS"))
	}
}

@(test)
test_cli_e2e_dynamic_dev_server_ports_auto_detect_and_ready_contains :: proc(t: ^testing.T) {
	alloc := context.allocator

	tmp_dir, tmp_err := os.make_directory_temp("", "mimir-cli-e2e-dynport-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	e2e_dir, _ := os.join_path({tmp_dir, "tests", "e2e"}, alloc)
	defer delete(e2e_dir, alloc)
	testing.expect_value(t, os.make_directory_all(e2e_dir), nil)

	sc_path, _ := os.join_path({e2e_dir, "dyn.e2e.toml"}, alloc)
	defer delete(sc_path, alloc)
	sc_toml := `name = "dyn-port-check"

[[steps]]
action = "goto"
url = "/"

[[steps]]
action = "expect"
assert = "style"
selector = "#app"
prop = "display"
value = "flex"

[[steps]]
action = "expect"
assert = "no_overflow"
`
	testing.expect_value(t, os.write_entire_file(sc_path, transmute([]u8)sc_toml), nil)

	cfg_path, _ := os.join_path({tmp_dir, "mimir.toml"}, alloc)
	defer delete(cfg_path, alloc)

	// 1. Fail-fast when `url = "auto"` has empty `start_command` and no `--url`!
	{
		cfg_no_cmd := `[workspace]
include = ["src/**"]
ignore = [".git/**"]
respect_gitignore = false
threads = 1

[test.e2e]
dir = "tests/e2e"
url = "auto"
start_command = []
`
		testing.expect_value(t, os.write_entire_file(cfg_path, transmute([]u8)cfg_no_cmd), nil)
		c := _hb_run_capture({"test", "e2e"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		// Could return Usage_Or_Config for missing Chrome OR missing start_command; if Chrome is present, check message!
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
	}

	disc, derr := bproc.discover_browser({}, alloc)
	defer bproc.discover_result_destroy(&disc)
	if derr != .None {
		return
	}
	py, has_py := bproc.find_in_path("python3", alloc)
	if !has_py {
		return
	}
	defer delete(py, alloc)

	// Write a tiny loopback Python server supporting `--port <N>` (incl. `0` with ANSI Vite-like stdout banner!).
	srv_script_path, _ := os.join_path({tmp_dir, "devsrv.py"}, alloc)
	defer delete(srv_script_path, alloc)
	srv_script := `import sys, os, http.server, socketserver
port = int(sys.argv[1]) if len(sys.argv) > 1 else 0
body = b'<!doctype html><html><head><title>MIMIR_DYN_APP</title><style>body{margin:0}#app{display:flex;gap:8px}</style></head><body><main id="app">OK</main></body></html>'
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(body)
    def log_message(self, *a): pass
socketserver.ThreadingTCPServer.allow_reuse_address = True
srv = socketserver.ThreadingTCPServer(("127.0.0.1", port), H)
actual = srv.server_address[1]
print(f"\x1b[32m➜\x1b[0m  \x1b[1mLocal:\x1b[0m   \x1b[36mhttp://127.0.0.1:\x1b[1m{actual}\x1b[0m\x1b[36m/\x1b[0m", flush=True)
srv.serve_forever()
`
	testing.expect_value(t, os.write_entire_file(srv_script_path, transmute([]u8)srv_script), nil)

	// 2. Ephemeral `{port}` mode (even with default `url = "http://127.0.0.1:5173"` untouched!) + `ready_contains`!
	{
		cfg_port := fmt.aprintf(`[workspace]
include = ["src/**"]
ignore = [".git/**"]
respect_gitignore = false
threads = 1

[test.e2e]
dir = "tests/e2e"
url = "http://127.0.0.1:5173"
start_command = ["python3", "-u", "%s", "{{port}}"]
ready_contains = "MIMIR_DYN_APP"
ignore_network_urls = ["/favicon.ico"]
`, srv_script_path, allocator = alloc)
		defer delete(cfg_port, alloc)
		testing.expect_value(t, os.write_entire_file(cfg_path, transmute([]u8)cfg_port), nil)

		c := _hb_run_capture({"test", "e2e", "--json"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "ephemeral port E2E failed: stdout=%s stderr=%s", c.stdout, c.stderr)
		testing.expect(t, strings.contains(c.stdout, `"passed":true`))
	}

	// 3. `url = "auto"` mode with `--port 0` stdout ANSI URL auto-detection!
	{
		cfg_auto := fmt.aprintf(`[workspace]
include = ["src/**"]
ignore = [".git/**"]
respect_gitignore = false
threads = 1

[test.e2e]
dir = "tests/e2e"
url = "auto"
start_command = ["python3", "-u", "%s", "0"]
ready_contains = "MIMIR_DYN_APP"
ignore_network_urls = ["/favicon.ico"]
`, srv_script_path, allocator = alloc)
		defer delete(cfg_auto, alloc)
		testing.expect_value(t, os.write_entire_file(cfg_path, transmute([]u8)cfg_auto), nil)

		c := _hb_run_capture({"test", "e2e", "--json"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "url='auto' E2E failed: stdout=%s stderr=%s", c.stdout, c.stderr)
		testing.expect(t, strings.contains(c.stdout, `"passed":true`))
	}

	// 4. `reuse_existing_server = true` with non-matching `ready_contains` MUST fail closed!
	{
		l_for, lerr := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
		testing.expect(t, lerr == nil)
		ep_for, _ := net.bound_endpoint(l_for)
		foreign_srv := _CLI_Telemetry_Srv{listener = l_for, port = ep_for.port}
		fth := thread.create(_cli_telemetry_http_proc)
		fth.data = &foreign_srv
		thread.start(fth)
		defer {
			sync.atomic_store_explicit(&foreign_srv.stop, true, .Release)
			_ = net.shutdown(l_for, .Both)
			if ws, werr := net.dial_tcp_from_endpoint(net.Endpoint{address = net.IP4_Loopback, port = foreign_srv.port}); werr == nil {
				net.close(ws)
			}
			net.close(l_for)
			thread.join(fth)
			thread.destroy(fth)
		}

		cfg_reuse := fmt.aprintf(`[workspace]
include = ["src/**"]
ignore = [".git/**"]
respect_gitignore = false
threads = 1

[test.e2e]
dir = "tests/e2e"
url = "http://127.0.0.1:%d"
start_command = ["python3", "-u", "%s", "0"]
reuse_existing_server = true
ready_contains = "WRONG_APP_SHOULD_NOT_MATCH"
`, foreign_srv.port, srv_script_path, allocator = alloc)
		defer delete(cfg_reuse, alloc)
		testing.expect_value(t, os.write_entire_file(cfg_path, transmute([]u8)cfg_reuse), nil)

		c := _hb_run_capture({"test", "e2e"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, strings.contains(c.stderr, "ready_contains"))
	}
}

@(test)
test_cli_browser_inspect_audit_custom_cache_dir_and_max_issues :: proc(t: ^testing.T) {
	alloc := context.allocator

	tmp_dir, tmp_err := os.make_directory_temp("", "mimir-cli-custom-cache-insp-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	// 1. CLI help & validation checks (work even without Chrome!).
	{
		c_run_h := _hb_run_capture({"browser", "run", "--help"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c_run_h)
		testing.expect_value(t, c_run_h.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c_run_h.stdout, "|style|no_overflow"))

		c_aud_h := _hb_run_capture({"browser", "audit", "--help"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c_aud_h)
		testing.expect_value(t, c_aud_h.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c_aud_h.stdout, "--max-issues"))

		c_bad0 := _hb_run_capture({"browser", "audit", "--max-issues", "0", "--json"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c_bad0)
		testing.expect_value(t, c_bad0.code, Exit_Code.Usage_Or_Config)
		_hb_expect_browser_error_jsonl(t, c_bad0.stdout, "USAGE_ERROR", "1..500", alloc)

		c_bad501 := _hb_run_capture({"browser", "audit", "--max-issues", "501", "--json"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c_bad501)
		testing.expect_value(t, c_bad501.code, Exit_Code.Usage_Or_Config)
		_hb_expect_browser_error_jsonl(t, c_bad501.stdout, "USAGE_ERROR", "1..500", alloc)
	}

	disc, derr := bproc.discover_browser({}, alloc)
	defer bproc.discover_result_destroy(&disc)
	if derr != .None {
		return
	}

	// Write mimir.toml with custom `[workspace].cache_dir = ".custom-cache"`!
	cfg_path, _ := os.join_path({tmp_dir, "mimir.toml"}, alloc)
	defer delete(cfg_path, alloc)
	cfg_toml := `[workspace]
include = ["src/**"]
ignore = [".git/**"]
respect_gitignore = false
threads = 1
cache_dir = ".custom-cache"
`
	testing.expect_value(t, os.write_entire_file(cfg_path, transmute([]u8)cfg_toml), nil)

	Custom_Cache_HTTP :: struct {
		listener: net.TCP_Socket,
		port:     int,
		stop:     bool,
	}
	listener, lerr := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	testing.expect(t, lerr == nil)
	ep, _ := net.bound_endpoint(listener)
	hsrv := Custom_Cache_HTTP{listener = listener, port = ep.port}
	hth := thread.create(proc(th: ^thread.Thread) {
		s := (^Custom_Cache_HTTP)(th.data)
		for !sync.atomic_load_explicit(&s.stop, .Acquire) {
			sock, _, err := net.accept_tcp(s.listener)
			if err != nil {
				break
			}
			_ = net.set_option(sock, .Receive_Timeout, 150 * time.Millisecond)
			_ = net.set_option(sock, .Send_Timeout, 1 * time.Second)
			buf: [1024]u8
			n, rerr := net.recv_tcp(sock, buf[:])
			if rerr == nil && n > 0 {
				body := `<!doctype html><html><head><meta charset="utf-8"><style>
					body { margin: 0; background: #fff; color: #111; font-family: sans-serif; }
					#hero { display: flex; gap: 8px; }
					#m1 { color: #bbbbbb; font-size: 14px; }
					#m2 { color: #cccccc; font-size: 14px; }
					#z1 { width: 0; height: 0; padding: 0; border: 0; overflow: hidden; }
				</style></head><body>
					<div id="hero">Custom Cache Hero</div>
					<p id="m1">Low contrast one</p>
					<p id="m2">Low contrast two</p>
					<button id="z1" type="button"></button>
				</body></html>`
				hdr := fmt.aprintf(
					"HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: %d\r\nConnection: close\r\n\r\n",
					len(body),
					allocator = context.allocator,
				)
				_, _ = net.send_tcp(sock, transmute([]u8)hdr)
				_, _ = net.send_tcp(sock, transmute([]u8)body)
				delete(hdr, context.allocator)
			}
			net.close(sock)
		}
	})
	hth.data = &hsrv
	thread.start(hth)
	defer {
		sync.atomic_store_explicit(&hsrv.stop, true, .Release)
		_ = net.shutdown(listener, .Both)
		if ws, werr := net.dial_tcp_from_endpoint(net.Endpoint{address = net.IP4_Loopback, port = hsrv.port}); werr == nil {
			net.close(ws)
		}
		net.close(listener)
		thread.join(hth)
		thread.destroy(hth)
	}

	d, init_detail, init_err := _browser_daemon_init(
		_Browser_Daemon_Config{
			workspace_root        = tmp_dir,
			cache_dir             = ".custom-cache",
			session_name          = "ccache",
			viewport              = "1280x720",
			idle_timeout_s        = 60,
			action_timeout_ms     = 5000,
			navigation_timeout_ms = 10_000,
			expect_timeout_ms     = 3000,
			ready_pipe_fd         = -1,
			browser_opts          = bproc.Chrome_Options{
				browser_path = disc.path,
				sandbox      = .Auto,
				headed       = false,
			},
		},
		alloc,
	)
	delete(init_detail, alloc)
	testing.expect(t, init_err == .None && d != nil)
	if init_err != .None || d == nil {
		return
	}
	d_th := thread.create(_hb_daemon_thread_proc)
	d_th.data = d
	thread.start(d_th)
	defer {
		_browser_daemon_request_stop(d)
		thread.join(d_th)
		thread.destroy(d_th)
		_browser_daemon_destroy(d)
	}

	url := fmt.aprintf("http://127.0.0.1:%d/", hsrv.port, allocator = alloc)
	defer delete(url, alloc)
	{
		c := _hb_run_capture({"browser", "run", "--session", "ccache", "goto", url}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
	}

	// 2. `mimir browser inspect` resolves daemon under `.custom-cache` seamlessly!
	{
		c := _hb_run_capture({"browser", "inspect", "#hero", "--session", "ccache"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "browser inspect with custom cache_dir failed: stdout=%s stderr=%s", c.stdout, c.stderr)
		testing.expect(t, strings.contains(c.stdout, "target: <div#hero>"))
		testing.expect(t, strings.contains(c.stdout, "display: flex"))
	}

	// 3. `mimir browser audit --max-issues 1` resolves daemon under `.custom-cache` AND honors `--max-issues 1`!
	{
		c := _hb_run_capture({"browser", "audit", "--max-issues", "1", "--session", "ccache", "--json"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "browser audit with custom cache_dir failed: stdout=%s stderr=%s", c.stdout, c.stderr)

		a: arena.Arena
		testing.expect(t, arena.init(&a, {mode = .Growing_VM, reserve_size = 512 * 1024}) == nil)
		defer arena.destroy(&a)
		trimmed := strings.trim_space(c.stdout)
		sf := source.Source_File{text = trimmed}
		pr := json.parse(&a, &sf, nil, json.JSON_OPTIONS_STRICT)
		testing.expect(t, !pr.has_errors && pr.doc != nil && pr.doc.has_root)
		root_obj, rok := json.value_object(&pr.doc.root)
		testing.expect(t, rok)
		res_obj, res_ok := json.object_get_object(root_obj, "result")
		testing.expect(t, res_ok)
		tot, _ := json.object_get_int(res_obj, "total_issues")
		trunc, _ := json.object_get_bool(res_obj, "truncated")
		iss_arr, iok := json.object_get_array(res_obj, "issues")
		testing.expect(t, iok)
		testing.expect(t, tot >= 3)
		testing.expect(t, trunc)
		testing.expect_value(t, len(iss_arr), 1)
	}

	// 4. `.mimir` directory MUST NOT be created when `cache_dir = ".custom-cache"`!
	mimir_dir, _ := os.join_path({tmp_dir, ".mimir"}, alloc)
	defer delete(mimir_dir, alloc)
	testing.expect(t, !os.exists(mimir_dir))
}

@(test)
test_chrome_args_cli_validation_and_webgl2_smoke :: proc(t: ^testing.T) {
	alloc := context.allocator

	tmp_dir, derr := os.make_directory_temp("", "mimir-cli-chrome-args-*", alloc)
	testing.expect_value(t, derr, nil)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	// 1. `_merge_chrome_args` preserves config-first, CLI-appended order.
	{
		cfg_a := [?]string{"--use-gl=angle", "--use-angle=swiftshader"}
		cli_a := [?]string{"--enable-unsafe-swiftshader"}
		merged, ok := _merge_chrome_args(cfg_a[:], cli_a[:], alloc)
		defer delete(merged, alloc)
		testing.expect(t, ok)
		testing.expect_value(t, len(merged), 3)
		testing.expect_value(t, merged[0], "--use-gl=angle")
		testing.expect_value(t, merged[1], "--use-angle=swiftshader")
		testing.expect_value(t, merged[2], "--enable-unsafe-swiftshader")
	}

	// 2. CLI `--chrome-arg` rejects invalid & reserved flags across test e2e, test chaos, browser start, and perf e2e.
	bad_invocations := [?][]string{
		{"test", "e2e", "--chrome-arg", "--remote-debugging-port=9222", "--json"},
		{"test", "e2e", "--chrome-arg", "https://evil.test", "--json"},
		{"test", "chaos", "--chrome-arg", "--user-data-dir=/tmp/x", "--json"},
		{"browser", "start", "--chrome-arg", "--headless=new", "--json"},
		{"browser", "start", "--chrome-arg=--remote-debugging-address=0.0.0.0", "--json"},
		{"perf", "e2e", "--chrome-arg", "--remote-debugging-pipe", "--json"},
	}
	for inv in bad_invocations {
		c := _hb_run_capture(inv, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expectf(t, c.code == .Usage_Or_Config, "expected Usage_Or_Config for %v, got %v (stdout=%s stderr=%s)", inv, c.code, c.stdout, c.stderr)
		testing.expectf(t, strings.contains(c.stdout, "--chrome-arg"), "expected --chrome-arg error in JSON stdout for %v, got %s", inv, c.stdout)
	}

	// 3. Real-Chrome WebGL2 smoke check: `[test.e2e].chrome_args` with SwiftShader enables WebGL2 in headless Chrome!
	disc, disc_err := bproc.discover_browser({}, alloc)
	defer bproc.discover_result_destroy(&disc)
	if disc_err != .None {
		return
	}

	cfg_path, _ := os.join_path({tmp_dir, "mimir.toml"}, alloc)
	defer delete(cfg_path, alloc)
	cfg_toml := `[workspace]
include = ["src/**"]
ignore = [".git/**"]
respect_gitignore = true
threads = 0

[test.e2e]
chrome_args = ["--use-gl=angle", "--use-angle=swiftshader", "--enable-unsafe-swiftshader"]
`
	testing.expect_value(t, os.write_entire_file(cfg_path, cfg_toml), nil)

	steps_json := `{"name":"webgl2_smoke","steps":[{"action":"goto","url":"about:blank"},{"action":"eval","expr":"if (!document.createElement('canvas').getContext('webgl2')) { throw new Error('NO_WEBGL2'); }"}]}`
	c := _hb_run_capture({"test", "e2e", "--steps", steps_json, "--json"}, tmp_dir, alloc)
	defer _hb_capture_destroy(&c)
	testing.expectf(
		t,
		c.code == .Ok,
		"expected WebGL2 smoke test with [test.e2e].chrome_args to pass, got code=%v stdout=%s stderr=%s",
		c.code,
		c.stdout,
		c.stderr,
	)

	// 4. Real-Chrome WebGL2 smoke check via repeatable CLI `--chrome-arg` (with empty config chrome_args).
	cfg_empty_args := `[workspace]
include = ["src/**"]
ignore = [".git/**"]
respect_gitignore = true
threads = 0

[test.e2e]
chrome_args = []
`
	testing.expect_value(t, os.write_entire_file(cfg_path, cfg_empty_args), nil)
	c2 := _hb_run_capture(
		{
			"test", "e2e",
			"--chrome-arg", "--use-gl=angle",
			"--chrome-arg", "--use-angle=swiftshader",
			"--chrome-arg", "--enable-unsafe-swiftshader",
			"--steps", steps_json,
			"--json",
		},
		tmp_dir,
		alloc,
	)
	defer _hb_capture_destroy(&c2)
	testing.expectf(
		t,
		c2.code == .Ok,
		"expected WebGL2 smoke test with CLI --chrome-arg to pass, got code=%v stdout=%s stderr=%s",
		c2.code,
		c2.stdout,
		c2.stderr,
	)
}

@(test)
test_cli_browser_drag_shorthand_and_port_conflict_hint :: proc(t: ^testing.T) {
	alloc := context.allocator

	// 1. Relative drag shorthand forms & full JSON roundtrip (`_build_shorthand_step_json` -> parse -> `_serialize_scenario_to_json` -> parse).
	good_cases := [?][]string{
		{"drag", "#src", "#dst"},
		{"drag", "#src", "#dst", "button=right", "steps=12"},
		{"drag", "#src", "#dst", "--steps", "12"},
		{"drag", "canvas", "120", "-40"},
		{"drag", "canvas", "120", "-40", "button=right", "steps=15"},
		{"drag", "canvas", "120", "-40", "--steps", "12"},
		{"drag", "canvas", "120", "-40", "--steps=14", "--button=middle"},
		{"drag", "canvas", "dx=120"},
		{"drag", "canvas", "dy=-80", "button=middle", "steps=8"},
		{"drag", "canvas", "--dx", "120", "--dy", "-40", "--button", "right", "--steps", "10"},
	}
	for pos in good_cases {
		built, emsg, ok := _build_shorthand_step_json(pos, alloc)
		testing.expectf(t, ok, "drag shorthand %v failed: %s", pos, emsg)
		delete(emsg, alloc)
		if ok {
			sc, pmsg, perr := runner.parse_scenario_json(built, alloc)
			testing.expectf(t, perr == .None, "parse failed for %v (%s): %s", pos, built, pmsg)
			delete(pmsg, alloc)
			if perr == .None {
				reserialized, sok := _serialize_scenario_to_json(&sc, alloc)
				testing.expect(t, sok)
				sc2, pmsg2, perr2 := runner.parse_scenario_json(reserialized, alloc)
				testing.expectf(t, perr2 == .None, "roundtrip parse failed for %v (%s): %s", pos, reserialized, pmsg2)
				delete(pmsg2, alloc)
				if perr2 == .None && len(sc2.steps) == 1 && len(sc.steps) == 1 {
					testing.expect_value(t, sc2.steps[0].target, sc.steps[0].target)
					testing.expect_value(t, sc2.steps[0].dx, sc.steps[0].dx)
					testing.expect_value(t, sc2.steps[0].dy, sc.steps[0].dy)
					testing.expect_value(t, sc2.steps[0].button, sc.steps[0].button)
					testing.expect_value(t, sc2.steps[0].drag_steps, sc.steps[0].drag_steps)
				}
				runner.scenario_destroy(&sc2)
				delete(reserialized, alloc)
				runner.scenario_destroy(&sc)
			}
			delete(built, alloc)
		}
	}

	bad_cases := [?][]string{
		{"drag", "#only-one"},
		{"drag", "canvas", "150"},
		{"drag", "canvas", "-50"},
		{"drag", "canvas", "-50", "button=right"},
		{"drag", "canvas", "0", "0"},
		{"drag", "#src", "#dst", "dx=50"},
		{"drag", "canvas", "150", "-30", "dx=10"},
		{"drag", "canvas", "150", "-30", "--dy", "10"},
		{"drag", "canvas", "dx=10", "--dx", "20"},
		{"drag", "canvas", "150", "-30", "button=left", "--button=right"},
		{"drag", "canvas", "150", "-30", "steps=5", "--steps", "10"},
		{"drag", "canvas", "120", "-40", "button=bogus"},
		{"drag", "canvas", "120", "-40", "steps=0"},
		{"drag", "canvas", "120", "-40", "steps=-5"},
		{"drag", "canvas", "120", "-40", "--steps", "0"},
		{"drag", "canvas", "120", "-40", "--steps"},
		{"drag", "canvas", "steps=10"},
		{"drag", "canvas", "--steps", "10"},
		{"drag", "canvas", "button=right"},
		{"drag", "canvas", "120", "notanumber"},
	}
	for bad in bad_cases {
		built, emsg, ok := _build_shorthand_step_json(bad, alloc)
		testing.expectf(t, !ok, "expected failure for bad drag shorthand %v, got %q", bad, built)
		delete(built, alloc)
		delete(emsg, alloc)
	}

	// 2. CLI `mimir test e2e` against an already-occupied port emits X9477 + `--url <url>` hint in BOTH text and JSON modes.
	disc, derr := bproc.discover_browser(bproc.Discover_Options{}, alloc)
	bproc.discover_result_destroy(&disc)
	if derr != .None {
		return
	}

	sock, lerr := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	testing.expect(t, lerr == nil)
	if lerr != nil {
		return
	}
	ep, _ := net.bound_endpoint(sock)
	srv := new(_CLI_SOTA_Srv, alloc)
	srv^ = _CLI_SOTA_Srv{
		listener = sock,
		port     = ep.port,
	}
	th := thread.create(_cli_sota_http_proc)
	th.data = srv
	thread.start(th)
	defer {
		sync.atomic_store_explicit(&srv.stop, true, .Release)
		_ = net.shutdown(sock, .Both)
		if ws, werr := net.dial_tcp_from_endpoint(net.Endpoint{address = net.IP4_Loopback, port = ep.port}); werr == nil {
			net.close(ws)
		}
		net.close(sock)
		thread.join(th)
		thread.destroy(th)
		free(srv, alloc)
	}

	tmp_dir, terr := os.make_directory_temp("", "mimir-cli-port-hint-*", alloc)
	testing.expect_value(t, terr, nil)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	busy_url := fmt.aprintf("http://127.0.0.1:%d", ep.port, allocator = alloc)
	defer delete(busy_url, alloc)
	want_hint := fmt.aprintf("--url %s", busy_url, allocator = alloc)
	defer delete(want_hint, alloc)

	cfg_path, _ := os.join_path({tmp_dir, "mimir.toml"}, alloc)
	defer delete(cfg_path, alloc)
	cfg_toml := fmt.aprintf(
		"[workspace]\ninclude = [\"src/**\"]\nignore = [\".git/**\"]\nrespect_gitignore = true\nthreads = 0\n\n" +
		"[test.e2e]\nurl = \"%s\"\nstart_command = [\"python3\", \"-u\", \"-c\", \"import sys; sys.stderr.write('Error: Port %d is already in use\\\\n'); sys.exit(1)\"]\nready_timeout_ms = 3000\n",
		busy_url,
		ep.port,
		allocator = alloc,
	)
	defer delete(cfg_toml, alloc)
	testing.expect_value(t, os.write_entire_file(cfg_path, cfg_toml), nil)

	// Text mode: stderr contains `--url http://127.0.0.1:<port>`.
	c_txt := _hb_run_capture({"test", "e2e", "--steps", `[{"action":"goto","url":"/"}]`}, tmp_dir, alloc)
	defer _hb_capture_destroy(&c_txt)
	testing.expect_value(t, c_txt.code, Exit_Code.Usage_Or_Config)
	testing.expectf(t, strings.contains(c_txt.stderr, want_hint), "expected %q in text stderr %q", want_hint, c_txt.stderr)

	// JSON mode: valid e2e_error JSONL with code X9477 and `--url http://127.0.0.1:<port>`.
	c_json := _hb_run_capture({"test", "e2e", "--steps", `[{"action":"goto","url":"/"}]`, "--json"}, tmp_dir, alloc)
	defer _hb_capture_destroy(&c_json)
	testing.expect_value(t, c_json.code, Exit_Code.Usage_Or_Config)
	testing.expect(t, strings.contains(c_json.stdout, `"type":"e2e_error"`))
	testing.expect(t, strings.contains(c_json.stdout, `"code":"X9477"`))
	testing.expectf(t, strings.contains(c_json.stdout, want_hint), "expected %q in JSON stdout %q", want_hint, c_json.stdout)

	// 3. `mimir test chaos --url` alias validation (rejects empty --url and rejects combining --url with positional URL).
	c_ch_empty := _hb_run_capture({"test", "chaos", "--url", "", "--json"}, tmp_dir, alloc)
	defer _hb_capture_destroy(&c_ch_empty)
	testing.expect_value(t, c_ch_empty.code, Exit_Code.Usage_Or_Config)
	testing.expect(t, strings.contains(c_ch_empty.stdout, `"type":"chaos_error"`))

	c_ch_dup := _hb_run_capture({"test", "chaos", "--url", busy_url, busy_url, "--json"}, tmp_dir, alloc)
	defer _hb_capture_destroy(&c_ch_dup)
	testing.expect_value(t, c_ch_dup.code, Exit_Code.Usage_Or_Config)
	testing.expect(t, strings.contains(c_ch_dup.stdout, `"type":"chaos_error"`))
}

// Regression tests for BUG-2A-2 (origin derivation for relative daemon `goto` & `--file`),
// BUG-2B-3 (`mock` `passthrough = true` serialization), and BUG-2A-4 (`scroll` shorthand).
@(test)
test_cli_browser_w2_regressions :: proc(t: ^testing.T) {
	alloc := context.allocator

	// 1. BUG-2A-2: `_derive_origin_from_url` extracts `scheme://host[:port]` and rejects non-HTTP(S).
	testing.expect_value(t, _derive_origin_from_url("http://127.0.0.1:4173/dashboard?tab=1#top"), "http://127.0.0.1:4173")
	testing.expect_value(t, _derive_origin_from_url("https://app.example.com/a/b"), "https://app.example.com")
	testing.expect_value(t, _derive_origin_from_url("http://localhost:3000"), "http://localhost:3000")
	testing.expect_value(t, _derive_origin_from_url("about:blank"), "")
	testing.expect_value(t, _derive_origin_from_url("data:text/html,<h1>Hi</h1>"), "")
	testing.expect_value(t, _derive_origin_from_url("http:///no-host"), "")
	testing.expect_value(t, _derive_origin_from_url(""), "")

	// 2. BUG-2B-3: `_serialize_scenario_to_json` preserves `passthrough = true` on `mock` steps!
	mock_toml := `
name = "passthrough-mock-roundtrip"
[[steps]]
action = "mock"
url = "*/api/search*"
method = "GET"
delay_ms = 180
times = 1
passthrough = true
`
	sc_m, mmsg, merr := runner.parse_scenario_toml(mock_toml, alloc)
	testing.expect_value(t, merr, runner.Runner_Error.None)
	delete(mmsg, alloc)
	if merr == .None {
		defer runner.scenario_destroy(&sc_m)
		testing.expect_value(t, len(sc_m.steps), 1)
		testing.expect(t, sc_m.steps[0].passthrough)

		js, jok := _serialize_scenario_to_json(&sc_m, alloc)
		testing.expect(t, jok)
		defer delete(js, alloc)
		testing.expectf(t, strings.contains(js, `"passthrough":true`), "serialized JSON dropped passthrough: %s", js)

		sc_m2, mmsg2, merr2 := runner.parse_scenario_json(js, alloc)
		delete(mmsg2, alloc)
		testing.expect_value(t, merr2, runner.Runner_Error.None)
		if merr2 == .None {
			defer runner.scenario_destroy(&sc_m2)
			testing.expect_value(t, len(sc_m2.steps), 1)
			testing.expect(t, sc_m2.steps[0].passthrough)
			testing.expect_value(t, sc_m2.steps[0].delay_ms, 180)
		}
	}

	// 3. BUG-2A-4: `mimir browser run scroll` shorthand (viewport 2-arg + selector 3-arg + negative offsets).
	good_scroll := [?][]string{
		{"scroll", "0", "400"},
		{"scroll", "0", "-200"},
		{"scroll", "#list", "10", "250"},
		{"scroll", "role=region", "-20", "-150"},
	}
	for pos in good_scroll {
		built, emsg, ok := _build_shorthand_step_json(pos, alloc)
		testing.expectf(t, ok, "scroll shorthand %v failed: %s", pos, emsg)
		delete(emsg, alloc)
		if ok {
			sc, pmsg, perr := runner.parse_scenario_json(built, alloc)
			testing.expectf(t, perr == .None, "parse failed for scroll %v (%s): %s", pos, built, pmsg)
			delete(pmsg, alloc)
			if perr == .None {
				testing.expect_value(t, len(sc.steps), 1)
				testing.expect_value(t, sc.steps[0].kind, runner.Step_Kind.Scroll)
				if len(pos) == 3 {
					testing.expect_value(t, sc.steps[0].selector, "")
				} else {
					testing.expect_value(t, sc.steps[0].selector, pos[1])
				}
				runner.scenario_destroy(&sc)
			}
			delete(built, alloc)
		}
	}

	bad_scroll := [?][]string{
		{"scroll"},
		{"scroll", "100"},
		{"scroll", "#list", "100"},
		{"scroll", "notnum", "200"},
		{"scroll", "#list", "10", "bad"},
		{"scroll", "#list", "10", "20", "30"},
	}
	for bad in bad_scroll {
		built, emsg, ok := _build_shorthand_step_json(bad, alloc)
		testing.expectf(t, !ok, "expected failure for bad scroll %v, got %q", bad, built)
		delete(built, alloc)
		delete(emsg, alloc)
	}
}

@(test)
test_cli_e2e_and_chaos_polyglot_cwd_and_default_dir_fallback :: proc(t: ^testing.T) {
	alloc := context.allocator

	tmp_dir, terr := os.make_directory_temp("", "mimir-cli-e2e-polyglot-*", alloc)
	testing.expect_value(t, terr, nil)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	outside_dir, oerr := os.make_directory_temp("", "mimir-cli-e2e-outside-*", alloc)
	testing.expect_value(t, oerr, nil)
	defer {
		_ = os.remove_all(outside_dir)
		delete(outside_dir, alloc)
	}

	fe_dir, _ := os.join_path({tmp_dir, "apps", "desktop", "frontend"}, alloc)
	defer delete(fe_dir, alloc)
	fe_e2e_dir, _ := os.join_path({fe_dir, "tests", "e2e"}, alloc)
	defer delete(fe_e2e_dir, alloc)
	testing.expect_value(t, os.make_directory_all(fe_e2e_dir), nil)

	fe_pkg, _ := os.join_path({fe_dir, "package.json"}, alloc)
	defer delete(fe_pkg, alloc)
	testing.expect_value(t, os.write_entire_file(fe_pkg, transmute([]u8)string(`{"name":"fe","type":"module"}`)), nil)

	marker_path, _ := os.join_path({fe_dir, "frontend.marker"}, alloc)
	defer delete(marker_path, alloc)
	testing.expect_value(t, os.write_entire_file(marker_path, transmute([]u8)string("ok\n")), nil)

	regular_file, _ := os.join_path({tmp_dir, "not-a-dir.txt"}, alloc)
	defer delete(regular_file, alloc)
	testing.expect_value(t, os.write_entire_file(regular_file, transmute([]u8)string("hi\n")), nil)

	escape_link, _ := os.join_path({tmp_dir, "escape-link"}, alloc)
	defer delete(escape_link, alloc)
	c_out, _ := strings.clone_to_cstring(outside_dir, alloc)
	defer delete(c_out, alloc)
	c_lnk, _ := strings.clone_to_cstring(escape_link, alloc)
	defer delete(c_lnk, alloc)
	testing.expect_value(t, posix.symlink(c_out, c_lnk), posix.result.OK)

	// 1. Unit checks on `_resolve_e2e_dev_server_cwd` and `_resolve_e2e_scenario_dir`.
	inc_fe := [1]string{"apps/desktop/frontend/**"}
	{
		cfg := config.Config{
			project_root = tmp_dir,
			workspace    = config.Workspace_Config{include = inc_fe[:]},
			test         = config.default_test_config(),
		}

		// Empty `cwd` preserves `project_root` verbatim.
		cwd0, own0, err0, ok0 := _resolve_e2e_dev_server_cwd(&cfg, alloc)
		testing.expect(t, ok0)
		testing.expect(t, !own0)
		testing.expect_value(t, cwd0, tmp_dir)
		delete(err0, alloc)

		// Default `dir = "tests/e2e"` with empty `cwd` and no root `package.json`:
		// single discovered JS package root -> falls back to `apps/desktop/frontend/tests/e2e`.
		dir0, down0, dok0 := _resolve_e2e_scenario_dir(&cfg, cwd0, alloc)
		testing.expect(t, dok0)
		testing.expect(t, strings.has_suffix(dir0, "/apps/desktop/frontend/tests/e2e"))
		if down0 { delete(dir0, alloc) }

		// Valid `[test.e2e].cwd = "apps/desktop/frontend"` resolves canonically and drives default `dir` fallback.
		cfg.test.e2e.cwd = "apps/desktop/frontend"
		cwd1, own1, err1, ok1 := _resolve_e2e_dev_server_cwd(&cfg, alloc)
		testing.expect(t, ok1)
		testing.expect(t, own1)
		testing.expect(t, strings.has_suffix(cwd1, "/apps/desktop/frontend"))
		delete(err1, alloc)
		defer if own1 { delete(cwd1, alloc) }

		dir1, down1, dok1 := _resolve_e2e_scenario_dir(&cfg, cwd1, alloc)
		testing.expect(t, dok1)
		testing.expect(t, strings.has_suffix(dir1, "/apps/desktop/frontend/tests/e2e"))
		if down1 { delete(dir1, alloc) }

		// Explicit non-default `dir` stays 100% literal (never falls back to frontend).
		cfg.test.e2e.dir = "custom/e2e"
		dir2, down2, dok2 := _resolve_e2e_scenario_dir(&cfg, cwd1, alloc)
		testing.expect(t, dok2)
		testing.expect(t, strings.has_suffix(dir2, "/custom/e2e"))
		testing.expect(t, !strings.contains(dir2, "apps/desktop/frontend"))
		if down2 { delete(dir2, alloc) }
		cfg.test.e2e.dir = config.DEFAULT_TEST_E2E_DIR

		// Escaping symlink, missing subdir, and regular file are all rejected fail-closed.
		for bad_cwd in ([3]string{"escape-link", "apps/missing", "not-a-dir.txt"}) {
			cfg.test.e2e.cwd = bad_cwd
			bc, bown, berr, bok := _resolve_e2e_dev_server_cwd(&cfg, alloc)
			testing.expectf(t, !bok, "expected rejection for bad [test.e2e].cwd=%q, got %q", bad_cwd, bc)
			testing.expect(t, strings.contains(berr, "X9114"))
			if bown { delete(bc, alloc) }
			delete(berr, alloc)
		}
	}

	// 2. CLI fail-closed exit 2 (`Usage_Or_Config`) on escaping symlink `cwd` for BOTH `test e2e` and `test chaos`.
	cfg_path, _ := os.join_path({tmp_dir, "mimir.toml"}, alloc)
	defer delete(cfg_path, alloc)
	esc_toml := `[workspace]
include = ["apps/desktop/frontend/**"]
ignore = []
respect_gitignore = false
threads = 1

[test.e2e]
cwd = "escape-link"
url = "http://127.0.0.1:5173"
`
	testing.expect_value(t, os.write_entire_file(cfg_path, transmute([]u8)esc_toml), nil)

	{
		c := _hb_run_capture({"test", "e2e", "--json"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, strings.contains(c.stdout, `"code":"X9114"`))
	}
	{
		c := _hb_run_capture({"test", "chaos", "--json"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, strings.contains(c.stdout, `"code":"X9114"`))
	}

	// 3. Full live `mimir test e2e` + `mimir test chaos` with `[test.e2e].cwd = "apps/desktop/frontend"`:
	//    spawns `start_command` in `apps/desktop/frontend` AND auto-discovers `apps/desktop/frontend/tests/e2e/smoke.e2e.toml`!
	disc, derr := bproc.discover_browser(bproc.Discover_Options{}, alloc)
	bproc.discover_result_destroy(&disc)
	if derr != .None {
		return
	}

	sc_path, _ := os.join_path({fe_e2e_dir, "smoke.e2e.toml"}, alloc)
	defer delete(sc_path, alloc)
	smoke_toml := `name = "polyglot-cwd-smoke"

[[steps]]
action = "goto"
url = "/"

[[steps]]
action = "expect"
assert = "text_contains"
selector = "h1"
text = "Polyglot CWD OK: frontend"
`
	testing.expect_value(t, os.write_entire_file(sc_path, transmute([]u8)smoke_toml), nil)

	live_toml := `[workspace]
include = ["apps/desktop/frontend/**"]
ignore = []
respect_gitignore = false
threads = 1

[test.e2e]
cwd = "apps/desktop/frontend"
url = "http://127.0.0.1:{port}"
start_command = ["node", "-e", "const fs=require('node:fs'),http=require('node:http'),path=require('node:path'); if(!fs.existsSync('frontend.marker')) process.exit(42); const s=http.createServer((_,r)=>{r.writeHead(200,{'content-type':'text/html'});r.end('<!doctype html><html><body><h1>Polyglot CWD OK: '+path.basename(process.cwd())+'</h1></body></html>');}); s.listen(Number(process.env.MIMIR_E2E_PORT),'127.0.0.1');"]
ready_timeout_ms = 8000
`
	testing.expect_value(t, os.write_entire_file(cfg_path, transmute([]u8)live_toml), nil)

	// 3a. `mimir test e2e` with NO positional paths auto-discovers `apps/desktop/frontend/tests/e2e/smoke.e2e.toml`
	//     and launches `start_command` inside `apps/desktop/frontend`.
	{
		c := _hb_run_capture({"test", "e2e", "--json"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "expected Ok for polyglot e2e, got %v (stdout=%q stderr=%q)", c.code, c.stdout, c.stderr)
		testing.expect(t, strings.contains(c.stdout, `"polyglot-cwd-smoke"`))
		testing.expect(t, strings.contains(c.stdout, `"passed":true`))
	}

	// 3b. `mimir test chaos` launches `start_command` inside `apps/desktop/frontend`.
	{
		c := _hb_run_capture({"test", "chaos", "--steps", "1", "--time", "5s", "--json"}, tmp_dir, alloc)
		defer _hb_capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "expected Ok for polyglot chaos, got %v (stdout=%q stderr=%q)", c.code, c.stdout, c.stderr)
		testing.expect(t, strings.contains(c.stdout, `"passed":true`))
	}
}
