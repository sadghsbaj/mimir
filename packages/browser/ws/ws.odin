#+vet explicit-allocators
package browser_ws

import "core:crypto"
import "core:crypto/legacy/sha1"
import "core:encoding/base64"
import "core:encoding/endian"
import "core:fmt"
import "core:mem"
import "core:net"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:time"

when ODIN_OS == .Linux {
	foreign import ws_libc "system:c"
	@(private = "file")
	foreign ws_libc {
		@(link_name = "pipe2")
		_linux_pipe2 :: proc(fds: ^[2]posix.FD, flags: i32) -> i32 ---
	}
}

WS_GUID :: "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
MAX_FRAME_MESSAGE_BYTES :: 64 * 1024 * 1024 // 64 MiB

Opcode :: enum u8 {
	Continuation = 0x0,
	Text         = 0x1,
	Binary       = 0x2,
	Close        = 0x8,
	Ping         = 0x9,
	Pong         = 0xA,
}

Client :: struct {
	sock:       net.TCP_Socket,
	allocator:  mem.Allocator,
	rx_buf:     [dynamic]u8,
	rx_pos:     int,
	rx_len:     int,
	wake_r:     posix.FD,
	wake_w:     posix.FD,
	write_mu:   sync.Mutex,
	closed:     bool,
	close_sent: bool,
	connected:  bool,
}

@(require_results)
compute_accept_key :: proc(sec_key: string, allocator: mem.Allocator) -> (string, WS_Error) {
	ctx: sha1.Context
	sha1.init(&ctx)
	sha1.update(&ctx, transmute([]u8)sec_key)
	sha1.update(&ctx, transmute([]u8)string(WS_GUID))
	digest: [sha1.DIGEST_SIZE]u8
	sha1.final(&ctx, digest[:])
	encoded, err := base64.encode(digest[:], allocator = allocator)
	if err != .None {
		return "", .Alloc_Failed
	}
	return encoded, .None
}

@(private)
header_contains_token :: proc(val: string, token: string) -> bool {
	rest := val
	for len(rest) > 0 {
		comma := strings.index_byte(rest, ',')
		part := rest[:comma] if comma >= 0 else rest
		part = strings.trim_space(part)
		if ascii_equal_fold(part, token) {
			return true
		}
		if comma < 0 {
			break
		}
		rest = rest[comma + 1:]
	}
	return false
}

@(private = "file")
create_wake_pipe :: proc() -> (r_fd: posix.FD, w_fd: posix.FD, ok: bool) {
	when ODIN_OS == .Linux {
		pipes: [2]posix.FD = {-1, -1}
		if _linux_pipe2(&pipes, i32(posix.O_CLOEXEC) | i32(posix.O_NONBLOCK)) != 0 {
			return -1, -1, false
		}
		return pipes[0], pipes[1], true
	} else {
		pipes: [2]posix.FD = {-1, -1}
		if posix.pipe(&pipes) != .OK {
			return -1, -1, false
		}
		set_fd_cloexec(pipes[0])
		set_fd_cloexec(pipes[1])
		set_fd_nonblock(pipes[0])
		set_fd_nonblock(pipes[1])
		return pipes[0], pipes[1], true
	}
}

