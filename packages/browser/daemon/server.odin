#+vet explicit-allocators
package browser_daemon

import "core:c"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:time"
import "mimir:arena"
import "mimir:source"
import json "../../json"
import cdp "mimir_browser:cdp"
import driver "mimir_browser:driver"
import bproc "mimir_browser:proc"
import runner "mimir_browser:runner"

// A-P1-3: File-scope self-pipe FD for async-signal-safe SIGTERM/SIGINT graceful shutdown!
@(private = "file")
g_signal_wake_fd: i32 = -1

@(private = "file")
daemon_signal_handler :: proc "c" (sig: posix.Signal) {
	_ = sig
	fd := sync.atomic_load_explicit(&g_signal_wake_fd, .Acquire)
	if fd >= 0 {
		b: [1]u8 = {'s'}
		_ = posix.write(posix.FD(fd), &b[0], 1)
	}
}

Server_Config :: struct {
	workspace_root:   string,
	cache_dir:        string,
	session_name:     string,
	state_path:       string,
	sock_path:        string,
	token:            string,
	idle_timeout_s:   int, // Default 900 (15 minutes)
	idle_timeout_ms:  int, // Optional sub-second override (used in tests)
	ready_pipe_fd:    i32, // >= 0: writes "READY\n" and closes once socket is listening
	browser_opts:     bproc.Chrome_Options,
	lazy_browser:     bool, // If true, launches Chrome on first browser command rather than boot
}

Server :: struct {
	listen_fd:        posix.FD,
	lock_fd:          posix.FD,
	wake_r:           posix.FD,
	wake_w:           posix.FD,
	workspace_root:   string,
	cache_dir:        string,
	session_name:     string,
	state_path:       string,
	sock_path:        string,
	token:            string,
	idle_timeout_ns:  i64,
	started_unix_ms:  i64,
	last_activity_ns: i64,
	request_count:    i64,
	browser_opts:     bproc.Chrome_Options,
	browser:          ^driver.Browser,
	session:          ^driver.Session,
	stop:             bool,
	allocator:        mem.Allocator,
}

// A-P0-14: Deep-clone every string & extra_args slice inside Chrome_Options so lazy Chrome launch never UAFs.
@(private = "file")
clone_chrome_options :: proc(src: bproc.Chrome_Options, allocator: mem.Allocator) -> (bproc.Chrome_Options, Daemon_Error) {
	dst := bproc.Chrome_Options{
		sandbox            = src.sandbox,
		startup_timeout_ms = src.startup_timeout_ms,
		viewport_width     = src.viewport_width,
		viewport_height    = src.viewport_height,
		headed             = src.headed,
	}
	if len(src.browser_path) > 0 {
		s, err := strings.clone(src.browser_path, allocator)
		if err != .None { destroy_chrome_options(&dst, allocator); return {}, .Alloc_Failed }
		dst.browser_path = s
	}
	if len(src.cli_browser) > 0 {
		s, err := strings.clone(src.cli_browser, allocator)
		if err != .None { destroy_chrome_options(&dst, allocator); return {}, .Alloc_Failed }
		dst.cli_browser = s
	}
	if len(src.config_browser) > 0 {
		s, err := strings.clone(src.config_browser, allocator)
		if err != .None { destroy_chrome_options(&dst, allocator); return {}, .Alloc_Failed }
		dst.config_browser = s
	}
	if len(src.profile_root) > 0 {
		s, err := strings.clone(src.profile_root, allocator)
		if err != .None { destroy_chrome_options(&dst, allocator); return {}, .Alloc_Failed }
		dst.profile_root = s
	}
	if len(src.extra_args) > 0 {
		args, aerr := make([]string, len(src.extra_args), allocator)
		if aerr != .None {
			destroy_chrome_options(&dst, allocator)
			return {}, .Alloc_Failed
		}
		for a, i in src.extra_args {
			ac, cerr := strings.clone(a, allocator)
			if cerr != .None {
				for j in 0 ..< i { delete(args[j], allocator) }
				delete(args, allocator)
				destroy_chrome_options(&dst, allocator)
				return {}, .Alloc_Failed
			}
			args[i] = ac
		}
		dst.extra_args = args
	}
	return dst, .None
}

