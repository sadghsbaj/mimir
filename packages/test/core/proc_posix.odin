#+vet explicit-allocators
#+build darwin, freebsd, openbsd, netbsd
package test_core

import "core:c"
import "core:mem"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:time"
import bproc "mimir_browser:proc"

// P1-7: Serializes POSIX pipe()+FD_CLOEXEC+fork() across threads so a sibling thread's
// fork() cannot inherit an exec-error pipe FD before FD_CLOEXEC is applied.
@(private = "file")
_g_posix_fork_mu: sync.Mutex

@(private = "file")
_FILE_CREATE_MODE :: posix.mode_t{.IRUSR, .IWUSR, .IRGRP, .IROTH}

@(private = "package", require_results)
_current_pid_platform :: proc() -> i64 {
	return i64(posix.getpid())
}

@(private = "package", require_results)
_pid_is_alive_platform :: proc "contextless" (pid: i64) -> bool {
	if posix.kill(posix.pid_t(pid), .NONE) == .OK {
		return true
	}
	return posix.errno() == .EPERM
}

@(private = "package", require_results)
_pgid_is_alive_platform :: proc "contextless" (pgid: i64) -> bool {
	if posix.kill(posix.pid_t(-pgid), .NONE) == .OK {
		return true
	}
	return posix.errno() == .EPERM
}

@(private = "file", require_results)
_to_cstr :: proc(s: string, stack_buf: []u8, alloc: mem.Allocator) -> (cstr: cstring, heap: []u8, ok: bool) {
	if len(s) == 0 {
		return nil, nil, false
	}
	for i in 0 ..< len(s) {
		if s[i] == 0 {
			return nil, nil, false
		}
	}
	if len(s) < len(stack_buf) {
		copy(stack_buf[:len(s)], s)
		stack_buf[len(s)] = 0
		return cstring(&stack_buf[0]), nil, true
	}
	buf, err := make([]u8, len(s) + 1, alloc)
	if err != .None {
		return nil, nil, false
	}
	copy(buf[:len(s)], s)
	buf[len(s)] = 0
	return cstring(&buf[0]), buf, true
}

@(private = "package", require_results)
_dir_is_writable_platform :: proc(path: string, alloc: mem.Allocator) -> bool {
	stack_buf: [4096]u8 = ---
	cpath, heap, ok := _to_cstr(path, stack_buf[:], alloc)
	if !ok {
		return false
	}
	defer if len(heap) > 0 {
		delete(heap, alloc)
	}
	return posix.access(cpath, {.W_OK}) == .OK
}

@(private = "package", require_results)
_is_executable_file_platform :: proc(path: string, alloc: mem.Allocator) -> bool {
	stack_buf: [4096]u8 = ---
	cpath, heap, ok := _to_cstr(path, stack_buf[:], alloc)
	if !ok {
		return false
	}
	defer if len(heap) > 0 {
		delete(heap, alloc)
	}
	st: posix.stat_t = ---
	if posix.stat(cpath, &st) != .OK {
		return false
	}
	if !posix.S_ISREG(st.st_mode) {
		return false
	}
	return posix.access(cpath, {.X_OK}) == .OK
}

@(private = "file")
_child_report_err_and_exit :: proc "contextless" (err_fd: posix.FD, errno: posix.Errno) -> ! {
	code := i32(errno)
	bytes := transmute([4]u8)code
	_ = posix.write(err_fd, &bytes[0], len(bytes))
	_ = posix.close(err_fd)
	posix._exit(126)
}

@(private = "file")
_decode_posix_status :: proc "contextless" (status: c.int) -> (exit_code: int, sig: int) {
	if posix.WIFEXITED(status) {
		return int(posix.WEXITSTATUS(status)), 0
	}
	if posix.WIFSIGNALED(status) {
		s := int(posix.WTERMSIG(status))
		return 128 + s, s
	}
	return 0, 0
}

