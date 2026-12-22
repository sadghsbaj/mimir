#+vet explicit-allocators
#+build darwin, freebsd, openbsd, netbsd
package test_mutate

import "core:c"
import "core:mem"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:time"

@(private = "file")
_g_posix_worker_fork_mu: sync.Mutex

@(private = "file")
_g_posix_sigpipe_once: sync.Once

@(private = "file")
_ignore_sigpipe_once :: proc() {
	sync.once_do(&_g_posix_sigpipe_once, proc() {
		_ = posix.sigignore(.SIGPIPE)
	})
}

@(private = "file")
_FILE_CREATE_MODE :: posix.mode_t{.IRUSR, .IWUSR, .IRGRP, .IROTH}

@(private = "file")
_child_err_exit :: proc "contextless" (err_fd: posix.FD, errno: posix.Errno) -> ! {
	code := i32(errno)
	bytes := transmute([4]u8)code
	_ = posix.write(err_fd, &bytes[0], len(bytes))
	_ = posix.close(err_fd)
	posix._exit(126)
}

@(private = "file")
_sleep_ms :: proc "contextless" (ms: c.int) {
	if ms <= 0 {
		return
	}
	_ = posix.poll(nil, 0, ms)
}

@(private = "package", require_results)
_warm_worker_start_platform :: proc(
	opts: Warm_Worker_Options,
	alloc: mem.Allocator,
) -> (
	w: Warm_Worker_Proc,
	ok: bool,
) {
	c_exe, e1 := strings.clone_to_cstring(opts.argv[0], alloc)
	if e1 != .None {
		return {}, false
	}
	defer delete(c_exe, alloc)

	cargs, a_err := make([]cstring, len(opts.argv) + 1, alloc)
	if a_err != .None {
		return {}, false
	}
	defer {
		for s in cargs {
			if s != nil {
				delete(s, alloc)
			}
		}
		delete(cargs, alloc)
	}
	for arg, i in opts.argv {
		cs, cerr := strings.clone_to_cstring(arg, alloc)
		if cerr != .None {
			return {}, false
		}
		cargs[i] = cs
	}

	env_strs, env_ok := _build_worker_env(opts.env_overrides, alloc)
	if !env_ok {
		return {}, false
	}
	defer _free_string_slice(env_strs, alloc)

	cenv, ce_err := make([]cstring, len(env_strs) + 1, alloc)
	if ce_err != .None {
		return {}, false
	}
	defer {
		for s in cenv {
			if s != nil {
				delete(s, alloc)
			}
		}
		delete(cenv, alloc)
	}
	for e, i in env_strs {
		cs, cerr := strings.clone_to_cstring(e, alloc)
		if cerr != .None {
			return {}, false
		}
		cenv[i] = cs
	}

	c_cwd: cstring = nil
	if len(opts.working_dir) > 0 {
		cerr: mem.Allocator_Error
		c_cwd, cerr = strings.clone_to_cstring(opts.working_dir, alloc)
		if cerr != .None {
			return {}, false
		}
	}
	defer if c_cwd != nil {
		delete(c_cwd, alloc)
	}

	c_stderr: cstring = nil
	if len(opts.stderr_path) > 0 {
		cerr: mem.Allocator_Error
		c_stderr, cerr = strings.clone_to_cstring(opts.stderr_path, alloc)
		if cerr != .None {
			return {}, false
		}
	}
	defer if c_stderr != nil {
		delete(c_stderr, alloc)
	}

	_ignore_sigpipe_once()

	in_pipe: [2]posix.FD = ---
	out_pipe: [2]posix.FD = ---
	err_pipe: [2]posix.FD = ---
	pid: posix.pid_t = -1

	set_cloexec :: proc "contextless" (p: [2]posix.FD) -> bool {
		return posix.fcntl(p[0], .SETFD, i32(posix.FD_CLOEXEC)) != -1 &&
		       posix.fcntl(p[1], .SETFD, i32(posix.FD_CLOEXEC)) != -1
	}

	sync.mutex_lock(&_g_posix_worker_fork_mu)
	if posix.pipe(&in_pipe) != .OK || !set_cloexec(in_pipe) {
		sync.mutex_unlock(&_g_posix_worker_fork_mu)
		return {}, false
	}
	if posix.pipe(&out_pipe) != .OK || !set_cloexec(out_pipe) {
		_ = posix.close(in_pipe[0])
		_ = posix.close(in_pipe[1])
		sync.mutex_unlock(&_g_posix_worker_fork_mu)
		return {}, false
	}
	if posix.pipe(&err_pipe) != .OK || !set_cloexec(err_pipe) {
		_ = posix.close(in_pipe[0])
		_ = posix.close(in_pipe[1])
		_ = posix.close(out_pipe[0])
		_ = posix.close(out_pipe[1])
		sync.mutex_unlock(&_g_posix_worker_fork_mu)
		return {}, false
	}

	pid = posix.fork()
	if pid > 0 {
		sync.mutex_unlock(&_g_posix_worker_fork_mu)
	} else if pid < 0 {
		_ = posix.close(in_pipe[0])
		_ = posix.close(in_pipe[1])
		_ = posix.close(out_pipe[0])
		_ = posix.close(out_pipe[1])
		_ = posix.close(err_pipe[0])
		_ = posix.close(err_pipe[1])
		sync.mutex_unlock(&_g_posix_worker_fork_mu)
		return {}, false
	}

	if pid == 0 {
		_ = posix.close(in_pipe[1])
		_ = posix.close(out_pipe[0])
		_ = posix.close(err_pipe[0])

		err_out := err_pipe[1]
		if err_out <= posix.STDERR_FILENO {
			moved := posix.fcntl(err_out, .DUPFD_CLOEXEC, i32(3))
			if moved >= 0 {
				_ = posix.close(err_out)
				err_out = posix.FD(moved)
			}
		}

		if posix.setpgid(0, 0) != .OK {
			_child_err_exit(err_out, posix.errno())
		}
		if posix.dup2(in_pipe[0], posix.STDIN_FILENO) < 0 {
			_child_err_exit(err_out, posix.errno())
		}
		if in_pipe[0] > posix.STDERR_FILENO {
			_ = posix.close(in_pipe[0])
		}
		if posix.dup2(out_pipe[1], posix.STDOUT_FILENO) < 0 {
			_child_err_exit(err_out, posix.errno())
		}
		if out_pipe[1] > posix.STDERR_FILENO {
			_ = posix.close(out_pipe[1])
		}

		stderr_fd: posix.FD
		if c_stderr != nil {
			stderr_fd = posix.open(c_stderr, {.WRONLY, .CREAT, .TRUNC}, _FILE_CREATE_MODE)
		} else {
			stderr_fd = posix.open("/dev/null", {.WRONLY})
		}
		if stderr_fd < 0 {
			_child_err_exit(err_out, posix.errno())
		}
		if posix.dup2(stderr_fd, posix.STDERR_FILENO) < 0 {
			_child_err_exit(err_out, posix.errno())
		}
		if stderr_fd > posix.STDERR_FILENO {
			_ = posix.close(stderr_fd)
		}

		if c_cwd != nil {
			if posix.chdir(c_cwd) != .OK {
				_child_err_exit(err_out, posix.errno())
			}
		}

		_ = posix.execve(c_exe, &cargs[0], &cenv[0])
		_child_err_exit(err_out, posix.errno())
	}

	// Parent.
	_ = posix.close(in_pipe[0])
	_ = posix.close(out_pipe[1])
	_ = posix.close(err_pipe[1])
	_ = posix.setpgid(pid, pid)

	err_buf: [4]u8
	err_read := 0
	for err_read < len(err_buf) {
		n := posix.read(err_pipe[0], &err_buf[err_read], uint(len(err_buf) - err_read))
		if n < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			break
		}
		if n == 0 {
			break
		}
		err_read += int(n)
	}
	_ = posix.close(err_pipe[0])

	if err_read == 4 {
		_ = posix.close(in_pipe[1])
		_ = posix.close(out_pipe[0])
		status: c.int
		for {
			wpid := posix.waitpid(pid, &status, {})
			if wpid < 0 && posix.errno() == .EINTR {
				continue
			}
			break
		}
		return {}, false
	}

	rb, rb_err := make([dynamic]u8, 0, 1024, alloc)
	if rb_err != .None {
		_ = posix.close(in_pipe[1])
		_ = posix.close(out_pipe[0])
		_ = posix.kill(posix.pid_t(-pid), .SIGKILL)
		status: c.int
		_ = posix.waitpid(pid, &status, {})
		return {}, false
	}

	return Warm_Worker_Proc{
		pid       = i64(pid),
		pgid      = i64(pid),
		stdin_fd  = i32(in_pipe[1]),
		stdout_fd = i32(out_pipe[0]),
		alive     = true,
		read_buf  = rb,
		_alloc    = alloc,
	}, true
}