@(require_results)
connect :: proc(
	raw_url: string,
	timeout_ms: int,
	allocator: mem.Allocator,
) -> (^Client, WS_Error) {
	parsed, url_err := parse_url(raw_url)
	if url_err != .None {
		return nil, url_err
	}
	if parsed.scheme != "ws" {
		return nil, .Invalid_URL
	}

	eff_timeout := timeout_ms if timeout_ms > 0 else 10_000
	deadline := time.Tick{
		_nsec = time.tick_now()._nsec + i64(eff_timeout) * i64(time.Millisecond),
	}

	sock, dial_err := dial_loopback_tcp(parsed.host, parsed.port, eff_timeout)
	if dial_err != .None {
		return nil, dial_err
	}

	wake_r, wake_w, pipe_ok := create_wake_pipe()
	if !pipe_ok {
		net.close(sock)
		return nil, .IO_Error
	}

	client, alloc_err := new(Client, allocator)
	if alloc_err != .None {
		_ = posix.close(wake_r)
		_ = posix.close(wake_w)
		net.close(sock)
		return nil, .Alloc_Failed
	}
	client.sock = sock
	client.allocator = allocator
	client.wake_r = wake_r
	client.wake_w = wake_w
	client.connected = true

	rx_buf, rx_err := make([dynamic]u8, 8192, allocator)
	if rx_err != .None {
		destroy(client)
		return nil, .Alloc_Failed
	}
	client.rx_buf = rx_buf

	// Generate 16-byte WebSocket key.
	key_raw: [16]u8
	crypto.rand_bytes(key_raw[:])
	sec_key, key_err := base64.encode(key_raw[:], allocator = allocator)
	if key_err != .None {
		destroy(client)
		return nil, .Alloc_Failed
	}
	defer delete(sec_key, allocator)

	expected_accept, accept_err := compute_accept_key(sec_key, allocator)
	if accept_err != .None {
		destroy(client)
		return nil, accept_err
	}
	defer delete(expected_accept, allocator)

	host_hdr := fmt.aprintf(
		"[%s]:%d" if strings.index_byte(parsed.host, ':') >= 0 else "%s:%d",
		parsed.host,
		parsed.port,
		allocator = allocator,
	)
	defer delete(host_hdr, allocator)

	req_prefix := "/" if parsed.prepend_bar else ""
	req := fmt.aprintf(
		"GET %s%s HTTP/1.1\r\nHost: %s\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: %s\r\nSec-WebSocket-Version: 13\r\n\r\n",
		req_prefix,
		parsed.path,
		host_hdr,
		sec_key,
		allocator = allocator,
	)
	defer delete(req, allocator)

	if send_err := send_all_tcp(sock, transmute([]u8)req); send_err != .None {
		destroy(client)
		return nil, send_err
	}

	// Read HTTP 101 Switching Protocols response, preserving any trailing WebSocket frame bytes.
	header_end := -1
	for header_end < 0 {
		if client.rx_len == len(client.rx_buf) {
			if len(client.rx_buf) >= MAX_HTTP_HEADER_BYTES {
				destroy(client)
				return nil, .Handshake_Failed
			}
			new_cap := min(len(client.rx_buf) * 2, MAX_HTTP_HEADER_BYTES)
			if resize_err := resize(&client.rx_buf, new_cap); resize_err != .None {
				destroy(client)
				return nil, .Alloc_Failed
			}
		}

		ready, _, poll_err := poll_readable(client.sock, client.wake_r, deadline, true)
		if poll_err != .None || !ready {
			destroy(client)
			return nil, poll_err if poll_err != .None else .Timeout
		}
		n, recv_err := recv_tcp_retry_eintr(client.sock, client.rx_buf[client.rx_len:])
		if recv_err != nil || n <= 0 {
			destroy(client)
			return nil, .Handshake_Failed
		}
		client.rx_len += n
		header_end = find_crlfcrlf(client.rx_buf[:client.rx_len])
	}

	header_text := string(client.rx_buf[:header_end - 4])
	lines := strings.split(header_text, "\r\n", allocator)
	defer delete(lines, allocator)
	if len(lines) == 0 ||
	   !(lines[0] == "HTTP/1.1 101" || strings.has_prefix(lines[0], "HTTP/1.1 101 ")) {
		destroy(client)
		return nil, .Handshake_Failed
	}

	has_upgrade := false
	has_conn := false
	has_accept := false
	for i in 1 ..< len(lines) {
		colon := strings.index_byte(lines[i], ':')
		if colon <= 0 {
			continue
		}
		k := strings.trim_space(lines[i][:colon])
		v := strings.trim_space(lines[i][colon + 1:])
		if ascii_equal_fold(k, "upgrade") && ascii_equal_fold(v, "websocket") {
			has_upgrade = true
		} else if ascii_equal_fold(k, "connection") && header_contains_token(v, "upgrade") {
			has_conn = true
		} else if ascii_equal_fold(k, "sec-websocket-accept") && v == expected_accept {
			has_accept = true
		}
	}

	if !has_upgrade || !has_conn || !has_accept {
		destroy(client)
		return nil, .Handshake_Failed
	}

	// Clear handshake socket timeouts so steady-state WS reads/writes rely cleanly on poll + deadlines.
	_ = net.set_option(client.sock, .Receive_Timeout, time.Duration(0))
	_ = net.set_option(client.sock, .Send_Timeout, time.Duration(0))

	// Preserve any trailing WebSocket frame bytes that arrived in the same packet as 101!
	client.rx_pos = header_end
	return client, .None
}

