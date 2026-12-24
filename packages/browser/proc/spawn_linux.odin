#+vet explicit-allocators
#+build linux
package browser_proc

import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/linux"
import "core:time"

PR_SET_PDEATHSIG :: i32(1)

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

@(private = "file")
child_close_fds_above_2 :: proc "contextless" (keep_fd: linux.Fd) {
	if keep_fd > 3 {
		err1 := linux.close_range(linux.Fd(3), keep_fd - 1, {})
		err2 := linux.close_range(keep_fd + 1, linux.Fd(max(i32)), {})
		if err1 == .NONE && err2 == .NONE {
			return
		}
	} else if keep_fd == 3 {
		if linux.close_range(linux.Fd(4), linux.Fd(max(i32)), {}) == .NONE {
			return
		}
	} else {
		if linux.close_range(linux.Fd(3), linux.Fd(max(i32)), {}) == .NONE {
			return
		}
	}
	// Fallback when kernel lacks close_range (< 5.9).
	for fd := linux.Fd(3); fd < 1024; fd += 1 {
		if fd != keep_fd {
			_ = linux.close(fd)
		}
	}
}

@(private = "file")
child_dup_to_std :: proc "contextless" (src: linux.Fd, dst: linux.Fd) {
	if src == dst {
		// Clear FD_CLOEXEC so the descriptor survives execve.
		_ = linux.fcntl(dst, linux.F_SETFD, {})
	} else {
		_, _ = linux.dup2(src, dst)
	}
}

