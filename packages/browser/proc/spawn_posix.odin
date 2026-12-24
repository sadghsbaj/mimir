#+vet explicit-allocators
#+build darwin, freebsd, openbsd, netbsd
package browser_proc

import "core:c"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:time"

@(private)
build_cstr_array :: proc(items: []string, allocator: mem.Allocator) -> (ptrs: []cstring, ok: bool) {
	arr, err := make([]cstring, len(items) + 1, allocator)
	if err != .None {
		return nil, false
	}
	for s, i in items {
		cs, cerr := strings.clone_to_cstring(s, allocator)
		if cerr != .None {
			for j in 0 ..< i {
				delete(arr[j], allocator)
			}
			delete(arr, allocator)
			return nil, false
		}
		arr[i] = cs
	}
	arr[len(items)] = nil
	return arr, true
}

@(private)
free_cstr_array :: proc(ptrs: []cstring, allocator: mem.Allocator) {
	for p in ptrs {
		if p != nil {
			delete(p, allocator)
		}
	}
	delete(ptrs, allocator)
}

@(private)
build_merged_env :: proc(overrides: []string, allocator: mem.Allocator) -> (ptrs: []cstring, ok: bool) {
	base_env, env_err := os.environ(allocator)
	if env_err != nil {
		return build_cstr_array(overrides, allocator)
	}
	defer {
		for s in base_env {
			delete(s, allocator)
		}
		delete(base_env, allocator)
	}

	merged, merr := make([dynamic]string, 0, len(base_env) + len(overrides), allocator)
	if merr != .None {
		return nil, false
	}
	defer delete(merged)

	for s in base_env {
		overridden := false
		if eq := strings.index_byte(s, '='); eq > 0 {
			prefix := s[:eq + 1]
			for ov in overrides {
				if strings.has_prefix(ov, prefix) {
					overridden = true
					break
				}
			}
		}
		if !overridden {
			_, _ = append(&merged, s)
		}
	}
	for ov in overrides {
		_, _ = append(&merged, ov)
	}
	return build_cstr_array(merged[:], allocator)
}

@(private)
set_cloexec :: proc(fd: posix.FD) {
	if fd >= 0 {
		_ = posix.fcntl(fd, .SETFD, c.int(posix.FD_CLOEXEC))
	}
}

@(private = "file")
child_dup_to_std :: proc(src: posix.FD, dst: posix.FD) {
	if src == dst {
		_ = posix.fcntl(dst, .SETFD, c.int(0))
	} else {
		_ = posix.dup2(src, dst)
	}
}

