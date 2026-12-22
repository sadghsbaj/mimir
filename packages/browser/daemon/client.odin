#+vet explicit-allocators
package browser_daemon

import "core:c"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:time"
import cdp "mimir_browser:cdp"

READY_PIPE_MAX_BYTES :: 256

// Strip unquoted `\r`/`\n` whitespace from raw JSON so newline-delimited IPC frames
// can never be split across lines (returns false if an unescaped newline appears inside a string).
@(private = "package", require_results)
_compact_json_newlines :: proc(raw: string, allocator: mem.Allocator) -> (out: string, owned: bool, ok: bool) {
	if strings.index_any(raw, "\r\n") < 0 {
		return raw, false, true
	}
	b, berr := strings.builder_make(0, len(raw), allocator)
	if berr != .None {
		return "", false, false
	}
	in_str := false
	escaped := false
	for i in 0 ..< len(raw) {
		ch := raw[i]
		if in_str {
			if ch == '\n' || ch == '\r' {
				strings.builder_destroy(&b)
				return "", false, false
			}
			strings.write_byte(&b, ch)
			if escaped {
				escaped = false
			} else if ch == '\\' {
				escaped = true
			} else if ch == '"' {
				in_str = false
			}
			continue
		}
		if ch == '"' {
			in_str = true
			strings.write_byte(&b, ch)
			continue
		}
		if ch == '\n' || ch == '\r' {
			strings.write_byte(&b, ' ')
			continue
		}
		strings.write_byte(&b, ch)
	}
	return strings.to_string(b), true, true
}

// Send a JSON command over the daemon's AF_UNIX socket authenticated with the 128-bit token.
@(require_results)
daemon_send_request :: proc(
	sock_path: string,
	token: string,
	cmd: string,
	params_json: string,
	timeout_ms: int,
	allocator: mem.Allocator,
) -> (string, Daemon_Error) {
	ignore_sigpipe()

	safe_params := params_json
	owns_safe_params := false
	if len(params_json) > 0 {
		sp, owned, pok := _compact_json_newlines(params_json, allocator)
		if !pok {
			return "", .Protocol_Error
		}
		safe_params = sp
		owns_safe_params = owned
	}
	defer if owns_safe_params {
		delete(safe_params, allocator)
	}

	fd, cerr := unix_connect(sock_path)
	if cerr != .None {
		return "", cerr
	}
	defer _ = posix.close(fd)

	w: cdp.JSON_Writer
	if cdp.jw_init(&w, 128 + len(cmd) + len(safe_params), allocator) != .None {
		return "", .Alloc_Failed
	}
	defer cdp.jw_destroy(&w)

	cdp.jw_begin_object(&w)
	cdp.jw_kv_string(&w, "token", token)
	cdp.jw_kv_string(&w, "cmd", cmd)
	if len(safe_params) > 0 {
		cdp.jw_kv_raw(&w, "params", safe_params)
	}
	cdp.jw_end_object(&w)
	if !cdp.jw_ok(&w) {
		return "", .Alloc_Failed
	}

	frame := cdp.jw_string(&w)
	if strings.index_any(frame, "\r\n") >= 0 {
		return "", .Protocol_Error
	}

	eff := timeout_ms if timeout_ms > 0 else 10_000
	if werr := ipc_write_line(fd, frame, eff); werr != .None {
		return "", werr
	}
	return ipc_read_line(fd, eff, allocator)
}

@(require_results)
daemon_ping :: proc(
	sock_path: string,
	token: string,
	timeout_ms: int,
	allocator: mem.Allocator,
) -> (string, Daemon_Error) {
	return daemon_send_request(sock_path, token, "ping", "", timeout_ms, allocator)
}

@(require_results)
daemon_status :: proc(
	sock_path: string,
	token: string,
	timeout_ms: int,
	allocator: mem.Allocator,
) -> (string, Daemon_Error) {
	return daemon_send_request(sock_path, token, "status", "", timeout_ms, allocator)
}