@(private = "package", require_results)
_run_command_pgid_platform :: proc(opts: Proc_Options, alloc: mem.Allocator) -> Proc_Result {
	exe_str, exe_ok := _resolve_executable_path(opts.argv[0], opts.working_dir, alloc)
	if !exe_ok {
		return Proc_Result{err = .Executable_Not_Found}
	}
	defer delete(exe_str, alloc)

	c_exe, c_exe_err := strings.clone_to_cstring(exe_str, alloc)
	if c_exe_err != .None {
		return Proc_Result{err = .OOM}
	}
	defer delete(c_exe, alloc)

	cargs, cargs_err := make([]cstring, len(opts.argv) + 1, alloc)
	if cargs_err != .None {
		return Proc_Result{err = .OOM}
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
			return Proc_Result{err = .OOM}
		}
		cargs[i] = cs
	}

	env_strs, env_ok := _build_merged_env(opts.env_overrides, opts.replace_env, alloc)
	if !env_ok {
		return Proc_Result{err = .OOM}
	}
	defer _free_string_slice(env_strs, alloc)

	cenv, cenv_err := make([]cstring, len(env_strs) + 1, alloc)
	if cenv_err != .None {
		return Proc_Result{err = .OOM}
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
			return Proc_Result{err = .OOM}
		}
		cenv[i] = cs
	}

	c_cwd: cstring = nil
	if len(opts.working_dir) > 0 {
		cerr: mem.Allocator_Error
		c_cwd, cerr = strings.clone_to_cstring(opts.working_dir, alloc)
		if cerr != .None {
			return Proc_Result{err = .OOM}
		}
	}
	defer if c_cwd != nil {
		delete(c_cwd, alloc)
	}

	c_stdout: cstring = nil
	if len(opts.stdout_path) > 0 {
		cerr: mem.Allocator_Error
		c_stdout, cerr = strings.clone_to_cstring(opts.stdout_path, alloc)
		if cerr != .None {
			return Proc_Result{err = .OOM}
		}
	}
	defer if c_stdout != nil {
		delete(c_stdout, alloc)
	}

	same_stdio := len(opts.stdout_path) > 0 && opts.stdout_path == opts.stderr_path
	c_stderr: cstring = nil
	if len(opts.stderr_path) > 0 && !same_stdio {
		cerr: mem.Allocator_Error
		c_stderr, cerr = strings.clone_to_cstring(opts.stderr_path, alloc)
		if cerr != .None {
			return Proc_Result{err = .OOM}
		}
	}
	defer if c_stderr != nil {
		delete(c_stderr, alloc)
	}

	err_pipe: [2]posix.FD = ---
	start_tick: time.Tick
	pid: posix.pid_t = -1

	// P1-7: Hold mutex across pipe() -> fcntl(FD_CLOEXEC) -> fork() to avoid FD leaks across threads.
	sync.mutex_lock(&_g_posix_fork_mu)
	if posix.pipe(&err_pipe) != .OK {
		e := int(posix.errno())
		sync.mutex_unlock(&_g_posix_fork_mu)
		return Proc_Result{err = .Spawn_Failed, err_errno = e}
	}
	if posix.fcntl(err_pipe[0], .SETFD, i32(posix.FD_CLOEXEC)) == -1 ||
	   posix.fcntl(err_pipe[1], .SETFD, i32(posix.FD_CLOEXEC)) == -1 {
		e := int(posix.errno())
		_ = posix.close(err_pipe[0])
		_ = posix.close(err_pipe[1])
		sync.mutex_unlock(&_g_posix_fork_mu)
		return Proc_Result{err = .Spawn_Failed, err_errno = e}
	}

	start_tick = time.tick_now()
	pid = posix.fork()
	if pid > 0 {
		sync.mutex_unlock(&_g_posix_fork_mu)
	} else if pid < 0 {
		e := int(posix.errno())
		_ = posix.close(err_pipe[0])
		_ = posix.close(err_pipe[1])
		sync.mutex_unlock(&_g_posix_fork_mu)
		return Proc_Result{err = .Spawn_Failed, err_errno = e}
	}

	if pid == 0 {
		// Child process: ZERO heap allocations, async-signal-safe POSIX calls only.
		_ = posix.close(err_pipe[0])

		// P0-7: Relocate err_pipe[1] to FD >= 3 with FD_CLOEXEC if it landed on FD 0/1/2.
		err_out_fd := err_pipe[1]
		if err_out_fd <= posix.STDERR_FILENO {
			moved := posix.fcntl(err_out_fd, .DUPFD_CLOEXEC, i32(3))
			if moved < 0 {
				_child_report_err_and_exit(err_out_fd, posix.errno())
			}
			_ = posix.close(err_out_fd)
			err_out_fd = posix.FD(moved)
		}

		if posix.setpgid(0, 0) != .OK {
			_child_report_err_and_exit(err_out_fd, posix.errno())
		}

		devnull_r := posix.open("/dev/null", {})
		if devnull_r < 0 {
			_child_report_err_and_exit(err_out_fd, posix.errno())
		}
		if posix.dup2(devnull_r, posix.STDIN_FILENO) < 0 {
			_child_report_err_and_exit(err_out_fd, posix.errno())
		}
		if devnull_r > posix.STDERR_FILENO {
			_ = posix.close(devnull_r)
		}

		out_fd: posix.FD
		if c_stdout != nil {
			out_fd = posix.open(c_stdout, {.WRONLY, .CREAT, .TRUNC}, _FILE_CREATE_MODE)
		} else {
			out_fd = posix.open("/dev/null", {.WRONLY})
		}
		if out_fd < 0 {
			_child_report_err_and_exit(err_out_fd, posix.errno())
		}
		if posix.dup2(out_fd, posix.STDOUT_FILENO) < 0 {
			_child_report_err_and_exit(err_out_fd, posix.errno())
		}

		if same_stdio {
			if posix.dup2(out_fd, posix.STDERR_FILENO) < 0 {
				_child_report_err_and_exit(err_out_fd, posix.errno())
			}
			if out_fd > posix.STDERR_FILENO {
				_ = posix.close(out_fd)
			}
		} else {
			if out_fd > posix.STDERR_FILENO {
				_ = posix.close(out_fd)
			}
			err_fd: posix.FD
			if c_stderr != nil {
				err_fd = posix.open(c_stderr, {.WRONLY, .CREAT, .TRUNC}, _FILE_CREATE_MODE)
			} else {
				err_fd = posix.open("/dev/null", {.WRONLY})
			}
			if err_fd < 0 {
				_child_report_err_and_exit(err_out_fd, posix.errno())
			}
			if posix.dup2(err_fd, posix.STDERR_FILENO) < 0 {
				_child_report_err_and_exit(err_out_fd, posix.errno())
			}
			if err_fd > posix.STDERR_FILENO {
				_ = posix.close(err_fd)
			}
		}

		if c_cwd != nil {
			if posix.chdir(c_cwd) != .OK {
				_child_report_err_and_exit(err_out_fd, posix.errno())
			}
		}

		_ = posix.execve(c_exe, &cargs[0], &cenv[0])
		_child_report_err_and_exit(err_out_fd, posix.errno())
	}

	// Parent process.
	_ = posix.close(err_pipe[1])
	_ = posix.setpgid(pid, pid)
	if i32(pid) > 1 {
		_ = bproc.register_active_pgid(i32(pid))
	}
	defer if i32(pid) > 1 {
		bproc.unregister_active_pgid(i32(pid))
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
		child_errno := int(transmute(i32)err_buf)
		status: c.int
		for {
			wpid := posix.waitpid(pid, &status, {})
			if wpid < 0 && posix.errno() == .EINTR {
				continue
			}
			break
		}
		return Proc_Result{
			pid        = i64(pid),
			pgid       = i64(pid),
			exited     = true,
			exit_code  = 126,
			elapsed_ms = i64(time.duration_milliseconds(time.tick_since(start_tick))),
			err        = .Exec_Failed,
			err_errno  = child_errno,
		}
	}

	pgid := posix.pid_t(-pid)
	timeout_dur := time.Duration(opts.timeout_ms) * time.Millisecond
	has_timeout := opts.timeout_ms > 0
	grace_ms := opts.kill_grace_ms if opts.kill_grace_ms > 0 else DEFAULT_KILL_GRACE_MS

	status: c.int
	reaped := false
	timed_out := false
	wait_errno: int = 0

	for {
		wpid := posix.waitpid(pid, &status, {.NOHANG})
		if wpid < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			wait_errno = int(posix.errno())
			break
		}
		if wpid == pid {
			reaped = true
			break
		}
		if has_timeout {
			elapsed := time.tick_since(start_tick)
			if elapsed >= timeout_dur {
				timed_out = true
				break
			}
			rem_ms := i64(time.duration_milliseconds(timeout_dur - elapsed))
			if rem_ms < 1 {
				rem_ms = 1
			}
			_ = posix.poll(nil, 0, c.int(min(rem_ms, i64(10))))
		} else {
			_ = posix.poll(nil, 0, 10)
		}
	}

	if timed_out {
		// P0-7 Race-free PGID kill: keep leader `pid` unreaped via `waitid(.NOWAIT)` until
		// after group `SIGKILL` finishes so the OS can never recycle `pid` before signaling `-pgid`.
		_ = posix.kill(pgid, .SIGTERM)
		grace_start := time.tick_now()
		grace_dur := time.Duration(grace_ms) * time.Millisecond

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
			elapsed_grace := time.tick_since(grace_start)
			if elapsed_grace >= grace_dur {
				break
			}
			rem_grace := i64(time.duration_milliseconds(grace_dur - elapsed_grace))
			if rem_grace < 1 {
				rem_grace = 1
			}
			_ = posix.poll(nil, 0, c.int(min(rem_grace, i64(10))))
		}

		// Escalate to SIGKILL on entire process group while `pid` is still reserved/unreaped.
		_ = posix.kill(pgid, .SIGKILL)
		for _ in 0 ..< 20 {
			if !_pgid_is_alive_platform(i64(pid)) {
				break
			}
			_ = posix.kill(pgid, .SIGKILL)
			_ = posix.poll(nil, 0, 5)
		}

		// Reap leader synchronously; never signal `-pgid` after reaping.
		for {
			wpid := posix.waitpid(pid, &status, {})
			if wpid < 0 {
				if posix.errno() == .EINTR {
					continue
				}
				wait_errno = int(posix.errno())
				break
			}
			if wpid == pid {
				reaped = true
			}
			break
		}
	}

	exit_code, sig := _decode_posix_status(status)
	elapsed_ms := i64(time.duration_milliseconds(time.tick_since(start_tick)))
	final_err: Proc_Error = .None
	if timed_out {
		final_err = .Timeout
	} else if !reaped {
		final_err = .IO_Error
	}
	return Proc_Result{
		pid        = i64(pid),
		pgid       = i64(pid),
		exit_code  = exit_code,
		signal     = sig,
		timed_out  = timed_out,
		exited     = reaped,
		elapsed_ms = elapsed_ms,
		err        = final_err,
		err_errno  = wait_errno,
	}
}
