package browser_proc

import "core:fmt"
import "core:net"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"

@(test)
test_stderr_ring_bounded_wraparound :: proc(t: ^testing.T) {
	ring: Stderr_Ring
	chunk := make([]u8, 10_000, context.allocator)
	defer delete(chunk)
	for i in 0 ..< len(chunk) {
		chunk[i] = 'A'
	}
	stderr_ring_write(&ring, chunk)
	for i in 0 ..< len(chunk) {
		chunk[i] = 'B'
	}
	stderr_ring_write(&ring, chunk)

	snap := stderr_ring_snapshot(&ring, context.allocator)
	defer delete(snap, context.allocator)
	testing.expect_value(t, len(snap), STDERR_RING_CAP)
	// First STDERR_RING_CAP - 10_000 bytes are 'A', last 10_000 bytes are 'B'.
	testing.expect_value(t, snap[0], u8('A'))
	testing.expect_value(t, snap[STDERR_RING_CAP - 10_000 - 1], u8('A'))
	testing.expect_value(t, snap[STDERR_RING_CAP - 10_000], u8('B'))
	testing.expect_value(t, snap[STDERR_RING_CAP - 1], u8('B'))
}

@(test)
test_devtools_ws_url_parser :: proc(t: ^testing.T) {
	sample := "[0101/000000:ERROR] noise\nDevTools listening on ws://127.0.0.1:41234/devtools/browser/abc-123-def\r\nmore"
	url, ok := parse_devtools_ws_url(sample)
	testing.expect(t, ok)
	testing.expect_value(t, url, "ws://127.0.0.1:41234/devtools/browser/abc-123-def")

	// Incomplete line without \r or \n MUST NOT match (A-P0-8 mid-line split protection)!
	_, partial := parse_devtools_ws_url("DevTools listening on ws://127.0.0.1:41234/devtools/browser/abc")
	testing.expect(t, !partial)

	// Non-loopback must be rejected.
	_, bad_host := parse_devtools_ws_url("DevTools listening on ws://10.0.0.5:9222/devtools/browser/abc\n")
	testing.expect(t, !bad_host)

	// Incomplete line without /devtools/browser/ must be rejected.
	_, bad_path := parse_devtools_ws_url("DevTools listening on ws://127.0.0.1:9222/other\n")
	testing.expect(t, !bad_path)

	// A-P0-5: pgid <= 1 and pid <= 1 with destructive signals MUST be refused.
	testing.expect(t, !signal_process_group(1, .Kill))
	testing.expect(t, !signal_process_group(0, .Term))
	testing.expect(t, !signal_pid(1, .Kill))
}

@(test)
test_discover_explicit_missing_emits_x9451 :: proc(t: ^testing.T) {
	res, err := discover_browser(
		Discover_Options{cli_browser = "/nonexistent/mimir-fake-chrome-bin"},
		context.allocator,
	)
	defer discover_result_destroy(&res)
	testing.expect_value(t, err, Proc_Error.Browser_Not_Found)
	testing.expect_value(t, res.error_code, DIAG_X_BROWSER_NOT_FOUND)
	testing.expect(t, strings.contains(res.error_msg, "X9451"))
	testing.expect(t, strings.contains(res.error_msg, "/nonexistent/mimir-fake-chrome-bin"))
}

@(test)
test_sandbox_mode_parsing_and_resolution :: proc(t: ^testing.T) {
	m1, ok1 := parse_sandbox_mode("auto")
	testing.expect(t, ok1)
	testing.expect_value(t, m1, Sandbox_Mode.Auto)

	m2, ok2 := parse_sandbox_mode("always")
	testing.expect(t, ok2)
	testing.expect_value(t, m2, Sandbox_Mode.Always)
	testing.expect_value(t, should_disable_sandbox(.Always, context.allocator), false)

	m3, ok3 := parse_sandbox_mode("never")
	testing.expect(t, ok3)
	testing.expect_value(t, m3, Sandbox_Mode.Never)
	testing.expect_value(t, should_disable_sandbox(.Never, context.allocator), true)

	_, ok_bad := parse_sandbox_mode("invalid")
	testing.expect(t, !ok_bad)
}

