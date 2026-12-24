#+vet explicit-allocators
#+build darwin, freebsd, openbsd, netbsd
package test_mutate

import "core:c"
import "core:mem"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:time"
import bproc "mimir_browser:proc"
import test_core "mimir_test:core"

@(private = "file")
_g_posix_worker_fork_mu: sync.Mutex

@(private = "file")
_g_posix_sigpipe_once: sync.Once

@(private = "file")
_set_sigpipe_handler :: proc "contextless" (ign: bool) {
	act: posix.sigaction_t
	_ = posix.sigemptyset(&act.sa_mask)
	act.sa_handler = transmute(proc "c" (posix.Signal))(uintptr(1) if ign else uintptr(0))
	_ = posix.sigaction(.SIGPIPE, &act, nil)
}

@(private = "file")
_ignore_sigpipe_once :: proc() {
	sync.once_do(&_g_posix_sigpipe_once, proc() {
		_set_sigpipe_handler(true)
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
_reap_pgid_children :: proc "contextless" (pgid: i64) {
	if pgid <= 1 {
		return
	}
	neg_pgid := posix.pid_t(-pgid)
	status: c.int
	for _ in 0 ..< 20 {
		wpid := posix.waitpid(neg_pgid, &status, {.NOHANG})
		if wpid < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			return
		}
		if wpid > 0 {
			continue
		}
		_sleep_ms(5)
	}
}

@(private = "file")
_sleep_ms :: proc "contextless" (ms: c.int) {
	if ms <= 0 {
		return
	}
	_ = posix.poll(nil, 0, ms)
}

@(private = "file", require_results)
_relocate_above_stdio :: proc "contextless" (fd: posix.FD, err_out: posix.FD) -> posix.FD {
	if fd > posix.STDERR_FILENO {
		return fd
	}
	moved := posix.fcntl(fd, .DUPFD_CLOEXEC, i32(3))
	if moved < 0 {
		_child_err_exit(err_out, posix.errno())
	}
	_ = posix.close(fd)
	return posix.FD(moved)
}

@(private = "package", require_results)
_is_executable_file_platform :: proc(path: string, alloc: mem.Allocator) -> bool {
	if len(path) == 0 {
		return false
	}
	cpath, cerr := strings.clone_to_cstring(path, alloc)
	if cerr != .None {
		return false
	}
	defer delete(cpath, alloc)

	st: posix.stat_t = ---
	if posix.stat(cpath, &st) != .OK {
		return false
	}
	if !posix.S_ISREG(st.st_mode) {
		return false
	}
	return posix.access(cpath, {.X_OK}) == .OK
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

	// P0-8: Close newly created pipe ends on ANY set_cloexec failure!
	sync.mutex_lock(&_g_posix_worker_fork_mu)
	if posix.pipe(&in_pipe) != .OK {
		sync.mutex_unlock(&_g_posix_worker_fork_mu)
		return {}, false
	}
	if !set_cloexec(in_pipe) {
		_ = posix.close(in_pipe[0])
		_ = posix.close(in_pipe[1])
		sync.mutex_unlock(&_g_posix_worker_fork_mu)
		return {}, false
	}
	if posix.pipe(&out_pipe) != .OK {
		_ = posix.close(in_pipe[0])
		_ = posix.close(in_pipe[1])
		sync.mutex_unlock(&_g_posix_worker_fork_mu)
		return {}, false
	}
	if !set_cloexec(out_pipe) {
		_ = posix.close(in_pipe[0])
		_ = posix.close(in_pipe[1])
		_ = posix.close(out_pipe[0])
		_ = posix.close(out_pipe[1])
		sync.mutex_unlock(&_g_posix_worker_fork_mu)
		return {}, false
	}
	if posix.pipe(&err_pipe) != .OK {
		_ = posix.close(in_pipe[0])
		_ = posix.close(in_pipe[1])
		_ = posix.close(out_pipe[0])
		_ = posix.close(out_pipe[1])
		sync.mutex_unlock(&_g_posix_worker_fork_mu)
		return {}, false
	}
	if !set_cloexec(err_pipe) {
		_ = posix.close(in_pipe[0])
		_ = posix.close(in_pipe[1])
		_ = posix.close(out_pipe[0])
		_ = posix.close(out_pipe[1])
		_ = posix.close(err_pipe[0])
		_ = posix.close(err_pipe[1])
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

		// P0-8: Relocate ALL THREE pipe FDs above 2 (with CLOEXEC) BEFORE any dup2!
		err_out := err_pipe[1]
		if err_out <= posix.STDERR_FILENO {
			moved := posix.fcntl(err_out, .DUPFD_CLOEXEC, i32(3))
			if moved < 0 {
				_child_err_exit(err_out, posix.errno())
			}
			_ = posix.close(err_out)
			err_out = posix.FD(moved)
		}
		in_fd := _relocate_above_stdio(in_pipe[0], err_out)
		out_fd := _relocate_above_stdio(out_pipe[1], err_out)

		if posix.setpgid(0, 0) != .OK {
			_child_err_exit(err_out, posix.errno())
		}
		// P0-8 / P1-6: Restore SIGPIPE to SIG_DFL via sigaction before execve!
		_set_sigpipe_handler(false)

		if posix.dup2(in_fd, posix.STDIN_FILENO) < 0 {
			_child_err_exit(err_out, posix.errno())
		}
		_ = posix.close(in_fd)

		if posix.dup2(out_fd, posix.STDOUT_FILENO) < 0 {
			_child_err_exit(err_out, posix.errno())
		}
		_ = posix.close(out_fd)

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

		// P1-6: Close inherited FDs >= 3 (except `err_out`) before execve.
		for fd := posix.FD(3); fd < posix.FD(1024); fd += 1 {
			if fd != err_out {
				_ = posix.close(fd)
			}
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
	if i32(pid) > 1 {
		_ = bproc.register_active_pgid(i32(pid))
	}

	// Set non-blocking mode on parent pipe ends so writes can multiplex poll(POLLOUT|POLLIN)
	// without deadlocking when worker fills stdout before reading stdin.
	if fl := posix.fcntl(in_pipe[1], .GETFL); fl >= 0 {
		_ = posix.fcntl(in_pipe[1], .SETFL, fl | c.int(posix.O_NONBLOCK))
	}
	if fl := posix.fcntl(out_pipe[0], .GETFL); fl >= 0 {
		_ = posix.fcntl(out_pipe[0], .SETFL, fl | c.int(posix.O_NONBLOCK))
	}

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
		if i32(pid) > 1 {
			bproc.unregister_active_pgid(i32(pid))
		}
		return {}, false
	}

	rb, rb_err := make([dynamic]u8, 0, 1024, alloc)
	if rb_err != .None {
		_ = posix.close(in_pipe[1])
		_ = posix.close(out_pipe[0])
		if i64(pid) > 1 {
			_ = posix.kill(posix.pid_t(-pid), .SIGKILL)
		}
		status: c.int
		for {
			wpid := posix.waitpid(pid, &status, {})
			if wpid < 0 && posix.errno() == .EINTR {
				continue
			}
			break
		}
		if i32(pid) > 1 {
			bproc.unregister_active_pgid(i32(pid))
		}
		return {}, false
	}

	return Warm_Worker_Proc{
		pid         = i64(pid),
		pgid        = i64(pid),
		stdin_fd    = i32(in_pipe[1]),
		stdout_fd   = i32(out_pipe[0]),
		stdin_open  = true,
		stdout_open = true,
		alive       = true,
		read_buf    = rb,
		_alloc      = alloc,
	}, true
}

@(private = "file")
_drain_stdout_nonblock :: proc(w: ^Warm_Worker_Proc) -> (eof: bool, ok: bool) {
	if !w.stdout_open || w.stdout_fd < 0 {
		return true, true
	}
	tmp: [4096]u8 = ---
	for _ in 0 ..< 16 {
		n := posix.read(posix.FD(w.stdout_fd), &tmp[0], uint(len(tmp)))
		if n < 0 {
			e := posix.errno()
			if e == .EINTR {
				continue
			}
			if e == .EAGAIN || e == .EWOULDBLOCK {
				return false, true
			}
			return false, false
		}
		if n == 0 {
			return true, true
		}
		if len(w.read_buf) + int(n) <= WARM_READ_BUF_MAX_BYTES * 2 {
			if _, aerr := append(&w.read_buf, ..tmp[:int(n)]); aerr != .None {
				return false, false
			}
		}
		_trim_non_proto_lines_bounded(&w.read_buf)
	}
	return false, true
}

@(private = "package", require_results)
_warm_worker_write_all_platform :: proc(w: ^Warm_Worker_Proc, data: string, timeout_ms: i64) -> bool {
	if w == nil || !w.stdin_open || w.stdin_fd < 0 {
		return false
	}
	fd := posix.FD(w.stdin_fd)
	bytes := transmute([]u8)data
	off := 0
	start_tick := time.tick_now()
	has_timeout := timeout_ms > 0
	timeout_dur := time.Duration(timeout_ms) * time.Millisecond
	stdout_eof := !w.stdout_open || w.stdout_fd < 0

	for off < len(bytes) {
		remaining := len(bytes) - off
		n := posix.write(fd, &bytes[off], uint(remaining))
		if n > 0 {
			off += int(n)
			continue
		}
		if n == 0 {
			return false
		}
		e := posix.errno()
		if e == .EINTR {
			continue
		}
		if e != .EAGAIN && e != .EWOULDBLOCK {
			return false
		}

		poll_ms: c.int = 50
		if has_timeout {
			elapsed := time.tick_since(start_tick)
			if elapsed >= timeout_dur {
				return false
			}
			rem := i64(time.duration_milliseconds(timeout_dur - elapsed))
			if rem <= 0 {
				return false
			}
			poll_ms = c.int(min(rem, 50))
		}

		pfds: [2]posix.pollfd
		nfds := posix.nfds_t(1)
		pfds[0] = posix.pollfd{
			fd     = fd,
			events = {.OUT},
		}
		if !stdout_eof && w.stdout_open && w.stdout_fd >= 0 {
			pfds[1] = posix.pollfd{
				fd     = posix.FD(w.stdout_fd),
				events = {.IN},
			}
			nfds = 2
		}

		ready := posix.poll(&pfds[0], nfds, poll_ms)
		if ready < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			return false
		}
		if ready == 0 {
			continue
		}
		if .ERR in pfds[0].revents || .HUP in pfds[0].revents || .NVAL in pfds[0].revents {
			return false
		}
		if nfds == 2 && pfds[1].revents != {} {
			if .NVAL in pfds[1].revents {
				stdout_eof = true
			} else if .IN in pfds[1].revents || .HUP in pfds[1].revents || .ERR in pfds[1].revents {
				eof, ok := _drain_stdout_nonblock(w)
				if !ok || eof {
					stdout_eof = true
				}
			}
		}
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

		// P1-6: Fail immediately on POLLNVAL or unexpected revents!
		if .NVAL in pfd.revents {
			return "", .Error
		}
		if .IN in pfd.revents || .HUP in pfd.revents || .ERR in pfd.revents {
			n := posix.read(posix.FD(w.stdout_fd), &tmp[0], uint(len(tmp)))
			if n < 0 {
				e := posix.errno()
				if e == .EINTR || e == .EAGAIN || e == .EWOULDBLOCK {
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
		} else {
			return "", .Error
		}
	}
}

@(private = "file")
_close_worker_pipes :: proc(w: ^Warm_Worker_Proc) {
	if w.stdin_open && w.stdin_fd >= 0 {
		_ = posix.close(posix.FD(w.stdin_fd))
	}
	w.stdin_open = false
	w.stdin_fd = -1

	if w.stdout_open && w.stdout_fd >= 0 {
		_ = posix.close(posix.FD(w.stdout_fd))
	}
	w.stdout_open = false
	w.stdout_fd = -1
}

@(private = "package")
_warm_worker_kill_platform :: proc(w: ^Warm_Worker_Proc, grace_ms: i64) {
	_close_worker_pipes(w)
	if !w.alive || w.pid <= 1 {
		w.alive = false
		return
	}

	pid := posix.pid_t(w.pid)
	has_pgid := w.pgid > 1
	neg_pgid := posix.pid_t(-w.pgid)

	// P0-7 Race-free PGID kill: keep leader `pid` unreaped via `waitid(.NOWAIT)` until
	// group `SIGKILL` finishes so OS can never recycle `pid` before signaling `-pgid`.
	if has_pgid {
		_ = posix.kill(neg_pgid, .SIGTERM)
	} else {
		_ = posix.kill(pid, .SIGTERM)
	}

	eff_grace := grace_ms if grace_ms > 0 else 150
	deadline := time.tick_now()
	grace_dur := time.Duration(eff_grace) * time.Millisecond

	for {
		sig_info: posix.siginfo_t
		wres := posix.waitid(.P_PID, posix.id_t(pid), &sig_info, {.EXITED, .NOHANG, .NOWAIT})
		if wres < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			break
		}
		if sig_info.si_signo == .SIGCHLD {
			break
		}
		if time.tick_since(deadline) >= grace_dur {
			break
		}
		_sleep_ms(10)
	}

	if has_pgid {
		_ = posix.kill(neg_pgid, .SIGKILL)
		for _ in 0 ..< 40 {
			if !test_core.pgid_is_alive(w.pgid) {
				break
			}
			_ = posix.kill(neg_pgid, .SIGKILL)
			_sleep_ms(5)
		}
	} else {
		_ = posix.kill(pid, .SIGKILL)
	}

	status: c.int
	for {
		wpid := posix.waitpid(pid, &status, {})
		if wpid < 0 && posix.errno() == .EINTR {
			continue
		}
		break
	}
	if has_pgid {
		_reap_pgid_children(w.pgid)
		bproc.unregister_active_pgid(i32(w.pgid))
	}
	w.alive = false
	w.pid = 0
	w.pgid = 0
}

@(private = "package")
_warm_worker_close_platform :: proc(w: ^Warm_Worker_Proc) {
	if w.stdin_open && w.stdin_fd >= 0 {
		_ = posix.close(posix.FD(w.stdin_fd))
	}
	w.stdin_open = false
	w.stdin_fd = -1

	if w.alive && w.pid > 1 {
		pid := posix.pid_t(w.pid)
		deadline := time.tick_now()
		grace := 500 * time.Millisecond
		exited := false
		for {
			sig_info: posix.siginfo_t
			wres := posix.waitid(.P_PID, posix.id_t(pid), &sig_info, {.EXITED, .NOHANG, .NOWAIT})
			if wres < 0 {
				if posix.errno() == .EINTR {
					continue
				}
				exited = true
				break
			}
			if sig_info.si_signo == .SIGCHLD {
				exited = true
				break
			}
			if time.tick_since(deadline) >= grace {
				break
			}
			_sleep_ms(10)
		}
		if exited {
			if w.pgid > 1 {
				neg_pgid := posix.pid_t(-w.pgid)
				_ = posix.kill(neg_pgid, .SIGKILL)
				for _ in 0 ..< 40 {
					if !test_core.pgid_is_alive(w.pgid) {
						break
					}
					_ = posix.kill(neg_pgid, .SIGKILL)
					_sleep_ms(5)
				}
			}
			status: c.int
			for {
				wpid := posix.waitpid(pid, &status, {})
				if wpid < 0 && posix.errno() == .EINTR {
					continue
				}
				break
			}
			if w.pgid > 1 {
				_reap_pgid_children(w.pgid)
				bproc.unregister_active_pgid(i32(w.pgid))
			}
			_close_worker_pipes(w)
			w.alive = false
			w.pid = 0
			w.pgid = 0
			return
		}
	}
	_warm_worker_kill_platform(w, 100)
}