@(private = "package", require_results)
_warm_worker_write_all_platform :: proc(fd_raw: i32, data: string) -> bool {
	if fd_raw < 0 {
		return false
	}
	fd := posix.FD(fd_raw)
	bytes := transmute([]u8)data
	off := 0
	for off < len(bytes) {
		remaining := len(bytes) - off
		n := posix.write(fd, &bytes[off], uint(remaining))
		if n < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			return false
		}
		if n == 0 {
			return false
		}
		off += int(n)
	}
	return true
}

@(private = "package", require_results)
_warm_worker_read_proto_platform :: proc(
	w: ^Warm_Worker_Proc,
	timeout_ms: i64,
	alloc: mem.Allocator,
) -> (
	payload: string,
	status: Warm_Read_Status,
) {
	if p, found, oom := _pop_buffered_proto_line(&w.read_buf, alloc); found {
		return p, .Ok
	} else if oom {
		return "", .Error
	}

	start_tick := time.tick_now()
	has_timeout := timeout_ms > 0
	timeout_dur := time.Duration(timeout_ms) * time.Millisecond

	tmp: [4096]u8 = ---
	pfd := posix.pollfd{
		fd     = posix.FD(w.stdout_fd),
		events = {.IN},
	}

	for {
		poll_ms: c.int = 50
		if has_timeout {
			elapsed := time.tick_since(start_tick)
			if elapsed >= timeout_dur {
				return "", .Timeout
			}
			rem := i64(time.duration_milliseconds(timeout_dur - elapsed))
			if rem <= 0 {
				return "", .Timeout
			}
			poll_ms = c.int(min(rem, 50))
		}

		pfd.revents = {}
		ready := posix.poll(&pfd, 1, poll_ms)
		if ready < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			return "", .Error
		}
		if ready == 0 {
			continue
		}

		if .IN in pfd.revents || .HUP in pfd.revents || .ERR in pfd.revents {
			n := posix.read(posix.FD(w.stdout_fd), &tmp[0], uint(len(tmp)))
			if n < 0 {
				if posix.errno() == .EINTR {
					continue
				}
				return "", .Error
			}
			if n == 0 {
				return "", .Eof
			}
			if _, aerr := append(&w.read_buf, ..tmp[:int(n)]); aerr != .None {
				return "", .Error
			}
			if p, found, oom := _pop_buffered_proto_line(&w.read_buf, alloc); found {
				return p, .Ok
			} else if oom {
				return "", .Error
			}
		}
	}
}

