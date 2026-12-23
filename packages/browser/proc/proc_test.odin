package browser_proc

import "core:fmt"
import "core:net"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import bws "mimir_browser:ws"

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
	statuses: []int,
	body:     string,
	stop:     bool,
}

@(private = "file")
probe_server_proc :: proc(t: ^thread.Thread) {
	srv := (^Probe_Server)(t.data)
	body := srv.body if len(srv.body) > 0 else "ok"
	for code in srv.statuses {
		if sync.atomic_load_explicit(&srv.stop, .Acquire) {
			break
		}
		sock, _, err := net.accept_tcp(srv.listener)
		if err != nil {
			break
		}
		buf: [1024]u8
		_, _ = net.recv_tcp(sock, buf[:])
		resp := fmt.aprintf(
			"HTTP/1.1 %d Status\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s",
			code,
			len(body),
			body,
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

	statuses := [5]int{500, 302, 200, 200, 200}
	srv := Probe_Server{
		listener = sock,
		port     = ep.port,
		statuses = statuses[:],
		body     = "<html>Mimir Ready</html>",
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

	// 1. HTTP 500 (Vite cold boot error) MUST be rejected without body_mismatch!
	ok1, code1, mm1 := probe_dev_server_ready(base_url, "/health", 2000, context.allocator)
	testing.expect(t, !ok1)
	testing.expect_value(t, code1, 500)
	testing.expect(t, !mm1)

	// 2. HTTP 302 redirect MUST be accepted (200..399)!
	ok2, code2, mm2 := probe_dev_server_ready(base_url, "/health", 2000, context.allocator)
	testing.expect(t, ok2)
	testing.expect_value(t, code2, 302)
	testing.expect(t, !mm2)

	// 3. HTTP 200 MUST be accepted!
	ok3, code3, mm3 := probe_dev_server_ready(base_url, "/health", 2000, context.allocator)
	testing.expect(t, ok3)
	testing.expect_value(t, code3, 200)
	testing.expect(t, !mm3)

	// 4. HTTP 200 with matching ready_contains MUST be accepted!
	ok4, code4, mm4 := probe_dev_server_ready(base_url, "/health", 2000, context.allocator, "Mimir Ready")
	testing.expect(t, ok4)
	testing.expect_value(t, code4, 200)
	testing.expect(t, !mm4)

	// 5. HTTP 200 with non-matching ready_contains MUST report body_mismatch = true!
	ok5, code5, mm5 := probe_dev_server_ready(base_url, "/health", 2000, context.allocator, "Other App")
	testing.expect(t, !ok5)
	testing.expect_value(t, code5, 200)
	testing.expect(t, mm5)
}

@(test)
test_extract_dev_server_url_banners_and_ipv6 :: proc(t: ^testing.T) {
	// 1. Vite ANSI-colored banner with Network IP before and after Local URL.
	vite_banner := "  \x1b[32mVITE v6.1.0\x1b[0m  ready in 142 ms\n" +
		"  \x1b[32m➜\x1b[0m  \x1b[1mNetwork:\x1b[0m http://192.168.1.50:41923/\n" +
		"  \x1b[32m➜\x1b[0m  \x1b[1mLocal:\x1b[0m   \x1b[36mhttp://localhost:\x1b[1m41923\x1b[0m\x1b[36m/\x1b[0m\n"
	url1, port1, ok1 := extract_dev_server_url(vite_banner, "", context.allocator)
	defer delete(url1, context.allocator)
	testing.expect(t, ok1)
	testing.expect_value(t, url1, "http://localhost:41923")
	testing.expect_value(t, port1, 41923)

	// 2. Astro banner with IPv4 loopback.
	astro_banner := " astro  v5.0.0 ready in 210 ms\n" +
		"┃ Local    http://127.0.0.1:4321/\n" +
		"┃ Network  http://10.0.0.1:4321/\n"
	url2, port2, ok2 := extract_dev_server_url(astro_banner, "", context.allocator)
	defer delete(url2, context.allocator)
	testing.expect(t, ok2)
	testing.expect_value(t, url2, "http://127.0.0.1:4321")
	testing.expect_value(t, port2, 4321)

	// 3. IPv6 loopback `[::1]`.
	url3, port3, ok3 := extract_dev_server_url("Server listening at http://[::1]:3000/\n", "", context.allocator)
	defer delete(url3, context.allocator)
	testing.expect(t, ok3)
	testing.expect_value(t, url3, "http://[::1]:3000")
	testing.expect_value(t, port3, 3000)

	// 4. HTTPS loopback + path + trailing punctuation stripping.
	url4, port4, ok4 := extract_dev_server_url("Ready (https://localhost:8443/app/).\n", "", context.allocator)
	defer delete(url4, context.allocator)
	testing.expect(t, ok4)
	testing.expect_value(t, url4, "https://localhost:8443")
	testing.expect_value(t, port4, 8443)

	// 5. JSON log line and bracket-wrapped IPv6 URL.
	url5, port5, ok5 := extract_dev_server_url(`{"msg":"ready","url":"http://127.0.0.1:5177/"}`, "", context.allocator)
	defer delete(url5, context.allocator)
	testing.expect(t, ok5)
	testing.expect_value(t, url5, "http://127.0.0.1:5177")
	testing.expect_value(t, port5, 5177)

	url6, port6, ok6 := extract_dev_server_url("Bound [http://[::1]:5178]", "", context.allocator)
	defer delete(url6, context.allocator)
	testing.expect(t, ok6)
	testing.expect_value(t, url6, "http://[::1]:5178")
	testing.expect_value(t, port6, 5178)

	// 6. Non-loopback-only URLs MUST be ignored.
	_, _, ok_net := extract_dev_server_url(
		"Network: http://192.168.1.5:5173/\nLAN: http://10.0.0.1:5173/\nPublic: https://example.com:443/\n",
		"",
		context.allocator,
	)
	testing.expect(t, !ok_net)

	// 7. Invalid/missing ports MUST be rejected.
	_, _, ok_p0 := extract_dev_server_url("http://127.0.0.1:0/\n", "", context.allocator)
	testing.expect(t, !ok_p0)
	_, _, ok_pbig := extract_dev_server_url("http://127.0.0.1:65536/\n", "", context.allocator)
	testing.expect(t, !ok_pbig)
	_, _, ok_noport := extract_dev_server_url("http://localhost/\n", "", context.allocator)
	testing.expect(t, !ok_noport)
}

@(test)
test_extract_dev_server_url_custom_pattern_and_ssrf :: proc(t: ^testing.T) {
	// 1. Custom pattern with capture group 1 (and ANSI escapes stripped before matching).
	raw := "starting...\n\x1b[33mREADY_URL=\x1b[1mhttp://127.0.0.1:45123/\x1b[0m\n"
	url1, port1, ok1 := extract_dev_server_url(
		raw,
		`READY_URL=(http://127\.0\.0\.1:\d+)`,
		context.allocator,
	)
	defer delete(url1, context.allocator)
	testing.expect(t, ok1)
	testing.expect_value(t, url1, "http://127.0.0.1:45123")
	testing.expect_value(t, port1, 45123)

	// 2. Custom pattern without capture group uses full match.
	url2, port2, ok2 := extract_dev_server_url(
		"bound to http://127.0.0.1:45124, ready\n",
		`http://127\.0\.0\.1:\d+`,
		context.allocator,
	)
	defer delete(url2, context.allocator)
	testing.expect(t, ok2)
	testing.expect_value(t, url2, "http://127.0.0.1:45124")
	testing.expect_value(t, port2, 45124)

	// 3. SSRF rejection: non-loopback host matched by custom pattern MUST be rejected!
	_, _, ok_ext := extract_dev_server_url(
		"READY_URL=http://example.com:8080\n",
		`READY_URL=(https?://\S+)`,
		context.allocator,
	)
	testing.expect(t, !ok_ext)

	_, _, ok_lan := extract_dev_server_url(
		"READY_URL=http://192.168.1.5:3000\n",
		`READY_URL=(https?://\S+)`,
		context.allocator,
	)
	testing.expect(t, !ok_lan)

	_, _, ok_userinfo := extract_dev_server_url(
		"READY_URL=http://localhost:80@evil.com/x\n",
		`READY_URL=(https?://\S+)`,
		context.allocator,
	)
	testing.expect(t, !ok_userinfo)

	_, _, ok_subdomain := extract_dev_server_url(
		"READY_URL=http://127.0.0.1:8080.evil.com\n",
		`READY_URL=(https?://\S+)`,
		context.allocator,
	)
	testing.expect(t, !ok_subdomain)

	_, _, ok_scheme := extract_dev_server_url(
		"READY_URL=ftp://127.0.0.1:21\n",
		`READY_URL=(\S+)`,
		context.allocator,
	)
	testing.expect(t, !ok_scheme)

	// 4. Invalid regex returns ok=false cleanly without leaking.
	_, _, ok_bad_re := extract_dev_server_url("http://127.0.0.1:8080\n", "[unclosed", context.allocator)
	testing.expect(t, !ok_bad_re)

	// 5. Rich regex features via mimir:regex + PikeVM: alternation, char classes, {n,m}, Unicode, anchors, lazy, (?i:...).
	url3, port3, ok3 := extract_dev_server_url(
		"  ➜  Local:   https://[::1]:8443/app\n",
		`➜\s+(?:Local|Ready):\s+(https?://(?:\[::1\]|127\.0\.0\.1|localhost):[0-9]{2,5})`,
		context.allocator,
	)
	defer delete(url3, context.allocator)
	testing.expect(t, ok3)
	testing.expect_value(t, url3, "https://[::1]:8443")
	testing.expect_value(t, port3, 8443)

	url4, port4, ok4 := extract_dev_server_url(
		"prefix READY: http://localhost:3100 suffix http://localhost:3200\n",
		`(?i:ready):\s+(http://localhost:\d+?)[\s,]`,
		context.allocator,
	)
	defer delete(url4, context.allocator)
	testing.expect(t, ok4)
	testing.expect_value(t, url4, "http://localhost:3100")
	testing.expect_value(t, port4, 3100)

	// Anchored pattern must not match when prefix text violates `^`.
	_, _, ok_anchor := extract_dev_server_url(
		"noise READY=http://127.0.0.1:4100\n",
		`^READY=(http://127\.0\.0\.1:\d+)$`,
		context.allocator,
	)
	testing.expect(t, !ok_anchor)

	url5, port5, ok5 := extract_dev_server_url(
		"READY=http://127.0.0.1:4100\n",
		`^READY=(http://127\.0\.0\.1:\d+)$`,
		context.allocator,
	)
	defer delete(url5, context.allocator)
	testing.expect(t, ok5)
	testing.expect_value(t, url5, "http://127.0.0.1:4100")
	testing.expect_value(t, port5, 4100)

	// ReDoS-safe linear-time execution on catastrophic backtracking pattern `(a+)+b`.
	_, _, ok_redos := extract_dev_server_url(
		"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa!",
		`(a+)+b`,
		context.allocator,
	)
	testing.expect(t, !ok_redos)
}

@(test)
test_reserve_ephemeral_loopback_port_and_merge_stdout :: proc(t: ^testing.T) {
	// Verify the reserved port was closed and can be bound immediately.
	// Retry briefly in case a parallel test grabs the same kernel ephemeral port in the tiny TOCTOU window.
	bound_ok := false
	for _ in 0 ..< 4 {
		port, err := reserve_ephemeral_loopback_port()
		testing.expect_value(t, err, Proc_Error.None)
		testing.expect(t, port > 0 && port <= 65535)
		sock, lerr := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = port})
		if lerr == nil {
			net.close(sock)
			bound_ok = true
			break
		}
	}
	testing.expect(t, bound_ok)

	// Verify `merge_stdout_to_stderr` combines both stdout and stderr into `child.stderr_fd`.
	py, py_found := find_in_path("python3", context.allocator)
	testing.expect(t, py_found)
	defer delete(py, context.allocator)

	child, serr := spawn_process(
		Spawn_Options{
			argv                   = {py, "-u", "-c", "import sys; sys.stdout.write('OUT_LINE\\n'); sys.stderr.write('ERR_LINE\\n')"},
			merge_stdout_to_stderr = true,
			capture_stderr         = true,
			new_process_group      = true,
			pdeathsig_kill         = true,
		},
		context.allocator,
	)
	testing.expect_value(t, serr, Proc_Error.None)
	defer {
		terminate_child_pgid(&child, 500, context.allocator)
		close_fd(child.stderr_fd)
	}

	b := strings.builder_make(0, 128, context.allocator)
	defer strings.builder_destroy(&b)
	buf: [256]u8 = ---
	for {
		n, eof, timed_out, rerr := poll_fd_read(child.stderr_fd, buf[:], 2000)
		if rerr || eof || timed_out {
			break
		}
		if n > 0 {
			strings.write_bytes(&b, buf[:n])
		}
	}
	_ = wait_timeout(&child, 2000)
	combined := strings.to_string(b)
	testing.expect(t, strings.contains(combined, "OUT_LINE"))
	testing.expect(t, strings.contains(combined, "ERR_LINE"))
}

@(test)
test_dev_server_port_template_parallel_isolation :: proc(t: ^testing.T) {
	py, py_found := find_in_path("python3", context.allocator)
	testing.expect(t, py_found)
	defer delete(py, context.allocator)

	server_script := `import os, sys, http.server
arg_p = int(sys.argv[1])
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = f"arg={arg_p} env={os.environ.get('MIMIR_E2E_PORT','')} tag={os.environ.get('MIMIR_TAG','')}".encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def log_message(self, *args):
        pass
srv = http.server.HTTPServer(("127.0.0.1", arg_p), H)
srv.serve_forever()
`

	// Start two parallel ephemeral `{port}` dev servers simultaneously.
	// Server 1 uses explicit `http://127.0.0.1:{port}`, `reuse_existing = true` (must be ignored!),
	// and passes a stale `MIMIR_E2E_PORT=99999` + custom `MIMIR_TAG=alpha` to verify non-duplication and preservation.
	ds1, detail1, err1 := dev_server_start(
		Dev_Server_Options{
			url                = "http://127.0.0.1:{port}",
			ready_path         = "/health",
			start_command      = {py, "-u", "-c", server_script, "{port}"},
			env                = {"MIMIR_TAG=alpha", "MIMIR_E2E_PORT=99999"},
			startup_timeout_ms = 5000,
			poll_interval_ms   = 25,
			reuse_existing     = true,
		},
		context.allocator,
	)
	defer delete(detail1, context.allocator)
	testing.expect_value(t, err1, Proc_Error.None)
	if err1 != .None {
		return
	}
	pid1 := ds1.child.pid

	// Server 2 uses `url = "auto"` with `{port}` in `start_command` -> derives `http://127.0.0.1:<port>`.
	ds2, detail2, err2 := dev_server_start(
		Dev_Server_Options{
			url                = "auto",
			ready_path         = "/",
			start_command      = {py, "-u", "-c", server_script, "{port}"},
			env                = {"MIMIR_TAG=beta"},
			startup_timeout_ms = 5000,
			poll_interval_ms   = 25,
			reuse_existing     = true,
		},
		context.allocator,
	)
	defer delete(detail2, context.allocator)
	if err2 != .None {
		dev_server_stop(ds1)
		testing.expect_value(t, err2, Proc_Error.None)
		return
	}
	pid2 := ds2.child.pid

	testing.expect(t, !ds1.reused && ds1.started)
	testing.expect(t, !ds2.reused && ds2.started)
	testing.expect(t, ds1.port > 0 && ds2.port > 0)
	testing.expect(t, ds1.port != ds2.port)

	expected_url1 := fmt.aprintf("http://127.0.0.1:%d", ds1.port, allocator = context.allocator)
	defer delete(expected_url1, context.allocator)
	expected_url2 := fmt.aprintf("http://127.0.0.1:%d", ds2.port, allocator = context.allocator)
	defer delete(expected_url2, context.allocator)
	testing.expect_value(t, ds1.url, expected_url1)
	testing.expect_value(t, ds2.url, expected_url2)

	// Verify both serve HTTP 200 with exact `MIMIR_E2E_PORT` and preserved caller env.
	resp1, rerr1 := bws.http_get(ds1.ready_url, 2000, context.allocator)
	testing.expect_value(t, rerr1, bws.WS_Error.None)
	if rerr1 == .None {
		defer bws.http_response_destroy(&resp1)
		expected_body1 := fmt.aprintf("arg=%d env=%d tag=alpha", ds1.port, ds1.port, allocator = context.allocator)
		defer delete(expected_body1, context.allocator)
		testing.expect_value(t, resp1.status_code, 200)
		testing.expect_value(t, string(resp1.body), expected_body1)
	}

	resp2, rerr2 := bws.http_get(ds2.ready_url, 2000, context.allocator)
	testing.expect_value(t, rerr2, bws.WS_Error.None)
	if rerr2 == .None {
		defer bws.http_response_destroy(&resp2)
		expected_body2 := fmt.aprintf("arg=%d env=%d tag=beta", ds2.port, ds2.port, allocator = context.allocator)
		defer delete(expected_body2, context.allocator)
		testing.expect_value(t, resp2.status_code, 200)
		testing.expect_value(t, string(resp2.body), expected_body2)
	}

	dev_server_stop(ds1)
	dev_server_stop(ds2)
	testing.expect(t, !is_pid_alive(pid1))
	testing.expect(t, !is_pid_alive(pid2))
}

@(test)
test_dev_server_auto_detect_stdout_ansi_url :: proc(t: ^testing.T) {
	py, py_found := find_in_path("python3", context.allocator)
	testing.expect(t, py_found)
	defer delete(py, context.allocator)

	server_script := `import http.server
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = b"<html>AUTO_OK</html>"
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def log_message(self, *args):
        pass
srv = http.server.HTTPServer(("127.0.0.1", 0), H)
bound_p = srv.server_address[1]
print(f"  \x1b[32m\u279c\x1b[0m  \x1b[1mNetwork:\x1b[0m http://192.168.1.99:{bound_p}/", flush=True)
print(f"  \x1b[32m\u279c\x1b[0m  \x1b[1mLocal:\x1b[0m   \x1b[36mhttp://127.0.0.1:\x1b[1m{bound_p}\x1b[0m\x1b[36m/\x1b[0m", flush=True)
srv.serve_forever()
`

	ds, detail, err := dev_server_start(
		Dev_Server_Options{
			url                = "auto",
			ready_path         = "/health",
			ready_contains     = "AUTO_OK",
			start_command      = {py, "-u", "-c", server_script},
			startup_timeout_ms = 5000,
			poll_interval_ms   = 25,
			reuse_existing     = true,
		},
		context.allocator,
	)
	defer delete(detail, context.allocator)
	testing.expect_value(t, err, Proc_Error.None)
	if err != .None {
		return
	}
	pid := ds.child.pid
	testing.expect(t, !ds.reused && ds.started)
	testing.expect(t, ds.port > 0 && ds.port <= 65535)

	expected_url := fmt.aprintf("http://127.0.0.1:%d", ds.port, allocator = context.allocator)
	defer delete(expected_url, context.allocator)
	expected_ready := fmt.aprintf("http://127.0.0.1:%d/health", ds.port, allocator = context.allocator)
	defer delete(expected_ready, context.allocator)
	testing.expect_value(t, ds.url, expected_url)
	testing.expect_value(t, ds.ready_url, expected_ready)

	dev_server_stop(ds)
	testing.expect(t, !is_pid_alive(pid))
}

@(test)
test_dev_server_ready_url_pattern_live :: proc(t: ^testing.T) {
	py, py_found := find_in_path("python3", context.allocator)
	testing.expect(t, py_found)
	defer delete(py, context.allocator)

	server_script := `import http.server
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = b"PATTERN_OK"
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def log_message(self, *args):
        pass
srv = http.server.HTTPServer(("127.0.0.1", 0), H)
bound_p = srv.server_address[1]
print("ignored decoy http://localhost:1/", flush=True)
print(f"READY_URL=http://127.0.0.1:{bound_p}/", flush=True)
srv.serve_forever()
`

	ds, detail, err := dev_server_start(
		Dev_Server_Options{
			url                = "",
			ready_path         = "/",
			ready_contains     = "PATTERN_OK",
			ready_url_pattern  = `READY_URL=(http://127\.0\.0\.1:\d+)`,
			start_command      = {py, "-u", "-c", server_script},
			startup_timeout_ms = 5000,
			poll_interval_ms   = 25,
		},
		context.allocator,
	)
	defer delete(detail, context.allocator)
	testing.expect_value(t, err, Proc_Error.None)
	if err != .None {
		return
	}
	pid := ds.child.pid
	testing.expect(t, ds.port > 1)
	testing.expect(t, strings.has_prefix(ds.url, "http://127.0.0.1:"))

	dev_server_stop(ds)
	testing.expect(t, !is_pid_alive(pid))
}

@(test)
test_dev_server_safe_reuse_ready_contains :: proc(t: ^testing.T) {
	sock, lerr := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	testing.expect(t, lerr == nil)
	ep, eperr := net.bound_endpoint(sock)
	testing.expect(t, eperr == nil)

	// Serve 3 requests: (1) reuse match, (2) verify still alive after stop, (3) reuse mismatch fail-closed.
	statuses := [3]int{200, 200, 200}
	srv := Probe_Server{
		listener = sock,
		port     = ep.port,
		statuses = statuses[:],
		body     = "<html><title>Mimir Target App</title></html>",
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

	base_url := fmt.aprintf("http://127.0.0.1:%d", srv.port, allocator = context.allocator)
	defer delete(base_url, context.allocator)

	// 1. Matching `ready_contains` reuses the existing server safely.
	ds_ok, detail_ok, err_ok := dev_server_start(
		Dev_Server_Options{
			url            = base_url,
			ready_path     = "/",
			ready_contains = "Mimir Target App",
			reuse_existing = true,
		},
		context.allocator,
	)
	defer delete(detail_ok, context.allocator)
	testing.expect_value(t, err_ok, Proc_Error.None)
	if err_ok == .None {
		testing.expect(t, ds_ok.reused)
		testing.expect(t, !ds_ok.started)
		testing.expect_value(t, ds_ok.port, srv.port)
		testing.expect_value(t, ds_ok.child.stderr_fd, i32(-1))
		dev_server_stop(ds_ok)
	}

	// Verify stopping a reused handle left the server alive.
	still_up, code_up, _ := probe_dev_server_ready(base_url, "/", 2000, context.allocator, "Mimir Target App")
	testing.expect(t, still_up)
	testing.expect_value(t, code_up, 200)

	// 2. Non-matching `ready_contains` MUST FAIL CLOSED with descriptive error instead of reusing wrong app!
	ds_bad, detail_bad, err_bad := dev_server_start(
		Dev_Server_Options{
			url            = base_url,
			ready_path     = "/",
			ready_contains = "Completely Different App",
			reuse_existing = true,
		},
		context.allocator,
	)
	defer delete(detail_bad, context.allocator)
	testing.expect(t, ds_bad == nil)
	testing.expect_value(t, err_bad, Proc_Error.Dev_Server_Not_Ready)
	testing.expect(t, strings.contains(detail_bad, "HTTP 200"))
	testing.expect(t, strings.contains(detail_bad, "ready_contains"))
	testing.expect(t, strings.contains(detail_bad, "refusing to test wrong app"))
	testing.expect(t, strings.contains(detail_bad, "(use '{port}' or url='auto' for isolated E2E ports)"))
	testing.expect(t, !strings.contains(detail_bad, "%!"))
}

@(test)
test_dev_server_invalid_args_and_premature_exit :: proc(t: ^testing.T) {
	// 1. Auto/empty/{port} URL without `start_command` MUST fail immediately with `.Invalid_Args`.
	_, d1, e1 := dev_server_start(Dev_Server_Options{url = "auto"}, context.allocator)
	defer delete(d1, context.allocator)
	testing.expect_value(t, e1, Proc_Error.Invalid_Args)

	_, d2, e2 := dev_server_start(Dev_Server_Options{url = ""}, context.allocator)
	defer delete(d2, context.allocator)
	testing.expect_value(t, e2, Proc_Error.Invalid_Args)

	_, d3, e3 := dev_server_start(Dev_Server_Options{url = "http://127.0.0.1:{port}"}, context.allocator)
	defer delete(d3, context.allocator)
	testing.expect_value(t, e3, Proc_Error.Invalid_Args)

	py, py_found := find_in_path("python3", context.allocator)
	testing.expect(t, py_found)
	defer delete(py, context.allocator)

	// 2. Invalid regex in `ready_url_pattern` fails fast with `.Invalid_Args`.
	_, d4, e4 := dev_server_start(
		Dev_Server_Options{
			url               = "auto",
			ready_url_pattern = "[unclosed",
			start_command     = {py, "-c", "pass"},
		},
		context.allocator,
	)
	defer delete(d4, context.allocator)
	testing.expect_value(t, e4, Proc_Error.Invalid_Args)
	testing.expect(t, len(d4) > 0)

	// 3. Premature exit captures BOTH stdout and stderr in `detail_err` and cleans up cleanly.
	ds_crash, d5, e5 := dev_server_start(
		Dev_Server_Options{
			url                = "auto",
			start_command      = {py, "-u", "-c", "import sys; print('STDOUT_CRASH_INFO'); sys.stderr.write('STDERR_CRASH_INFO\\n'); sys.exit(2)"},
			startup_timeout_ms = 5000,
			poll_interval_ms   = 25,
		},
		context.allocator,
	)
	defer delete(d5, context.allocator)
	testing.expect(t, ds_crash == nil)
	testing.expect_value(t, e5, Proc_Error.Premature_Exit)
	testing.expect(t, strings.contains(d5, "STDOUT_CRASH_INFO"))
	testing.expect(t, strings.contains(d5, "STDERR_CRASH_INFO"))

	// 4. Spawned server whose response never matches `ready_contains` times out with clear diagnostic and terminates child.
	wrong_body_script := `import http.server
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = b"WRONG_BODY"
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def log_message(self, *args):
        pass
srv = http.server.HTTPServer(("127.0.0.1", 0), H)
print(f"http://127.0.0.1:{srv.server_address[1]}/", flush=True)
srv.serve_forever()
`
	ds_mm, d6, e6 := dev_server_start(
		Dev_Server_Options{
			url                = "auto",
			ready_contains     = "EXPECTED_MARKER",
			start_command      = {py, "-u", "-c", wrong_body_script},
			startup_timeout_ms = 400,
			poll_interval_ms   = 50,
		},
		context.allocator,
	)
	defer delete(d6, context.allocator)
	testing.expect(t, ds_mm == nil)
	testing.expect_value(t, e6, Proc_Error.Dev_Server_Not_Ready)
	testing.expect(t, strings.contains(d6, "ready_contains"))
	testing.expect(t, strings.contains(d6, "HTTP 200"))

	// 7. `{port}` in `start_command` while `url` still has the template default `"http://127.0.0.1:5173"`
	//    MUST automatically resolve to `http://127.0.0.1:<ephemeral_port>` (not probe port 5173!).
	port_script := "import sys, os, http.server, socketserver\n" +
		"p = int(sys.argv[1])\n" +
		"class H(http.server.BaseHTTPRequestHandler):\n" +
		"  def do_GET(self):\n" +
		"    b = ('EPHEM:' + os.environ.get('MIMIR_E2E_PORT', '')).encode()\n" +
		"    self.send_response(200); self.send_header('Content-Length', str(len(b))); self.end_headers(); self.wfile.write(b)\n" +
		"  def log_message(self, *a): pass\n" +
		"socketserver.TCPServer.allow_reuse_address = True\n" +
		"socketserver.TCPServer(('127.0.0.1', p), H).serve_forever()\n"
	ds_def, d7, e7 := dev_server_start(
		Dev_Server_Options{
			url                = "http://127.0.0.1:5173",
			ready_contains     = "EPHEM:",
			start_command      = {py, "-u", "-c", port_script, "{port}"},
			startup_timeout_ms = 5000,
			poll_interval_ms   = 50,
			reuse_existing     = true, // Must STILL be ignored because `{port}` guarantees isolation!
		},
		context.allocator,
	)
	defer delete(d7, context.allocator)
	testing.expectf(t, e7 == .None && ds_def != nil, "expected ephemeral port override of default url, got err=%v detail=%q", e7, d7)
	if ds_def != nil {
		testing.expect(t, !ds_def.reused && ds_def.started)
		testing.expect(t, ds_def.port > 0 && ds_def.port != 5173)
		expected_u := fmt.aprintf("http://127.0.0.1:%d", ds_def.port, allocator = context.allocator)
		defer delete(expected_u, context.allocator)
		testing.expect_value(t, ds_def.url, expected_u)
		dev_server_stop(ds_def)
	}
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

@(test)
test_url_regex_hardening_dos_charclass_iterative_zero_quant :: proc(t: ^testing.T) {
	// 1. P0-1: Nested empty quantifier compile-time DoS completes cleanly in < 5ms (< 50ms under ASan).
	compile_limit := 50 * time.Millisecond when (.Address in ODIN_SANITIZER_FLAGS) else 5 * time.Millisecond
	{
		start := time.tick_now()
		re, ok := url_regex_compile("((((((?:){256}){256}){256}){256}){256}){256}", context.allocator)
		elapsed := time.tick_since(start)
		if ok {
			url_regex_destroy(&re)
		}
		testing.expectf(
			t,
			elapsed < compile_limit,
			"nested empty quantifier compile took %v (expected < %v)",
			elapsed,
			compile_limit,
		)
	}
	{
		start := time.tick_now()
		re, ok := url_regex_compile("(?:(?:(?:(?:(?:){256}){256}){256}){256}){256}", context.allocator)
		elapsed := time.tick_since(start)
		if ok {
			url_regex_destroy(&re)
		}
		testing.expectf(
			t,
			elapsed < compile_limit,
			"non-capturing nested empty quantifier compile took %v (expected < %v)",
			elapsed,
			compile_limit,
		)
	}
	{
		// Pattern exceeding compile-step / instruction budget must reject cleanly in < 5ms (< 50ms under ASan).
		start := time.tick_now()
		re, ok := url_regex_compile("((a?){256}){256}", context.allocator)
		elapsed := time.tick_since(start)
		if ok {
			url_regex_destroy(&re)
		}
		testing.expect(t, !ok)
		testing.expectf(
			t,
			elapsed < compile_limit,
			"over-budget regex compile took %v (expected < %v)",
			elapsed,
			compile_limit,
		)
	}

	// 2. P1-4: Case-insensitive character class ranges spanning ASCII uppercase + punctuation (`[A-_]`, `[A-z]`).
	{
		re, ok := url_regex_compile(`^(?i:[A-_]+)$`, context.allocator)
		testing.expect(t, ok)
		defer url_regex_destroy(&re)
		sc, sc_ok := pike_scratch_init(&re, context.allocator)
		testing.expect(t, sc_ok)
		defer pike_scratch_destroy(&sc)

		_, m_upper := url_regex_match_line(&re, &sc, "AZ")
		_, m_lower := url_regex_match_line(&re, &sc, "az")
		_, m_punct := url_regex_match_line(&re, &sc, "_[]^")
		_, m_mixed := url_regex_match_line(&re, &sc, "aZ_[]")
		_, m_backtick := url_regex_match_line(&re, &sc, "`")
		_, m_digit := url_regex_match_line(&re, &sc, "0")
		testing.expect(t, m_upper)
		testing.expect(t, m_lower)
		testing.expect(t, m_punct)
		testing.expect(t, m_mixed)
		testing.expect(t, !m_backtick)
		testing.expect(t, !m_digit)
	}
	{
		re, ok := url_regex_compile(`^(?i:[A-z]+)$`, context.allocator)
		testing.expect(t, ok)
		defer url_regex_destroy(&re)
		sc, sc_ok := pike_scratch_init(&re, context.allocator)
		testing.expect(t, sc_ok)
		defer pike_scratch_destroy(&sc)

		_, m_ok := url_regex_match_line(&re, &sc, "AaZz_[]")
		_, m_bad := url_regex_match_line(&re, &sc, "0@")
		testing.expect(t, m_ok)
		testing.expect(t, !m_bad)
	}
	{
		re, ok := url_regex_compile(`^(?i:[^A-_]+)$`, context.allocator)
		testing.expect(t, ok)
		defer url_regex_destroy(&re)
		sc, sc_ok := pike_scratch_init(&re, context.allocator)
		testing.expect(t, sc_ok)
		defer pike_scratch_destroy(&sc)

		_, m_excluded_lower := url_regex_match_line(&re, &sc, "a")
		_, m_excluded_under := url_regex_match_line(&re, &sc, "_")
		_, m_allowed := url_regex_match_line(&re, &sc, "012`")
		testing.expect(t, !m_excluded_lower)
		testing.expect(t, !m_excluded_under)
		testing.expect(t, m_allowed)
	}
	{
		// Case-sensitive `[A-_]` must NOT match lowercase letters.
		re, ok := url_regex_compile(`^[A-_]+$`, context.allocator)
		testing.expect(t, ok)
		defer url_regex_destroy(&re)
		sc, sc_ok := pike_scratch_init(&re, context.allocator)
		testing.expect(t, sc_ok)
		defer pike_scratch_destroy(&sc)

		_, m_upper := url_regex_match_line(&re, &sc, "A_")
		_, m_lower := url_regex_match_line(&re, &sc, "a")
		testing.expect(t, m_upper)
		testing.expect(t, !m_lower)
	}

	// 3. P2-5: Deep Split/Save chain executes iteratively without stack overflow.
	{
		// 7 * 256 = 1792 chained Split instructions (~3595 total insts) in one epsilon-closure wave.
		pattern := "a{0,256}a{0,256}a{0,256}a{0,256}a{0,256}a{0,256}a{0,256}(b)"
		re, ok := url_regex_compile(pattern, context.allocator)
		testing.expect(t, ok)
		defer url_regex_destroy(&re)
		sc, sc_ok := pike_scratch_init(&re, context.allocator)
		testing.expect(t, sc_ok)
		defer pike_scratch_destroy(&sc)

		got, matched := url_regex_match_line(&re, &sc, "xxb")
		testing.expect(t, matched)
		testing.expect_value(t, got, "b")
	}

	// 4. P2-6: `{0}` skipped body advances `next_group` so `(bar)` is numbered group 2 (not group 1).
	{
		re, ok := url_regex_compile(`prefix(foo){0}(bar)`, context.allocator)
		testing.expect(t, ok)
		defer url_regex_destroy(&re)
		sc, sc_ok := pike_scratch_init(&re, context.allocator)
		testing.expect(t, sc_ok)
		defer pike_scratch_destroy(&sc)

		// Group 1 `(foo)` was skipped, `(bar)` is group 2 -> must return full match `"prefixbar"`, NOT `"bar"`.
		got, matched := url_regex_match_line(&re, &sc, "prefixbar")
		testing.expect(t, matched)
		testing.expect_value(t, got, "prefixbar")
	}
	{
		re, ok := url_regex_compile(`X(?:(a)(b)){0}(c)`, context.allocator)
		testing.expect(t, ok)
		defer url_regex_destroy(&re)
		sc, sc_ok := pike_scratch_init(&re, context.allocator)
		testing.expect(t, sc_ok)
		defer pike_scratch_destroy(&sc)

		got, matched := url_regex_match_line(&re, &sc, "Xc")
		testing.expect(t, matched)
		testing.expect_value(t, got, "Xc")
	}
	{
		re, ok := url_regex_compile(`X((foo){0}(bar))`, context.allocator)
		testing.expect(t, ok)
		defer url_regex_destroy(&re)
		sc, sc_ok := pike_scratch_init(&re, context.allocator)
		testing.expect(t, sc_ok)
		defer pike_scratch_destroy(&sc)

		// Outer `(...)` IS group 1 -> must capture `"bar"`.
		got, matched := url_regex_match_line(&re, &sc, "Xbar")
		testing.expect(t, matched)
		testing.expect_value(t, got, "bar")
	}
}

@(test)
test_extract_dev_server_url_osc_case_brackets_and_multi_match :: proc(t: ^testing.T) {
	// 1. ANSI OSC 8 clickable links terminated with BEL (\x07) and ST (\x1b\\).
	u_bel, p_bel, ok_bel := extract_dev_server_url(
		"  Local: \x1b]8;;http://127.0.0.1:5173/\x07http://127.0.0.1:5173/\x1b]8;;\x07\n",
		"",
		context.allocator,
	)
	defer delete(u_bel, context.allocator)
	testing.expect(t, ok_bel)
	testing.expect_value(t, u_bel, "http://127.0.0.1:5173")
	testing.expect_value(t, p_bel, 5173)

	u_st, p_st, ok_st := extract_dev_server_url(
		"  Local: \x1b]8;;http://localhost:5174/\x1b\\http://localhost:5174/\x1b]8;;\x1b\\\n",
		"",
		context.allocator,
	)
	defer delete(u_st, context.allocator)
	testing.expect(t, ok_st)
	testing.expect_value(t, u_st, "http://localhost:5174")
	testing.expect_value(t, p_st, 5174)

	// Unterminated OSC on line 1 must not swallow URL on line 2.
	u_unterm, p_unterm, ok_unterm := extract_dev_server_url(
		"\x1b]0;broken title\nLocal: http://127.0.0.1:5175/\n",
		"",
		context.allocator,
	)
	defer delete(u_unterm, context.allocator)
	testing.expect(t, ok_unterm)
	testing.expect_value(t, u_unterm, "http://127.0.0.1:5175")
	testing.expect_value(t, p_unterm, 5175)

	// 2. Case-insensitive scheme canonicalization (`HTTP://`, `HtTpS://`).
	u_ci1, p_ci1, ok_ci1 := extract_dev_server_url("Server: HTTP://LOCALHOST:5176/\n", "", context.allocator)
	defer delete(u_ci1, context.allocator)
	testing.expect(t, ok_ci1)
	testing.expect_value(t, u_ci1, "http://localhost:5176")
	testing.expect_value(t, p_ci1, 5176)

	u_ci2, p_ci2, ok_ci2 := extract_dev_server_url("Server: HtTpS://127.0.0.1:8443/\n", "", context.allocator)
	defer delete(u_ci2, context.allocator)
	testing.expect(t, ok_ci2)
	testing.expect_value(t, u_ci2, "https://127.0.0.1:8443")
	testing.expect_value(t, p_ci2, 8443)

	// 3. Bracket-adjacent URLs `[http://127.0.0.1:5173][ready]` and `[http://[::1]:5178][ready]`.
	u_br1, p_br1, ok_br1 := extract_dev_server_url("[http://127.0.0.1:5173][ready]\n", "", context.allocator)
	defer delete(u_br1, context.allocator)
	testing.expect(t, ok_br1)
	testing.expect_value(t, u_br1, "http://127.0.0.1:5173")
	testing.expect_value(t, p_br1, 5173)

	u_br2, p_br2, ok_br2 := extract_dev_server_url("[http://[::1]:5178][ready]\n", "", context.allocator)
	defer delete(u_br2, context.allocator)
	testing.expect(t, ok_br2)
	testing.expect_value(t, u_br2, "http://[::1]:5178")
	testing.expect_value(t, p_br2, 5178)

	u_br3, p_br3, ok_br3 := extract_dev_server_url("[HTTP://127.0.0.1:5179][ok]\n", "", context.allocator)
	defer delete(u_br3, context.allocator)
	testing.expect(t, ok_br3)
	testing.expect_value(t, u_br3, "http://127.0.0.1:5179")
	testing.expect_value(t, p_br3, 5179)

	// 4. Custom pattern advances past SSRF-rejected first match on the same line.
	same_line := "Network: http://192.168.1.5:5173 | Local: http://127.0.0.1:5173\n"
	u_adv1, p_adv1, ok_adv1 := extract_dev_server_url(same_line, `https?://\S+`, context.allocator)
	defer delete(u_adv1, context.allocator)
	testing.expect(t, ok_adv1)
	testing.expect_value(t, u_adv1, "http://127.0.0.1:5173")
	testing.expect_value(t, p_adv1, 5173)

	u_adv2, p_adv2, ok_adv2 := extract_dev_server_url(
		same_line,
		`(?:Network|Local):\s+(https?://\S+)`,
		context.allocator,
	)
	defer delete(u_adv2, context.allocator)
	testing.expect(t, ok_adv2)
	testing.expect_value(t, u_adv2, "http://127.0.0.1:5173")
	testing.expect_value(t, p_adv2, 5173)

	// Anchored `^` custom pattern must NOT falsely match mid-line after advancing past a rejected match.
	_, _, ok_anchor_adv := extract_dev_server_url(
		"Network: http://192.168.1.5:5173 | Network: http://127.0.0.1:5173\n",
		`^Network:\s+(https?://\S+)`,
		context.allocator,
	)
	testing.expect(t, !ok_anchor_adv)
}

@(test)
test_dev_server_https_fail_fast :: proc(t: ^testing.T) {
	expected_detail :: "HTTPS readiness probe is not supported for local E2E dev servers; use http://"

	// 1. Static https:// URL fails fast without spawning or hanging 30s.
	{
		start := time.tick_now()
		ds, detail, err := dev_server_start(
			Dev_Server_Options{
				url                = "https://127.0.0.1:8443",
				startup_timeout_ms = 30_000,
			},
			context.allocator,
		)
		elapsed := time.tick_since(start)
		defer delete(detail, context.allocator)
		testing.expect(t, ds == nil)
		testing.expect_value(t, err, Proc_Error.Invalid_Args)
		testing.expect_value(t, detail, expected_detail)
		testing.expect(t, elapsed < 500 * time.Millisecond)
	}

	// 2. Case-insensitive HTTPS:// static URL also fails fast.
	{
		ds, detail, err := dev_server_start(
			Dev_Server_Options{
				url                = "HTTPS://localhost:8443",
				startup_timeout_ms = 30_000,
			},
			context.allocator,
		)
		defer delete(detail, context.allocator)
		testing.expect(t, ds == nil)
		testing.expect_value(t, err, Proc_Error.Invalid_Args)
		testing.expect_value(t, detail, expected_detail)
	}

	py, py_found := find_in_path("python3", context.allocator)
	testing.expect(t, py_found)
	defer delete(py, context.allocator)

	// 3. `{port}` template with https:// fails fast without spawning.
	{
		start := time.tick_now()
		ds, detail, err := dev_server_start(
			Dev_Server_Options{
				url                = "https://127.0.0.1:{port}",
				start_command      = {py, "-c", "import time; time.sleep(30)"},
				startup_timeout_ms = 30_000,
			},
			context.allocator,
		)
		elapsed := time.tick_since(start)
		defer delete(detail, context.allocator)
		testing.expect(t, ds == nil)
		testing.expect_value(t, err, Proc_Error.Invalid_Args)
		testing.expect_value(t, detail, expected_detail)
		testing.expect(t, elapsed < 500 * time.Millisecond)
	}

	// 4. Auto-detect server printing `https://127.0.0.1:8443/` fails fast cleanly instead of spinning 30s.
	{
		start := time.tick_now()
		ds, detail, err := dev_server_start(
			Dev_Server_Options{
				url                = "auto",
				start_command      = {py, "-u", "-c", "import time; print('Local: https://127.0.0.1:8443/', flush=True); time.sleep(30)"},
				startup_timeout_ms = 30_000,
				poll_interval_ms   = 50,
			},
			context.allocator,
		)
		elapsed := time.tick_since(start)
		defer delete(detail, context.allocator)
		testing.expect(t, ds == nil)
		testing.expect_value(t, err, Proc_Error.Invalid_Args)
		testing.expect_value(t, detail, expected_detail)
		testing.expectf(t, elapsed < 3 * time.Second, "https auto-detect fail-fast took %v", elapsed)
	}
}

@(test)
test_dev_server_auto_detect_noisy_logs_and_no_newline :: proc(t: ^testing.T) {
	py, py_found := find_in_path("python3", context.allocator)
	testing.expect(t, py_found)
	defer delete(py, context.allocator)

	// 1. P0-2: Server prints `Local: http://127.0.0.1:<port>/\n` followed IMMEDIATELY by 64 KiB of junk logs.
	//    Must NEVER evict the URL from the 16 KiB Stderr_Ring and must detect + probe cleanly!
	noisy_script := `import sys, http.server
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = b"NOISY_OK"
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def log_message(self, *args):
        pass
srv = http.server.HTTPServer(("127.0.0.1", 0), H)
bound_p = srv.server_address[1]
junk = ("JUNK_LOG_LINE_" + ("x" * 112) + "\n") * 520
sys.stdout.write(f"Local: http://127.0.0.1:{bound_p}/\n" + junk)
sys.stdout.flush()
srv.serve_forever()
`
	ds1, d1, e1 := dev_server_start(
		Dev_Server_Options{
			url                = "auto",
			ready_path         = "/",
			ready_contains     = "NOISY_OK",
			start_command      = {py, "-u", "-c", noisy_script},
			startup_timeout_ms = 5000,
			poll_interval_ms   = 25,
		},
		context.allocator,
	)
	defer delete(d1, context.allocator)
	testing.expectf(t, e1 == .None && ds1 != nil, "noisy-log auto-detect failed: err=%v detail=%q", e1, d1)
	if ds1 != nil {
		pid1 := ds1.child.pid
		testing.expect(t, ds1.port > 0 && ds1.port <= 65535)
		dev_server_stop(ds1)
		testing.expect(t, !is_pid_alive(pid1))
	}

	// 2. Server flushes URL without trailing newline (and splits port across two writes with a short gap)
	//    -> must wait for >= 250ms read-idle window and detect the complete untruncated port!
	split_no_nl_script := `import sys, time, http.server
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = b"IDLE_OK"
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def log_message(self, *args):
        pass
srv = http.server.HTTPServer(("127.0.0.1", 0), H)
p_str = str(srv.server_address[1])
mid = max(1, len(p_str) // 2)
sys.stdout.write("Local: http://127.0.0.1:" + p_str[:mid])
sys.stdout.flush()
time.sleep(0.06)
sys.stdout.write(p_str[mid:])
sys.stdout.flush()
srv.serve_forever()
`
	ds2, d2, e2 := dev_server_start(
		Dev_Server_Options{
			url                = "auto",
			ready_path         = "/",
			ready_contains     = "IDLE_OK",
			start_command      = {py, "-u", "-c", split_no_nl_script},
			startup_timeout_ms = 5000,
			poll_interval_ms   = 25,
		},
		context.allocator,
	)
	defer delete(d2, context.allocator)
	testing.expectf(t, e2 == .None && ds2 != nil, "no-newline split-port auto-detect failed: err=%v detail=%q", e2, d2)
	if ds2 != nil {
		pid2 := ds2.child.pid
		testing.expect(t, ds2.port > 0 && ds2.port <= 65535)
		dev_server_stop(ds2)
		testing.expect(t, !is_pid_alive(pid2))
	}
}

@(test)
test_chrome_args_validation_and_argv_construction :: proc(t: ^testing.T) {
	alloc := context.allocator

	// 1. validate_chrome_arg accepts valid flags and rejects empty/positional/reserved flags.
	valid_flags := [?]string{
		"--use-gl=angle",
		"--use-angle=swiftshader",
		"--enable-unsafe-swiftshader",
		"--lang=de-DE",
		"--disable-features=CustomFeature",
		"-v",
		"--disable-gpu",
	}
	for f in valid_flags {
		reason, ok := validate_chrome_arg(f)
		testing.expectf(t, ok, "expected %q to be valid, got error: %s", f, reason)
	}

	invalid_flags := [?]string{
		"",
		"   ",
		" --use-gl=angle",
		"https://example.com",
		"-",
		"--",
		"-=x",
		"--=x",
		"--use-gl angle",
		"--foo\n--bar",
		"--foo\x00bar",
		"--remote-debugging-port=9222",
		"--remote-debugging-port",
		"-REMOTE-DEBUGGING-PORT=0",
		"--remote-debugging-pipe",
		"--remote-debugging-address=0.0.0.0",
		"--remote-debugging-address",
		"--user-data-dir=/tmp/hijack",
		"--user-data-dir",
		"-user-data-dir=/tmp",
		"--headless=new",
		"--headless",
		"-HEADLESS=old",
	}
	for f in invalid_flags {
		reason, ok := validate_chrome_arg(f)
		testing.expectf(t, !ok && len(reason) > 0, "expected %q to be rejected with reason", f)
	}

	count_flag :: proc(argv: []string, target: string) -> int {
		n := 0
		for a in argv {
			if a == target {
				n += 1
			}
		}
		return n
	}

	// 2. Default build_chrome_argv includes --disable-gpu.
	{
		argv, detail, err := build_chrome_argv(
			"/usr/bin/chrome",
			"/tmp/prof",
			Chrome_Options{sandbox = .Always},
			alloc,
		)
		defer destroy_chrome_argv(argv, alloc)
		defer delete(detail, alloc)
		testing.expect_value(t, err, Proc_Error.None)
		testing.expect_value(t, count_flag(argv, "--disable-gpu"), 1)
		testing.expect_value(t, count_flag(argv, "--headless=new"), 1)
		testing.expect_value(t, count_flag(argv, "--remote-debugging-port=0"), 1)
		testing.expect_value(t, count_flag(argv, "--remote-debugging-address=127.0.0.1"), 1)
	}

	// 3. Non-GPU extra_args keeps --disable-gpu and appends user flag directly to argv.
	{
		extra := [?]string{"--lang=de-DE"}
		argv, detail, err := build_chrome_argv(
			"/usr/bin/chrome",
			"/tmp/prof",
			Chrome_Options{sandbox = .Always, extra_args = extra[:]},
			alloc,
		)
		defer destroy_chrome_argv(argv, alloc)
		defer delete(detail, alloc)
		testing.expect_value(t, err, Proc_Error.None)
		testing.expect_value(t, count_flag(argv, "--disable-gpu"), 1)
		testing.expect_value(t, count_flag(argv, "--lang=de-DE"), 1)
	}

	// 4. WebGL/SwiftShader flags omit default --disable-gpu and preserve all 3 flags in order.
	{
		extra := [?]string{"--use-gl=angle", "--use-angle=swiftshader", "--enable-unsafe-swiftshader"}
		argv, detail, err := build_chrome_argv(
			"/usr/bin/chrome",
			"/tmp/prof",
			Chrome_Options{sandbox = .Always, extra_args = extra[:]},
			alloc,
		)
		defer destroy_chrome_argv(argv, alloc)
		defer delete(detail, alloc)
		testing.expect_value(t, err, Proc_Error.None)
		testing.expect_value(t, count_flag(argv, "--disable-gpu"), 0)
		testing.expect_value(t, count_flag(argv, "--use-gl=angle"), 1)
		testing.expect_value(t, count_flag(argv, "--use-angle=swiftshader"), 1)
		testing.expect_value(t, count_flag(argv, "--enable-unsafe-swiftshader"), 1)
	}

	// 5. Explicit user --disable-gpu is NOT duplicated, and --disable-features merges cleanly.
	{
		extra := [?]string{"--disable-gpu", "--disable-features=CustomFeature", "--use-gl=angle"}
		argv, detail, err := build_chrome_argv(
			"/usr/bin/chrome",
			"/tmp/prof",
			Chrome_Options{sandbox = .Always, extra_args = extra[:]},
			alloc,
		)
		defer destroy_chrome_argv(argv, alloc)
		defer delete(detail, alloc)
		testing.expect_value(t, err, Proc_Error.None)
		testing.expect_value(t, count_flag(argv, "--disable-gpu"), 1)
		testing.expect_value(t, count_flag(argv, "--use-gl=angle"), 1)
		merged_found := false
		for a in argv {
			if strings.has_prefix(a, "--disable-features=") &&
			   strings.contains(a, "BackForwardCache") &&
			   strings.contains(a, "CustomFeature") {
				merged_found = true
			}
		}
		testing.expect(t, merged_found, "--disable-features must merge built-in and user flags")
	}

	// 6. Programmatic chrome_launch rejects reserved/invalid extra_args fail-fast with .Invalid_Args.
	{
		bad_extra := [?]string{"--remote-debugging-port=9222"}
		cp, detail, err := chrome_launch(
			Chrome_Options{
				browser_path = "/nonexistent/not-even-probed",
				extra_args   = bad_extra[:],
			},
			alloc,
		)
		defer delete(detail, alloc)
		testing.expect_value(t, cp, nil)
		testing.expect_value(t, err, Proc_Error.Invalid_Args)
		testing.expect(t, strings.contains(detail, "remote-debugging-port"))
	}
}

@(test)
test_dev_server_port_conflict_detection_and_hint :: proc(t: ^testing.T) {
	alloc := context.allocator

	// 1. Unit-test output detection across Vite, Node, Python, Go, Rust, Bun, IPv6, ANSI escapes, and false-positive traps.
	{
		c1, p1, v6_1 := detect_port_in_use_in_output("Error: Port 5173 is already in use\n", alloc)
		testing.expect(t, c1 && !v6_1)
		testing.expect_value(t, p1, 5173)

		c2, p2, v6_2 := detect_port_in_use_in_output("\x1b[31mError: Port 5173 is already in use\x1b[39m\n", alloc)
		testing.expect(t, c2 && !v6_2)
		testing.expect_value(t, p2, 5173)

		c3, p3, _ := detect_port_in_use_in_output("Port 5173 is in use, trying another one...\n", alloc)
		testing.expect(t, c3)
		testing.expect_value(t, p3, 5173)

		c4, p4, v6_4 := detect_port_in_use_in_output("Error: listen EADDRINUSE: address already in use 127.0.0.1:4173\n", alloc)
		testing.expect(t, c4 && !v6_4)
		testing.expect_value(t, p4, 4173)

		c5, p5, v6_5 := detect_port_in_use_in_output("Error: listen EADDRINUSE: address already in use :::3000\n", alloc)
		testing.expect(t, c5 && !v6_5)
		testing.expect_value(t, p5, 3000)

		c6, p6, _ := detect_port_in_use_in_output("OSError: [Errno 98] Address already in use\n", alloc)
		testing.expect(t, c6)
		testing.expect_value(t, p6, 0)

		c7, p7, _ := detect_port_in_use_in_output("listen tcp 127.0.0.1:8080: bind: address already in use\n", alloc)
		testing.expect(t, c7)
		testing.expect_value(t, p7, 8080)

		c8, p8, _ := detect_port_in_use_in_output("Failed to start server. Is port 3001 in use?\n", alloc)
		testing.expect(t, c8)
		testing.expect_value(t, p8, 3001)

		// IPv6 loopback `[::1]:5173` and `::1:5173` extract port 5173 (NOT 1) with IPv6 flag!
		c_v6a, p_v6a, is_v6a := detect_port_in_use_in_output("Error: listen EADDRINUSE: address already in use [::1]:5173\n", alloc)
		testing.expect(t, c_v6a && is_v6a)
		testing.expect_value(t, p_v6a, 5173)

		c_v6b, p_v6b, is_v6b := detect_port_in_use_in_output("listen tcp ::1:5174: bind: address already in use\n", alloc)
		testing.expect(t, c_v6b && is_v6b)
		testing.expect_value(t, p_v6b, 5174)

		// Optional colon after "port" and multiple "port" tokens on one line.
		c_col, p_col, _ := detect_port_in_use_in_output("Error: Port: 5173 is already in use\n", alloc)
		testing.expect(t, c_col)
		testing.expect_value(t, p_col, 5173)

		c_multi, p_multi, _ := detect_port_in_use_in_output("Error: port check failed: port 5175 is already in use\n", alloc)
		testing.expect(t, c_multi)
		testing.expect_value(t, p_multi, 5175)

		// Non-host colons (Rust Os error code, timestamps, source file:line:col, trailing alnum) MUST NOT extract bogus ports!
		c_rust, p_rust, _ := detect_port_in_use_in_output(`Error: Os { code: 98, kind: AddrInUse, message: "Address already in use" }` + "\n", alloc)
		testing.expect(t, c_rust)
		testing.expect_value(t, p_rust, 0)

		c_ts, p_ts, _ := detect_port_in_use_in_output("[12:34] Error: EADDRINUSE address already in use\n", alloc)
		testing.expect(t, c_ts)
		testing.expect_value(t, p_ts, 0)

		c_loc, p_loc, _ := detect_port_in_use_in_output("at server.ts:120:5 Error: EADDRINUSE\n", alloc)
		testing.expect(t, c_loc)
		testing.expect_value(t, p_loc, 0)

		c_px, p_px, _ := detect_port_in_use_in_output("Error: Port 5173px is already in use\n", alloc)
		testing.expect(t, c_px)
		testing.expect_value(t, p_px, 0)

		// Substring words ("import", "export", "report", "support", "transport", "viewport") MUST NOT trigger false conflicts!
		false_word_lines := [?]string{
			"import map is in use\n",
			"export default is already in use\n",
			"report generator is in use, skipping\n",
			"support mode is already in use\n",
			"transport layer is in use\n",
			"viewport 1280 is in use\n",
		}
		for fw in false_word_lines {
			fc, fp, fv6 := detect_port_in_use_in_output(fw, alloc)
			testing.expectf(t, !fc && fp == 0 && !fv6, "word-boundary false positive for %q: conflict=%v port=%d", fw, fc, fp)
		}

		// Unrelated errors MUST NOT trigger false port-conflict hints.
		u1, up1, _ := detect_port_in_use_in_output("12:34:56 SyntaxError: Unexpected token at index.ts:10\n", alloc)
		testing.expect(t, !u1)
		testing.expect_value(t, up1, 0)

		u2, up2, _ := detect_port_in_use_in_output("boom-start\nprocess exited with code 1\n", alloc)
		testing.expect(t, !u2)
		testing.expect_value(t, up2, 0)
	}

	// 2. Unit-test hint formatting: concrete static URL, extracted IPv4/IPv6 port in auto mode, fallback, and unrelated empty.
	{
		h1 := format_port_conflict_hint("http://127.0.0.1:5173", "Error: Port 5173 is already in use", false, false, alloc)
		defer delete(h1, alloc)
		testing.expect(t, strings.contains(h1, "--url http://127.0.0.1:5173"))
		testing.expect(t, strings.contains(h1, "{port}"))

		h2 := format_port_conflict_hint("auto", "Error: Port 5173 is already in use", false, false, alloc)
		defer delete(h2, alloc)
		testing.expect(t, strings.contains(h2, "--url http://127.0.0.1:5173"))

		h_v6 := format_port_conflict_hint("auto", "Error: listen EADDRINUSE: address already in use [::1]:5173", false, false, alloc)
		defer delete(h_v6, alloc)
		testing.expectf(t, strings.contains(h_v6, "--url http://[::1]:5173"), "expected IPv6 --url hint, got %q", h_v6)

		h3 := format_port_conflict_hint("auto", "OSError: [Errno 98] Address already in use", false, false, alloc)
		defer delete(h3, alloc)
		testing.expect(t, strings.contains(h3, "--url <running-url>"))

		h4 := format_port_conflict_hint("http://127.0.0.1:5173", "", true, false, alloc)
		defer delete(h4, alloc)
		testing.expect(t, strings.contains(h4, "--url http://127.0.0.1:5173"))

		h5 := format_port_conflict_hint("http://127.0.0.1:{port}", "Error: Port 5173 is already in use", false, true, alloc)
		defer delete(h5, alloc)
		testing.expect(t, strings.contains(h5, "--url http://127.0.0.1:5173"))
		testing.expect(t, strings.contains(h5, "binds '{port}'"))

		h_none := format_port_conflict_hint("http://127.0.0.1:5173", "SyntaxError: bad import", false, false, alloc)
		defer delete(h_none, alloc)
		testing.expect_value(t, h_none, "")
	}

	// 3. End-to-end dev_server_start against a real live HTTP listener on a loopback port.
	py, py_found := find_in_path("python3", alloc)
	testing.expect(t, py_found)
	defer delete(py, alloc)

	sock, lerr := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	testing.expect(t, lerr == nil)
	if lerr != nil {
		return
	}
	ep, _ := net.bound_endpoint(sock)
	statuses := [1]int{200}
	srv := Probe_Server{
		listener = sock,
		port     = ep.port,
		statuses = statuses[:],
		body     = "<!doctype html><html><body>Already Running Vite</body></html>",
	}
	th := thread.create(probe_server_proc)
	th.data = &srv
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
	}

	busy_url := fmt.aprintf("http://127.0.0.1:%d", ep.port, allocator = alloc)
	defer delete(busy_url, alloc)
	want_flag := fmt.aprintf("--url %s", busy_url, allocator = alloc)
	defer delete(want_flag, alloc)

	// 3a. Static URL with reuse_existing=false when an HTTP server is ALREADY running -> fails fast
	//     before spawning start_command with `.Dev_Server_Not_Ready` and actionable `--url <busy_url>` hint.
	vite_msg := fmt.aprintf("import sys; sys.stderr.write('Error: Port %d is already in use\\n'); sys.exit(1)", ep.port, allocator = alloc)
	defer delete(vite_msg, alloc)
	ds_v, det_v, err_v := dev_server_start(
		Dev_Server_Options{
			url                = busy_url,
			start_command      = {py, "-u", "-c", vite_msg},
			startup_timeout_ms = 3000,
			poll_interval_ms   = 25,
			reuse_existing     = false,
		},
		alloc,
	)
	defer if ds_v != nil {
		dev_server_stop(ds_v)
	}
	defer delete(det_v, alloc)
	testing.expect(t, ds_v == nil)
	testing.expect_value(t, err_v, Proc_Error.Dev_Server_Not_Ready)
	testing.expectf(t, strings.contains(det_v, want_flag), "expected %q in detail %q", want_flag, det_v)

	// 3b. Static URL with a non-HTTP port conflict (e.g. raw TCP listener or port-in-use exit) ->
	//     post-exit output analysis detects Vite/EADDRINUSE error and appends `--url <url>` hint.
	unused_port_b, upb_err := reserve_ephemeral_loopback_port()
	testing.expect_value(t, upb_err, Proc_Error.None)
	unused_url_b := fmt.aprintf("http://127.0.0.1:%d", unused_port_b, allocator = alloc)
	defer delete(unused_url_b, alloc)
	want_flag_b := fmt.aprintf("--url %s", unused_url_b, allocator = alloc)
	defer delete(want_flag_b, alloc)
	eaddr_script := fmt.aprintf("import sys; sys.stderr.write('Error: Port %d is already in use\\n'); sys.exit(1)", unused_port_b, allocator = alloc)
	defer delete(eaddr_script, alloc)
	ds_s, det_s, err_s := dev_server_start(
		Dev_Server_Options{
			url                = unused_url_b,
			start_command      = {py, "-u", "-c", eaddr_script},
			startup_timeout_ms = 3000,
			poll_interval_ms   = 25,
			reuse_existing     = false,
		},
		alloc,
	)
	defer if ds_s != nil {
		dev_server_stop(ds_s)
	}
	defer delete(det_s, alloc)
	testing.expect(t, ds_s == nil)
	testing.expect_value(t, err_s, Proc_Error.Premature_Exit)
	testing.expectf(t, strings.contains(det_s, want_flag_b), "expected output-detected hint %q in detail %q", want_flag_b, det_s)

	// 3c. Auto-detect mode with Vite Port 5173 conflict AND server's own "Hint:" line -> STILL appends Mimir's --url hint!
	ds_a, det_a, err_a := dev_server_start(
		Dev_Server_Options{
			url                = "auto",
			start_command      = {py, "-u", "-c", "import sys; sys.stderr.write('Hint: check vite.config.ts\\nError: Port 5173 is already in use\\n'); sys.exit(1)"},
			startup_timeout_ms = 3000,
			poll_interval_ms   = 25,
		},
		alloc,
	)
	defer if ds_a != nil {
		dev_server_stop(ds_a)
	}
	defer delete(det_a, alloc)
	testing.expect(t, ds_a == nil)
	testing.expect_value(t, err_a, Proc_Error.Premature_Exit)
	testing.expectf(t, strings.contains(det_a, "--url http://127.0.0.1:5173"), "expected extracted port hint even when stderr contains Hint:, got %q", det_a)

	// 3d. Unrelated crash on an unused port -> MUST NOT emit false --url / hint:.
	unused_port, uperr := reserve_ephemeral_loopback_port()
	testing.expect_value(t, uperr, Proc_Error.None)
	unused_url := fmt.aprintf("http://127.0.0.1:%d", unused_port, allocator = alloc)
	defer delete(unused_url, alloc)
	ds_u, det_u, err_u := dev_server_start(
		Dev_Server_Options{
			url                = unused_url,
			start_command      = {py, "-u", "-c", "import sys; sys.stderr.write('ReferenceError: foo is not defined\\n'); sys.exit(1)"},
			startup_timeout_ms = 3000,
			poll_interval_ms   = 25,
			reuse_existing     = false,
		},
		alloc,
	)
	defer if ds_u != nil {
		dev_server_stop(ds_u)
	}
	defer delete(det_u, alloc)
	testing.expect(t, ds_u == nil)
	testing.expect_value(t, err_u, Proc_Error.Premature_Exit)
	testing.expectf(t, !strings.contains(det_u, "--url"), "must NOT emit false --url hint on unrelated crash: %q", det_u)
	testing.expectf(t, !strings.contains(det_u, "hint:"), "must NOT emit false hint on unrelated crash: %q", det_u)
}
