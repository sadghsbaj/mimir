#+vet explicit-allocators
#+build linux
package test_core

import "core:mem"
import "core:strings"
import "core:sys/linux"
import "core:time"
import bproc "mimir_browser:proc"

@(private = "file")
_PR_SET_PDEATHSIG :: i32(1)

@(private = "file")
_STDIN_FD :: linux.Fd(0)
@(private = "file")
_STDOUT_FD :: linux.Fd(1)
@(private = "file")
_STDERR_FD :: linux.Fd(2)

@(private = "file")
_FILE_CREATE_MODE :: linux.Mode{.IRUSR, .IWUSR, .IRGRP, .IROTH}

@(private = "package", require_results)
_current_pid_platform :: proc() -> i64 {
	return i64(linux.getpid())
}

@(private = "file", require_results)
_format_proc_stat_path :: proc "contextless" (pid: i64, buf: ^[48]u8) -> cstring {
	prefix :: "/proc/"
	suffix :: "/stat"
	copy(buf[:len(prefix)], prefix)
	pos := len(prefix)

	digits: [24]u8 = ---
	d_len := 0
	v := pid
	for v > 0 && d_len < len(digits) {
		digits[d_len] = u8('0' + (v % 10))
		d_len += 1
		v /= 10
	}
	for i := d_len - 1; i >= 0; i -= 1 {
		buf[pos] = digits[i]
		pos += 1
	}
	copy(buf[pos:pos + len(suffix)], suffix)
	pos += len(suffix)
	buf[pos] = 0
	return cstring(&buf[0])
}

// Reads `/proc/<pid>/stat` (zero heap allocation) and returns `(state_char, pgrp, ok)`.
@(private = "file", require_results)
_read_proc_stat_state_pgrp :: proc "contextless" (pid: i64) -> (state: u8, pgrp: i64, ok: bool) {
	path_buf: [48]u8 = ---
	cpath := _format_proc_stat_path(pid, &path_buf)
	fd, oerr := linux.open(cpath, {.CLOEXEC})
	if oerr != .NONE {
		return 0, 0, false
	}
	defer _ = linux.close(fd)

	stat_buf: [512]u8 = ---
	n, rerr := linux.read(fd, stat_buf[:])
	if rerr != .NONE || n <= 0 {
		return 0, 0, false
	}
	data := stat_buf[:n]

	// Locate the final `')'` terminating the comm field per `proc(5)`.
	rp := -1
	for i := len(data) - 1; i >= 0; i -= 1 {
		if data[i] == ')' {
			rp = i
			break
		}
	}
	if rp < 0 || rp + 2 >= len(data) {
		return 0, 0, false
	}

	// Format after `") "`: `<state> <ppid> <pgrp> ...`
	st := data[rp + 2]
	idx := rp + 4
	// Skip `<ppid>`
	for idx < len(data) && data[idx] != ' ' {
		idx += 1
	}
	if idx >= len(data) {
		return st, 0, true
	}
	idx += 1 // past space

	// Parse `<pgrp>`
	neg := false
	if idx < len(data) && data[idx] == '-' {
		neg = true
		idx += 1
	}
	pg: i64 = 0
	digits := 0
	for idx < len(data) && data[idx] >= '0' && data[idx] <= '9' {
		pg = pg * 10 + i64(data[idx] - '0')
		idx += 1
		digits += 1
	}
	if digits == 0 {
		return st, 0, true
	}
	if neg {
		pg = -pg
	}
	return st, pg, true
}

@(private = "file", require_results)
_parse_positive_i64_ascii :: proc "contextless" (s: string) -> (i64, bool) {
	if len(s) == 0 {
		return 0, false
	}
	v: i64 = 0
	for i in 0 ..< len(s) {
		ch := s[i]
		if ch < '0' || ch > '9' {
			return 0, false
		}
		v = v * 10 + i64(ch - '0')
	}
	return v, v > 0
}

