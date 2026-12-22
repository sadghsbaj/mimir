#+vet explicit-allocators
package browser_ws

import "core:c"
import "core:fmt"
import "core:mem"
import "core:net"
import "core:strconv"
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
	scheme: string,
	host:   string,
	path:   string,
	port:   int,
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

@(require_results)
parse_url :: proc(raw_url: string) -> (Parsed_URL, WS_Error) {
	sep := strings.index(raw_url, "://")
	if sep <= 0 {
		return {}, .Invalid_URL
	}
	scheme := raw_url[:sep]
	if scheme != "http" && scheme != "ws" {
		return {}, .Invalid_URL
	}
	rest := raw_url[sep + 3:]
	if len(rest) == 0 {
		return {}, .Invalid_URL
	}

	authority := rest
	path := "/"
	if slash := strings.index_byte(rest, '/'); slash >= 0 {
		authority = rest[:slash]
		path = rest[slash:]
	} else if q := strings.index_byte(rest, '?'); q >= 0 {
		authority = rest[:q]
		path = rest[q:]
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
			p, ok := strconv.parse_int(after[1:])
			if !ok || p <= 0 || p > 65535 {
				return {}, .Invalid_URL
			}
			port = p
		}
	} else {
		colon := strings.last_index_byte(authority, ':')
		if colon >= 0 {
			host = authority[:colon]
			port_str := authority[colon + 1:]
			if len(port_str) == 0 {
				return {}, .Invalid_URL
			}
			p, ok := strconv.parse_int(port_str)
			if !ok || p <= 0 || p > 65535 {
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
		scheme = scheme,
		host   = host,
		path   = path,
		port   = port,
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

@(private)
send_all_tcp :: proc(sock: net.TCP_Socket, data: []u8) -> WS_Error {
	off := 0
	for off < len(data) {
		n, err := net.send_tcp(sock, data[off:])
		if err != nil {
			return .IO_Error
		}
		if n <= 0 {
			return .Closed
		}
		off += n
	}
	return .None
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

@(private)
decode_chunked_body :: proc(raw: []u8, allocator: mem.Allocator) -> ([]u8, bool, WS_Error) {
	out, make_err := make([dynamic]u8, 0, min(len(raw), 4096), allocator)
	if make_err != .None {
		return nil, false, .Alloc_Failed
	}

	pos := 0
	for {
		line_end := -1
		for i := pos; i + 1 < len(raw); i += 1 {
			if raw[i] == '\r' && raw[i + 1] == '\n' {
				line_end = i
				break
			}
		}
		if line_end < 0 {
			delete(out)
			return nil, false, .None
		}
		size_str := strings.trim_space(string(raw[pos:line_end]))
		if semi := strings.index_byte(size_str, ';'); semi >= 0 {
			size_str = strings.trim_space(size_str[:semi])
		}
		chunk_len, ok := strconv.parse_int(size_str, 16)
		if !ok || chunk_len < 0 {
			delete(out)
			return nil, false, .Protocol_Error
		}
		pos = line_end + 2
		if chunk_len == 0 {
			if pos + 2 <= len(raw) && raw[pos] == '\r' && raw[pos + 1] == '\n' {
				return out[:], true, .None
			}
			// Wait for trailing CRLF (or accept EOF if caller passed complete stream).
			return out[:], true, .None
		}
		if len(out) + chunk_len > MAX_HTTP_BODY_BYTES {
			delete(out)
			return nil, false, .Payload_Too_Large
		}
		if pos + chunk_len + 2 > len(raw) {
			delete(out)
			return nil, false, .None
		}
		_, app_err := append(&out, ..raw[pos:pos + chunk_len])
		if app_err != .None {
			delete(out)
			return nil, false, .Alloc_Failed
		}
		pos += chunk_len
		if raw[pos] != '\r' || raw[pos + 1] != '\n' {
			delete(out)
			return nil, false, .Protocol_Error
		}
		pos += 2
	}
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

	req := fmt.aprintf(
		"GET %s HTTP/1.1\r\nHost: %s\r\nUser-Agent: mimir-browser/1\r\nConnection: close\r\n\r\n",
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
		n, recv_err := net.recv_tcp(sock, tmp[:])
		if recv_err != nil {
			return {}, .IO_Error
		}
		if n == 0 {
			return {}, .Protocol_Error
		}
		if len(buf) + n > MAX_HTTP_HEADER_BYTES + MAX_HTTP_BODY_BYTES {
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
	status_code, code_ok := strconv.parse_int(code_str)
	if !code_ok || status_code < 100 || status_code > 999 {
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
			if cl, ok := strconv.parse_int(v); ok && cl >= 0 {
				content_length = cl
			}
		} else if ascii_equal_fold(k, "transfer-encoding") {
			if strings.contains(v, "chunked") || strings.contains(v, "Chunked") {
				is_chunked = true
			}
		}
	}

	if content_length > MAX_HTTP_BODY_BYTES {
		return {}, .Payload_Too_Large
	}

	// Read remaining body bytes.
	for {
		body_have := len(buf) - header_end
		if content_length >= 0 && body_have >= content_length {
			break
		}
		if is_chunked {
			decoded, done, cerr := decode_chunked_body(buf[header_end:], allocator)
			if cerr != .None {
				return {}, cerr
			}
			if done {
				return HTTP_Response{
					status_code = status_code,
					body        = decoded,
					allocator   = allocator,
				}, .None
			}
		}

		ready, _, poll_err := poll_readable(sock, -1, deadline, true)
		if poll_err != .None || !ready {
			return {}, poll_err if poll_err != .None else .Timeout
		}
		n, recv_err := net.recv_tcp(sock, tmp[:])
		if recv_err != nil {
			return {}, .IO_Error
		}
		if n == 0 {
			break
		}
		if len(buf) - header_end + n > MAX_HTTP_BODY_BYTES {
			return {}, .Payload_Too_Large
		}
		if _, app_err := append(&buf, ..tmp[:n]); app_err != .None {
			return {}, .Alloc_Failed
		}
	}

	raw_body := buf[header_end:]
	if is_chunked {
		decoded, done, cerr := decode_chunked_body(raw_body, allocator)
		if cerr != .None {
			return {}, cerr
		}
		if !done {
			return {}, .Protocol_Error
		}
		return HTTP_Response{
			status_code = status_code,
			body        = decoded,
			allocator   = allocator,
		}, .None
	}

	final_len := len(raw_body)
	if content_length >= 0 && content_length < final_len {
		final_len = content_length
	}
	out_body, out_err := make([]u8, final_len, allocator)
	if out_err != .None {
		return {}, .Alloc_Failed
	}
	if final_len > 0 {
		copy(out_body, raw_body[:final_len])
	}
	return HTTP_Response{
		status_code = status_code,
		body        = out_body,
		allocator   = allocator,
	}, .None
}
