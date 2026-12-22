package browser_ws

import "core:encoding/endian"
import "core:fmt"
import "core:net"
import "core:strings"
import "core:testing"
import "core:thread"
import "core:time"

@(private = "file")
Mock_WS_Server :: struct {
	listener:           net.TCP_Socket,
	port:               int,
	mode:               enum {
		Echo,
		Trailing_After_101,
		Fragmented_With_Ping,
		Large_16bit_And_64bit,
		Silent_Timeout,
		Close_Handshake,
	},
	got_pong:           bool,
	got_masked_client:  bool,
	got_close_echo:     bool,
	client_msg_len:     int,
}

@(private = "file")
send_server_frame :: proc(sock: net.TCP_Socket, fin: bool, op: Opcode, payload: []u8) {
	hdr: [10]u8
	hlen := 2
	hdr[0] = u8(op) | (0x80 if fin else 0x00)
	n := len(payload)
	if n < 126 {
		hdr[1] = u8(n)
	} else if n <= 65535 {
		hdr[1] = 126
		_ = endian.put_u16(hdr[2:4], .Big, u16(n))
		hlen = 4
	} else {
		hdr[1] = 127
		_ = endian.put_u64(hdr[2:10], .Big, u64(n))
		hlen = 10
	}
	_ = send_all_tcp(sock, hdr[:hlen])
	if n > 0 {
		_ = send_all_tcp(sock, payload)
	}
}

@(private = "file")
read_client_frame :: proc(
	sock: net.TCP_Socket,
	out: ^[dynamic]u8,
) -> (op: Opcode, masked: bool, ok: bool) {
	clear(out)
	hdr: [2]u8
	got := 0
	for got < 2 {
		n, err := net.recv_tcp(sock, hdr[got:])
		if err != nil || n <= 0 {
			return .Continuation, false, false
		}
		got += n
	}
	op = Opcode(hdr[0] & 0x0F)
	masked = (hdr[1] & 0x80) != 0
	plen := u64(hdr[1] & 0x7F)
	if plen == 126 {
		ext: [2]u8
		g := 0
		for g < 2 {
			n, err := net.recv_tcp(sock, ext[g:])
			if err != nil || n <= 0 {
				return .Continuation, false, false
			}
			g += n
		}
		v, _ := endian.get_u16(ext[:], .Big)
		plen = u64(v)
	} else if plen == 127 {
		ext: [8]u8
		g := 0
		for g < 8 {
			n, err := net.recv_tcp(sock, ext[g:])
			if err != nil || n <= 0 {
				return .Continuation, false, false
			}
			g += n
		}
		v, _ := endian.get_u64(ext[:], .Big)
		plen = v
	}

	mask_key: [4]u8
	if masked {
		g := 0
		for g < 4 {
			n, err := net.recv_tcp(sock, mask_key[g:])
			if err != nil || n <= 0 {
				return .Continuation, false, false
			}
			g += n
		}
	}

	resize(out, int(plen))
	off := 0
	for off < int(plen) {
		n, err := net.recv_tcp(sock, out[off:])
		if err != nil || n <= 0 {
			return .Continuation, false, false
		}
		off += n
	}
	if masked {
		for i in 0 ..< len(out) {
			out[i] ~= mask_key[i & 3]
		}
	}
	return op, masked, true
}