@(private = "file")
destroy_chrome_options :: proc(opts: ^bproc.Chrome_Options, allocator: mem.Allocator) {
	delete(opts.browser_path, allocator)
	delete(opts.cli_browser, allocator)
	delete(opts.config_browser, allocator)
	delete(opts.profile_root, allocator)
	for a in opts.extra_args {
		delete(a, allocator)
	}
	delete(opts.extra_args, allocator)
	opts^ = {}
}

@(private = "file")
write_current_state :: proc(srv: ^Server) -> Daemon_Error {
	ws_url := ""
	if srv.browser != nil && srv.browser.chrome != nil {
		ws_url = srv.browser.chrome.ws_url
	}
	st := Daemon_State{
		pid             = i32(os.get_pid()),
		pgid            = i32(posix.getpgrp()),
		session_name    = srv.session_name,
		sock_path       = srv.sock_path,
		token           = srv.token,
		ws_url          = ws_url,
		started_unix_ms = srv.started_unix_ms,
		idle_timeout_s  = int(srv.idle_timeout_ns / i64(time.Second)),
	}
	return state_write(srv.state_path, &st, srv.allocator)
}

@(require_results)
server_init :: proc(cfg: Server_Config, allocator: mem.Allocator) -> (^Server, Daemon_Error) {
	// A-P0-12: Ignore SIGPIPE on daemon startup.
	ignore_sigpipe()

	sess_name := sanitize_session_name(cfg.session_name, allocator)

	if len(cfg.sock_path) == 0 || len(cfg.state_path) == 0 {
		if croot, bdir, rerr := resolve_browser_cache_dirs(cfg.workspace_root, cfg.cache_dir, allocator); rerr == .None {
			ensure_cache_root_gitignore(croot, allocator)
			delete(croot, allocator)
			delete(bdir, allocator)
		}
	}

	sock_path := ""
	if len(cfg.sock_path) > 0 {
		sock_path, _ = strings.clone(cfg.sock_path, allocator)
	} else {
		sp, _, serr := resolve_socket_path(cfg.workspace_root, sess_name, allocator, cfg.cache_dir)
		if serr != .None {
			delete(sess_name, allocator)
			return nil, serr
		}
		sock_path = sp
	}

	state_path := ""
	if len(cfg.state_path) > 0 {
		state_path, _ = strings.clone(cfg.state_path, allocator)
	} else {
		stp, sterr := resolve_state_path(cfg.workspace_root, sess_name, allocator, cfg.cache_dir)
		if sterr != .None {
			delete(sock_path, allocator)
			delete(sess_name, allocator)
			return nil, sterr
		}
		state_path = stp
	}

	// A-P0-13: Acquire exclusive flock() BEFORE stale check, bind, and state write!
	lock_path, lperr := resolve_lock_path_from_state(state_path, allocator)
	if lperr != .None {
		delete(state_path, allocator)
		delete(sock_path, allocator)
		delete(sess_name, allocator)
		return nil, lperr
	}
	lock_fd, lferr := acquire_lock_file(lock_path, allocator)
	delete(lock_path, allocator)
	if lferr != .None {
		delete(state_path, allocator)
		delete(sock_path, allocator)
		delete(sess_name, allocator)
		return nil, lferr
	}

	// Abort if an existing live daemon owns this session!
	if !cleanup_stale_daemon(state_path, sock_path, allocator) {
		release_lock_file(lock_fd)
		delete(state_path, allocator)
		delete(sock_path, allocator)
		delete(sess_name, allocator)
		return nil, .Already_Running
	}

	token := ""
	if len(cfg.token) > 0 {
		token, _ = strings.clone(cfg.token, allocator)
	} else {
		t, terr := generate_token(allocator)
		if terr != .None {
			release_lock_file(lock_fd)
			delete(state_path, allocator)
			delete(sock_path, allocator)
			delete(sess_name, allocator)
			return nil, terr
		}
		token = t
	}

	// A-P0-14: Deep-clone browser_opts before storing on Server.
	cloned_opts, copts_err := clone_chrome_options(cfg.browser_opts, allocator)
	if copts_err != .None {
		release_lock_file(lock_fd)
		delete(token, allocator)
		delete(state_path, allocator)
		delete(sock_path, allocator)
		delete(sess_name, allocator)
		return nil, copts_err
	}

	lfd, lerr := unix_listen(sock_path, allocator)
	if lerr != .None {
		destroy_chrome_options(&cloned_opts, allocator)
		release_lock_file(lock_fd)
		delete(token, allocator)
		delete(state_path, allocator)
		delete(sock_path, allocator)
		delete(sess_name, allocator)
		return nil, lerr
	}

	pipes, pok := create_cloexec_pipe(true)
	if !pok {
		_ = posix.close(lfd)
		_ = os.remove(sock_path)
		destroy_chrome_options(&cloned_opts, allocator)
		release_lock_file(lock_fd)
		delete(token, allocator)
		delete(state_path, allocator)
		delete(sock_path, allocator)
		delete(sess_name, allocator)
		return nil, .IO_Error
	}

	srv, aerr := new(Server, allocator)
	if aerr != .None {
		_ = posix.close(pipes[0])
		_ = posix.close(pipes[1])
		_ = posix.close(lfd)
		_ = os.remove(sock_path)
		destroy_chrome_options(&cloned_opts, allocator)
		release_lock_file(lock_fd)
		delete(token, allocator)
		delete(state_path, allocator)
		delete(sock_path, allocator)
		delete(sess_name, allocator)
		return nil, .Alloc_Failed
	}

	idle_ns: i64
	if cfg.idle_timeout_ms > 0 {
		idle_ns = i64(cfg.idle_timeout_ms) * i64(time.Millisecond)
	} else {
		idle_s := cfg.idle_timeout_s if cfg.idle_timeout_s > 0 else DEFAULT_IDLE_TIMEOUT_S
		idle_ns = i64(idle_s) * i64(time.Second)
	}

	ws_root := ""
	if len(cfg.workspace_root) > 0 {
		ws_root, _ = strings.clone(cfg.workspace_root, allocator)
	}
	cache_dir := ""
	if len(cfg.cache_dir) > 0 {
		cache_dir, _ = strings.clone(cfg.cache_dir, allocator)
	}

	now_tick := time.tick_now()._nsec
	started_ms := time.to_unix_nanoseconds(time.now()) / 1_000_000

	srv^ = Server{
		listen_fd        = lfd,
		lock_fd          = lock_fd,
		wake_r           = pipes[0],
		wake_w           = pipes[1],
		workspace_root   = ws_root,
		cache_dir        = cache_dir,
		session_name     = sess_name,
		state_path       = state_path,
		sock_path        = sock_path,
		token            = token,
		idle_timeout_ns  = idle_ns,
		started_unix_ms  = started_ms,
		last_activity_ns = now_tick,
		browser_opts     = cloned_opts,
		allocator        = allocator,
	}

	// Write owner-only 0600 state file atomically.
	if werr := write_current_state(srv); werr != .None {
		server_destroy(srv)
		return nil, werr
	}

	// Signal parent ready pipe immediately once listening + state written (so shells never hang!).
	if cfg.ready_pipe_fd >= 0 {
		ready_msg := "READY\n"
		_ = posix.write(posix.FD(cfg.ready_pipe_fd), raw_data(ready_msg), c.size_t(len(ready_msg)))
		_ = posix.close(posix.FD(cfg.ready_pipe_fd))
	}

	return srv, .None
}