// Spawn a child process directly via fork + execve (NEVER /bin/sh) on the caller's thread.
// Enforces setpgid(0, 0), PR_SET_PDEATHSIG(SIGKILL) with 4 uint args + getppid race check,
// FD >= 3 relocation & full FD hygiene, and an O_CLOEXEC exec-error pipe.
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
		c, cerr := strings.clone_to_cstring(opts.cwd, allocator)
		if cerr != .None {
			return {}, .Alloc_Failed
		}
		cwd_c = c
	}
	defer if cwd_c != nil {
		delete(cwd_c, allocator)
	}

	exec_pipe: [2]linux.Fd = {-1, -1}
	if linux.pipe2(&exec_pipe, {.CLOEXEC}) != .NONE {
		return {}, .Spawn_Failed
	}

	stderr_pipe: [2]linux.Fd = {-1, -1}
	if opts.capture_stderr {
		if linux.pipe2(&stderr_pipe, {.CLOEXEC}) != .NONE {
			_ = linux.close(exec_pipe[0])
			_ = linux.close(exec_pipe[1])
			return {}, .Spawn_Failed
		}
	}

	stdout_pipe: [2]linux.Fd = {-1, -1}
	if opts.capture_stdout {
		if linux.pipe2(&stdout_pipe, {.CLOEXEC}) != .NONE {
			_ = linux.close(exec_pipe[0])
			_ = linux.close(exec_pipe[1])
			if stderr_pipe[0] >= 0 {
				_ = linux.close(stderr_pipe[0])
				_ = linux.close(stderr_pipe[1])
			}
			return {}, .Spawn_Failed
		}
	}

	parent_pid := linux.getpid()
	pid, fork_err := linux.fork()
	if fork_err != .NONE {
		_ = linux.close(exec_pipe[0])
		_ = linux.close(exec_pipe[1])
		if stderr_pipe[0] >= 0 {
			_ = linux.close(stderr_pipe[0])
			_ = linux.close(stderr_pipe[1])
		}
		if stdout_pipe[0] >= 0 {
			_ = linux.close(stdout_pipe[0])
			_ = linux.close(stdout_pipe[1])
		}
		return {}, .Spawn_Failed
	}

	if pid == 0 {
		// Child process: strictly async-signal-safe syscalls only (zero allocations).
		_ = linux.close(exec_pipe[0])

		// Relocate exec_pipe[1] to FD >= 3 if <= 2 before dup2ing stdin/stdout/stderr.
		err_w := exec_pipe[1]
		if err_w <= 2 {
			new_fd, derr := linux.fcntl(err_w, linux.F_DUPFD_CLOEXEC, linux.Fd(3))
			if derr == .NONE && new_fd >= 3 {
				_ = linux.close(err_w)
				err_w = new_fd
			}
		}

		// Relocate stdout/stderr write ends above 2 if they collide with stdio slots we're about to overwrite.
		out_w := stdout_pipe[1]
		if opts.capture_stdout && out_w >= 0 && out_w <= 2 && out_w != 1 {
			if nfd, derr := linux.fcntl(out_w, linux.F_DUPFD_CLOEXEC, linux.Fd(3)); derr == .NONE && nfd >= 3 {
				_ = linux.close(out_w)
				out_w = nfd
			}
		}
		se_w := stderr_pipe[1]
		if opts.capture_stderr && se_w >= 0 && se_w <= 2 && se_w != 2 {
			if nfd, derr := linux.fcntl(se_w, linux.F_DUPFD_CLOEXEC, linux.Fd(3)); derr == .NONE && nfd >= 3 {
				_ = linux.close(se_w)
				se_w = nfd
			}
		}

		if opts.new_process_group {
			_ = linux.setpgid(0, 0)
		}
		if opts.pdeathsig_kill {
			// Odin linux.prctl ALWAYS indexes 4 uint args!
			_ = linux.prctl(PR_SET_PDEATHSIG, uint(linux.Signal.SIGKILL), 0, 0, 0)
			if linux.getppid() != parent_pid {
				linux.exit(127)
			}
		}

		// Redirect stdin to /dev/null.
		devnull_r, dn_err := linux.open("/dev/null", {})
		if dn_err == .NONE {
			child_dup_to_std(devnull_r, linux.Fd(0))
			if devnull_r != 0 {
				_ = linux.close(devnull_r)
			}
		}

		if opts.capture_stdout {
			child_dup_to_std(out_w, linux.Fd(1))
		} else if opts.merge_stdout_to_stderr && opts.capture_stderr {
			child_dup_to_std(se_w, linux.Fd(1))
		} else if opts.merge_stdout_to_null {
			devnull_w, dnw_err := linux.open("/dev/null", {.WRONLY})
			if dnw_err == .NONE {
				child_dup_to_std(devnull_w, linux.Fd(1))
				if devnull_w != 1 {
					_ = linux.close(devnull_w)
				}
			}
		}

		if opts.capture_stderr {
			child_dup_to_std(se_w, linux.Fd(2))
		}

		// Close ALL inherited descriptors >= 3 except exec-error pipe `err_w`.
		child_close_fds_above_2(err_w)

		if cwd_c != nil {
			chdir_err := linux.chdir(cwd_c)
			if chdir_err != .NONE {
				code := i32(chdir_err)
				buf := transmute([4]u8)code
				_, _ = linux.write(err_w, buf[:])
				_ = linux.close(err_w)
				linux.exit(126)
			}
		}

		exec_errno := linux.execve(path_c, raw_data(argv_c), raw_data(envp_c))
		code := i32(exec_errno)
		buf := transmute([4]u8)code
		_, _ = linux.write(err_w, buf[:])
		_ = linux.close(err_w)
		linux.exit(127)
	}

	// Parent process.
	_ = linux.close(exec_pipe[1])
	if stderr_pipe[1] >= 0 {
		_ = linux.close(stderr_pipe[1])
	}
	if stdout_pipe[1] >= 0 {
		_ = linux.close(stdout_pipe[1])
	}

	if opts.new_process_group {
		_ = linux.setpgid(pid, pid)
		if i32(pid) > 1 {
			_ = register_active_pgid(i32(pid))
		}
	}

	// Read from exec_pipe[0]: EOF (0 bytes) means execve succeeded; 4 bytes means child failed.
	err_buf: [4]u8
	got := 0
	for got < 4 {
		n, rerr := linux.read(exec_pipe[0], err_buf[got:])
		if rerr == .EINTR {
			continue
		}
		if rerr != .NONE || n <= 0 {
			break
		}
		got += n
	}
	_ = linux.close(exec_pipe[0])

	if got > 0 {
		// Child failed before/during execve -> reap immediately (EINTR-safe!) and close pipes.
		status: u32
		for {
			_, werr := linux.wait4(pid, &status, {}, nil)
			if werr != .EINTR {
				break
			}
		}
		if opts.new_process_group && i32(pid) > 1 {
			unregister_active_pgid(i32(pid))
		}
		if stderr_pipe[0] >= 0 {
			_ = linux.close(stderr_pipe[0])
		}
		if stdout_pipe[0] >= 0 {
			_ = linux.close(stdout_pipe[0])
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
		pfd := [1]linux.Poll_Fd{{
			fd     = linux.Fd(fd),
			events = {.IN},
		}}
		rc, perr := linux.poll(pfd[:], i32(timeout_ms))
		if perr == .EINTR {
			continue
		}
		if perr != .NONE {
			return 0, false, false, true
		}
		if rc == 0 {
			return 0, false, true, false
		}
		if .IN in pfd[0].revents || .HUP in pfd[0].revents || .ERR in pfd[0].revents {
			bytes_read, rerr := linux.read(linux.Fd(fd), buf)
			if rerr == .EINTR {
				continue
			}
			if rerr != .NONE {
				return 0, false, false, true
			}
			if bytes_read == 0 {
				return 0, true, false, false
			}
			return bytes_read, false, false, false
		}
		return 0, true, false, false
	}
}