@(private = "file")
mock_ws_server_proc :: proc(t: ^thread.Thread) {
	srv := (^Mock_WS_Server)(t.data)
	client_sock, _, accept_err := net.accept_tcp(srv.listener)
	if accept_err != nil {
		return
	}
	defer net.close(client_sock)

	// Read HTTP upgrade request.
	req_buf: [4096]u8
	req_len := 0
	for req_len < len(req_buf) {
		n, err := net.recv_tcp(client_sock, req_buf[req_len:])
		if err != nil || n <= 0 {
			return
		}
		req_len += n
		if find_crlfcrlf(req_buf[:req_len]) >= 0 {
			break
		}
	}

	req_str := string(req_buf[:req_len])
	sec_key := ""
	lines := strings.split(req_str, "\r\n", context.allocator)
	defer delete(lines, context.allocator)
	for line in lines {
		colon := strings.index_byte(line, ':')
		if colon > 0 && ascii_equal_fold(strings.trim_space(line[:colon]), "sec-websocket-key") {
			sec_key = strings.trim_space(line[colon + 1:])
		}
	}

	accept_val, acc_err := compute_accept_key(sec_key, context.allocator)
	if acc_err != .None {
		return
	}
	defer delete(accept_val, context.allocator)

	resp := fmt.aprintf(
		"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: %s\r\n\r\n",
		accept_val,
		allocator = context.allocator,
	)
	defer delete(resp, context.allocator)

	switch srv.mode {
	case .Trailing_After_101:
		// Glue an immediate WS text frame right onto the 101 HTTP response bytes!
		msg := "glued-after-101"
		pkt := make([dynamic]u8, 0, len(resp) + 2 + len(msg), context.allocator)
		defer delete(pkt)
		append(&pkt, ..transmute([]u8)resp)
		append(&pkt, 0x81, u8(len(msg)))
		append(&pkt, ..transmute([]u8)msg)
		_ = send_all_tcp(client_sock, pkt[:])
		time.sleep(50 * time.Millisecond)

	case .Fragmented_With_Ping:
		_ = send_all_tcp(client_sock, transmute([]u8)resp)
		send_server_frame(client_sock, false, .Text, transmute([]u8)string("hello "))
		send_server_frame(client_sock, true, .Ping, transmute([]u8)string("ping42"))
		send_server_frame(client_sock, false, .Continuation, transmute([]u8)string("world"))
		send_server_frame(client_sock, true, .Continuation, transmute([]u8)string("!"))

		// Verify client answered our Ping with a masked Pong matching "ping42".
		frame := make([dynamic]u8, 0, 128, context.allocator)
		defer delete(frame)
		op, masked, ok := read_client_frame(client_sock, &frame)
		if ok && op == .Pong && masked && string(frame[:]) == "ping42" {
			srv.got_pong = true
		}

	case .Large_16bit_And_64bit:
		_ = send_all_tcp(client_sock, transmute([]u8)resp)
		// Send 16-bit payload (300 bytes) then 64-bit payload (70,000 bytes).
		buf16 := make([]u8, 300, context.allocator)
		defer delete(buf16)
		for i in 0 ..< len(buf16) {
			buf16[i] = 'A' + u8(i % 26)
		}
		send_server_frame(client_sock, true, .Text, buf16)

		buf64 := make([]u8, 70_000, context.allocator)
		defer delete(buf64)
		for i in 0 ..< len(buf64) {
			buf64[i] = 'a' + u8(i % 26)
		}
		send_server_frame(client_sock, true, .Binary, buf64)

		// Also read back a 70,000-byte masked frame from client.
		frame := make([dynamic]u8, 0, 70_000, context.allocator)
		defer delete(frame)
		op, masked, ok := read_client_frame(client_sock, &frame)
		if ok && op == .Binary && masked {
			srv.got_masked_client = true
			srv.client_msg_len = len(frame)
		}

	case .Silent_Timeout:
		_ = send_all_tcp(client_sock, transmute([]u8)resp)
		time.sleep(200 * time.Millisecond)

	case .Close_Handshake:
		_ = send_all_tcp(client_sock, transmute([]u8)resp)
		close_payload: [2]u8 = {0x03, 0xE8} // 1000
		send_server_frame(client_sock, true, .Close, close_payload[:])
		frame := make([dynamic]u8, 0, 16, context.allocator)
		defer delete(frame)
		op, masked, ok := read_client_frame(client_sock, &frame)
		if ok && op == .Close && masked {
			srv.got_close_echo = true
		}

	case .Echo:
		_ = send_all_tcp(client_sock, transmute([]u8)resp)
		frame := make([dynamic]u8, 0, 1024, context.allocator)
		defer delete(frame)
		op, masked, ok := read_client_frame(client_sock, &frame)
		if ok {
			srv.got_masked_client = masked
			srv.client_msg_len = len(frame)
			send_server_frame(client_sock, true, op, frame[:])
		}
	}
}

@(private = "file")
start_mock_server :: proc(srv: ^Mock_WS_Server) -> (^thread.Thread, bool) {
	sock, err := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	if err != nil {
		return nil, false
	}
	ep, ep_err := net.bound_endpoint(sock)
	if ep_err != nil {
		net.close(sock)
		return nil, false
	}
	srv.listener = sock
	srv.port = ep.port
	th := thread.create(mock_ws_server_proc)
	th.data = srv
	thread.start(th)
	return th, true
}