@(require_results)
daemon_shutdown :: proc(
	sock_path: string,
	token: string,
	timeout_ms: int,
	allocator: mem.Allocator,
) -> (string, Daemon_Error) {
	return daemon_send_request(sock_path, token, "shutdown", "", timeout_ms, allocator)
}

Inspect_Request :: struct {
	selector:   string,
	props:      string,
	matched:    bool,
	vars:       bool,
	include_ua: bool,
	timeout_ms: int,
	format:     string, // "text" (default) | "json"
}

Audit_Request :: struct {
	selector:   string,
	checks:     string,
	max_issues: int,
	timeout_ms: int,
	format:     string, // "text" (default) | "json"
}

@(require_results)
daemon_inspect :: proc(
	sock_path: string,
	token: string,
	req: Inspect_Request,
	timeout_ms: int,
	allocator: mem.Allocator,
) -> (string, Daemon_Error) {
	w: cdp.JSON_Writer
	if cdp.jw_init(&w, 192 + len(req.selector) + len(req.props), allocator) != .None {
		return "", .Alloc_Failed
	}
	defer cdp.jw_destroy(&w)
	cdp.jw_begin_object(&w)
	cdp.jw_kv_string(&w, "selector", req.selector)
	if len(req.props) > 0 {
		cdp.jw_kv_string(&w, "props", req.props)
	}
	if req.matched {
		cdp.jw_kv_bool(&w, "matched", true)
	}
	if req.vars {
		cdp.jw_kv_bool(&w, "vars", true)
	}
	if req.include_ua {
		cdp.jw_kv_bool(&w, "include_ua", true)
	}
	if req.timeout_ms > 0 {
		cdp.jw_kv_int(&w, "timeout_ms", i64(req.timeout_ms))
	}
	fmt_s := req.format if len(req.format) > 0 else "text"
	cdp.jw_kv_string(&w, "format", fmt_s)
	cdp.jw_end_object(&w)
	if !cdp.jw_ok(&w) {
		return "", .Alloc_Failed
	}
	return daemon_send_request(sock_path, token, "inspect", cdp.jw_string(&w), timeout_ms, allocator)
}

@(require_results)
daemon_audit :: proc(
	sock_path: string,
	token: string,
	req: Audit_Request,
	timeout_ms: int,
	allocator: mem.Allocator,
) -> (string, Daemon_Error) {
	w: cdp.JSON_Writer
	if cdp.jw_init(&w, 192 + len(req.selector) + len(req.checks), allocator) != .None {
		return "", .Alloc_Failed
	}
	defer cdp.jw_destroy(&w)
	cdp.jw_begin_object(&w)
	if len(req.selector) > 0 {
		cdp.jw_kv_string(&w, "selector", req.selector)
	}
	if len(req.checks) > 0 {
		cdp.jw_kv_string(&w, "checks", req.checks)
	}
	if req.max_issues > 0 {
		cdp.jw_kv_int(&w, "max_issues", i64(req.max_issues))
	}
	if req.timeout_ms > 0 {
		cdp.jw_kv_int(&w, "timeout_ms", i64(req.timeout_ms))
	}
	fmt_s := req.format if len(req.format) > 0 else "text"
	cdp.jw_kv_string(&w, "format", fmt_s)
	cdp.jw_end_object(&w)
	if !cdp.jw_ok(&w) {
		return "", .Alloc_Failed
	}
	return daemon_send_request(sock_path, token, "audit", cdp.jw_string(&w), timeout_ms, allocator)
}

