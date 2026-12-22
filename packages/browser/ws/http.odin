#+vet explicit-allocators
package browser_ws

import "core:c"
import "core:fmt"
import "core:mem"
import "core:net"
import "core:strings"
import "core:sys/posix"
import "core:time"

MAX_HTTP_HEADER_BYTES :: 64 * 1024
MAX_HTTP_BODY_BYTES :: 16 * 1024 * 1024

WS_Error :: enum u8 {
	None = 0,
	Invalid_URL,
	Non_Loopback_Host,
	Connect_Failed,
	Timeout,
	Handshake_Failed,
	Protocol_Error,
	Payload_Too_Large,
	Closed,
	IO_Error,
	Interrupted,
	Alloc_Failed,
}

Parsed_URL :: struct {
	scheme:      string,
	host:        string,
	path:        string,
	port:        int,
	prepend_bar: bool, // True when query-only path (`?x=1`) needs leading `/` on the wire.
}

HTTP_Response :: struct {
	status_code: int,
	body:        []u8,
	allocator:   mem.Allocator,
}

http_response_destroy :: proc(resp: ^HTTP_Response) {
	if resp == nil {
		return
	}
	if len(resp.body) > 0 && resp.allocator.procedure != nil {
		delete(resp.body, resp.allocator)
	}
	resp.body = nil
}

@(require_results)
is_loopback_host :: proc "contextless" (host: string) -> bool {
	if host == "127.0.0.1" || host == "::1" || host == "[::1]" {
		return true
	}
	if len(host) != 9 {
		return false
	}
	target := "localhost"
	for i in 0 ..< 9 {
		b := host[i]
		if b >= 'A' && b <= 'Z' {
			b += 32
		}
		if b != target[i] {
			return false
		}
	}
	return true
}

// Strict unsigned base-10 ASCII integer parser (digits 0..9 only, no sign/underscores, overflow safe).
@(private, require_results)
parse_strict_dec_int :: proc "contextless" (s: string, max_val: int) -> (int, bool) {
	if len(s) == 0 {
		return 0, false
	}
	val := 0
	for i in 0 ..< len(s) {
		ch := s[i]
		if ch < '0' || ch > '9' {
			return 0, false
		}
		d := int(ch - '0')
		if val > (max_val - d) / 10 {
			return 0, false
		}
		val = val * 10 + d
	}
	return val, true
}

// Strict unsigned base-16 ASCII integer parser (0-9, a-f, A-F only, no sign/underscores, overflow safe).
@(private, require_results)
parse_strict_hex_int :: proc "contextless" (s: string, max_val: int) -> (int, bool) {
	if len(s) == 0 {
		return 0, false
	}
	val := 0
	for i in 0 ..< len(s) {
		ch := s[i]
		d: int
		if ch >= '0' && ch <= '9' {
			d = int(ch - '0')
		} else if ch >= 'a' && ch <= 'f' {
			d = 10 + int(ch - 'a')
		} else if ch >= 'A' && ch <= 'F' {
			d = 10 + int(ch - 'A')
		} else {
			return 0, false
		}
		if val > (max_val - d) / 16 {
			return 0, false
		}
		val = val * 16 + d
	}
	return val, true
}

