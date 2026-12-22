package mimir_cli

import "core:mem"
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