@(private = "package", require_results)
_pid_is_alive_platform :: proc "contextless" (pid: i64) -> bool {
	err := linux.kill(linux.Pid(pid), linux.Signal(0))
	if err == .EPERM {
		return true
	}
	if err != .NONE {
		return false
	}
	// Distinguish live processes from un-reaped zombies (`Z` / `X`), which still return 0 to `kill(pid, 0)`.
	if st, _, ok := _read_proc_stat_state_pgrp(pid); ok {
		return st != 'Z' && st != 'X' && st != 'x'
	}
	return false
}

@(private = "package", require_results)
_pgid_is_alive_platform :: proc "contextless" (pgid: i64) -> bool {
	err := linux.kill(linux.Pid(-i32(pgid)), linux.Signal(0))
	if err == .EPERM {
		return true
	}
	if err != .NONE {
		return false
	}
	// Verify at least one non-zombie member remains in `pgid` (container PID 1 may delay zombie reaping).
	dir_fd, oerr := linux.open("/proc", {.DIRECTORY, .CLOEXEC})
	if oerr != .NONE {
		return true
	}
	defer _ = linux.close(dir_fd)

	buf: [4096]u8 = ---
	for {
		n, gerr := linux.getdents(dir_fd, buf[:])
		if gerr != .NONE || n <= 0 {
			break
		}
		off := 0
		for d in linux.dirent_iterate_buf(buf[:n], &off) {
			name := linux.dirent_name(d)
			cand_pid, ok := _parse_positive_i64_ascii(name)
			if !ok {
				continue
			}
			st, cand_pg, st_ok := _read_proc_stat_state_pgrp(cand_pid)
			if st_ok && cand_pg == pgid && st != 'Z' && st != 'X' && st != 'x' {
				return true
			}
		}
	}
	return false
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
	for {
		err := linux.faccessat(linux.AT_FDCWD, cpath, linux.W_OK)
		if err == .EINTR {
			continue
		}
		return err == .NONE
	}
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

@(private = "file")
_decode_wait_status :: proc "contextless" (status: u32) -> (exit_code: int, sig: int) {
	term_sig := int(status & 0x7f)
	if term_sig == 0 {
		return int((status >> 8) & 0xff), 0
	}
	if term_sig != 0x7f {
		return 128 + term_sig, term_sig
	}
	return 0, 0
}

@(private = "file")
_child_report_err_and_exit :: proc "contextless" (err_fd: linux.Fd, errno: linux.Errno) -> ! {
	code := i32(errno)
	bytes := transmute([4]u8)code
	_, _ = linux.write(err_fd, bytes[:])
	_ = linux.close(err_fd)
	linux.exit_group(126)
}

@(private = "file")
_sleep_ms_poll :: proc "contextless" (ms: i32) {
	if ms <= 0 {
		return
	}
	_, _ = linux.poll(nil, ms)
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

	err_pipe: [2]linux.Fd = ---
	if pipe_err := linux.pipe2(&err_pipe, {.CLOEXEC}); pipe_err != .NONE {
		return Proc_Result{err = .Spawn_Failed, err_errno = int(pipe_err)}
	}

	parent_pid := linux.getpid()
	start_tick := time.tick_now()

	pid, fork_err := linux.fork()
	if fork_err != .NONE {
		_ = linux.close(err_pipe[0])
		_ = linux.close(err_pipe[1])
		return Proc_Result{err = .Spawn_Failed, err_errno = int(fork_err)}
	}

	if pid == 0 {
		// Child process: ZERO heap allocations, raw syscalls only.
		_ = linux.close(err_pipe[0])

		// P0-7: If err_pipe[1] landed on FD 0/1/2 (e.g. parent ran with closed stdio),
		// relocate it to >= 3 with FD_CLOEXEC before dup2'ing STDIN/STDOUT/STDERR.
		err_out_fd := err_pipe[1]
		if err_out_fd <= _STDERR_FD {
			moved_fd, f_err := linux.fcntl(err_out_fd, linux.F_DUPFD_CLOEXEC, linux.Fd(3))
			if f_err != .NONE {
				_child_report_err_and_exit(err_out_fd, f_err)
			}
			_ = linux.close(err_out_fd)
			err_out_fd = moved_fd
		}

		if pg_err := linux.setpgid(0, 0); pg_err != .NONE {
			_child_report_err_and_exit(err_out_fd, pg_err)
		}

		// MUST pass all 4 `uint` args to avoid Odin stdlib `args[0..3]` OOB bug in `linux.prctl`.
		_ = linux.prctl(_PR_SET_PDEATHSIG, uint(linux.Signal.SIGKILL), 0, 0, 0)
		if linux.getppid() != parent_pid {
			linux.exit(127)
		}

		devnull_r, dn_r_err := linux.open("/dev/null", {})
		if dn_r_err != .NONE {
			_child_report_err_and_exit(err_out_fd, dn_r_err)
		}
		if _, derr := linux.dup2(devnull_r, _STDIN_FD); derr != .NONE {
			_child_report_err_and_exit(err_out_fd, derr)
		}
		if devnull_r > _STDERR_FD {
			_ = linux.close(devnull_r)
		}

		out_fd: linux.Fd
		out_err: linux.Errno
		if c_stdout != nil {
			out_fd, out_err = linux.open(c_stdout, {.WRONLY, .CREAT, .TRUNC}, _FILE_CREATE_MODE)
		} else {
			out_fd, out_err = linux.open("/dev/null", {.WRONLY})
		}
		if out_err != .NONE {
			_child_report_err_and_exit(err_out_fd, out_err)
		}
		if _, derr := linux.dup2(out_fd, _STDOUT_FD); derr != .NONE {
			_child_report_err_and_exit(err_out_fd, derr)
		}

		if same_stdio {
			if _, derr := linux.dup2(out_fd, _STDERR_FD); derr != .NONE {
				_child_report_err_and_exit(err_out_fd, derr)
			}
			if out_fd > _STDERR_FD {
				_ = linux.close(out_fd)
			}
		} else {
			if out_fd > _STDERR_FD {
				_ = linux.close(out_fd)
			}
			err_fd: linux.Fd
			e_err: linux.Errno
			if c_stderr != nil {
				err_fd, e_err = linux.open(c_stderr, {.WRONLY, .CREAT, .TRUNC}, _FILE_CREATE_MODE)
			} else {
				err_fd, e_err = linux.open("/dev/null", {.WRONLY})
			}
			if e_err != .NONE {
				_child_report_err_and_exit(err_out_fd, e_err)
			}
			if _, derr := linux.dup2(err_fd, _STDERR_FD); derr != .NONE {
				_child_report_err_and_exit(err_out_fd, derr)
			}
			if err_fd > _STDERR_FD {
				_ = linux.close(err_fd)
			}
		}

		if c_cwd != nil {
			if cd_err := linux.chdir(c_cwd); cd_err != .NONE {
				_child_report_err_and_exit(err_out_fd, cd_err)
			}
		}

		exec_err := linux.execve(c_exe, &cargs[0], &cenv[0])
		_child_report_err_and_exit(err_out_fd, exec_err)
	}

	// Parent process.
	_ = linux.close(err_pipe[1])
	// Best-effort setpgid on parent side too to close any race before timeout kill.
	_ = linux.setpgid(pid, pid)
	if i32(pid) > 1 {
		_ = bproc.register_active_pgid(i32(pid))
	}
	defer if i32(pid) > 1 {
		bproc.unregister_active_pgid(i32(pid))
	}

	err_buf: [4]u8
	err_read := 0
	for err_read < len(err_buf) {
		n, rerr := linux.read(err_pipe[0], err_buf[err_read:])
		if rerr == .EINTR {
			continue
		}
		if rerr != .NONE || n == 0 {
			break
		}
		err_read += n
	}
	_ = linux.close(err_pipe[0])

	if err_read == 4 {
		child_errno := int(transmute(i32)err_buf)
		status: u32
		for {
			_, werr := linux.wait4(pid, &status, {}, nil)
			if werr == .EINTR {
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

	pidfd, pfd_err := linux.pidfd_open(pid, {})
	has_pidfd := pfd_err == .NONE
	defer if has_pidfd {
		_ = linux.close(linux.Fd(pidfd))
	}

	pgid := linux.Pid(-i32(pid))
	timeout_dur := time.Duration(opts.timeout_ms) * time.Millisecond
	has_timeout := opts.timeout_ms > 0
	grace_ms := opts.kill_grace_ms if opts.kill_grace_ms > 0 else DEFAULT_KILL_GRACE_MS

	status: u32
	reaped := false
	timed_out := false
	wait_errno: linux.Errno = .NONE

	for {
		wpid, werr := linux.wait4(pid, &status, {.WNOHANG}, nil)
		if werr == .EINTR {
			continue
		}
		if werr == .NONE && wpid == pid {
			reaped = true
			break
		}
		if werr != .NONE {
			wait_errno = werr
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
			if has_pidfd {
				wait_slice := i32(min(rem_ms, i64(50)))
				pfd := [1]linux.Poll_Fd{{fd = linux.Fd(pidfd), events = {.IN}}}
				_, _ = linux.poll(pfd[:], wait_slice)
			} else {
				_sleep_ms_poll(i32(min(rem_ms, i64(10))))
			}
		} else {
			if has_pidfd {
				pfd := [1]linux.Poll_Fd{{fd = linux.Fd(pidfd), events = {.IN}}}
				_, _ = linux.poll(pfd[:], 100)
			} else {
				_sleep_ms_poll(10)
			}
		}
	}

	if timed_out {
		// P0-7 Race-free PGID kill protocol:
		// 1. Send SIGTERM to -pgid while leader `pid` is STILL unreaped (kernel cannot recycle PID `pid`).
		// 2. Poll leader exit with `waitid(.WEXITED | .WNOHANG | .WNOWAIT)` (leaves `pid` unreaped!).
		// 3. Escalate to SIGKILL on -pgid & wait for all non-zombie PGID members to exit BEFORE reaping `pid`!
		// 4. Finally reap `pid` synchronously with blocking `wait4` and NEVER signal `-pgid` afterwards.
		_ = linux.kill(pgid, .SIGTERM)
		grace_start := time.tick_now()
		grace_dur := time.Duration(grace_ms) * time.Millisecond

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
			elapsed_grace := time.tick_since(grace_start)
			if elapsed_grace >= grace_dur {
				break
			}
			rem_grace := i64(time.duration_milliseconds(grace_dur - elapsed_grace))
			if rem_grace < 1 {
				rem_grace = 1
			}
			if has_pidfd {
				pfd := [1]linux.Poll_Fd{{fd = linux.Fd(pidfd), events = {.IN}}}
				_, _ = linux.poll(pfd[:], i32(min(rem_grace, i64(25))))
			} else {
				_sleep_ms_poll(i32(min(rem_grace, i64(10))))
			}
		}

		// Escalate to SIGKILL on the entire process group while PID `pid` is still reserved/unreaped.
		_ = linux.kill(pgid, .SIGKILL)
		for _ in 0 ..< 20 {
			if !_pgid_is_alive_platform(i64(pid)) {
				break
			}
			_ = linux.kill(pgid, .SIGKILL)
			_sleep_ms_poll(5)
		}

		// Now synchronously reap leader `pid` (after this, never signal `-pgid` again).
		for {
			wpid, werr := linux.wait4(pid, &status, {}, nil)
			if werr == .EINTR {
				continue
			}
			if werr == .NONE && wpid == pid {
				reaped = true
			} else if werr != .NONE {
				wait_errno = werr
			}
			break
		}
	}

	exit_code, sig := _decode_wait_status(status)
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
		err_errno  = int(wait_errno),
	}
}
