package browser_daemon

import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"
import "core:thread"
import "core:time"

@(test)
test_sun_path_103_byte_threshold_and_fallback :: proc(t: ^testing.T) {
	// Short workspace path uses primary `.mimir/cache/e2e/daemon-<session>.sock` (<= 103B).
	p1, fb1, err1 := resolve_socket_path("/tmp/m", "default", context.allocator)
	testing.expect_value(t, err1, Daemon_Error.None)
	defer delete(p1, context.allocator)
	testing.expect(t, !fb1)
	testing.expect(t, len(p1) <= SUN_PATH_MAX_LEN)
	testing.expect(t, strings.has_suffix(p1, "/.mimir/cache/e2e/daemon-default.sock"))

	// Deep workspace path (>103 bytes) transparently falls back to hashed runtime socket <= 103B.
	deep := "/tmp/very/deeply/nested/workspace/directory/structure/that/exceeds/one/hundred/and/three/bytes/easily"
	p2, fb2, err2 := resolve_socket_path(deep, "my-session", context.allocator)
	testing.expect_value(t, err2, Daemon_Error.None)
	defer delete(p2, context.allocator)
	testing.expect(t, fb2)
	testing.expect(t, len(p2) <= SUN_PATH_MAX_LEN)
	testing.expect(t, strings.contains(p2, "mimir-e2e-"))
	testing.expect(t, strings.has_suffix(p2, ".sock"))

	// Deterministic across calls for the same workspace + session.
	p3, fb3, err3 := resolve_socket_path(deep, "my-session", context.allocator)
	testing.expect_value(t, err3, Daemon_Error.None)
	defer delete(p3, context.allocator)
	testing.expect(t, fb3)
	testing.expect_value(t, p2, p3)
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

	fake_sock, _ := filepath.join({root, "stale.sock"}, context.allocator)
	defer delete(fake_sock, context.allocator)
	_ = os.make_directory_all(root, os.perm(0o700))
	_ = os.write_entire_file(fake_sock, transmute([]u8)string("x"))

	st := Daemon_State{
		pid             = 999999, // Dead PID
		pgid            = 999999,
		session_name    = "s1",
		sock_path       = fake_sock,
		token           = "0123456789abcdef0123456789abcdef",
		started_unix_ms = 123456789,
		idle_timeout_s  = 900,
	}
	testing.expect_value(t, state_write(state_path, &st, context.allocator), Daemon_Error.None)

	loaded, lerr := state_read(state_path, context.allocator)
	testing.expect_value(t, lerr, Daemon_Error.None)
	defer daemon_state_destroy(&loaded)
	testing.expect_value(t, loaded.pid, i32(999999))
	testing.expect_value(t, loaded.token, "0123456789abcdef0123456789abcdef")

	// Stale PID cleanup removes both state file and stale socket!
	cleaned := cleanup_stale_daemon(state_path, fake_sock, context.allocator)
	testing.expect(t, cleaned)
	testing.expect(t, !os.exists(state_path))
	testing.expect(t, !os.exists(fake_sock))
}

@(private = "file")
server_thread_proc :: proc(t: ^thread.Thread) {
	srv := (^Server)(t.data)
	server_run(srv)
}

@(test)
test_unix_ipc_auth_rejection_and_shutdown :: proc(t: ^testing.T) {
	tmp, _ := os.temp_directory(context.allocator)
	defer delete(tmp, context.allocator)
	ws, _ := filepath.join({tmp, "mimir-d-ipc"}, context.allocator)
	defer {
		_ = os.remove_all(ws)
		delete(ws, context.allocator)
	}
	_ = os.remove_all(ws)

	srv, serr := server_init(
		Server_Config{
			workspace_root = ws,
			session_name   = "ipc",
			idle_timeout_s = 30,
			ready_pipe_fd  = -1,
			lazy_browser   = true,
		},
		context.allocator,
	)
	testing.expect_value(t, serr, Daemon_Error.None)
	defer server_destroy(srv)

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

	// 3. Valid token succeeds on ping + status!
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