server_request_stop :: proc(srv: ^Server) {
	if srv == nil {
		return
	}
	sync.atomic_store_explicit(&srv.stop, true, .Release)
	if srv.wake_w >= 0 {
		b: [1]u8 = {'x'}
		_ = posix.write(srv.wake_w, &b[0], 1)
	}
}

server_destroy :: proc(srv: ^Server) {
	if srv == nil {
		return
	}
	server_request_stop(srv)
	// Clear global signal wake fd if pointing to this server.
	_ = sync.atomic_compare_exchange_strong_explicit(&g_signal_wake_fd, i32(srv.wake_w), -1, .Acq_Rel, .Acquire)

	if srv.session != nil {
		driver.session_close(srv.session)
		srv.session = nil
	}
	if srv.browser != nil {
		driver.browser_close(srv.browser)
		srv.browser = nil
	}
	if srv.listen_fd >= 0 {
		_ = posix.close(srv.listen_fd)
		srv.listen_fd = -1
	}
	if srv.wake_r >= 0 {
		_ = posix.close(srv.wake_r)
		srv.wake_r = -1
	}
	if srv.wake_w >= 0 {
		_ = posix.close(srv.wake_w)
		srv.wake_w = -1
	}
	if len(srv.sock_path) > 0 {
		_ = os.remove(srv.sock_path)
	}
	if len(srv.state_path) > 0 {
		_ = os.remove(srv.state_path)
	}
	// Release flock AFTER removing socket & state files (never unlink lockfile!).
	if srv.lock_fd >= 0 {
		release_lock_file(srv.lock_fd)
		srv.lock_fd = -1
	}
	a := srv.allocator
	destroy_chrome_options(&srv.browser_opts, a)
	delete(srv.workspace_root, a)
	delete(srv.cache_dir, a)
	delete(srv.session_name, a)
	delete(srv.state_path, a)
	delete(srv.sock_path, a)
	delete(srv.token, a)
	free(srv, a)
}