@(private = "package")
_warm_worker_kill_platform :: proc(w: ^Warm_Worker_Proc, grace_ms: i64) {
	if w.stdin_fd >= 0 {
		_ = posix.close(posix.FD(w.stdin_fd))
		w.stdin_fd = -1
	}
	if w.stdout_fd >= 0 {
		_ = posix.close(posix.FD(w.stdout_fd))
		w.stdout_fd = -1
	}
	if !w.alive || w.pid <= 0 {
		w.alive = false
		return
	}

	pid := posix.pid_t(w.pid)
	neg_pgid := posix.pid_t(-w.pgid)

	_ = posix.kill(neg_pgid, .SIGTERM)
	eff_grace := grace_ms if grace_ms > 0 else 150
	deadline := time.tick_now()
	grace_dur := time.Duration(eff_grace) * time.Millisecond

	status: c.int
	reaped := false
	for {
		wpid := posix.waitpid(pid, &status, {.NOHANG})
		if wpid < 0 && posix.errno() == .EINTR {
			continue
		}
		if wpid == pid || (wpid < 0 && posix.errno() == .ECHILD) {
			reaped = true
			break
		}
		if time.tick_since(deadline) >= grace_dur {
			break
		}
		_sleep_ms(10)
	}

	if !reaped {
		_ = posix.kill(neg_pgid, .SIGKILL)
		for {
			wpid := posix.waitpid(pid, &status, {})
			if wpid < 0 && posix.errno() == .EINTR {
				continue
			}
			break
		}
	}
	_ = posix.kill(neg_pgid, .SIGKILL)
	w.alive = false
}

@(private = "package")
_warm_worker_close_platform :: proc(w: ^Warm_Worker_Proc) {
	if w.stdin_fd >= 0 {
		_ = posix.close(posix.FD(w.stdin_fd))
		w.stdin_fd = -1
	}
	if w.alive && w.pid > 0 {
		pid := posix.pid_t(w.pid)
		deadline := time.tick_now()
		grace := 300 * time.Millisecond
		status: c.int
		reaped := false
		for {
			wpid := posix.waitpid(pid, &status, {.NOHANG})
			if wpid < 0 && posix.errno() == .EINTR {
				continue
			}
			if wpid == pid || (wpid < 0 && posix.errno() == .ECHILD) {
				reaped = true
				break
			}
			if time.tick_since(deadline) >= grace {
				break
			}
			_sleep_ms(10)
		}
		if reaped {
			if w.stdout_fd >= 0 {
				_ = posix.close(posix.FD(w.stdout_fd))
				w.stdout_fd = -1
			}
			w.alive = false
			return
		}
	}
	_warm_worker_kill_platform(w, 100)
}