interrupt :: proc(c: ^Client) {
	if c == nil {
		return
	}
	sync.atomic_store_explicit(&c.closed, true, .Release)
	if c.wake_w >= 0 {
		b: [1]u8 = {'w'}
		_ = posix.write(c.wake_w, &b[0], 1)
	}
}

close :: proc(c: ^Client) {
	if c == nil {
		return
	}
	already_closed := sync.atomic_exchange_explicit(&c.closed, true, .Acq_Rel)
	// Signal wake pipe FIRST so any blocked recv() exits immediately in sub-ms.
	if c.wake_w >= 0 {
		b: [1]u8 = {'w'}
		_ = posix.write(c.wake_w, &b[0], 1)
	}
	if !already_closed && c.connected {
		// Short bounded send timeout so a stalled peer can never hang teardown.
		_ = net.set_option(c.sock, .Send_Timeout, 150 * time.Millisecond)
		_ = send_close(c, 1000)
	}
	if c.connected {
		_ = net.shutdown(c.sock, .Both)
	}
}

destroy :: proc(c: ^Client) {
	if c == nil {
		return
	}
	close(c)
	if c.connected {
		net.close(c.sock)
		c.connected = false
	}
	if c.wake_r >= 0 {
		_ = posix.close(c.wake_r)
		c.wake_r = -1
	}
	if c.wake_w >= 0 {
		_ = posix.close(c.wake_w)
		c.wake_w = -1
	}
	delete(c.rx_buf)
	alloc := c.allocator
	free(c, alloc)
}

send_frame :: proc(c: ^Client, opcode: Opcode, payload: []u8, fin: bool = true) -> WS_Error {
	if c == nil || !c.connected {
		return .Closed
	}

	sync.mutex_lock(&c.write_mu)
	defer sync.mutex_unlock(&c.write_mu)

	if opcode == .Close {
		if c.close_sent {
			return .None
		}
		c.close_sent = true
	} else {
		if c.close_sent || sync.atomic_load_explicit(&c.closed, .Acquire) {
			return .Closed
		}
	}

	header: [14]u8
	hlen := 2
	header[0] = u8(opcode) | (0x80 if fin else 0x00)
	plen := len(payload)
	if plen < 126 {
		header[1] = 0x80 | u8(plen)
	} else if plen <= 65535 {
		header[1] = 0x80 | 126
		_ = endian.put_u16(header[2:4], .Big, u16(plen))
		hlen = 4
	} else {
		header[1] = 0x80 | 127
		_ = endian.put_u64(header[2:10], .Big, u64(plen))
		hlen = 10
	}

	mask_key: [4]u8
	crypto.rand_bytes(mask_key[:])
	copy(header[hlen:hlen + 4], mask_key[:])
	hlen += 4

	if err := send_all_tcp(c.sock, header[:hlen]); err != .None {
		return err
	}

	if plen == 0 {
		return .None
	}

	// Mask in 8 KiB stack chunks to avoid large temporary allocations.
	chunk: [8192]u8 = ---
	off := 0
	for off < plen {
		n := min(plen - off, len(chunk))
		for i in 0 ..< n {
			chunk[i] = payload[off + i] ~ mask_key[(off + i) & 3]
		}
		if err := send_all_tcp(c.sock, chunk[:n]); err != .None {
			return err
		}
		off += n
	}
	return .None
}

