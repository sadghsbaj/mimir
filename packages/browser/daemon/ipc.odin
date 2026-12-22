#+vet explicit-allocators
package browser_daemon

import "core:c"
import "core:crypto"
import "core:fmt"
import "core:hash/xxhash"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sys/posix"
import "core:time"

// macOS `sockaddr_un.sun_path` is 104 bytes (103 chars + NUL); enforce 103-byte threshold everywhere.
SUN_PATH_MAX_LEN :: 103
MAX_IPC_FRAME_BYTES :: 8 * 1024 * 1024
TOKEN_RAW_BYTES :: 16 // 128-bit random token -> 32 hex chars

Daemon_Error :: enum u8 {
	None = 0,
	Invalid_Argument,
	Socket_Failed,
	Bind_Failed,
	Connect_Failed,
	Auth_Failed,
	Peer_UID_Mismatch,
	Timeout,
	IO_Error,
	Frame_Too_Large,
	Protocol_Error,
	Spawn_Failed,
	State_Not_Found,
	Alloc_Failed,
}

// Generate a 128-bit cryptographically random hex token (32 lowercase hex chars).
@(require_results)
generate_token :: proc(allocator: mem.Allocator) -> (string, Daemon_Error) {
	raw: [TOKEN_RAW_BYTES]u8
	crypto.rand_bytes(raw[:])
	hex := "0123456789abcdef"
	buf, err := make([]u8, TOKEN_RAW_BYTES * 2, allocator)
	if err != .None {
		return "", .Alloc_Failed
	}
	for b, i in raw {
		buf[i * 2] = hex[(b >> 4) & 0xF]
		buf[i * 2 + 1] = hex[b & 0xF]
	}
	return string(buf), .None
}

// Constant-time 128-bit token verification via `core:crypto.compare_constant_time`.
@(require_results)
verify_token_constant_time :: proc(expected, provided: string) -> bool {
	if len(expected) == 0 || len(expected) != len(provided) {
		return false
	}
	return crypto.compare_constant_time(transmute([]u8)expected, transmute([]u8)provided) == 1
}