close_fd :: proc(fd: i32) {
	if fd >= 0 {
		_ = linux.close(linux.Fd(fd))
	}
}

// Guard `pgid <= 1` so we NEVER accidentally invoke `kill(-1, SIGKILL)` (all user processes)!
signal_process_group :: proc(pgid: i32, sig: Process_Signal) -> bool {
	if pgid <= 1 {
		return false
	}
	lsig: linux.Signal
	switch sig {
	case .Term:
		lsig = .SIGTERM
	case .Kill:
		lsig = .SIGKILL
	case .Zero:
		lsig = linux.Signal(0)
	}
	err := linux.kill(linux.Pid(-pgid), lsig)
	return err == .NONE || err == .EPERM
}

signal_pid :: proc(pid: i32, sig: Process_Signal) -> bool {
	if pid <= 0 {
		return false
	}
	if pid <= 1 && sig != .Zero {
		return false
	}
	lsig: linux.Signal
	switch sig {
	case .Term:
		lsig = .SIGTERM
	case .Kill:
		lsig = .SIGKILL
	case .Zero:
		lsig = linux.Signal(0)
	}
	err := linux.kill(linux.Pid(pid), lsig)
	return err == .NONE || err == .EPERM
}

try_wait :: proc(child: ^Child_Process) -> bool {
	if child == nil || !child.alive || child.pid <= 0 {
		return true
	}
	status: u32
	for {
		wpid, werr := linux.wait4(linux.Pid(child.pid), &status, {.WNOHANG}, nil)
		if werr == .EINTR {
			continue
		}
		if werr == .ECHILD {
			child.alive = false
			unregister_active_pgid(child.pgid)
			return true
		}
		if werr != .NONE || wpid == 0 {
			return false
		}
		child.alive = false
		if linux.WIFEXITED(status) {
			child.exit_code = i32(linux.WEXITSTATUS(status))
			child.signaled = false
		} else if linux.WIFSIGNALED(status) {
			child.signaled = true
			child.signal = i32(status & 0x7f)
			child.exit_code = 128 + child.signal
		}
		unregister_active_pgid(child.pgid)
		return true
	}
}

