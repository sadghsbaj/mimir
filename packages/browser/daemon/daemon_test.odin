package browser_daemon

import "core:c"
import "core:fmt"
import "core:net"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"
import driver "mimir_browser:driver"
import bproc "mimir_browser:proc"

@(test)
test_sun_path_103_byte_threshold_and_fallback :: proc(t: ^testing.T) {
	// Short workspace path uses primary `.mimir/cache/browser/daemon-<session>.sock` (<= 103B).
	p1, fb1, err1 := resolve_socket_path("/tmp/m", "default", context.allocator)
	testing.expect_value(t, err1, Daemon_Error.None)
	defer delete(p1, context.allocator)
	testing.expect(t, !fb1)
	testing.expect(t, len(p1) <= SUN_PATH_MAX_LEN)
	testing.expect(t, strings.has_suffix(p1, "/.mimir/cache/browser/daemon-default.sock"))

	// Custom workspace cache_dir moves socket & state paths cleanly under `<cache_dir>/browser/`.
	pc, fbc, errc := resolve_socket_path("/tmp/m", "default", context.allocator, ".custom-cache")
	testing.expect_value(t, errc, Daemon_Error.None)
	defer delete(pc, context.allocator)
	testing.expect(t, !fbc)
	testing.expect(t, strings.has_suffix(pc, "/.custom-cache/browser/daemon-default.sock"))

	sc, sc_err := resolve_state_path("/tmp/m", "default", context.allocator, ".custom-cache")
	testing.expect_value(t, sc_err, Daemon_Error.None)
	defer delete(sc, context.allocator)
	testing.expect(t, strings.has_suffix(sc, "/.custom-cache/browser/daemon-default.json"))

	// Deep workspace path (>103 bytes) transparently falls back to hashed runtime socket <= 103B inside owner-only dir!
	deep := "/tmp/very/deeply/nested/workspace/directory/structure/that/exceeds/one/hundred/and/three/bytes/easily"
	p2, fb2, err2 := resolve_socket_path(deep, "my-session", context.allocator)
	testing.expect_value(t, err2, Daemon_Error.None)
	defer delete(p2, context.allocator)
	testing.expect(t, fb2)
	testing.expect(t, len(p2) <= SUN_PATH_MAX_LEN)
	testing.expect(t, strings.contains(p2, "mimir-e2e"))
	testing.expect(t, strings.has_suffix(p2, ".sock"))

	// Deterministic across calls for equivalent uncleaned paths (A-P1-5).
	deep_unclean := "/tmp/very/deeply/nested//workspace/./directory/structure/that/exceeds/one/hundred/and/three/bytes/easily/"
	p3, fb3, err3 := resolve_socket_path(deep_unclean, "my-session", context.allocator)
	testing.expect_value(t, err3, Daemon_Error.None)
	defer delete(p3, context.allocator)
	testing.expect(t, fb3)
	testing.expect_value(t, p2, p3)

	// A-P1-5: Session name > 64 bytes is deterministically capped at 64 bytes!
	long_sess := strings.repeat("a", 90, context.allocator)
	defer delete(long_sess, context.allocator)
	s_capped := sanitize_session_name(long_sess, context.allocator)
	defer delete(s_capped, context.allocator)
	testing.expect_value(t, len(s_capped), MAX_SESSION_NAME_LEN)

	// P1-8: Replaced characters get a deterministic hash suffix so `a/b`, `a.b`, and `a_b` never collide,
	// while remaining idempotent and <= MAX_SESSION_NAME_LEN!
	s_slash := sanitize_session_name("a/b", context.allocator)
	defer delete(s_slash, context.allocator)
	s_dot := sanitize_session_name("a.b", context.allocator)
	defer delete(s_dot, context.allocator)
	s_under := sanitize_session_name("a_b", context.allocator)
	defer delete(s_under, context.allocator)
	s_slash_idem := sanitize_session_name(s_slash, context.allocator)
	defer delete(s_slash_idem, context.allocator)
	testing.expect(t, s_slash != s_dot, "a/b and a.b must not collide")
	testing.expect(t, s_slash != s_under, "a/b and a_b must not collide")
	testing.expect(t, s_dot != s_under, "a.b and a_b must not collide")
	testing.expect_value(t, s_slash_idem, s_slash)
	testing.expect(t, len(s_slash) <= MAX_SESSION_NAME_LEN)

	// P0-1: Multi-line params JSON is compacted cleanly before IPC write; unescaped newline inside JSON string rejected.
	compacted, c_owned, c_ok := _compact_json_newlines("{\n  \"a\": 1,\r\n  \"b\": \"hello\\nworld\"\n}", context.allocator)
	defer if c_owned { delete(compacted, context.allocator) }
	testing.expect(t, c_ok)
	testing.expect(t, strings.index_any(compacted, "\r\n") < 0)
	_, bad_owned, bad_ok := _compact_json_newlines("{\"a\":\"raw\nnewline\"}", context.allocator)
	testing.expect(t, !bad_ok && !bad_owned)

	// A-P0-13: Embedded NUL byte rejected (blocks Linux abstract-socket namespace bypass!).
	_, _, nul_ok := build_sockaddr_un("\x00abstract-socket")
	testing.expect(t, !nul_ok)
	_, nul_err := unix_connect("/tmp/bad\x00path.sock")
	testing.expect_value(t, nul_err, Daemon_Error.Invalid_Argument)
}