send_text :: proc(c: ^Client, text: string) -> WS_Error {
	if c == nil || sync.atomic_load_explicit(&c.closed, .Acquire) {
		return .Closed
	}
	return send_frame(c, .Text, transmute([]u8)text, true)
}

send_binary :: proc(c: ^Client, data: []u8) -> WS_Error {
	if c == nil || sync.atomic_load_explicit(&c.closed, .Acquire) {
		return .Closed
	}
	return send_frame(c, .Binary, data, true)
}

send_ping :: proc(c: ^Client, payload: []u8 = nil) -> WS_Error {
	if len(payload) > 125 {
		return .Protocol_Error
	}
	return send_frame(c, .Ping, payload, true)
}

send_pong :: proc(c: ^Client, payload: []u8 = nil) -> WS_Error {
	if len(payload) > 125 {
		return .Protocol_Error
	}
	return send_frame(c, .Pong, payload, true)
}

send_close :: proc(c: ^Client, code: u16 = 1000) -> WS_Error {
	buf: [2]u8
	_ = endian.put_u16(buf[:], .Big, code)
	return send_frame(c, .Close, buf[:], true)
}

@(private)
read_exact :: proc(
	c: ^Client,
	dst: []u8,
	deadline: time.Tick,
	has_deadline: bool,
	mid_frame: bool,
) -> WS_Error {
	copied := 0
	for copied < len(dst) {
		avail := c.rx_len - c.rx_pos
		if avail > 0 {
			take := min(avail, len(dst) - copied)
			copy(dst[copied:copied + take], c.rx_buf[c.rx_pos:c.rx_pos + take])
			c.rx_pos += take
			copied += take
			if c.rx_pos == c.rx_len {
				c.rx_pos = 0
				c.rx_len = 0
			}
			continue
		}

		if sync.atomic_load_explicit(&c.closed, .Acquire) {
			return .Closed
		}

		ready, woken, poll_err := poll_readable(c.sock, c.wake_r, deadline, has_deadline)
		if woken {
			return .Interrupted if !sync.atomic_load_explicit(&c.closed, .Acquire) else .Closed
		}
		if poll_err != .None || !ready {
			err := poll_err if poll_err != .None else .Timeout
			// Mid-frame timeout breaks stream alignment; mark client closed to prevent framing corruption.
			if err == .Timeout && (mid_frame || copied > 0) {
				sync.atomic_store_explicit(&c.closed, true, .Release)
			}
			return err
		}

		c.rx_pos = 0
		c.rx_len = 0
		n, recv_err := recv_tcp_retry_eintr(c.sock, c.rx_buf[:])
		if recv_err != nil {
			if recv_err == .Timeout {
				if mid_frame || copied > 0 {
					sync.atomic_store_explicit(&c.closed, true, .Release)
				}
				return .Timeout
			}
			return .Closed if sync.atomic_load_explicit(&c.closed, .Acquire) else .IO_Error
		}
		if n <= 0 {
			sync.atomic_store_explicit(&c.closed, true, .Release)
			return .Closed
		}
		c.rx_len = n
	}
	return .None
}