@(test)
test_url_loopback_validation :: proc(t: ^testing.T) {
	u1, err1 := parse_url("ws://127.0.0.1:9222/devtools/browser/abc?x=1")
	testing.expect_value(t, err1, WS_Error.None)
	testing.expect_value(t, u1.scheme, "ws")
	testing.expect_value(t, u1.host, "127.0.0.1")
	testing.expect_value(t, u1.port, 9222)
	testing.expect_value(t, u1.path, "/devtools/browser/abc?x=1")

	u2, err2 := parse_url("http://[::1]:5173/health")
	testing.expect_value(t, err2, WS_Error.None)
	testing.expect_value(t, u2.host, "::1")
	testing.expect_value(t, u2.port, 5173)

	_, err3 := parse_url("http://example.com:8080/")
	testing.expect_value(t, err3, WS_Error.Non_Loopback_Host)

	_, err4 := parse_url("ws://192.168.1.5:9222/")
	testing.expect_value(t, err4, WS_Error.Non_Loopback_Host)

	_, err5 := parse_url("wss://127.0.0.1:9222/")
	testing.expect_value(t, err5, WS_Error.Invalid_URL)

	// A-P0-1: CRLF / control-char injection rejected; fragments stripped; query-only prepends `/`.
	_, err_crlf := parse_url("http://127.0.0.1:8080/ok\r\nX-Injected: yes")
	testing.expect_value(t, err_crlf, WS_Error.Invalid_URL)
	_, err_space := parse_url("http://127.0.0.1:8080/a b")
	testing.expect_value(t, err_space, WS_Error.Invalid_URL)

	u_frag, err_frag := parse_url("http://127.0.0.1:8080/path?q=1#frag")
	testing.expect_value(t, err_frag, WS_Error.None)
	testing.expect_value(t, u_frag.path, "/path?q=1")

	u_q, err_q := parse_url("http://127.0.0.1:8080?x=1")
	testing.expect_value(t, err_q, WS_Error.None)
	testing.expect_value(t, u_q.path, "?x=1")
	testing.expect(t, u_q.prepend_bar)

	// A-P0-2 & A-P1-9: strict hex/dec parser rejects signs, underscores, and overflows.
	_, bad_hex1 := parse_strict_hex_int("-1", MAX_HTTP_BODY_BYTES)
	testing.expect(t, !bad_hex1)
	_, bad_hex2 := parse_strict_hex_int("1_0", MAX_HTTP_BODY_BYTES)
	testing.expect(t, !bad_hex2)
	_, bad_hex3 := parse_strict_hex_int("ffffffffffffffff", MAX_HTTP_BODY_BYTES)
	testing.expect(t, !bad_hex3)
	hv, good_hex := parse_strict_hex_int("1aF", MAX_HTTP_BODY_BYTES)
	testing.expect(t, good_hex)
	testing.expect_value(t, hv, 0x1af)
}

@(test)
test_ws_echo_and_trailing_bytes :: proc(t: ^testing.T) {
	// 1. Echo test with client masking verification.
	{
		srv := Mock_WS_Server{mode = .Echo}
		th, ok := start_mock_server(&srv)
		testing.expect(t, ok)
		defer {
			thread.join(th)
			thread.destroy(th)
			net.close(srv.listener)
		}

		url := fmt.aprintf("ws://127.0.0.1:%d/ws", srv.port, allocator = context.allocator)
		defer delete(url, context.allocator)

		c, err := connect(url, 3000, context.allocator)
		testing.expect_value(t, err, WS_Error.None)
		defer destroy(c)

		testing.expect_value(t, send_text(c, "hello cdp"), WS_Error.None)
		buf := make([dynamic]u8, 0, 64, context.allocator)
		defer delete(buf)
		op, rerr := recv(c, &buf, 3000)
		testing.expect_value(t, rerr, WS_Error.None)
		testing.expect_value(t, op, Opcode.Text)
		testing.expect_value(t, string(buf[:]), "hello cdp")
		testing.expect(t, srv.got_masked_client)
	}

	// 2. Trailing WebSocket frame bytes bundled right after 101 headers must not be lost.
	{
		srv := Mock_WS_Server{mode = .Trailing_After_101}
		th, ok := start_mock_server(&srv)
		testing.expect(t, ok)
		defer {
			thread.join(th)
			thread.destroy(th)
			net.close(srv.listener)
		}

		url := fmt.aprintf("ws://127.0.0.1:%d/ws", srv.port, allocator = context.allocator)
		defer delete(url, context.allocator)

		c, err := connect(url, 3000, context.allocator)
		testing.expect_value(t, err, WS_Error.None)
		defer destroy(c)

		buf := make([dynamic]u8, 0, 64, context.allocator)
		defer delete(buf)
		op, rerr := recv(c, &buf, 3000)
		testing.expect_value(t, rerr, WS_Error.None)
		testing.expect_value(t, op, Opcode.Text)
		testing.expect_value(t, string(buf[:]), "glued-after-101")
	}
}

