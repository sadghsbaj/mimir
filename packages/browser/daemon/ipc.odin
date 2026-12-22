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
MAX_SESSION_NAME_LEN :: 64

LOCK_EX :: c.int(2)
LOCK_NB :: c.int(4)
LOCK_UN :: c.int(8)

when ODIN_OS == .Darwin {
	foreign import _daemon_libc "system:System"
} else {
	foreign import _daemon_libc "system:c"
}

foreign _daemon_libc {
	@(link_name = "flock")
	_posix_flock :: proc(fd: posix.FD, operation: c.int) -> c.int ---
}

when ODIN_OS == .Darwin || ODIN_OS == .FreeBSD || ODIN_OS == .OpenBSD || ODIN_OS == .NetBSD {
	foreign _daemon_libc {
		@(link_name = "getpeereid")
		_posix_getpeereid :: proc(fd: posix.FD, euid: ^posix.uid_t, egid: ^posix.gid_t) -> c.int ---
	}
}

when ODIN_OS == .Linux {
	foreign _daemon_libc {
		@(link_name = "pipe2")
		_linux_pipe2 :: proc(fds: ^[2]posix.FD, flags: c.int) -> c.int ---
	}
}

Daemon_Error :: enum u8 {
	None = 0,
	Invalid_Argument,
	Socket_Failed,
	Bind_Failed,
	Connect_Failed,
	Already_Running,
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

// A-P0-12: Ignore SIGPIPE process-wide so peer disconnects never terminate the daemon or client.
ignore_sigpipe :: proc() {
	_ = posix.sigignore(.SIGPIPE)
}

set_socket_nosigpipe :: proc(fd: posix.FD) {
	when ODIN_OS == .Darwin {
		if fd >= 0 {
			SO_NOSIGPIPE :: posix.Sock_Option(0x1022)
			one := c.int(1)
			_ = posix.setsockopt(fd, c.int(posix.SOL_SOCKET), SO_NOSIGPIPE, &one, size_of(one))
		}
	} else {
		_ = fd
	}
}

create_cloexec_pipe :: proc(nonblock: bool = false) -> (fds: [2]posix.FD, ok: bool) {
	fds = {-1, -1}
	when ODIN_OS == .Linux {
		flags := c.int(posix.O_CLOEXEC)
		if nonblock {
			flags |= c.int(posix.O_NONBLOCK)
		}
		if _linux_pipe2(&fds, flags) != 0 {
			return {-1, -1}, false
		}
		return fds, true
	} else {
		if posix.pipe(&fds) != .OK {
			return {-1, -1}, false
		}
		set_fd_cloexec(fds[0])
		set_fd_cloexec(fds[1])
		if nonblock {
			set_fd_nonblock(fds[0])
			set_fd_nonblock(fds[1])
		}
		return fds, true
	}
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

// A-P1-5 + P1-8: Sanitize session name and cap strictly at <= 64 bytes:
//   - Any character outside [a-zA-Z0-9_-] is replaced with '_' AND appends a deterministic
//     `-%08x` hash suffix of the trimmed original input so e.g. `a/b`, `a.b`, and `a_b` never collide!
//   - Idempotent: calling `sanitize_session_name` on its own output produces the identical string.
//   - Names > 64 bytes are deterministically capped to 64 bytes with a 64-bit XXH3 hash suffix.
@(require_results)
sanitize_session_name :: proc(raw: string, allocator: mem.Allocator) -> string {
	s := strings.trim_space(raw)
	if len(s) == 0 {
		c, _ := strings.clone("default", allocator)
		return c
	}
	b := strings.builder_make(0, min(len(s), MAX_SESSION_NAME_LEN), allocator)
	defer strings.builder_destroy(&b)
	had_replacement := false
	for i in 0 ..< len(s) {
		ch := s[i]
		if (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '-' || ch == '_' {
			strings.write_byte(&b, ch)
		} else {
			strings.write_byte(&b, '_')
			had_replacement = true
		}
	}
	res := strings.to_string(b)
	if len(res) == 0 {
		c, _ := strings.clone("default", allocator)
		return c
	}
	if len(res) > MAX_SESSION_NAME_LEN {
		digest := xxhash.XXH3_64(transmute([]u8)s)
		return fmt.aprintf("%s-%016x", res[:47], digest, allocator = allocator)
	}
	if had_replacement {
		digest := xxhash.XXH3_64(transmute([]u8)s)
		h32 := u32(digest ~ (digest >> 32))
		prefix_max :: MAX_SESSION_NAME_LEN - 9 // "-%08x" = 9 bytes
		prefix := res[:min(len(res), prefix_max)]
		return fmt.aprintf("%s-%08x", prefix, h32, allocator = allocator)
	}
	c, _ := strings.clone(res, allocator)
	return c
}

// A-P0-13: Verify `dir` is a real owner-only 0700 directory (never a symlink, never world-writable `/tmp`!).
@(require_results)
ensure_secure_dir :: proc(dir: string, allocator: mem.Allocator) -> bool {
	if len(dir) == 0 || dir == "/" || dir == "/tmp" || dir == "/var/tmp" {
		return false
	}
	if !os.exists(dir) {
		if mk_err := os.make_directory_all(dir, os.perm(0o700)); mk_err != nil && !os.is_directory(dir) {
			return false
		}
	}
	dc, cerr := strings.clone_to_cstring(dir, allocator)
	if cerr != .None {
		return false
	}
	defer delete(dc, allocator)

	st: posix.stat_t
	if posix.lstat(dc, &st) != .OK {
		return false
	}
	if posix.S_ISLNK(st.st_mode) || !posix.S_ISDIR(st.st_mode) {
		return false
	}
	if st.st_uid != posix.geteuid() {
		return false
	}
	group_other := posix.mode_t{.IRGRP, .IWGRP, .IXGRP, .IROTH, .IWOTH, .IXOTH}
	if (st.st_mode & group_other) != {} {
		if posix.chmod(dc, {.IRUSR, .IWUSR, .IXUSR}) != .OK {
			return false
		}
		if posix.lstat(dc, &st) != .OK {
			return false
		}
		if posix.S_ISLNK(st.st_mode) || !posix.S_ISDIR(st.st_mode) || st.st_uid != posix.geteuid() {
			return false
		}
		if (st.st_mode & group_other) != {} {
			return false
		}
	}
	return true
}

@(private)
is_socket_file_not_symlink :: proc(path: string, allocator: mem.Allocator) -> bool {
	if len(path) == 0 {
		return false
	}
	pc, cerr := strings.clone_to_cstring(path, allocator)
	if cerr != .None {
		return false
	}
	defer delete(pc, allocator)
	st: posix.stat_t
	if posix.lstat(pc, &st) != .OK {
		return false
	}
	if posix.S_ISLNK(st.st_mode) {
		return false
	}
	return posix.S_ISSOCK(st.st_mode)
}

// Resolve AF_UNIX socket path with strict 103-byte `sun_path` threshold.
// A-P0-13 + A-P1-5: Cleans workspace path before hashing; fallback lives inside a verified
// owner-only `0700` directory (`$XDG_RUNTIME_DIR/mimir-e2e` or `/tmp/mimir-e2e-<uid>`).
@(require_results)
resolve_socket_path :: proc(
	workspace_root: string,
	session_name: string,
	allocator: mem.Allocator,
) -> (sock_path: string, used_fallback: bool, err: Daemon_Error) {
	sess := sanitize_session_name(session_name, allocator)
	defer delete(sess, allocator)

	raw_ws := workspace_root
	owns_raw := false
	if len(raw_ws) == 0 {
		cwd, cerr := os.get_working_directory(allocator)
		if cerr != nil {
			return "", false, .IO_Error
		}
		raw_ws = cwd
		owns_raw = true
	}
	defer if owns_raw {
		delete(raw_ws, allocator)
	}

	ws, clean_err := filepath.clean(raw_ws, allocator)
	if clean_err != .None {
		return "", false, .Alloc_Failed
	}
	defer delete(ws, allocator)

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
	short_name := fmt.aprintf("m-%016x.sock", digest, allocator = allocator)
	defer delete(short_name, allocator)

	if xdg_rt, has_rt := os.lookup_env_alloc("XDG_RUNTIME_DIR", allocator); has_rt {
		defer delete(xdg_rt, allocator)
		if len(xdg_rt) > 0 && os.is_directory(xdg_rt) {
			cand, cjerr := filepath.join({xdg_rt, "mimir-e2e", short_name}, allocator)
			if cjerr == .None {
				if len(cand) <= SUN_PATH_MAX_LEN {
					return cand, true, .None
				}
				delete(cand, allocator)
			}
		}
	}

	uid_dir := fmt.aprintf("/tmp/mimir-e2e-%d", uid, allocator = allocator)
	defer delete(uid_dir, allocator)
	fallback, fjerr := filepath.join({uid_dir, short_name}, allocator)
	if fjerr != .None {
		return "", true, .Alloc_Failed
	}
	return fallback, true, .None
}

// A-P0-13: Reject embedded NUL bytes (blocks Linux abstract-socket namespace bypass!).
@(private)
build_sockaddr_un :: proc(sock_path: string) -> (addr: posix.sockaddr_un, addr_len: posix.socklen_t, ok: bool) {
	if len(sock_path) == 0 || len(sock_path) > SUN_PATH_MAX_LEN || len(sock_path) >= len(addr.sun_path) {
		return {}, 0, false
	}
	if strings.index_byte(sock_path, 0) >= 0 {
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

// A-P0-13: Exclusive non-blocking flock() guarding daemon startup, bind, and state updates.
@(require_results)
acquire_lock_file :: proc(lock_path: string, allocator: mem.Allocator) -> (posix.FD, Daemon_Error) {
	if len(lock_path) == 0 {
		return -1, .Invalid_Argument
	}
	parent := filepath.dir(lock_path)
	if !ensure_secure_dir(parent, allocator) {
		return -1, .Bind_Failed
	}
	lc, cerr := strings.clone_to_cstring(lock_path, allocator)
	if cerr != .None {
		return -1, .Alloc_Failed
	}
	defer delete(lc, allocator)

	fd := posix.open(lc, {.RDWR, .CREAT, .CLOEXEC, .NOFOLLOW}, {.IRUSR, .IWUSR})
	if fd < 0 {
		return -1, .Bind_Failed
	}
	set_fd_cloexec(fd)

	for {
		rc := _posix_flock(fd, LOCK_EX | LOCK_NB)
		if rc == 0 {
			return fd, .None
		}
		if posix.errno() == .EINTR {
			continue
		}
		_ = posix.close(fd)
		if posix.errno() == .EWOULDBLOCK || posix.errno() == .EAGAIN {
			return -1, .Already_Running
		}
		return -1, .Bind_Failed
	}
}

release_lock_file :: proc(fd: posix.FD) {
	if fd >= 0 {
		_ = _posix_flock(fd, LOCK_UN)
		_ = posix.close(fd)
	}
}

// Create, bind under umask(0077) inside verified 0700 parent dir, chmod 0600, and listen on AF_UNIX.
@(require_results)
unix_listen :: proc(sock_path: string, allocator: mem.Allocator) -> (posix.FD, Daemon_Error) {
	if len(sock_path) == 0 || len(sock_path) > SUN_PATH_MAX_LEN || strings.index_byte(sock_path, 0) >= 0 {
		return -1, .Invalid_Argument
	}

	parent := filepath.dir(sock_path)
	if !ensure_secure_dir(parent, allocator) {
		return -1, .Bind_Failed
	}

	path_c, cerr := strings.clone_to_cstring(sock_path, allocator)
	if cerr != .None {
		return -1, .Alloc_Failed
	}
	defer delete(path_c, allocator)

	// Only unlink a pre-existing path if it is actually a socket (never follow symlinks or unlink regular files).
	if is_socket_file_not_symlink(sock_path, allocator) {
		_ = posix.unlink(path_c)
	}

	fd := posix.socket(.UNIX, .STREAM)
	if fd < 0 {
		return -1, .Socket_Failed
	}
	set_fd_cloexec(fd)
	set_socket_nosigpipe(fd)

	addr, addr_len, ok := build_sockaddr_un(sock_path)
	if !ok {
		_ = posix.close(fd)
		return -1, .Invalid_Argument
	}

	// A-P0-13: Set umask(0077) around bind() to eliminate any bind()->chmod() permission race!
	old_mask := posix.umask({.IRGRP, .IWGRP, .IXGRP, .IROTH, .IWOTH, .IXOTH})
	bind_res := posix.bind(fd, (^posix.sockaddr)(&addr), addr_len)
	_ = posix.umask(old_mask)

	if bind_res != .OK {
		_ = posix.close(fd)
		return -1, .Bind_Failed
	}

	// Belt-and-suspenders 0600 chmod on the socket path.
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
	set_socket_nosigpipe(fd)
	if posix.connect(fd, (^posix.sockaddr)(&addr), addr_len) != .OK {
		_ = posix.close(fd)
		return -1, .Connect_Failed
	}
	return fd, .None
}

// A-P1-1: Real peer EUID verification on BOTH Linux (SO_PEERCRED with full len + pid > 0 check)
// and Darwin/BSD (getpeereid).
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
		return cred_len == posix.socklen_t(size_of(Linux_UCred)) &&
			cred.pid > 0 &&
			cred.uid == u32(posix.geteuid())
	} else when ODIN_OS == .Darwin || ODIN_OS == .FreeBSD || ODIN_OS == .OpenBSD || ODIN_OS == .NetBSD {
		euid: posix.uid_t
		egid: posix.gid_t
		if _posix_getpeereid(client_fd, &euid, &egid) != 0 {
			return false
		}
		return euid == posix.geteuid()
	} else {
		_ = client_fd
		return true
	}
}

// A-P0-12: Write a complete newline-delimited frame using `posix.send(..., {.NOSIGNAL})` so
// peer disconnects NEVER deliver SIGPIPE!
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
			n := posix.send(fd, &data[off], c.size_t(rem), {.NOSIGNAL})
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
// A-P1-5: Fails explicitly on EOF before `\n` (never accepts truncated frames!).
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
			// A-P1-5: EOF without terminating '\n' is always a truncated/broken frame!
			has_partial := len(buf) > 0
			delete(buf)
			return "", .Protocol_Error if has_partial else .IO_Error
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