@(private = "file")
ensure_browser_session :: proc(srv: ^Server) -> (string, bool) {
	if srv.browser == nil {
		br, detail, berr := driver.browser_launch(srv.browser_opts, srv.allocator)
		if berr != .None {
			return detail, false
		}
		delete(detail, srv.allocator)
		srv.browser = br
		// A-P1-3: Refresh state file with launched Chrome WebSocket URL!
		_ = write_current_state(srv)
	}
	if srv.session == nil {
		sess, serr := driver.session_create(
			srv.browser.cdp,
			driver.Session_Options{
				workspace_root = srv.workspace_root,
				cache_dir      = srv.cache_dir,
			},
			srv.allocator,
		)
		if serr != .None {
			msg := fmt.aprintf("failed to create browser session: %s", driver.driver_error_code(serr), allocator = srv.allocator)
			return msg, false
		}
		srv.session = sess
	}
	return "", true
}

@(private = "file")
write_error_response :: proc(fd: posix.FD, code, msg: string, allocator: mem.Allocator) {
	w: cdp.JSON_Writer
	if cdp.jw_init(&w, 160, allocator) != .None {
		return
	}
	defer cdp.jw_destroy(&w)
	cdp.jw_begin_object(&w)
	cdp.jw_kv_bool(&w, "ok", false)
	cdp.jw_kv_string(&w, "code", code)
	cdp.jw_kv_string(&w, "error", msg)
	cdp.jw_end_object(&w)
	_ = ipc_write_line(fd, cdp.jw_string(&w), 3000)
}