@(require_results)
spawn_process :: proc(opts: Spawn_Options, allocator: mem.Allocator) -> (Child_Process, Proc_Error) {
	if len(opts.argv) == 0 || len(opts.argv[0]) == 0 {
		return {}, .Invalid_Args
	}

	path_c, path_err := strings.clone_to_cstring(opts.argv[0], allocator)
	if path_err != .None {
		return {}, .Alloc_Failed
	}
	defer delete(path_c, allocator)

	argv_c, argv_ok := build_cstr_array(opts.argv, allocator)
	if !argv_ok {
		return {}, .Alloc_Failed
	}
	defer free_cstr_array(argv_c, allocator)

	envp_c, env_ok := build_merged_env(opts.env, allocator)
	if !env_ok {
		return {}, .Alloc_Failed
	}
	defer free_cstr_array(envp_c, allocator)

	cwd_c: cstring = nil
	if len(opts.cwd) > 0 {
		cs, cerr := strings.clone_to_cstring(opts.cwd, allocator)
		if cerr != .None {
			return {}, .Alloc_Failed
		}
		cwd_c = cs
	}
	defer if cwd_c != nil {
		delete(cwd_c, allocator)
	}

	exec_pipe: [2]posix.FD = {-1, -1}
	if posix.pipe(&exec_pipe) != .OK {
		return {}, .Spawn_Failed
	}
	set_cloexec(exec_pipe[0])
	set_cloexec(exec_pipe[1])

	stderr_pipe: [2]posix.FD = {-1, -1}
	if opts.capture_stderr {
		if posix.pipe(&stderr_pipe) != .OK {
			_ = posix.close(exec_pipe[0])
			_ = posix.close(exec_pipe[1])
			return {}, .Spawn_Failed
		}
		set_cloexec(stderr_pipe[0])
		set_cloexec(stderr_pipe[1])
	}

	stdout_pipe: [2]posix.FD = {-1, -1}
	if opts.capture_stdout {
		if posix.pipe(&stdout_pipe) != .OK {
			_ = posix.close(exec_pipe[0])
			_ = posix.close(exec_pipe[1])
			if stderr_pipe[0] >= 0 {
				_ = posix.close(stderr_pipe[0])
				_ = posix.close(stderr_pipe[1])
			}
			return {}, .Spawn_Failed
		}
		set_cloexec(stdout_pipe[0])
		set_cloexec(stdout_pipe[1])
	}

	pid := posix.fork()
	if pid < 0 {
		_ = posix.close(exec_pipe[0])
		_ = posix.close(exec_pipe[1])
		if stderr_pipe[0] >= 0 {
			_ = posix.close(stderr_pipe[0])
			_ = posix.close(stderr_pipe[1])
		}
		if stdout_pipe[0] >= 0 {
			_ = posix.close(stdout_pipe[0])
			_ = posix.close(stdout_pipe[1])
		}
		return {}, .Spawn_Failed
	}

	if pid == 0 {
		_ = posix.close(exec_pipe[0])

		// Relocate exec_pipe[1] to FD >= 3 if <= 2 before dup2ing stdin/stdout/stderr.
		err_w := exec_pipe[1]
		if err_w <= 2 {
			nfd := posix.FD(posix.fcntl(err_w, .DUPFD_CLOEXEC, c.int(3)))
			if nfd >= 3 {
				_ = posix.close(err_w)
				err_w = nfd
			}
		}

		out_w := stdout_pipe[1]
		if opts.capture_stdout && out_w >= 0 && out_w <= 2 && out_w != 1 {
			nfd := posix.FD(posix.fcntl(out_w, .DUPFD_CLOEXEC, c.int(3)))
			if nfd >= 3 {
				_ = posix.close(out_w)
				out_w = nfd
			}
		}
		se_w := stderr_pipe[1]
		if opts.capture_stderr && se_w >= 0 && se_w <= 2 && se_w != 2 {
			nfd := posix.FD(posix.fcntl(se_w, .DUPFD_CLOEXEC, c.int(3)))
			if nfd >= 3 {
				_ = posix.close(se_w)
				se_w = nfd
			}
		}

		if opts.new_process_group {
			_ = posix.setpgid(0, 0)
		}

		devnull_r := posix.open("/dev/null", {})
		if devnull_r >= 0 {
			child_dup_to_std(devnull_r, posix.FD(0))
			if devnull_r != 0 {
				_ = posix.close(devnull_r)
			}
		}

		if opts.capture_stdout {
			child_dup_to_std(out_w, posix.FD(1))
		} else if opts.merge_stdout_to_stderr && opts.capture_stderr {
			child_dup_to_std(se_w, posix.FD(1))
		} else if opts.merge_stdout_to_null {
			devnull_w := posix.open("/dev/null", {.WRONLY})
			if devnull_w >= 0 {
				child_dup_to_std(devnull_w, posix.FD(1))
				if devnull_w != 1 {
					_ = posix.close(devnull_w)
				}
			}
		}

		if opts.capture_stderr {
			child_dup_to_std(se_w, posix.FD(2))
		}

		// Close inherited descriptors >= 3 except exec-error pipe `err_w`.
		for fd := posix.FD(3); fd < 1024; fd += 1 {
			if fd != err_w {
				_ = posix.close(fd)
			}
		}

		if cwd_c != nil {
			if posix.chdir(cwd_c) != .OK {
				code := i32(posix.errno())
				buf := transmute([4]u8)code
				_ = posix.write(err_w, &buf[0], 4)
				_ = posix.close(err_w)
				posix._exit(126)
			}
		}

		_ = posix.execve(path_c, raw_data(argv_c), raw_data(envp_c))
		code := i32(posix.errno())
		buf := transmute([4]u8)code
		_ = posix.write(err_w, &buf[0], 4)
		_ = posix.close(err_w)
		posix._exit(127)
	}

	_ = posix.close(exec_pipe[1])
	if stderr_pipe[1] >= 0 {
		_ = posix.close(stderr_pipe[1])
	}
	if stdout_pipe[1] >= 0 {
		_ = posix.close(stdout_pipe[1])
	}

	if opts.new_process_group {
		_ = posix.setpgid(pid, pid)
		if i32(pid) > 1 {
			_ = register_active_pgid(i32(pid))
		}
	}

	err_buf: [4]u8
	got := 0
	for got < 4 {
		n := posix.read(exec_pipe[0], &err_buf[got], c.size_t(4 - got))
		if n < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			break
		}
		if n == 0 {
			break
		}
		got += int(n)
	}
	_ = posix.close(exec_pipe[0])

	if got > 0 {
		status: c.int
		for {
			rc := posix.waitpid(pid, &status, {})
			if rc < 0 && posix.errno() == .EINTR {
				continue
			}
			break
		}
		if opts.new_process_group && i32(pid) > 1 {
			unregister_active_pgid(i32(pid))
		}
		if stderr_pipe[0] >= 0 {
			_ = posix.close(stderr_pipe[0])
		}
		if stdout_pipe[0] >= 0 {
			_ = posix.close(stdout_pipe[0])
		}
		return {}, .Exec_Failed
	}

	return Child_Process{
		pid       = i32(pid),
		pgid      = i32(pid) if opts.new_process_group else 0,
		stderr_fd = i32(stderr_pipe[0]),
		stdout_fd = i32(stdout_pipe[0]),
		alive     = true,
	}, .None
}