@(test)
test_ws_fragmentation_ping_pong_and_lengths :: proc(t: ^testing.T) {
	// 1. Fragmented text frame with interleaved Ping -> auto-masked Pong.
	{
		srv := Mock_WS_Server{mode = .Fragmented_With_Ping}
		th, ok := start_mock_server(&srv)
		testing.expect(t, ok)
		defer {
			thread.join(th)
			thread.destroy(th)
			net.close(srv.listener)
		}

		url := fmt.aprintf("ws://127.0.0.1:%d/ws", srv.port, allocator = context.allocator)
		defer delete(url, context.allocator)

		c, err := connect(url, 3000, context.allocator)
		testing.expect_value(t, err, WS_Error.None)
		defer destroy(c)

		buf := make([dynamic]u8, 0, 64, context.allocator)
		defer delete(buf)
		op, rerr := recv(c, &buf, 3000)
		testing.expect_value(t, rerr, WS_Error.None)
		testing.expect_value(t, op, Opcode.Text)
		testing.expect_value(t, string(buf[:]), "hello world!")
		thread.join(th)
		testing.expect(t, srv.got_pong)
	}

	// 2. 16-bit (300B) and 64-bit (70,000B) lengths both directions.
	{
		srv := Mock_WS_Server{mode = .Large_16bit_And_64bit}
		th, ok := start_mock_server(&srv)
		testing.expect(t, ok)
		defer {
			thread.join(th)
			thread.destroy(th)
			net.close(srv.listener)
		}

		url := fmt.aprintf("ws://127.0.0.1:%d/ws", srv.port, allocator = context.allocator)
		defer delete(url, context.allocator)

		c, err := connect(url, 3000, context.allocator)
		testing.expect_value(t, err, WS_Error.None)
		defer destroy(c)

		buf := make([dynamic]u8, 0, 1024, context.allocator)
		defer delete(buf)

		op1, err1 := recv(c, &buf, 3000)
		testing.expect_value(t, err1, WS_Error.None)
		testing.expect_value(t, op1, Opcode.Text)
		testing.expect_value(t, len(buf), 300)

		op2, err2 := recv(c, &buf, 3000)
		testing.expect_value(t, err2, WS_Error.None)
		testing.expect_value(t, op2, Opcode.Binary)
		testing.expect_value(t, len(buf), 70_000)
		testing.expect_value(t, buf[0], u8('a'))
		testing.expect_value(t, buf[69_999], u8('a' + (69_999 % 26)))

		testing.expect_value(t, send_binary(c, buf[:]), WS_Error.None)
		thread.join(th)
		testing.expect(t, srv.got_masked_client)
		testing.expect_value(t, srv.client_msg_len, 70_000)
	}
}

@(test)
test_ws_timeout_and_close_handshake :: proc(t: ^testing.T) {
	// 1. Timeout returns .Timeout promptly.
	{
		srv := Mock_WS_Server{mode = .Silent_Timeout}
		th, ok := start_mock_server(&srv)
		testing.expect(t, ok)
		defer {
			thread.join(th)
			thread.destroy(th)
			net.close(srv.listener)
		}

		url := fmt.aprintf("ws://127.0.0.1:%d/ws", srv.port, allocator = context.allocator)
		defer delete(url, context.allocator)

		c, err := connect(url, 3000, context.allocator)
		testing.expect_value(t, err, WS_Error.None)
		defer destroy(c)

		buf := make([dynamic]u8, 0, 64, context.allocator)
		defer delete(buf)
		_, rerr := recv(c, &buf, 40)
		testing.expect_value(t, rerr, WS_Error.Timeout)
	}

	// 2. Server Close frame causes client to echo Close and return .Closed.
	{
		srv := Mock_WS_Server{mode = .Close_Handshake}
		th, ok := start_mock_server(&srv)
		testing.expect(t, ok)
		defer {
			thread.join(th)
			thread.destroy(th)
			net.close(srv.listener)
		}

		url := fmt.aprintf("ws://127.0.0.1:%d/ws", srv.port, allocator = context.allocator)
		defer delete(url, context.allocator)

		c, err := connect(url, 3000, context.allocator)
		testing.expect_value(t, err, WS_Error.None)
		defer destroy(c)

		buf := make([dynamic]u8, 0, 64, context.allocator)
		defer delete(buf)
		_, rerr := recv(c, &buf, 3000)
		testing.expect_value(t, rerr, WS_Error.Closed)
		thread.join(th)
		testing.expect(t, srv.got_close_echo)
	}
}