@(require_results)
sanitize_session_name :: proc(raw: string, allocator: mem.Allocator) -> string {
	s := strings.trim_space(raw)
	if len(s) == 0 {
		c, _ := strings.clone("default", allocator)
		return c
	}
	b := strings.builder_make(0, len(s), allocator)
	defer strings.builder_destroy(&b)
	for i in 0 ..< len(s) {
		ch := s[i]
		if (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '-' || ch == '_' {
			strings.write_byte(&b, ch)
		} else {
			strings.write_byte(&b, '_')
		}
	}
	res := strings.to_string(b)
	if len(res) == 0 {
		c, _ := strings.clone("default", allocator)
		return c
	}
	c, _ := strings.clone(res, allocator)
	return c
}

// Resolve AF_UNIX socket path with strict 103-byte `sun_path` threshold.
// If `<workspace>/.mimir/cache/e2e/daemon-<session>.sock` exceeds 103 bytes, falls back to
// a deterministic hashed runtime socket under `$XDG_RUNTIME_DIR` or `/tmp` (guaranteed <= 103B).
@(require_results)
resolve_socket_path :: proc(
	workspace_root: string,
	session_name: string,
	allocator: mem.Allocator,
) -> (sock_path: string, used_fallback: bool, err: Daemon_Error) {
	sess := sanitize_session_name(session_name, allocator)
	defer delete(sess, allocator)

	ws := workspace_root
	owns_ws := false
	if len(ws) == 0 {
		cwd, cerr := os.get_working_directory(allocator)
		if cerr != nil {
			return "", false, .IO_Error
		}
		ws = cwd
		owns_ws = true
	}
	defer if owns_ws {
		delete(ws, allocator)
	}

	sock_name := fmt.aprintf("daemon-%s.sock", sess, allocator = allocator)
	defer delete(sock_name, allocator)

	primary, jerr := filepath.join({ws, ".mimir", "cache", "e2e", sock_name}, allocator)
	if jerr != .None {
		return "", false, .Alloc_Failed
	}
	if len(primary) <= SUN_PATH_MAX_LEN {
		return primary, false, .None
	}
	delete(primary, allocator)

	// Runtime hash fallback when primary path exceeds 103-byte sun_path ceiling.
	hash_in, herr := strings.concatenate({ws, "\x00", sess}, allocator)
	if herr != .None {
		return "", true, .Alloc_Failed
	}
	digest := xxhash.XXH3_64(transmute([]u8)hash_in)
	delete(hash_in, allocator)

	uid := u32(posix.geteuid())
	short_name := fmt.aprintf("mimir-e2e-%d-%016x.sock", uid, digest, allocator = allocator)
	defer delete(short_name, allocator)

	if xdg_rt, has_rt := os.lookup_env_alloc("XDG_RUNTIME_DIR", allocator); has_rt {
		defer delete(xdg_rt, allocator)
		if len(xdg_rt) > 0 && os.is_directory(xdg_rt) {
			cand, cjerr := filepath.join({xdg_rt, short_name}, allocator)
			if cjerr == .None {
				if len(cand) <= SUN_PATH_MAX_LEN {
					return cand, true, .None
				}
				delete(cand, allocator)
			}
		}
	}

	fallback, fjerr := filepath.join({"/tmp", short_name}, allocator)
	if fjerr != .None {
		return "", true, .Alloc_Failed
	}
	return fallback, true, .None
}

@(private)
build_sockaddr_un :: proc(sock_path: string) -> (addr: posix.sockaddr_un, addr_len: posix.socklen_t, ok: bool) {
	if len(sock_path) == 0 || len(sock_path) > SUN_PATH_MAX_LEN || len(sock_path) >= len(addr.sun_path) {
		return {}, 0, false
	}
	addr.sun_family = .UNIX
	for i in 0 ..< len(sock_path) {
		addr.sun_path[i] = c.char(sock_path[i])
	}
	addr.sun_path[len(sock_path)] = 0
	when ODIN_OS == .Darwin || ODIN_OS == .FreeBSD || ODIN_OS == .NetBSD || ODIN_OS == .OpenBSD {
		addr.sun_len = c.uchar(size_of(posix.sockaddr_un))
	}
	return addr, posix.socklen_t(size_of(posix.sockaddr_un)), true
}

@(private)
set_fd_cloexec :: proc(fd: posix.FD) {
	if fd >= 0 {
		_ = posix.fcntl(fd, .SETFD, c.int(posix.FD_CLOEXEC))
	}
}

@(private)
set_fd_nonblock :: proc(fd: posix.FD) {
	if fd >= 0 {
		flags := posix.fcntl(fd, .GETFL)
		if flags >= 0 {
			_ = posix.fcntl(fd, .SETFL, flags | c.int(posix.O_NONBLOCK))
		}
	}
}

// Create, bind, chmod 0600, and listen on an AF_UNIX stream socket.
@(require_results)
unix_listen :: proc(sock_path: string, allocator: mem.Allocator) -> (posix.FD, Daemon_Error) {
	if len(sock_path) == 0 || len(sock_path) > SUN_PATH_MAX_LEN {
		return -1, .Invalid_Argument
	}

	parent := filepath.dir(sock_path)
	if len(parent) > 0 && parent != "." && !os.is_directory(parent) {
		if mk_err := os.make_directory_all(parent, os.perm(0o700)); mk_err != nil && !os.is_directory(parent) {
			return -1, .Bind_Failed
		}
	}

	path_c, cerr := strings.clone_to_cstring(sock_path, allocator)
	if cerr != .None {
		return -1, .Alloc_Failed
	}
	defer delete(path_c, allocator)

	// Remove any stale socket file before bind.
	_ = posix.unlink(path_c)

	fd := posix.socket(.UNIX, .STREAM)
	if fd < 0 {
		return -1, .Socket_Failed
	}
	set_fd_cloexec(fd)

	addr, addr_len, ok := build_sockaddr_un(sock_path)
	if !ok {
		_ = posix.close(fd)
		return -1, .Invalid_Argument
	}

	if posix.bind(fd, (^posix.sockaddr)(&addr), addr_len) != .OK {
		_ = posix.close(fd)
		return -1, .Bind_Failed
	}

	// Enforce owner-only 0600 permissions immediately on the socket path.
	if posix.chmod(path_c, {.IRUSR, .IWUSR}) != .OK {
		_ = posix.close(fd)
		_ = posix.unlink(path_c)
		return -1, .Bind_Failed
	}

	if posix.listen(fd, 16) != .OK {
		_ = posix.close(fd)
		_ = posix.unlink(path_c)
		return -1, .Bind_Failed
	}

	return fd, .None
}

// Connect to an AF_UNIX stream socket.
@(require_results)
unix_connect :: proc(sock_path: string) -> (posix.FD, Daemon_Error) {
	addr, addr_len, ok := build_sockaddr_un(sock_path)
	if !ok {
		return -1, .Invalid_Argument
	}
	fd := posix.socket(.UNIX, .STREAM)
	if fd < 0 {
		return -1, .Socket_Failed
	}
	set_fd_cloexec(fd)
	if posix.connect(fd, (^posix.sockaddr)(&addr), addr_len) != .OK {
		_ = posix.close(fd)
		return -1, .Connect_Failed
	}
	return fd, .None
}

// Verify peer UID on Linux using SO_PEERCRED (level=SOL_SOCKET, opt=17).
// On Darwin/BSD, relies on 0600 socket permissions + mandatory 128-bit constant-time token.
@(require_results)
verify_peer_uid :: proc(client_fd: posix.FD) -> bool {
	when ODIN_OS == .Linux {
		Linux_UCred :: struct {
			pid: i32,
			uid: u32,
			gid: u32,
		}
		SO_PEERCRED :: posix.Sock_Option(17)
		cred: Linux_UCred
		cred_len := posix.socklen_t(size_of(Linux_UCred))
		if posix.getsockopt(
			client_fd,
			c.int(posix.SOL_SOCKET),
			SO_PEERCRED,
			&cred,
			&cred_len,
		) != .OK {
			return false
		}
		return cred.uid == u32(posix.geteuid())
	} else {
		_ = client_fd
		return true
	}
}

// Write a complete newline-delimited frame to a Unix socket with timeout.
ipc_write_line :: proc(fd: posix.FD, payload: string, timeout_ms: int) -> Daemon_Error {
	if fd < 0 {
		return .IO_Error
	}
	eff := timeout_ms if timeout_ms > 0 else 5000
	deadline := time.Tick{
		_nsec = time.tick_now()._nsec + i64(eff) * i64(time.Millisecond),
	}

	write_slice :: proc(fd: posix.FD, data: []u8, deadline: time.Tick) -> Daemon_Error {
		off := 0
		for off < len(data) {
			now := time.tick_now()
			if now._nsec >= deadline._nsec {
				return .Timeout
			}
			rem_ms := int(time.tick_diff(now, deadline) / time.Millisecond)
			if rem_ms <= 0 {
				rem_ms = 1
			}
			pfd := [1]posix.pollfd{{fd = fd, events = {.OUT}}}
			rc := posix.poll(&pfd[0], 1, c.int(min(rem_ms, 500)))
			if rc < 0 {
				if posix.errno() == .EINTR {
					continue
				}
				return .IO_Error
			}
			if rc == 0 {
				continue
			}
			rem := len(data) - off
			n := posix.write(fd, &data[off], c.size_t(rem))
			if n < 0 {
				if posix.errno() == .EINTR || posix.errno() == .EAGAIN {
					continue
				}
				return .IO_Error
			}
			if n == 0 {
				return .IO_Error
			}
			off += int(n)
		}
		return .None
	}

	if len(payload) > 0 {
		if err := write_slice(fd, transmute([]u8)payload, deadline); err != .None {
			return err
		}
	}
	nl := [1]u8{'\n'}
	return write_slice(fd, nl[:], deadline)
}

// Read one newline-delimited frame from a Unix socket up to MAX_IPC_FRAME_BYTES with timeout.
@(require_results)
ipc_read_line :: proc(
	fd: posix.FD,
	timeout_ms: int,
	allocator: mem.Allocator,
) -> (string, Daemon_Error) {
	if fd < 0 {
		return "", .IO_Error
	}
	eff := timeout_ms if timeout_ms > 0 else 5000
	deadline := time.Tick{
		_nsec = time.tick_now()._nsec + i64(eff) * i64(time.Millisecond),
	}

	buf, merr := make([dynamic]u8, 0, 1024, allocator)
	if merr != .None {
		return "", .Alloc_Failed
	}

	tmp: [2048]u8 = ---
	for {
		now := time.tick_now()
		if now._nsec >= deadline._nsec {
			delete(buf)
			return "", .Timeout
		}
		rem_ms := int(time.tick_diff(now, deadline) / time.Millisecond)
		if rem_ms <= 0 {
			rem_ms = 1
		}
		pfd := [1]posix.pollfd{{fd = fd, events = {.IN}}}
		rc := posix.poll(&pfd[0], 1, c.int(min(rem_ms, 200)))
		if rc < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			delete(buf)
			return "", .IO_Error
		}
		if rc == 0 {
			continue
		}
		n := posix.read(fd, &tmp[0], c.size_t(len(tmp)))
		if n < 0 {
			if posix.errno() == .EINTR || posix.errno() == .EAGAIN {
				continue
			}
			delete(buf)
			return "", .IO_Error
		}
		if n == 0 {
			if len(buf) == 0 {
				delete(buf)
				return "", .IO_Error
			}
			return string(buf[:]), .None
		}
		chunk := tmp[:int(n)]
		for b in chunk {
			if b == '\n' {
				return string(buf[:]), .None
			}
			if len(buf) >= MAX_IPC_FRAME_BYTES {
				delete(buf)
				return "", .Frame_Too_Large
			}
			if _, aerr := append(&buf, b); aerr != .None {
				delete(buf)
				return "", .Alloc_Failed
			}
		}
	}
}