@(test)
test_token_generation_and_constant_time_verify :: proc(t: ^testing.T) {
	t1, e1 := generate_token(context.allocator)
	testing.expect_value(t, e1, Daemon_Error.None)
	defer delete(t1, context.allocator)
	testing.expect_value(t, len(t1), 32)

	t2, e2 := generate_token(context.allocator)
	testing.expect_value(t, e2, Daemon_Error.None)
	defer delete(t2, context.allocator)
	testing.expect(t, t1 != t2)

	testing.expect(t, verify_token_constant_time(t1, t1))
	testing.expect(t, !verify_token_constant_time(t1, t2))
	testing.expect(t, !verify_token_constant_time(t1, ""))
	testing.expect(t, !verify_token_constant_time(t1, t1[:31]))
}

@(test)
test_state_persistence_and_stale_pid_cleanup :: proc(t: ^testing.T) {
	tmp, _ := os.temp_directory(context.allocator)
	defer delete(tmp, context.allocator)
	root, _ := filepath.join({tmp, "mimir-daemon-state-test"}, context.allocator)
	defer {
		_ = os.remove_all(root)
		delete(root, context.allocator)
	}
	_ = os.remove_all(root)

	state_path, serr := resolve_state_path(root, "s1", context.allocator)
	testing.expect_value(t, serr, Daemon_Error.None)
	defer delete(state_path, context.allocator)

	// Create a REAL AF_UNIX socket file (then close fd so it becomes stale/unlistening).
	sock_dir, _ := filepath.join({root, ".mimir", "cache", "browser"}, context.allocator)
	defer delete(sock_dir, context.allocator)
	stale_sock, _ := filepath.join({sock_dir, "stale.sock"}, context.allocator)
	defer delete(stale_sock, context.allocator)
	lfd, lerr := unix_listen(stale_sock, context.allocator)
	testing.expect_value(t, lerr, Daemon_Error.None)
	_ = posix.close(lfd)

	st := Daemon_State{
		pid             = 999999, // Dead PID
		pgid            = 999999,
		session_name    = "s1",
		sock_path       = stale_sock,
		token           = "0123456789abcdef0123456789abcdef",
		started_unix_ms = 123456789,
		idle_timeout_s  = 900,
	}
	testing.expect_value(t, state_write(state_path, &st, context.allocator), Daemon_Error.None)

	// Verify atomic 0600 permissions on state file!
	fi, fi_err := os.stat(state_path, context.allocator)
	testing.expect(t, fi_err == nil)
	defer os.file_info_delete(fi, context.allocator)
	testing.expect(t, .Read_User in fi.mode && .Write_User in fi.mode)
	testing.expect(t, .Read_Group not_in fi.mode && .Read_Other not_in fi.mode)

	loaded, rerr := state_read(state_path, context.allocator)
	testing.expect_value(t, rerr, Daemon_Error.None)
	defer daemon_state_destroy(&loaded)
	testing.expect_value(t, loaded.pid, i32(999999))
	testing.expect_value(t, loaded.token, "0123456789abcdef0123456789abcdef")

	// Stale PID cleanup removes both state file and verified S_ISSOCK stale socket!
	cleaned := cleanup_stale_daemon(state_path, stale_sock, context.allocator)
	testing.expect(t, cleaned)
	testing.expect(t, !os.exists(state_path))
	testing.expect(t, !os.exists(stale_sock))

	// A-P1-2: Tampered state pointing at a regular file MUST NOT delete the regular file!
	victim_file, _ := filepath.join({root, "important.txt"}, context.allocator)
	defer delete(victim_file, context.allocator)
	_ = os.write_entire_file(victim_file, transmute([]u8)string("keep-me"))
	st_tampered := st
	st_tampered.sock_path = victim_file
	testing.expect_value(t, state_write(state_path, &st_tampered, context.allocator), Daemon_Error.None)
	_ = cleanup_stale_daemon(state_path, stale_sock, context.allocator)
	testing.expect(t, os.is_file(victim_file))
}