@(require_results)
parse_url :: proc(raw_url: string) -> (Parsed_URL, WS_Error) {
	if len(raw_url) == 0 {
		return {}, .Invalid_URL
	}
	// Reject any control char, whitespace (<= 0x20), or non-ASCII/DEL (>= 0x7F) to block CRLF injection.
	for i in 0 ..< len(raw_url) {
		b := raw_url[i]
		if b <= 0x20 || b >= 0x7F {
			return {}, .Invalid_URL
		}
	}

	// Strip RFC 3986 fragment (`#...`) before extracting request-target.
	clean_url := raw_url
	if hash := strings.index_byte(clean_url, '#'); hash >= 0 {
		clean_url = clean_url[:hash]
	}

	sep := strings.index(clean_url, "://")
	if sep <= 0 {
		return {}, .Invalid_URL
	}
	scheme := clean_url[:sep]
	if scheme != "http" && scheme != "ws" {
		return {}, .Invalid_URL
	}
	rest := clean_url[sep + 3:]
	if len(rest) == 0 {
		return {}, .Invalid_URL
	}

	authority := rest
	path := "/"
	prepend_bar := false
	slash := strings.index_byte(rest, '/')
	qmark := strings.index_byte(rest, '?')
	if slash >= 0 && (qmark < 0 || slash < qmark) {
		authority = rest[:slash]
		path = rest[slash:]
	} else if qmark >= 0 {
		authority = rest[:qmark]
		path = rest[qmark:]
		prepend_bar = true
	}
	if len(authority) == 0 {
		return {}, .Invalid_URL
	}

	host: string
	port := 80
	if authority[0] == '[' {
		close_idx := strings.index_byte(authority, ']')
		if close_idx < 0 {
			return {}, .Invalid_URL
		}
		host = authority[1:close_idx]
		after := authority[close_idx + 1:]
		if len(after) > 0 {
			if after[0] != ':' || len(after) == 1 {
				return {}, .Invalid_URL
			}
			p, ok := parse_strict_dec_int(after[1:], 65535)
			if !ok || p <= 0 {
				return {}, .Invalid_URL
			}
			port = p
		}
	} else {
		colon := strings.last_index_byte(authority, ':')
		if colon >= 0 {
			host = authority[:colon]
			port_str := authority[colon + 1:]
			p, ok := parse_strict_dec_int(port_str, 65535)
			if !ok || p <= 0 {
				return {}, .Invalid_URL
			}
			port = p
		} else {
			host = authority
		}
	}

	if len(host) == 0 {
		return {}, .Invalid_URL
	}
	if !is_loopback_host(host) {
		return {}, .Non_Loopback_Host
	}
	return Parsed_URL{
		scheme      = scheme,
		host        = host,
		path        = path,
		port        = port,
		prepend_bar = prepend_bar,
	}, .None
}

@(private)
set_fd_cloexec :: proc(fd: posix.FD) {
	if fd < 0 {
		return
	}
	_ = posix.fcntl(fd, .SETFD, c.int(posix.FD_CLOEXEC))
}

@(private)
set_fd_nonblock :: proc(fd: posix.FD) {
	if fd < 0 {
		return
	}
	flags := posix.fcntl(fd, .GETFL)
	if flags >= 0 {
		_ = posix.fcntl(fd, .SETFL, flags | c.int(posix.O_NONBLOCK))
	}
}

@(private)
remaining_ms :: proc(deadline: time.Tick) -> int {
	now := time.tick_now()
	if now._nsec >= deadline._nsec {
		return 0
	}
	diff := time.tick_diff(now, deadline)
	ms := int(diff / time.Millisecond)
	if ms == 0 && diff > 0 {
		return 1
	}
	return ms
}

@(private)
poll_readable :: proc(
	sock: net.TCP_Socket,
	wake_r: posix.FD,
	deadline: time.Tick,
	has_deadline: bool,
) -> (ready: bool, woken: bool, err: WS_Error) {
	for {
		timeout_ms := c.int(-1)
		if has_deadline {
			rem := remaining_ms(deadline)
			if rem <= 0 {
				return false, false, .Timeout
			}
			if rem > 60_000 {
				timeout_ms = 60_000
			} else {
				timeout_ms = c.int(rem)
			}
		}

		fds: [2]posix.pollfd
		nfds: posix.nfds_t = 1
		fds[0] = posix.pollfd{
			fd     = posix.FD(i32(sock)),
			events = {.IN},
		}
		if wake_r >= 0 {
			fds[1] = posix.pollfd{
				fd     = wake_r,
				events = {.IN},
			}
			nfds = 2
		}

		rc := posix.poll(&fds[0], nfds, timeout_ms)
		if rc < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			return false, false, .IO_Error
		}
		if rc == 0 {
			if has_deadline && remaining_ms(deadline) <= 0 {
				return false, false, .Timeout
			}
			continue
		}
		if nfds == 2 && (.IN in fds[1].revents || .HUP in fds[1].revents || .ERR in fds[1].revents) {
			return false, true, .Interrupted
		}
		if .NVAL in fds[0].revents {
			return false, false, .Closed
		}
		if .IN in fds[0].revents || .HUP in fds[0].revents || .ERR in fds[0].revents {
			return true, false, .None
		}
	}
}

