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
		if opts.new_process_group {
			_ = posix.setpgid(0, 0)
		}

		devnull_r := posix.open("/dev/null", {})
		if devnull_r >= 0 {
			_ = posix.dup2(devnull_r, posix.FD(0))
			if devnull_r > 2 {
				_ = posix.close(devnull_r)
			}
		}

		if opts.capture_stdout {
			_ = posix.dup2(stdout_pipe[1], posix.FD(1))
			_ = posix.close(stdout_pipe[0])
			_ = posix.close(stdout_pipe[1])
		} else if opts.merge_stdout_to_null {
			devnull_w := posix.open("/dev/null", {.WRONLY})
			if devnull_w >= 0 {
				_ = posix.dup2(devnull_w, posix.FD(1))
				if devnull_w > 2 {
					_ = posix.close(devnull_w)
				}
			}
		}

		if opts.capture_stderr {
			_ = posix.dup2(stderr_pipe[1], posix.FD(2))
			_ = posix.close(stderr_pipe[0])
			_ = posix.close(stderr_pipe[1])
		}

		if cwd_c != nil {
			if posix.chdir(cwd_c) != .OK {
				code := i32(posix.errno())
				buf := transmute([4]u8)code
				_ = posix.write(exec_pipe[1], &buf[0], 4)
				_ = posix.close(exec_pipe[1])
				posix._exit(126)
			}
		}

		_ = posix.execve(path_c, raw_data(argv_c), raw_data(envp_c))
		code := i32(posix.errno())
		buf := transmute([4]u8)code
		_ = posix.write(exec_pipe[1], &buf[0], 4)
		_ = posix.close(exec_pipe[1])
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
		_ = posix.waitpid(pid, &status, {})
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
	if pgid <= 0 {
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
	wpid := posix.waitpid(posix.pid_t(child.pid), &status, {.NOHANG})
	if wpid < 0 {
		if posix.errno() == .ECHILD {
			child.alive = false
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
	return true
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