@(private = "file")
server_thread_proc :: proc(t: ^thread.Thread) {
	srv := (^Server)(t.data)
	server_run(srv)
}

@(test)
test_unix_ipc_auth_flock_sigpipe_and_shutdown :: proc(t: ^testing.T) {
	tmp, _ := os.temp_directory(context.allocator)
	defer delete(tmp, context.allocator)
	ws, _ := filepath.join({tmp, "mimir-d-ipc"}, context.allocator)
	defer {
		_ = os.remove_all(ws)
		delete(ws, context.allocator)
	}
	_ = os.remove_all(ws)

	// A-P0-14: Pass heap-allocated browser_opts and free caller copies immediately after server_init!
	tmp_browser_path, _ := strings.clone("/nonexistent/chrome", context.allocator)
	tmp_arg, _ := strings.clone("--custom-flag", context.allocator)
	tmp_args := [1]string{tmp_arg}

	srv, serr := server_init(
		Server_Config{
			workspace_root = ws,
			session_name   = "ipc",
			idle_timeout_s = 30,
			ready_pipe_fd  = -1,
			lazy_browser   = true,
			browser_opts   = bproc.Chrome_Options{
				browser_path = tmp_browser_path,
				extra_args   = tmp_args[:],
			},
		},
		context.allocator,
	)
	delete(tmp_browser_path, context.allocator)
	delete(tmp_arg, context.allocator)
	testing.expect_value(t, serr, Daemon_Error.None)
	defer server_destroy(srv)
	testing.expect_value(t, srv.browser_opts.browser_path, "/nonexistent/chrome")
	testing.expect_value(t, len(srv.browser_opts.extra_args), 1)
	testing.expect_value(t, srv.browser_opts.extra_args[0], "--custom-flag")

	// A-P0-13: Duplicate server_init on the same session MUST fail immediately with .Already_Running via flock!
	dup_srv, dup_err := server_init(
		Server_Config{
			workspace_root = ws,
			session_name   = "ipc",
			idle_timeout_s = 30,
			ready_pipe_fd  = -1,
			lazy_browser   = true,
		},
		context.allocator,
	)
	testing.expect_value(t, dup_err, Daemon_Error.Already_Running)
	testing.expect(t, dup_srv == nil)

	// Verify 0600 permissions on AF_UNIX socket.
	fi, fi_err := os.stat(srv.sock_path, context.allocator)
	testing.expect(t, fi_err == nil)
	defer os.file_info_delete(fi, context.allocator)
	testing.expect(t, .Read_User in fi.mode && .Write_User in fi.mode)
	testing.expect(t, .Read_Group not_in fi.mode && .Read_Other not_in fi.mode)

	th := thread.create(server_thread_proc)
	th.data = srv
	thread.start(th)
	defer {
		server_request_stop(srv)
		thread.join(th)
		thread.destroy(th)
	}

	// A-P1-5: Partial frame without '\n' followed by immediate EOF is rejected without killing server.
	if raw_fd, cerr := unix_connect(srv.sock_path); cerr == .None {
		partial := `{"token":"bad","cmd":"ping"}` // NO trailing newline!
		_ = posix.send(raw_fd, raw_data(partial), c.size_t(len(partial)), {.NOSIGNAL})
		_ = posix.close(raw_fd)
	}

	// A-P0-12: Abrupt disconnect immediately after sending valid request (SIGPIPE stress!).
	if raw_fd2, cerr2 := unix_connect(srv.sock_path); cerr2 == .None {
		req := strings.concatenate({`{"token":"`, srv.token, `","cmd":"ping"}`}, context.allocator)
		_ = ipc_write_line(raw_fd2, req, 2000)
		delete(req, context.allocator)
		_ = posix.close(raw_fd2) // Close before daemon writes response -> triggers EPIPE/SIGPIPE!
	}
	time.sleep(30 * time.Millisecond)

	// 1. Wrong token MUST be rejected with UNAUTHORIZED!
	bad_resp, bad_err := daemon_ping(srv.sock_path, "00000000000000000000000000000000", 3000, context.allocator)
	testing.expect_value(t, bad_err, Daemon_Error.None)
	defer delete(bad_resp, context.allocator)
	testing.expect(t, strings.contains(bad_resp, `"ok":false`))
	testing.expect(t, strings.contains(bad_resp, `"UNAUTHORIZED"`))

	// 2. Empty token MUST be rejected with UNAUTHORIZED!
	empty_resp, empty_err := daemon_ping(srv.sock_path, "", 3000, context.allocator)
	testing.expect_value(t, empty_err, Daemon_Error.None)
	defer delete(empty_resp, context.allocator)
	testing.expect(t, strings.contains(empty_resp, `"UNAUTHORIZED"`))

	// 3. Valid token succeeds on ping + status (proves daemon survived SIGPIPE & partial EOF!).
	ping_resp, ping_err := daemon_ping(srv.sock_path, srv.token, 3000, context.allocator)
	testing.expect_value(t, ping_err, Daemon_Error.None)
	defer delete(ping_resp, context.allocator)
	testing.expect(t, strings.contains(ping_resp, `"ok":true`))
	testing.expect(t, strings.contains(ping_resp, `"pong":true`))

	st_resp, st_err := daemon_status(srv.sock_path, srv.token, 3000, context.allocator)
	testing.expect_value(t, st_err, Daemon_Error.None)
	defer delete(st_resp, context.allocator)
	testing.expect(t, strings.contains(st_resp, `"session_name":"ipc"`))

	// 4. Shutdown command cleanly terminates server loop!
	sd_resp, sd_err := daemon_shutdown(srv.sock_path, srv.token, 3000, context.allocator)
	testing.expect_value(t, sd_err, Daemon_Error.None)
	defer delete(sd_resp, context.allocator)
	testing.expect(t, strings.contains(sd_resp, `"stopping":true`))
	thread.join(th)
}