@(private)
dial_endpoint :: proc(ep: net.Endpoint, timeout_ms: int) -> (net.TCP_Socket, WS_Error) {
	sock, err := net.dial_tcp_from_endpoint(ep)
	if err != nil {
		return {}, .Connect_Failed
	}
	set_fd_cloexec(posix.FD(i32(sock)))
	if timeout_ms > 0 {
		dur := time.Duration(timeout_ms) * time.Millisecond
		_ = net.set_option(sock, .Send_Timeout, dur)
		_ = net.set_option(sock, .Receive_Timeout, dur)
	}
	return sock, .None
}

@(require_results)
dial_loopback_tcp :: proc(host: string, port: int, timeout_ms: int) -> (net.TCP_Socket, WS_Error) {
	if !is_loopback_host(host) {
		return {}, .Non_Loopback_Host
	}
	if port <= 0 || port > 65535 {
		return {}, .Invalid_URL
	}

	if host == "127.0.0.1" {
		return dial_endpoint(net.Endpoint{address = net.IP4_Loopback, port = port}, timeout_ms)
	}
	if host == "::1" || host == "[::1]" {
		return dial_endpoint(net.Endpoint{address = net.IP6_Loopback, port = port}, timeout_ms)
	}

	// "localhost": try IPv4 127.0.0.1 first, then IPv6 ::1.
	sock4, err4 := dial_endpoint(net.Endpoint{address = net.IP4_Loopback, port = port}, timeout_ms)
	if err4 == .None {
		return sock4, .None
	}
	return dial_endpoint(net.Endpoint{address = net.IP6_Loopback, port = port}, timeout_ms)
}

// Send all bytes on TCP socket, cleanly retrying EINTR (.Interrupted) and partial writes.
@(private)
send_all_tcp :: proc(sock: net.TCP_Socket, data: []u8) -> WS_Error {
	off := 0
	for off < len(data) {
		n, err := net.send_tcp(sock, data[off:])
		if n > 0 {
			off += n
		}
		if err != nil {
			if err == .Interrupted {
				continue
			}
			if err == .Timeout {
				return .Timeout
			}
			if err == .Connection_Closed {
				return .Closed
			}
			return .IO_Error
		}
		if n <= 0 {
			return .Closed
		}
	}
	return .None
}

// Receive bytes on TCP socket, cleanly retrying EINTR (.Interrupted).
@(private)
recv_tcp_retry_eintr :: proc(sock: net.TCP_Socket, dst: []u8) -> (int, net.TCP_Recv_Error) {
	for {
		n, err := net.recv_tcp(sock, dst)
		if err == .Interrupted {
			continue
		}
		return n, err
	}
}

@(private)
ascii_equal_fold :: proc "contextless" (a, b: string) -> bool {
	if len(a) != len(b) {
		return false
	}
	for i in 0 ..< len(a) {
		ca := a[i]
		cb := b[i]
		if ca >= 'A' && ca <= 'Z' {
			ca += 32
		}
		if cb >= 'A' && cb <= 'Z' {
			cb += 32
		}
		if ca != cb {
			return false
		}
	}
	return true
}

