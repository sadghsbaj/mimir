#+vet explicit-allocators
#+build linux
package test_mutate

import "core:mem"
import "core:strings"
import "core:sync"
import "core:sys/linux"
import "core:time"
import bproc "mimir_browser:proc"
import test_core "mimir_test:core"

@(private = "file")
_g_linux_sigpipe_once: sync.Once
@(private = "file")
_g_linux_subreaper_once: sync.Once

@(private = "file")
_ignore_sigpipe_once :: proc() {
	sync.once_do(&_g_linux_sigpipe_once, proc() {
		act := linux.Sig_Action{special = .SIG_IGN}
		_ = linux.rt_sigaction(.SIGPIPE, &act, nil)
	})
}

@(private = "file")
_PR_SET_PDEATHSIG :: i32(1)
@(private = "file")
_PR_SET_CHILD_SUBREAPER :: i32(36)

@(private = "file")
_enable_subreaper_once :: proc() {
	sync.once_do(&_g_linux_subreaper_once, proc() {
		// Pass all 4 uint args (Odin core:sys/linux prctl wrapper reads args[0..3]).
		_ = linux.prctl(_PR_SET_CHILD_SUBREAPER, 1, 0, 0, 0)
	})
}

// Reaps any reparented grandchildren belonging exclusively to process group `pgid`
// (never touches children in other process groups or threads!).
@(private = "file")
_reap_pgid_children :: proc "contextless" (pgid: i64) {
	if pgid <= 1 {
		return
	}
	neg_pgid := linux.Pid(-i32(pgid))
	status: u32
	for _ in 0 ..< 20 {
		wpid, werr := linux.wait4(neg_pgid, &status, {.WNOHANG}, nil)
		if werr == .EINTR {
			continue
		}
		if werr == .ECHILD {
			return
		}
		if wpid > 0 {
			continue
		}
		if werr != .NONE {
			return
		}
		_sleep_ms(5)
	}
}
@(private = "file")
_STDIN_FD :: linux.Fd(0)
@(private = "file")
_STDOUT_FD :: linux.Fd(1)
@(private = "file")
_STDERR_FD :: linux.Fd(2)
@(private = "file")
_FILE_CREATE_MODE :: linux.Mode{.IRUSR, .IWUSR, .IRGRP, .IROTH}

@(private = "file")
_child_err_exit :: proc "contextless" (err_fd: linux.Fd, errno: linux.Errno) -> ! {
	code := i32(errno)
	bytes := transmute([4]u8)code
	_, _ = linux.write(err_fd, bytes[:])
	_ = linux.close(err_fd)
	linux.exit_group(126)
}

@(private = "file")
_sleep_ms :: proc "contextless" (ms: i32) {
	if ms <= 0 {
		return
	}
	_, _ = linux.poll(nil, ms)
}