@(test)
test_spawn_exec_failure_and_pgid_zombie_reap :: proc(t: ^testing.T) {
	// 1. Exec failure must report .Exec_Failed cleanly via exec pipe (no zombie).
	_, bad_err := spawn_process(
		Spawn_Options{
			argv              = {"/nonexistent/binary-that-does-not-exist"},
			new_process_group = true,
			pdeathsig_kill    = true,
		},
		context.allocator,
	)
	testing.expect_value(t, bad_err, Proc_Error.Exec_Failed)

	// 2. Spawn `sleep 30` in its own PGID, verify alive, kill PGID, reap, verify gone.
	sleep_path, found := find_in_path("sleep", context.allocator)
	testing.expect(t, found)
	defer delete(sleep_path, context.allocator)

	child, err := spawn_process(
		Spawn_Options{
			argv                 = {sleep_path, "30"},
			merge_stdout_to_null = true,
			capture_stderr       = true,
			new_process_group    = true,
			pdeathsig_kill       = true,
		},
		context.allocator,
	)
	testing.expect_value(t, err, Proc_Error.None)
	testing.expect(t, child.pid > 0)
	testing.expect_value(t, child.pgid, child.pid)
	testing.expect(t, is_pid_alive(child.pid))

	terminate_child_pgid(&child, 500, context.allocator)
	close_fd(child.stderr_fd)
	testing.expect(t, !child.alive)
	testing.expect(t, !is_pid_alive(child.pid))
}

@(private = "file")
Probe_Server :: struct {
	listener: net.TCP_Socket,
	port:     int,
	statuses: [3]int,
	idx:      int,
	stop:     bool,
}

@(private = "file")
probe_server_proc :: proc(t: ^thread.Thread) {
	srv := (^Probe_Server)(t.data)
	for i in 0 ..< len(srv.statuses) {
		if sync.atomic_load_explicit(&srv.stop, .Acquire) {
			break
		}
		sock, _, err := net.accept_tcp(srv.listener)
		if err != nil {
			break
		}
		buf: [1024]u8
		_, _ = net.recv_tcp(sock, buf[:])
		code := srv.statuses[i]
		resp := fmt.aprintf(
			"HTTP/1.1 %d Status\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok",
			code,
			allocator = context.allocator,
		)
		_, _ = net.send_tcp(sock, transmute([]u8)resp)
		delete(resp, context.allocator)
		net.close(sock)
	}
}

@(test)
test_dev_server_probe_status_codes :: proc(t: ^testing.T) {
	sock, lerr := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	testing.expect(t, lerr == nil)
	ep, eperr := net.bound_endpoint(sock)
	testing.expect(t, eperr == nil)

	srv := Probe_Server{
		listener = sock,
		port     = ep.port,
		statuses = {500, 302, 200},
	}
	th := thread.create(probe_server_proc)
	th.data = &srv
	thread.start(th)
	defer {
		sync.atomic_store_explicit(&srv.stop, true, .Release)
		net.close(sock)
		thread.join(th)
		thread.destroy(th)
	}

	base_url := fmt.aprintf("http://localhost:%d", srv.port, allocator = context.allocator)
	defer delete(base_url, context.allocator)

	// 1. HTTP 500 (Vite cold boot error) MUST be rejected!
	ok1, code1 := probe_dev_server_ready(base_url, "/health", 2000, context.allocator)
	testing.expect(t, !ok1)
	testing.expect_value(t, code1, 500)

	// 2. HTTP 302 redirect MUST be accepted (200..399)!
	ok2, code2 := probe_dev_server_ready(base_url, "/health", 2000, context.allocator)
	testing.expect(t, ok2)
	testing.expect_value(t, code2, 302)

	// 3. HTTP 200 MUST be accepted!
	ok3, code3 := probe_dev_server_ready(base_url, "/health", 2000, context.allocator)
	testing.expect(t, ok3)
	testing.expect_value(t, code3, 200)
}

@(test)
test_stale_profile_sweep :: proc(t: ^testing.T) {
	tmp, terr := os.temp_directory(context.allocator)
	testing.expect(t, terr == nil)
	defer delete(tmp, context.allocator)

	root, jerr := filepath.join({tmp, "mimir-proc-sweep-test"}, context.allocator)
	testing.expect(t, jerr == .None)
	defer {
		_ = os.remove_all(root)
		delete(root, context.allocator)
	}
	_ = os.remove_all(root)
	testing.expect(t, os.make_directory_all(root, os.perm(0o700)) == nil)

	// Dead PID profile should be swept; current live PID profile should be kept.
	dead_dir, _ := filepath.join({root, "mimir-chrome-999999-deadbeef"}, context.allocator)
	defer delete(dead_dir, context.allocator)
	live_name := fmt.aprintf("mimir-chrome-%d-livefeed", os.get_pid(), allocator = context.allocator)
	defer delete(live_name, context.allocator)
	live_dir, _ := filepath.join({root, live_name}, context.allocator)
	defer delete(live_dir, context.allocator)

	testing.expect(t, os.make_directory_all(dead_dir, os.perm(0o700)) == nil)
	testing.expect(t, os.make_directory_all(live_dir, os.perm(0o700)) == nil)

	sweep_stale_profiles(root, context.allocator)
	testing.expect(t, !os.exists(dead_dir))
	testing.expect(t, os.exists(live_dir))
}