// Non-reaping leader exit check via waitid(WEXITED | WNOHANG | WNOWAIT).
// Leaves `child.pid` reserved in the kernel process table so `-pgid` can be safely
// signaled with SIGTERM/SIGKILL without any PID-recycling race before final `reap_child`.
try_wait_nowait :: proc(child: ^Child_Process) -> bool {
	if child == nil || !child.alive || child.pid <= 0 {
		return true
	}
	for {
		sig_info: linux.Sig_Info
		wi_err := linux.waitid(.PID, linux.Id(child.pid), &sig_info, {.WEXITED, .WNOHANG, .WNOWAIT}, nil)
		if wi_err == .EINTR {
			continue
		}
		if wi_err == .ECHILD {
			child.alive = false
			unregister_active_pgid(child.pgid)
			return true
		}
		if wi_err != .NONE {
			return false
		}
		return sig_info.signo == .SIGCHLD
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

// Synchronously reap `child.pid` (blocking wait4 with EINTR retry) and unregister its PGID.
// MUST be called LAST after all `-pgid` signaling has finished.
reap_child :: proc(child: ^Child_Process) -> bool {
	if child == nil || !child.alive || child.pid <= 0 {
		if child != nil {
			unregister_active_pgid(child.pgid)
		}
		return true
	}
	status: u32
	for {
		wpid, werr := linux.wait4(linux.Pid(child.pid), &status, {}, nil)
		if werr == .EINTR {
			continue
		}
		child.alive = false
		if werr == .NONE && wpid == linux.Pid(child.pid) {
			if linux.WIFEXITED(status) {
				child.exit_code = i32(linux.WEXITSTATUS(status))
				child.signaled = false
			} else if linux.WIFSIGNALED(status) {
				child.signaled = true
				child.signal = i32(status & 0x7f)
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
	err := linux.kill(linux.Pid(pid), linux.Signal(0))
	return err == .NONE || err == .EPERM
}

@(require_results)
current_euid :: proc() -> u32 {
	return u32(linux.geteuid())
}

// Verify `path` is a real directory (not a symlink!) owned by current EUID with mode 0700 (no group/other bits).
// Creates it with 0700 if absent, then verifies via lstat().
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

	mode_0700 := linux.Mode{.IRUSR, .IWUSR, .IXUSR}
	merr := linux.mkdir(path_c, mode_0700)
	if merr != .NONE && merr != .EEXIST {
		// Try creating parents via os.make_directory_all then mkdir/verify leaf.
		if mk_err := os.make_directory_all(path, os.perm(0o700)); mk_err != nil && !os.is_directory(path) {
			return false
		}
	}

	st: linux.Stat
	if linux.lstat(path_c, &st) != .NONE {
		return false
	}
	raw_mode := transmute(u32)st.mode
	is_dir := (raw_mode & 0o170000) == 0o040000
	if !is_dir {
		return false
	}
	if st.uid != linux.geteuid() {
		return false
	}
	if (raw_mode & 0o077) != 0 {
		// Tighten perms if we own it, then re-verify.
		if linux.chmod(path_c, mode_0700) != .NONE {
			return false
		}
		if linux.lstat(path_c, &st) != .NONE {
			return false
		}
		raw_mode = transmute(u32)st.mode
		if (raw_mode & 0o170000) != 0o040000 || st.uid != linux.geteuid() || (raw_mode & 0o077) != 0 {
			return false
		}
	}
	return true
}

// Exclusively create a new 0700 directory (fails if target already exists or is a symlink).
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
	return linux.mkdir(path_c, linux.Mode{.IRUSR, .IWUSR, .IXUSR}) == .NONE
}

// Check whether any non-zombie process is still running in process group `pgid`.
// Uses `/proc/<pid>/stat` on Linux so dead reparented zombies under a non-reaping container PID 1
// are not mistaken for surviving live processes.
@(require_results)
has_live_process_in_pgid :: proc(pgid: i32, allocator: mem.Allocator) -> bool {
	if pgid <= 1 {
		return false
	}
	if !signal_process_group(pgid, .Zero) {
		return false
	}
	entries, err := os.read_directory_by_path("/proc", 0, allocator)
	if err != nil {
		return true
	}
	defer os.file_info_slice_delete(entries, allocator)

	for fi in entries {
		if fi.type != .Directory {
			continue
		}
		if len(fi.name) == 0 || fi.name[0] < '0' || fi.name[0] > '9' {
			continue
		}
		stat_path, jerr := strings.concatenate({"/proc/", fi.name, "/stat"}, allocator)
		if jerr != .None {
			continue
		}
		data, rerr := os.read_entire_file(stat_path, allocator)
		delete(stat_path, allocator)
		if rerr != nil {
			continue
		}
		s := string(data)
		rparen := strings.last_index_byte(s, ')')
		is_live_member := false
		if rparen >= 0 && rparen + 2 < len(s) {
			rest := strings.trim_left_space(s[rparen + 1:])
			if len(rest) > 0 && rest[0] != 'Z' && rest[0] != 'X' {
				sp1 := strings.index_byte(rest, ' ')
				if sp1 > 0 {
					after_state := strings.trim_left_space(rest[sp1 + 1:])
					sp2 := strings.index_byte(after_state, ' ')
					if sp2 > 0 {
						after_ppid := strings.trim_left_space(after_state[sp2 + 1:])
						sp3 := strings.index_byte(after_ppid, ' ')
						pgrp_str := after_ppid[:sp3] if sp3 > 0 else after_ppid
						if pgrp_val, ok := strconv.parse_int(pgrp_str); ok && i32(pgrp_val) == pgid {
							is_live_member = true
						}
					}
				}
			}
		}
		delete(data, allocator)
		if is_live_member {
			return true
		}
	}
	return false
}

@(require_results)
is_running_as_root :: proc() -> bool {
	return linux.geteuid() == 0 || linux.getuid() == 0
}

@(require_results)
is_in_container :: proc(allocator: mem.Allocator) -> bool {
	if os.exists("/.dockerenv") || os.exists("/run/.containerenv") {
		return true
	}
	if data, err := os.read_entire_file("/proc/1/cgroup", allocator); err == nil {
		defer delete(data, allocator)
		s := string(data)
		if strings.contains(s, "docker") ||
		   strings.contains(s, "containerd") ||
		   strings.contains(s, "kubepods") ||
		   strings.contains(s, "lxc") ||
		   strings.contains(s, "podman") {
			return true
		}
	}
	// Detect restricted sandbox / NoNewPrivs / seccomp environments where Chrome's
	// nested SUID/userns sandbox cannot initialize.
	if status_data, serr := os.read_entire_file("/proc/self/status", allocator); serr == nil {
		defer delete(status_data, allocator)
		st := string(status_data)
		if strings.contains(st, "NoNewPrivs:\t1") || strings.contains(st, "Seccomp:\t2") {
			return true
		}
	}
	return false
}