@(private = "file", require_results)
_relocate_above_stdio :: proc "contextless" (fd: linux.Fd, err_out: linux.Fd) -> linux.Fd {
	if fd > _STDERR_FD {
		return fd
	}
	moved, ferr := linux.fcntl(fd, linux.F_DUPFD_CLOEXEC, linux.Fd(3))
	if ferr != .NONE {
		_child_err_exit(err_out, ferr)
	}
	_ = linux.close(fd)
	return moved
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

	st: linux.Statx = ---
	for {
		err := linux.statx(linux.AT_FDCWD, cpath, {}, {.TYPE, .MODE}, &st)
		if err == .EINTR {
			continue
		}
		if err != .NONE {
			return false
		}
		break
	}
	if (st.mode & linux.S_IFMT) != linux.S_IFREG {
		return false
	}
	for {
		err := linux.faccessat(linux.AT_FDCWD, cpath, linux.X_OK)
		if err == .EINTR {
			continue
		}
		return err == .NONE
	}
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
	_enable_subreaper_once()

	in_pipe: [2]linux.Fd = ---
	out_pipe: [2]linux.Fd = ---
	err_pipe: [2]linux.Fd = ---
	if linux.pipe2(&in_pipe, {.CLOEXEC}) != .NONE {
		return {}, false
	}
	if linux.pipe2(&out_pipe, {.CLOEXEC}) != .NONE {
		_ = linux.close(in_pipe[0])
		_ = linux.close(in_pipe[1])
		return {}, false
	}
	if linux.pipe2(&err_pipe, {.CLOEXEC}) != .NONE {
		_ = linux.close(in_pipe[0])
		_ = linux.close(in_pipe[1])
		_ = linux.close(out_pipe[0])
		_ = linux.close(out_pipe[1])
		return {}, false
	}

	parent_pid := linux.getpid()
	pid, fork_err := linux.fork()
	if fork_err != .NONE {
		_ = linux.close(in_pipe[0])
		_ = linux.close(in_pipe[1])
		_ = linux.close(out_pipe[0])
		_ = linux.close(out_pipe[1])
		_ = linux.close(err_pipe[0])
		_ = linux.close(err_pipe[1])
		return {}, false
	}

	if pid == 0 {
		_ = linux.close(in_pipe[1])
		_ = linux.close(out_pipe[0])
		_ = linux.close(err_pipe[0])

		// P0-8: Relocate ALL THREE pipe FDs above 2 (with CLOEXEC) BEFORE any dup2 so
		// dup2(fd, 0/1/2) ALWAYS clears CLOEXEC on stdio and never clobbers another pipe end!
		err_out := err_pipe[1]
		if err_out <= _STDERR_FD {
			moved, ferr := linux.fcntl(err_out, linux.F_DUPFD_CLOEXEC, linux.Fd(3))
			if ferr != .NONE {
				_child_err_exit(err_out, ferr)
			}
			_ = linux.close(err_out)
			err_out = moved
		}
		in_fd := _relocate_above_stdio(in_pipe[0], err_out)
		out_fd := _relocate_above_stdio(out_pipe[1], err_out)

		if pg_err := linux.setpgid(0, 0); pg_err != .NONE {
			_child_err_exit(err_out, pg_err)
		}
		dfl := linux.Sig_Action{special = .SIG_DFL}
		_ = linux.rt_sigaction(.SIGPIPE, &dfl, nil)
		_ = linux.prctl(_PR_SET_PDEATHSIG, uint(linux.Signal.SIGKILL), 0, 0, 0)
		if linux.getppid() != parent_pid {
			linux.exit_group(127)
		}

		if _, derr := linux.dup2(in_fd, _STDIN_FD); derr != .NONE {
			_child_err_exit(err_out, derr)
		}
		_ = linux.close(in_fd)

		if _, derr := linux.dup2(out_fd, _STDOUT_FD); derr != .NONE {
			_child_err_exit(err_out, derr)
		}
		_ = linux.close(out_fd)

		stderr_fd: linux.Fd
		se_err: linux.Errno
		if c_stderr != nil {
			stderr_fd, se_err = linux.open(c_stderr, {.WRONLY, .CREAT, .TRUNC}, _FILE_CREATE_MODE)
		} else {
			stderr_fd, se_err = linux.open("/dev/null", {.WRONLY})
		}
		if se_err != .NONE {
			_child_err_exit(err_out, se_err)
		}
		if _, derr := linux.dup2(stderr_fd, _STDERR_FD); derr != .NONE {
			_child_err_exit(err_out, derr)
		}
		if stderr_fd > _STDERR_FD {
			_ = linux.close(stderr_fd)
		}

		// P1-6: Close any inherited FDs >= 3 (except `err_out`) before execve.
		cr_failed := false
		if err_out > linux.Fd(3) {
			if linux.close_range(linux.Fd(3), err_out - 1, {}) == .ENOSYS {
				cr_failed = true
			}
		}
		if !cr_failed && err_out < linux.Fd(max(i32)) {
			if linux.close_range(err_out + 1, linux.Fd(max(i32)), {}) == .ENOSYS {
				cr_failed = true
			}
		}
		if cr_failed {
			for fd := linux.Fd(3); fd < linux.Fd(1024); fd += 1 {
				if fd != err_out {
					_ = linux.close(fd)
				}
			}
		}

		if c_cwd != nil {
			if ch_err := linux.chdir(c_cwd); ch_err != .NONE {
				_child_err_exit(err_out, ch_err)
			}
		}

		exec_err := linux.execve(c_exe, &cargs[0], &cenv[0])
		_child_err_exit(err_out, exec_err)
	}

	// Parent.
	_ = linux.close(in_pipe[0])
	_ = linux.close(out_pipe[1])
	_ = linux.close(err_pipe[1])
	_ = linux.setpgid(pid, pid)
	if i32(pid) > 1 {
		_ = bproc.register_active_pgid(i32(pid))
	}

	// Set non-blocking mode on parent pipe ends so writes can multiplex poll(POLLOUT|POLLIN)
	// without deadlocking when worker fills stdout before reading stdin.
	if fl, ferr := linux.fcntl_getfl(in_pipe[1], linux.F_GETFL); ferr == .NONE {
		_ = linux.fcntl_setfl(in_pipe[1], linux.F_SETFL, fl + {.NONBLOCK})
	}
	if fl, ferr := linux.fcntl_getfl(out_pipe[0], linux.F_GETFL); ferr == .NONE {
		_ = linux.fcntl_setfl(out_pipe[0], linux.F_SETFL, fl + {.NONBLOCK})
	}

	// Check exec-error pipe (closes on successful execve via CLOEXEC).
	err_buf: [4]u8
	err_read := 0
	for err_read < len(err_buf) {
		n, rerr := linux.read(err_pipe[0], err_buf[err_read:])
		if rerr == .EINTR {
			continue
		}
		if rerr != .NONE || n <= 0 {
			break
		}
		err_read += n
	}
	_ = linux.close(err_pipe[0])

	if err_read == 4 {
		_ = linux.close(in_pipe[1])
		_ = linux.close(out_pipe[0])
		status: u32
		for {
			_, werr := linux.wait4(pid, &status, {}, nil)
			if werr == .EINTR {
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
		_ = linux.close(in_pipe[1])
		_ = linux.close(out_pipe[0])
		if i64(pid) > 1 {
			_ = linux.kill(linux.Pid(-i32(pid)), .SIGKILL)
		}
		status: u32
		for {
			_, werr := linux.wait4(pid, &status, {}, nil)
			if werr == .EINTR {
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
		n, rerr := linux.read(linux.Fd(w.stdout_fd), tmp[:])
		if rerr == .EINTR {
			continue
		}
		if rerr == .EAGAIN || rerr == .EWOULDBLOCK {
			return false, true
		}
		if rerr != .NONE {
			return false, false
		}
		if n == 0 {
			return true, true
		}
		if len(w.read_buf) + n <= WARM_READ_BUF_MAX_BYTES * 2 {
			if _, aerr := append(&w.read_buf, ..tmp[:n]); aerr != .None {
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
	fd := linux.Fd(w.stdin_fd)
	bytes := transmute([]u8)data
	off := 0
	start_tick := time.tick_now()
	has_timeout := timeout_ms > 0
	timeout_dur := time.Duration(timeout_ms) * time.Millisecond
	stdout_eof := !w.stdout_open || w.stdout_fd < 0

	for off < len(bytes) {
		n, werr := linux.write(fd, bytes[off:])
		if werr == .EINTR {
			continue
		}
		if werr == .NONE {
			if n <= 0 {
				return false
			}
			off += n
			continue
		}
		if werr != .EAGAIN && werr != .EWOULDBLOCK {
			return false
		}

		poll_ms: i32 = 50
		if has_timeout {
			elapsed := time.tick_since(start_tick)
			if elapsed >= timeout_dur {
				return false
			}
			rem := i64(time.duration_milliseconds(timeout_dur - elapsed))
			if rem <= 0 {
				return false
			}
			poll_ms = i32(min(rem, 50))
		}

		pfds: [2]linux.Poll_Fd
		nfds := 1
		pfds[0] = linux.Poll_Fd{
			fd     = fd,
			events = {.OUT},
		}
		if !stdout_eof && w.stdout_open && w.stdout_fd >= 0 {
			pfds[1] = linux.Poll_Fd{
				fd     = linux.Fd(w.stdout_fd),
				events = {.IN},
			}
			nfds = 2
		}

		ready, perr := linux.poll(pfds[:nfds], poll_ms)
		if perr == .EINTR {
			continue
		}
		if perr != .NONE {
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
				if !ok {
					stdout_eof = true
				} else if eof {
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
	pfd := [1]linux.Poll_Fd{
		{
			fd     = linux.Fd(w.stdout_fd),
			events = {.IN},
		},
	}

	for {
		poll_ms: i32 = 50
		if has_timeout {
			elapsed := time.tick_since(start_tick)
			if elapsed >= timeout_dur {
				return "", .Timeout
			}
			rem := i64(time.duration_milliseconds(timeout_dur - elapsed))
			if rem <= 0 {
				return "", .Timeout
			}
			poll_ms = i32(min(rem, 50))
		}

		pfd[0].revents = {}
		ready, perr := linux.poll(pfd[:], poll_ms)
		if perr == .EINTR {
			continue
		}
		if perr != .NONE {
			return "", .Error
		}
		if ready == 0 {
			continue
		}

		// P1-6: Explicitly fail on NVAL or unexpected revents instead of spinning!
		if .NVAL in pfd[0].revents {
			return "", .Error
		}
		if .IN in pfd[0].revents || .HUP in pfd[0].revents || .ERR in pfd[0].revents {
			n, rerr := linux.read(linux.Fd(w.stdout_fd), tmp[:])
			if rerr == .EINTR || rerr == .EAGAIN || rerr == .EWOULDBLOCK {
				continue
			}
			if rerr != .NONE {
				return "", .Error
			}
			if n == 0 {
				return "", .Eof
			}
			if _, aerr := append(&w.read_buf, ..tmp[:n]); aerr != .None {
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
		_ = linux.close(linux.Fd(w.stdin_fd))
	}
	w.stdin_open = false
	w.stdin_fd = -1

	if w.stdout_open && w.stdout_fd >= 0 {
		_ = linux.close(linux.Fd(w.stdout_fd))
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

	pid := linux.Pid(w.pid)
	has_pgid := w.pgid > 1
	neg_pgid := linux.Pid(-i32(w.pgid))

	// P0-7 Race-free PGID kill protocol (mirrors packages/test/core/proc_linux.odin):
	// 1. Send SIGTERM to -pgid while leader `pid` is STILL unreaped (kernel cannot recycle PID).
	// 2. Poll leader exit with `waitid(.WEXITED | .WNOHANG | .WNOWAIT)` (keeps PID reserved!).
	// 3. Escalate to SIGKILL on -pgid & wait for all PGID members to die BEFORE reaping leader.
	// 4. Synchronously reap leader with blocking `wait4`; NEVER signal `-pgid` afterward!
	if has_pgid {
		_ = linux.kill(neg_pgid, .SIGTERM)
	} else {
		_ = linux.kill(pid, .SIGTERM)
	}

	eff_grace := grace_ms if grace_ms > 0 else 150
	deadline := time.tick_now()
	grace_dur := time.Duration(eff_grace) * time.Millisecond

	for {
		sig_info: linux.Sig_Info
		wi_err := linux.waitid(.PID, linux.Id(pid), &sig_info, {.WEXITED, .WNOHANG, .WNOWAIT}, nil)
		if wi_err == .EINTR {
			continue
		}
		if wi_err == .NONE && sig_info.signo == .SIGCHLD {
			break
		}
		if wi_err != .NONE {
			break
		}
		if time.tick_since(deadline) >= grace_dur {
			break
		}
		_sleep_ms(10)
	}

	if has_pgid {
		_ = linux.kill(neg_pgid, .SIGKILL)
		for _ in 0 ..< 40 {
			if !test_core.pgid_is_alive(w.pgid) {
				break
			}
			_ = linux.kill(neg_pgid, .SIGKILL)
			_sleep_ms(5)
		}
	} else {
		_ = linux.kill(pid, .SIGKILL)
	}

	status: u32
	for {
		_, werr := linux.wait4(pid, &status, {}, nil)
		if werr == .EINTR {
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
		_ = linux.close(linux.Fd(w.stdin_fd))
	}
	w.stdin_open = false
	w.stdin_fd = -1

	if w.alive && w.pid > 1 {
		pid := linux.Pid(w.pid)
		deadline := time.tick_now()
		grace := 500 * time.Millisecond
		exited := false
		for {
			sig_info: linux.Sig_Info
			wi_err := linux.waitid(.PID, linux.Id(pid), &sig_info, {.WEXITED, .WNOHANG, .WNOWAIT}, nil)
			if wi_err == .EINTR {
				continue
			}
			if wi_err == .NONE && sig_info.signo == .SIGCHLD {
				exited = true
				break
			}
			if wi_err != .NONE {
				exited = true
				break
			}
			if time.tick_since(deadline) >= grace {
				break
			}
			_sleep_ms(10)
		}
		if exited {
			// Sweep & drain any lingering grandchildren in `-pgid` BEFORE final reap (while PID is still reserved!).
			if w.pgid > 1 {
				neg_pgid := linux.Pid(-i32(w.pgid))
				_ = linux.kill(neg_pgid, .SIGKILL)
				for _ in 0 ..< 40 {
					if !test_core.pgid_is_alive(w.pgid) {
						break
					}
					_ = linux.kill(neg_pgid, .SIGKILL)
					_sleep_ms(5)
				}
			}
			status: u32
			for {
				_, werr := linux.wait4(pid, &status, {}, nil)
				if werr == .EINTR {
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