@(private)
ascii_contains_fold :: proc "contextless" (haystack, needle: string) -> bool {
	if len(needle) == 0 {
		return true
	}
	if len(needle) > len(haystack) {
		return false
	}
	for i := 0; i <= len(haystack) - len(needle); i += 1 {
		if ascii_equal_fold(haystack[i:i + len(needle)], needle) {
			return true
		}
	}
	return false
}

@(private)
find_crlfcrlf :: proc "contextless" (buf: []u8) -> int {
	if len(buf) < 4 {
		return -1
	}
	for i := 0; i <= len(buf) - 4; i += 1 {
		if buf[i] == '\r' && buf[i + 1] == '\n' && buf[i + 2] == '\r' && buf[i + 3] == '\n' {
			return i + 4
		}
	}
	return -1
}

// Incremental O(N) RFC 9112 chunked transfer-coding decoder with overflow-safe subtraction guards.
@(private = "file")
Chunked_State :: enum u8 {
	Size_Line = 0,
	Chunk_Data,
	Chunk_CRLF,
	Trailers,
	Done,
}

@(private = "file")
Chunked_Decoder :: struct {
	state:      Chunked_State,
	pos:        int, // Offset into raw body slice
	chunk_rem:  int, // Remaining bytes in current chunk
	out:        [dynamic]u8,
}

@(private = "file")
chunked_decoder_advance :: proc(dec: ^Chunked_Decoder, raw: []u8) -> WS_Error {
	for dec.state != .Done {
		switch dec.state {
		case .Size_Line:
			line_end := -1
			for i := dec.pos; i + 1 < len(raw); i += 1 {
				if raw[i] == '\r' && raw[i + 1] == '\n' {
					line_end = i
					break
				}
			}
			if line_end < 0 {
				if len(raw) - dec.pos > 1024 {
					return .Protocol_Error
				}
				return .None
			}
			size_str := strings.trim_space(string(raw[dec.pos:line_end]))
			if semi := strings.index_byte(size_str, ';'); semi >= 0 {
				size_str = strings.trim_space(size_str[:semi])
			}
			chunk_len, ok := parse_strict_hex_int(size_str, MAX_HTTP_BODY_BYTES)
			if !ok {
				return .Protocol_Error
			}
			if chunk_len > MAX_HTTP_BODY_BYTES - len(dec.out) {
				return .Payload_Too_Large
			}
			dec.pos = line_end + 2
			if chunk_len == 0 {
				dec.state = .Trailers
			} else {
				dec.chunk_rem = chunk_len
				dec.state = .Chunk_Data
			}

		case .Chunk_Data:
			avail := len(raw) - dec.pos
			if avail <= 0 {
				return .None
			}
			take := min(avail, dec.chunk_rem)
			if _, app_err := append(&dec.out, ..raw[dec.pos:dec.pos + take]); app_err != .None {
				return .Alloc_Failed
			}
			dec.pos += take
			dec.chunk_rem -= take
			if dec.chunk_rem == 0 {
				dec.state = .Chunk_CRLF
			}

		case .Chunk_CRLF:
			if len(raw) - dec.pos < 2 {
				return .None
			}
			if raw[dec.pos] != '\r' || raw[dec.pos + 1] != '\n' {
				return .Protocol_Error
			}
			dec.pos += 2
			dec.state = .Size_Line

		case .Trailers:
			// Consume trailer header lines until empty CRLF line.
			for {
				if len(raw) - dec.pos < 2 {
					return .None
				}
				if raw[dec.pos] == '\r' && raw[dec.pos + 1] == '\n' {
					dec.pos += 2
					dec.state = .Done
					return .None
				}
				line_end := -1
				for i := dec.pos; i + 1 < len(raw); i += 1 {
					if raw[i] == '\r' && raw[i + 1] == '\n' {
						line_end = i
						break
					}
				}
				if line_end < 0 {
					if len(raw) - dec.pos > MAX_HTTP_HEADER_BYTES {
						return .Protocol_Error
					}
					return .None
				}
				dec.pos = line_end + 2
			}

		case .Done:
			return .None
		}
	}
	return .None
}