// Spawn the current executable detached via `os.get_executable_path()` + double-fork + `setsid()` +
// startup ready pipe (so parent shells NEVER hang AND detached daemons NEVER leak zombies!).
// A-P0-15 + A-P1-4:
//   - Atomic CLOEXEC pipe (`pipe2` on Linux).
//   - Relocates `ready_pipe[1]` to FD >= 3 before `fork()` so `dup2(..., 0/1/2)` cannot clobber it.
//   - Closes all inherited FDs >= 3 except `ready_pipe[1]` before `execve()`.
//   - Double-forks & reaps intermediate child immediately with EINTR-safe `waitpid`.
//   - Retries `EINTR`/`EAGAIN` on ready-pipe read, caps at 256 bytes, verifies exact `"READY"`.
@(require_results)
spawn_detached_self :: proc(
	args: []string,
	timeout_ms: int,
	allocator: mem.Allocator,
) -> (child_pid: i32, ready_line: string, err: Daemon_Error) {
	exe_path, eerr := os.get_executable_path(allocator)
	if eerr != nil || len(exe_path) == 0 {
		return 0, "", .Spawn_Failed
	}
	defer delete(exe_path, allocator)

	// Create startup ready pipe atomically with CLOEXEC.
	ready_pipe, pok := create_cloexec_pipe(false)
	if !pok {
		return 0, "", .Spawn_Failed
	}

	// A-P0-15: Guarantee ready_pipe[1] >= 3 BEFORE formatting MIMIR_DAEMON_READY_FD & forking!
	if ready_pipe[1] <= 2 {
		reloc := posix.fcntl(ready_pipe[1], .DUPFD_CLOEXEC, c.int(3))
		if reloc < 0 {
			_ = posix.close(ready_pipe[0])
			_ = posix.close(ready_pipe[1])
			return 0, "", .Spawn_Failed
		}
		_ = posix.close(ready_pipe[1])
		ready_pipe[1] = posix.FD(reloc)
	}

	// Prepare argv & envp BEFORE fork (zero allocations after fork, checking EVERY alloc error!).
	argv_c, aerr := make([]cstring, len(args) + 2, allocator)
	if aerr != .None {
		_ = posix.close(ready_pipe[0])
		_ = posix.close(ready_pipe[1])
		return 0, "", .Alloc_Failed
	}
	defer {
		for p in argv_c {
			if p != nil {
				delete(p, allocator)
			}
		}
		delete(argv_c, allocator)
	}
	exe_c, ecerr := strings.clone_to_cstring(exe_path, allocator)
	if ecerr != .None {
		_ = posix.close(ready_pipe[0])
		_ = posix.close(ready_pipe[1])
		return 0, "", .Alloc_Failed
	}
	argv_c[0] = exe_c
	for arg, i in args {
		ac, cerr := strings.clone_to_cstring(arg, allocator)
		if cerr != .None {
			_ = posix.close(ready_pipe[0])
			_ = posix.close(ready_pipe[1])
			return 0, "", .Alloc_Failed
		}
		argv_c[i + 1] = ac
	}
	argv_c[len(args) + 1] = nil

	base_env, _ := os.environ(allocator)
	defer {
		for s in base_env {
			delete(s, allocator)
		}
		delete(base_env, allocator)
	}

	ready_env_str := fmt.aprintf("MIMIR_DAEMON_READY_FD=%d", i32(ready_pipe[1]), allocator = allocator)
	defer delete(ready_env_str, allocator)

	envp_c, enverr := make([]cstring, len(base_env) + 2, allocator)
	if enverr != .None {
		_ = posix.close(ready_pipe[0])
		_ = posix.close(ready_pipe[1])
		return 0, "", .Alloc_Failed
	}
	defer {
		for p in envp_c {
			if p != nil {
				delete(p, allocator)
			}
		}
		delete(envp_c, allocator)
	}
	idx := 0
	for s in base_env {
		if !strings.has_prefix(s, "MIMIR_DAEMON_READY_FD=") {
			ec, cerr := strings.clone_to_cstring(s, allocator)
			if cerr != .None {
				_ = posix.close(ready_pipe[0])
				_ = posix.close(ready_pipe[1])
				return 0, "", .Alloc_Failed
			}
			envp_c[idx] = ec
			idx += 1
		}
	}
	rc_env, rce_err := strings.clone_to_cstring(ready_env_str, allocator)
	if rce_err != .None {
		_ = posix.close(ready_pipe[0])
		_ = posix.close(ready_pipe[1])
		return 0, "", .Alloc_Failed
	}
	envp_c[idx] = rc_env
	envp_c[idx + 1] = nil

	pid1 := posix.fork()
	if pid1 < 0 {
		_ = posix.close(ready_pipe[0])
		_ = posix.close(ready_pipe[1])
		return 0, "", .Spawn_Failed
	}

	if pid1 == 0 {
		// Intermediate child: create new session, fork detached grandchild, exit immediately!
		_ = posix.setsid()
		pid2 := posix.fork()
		if pid2 < 0 {
			posix._exit(127)
		}
		if pid2 > 0 {
			posix._exit(0)
		}

		// Detached grandchild: keep ONLY ready_pipe[1], redirect 0/1/2 to /dev/null, close all other FDs!
		keep_fd := ready_pipe[1]
		_ = posix.close(ready_pipe[0])
		_ = posix.fcntl(keep_fd, .SETFD, c.int(0)) // clear FD_CLOEXEC so execve'd daemon inherits it

		dn_r := posix.open("/dev/null", {})
		if dn_r >= 0 {
			_ = posix.dup2(dn_r, posix.FD(0))
			if dn_r > 2 {
				_ = posix.close(dn_r)
			}
		}
		dn_w := posix.open("/dev/null", {.WRONLY})
		if dn_w >= 0 {
			_ = posix.dup2(dn_w, posix.FD(1))
			_ = posix.dup2(dn_w, posix.FD(2))
			if dn_w > 2 {
				_ = posix.close(dn_w)
			}
		}

		// Close all inherited FDs >= 3 except keep_fd (bounded loop, 100% async-signal-safe & portable).
		for fd := posix.FD(3); fd < posix.FD(4096); fd += 1 {
			if fd != keep_fd {
				_ = posix.close(fd)
			}
		}

		_ = posix.execve(argv_c[0], raw_data(argv_c), raw_data(envp_c))
		posix._exit(127)
	}

	// Parent: close write end and reap intermediate child IMMEDIATELY (EINTR-safe -> zero zombie!).
	_ = posix.close(ready_pipe[1])
	defer _ = posix.close(ready_pipe[0])
	{
		status: c.int
		for {
			wp := posix.waitpid(pid1, &status, {})
			if wp >= 0 || posix.errno() != .EINTR {
				break
			}
		}
	}

	eff := timeout_ms if timeout_ms > 0 else 5000
	deadline := time.Tick{
		_nsec = time.tick_now()._nsec + i64(eff) * i64(time.Millisecond),
	}

	buf, berr := make([dynamic]u8, 0, 64, allocator)
	if berr != .None {
		return 0, "", .Alloc_Failed
	}

	tmp: [64]u8 = ---
	for {
		now := time.tick_now()
		if now._nsec >= deadline._nsec {
			delete(buf)
			return 0, "", .Timeout
		}
		rem_ms := int(time.tick_diff(now, deadline) / time.Millisecond)
		if rem_ms <= 0 {
			rem_ms = 1
		}
		pfd := [1]posix.pollfd{{fd = ready_pipe[0], events = {.IN}}}
		rc := posix.poll(&pfd[0], 1, c.int(min(rem_ms, 100)))
		if rc < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			delete(buf)
			return 0, "", .IO_Error
		}
		if rc == 0 {
			continue
		}
		n := posix.read(ready_pipe[0], &tmp[0], c.size_t(len(tmp)))
		if n < 0 {
			if posix.errno() == .EINTR || posix.errno() == .EAGAIN {
				continue
			}
			delete(buf)
			return 0, "", .IO_Error
		}
		if n == 0 {
			break
		}
		for b in tmp[:int(n)] {
			if b == '\n' {
				line := strings.trim_right(string(buf[:]), "\r")
				is_ready := line == "READY"
				res, _ := strings.clone(line, allocator)
				delete(buf)
				if !is_ready {
					return 0, res, .Spawn_Failed
				}
				return 0, res, .None
			}
			if len(buf) >= READY_PIPE_MAX_BYTES {
				delete(buf)
				return 0, "", .Protocol_Error
			}
			_, _ = append(&buf, b)
		}
	}
	delete(buf)
	return 0, "", .Spawn_Failed
}