@(private = "file")
handle_client_connection :: proc(srv: ^Server, client_fd: posix.FD) {
	defer _ = posix.close(client_fd)
	set_socket_nosigpipe(client_fd)

	// 1. Verify peer UID via SO_PEERCRED (Linux) / getpeereid (Darwin/BSD).
	if !verify_peer_uid(client_fd) {
		write_error_response(client_fd, "PEER_UID_MISMATCH", "peer UID rejected", srv.allocator)
		return
	}

	line, rerr := ipc_read_line(client_fd, 5000, srv.allocator)
	if rerr != .None {
		write_error_response(client_fd, "READ_ERROR", "failed to read IPC request", srv.allocator)
		return
	}
	defer delete(line, srv.allocator)

	a: arena.Arena
	if arena.init(&a, {mode = .Growing_VM, reserve_size = 1024 * 1024}) != nil {
		write_error_response(client_fd, "OOM", "arena init failed", srv.allocator)
		return
	}
	defer arena.destroy(&a)

	sf := source.Source_File{text = line}
	pr := json.parse(&a, &sf, nil, json.JSON_OPTIONS_STRICT)
	if pr.has_errors || pr.doc == nil || !pr.doc.has_root {
		write_error_response(client_fd, "INVALID_JSON", "malformed JSON request", srv.allocator)
		return
	}
	root_obj, rok := json.value_object(&pr.doc.root)
	if !rok {
		write_error_response(client_fd, "INVALID_JSON", "expected JSON object", srv.allocator)
		return
	}

	// 2. Constant-time 128-bit token authentication BEFORE any command execution!
	provided_token, has_tok := json.object_get_string(root_obj, "token")
	if !has_tok || !verify_token_constant_time(srv.token, provided_token) {
		write_error_response(client_fd, "UNAUTHORIZED", "invalid auth token", srv.allocator)
		return
	}

	sync.atomic_store_explicit(&srv.last_activity_ns, time.tick_now()._nsec, .Release)
	srv.request_count += 1

	cmd, has_cmd := json.object_get_string(root_obj, "cmd")
	if !has_cmd || len(cmd) == 0 {
		write_error_response(client_fd, "INVALID_CMD", "missing 'cmd'", srv.allocator)
		return
	}

	w: cdp.JSON_Writer
	if cdp.jw_init(&w, 256, srv.allocator) != .None {
		return
	}
	defer cdp.jw_destroy(&w)

	switch cmd {
	case "ping":
		cdp.jw_begin_object(&w)
		cdp.jw_kv_bool(&w, "ok", true)
		cdp.jw_key(&w, "result")
		cdp.jw_begin_object(&w)
		cdp.jw_kv_bool(&w, "pong", true)
		cdp.jw_kv_int(&w, "pid", i64(os.get_pid()))
		cdp.jw_end_object(&w)
		cdp.jw_end_object(&w)
		_ = ipc_write_line(client_fd, cdp.jw_string(&w), 3000)

	case "status":
		cdp.jw_begin_object(&w)
		cdp.jw_kv_bool(&w, "ok", true)
		cdp.jw_key(&w, "result")
		cdp.jw_begin_object(&w)
		cdp.jw_kv_int(&w, "pid", i64(os.get_pid()))
		cdp.jw_kv_string(&w, "session_name", srv.session_name)
		cdp.jw_kv_string(&w, "sock_path", srv.sock_path)
		cdp.jw_kv_bool(&w, "browser_running", srv.browser != nil)
		cdp.jw_kv_int(&w, "requests", srv.request_count)
		cdp.jw_end_object(&w)
		cdp.jw_end_object(&w)
		_ = ipc_write_line(client_fd, cdp.jw_string(&w), 3000)

	case "shutdown":
		cdp.jw_begin_object(&w)
		cdp.jw_kv_bool(&w, "ok", true)
		cdp.jw_key(&w, "result")
		cdp.jw_begin_object(&w)
		cdp.jw_kv_bool(&w, "stopping", true)
		cdp.jw_end_object(&w)
		cdp.jw_end_object(&w)
		_ = ipc_write_line(client_fd, cdp.jw_string(&w), 3000)
		server_request_stop(srv)

	case "run_steps":
		params_val, has_p := json.object_get(root_obj, "params")
		if !has_p {
			write_error_response(client_fd, "INVALID_PARAMS", "missing 'params'", srv.allocator)
			return
		}
		pspan := params_val.value.span
		if int(pspan.start) >= int(pspan.end) || int(pspan.end) > len(line) {
			write_error_response(client_fd, "INVALID_PARAMS", "invalid params span", srv.allocator)
			return
		}
		params_raw := line[pspan.start:pspan.end]
		sc, msg, perr := runner.parse_scenario_json(params_raw, srv.allocator)
		if perr != .None {
			write_error_response(client_fd, "VALIDATION_ERROR", msg, srv.allocator)
			delete(msg, srv.allocator)
			return
		}
		delete(msg, srv.allocator)
		defer runner.scenario_destroy(&sc)

		if err_msg, ok := ensure_browser_session(srv); !ok {
			write_error_response(client_fd, "BROWSER_ERROR", err_msg, srv.allocator)
			delete(err_msg, srv.allocator)
			return
		}

		rr, rerr := runner.run_scenario(
			&sc,
			runner.Run_Options{
				workspace_root   = srv.workspace_root,
				cache_dir        = srv.cache_dir,
				existing_browser = srv.browser,
				existing_session = srv.session,
			},
			srv.allocator,
		)
		defer runner.run_result_destroy(&rr)
		jsonl := runner.format_report_jsonl(&rr, srv.allocator)
		defer delete(jsonl, srv.allocator)

		cdp.jw_begin_object(&w)
		cdp.jw_kv_bool(&w, "ok", rerr == .None && rr.passed)
		cdp.jw_key(&w, "result")
		cdp.jw_begin_object(&w)
		cdp.jw_kv_bool(&w, "passed", rr.passed)
		cdp.jw_kv_int(&w, "passed_steps", i64(rr.passed_steps))
		cdp.jw_kv_int(&w, "total_steps", i64(rr.total_steps))
		cdp.jw_kv_string(&w, "run_dir", rr.run_dir)
		cdp.jw_kv_string(&w, "jsonl", jsonl)
		cdp.jw_end_object(&w)
		cdp.jw_end_object(&w)
		_ = ipc_write_line(client_fd, cdp.jw_string(&w), 5000)

	case "snapshot":
		if err_msg, ok := ensure_browser_session(srv); !ok {
			write_error_response(client_fd, "BROWSER_ERROR", err_msg, srv.allocator)
			delete(err_msg, srv.allocator)
			return
		}
		snap, serr := driver.snapshot(srv.session, {}, srv.allocator)
		if serr != .None {
			write_error_response(client_fd, "SNAPSHOT_ERROR", "snapshot failed", srv.allocator)
			return
		}
		defer delete(snap, srv.allocator)
		cdp.jw_begin_object(&w)
		cdp.jw_kv_bool(&w, "ok", true)
		cdp.jw_key(&w, "result")
		cdp.jw_begin_object(&w)
		cdp.jw_kv_string(&w, "snapshot", snap)
		cdp.jw_end_object(&w)
		cdp.jw_end_object(&w)
		_ = ipc_write_line(client_fd, cdp.jw_string(&w), 5000)

	case "inspect":
		if err_msg, ok := ensure_browser_session(srv); !ok {
			write_error_response(client_fd, "BROWSER_ERROR", err_msg, srv.allocator)
			delete(err_msg, srv.allocator)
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
			write_error_response(client_fd, "INVALID_PARAMS", "missing 'selector'", srv.allocator)
			return
		}
		if out_fmt != "text" && out_fmt != "json" {
			write_error_response(client_fd, "INVALID_PARAMS", "invalid 'format' (expected text|json)", srv.allocator)
			return
		}
		ir, ierr := driver.inspect_element(srv.session, selector, opts, srv.allocator)
		if ierr != .None {
			detail := srv.session.last_error_detail if len(srv.session.last_error_detail) > 0 else "inspect failed"
			write_error_response(client_fd, driver.driver_error_code(ierr), detail, srv.allocator)
			return
		}
		defer driver.inspect_result_destroy(&ir)

		cdp.jw_begin_object(&w)
		cdp.jw_kv_bool(&w, "ok", true)
		cdp.jw_key(&w, "result")
		cdp.jw_begin_object(&w)
		cdp.jw_kv_string(&w, "format", out_fmt)
		if out_fmt == "json" {
			js := driver.format_inspect_json(&ir, srv.allocator)
			defer delete(js, srv.allocator)
			cdp.jw_kv_raw(&w, "data", js)
		} else {
			txt := driver.format_inspect_text(&ir, srv.allocator)
			defer delete(txt, srv.allocator)
			cdp.jw_kv_string(&w, "text", txt)
		}
		cdp.jw_end_object(&w)
		cdp.jw_end_object(&w)
		_ = ipc_write_line(client_fd, cdp.jw_string(&w), 10_000)

	case "audit":
		if err_msg, ok := ensure_browser_session(srv); !ok {
			write_error_response(client_fd, "BROWSER_ERROR", err_msg, srv.allocator)
			delete(err_msg, srv.allocator)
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
			write_error_response(client_fd, "INVALID_PARAMS", "invalid 'format' (expected text|json)", srv.allocator)
			return
		}
		ar, aerr := driver.audit_layout(srv.session, opts, srv.allocator)
		if aerr != .None {
			detail := srv.session.last_error_detail if len(srv.session.last_error_detail) > 0 else "audit failed"
			write_error_response(client_fd, driver.driver_error_code(aerr), detail, srv.allocator)
			return
		}
		defer driver.audit_result_destroy(&ar)

		cdp.jw_begin_object(&w)
		cdp.jw_kv_bool(&w, "ok", true)
		cdp.jw_key(&w, "result")
		cdp.jw_begin_object(&w)
		cdp.jw_kv_string(&w, "format", out_fmt)
		cdp.jw_kv_int(&w, "total_issues", i64(ar.total_issues))
		if out_fmt == "json" {
			js := driver.format_audit_json(&ar, srv.allocator)
			defer delete(js, srv.allocator)
			cdp.jw_kv_raw(&w, "data", js)
		} else {
			txt := driver.format_audit_text(&ar, srv.allocator)
			defer delete(txt, srv.allocator)
			cdp.jw_kv_string(&w, "text", txt)
		}
		cdp.jw_end_object(&w)
		cdp.jw_end_object(&w)
		_ = ipc_write_line(client_fd, cdp.jw_string(&w), 10_000)

	case:
		write_error_response(client_fd, "UNKNOWN_CMD", cmd, srv.allocator)
	}
}