@(require_results)
http_get :: proc(
	raw_url: string,
	timeout_ms: int,
	allocator: mem.Allocator,
) -> (HTTP_Response, WS_Error) {
	parsed, url_err := parse_url(raw_url)
	if url_err != .None {
		return {}, url_err
	}
	if parsed.scheme != "http" {
		return {}, .Invalid_URL
	}

	eff_timeout := timeout_ms if timeout_ms > 0 else 5000
	deadline := time.Tick{
		_nsec = time.tick_now()._nsec + i64(eff_timeout) * i64(time.Millisecond),
	}

	sock, dial_err := dial_loopback_tcp(parsed.host, parsed.port, eff_timeout)
	if dial_err != .None {
		return {}, dial_err
	}
	defer net.close(sock)

	host_hdr := fmt.aprintf(
		"[%s]:%d" if strings.index_byte(parsed.host, ':') >= 0 else "%s:%d",
		parsed.host,
		parsed.port,
		allocator = allocator,
	)
	defer delete(host_hdr, allocator)

	req_prefix := "/" if parsed.prepend_bar else ""
	req := fmt.aprintf(
		"GET %s%s HTTP/1.1\r\nHost: %s\r\nUser-Agent: mimir-browser/1\r\nAccept-Encoding: identity\r\nConnection: close\r\n\r\n",
		req_prefix,
		parsed.path,
		host_hdr,
		allocator = allocator,
	)
	defer delete(req, allocator)

	if send_err := send_all_tcp(sock, transmute([]u8)req); send_err != .None {
		return {}, send_err
	}

	buf, buf_err := make([dynamic]u8, 0, 4096, allocator)
	if buf_err != .None {
		return {}, .Alloc_Failed
	}
	defer delete(buf)

	header_end := -1
	tmp: [4096]u8 = ---
	for header_end < 0 {
		ready, _, poll_err := poll_readable(sock, -1, deadline, true)
		if poll_err != .None || !ready {
			return {}, poll_err if poll_err != .None else .Timeout
		}
		n, recv_err := recv_tcp_retry_eintr(sock, tmp[:])
		if recv_err != nil {
			return {}, .IO_Error
		}
		if n == 0 {
			return {}, .Protocol_Error
		}
		if n > (MAX_HTTP_HEADER_BYTES + MAX_HTTP_BODY_BYTES) - len(buf) {
			return {}, .Payload_Too_Large
		}
		if _, app_err := append(&buf, ..tmp[:n]); app_err != .None {
			return {}, .Alloc_Failed
		}
		header_end = find_crlfcrlf(buf[:])
		if header_end < 0 && len(buf) > MAX_HTTP_HEADER_BYTES {
			return {}, .Payload_Too_Large
		}
	}

	header_text := string(buf[:header_end - 4])
	lines := strings.split(header_text, "\r\n", allocator)
	defer delete(lines, allocator)
	if len(lines) == 0 {
		return {}, .Protocol_Error
	}

	// Status line: HTTP/1.1 200 OK
	status_line := lines[0]
	sp1 := strings.index_byte(status_line, ' ')
	if sp1 < 0 || !strings.has_prefix(status_line, "HTTP/") {
		return {}, .Protocol_Error
	}
	rest_status := strings.trim_left_space(status_line[sp1 + 1:])
	sp2 := strings.index_byte(rest_status, ' ')
	code_str := rest_status[:sp2] if sp2 >= 0 else rest_status
	if len(code_str) != 3 {
		return {}, .Protocol_Error
	}
	status_code, code_ok := parse_strict_dec_int(code_str, 999)
	if !code_ok || status_code < 100 {
		return {}, .Protocol_Error
	}

	content_length := -1
	is_chunked := false
	for i in 1 ..< len(lines) {
		colon := strings.index_byte(lines[i], ':')
		if colon <= 0 {
			continue
		}
		k := strings.trim_space(lines[i][:colon])
		v := strings.trim_space(lines[i][colon + 1:])
		if ascii_equal_fold(k, "content-length") {
			cl, ok := parse_strict_dec_int(v, MAX_HTTP_BODY_BYTES)
			if !ok {
				return {}, .Protocol_Error
			}
			content_length = cl
		} else if ascii_equal_fold(k, "transfer-encoding") {
			if ascii_contains_fold(v, "chunked") {
				is_chunked = true
			}
		}
	}

	// RFC 9112: Transfer-Encoding takes precedence over Content-Length.
	if is_chunked {
		content_length = -1
	}

	if is_chunked {
		out_dyn, omerr := make([dynamic]u8, 0, 1024, allocator)
		if omerr != .None {
			return {}, .Alloc_Failed
		}
		dec := Chunked_Decoder{state = .Size_Line, out = out_dyn}
		defer delete(dec.out)
		if cerr := chunked_decoder_advance(&dec, buf[header_end:]); cerr != .None {
			return {}, cerr
		}
		for dec.state != .Done {
			ready, _, poll_err := poll_readable(sock, -1, deadline, true)
			if poll_err != .None || !ready {
				return {}, poll_err if poll_err != .None else .Timeout
			}
			n, recv_err := recv_tcp_retry_eintr(sock, tmp[:])
			if recv_err != nil {
				return {}, .IO_Error
			}
			if n == 0 {
				// Truncated chunked stream without final `0\r\n\r\n`.
				return {}, .Protocol_Error
			}
			if n > (MAX_HTTP_BODY_BYTES + MAX_HTTP_HEADER_BYTES) - (len(buf) - header_end) {
				return {}, .Payload_Too_Large
			}
			if _, app_err := append(&buf, ..tmp[:n]); app_err != .None {
				return {}, .Alloc_Failed
			}
			if cerr := chunked_decoder_advance(&dec, buf[header_end:]); cerr != .None {
				return {}, cerr
			}
		}
		body_copy: []u8 = nil
		if len(dec.out) > 0 {
			copy_buf, cerr := make([]u8, len(dec.out), allocator)
			if cerr != .None {
				return {}, .Alloc_Failed
			}
			copy(copy_buf, dec.out[:])
			body_copy = copy_buf
		}
		return HTTP_Response{
			status_code = status_code,
			body        = body_copy,
			allocator   = allocator,
		}, .None
	}

	// Fixed Content-Length or read-until-EOF body.
	for {
		body_have := len(buf) - header_end
		if content_length >= 0 && body_have >= content_length {
			break
		}

		ready, _, poll_err := poll_readable(sock, -1, deadline, true)
		if poll_err != .None || !ready {
			return {}, poll_err if poll_err != .None else .Timeout
		}
		n, recv_err := recv_tcp_retry_eintr(sock, tmp[:])
		if recv_err != nil {
			return {}, .IO_Error
		}
		if n == 0 {
			if content_length >= 0 && (len(buf) - header_end) < content_length {
				return {}, .Protocol_Error
			}
			break
		}
		if n > MAX_HTTP_BODY_BYTES - (len(buf) - header_end) {
			return {}, .Payload_Too_Large
		}
		if _, app_err := append(&buf, ..tmp[:n]); app_err != .None {
			return {}, .Alloc_Failed
		}
	}

	raw_body := buf[header_end:]
	final_len := len(raw_body)
	if content_length >= 0 && content_length < final_len {
		final_len = content_length
	}
	out_body: []u8 = nil
	if final_len > 0 {
		b, out_err := make([]u8, final_len, allocator)
		if out_err != .None {
			return {}, .Alloc_Failed
		}
		copy(b, raw_body[:final_len])
		out_body = b
	}
	return HTTP_Response{
		status_code = status_code,
		body        = out_body,
		allocator   = allocator,
	}, .None
}
