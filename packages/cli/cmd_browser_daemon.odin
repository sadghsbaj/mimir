#+vet explicit-allocators
package mimir_cli

import "core:c"
import "core:fmt"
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

@(private = "package", require_results)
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

// Derive `scheme://host[:port]` origin from an HTTP(S) URL; returns `""` for non-HTTP(S) URLs
// (such as `about:blank`, `data:...`, or malformed URLs with empty authority).
@(private = "package", require_results)
_derive_origin_from_url :: proc(raw_url: string) -> string {
	se := strings.index(raw_url, "://")
	if se <= 0 {
		return ""
	}
	scheme := raw_url[:se]
	if scheme != "http" && scheme != "https" {
		return ""
	}
	after := raw_url[se + 3:]
	end_idx := strings.index_any(after, "/?#")
	authority := after if end_idx < 0 else after[:end_idx]
	if len(authority) == 0 {
		return ""
	}
	return raw_url if end_idx < 0 else raw_url[:se + 3 + end_idx]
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

	eff_base_url := sc.base_url
	derived_base_url := ""
	defer delete(derived_base_url, alloc)

	for &st in sc.steps {
		if len(eff_base_url) == 0 && (st.kind == .Goto || st.kind == .Set_Cookie || st.kind == .Get_Cookies) {
			if _daemon_check_browser_alive(d) {
				if cur_u, uerr := driver.current_url(d.session, alloc); uerr == .None {
					if orig := _derive_origin_from_url(cur_u); len(orig) > 0 {
						derived_base_url, _ = strings.clone(orig, alloc)
						eff_base_url = derived_base_url
					}
					delete(cur_u, alloc)
				}
			}
		}
		sr := _daemon_exec_single_step(
			d,
			&st,
			eff_base_url,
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

	// Drain any pending delayed passthrough mocks before collecting final delta telemetry.
	if _daemon_check_browser_alive(d) && driver.mock_wait_delayed_flush(d.session, 2000) {
		time.sleep(150 * time.Millisecond)
		if settle_v, serr := driver.eval_string(d.session, "'settle'", alloc, 1500); serr == .None {
			delete(settle_v, alloc)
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
				passthrough  = st.passthrough,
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
