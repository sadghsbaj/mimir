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
	fd, cerr := unix_connect(sock_path)
	if cerr != .None {
		return "", cerr
	}
	defer _ = posix.close(fd)

	w: cdp.JSON_Writer
	if cdp.jw_init(&w, 128 + len(cmd) + len(params_json), allocator) != .None {
		return "", .Alloc_Failed
	}
	defer cdp.jw_destroy(&w)

	cdp.jw_begin_object(&w)
	cdp.jw_kv_string(&w, "token", token)
	cdp.jw_kv_string(&w, "cmd", cmd)
	if len(params_json) > 0 {
		cdp.jw_kv_raw(&w, "params", params_json)
	}
	cdp.jw_end_object(&w)

	eff := timeout_ms if timeout_ms > 0 else 10_000
	if werr := ipc_write_line(fd, cdp.jw_string(&w), eff); werr != .None {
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

// Spawn the current executable detached via `os.get_executable_path()` + `setsid()` + startup
// ready pipe (so parent shells NEVER hang waiting on inherited stdout/stderr descriptors!).
// The child receives `MIMIR_DAEMON_READY_FD=<fd>` in its environment and inherits ONLY that pipe fd.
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

	// Create startup ready pipe (both ends CLOEXEC initially; child explicitly clears CLOEXEC on write end).
	ready_pipe: [2]posix.FD = {-1, -1}
	if posix.pipe(&ready_pipe) != .OK {
		return 0, "", .Spawn_Failed
	}
	set_fd_cloexec(ready_pipe[0])
	set_fd_cloexec(ready_pipe[1])

	// Prepare argv & envp BEFORE fork (zero allocations after fork!).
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
	argv_c[0], _ = strings.clone_to_cstring(exe_path, allocator)
	for arg, i in args {
		argv_c[i + 1], _ = strings.clone_to_cstring(arg, allocator)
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
			envp_c[idx], _ = strings.clone_to_cstring(s, allocator)
			idx += 1
		}
	}
	envp_c[idx], _ = strings.clone_to_cstring(ready_env_str, allocator)
	envp_c[idx + 1] = nil

	pid := posix.fork()
	if pid < 0 {
		_ = posix.close(ready_pipe[0])
		_ = posix.close(ready_pipe[1])
		return 0, "", .Spawn_Failed
	}

	if pid == 0 {
		// Child: detach into new session via setsid(), close stdin/stdout/stderr to /dev/null.
		_ = posix.setsid()
		_ = posix.close(ready_pipe[0])

		// Clear FD_CLOEXEC on ready_pipe[1] so execve'd daemon inherits it.
		_ = posix.fcntl(ready_pipe[1], .SETFD, c.int(0))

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

		_ = posix.execve(argv_c[0], raw_data(argv_c), raw_data(envp_c))
		posix._exit(127)
	}

	// Parent: close write end and wait up to `timeout_ms` for child's READY line.
	_ = posix.close(ready_pipe[1])
	defer _ = posix.close(ready_pipe[0])

	eff := timeout_ms if timeout_ms > 0 else 5000
	deadline := time.Tick{
		_nsec = time.tick_now()._nsec + i64(eff) * i64(time.Millisecond),
	}

	buf, berr := make([dynamic]u8, 0, 64, allocator)
	if berr != .None {
		return i32(pid), "", .Alloc_Failed
	}

	tmp: [64]u8 = ---
	for {
		now := time.tick_now()
		if now._nsec >= deadline._nsec {
			delete(buf)
			return i32(pid), "", .Timeout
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
			return i32(pid), "", .IO_Error
		}
		if rc == 0 {
			continue
		}
		n := posix.read(ready_pipe[0], &tmp[0], c.size_t(len(tmp)))
		if n <= 0 {
			break
		}
		for b in tmp[:int(n)] {
			if b == '\n' {
				return i32(pid), string(buf[:]), .None
			}
			_, _ = append(&buf, b)
		}
	}
	if len(buf) == 0 {
		delete(buf)
		return i32(pid), "", .Spawn_Failed
	}
	return i32(pid), string(buf[:]), .None
}