@(test)
test_ipc_read_line_rejects_unterminated_eof :: proc(t: ^testing.T) {
	fds, pok := create_cloexec_pipe(false)
	testing.expect(t, pok)
	defer _ = posix.close(fds[0])

	partial := "truncated-without-newline"
	_ = posix.write(fds[1], raw_data(partial), c.size_t(len(partial)))
	_ = posix.close(fds[1])

	line, err := ipc_read_line(fds[0], 1000, context.allocator)
	delete(line, context.allocator)
	testing.expect_value(t, err, Daemon_Error.Protocol_Error)
}

@(test)
test_idle_timeout_auto_shutdown :: proc(t: ^testing.T) {
	tmp, _ := os.temp_directory(context.allocator)
	defer delete(tmp, context.allocator)
	ws, _ := filepath.join({tmp, "mimir-d-idle"}, context.allocator)
	defer {
		_ = os.remove_all(ws)
		delete(ws, context.allocator)
	}
	_ = os.remove_all(ws)

	srv, serr := server_init(
		Server_Config{
			workspace_root  = ws,
			session_name    = "idle",
			idle_timeout_ms = 120,
			ready_pipe_fd   = -1,
			lazy_browser    = true,
		},
		context.allocator,
	)
	testing.expect_value(t, serr, Daemon_Error.None)
	defer server_destroy(srv)

	t0 := time.tick_now()
	server_run(srv)
	elapsed_ms := int(time.tick_since(t0) / time.Millisecond)
	testing.expect(t, elapsed_ms >= 100 && elapsed_ms < 2000)
}

@(private = "file")
Daemon_HTTP_Server :: struct {
	listener: net.TCP_Socket,
	port:     int,
	stop:     bool,
}