@(private = "file")
Mock_HTTP_Server :: struct {
	listener:            net.TCP_Socket,
	port:                int,
	mode:                enum {
		Chunked_Empty,
		Chunked_Multi,
	},
	saw_accept_identity: bool,
}

@(private = "file")
mock_http_server_proc :: proc(t: ^thread.Thread) {
	srv := (^Mock_HTTP_Server)(t.data)
	client_sock, _, accept_err := net.accept_tcp(srv.listener)
	if accept_err != nil {
		return
	}
	defer net.close(client_sock)

	req_buf: [4096]u8
	req_len := 0
	for req_len < len(req_buf) {
		n, err := net.recv_tcp(client_sock, req_buf[req_len:])
		if err != nil || n <= 0 {
			return
		}
		req_len += n
		if find_crlfcrlf(req_buf[:req_len]) >= 0 {
			break
		}
	}

	req_str := string(req_buf[:req_len])
	if ascii_contains_fold(req_str, "accept-encoding: identity") {
		srv.saw_accept_identity = true
	}

	switch srv.mode {
	case .Chunked_Empty:
		resp := "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n0\r\n\r\n"
		_ = send_all_tcp(client_sock, transmute([]u8)resp)

	case .Chunked_Multi:
		part1 := "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n5;ext=1\r\nhello\r\n"
		part2 := "6\r\n world\r\n"
		part3 := "1\r\n!\r\n0\r\nX-Trailer: ok\r\n\r\n"
		_ = send_all_tcp(client_sock, transmute([]u8)part1)
		time.sleep(5 * time.Millisecond)
		_ = send_all_tcp(client_sock, transmute([]u8)part2)
		time.sleep(5 * time.Millisecond)
		_ = send_all_tcp(client_sock, transmute([]u8)part3)
	}
}

@(private = "file")
start_mock_http_server :: proc(srv: ^Mock_HTTP_Server) -> (^thread.Thread, bool) {
	sock, err := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	if err != nil {
		return nil, false
	}
	ep, ep_err := net.bound_endpoint(sock)
	if ep_err != nil {
		net.close(sock)
		return nil, false
	}
	srv.listener = sock
	srv.port = ep.port
	th := thread.create(mock_http_server_proc)
	th.data = srv
	thread.start(th)
	return th, true
}

@(test)
test_http_get_chunked_empty_and_multi_no_leak :: proc(t: ^testing.T) {
	// 1. Empty chunked response (`0\r\n\r\n`) must leak 0 bytes and send `Accept-Encoding: identity`.
	{
		srv := Mock_HTTP_Server{mode = .Chunked_Empty}
		th, ok := start_mock_http_server(&srv)
		testing.expect(t, ok)
		defer {
			thread.join(th)
			thread.destroy(th)
			net.close(srv.listener)
		}

		url := fmt.aprintf("http://127.0.0.1:%d/empty", srv.port, allocator = context.allocator)
		defer delete(url, context.allocator)

		resp, err := http_get(url, 3000, context.allocator)
		testing.expect_value(t, err, WS_Error.None)
		defer http_response_destroy(&resp)
		testing.expect_value(t, resp.status_code, 200)
		testing.expect_value(t, len(resp.body), 0)
		testing.expect(t, resp.body == nil)
		thread.join(th)
		testing.expect(t, srv.saw_accept_identity)
	}

	// 2. Multi-chunk response with chunk extensions + trailers must return exact-sized body and free cleanly.
	{
		srv := Mock_HTTP_Server{mode = .Chunked_Multi}
		th, ok := start_mock_http_server(&srv)
		testing.expect(t, ok)
		defer {
			thread.join(th)
			thread.destroy(th)
			net.close(srv.listener)
		}

		url := fmt.aprintf("http://127.0.0.1:%d/chunks", srv.port, allocator = context.allocator)
		defer delete(url, context.allocator)

		resp, err := http_get(url, 3000, context.allocator)
		testing.expect_value(t, err, WS_Error.None)
		defer http_response_destroy(&resp)
		testing.expect_value(t, resp.status_code, 200)
		testing.expect_value(t, string(resp.body), "hello world!")
		thread.join(th)
		testing.expect(t, srv.saw_accept_identity)
	}
}