// Run the daemon event loop until `shutdown` command, SIGTERM/SIGINT, `server_request_stop`, or `idle_timeout` expiry.
server_run :: proc(srv: ^Server, install_signal_handlers: bool = false) {
	if srv == nil {
		return
	}

	// A-P1-3: Optional self-pipe SIGTERM/SIGINT handler for standalone daemon processes.
	old_term: posix.sigaction_t
	old_int: posix.sigaction_t
	installed_sigs := false
	if install_signal_handlers && srv.wake_w >= 0 {
		sync.atomic_store_explicit(&g_signal_wake_fd, i32(srv.wake_w), .Release)
		act := posix.sigaction_t{
			sa_handler = daemon_signal_handler,
		}
		_ = posix.sigemptyset(&act.sa_mask)
		_ = posix.sigaction(.SIGTERM, &act, &old_term)
		_ = posix.sigaction(.SIGINT, &act, &old_int)
		installed_sigs = true
	}
	defer if installed_sigs {
		_ = posix.sigaction(.SIGTERM, &old_term, nil)
		_ = posix.sigaction(.SIGINT, &old_int, nil)
		_ = sync.atomic_compare_exchange_strong_explicit(&g_signal_wake_fd, i32(srv.wake_w), -1, .Acq_Rel, .Acquire)
	}

	for !sync.atomic_load_explicit(&srv.stop, .Acquire) {
		now := time.tick_now()._nsec
		last := sync.atomic_load_explicit(&srv.last_activity_ns, .Acquire)
		elapsed := now - last
		if srv.idle_timeout_ns > 0 && elapsed >= srv.idle_timeout_ns {
			break
		}

		poll_ms := 250
		if srv.idle_timeout_ns > 0 {
			rem_ms := int((srv.idle_timeout_ns - elapsed) / i64(time.Millisecond))
			if rem_ms <= 0 {
				break
			}
			poll_ms = min(poll_ms, rem_ms)
		}

		fds := [2]posix.pollfd{
			{fd = srv.listen_fd, events = {.IN}},
			{fd = srv.wake_r, events = {.IN}},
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
			cfd := posix.accept(srv.listen_fd, nil, nil)
			if cfd >= 0 {
				set_fd_cloexec(cfd)
				set_socket_nosigpipe(cfd)
				handle_client_connection(srv, cfd)
			}
		}
	}
}