@(private = "file")
daemon_http_server_proc :: proc(t: ^thread.Thread) {
	srv := (^Daemon_HTTP_Server)(t.data)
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
			body := `<!doctype html><html><head><meta charset="utf-8"><style>
				:root { --d-brand: #0ea5e9; }
				body { margin: 0; background: #fff; color: #111; }
				#d-card { display: flex; gap: 8px; padding: 10px 14px; color: rgb(15, 23, 42); }
				#d-low { color: #aaaaaa; background: #ffffff; font-size: 14px; }
			</style></head><body>
				<div id="d-card">Daemon Inspect Card</div>
				<p id="d-low">Low contrast daemon sample</p>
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
}

@(test)
test_live_daemon_inspect_and_audit_rpc :: proc(t: ^testing.T) {
	alloc := context.allocator

	disc, derr := bproc.discover_browser({}, alloc)
	defer bproc.discover_result_destroy(&disc)
	if derr != .None {
		return
	}

	listener, lerr := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	testing.expect(t, lerr == nil)
	ep, _ := net.bound_endpoint(listener)
	hsrv := Daemon_HTTP_Server{listener = listener, port = ep.port}
	hth := thread.create(daemon_http_server_proc)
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

	tmp, _ := os.temp_directory(alloc)
	defer delete(tmp, alloc)
	ws, _ := filepath.join({tmp, "mimir-d-inspect-rpc"}, alloc)
	defer {
		_ = os.remove_all(ws)
		delete(ws, alloc)
	}
	_ = os.remove_all(ws)

	srv, serr := server_init(
		Server_Config{
			workspace_root = ws,
			session_name   = "insp",
			idle_timeout_s = 60,
			ready_pipe_fd  = -1,
			lazy_browser   = true,
			browser_opts   = bproc.Chrome_Options{
				browser_path       = disc.path,
				sandbox            = .Auto,
				startup_timeout_ms = 15_000,
			},
		},
		alloc,
	)
	testing.expect_value(t, serr, Daemon_Error.None)
	defer server_destroy(srv)

	// Boot session and navigate to our local test page BEFORE starting IPC loop.
	br, detail, berr := driver.browser_launch(srv.browser_opts, alloc)
	delete(detail, alloc)
	testing.expect_value(t, berr, driver.Driver_Error.None)
	if berr != .None {
		return
	}
	sess, sess_err := driver.session_create(br.cdp, driver.Session_Options{workspace_root = ws}, alloc)
	testing.expect_value(t, sess_err, driver.Driver_Error.None)
	if sess_err != .None {
		driver.browser_close(br)
		return
	}
	srv.browser = br
	srv.session = sess

	page_url := fmt.aprintf("http://127.0.0.1:%d/", hsrv.port, allocator = alloc)
	defer delete(page_url, alloc)
	testing.expect_value(t, driver.goto(srv.session, page_url, .Load, 10_000), driver.Driver_Error.None)

	th := thread.create(server_thread_proc)
	th.data = srv
	thread.start(th)
	defer {
		server_request_stop(srv)
		thread.join(th)
		thread.destroy(th)
	}

	// 1. daemon_inspect (text + matched + vars)
	r1, e1 := daemon_inspect(
		srv.sock_path,
		srv.token,
		Inspect_Request{
			selector = "#d-card",
			props    = "display,gap,--d-brand",
			matched  = true,
			vars     = true,
			format   = "text",
		},
		10_000,
		alloc,
	)
	defer delete(r1, alloc)
	testing.expect_value(t, e1, Daemon_Error.None)
	testing.expect(t, strings.contains(r1, `"ok":true`))
	testing.expect(t, strings.contains(r1, `display: flex`))
	testing.expect(t, strings.contains(r1, `--d-brand: #0ea5e9`))

	// 2. daemon_inspect (json)
	r2, e2 := daemon_inspect(
		srv.sock_path,
		srv.token,
		Inspect_Request{
			selector = "#d-card",
			matched  = true,
			vars     = true,
			format   = "json",
		},
		10_000,
		alloc,
	)
	defer delete(r2, alloc)
	testing.expect_value(t, e2, Daemon_Error.None)
	testing.expect(t, strings.contains(r2, `"format":"json"`))
	testing.expect(t, strings.contains(r2, `"id":"d-card"`))

	// 3. daemon_audit (text + json) catches low contrast `#d-low`!
	r3, e3 := daemon_audit(
		srv.sock_path,
		srv.token,
		Audit_Request{checks = "contrast", format = "json"},
		10_000,
		alloc,
	)
	defer delete(r3, alloc)
	testing.expect_value(t, e3, Daemon_Error.None)
	testing.expect(t, strings.contains(r3, `"ok":true`))
	testing.expect(t, strings.contains(r3, `"p#d-low"`))

	// 4. BUG-2B-10: `run_steps` executes directly on persistent `srv.session` (not a throwaway session!),
	//    so DOM mutations & state persist into subsequent `snapshot` / `run_steps` calls!
	run_payload := `[{"action":"eval","expr":"document.getElementById('d-low').textContent = 'PERSISTED_MARKER'; 'ok'"}]`
	r4, e4 := daemon_send_request(srv.sock_path, srv.token, "run_steps", run_payload, 10_000, alloc)
	defer delete(r4, alloc)
	testing.expect_value(t, e4, Daemon_Error.None)
	testing.expectf(t, strings.contains(r4, `"ok":true`), "run_steps failed: %s", r4)

	r5, e5 := daemon_send_request(srv.sock_path, srv.token, "snapshot", "{}", 10_000, alloc)
	defer delete(r5, alloc)
	testing.expect_value(t, e5, Daemon_Error.None)
	testing.expectf(t, strings.contains(r5, "PERSISTED_MARKER"), "expected persistent session DOM mutation in snapshot, got: %s", r5)
}