// Receive one complete (possibly fragmented) WebSocket message into `out`.
// Transparently handles interleaved Ping (auto-Pong), Pong, and Close control frames.
@(require_results)
recv :: proc(
	c: ^Client,
	out: ^[dynamic]u8,
	timeout_ms: int = -1,
) -> (Opcode, WS_Error) {
	if c == nil || !c.connected || sync.atomic_load_explicit(&c.closed, .Acquire) {
		return .Continuation, .Closed
	}
	clear(out)

	has_deadline := timeout_ms >= 0
	deadline := time.Tick{}
	if has_deadline {
		deadline._nsec = time.tick_now()._nsec + i64(timeout_ms) * i64(time.Millisecond)
	}

	in_fragment := false
	msg_opcode := Opcode.Continuation

	for {
		hdr: [2]u8
		if err := read_exact(c, hdr[:], deadline, has_deadline, in_fragment); err != .None {
			return .Continuation, err
		}

		fin := (hdr[0] & 0x80) != 0
		rsv := hdr[0] & 0x70
		op_raw := hdr[0] & 0x0F
		masked := (hdr[1] & 0x80) != 0
		len7 := u64(hdr[1] & 0x7F)

		if rsv != 0 || masked {
			sync.atomic_store_explicit(&c.closed, true, .Release)
			return .Continuation, .Protocol_Error
		}

		payload_len := len7
		if len7 == 126 {
			ext: [2]u8
			if err := read_exact(c, ext[:], deadline, has_deadline, true); err != .None {
				return .Continuation, err
			}
			v, _ := endian.get_u16(ext[:], .Big)
			payload_len = u64(v)
		} else if len7 == 127 {
			ext: [8]u8
			if err := read_exact(c, ext[:], deadline, has_deadline, true); err != .None {
				return .Continuation, err
			}
			v, _ := endian.get_u64(ext[:], .Big)
			if (v & (u64(1) << 63)) != 0 {
				sync.atomic_store_explicit(&c.closed, true, .Release)
				return .Continuation, .Protocol_Error
			}
			payload_len = v
		}

		is_control := (op_raw & 0x08) != 0
		if is_control {
			if !fin || payload_len > 125 {
				sync.atomic_store_explicit(&c.closed, true, .Release)
				return .Continuation, .Protocol_Error
			}
			ctrl: [125]u8
			if payload_len > 0 {
				if err := read_exact(c, ctrl[:int(payload_len)], deadline, has_deadline, true); err != .None {
					return .Continuation, err
				}
			}
			ctrl_payload := ctrl[:int(payload_len)]
			switch Opcode(op_raw) {
			case .Ping:
				_ = send_pong(c, ctrl_payload)
				continue
			case .Pong:
				continue
			case .Close:
				if payload_len == 1 {
					sync.atomic_store_explicit(&c.closed, true, .Release)
					return .Close, .Protocol_Error
				}
				_ = send_close(c, 1000)
				sync.atomic_store_explicit(&c.closed, true, .Release)
				return .Close, .Closed
			case .Continuation, .Text, .Binary:
				sync.atomic_store_explicit(&c.closed, true, .Release)
				return .Continuation, .Protocol_Error
			}
			sync.atomic_store_explicit(&c.closed, true, .Release)
			return .Continuation, .Protocol_Error
		}

		// Data frame: Text, Binary, or Continuation.
		op := Opcode(op_raw)
		if !in_fragment {
			if op != .Text && op != .Binary {
				sync.atomic_store_explicit(&c.closed, true, .Release)
				return .Continuation, .Protocol_Error
			}
			msg_opcode = op
		} else {
			if op != .Continuation {
				sync.atomic_store_explicit(&c.closed, true, .Release)
				return .Continuation, .Protocol_Error
			}
		}

		if payload_len > u64(MAX_FRAME_MESSAGE_BYTES - len(out)) {
			sync.atomic_store_explicit(&c.closed, true, .Release)
			return .Continuation, .Payload_Too_Large
		}

		old_len := len(out)
		new_len := old_len + int(payload_len)
		if resize_err := resize(out, new_len); resize_err != .None {
			return .Continuation, .Alloc_Failed
		}
		if payload_len > 0 {
			if err := read_exact(c, out[old_len:new_len], deadline, has_deadline, true); err != .None {
				return .Continuation, err
			}
		}

		if fin {
			return msg_opcode, .None
		}
		in_fragment = true
	}
}