poll_fd_read :: proc(
	fd: i32,
	buf: []u8,
	timeout_ms: int,
) -> (n: int, eof: bool, timed_out: bool, err: bool) {
	if fd < 0 {
		return 0, true, false, false
	}
	for {
		pfd := [1]posix.pollfd{{
			fd     = posix.FD(fd),
			events = {.IN},
		}}
		rc := posix.poll(&pfd[0], 1, c.int(timeout_ms))
		if rc < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			return 0, false, false, true
		}
		if rc == 0 {
			return 0, false, true, false
		}
		if .IN in pfd[0].revents || .HUP in pfd[0].revents || .ERR in pfd[0].revents {
			bytes_read := posix.read(posix.FD(fd), raw_data(buf), c.size_t(len(buf)))
			if bytes_read < 0 {
				if posix.errno() == .EINTR {
					continue
				}
				return 0, false, false, true
			}
			if bytes_read == 0 {
				return 0, true, false, false
			}
			return int(bytes_read), false, false, false
		}
		return 0, true, false, false
	}
}

close_fd :: proc(fd: i32) {
	if fd >= 0 {
		_ = posix.close(posix.FD(fd))
	}
}

signal_process_group :: proc(pgid: i32, sig: Process_Signal) -> bool {
	if pgid <= 1 {
		return false
	}
	psig: posix.Signal
	switch sig {
	case .Term:
		psig = .SIGTERM
	case .Kill:
		psig = .SIGKILL
	case .Zero:
		psig = .NONE
	}
	if posix.kill(posix.pid_t(-pgid), psig) == .OK {
		return true
	}
	return posix.errno() == .EPERM
}

signal_pid :: proc(pid: i32, sig: Process_Signal) -> bool {
	if pid <= 0 {
		return false
	}
	if pid <= 1 && sig != .Zero {
		return false
	}
	psig: posix.Signal
	switch sig {
	case .Term:
		psig = .SIGTERM
	case .Kill:
		psig = .SIGKILL
	case .Zero:
		psig = .NONE
	}
	if posix.kill(posix.pid_t(pid), psig) == .OK {
		return true
	}
	return posix.errno() == .EPERM
}

try_wait :: proc(child: ^Child_Process) -> bool {
	if child == nil || !child.alive || child.pid <= 0 {
		return true
	}
	status: c.int
	for {
		wpid := posix.waitpid(posix.pid_t(child.pid), &status, {.NOHANG})
		if wpid < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			if posix.errno() == .ECHILD {
				child.alive = false
				unregister_active_pgid(child.pgid)
				return true
			}
			return false
		}
		if wpid == 0 {
			return false
		}
		child.alive = false
		if posix.WIFEXITED(status) {
			child.exit_code = i32(posix.WEXITSTATUS(status))
			child.signaled = false
		} else if posix.WIFSIGNALED(status) {
			child.signaled = true
			child.signal = i32(posix.WTERMSIG(status))
			child.exit_code = 128 + child.signal
		}
		unregister_active_pgid(child.pgid)
		return true
	}
}

// Non-reaping leader exit check via POSIX waitid(EXITED | NOHANG | NOWAIT).
// Keeps `child.pid` reserved in the OS process table so `-pgid` can be safely
// swept with SIGTERM/SIGKILL without any PID-recycling race before final `reap_child`.
try_wait_nowait :: proc(child: ^Child_Process) -> bool {
	if child == nil || !child.alive || child.pid <= 0 {
		return true
	}
	for {
		sig_info: posix.siginfo_t
		wres := posix.waitid(.P_PID, posix.id_t(child.pid), &sig_info, {.EXITED, .NOHANG, .NOWAIT})
		if wres < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			if posix.errno() == .ECHILD {
				child.alive = false
				unregister_active_pgid(child.pgid)
				return true
			}
			return false
		}
		return sig_info.si_signo == .SIGCHLD
	}
}

// Poll `try_wait_nowait` up to `timeout_ms` without reaping the child leader.
wait_timeout_nowait :: proc(child: ^Child_Process, timeout_ms: int) -> bool {
	if try_wait_nowait(child) {
		return true
	}
	if timeout_ms <= 0 {
		return false
	}
	deadline := time.Tick{
		_nsec = time.tick_now()._nsec + i64(timeout_ms) * i64(time.Millisecond),
	}
	for {
		if try_wait_nowait(child) {
			return true
		}
		if time.tick_now()._nsec >= deadline._nsec {
			return false
		}
		time.sleep(5 * time.Millisecond)
	}
}

// Synchronously reap `child.pid` (blocking waitpid with EINTR retry) and unregister its PGID.
// MUST be called LAST after all `-pgid` signaling has finished.
reap_child :: proc(child: ^Child_Process) -> bool {
	if child == nil || !child.alive || child.pid <= 0 {
		if child != nil {
			unregister_active_pgid(child.pgid)
		}
		return true
	}
	status: c.int
	for {
		wpid := posix.waitpid(posix.pid_t(child.pid), &status, {})
		if wpid < 0 && posix.errno() == .EINTR {
			continue
		}
		child.alive = false
		if wpid == posix.pid_t(child.pid) {
			if posix.WIFEXITED(status) {
				child.exit_code = i32(posix.WEXITSTATUS(status))
				child.signaled = false
			} else if posix.WIFSIGNALED(status) {
				child.signaled = true
				child.signal = i32(posix.WTERMSIG(status))
				child.exit_code = 128 + child.signal
			}
		}
		unregister_active_pgid(child.pgid)
		return true
	}
}

wait_timeout :: proc(child: ^Child_Process, timeout_ms: int) -> bool {
	if try_wait(child) {
		return true
	}
	if timeout_ms <= 0 {
		return false
	}
	deadline := time.Tick{
		_nsec = time.tick_now()._nsec + i64(timeout_ms) * i64(time.Millisecond),
	}
	for {
		if try_wait(child) {
			return true
		}
		if time.tick_now()._nsec >= deadline._nsec {
			return false
		}
		time.sleep(5 * time.Millisecond)
	}
}

@(require_results)
is_pid_alive :: proc(pid: i32) -> bool {
	if pid <= 0 {
		return false
	}
	if posix.kill(posix.pid_t(pid), .NONE) == .OK {
		return true
	}
	return posix.errno() == .EPERM
}

@(require_results)
current_euid :: proc() -> u32 {
	return u32(posix.geteuid())
}

@(require_results)
ensure_owner_only_dir :: proc(path: string, allocator: mem.Allocator) -> bool {
	if len(path) == 0 {
		return false
	}
	path_c, cerr := strings.clone_to_cstring(path, allocator)
	if cerr != .None {
		return false
	}
	defer delete(path_c, allocator)

	mode_0700 := posix.mode_t{.IRUSR, .IWUSR, .IXUSR}
	if posix.mkdir(path_c, mode_0700) != .OK && posix.errno() != .EEXIST {
		if mk_err := os.make_directory_all(path, os.perm(0o700)); mk_err != nil && !os.is_directory(path) {
			return false
		}
	}

	st: posix.stat_t
	if posix.lstat(path_c, &st) != .OK {
		return false
	}
	if !posix.S_ISDIR(st.st_mode) || st.st_uid != posix.geteuid() {
		return false
	}
	bad_bits := posix.mode_t{.IRGRP, .IWGRP, .IXGRP, .IROTH, .IWOTH, .IXOTH}
	if (st.st_mode & bad_bits) != {} {
		if posix.chmod(path_c, mode_0700) != .OK {
			return false
		}
		if posix.lstat(path_c, &st) != .OK {
			return false
		}
		if !posix.S_ISDIR(st.st_mode) || st.st_uid != posix.geteuid() || (st.st_mode & bad_bits) != {} {
			return false
		}
	}
	return true
}

@(require_results)
mkdir_exclusive_0700 :: proc(path: string, allocator: mem.Allocator) -> bool {
	if len(path) == 0 {
		return false
	}
	path_c, cerr := strings.clone_to_cstring(path, allocator)
	if cerr != .None {
		return false
	}
	defer delete(path_c, allocator)
	return posix.mkdir(path_c, posix.mode_t{.IRUSR, .IWUSR, .IXUSR}) == .OK
}

@(require_results)
has_live_process_in_pgid :: proc(pgid: i32, allocator: mem.Allocator) -> bool {
	_ = allocator
	return signal_process_group(pgid, .Zero)
}

@(require_results)
is_running_as_root :: proc() -> bool {
	return posix.geteuid() == 0 || posix.getuid() == 0
}

@(require_results)
is_in_container :: proc(allocator: mem.Allocator) -> bool {
	_ = allocator
	return false
}
