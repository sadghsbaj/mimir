#+vet explicit-allocators
package fuzz

import "core:c"
import "core:crypto"
import "core:encoding/endian"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:time"
import bproc "mimir_browser:proc"

// Binary IPC frame magic and header size ("MMFZ" + u8 type + 3B pad + u32 LE payload_len).
IPC_MAGIC_0 :: u8('M')
IPC_MAGIC_1 :: u8('M')
IPC_MAGIC_2 :: u8('F')
IPC_MAGIC_3 :: u8('Z')
IPC_HEADER_SIZE :: 12
IPC_MAX_FRAME_BYTES :: 32 * 1024 * 1024 // 32 MiB hard guard

// Parent -> Child commands (written to FD 3).
IPC_Msg_Type :: enum u8 {
	Init         = 1,
	Run_Batch    = 2,
	Shutdown     = 3,
	// Child -> Parent replies (read from FD 4).
	Init_Ok      = 101,
	Init_Err     = 102,
	Batch_Result = 103,
}

IPC_Status :: enum u8 {
	Ok       = 0,
	Timeout  = 1,
	Eof      = 2,
	Protocol = 3,
	IO_Error = 4,
}

// Decoded MSG_BATCH_RESULT reply from the Node/V8 worker.
Worker_Batch_Reply :: struct {
	crashed:         bool,
	dirty_proto:     bool,
	oracle:          Fuzz_Oracle_Kind,
	executed_count:  u32,
	edges:           []Edge_Hit,
	error_name:      string,
	error_message:   string,
	stack:           string,
	polluted_target: string,
	polluted_key:    string,
}

worker_batch_reply_destroy :: proc(r: ^Worker_Batch_Reply, allocator: mem.Allocator) {
	if r == nil {
		return
	}
	if len(r.edges) > 0 {
		delete(r.edges, allocator)
	}
	if len(r.error_name) > 0 {
		delete(r.error_name, allocator)
	}
	if len(r.error_message) > 0 {
		delete(r.error_message, allocator)
	}
	if len(r.stack) > 0 {
		delete(r.stack, allocator)
	}
	if len(r.polluted_target) > 0 {
		delete(r.polluted_target, allocator)
	}
	if len(r.polluted_key) > 0 {
		delete(r.polluted_key, allocator)
	}
	r^ = {}
}

// Live Node/V8 worker subprocess connected via dedicated binary IPC pipes (FD 3 / FD 4)
// and separate stdout/stderr drain pipes (FD 1 / FD 2).
Worker_Process :: struct {
	pid:         posix.pid_t,
	cmd_write:   posix.FD, // parent writes -> child FD 3
	rep_read:    posix.FD, // parent reads  <- child FD 4
	out_read:    posix.FD, // parent drains <- child FD 1
	err_read:    posix.FD, // parent drains <- child FD 2
	initialized: bool,
	alive:       bool,
	stderr_tail: [dynamic]u8,
	stdout_tail: [dynamic]u8,
	allocator:   mem.Allocator,
}

@(private = "file")
_STDIO_TAIL_MAX :: 8192

@(private = "file")
_DRAIN_MAX_READS_PER_POLL :: 16

@(private = "file")
_DRAIN_MAX_BYTES_PER_POLL :: 64 * 1024

@(private = "file")
_sigpipe_installed: u32 = 0

@(private = "file")
_set_nonblock :: proc(fd: posix.FD) {
	if fd < 0 {
		return
	}
	flags := posix.fcntl(fd, .GETFL)
	if flags >= 0 {
		_ = posix.fcntl(fd, .SETFL, flags | c.int(posix.O_NONBLOCK))
	}
}

@(private = "file")
_close_fd :: proc(fd: ^posix.FD) {
	if fd != nil && fd^ >= 0 {
		_ = posix.close(fd^)
		fd^ = -1
	}
}

// One-time POSIX sigaction(SIGPIPE, SIG_IGN) in parent process so closed pipe writes return EPIPE.
@(private = "file")
_ignore_sigpipe_once :: proc() {
	if sync.atomic_exchange(&_sigpipe_installed, 1) == 0 {
		act: posix.sigaction_t
		act.sa_handler = auto_cast posix.SIG_IGN
		_ = posix.sigaction(.SIGPIPE, &act, nil)
	}
}

@(private = "file")
_reset_sigpipe_default_child :: proc() {
	act: posix.sigaction_t
	act.sa_handler = auto_cast posix.SIG_DFL
	_ = posix.sigaction(.SIGPIPE, &act, nil)
}

@(private = "package")
_write_all_fd :: proc(fd: posix.FD, data: []u8) -> bool {
	off := 0
	for off < len(data) {
		rem := len(data) - off
		n := posix.write(fd, raw_data(data[off:]), c.size_t(rem))
		if n > 0 {
			off += int(n)
			continue
		}
		if n < 0 && posix.errno() == .EINTR {
			continue
		}
		return false
	}
	return true
}

@(private = "package")
_random_hex_16 :: proc(dst: ^[32]u8) {
	raw: [16]u8
	crypto.rand_bytes(raw[:])
	hex := "0123456789abcdef"
	for b, i in raw {
		dst[i * 2] = hex[b >> 4]
		dst[i * 2 + 1] = hex[b & 0x0F]
	}
}

// Ensure `/tmp/mimir-fuzz-<euid>` exists as an owner-only 0700 directory (rejecting symlinks/wrong owner/group-other perms).
@(private = "file", require_results)
_ensure_secure_tmp_dir :: proc(allocator: mem.Allocator) -> (dir: string, ok: bool) {
	euid := posix.geteuid()
	tmp_dir := fmt.aprintf("/tmp/mimir-fuzz-%d", u64(euid), allocator = allocator)
	cdir, cerr := strings.clone_to_cstring(tmp_dir, allocator)
	if cerr != .None {
		delete(tmp_dir, allocator)
		return "", false
	}
	defer delete(cdir, allocator)

	_ = posix.mkdir(cdir, posix.S_IRWXU)

	st: posix.stat_t
	if posix.lstat(cdir, &st) != .OK {
		delete(tmp_dir, allocator)
		return "", false
	}
	forbidden_bits := posix.mode_t{.IRGRP, .IWGRP, .IXGRP, .IROTH, .IWOTH, .IXOTH}
	if !posix.S_ISDIR(st.st_mode) || st.st_uid != euid || (st.st_mode & forbidden_bits) != {} {
		delete(tmp_dir, allocator)
		return "", false
	}
	return tmp_dir, true
}

// Materialize the embedded Node/V8 worker script via O_CREAT|O_EXCL|O_NOFOLLOW|O_CLOEXEC (0600)
// with cryptographically random filename and secure 0700 `/tmp/mimir-fuzz-<euid>` fallback.
// Caller MUST remove the file via `remove_temp_worker_file`.
@(require_results)
write_temp_worker_file :: proc(
	cache_dir: string,
	allocator: mem.Allocator,
) -> (path: string, ok: bool) {
	dir := cache_dir
	dir_owned := false
	defer if dir_owned {
		delete(dir, allocator)
	}

	if len(dir) > 0 {
		if !os.is_directory(dir) {
			if mk_err := os.make_directory_all(dir); mk_err != nil && mk_err != .Exist {
				dir = ""
			}
		}
	}
	if len(dir) == 0 {
		sec_dir, sec_ok := _ensure_secure_tmp_dir(allocator)
		if !sec_ok {
			return "", false
		}
		dir = sec_dir
		dir_owned = true
	}

	pid := u64(posix.getpid())
	data := transmute([]u8)string(WORKER_JS_SOURCE)

	for _ in 0 ..< 8 {
		rand_hex: [32]u8 = ---
		_random_hex_16(&rand_hex)

		fname := fmt.aprintf(".mimir-fuzz-worker-%d-%s.mjs", pid, string(rand_hex[:]), allocator = allocator)
		full, jerr := os.join_path({dir, fname}, allocator)
		delete(fname, allocator)
		if jerr != .None {
			return "", false
		}

		cpath, cerr := strings.clone_to_cstring(full, allocator)
		if cerr != .None {
			delete(full, allocator)
			return "", false
		}

		fd := posix.open(
			cpath,
			{.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC},
			{.IRUSR, .IWUSR},
		)
		delete(cpath, allocator)

		if fd < 0 {
			err := posix.errno()
			delete(full, allocator)
			if err == .EEXIST {
				continue
			}
			return "", false
		}

		wrote_ok := _write_all_fd(fd, data)
		_ = posix.close(fd)
		if !wrote_ok {
			_ = os.remove(full)
			delete(full, allocator)
			return "", false
		}
		return full, true
	}

	return "", false
}

remove_temp_worker_file :: proc(path: string) {
	if len(path) > 0 {
		_ = os.remove(path)
	}
}

// Spawn `node --disable-warning=ExperimentalWarning <worker_script_path>` with dedicated FD 3/4 IPC.
// When `working_dir` is non-empty, changes the child process working directory before execvp.
@(require_results)
worker_spawn :: proc(
	w: ^Worker_Process,
	node_binary: string,
	worker_script_path: string,
	allocator: mem.Allocator,
	working_dir: string = "",
) -> bool {
	if w == nil || len(worker_script_path) == 0 {
		return false
	}
	_ignore_sigpipe_once()

	// Clean up any prior state on `w` if caller is respawning into an existing slot.
	if w.initialized {
		worker_kill_and_reap(w)
	}

	w^ = Worker_Process{
		pid         = -1,
		cmd_write   = -1,
		rep_read    = -1,
		out_read    = -1,
		err_read    = -1,
		initialized = false,
		alive       = false,
		allocator   = allocator,
	}

	out_tail, oerr := make([dynamic]u8, 0, 256, allocator)
	if oerr != .None {
		return false
	}
	err_tail, eerr := make([dynamic]u8, 0, 256, allocator)
	if eerr != .None {
		delete(out_tail)
		return false
	}
	w.stdout_tail = out_tail
	w.stderr_tail = err_tail

	cmd_pipe: [2]posix.FD = {-1, -1}
	rep_pipe: [2]posix.FD = {-1, -1}
	out_pipe: [2]posix.FD = {-1, -1}
	err_pipe: [2]posix.FD = {-1, -1}

	if !_proc_pipe_cloexec(&cmd_pipe) ||
		!_proc_pipe_cloexec(&rep_pipe) ||
		!_proc_pipe_cloexec(&out_pipe) ||
		!_proc_pipe_cloexec(&err_pipe) {
		_close_fd(&cmd_pipe[0]); _close_fd(&cmd_pipe[1])
		_close_fd(&rep_pipe[0]); _close_fd(&rep_pipe[1])
		_close_fd(&out_pipe[0]); _close_fd(&out_pipe[1])
		_close_fd(&err_pipe[0]); _close_fd(&err_pipe[1])
		delete(w.stdout_tail)
		delete(w.stderr_tail)
		w.stdout_tail = nil
		w.stderr_tail = nil
		return false
	}

	bin := node_binary if len(node_binary) > 0 else "node"
	c_bin, bin_err := strings.clone_to_cstring(bin, allocator)
	if bin_err != .None {
		_close_fd(&cmd_pipe[0]); _close_fd(&cmd_pipe[1])
		_close_fd(&rep_pipe[0]); _close_fd(&rep_pipe[1])
		_close_fd(&out_pipe[0]); _close_fd(&out_pipe[1])
		_close_fd(&err_pipe[0]); _close_fd(&err_pipe[1])
		delete(w.stdout_tail)
		delete(w.stderr_tail)
		w.stdout_tail = nil
		w.stderr_tail = nil
		return false
	}
	defer delete(c_bin, allocator)

	c_script, scr_err := strings.clone_to_cstring(worker_script_path, allocator)
	if scr_err != .None {
		_close_fd(&cmd_pipe[0]); _close_fd(&cmd_pipe[1])
		_close_fd(&rep_pipe[0]); _close_fd(&rep_pipe[1])
		_close_fd(&out_pipe[0]); _close_fd(&out_pipe[1])
		_close_fd(&err_pipe[0]); _close_fd(&err_pipe[1])
		delete(w.stdout_tail)
		delete(w.stderr_tail)
		w.stdout_tail = nil
		w.stderr_tail = nil
		return false
	}
	defer delete(c_script, allocator)

	c_cwd: cstring = nil
	if len(working_dir) > 0 {
		cwd_s, cwd_err := strings.clone_to_cstring(working_dir, allocator)
		if cwd_err != .None {
			_close_fd(&cmd_pipe[0]); _close_fd(&cmd_pipe[1])
			_close_fd(&rep_pipe[0]); _close_fd(&rep_pipe[1])
			_close_fd(&out_pipe[0]); _close_fd(&out_pipe[1])
			_close_fd(&err_pipe[0]); _close_fd(&err_pipe[1])
			delete(w.stdout_tail)
			delete(w.stderr_tail)
			w.stdout_tail = nil
			w.stderr_tail = nil
			return false
		}
		c_cwd = cwd_s
	}
	defer if c_cwd != nil {
		delete(c_cwd, allocator)
	}

	c_flag: cstring = "--disable-warning=ExperimentalWarning"
	c_sm_flag: cstring = "--enable-source-maps"
	argv := [5]cstring{c_bin, c_flag, c_sm_flag, c_script, nil}

	parent_pid := posix.getpid()
	pid := posix.fork()
	if pid < 0 {
		_close_fd(&cmd_pipe[0]); _close_fd(&cmd_pipe[1])
		_close_fd(&rep_pipe[0]); _close_fd(&rep_pipe[1])
		_close_fd(&out_pipe[0]); _close_fd(&out_pipe[1])
		_close_fd(&err_pipe[0]); _close_fd(&err_pipe[1])
		delete(w.stdout_tail)
		delete(w.stderr_tail)
		w.stdout_tail = nil
		w.stderr_tail = nil
		return false
	}

	if pid == 0 {
		// Child process: isolate process group, set Linux PDEATHSIG, verify parent did not die pre-prctl.
		_ = posix.setpgid(0, 0)
		_proc_set_pdeathsig_child()
		if posix.getppid() != parent_pid {
			posix._exit(127)
		}
		_reset_sigpipe_default_child()

		if c_cwd != nil {
			if posix.chdir(c_cwd) != .OK {
				posix._exit(126)
			}
		}

		// Close parent pipe ends.
		_ = posix.close(cmd_pipe[1])
		_ = posix.close(rep_pipe[0])
		_ = posix.close(out_pipe[0])
		_ = posix.close(err_pipe[0])

		// Relocate child ends >= 10 before dup2 to FDs 1, 2, 3, 4 (dup2 clears FD_CLOEXEC on targets).
		tmp_cmd := posix.FD(posix.fcntl(cmd_pipe[0], .DUPFD, c.int(10)))
		tmp_rep := posix.FD(posix.fcntl(rep_pipe[1], .DUPFD, c.int(10)))
		tmp_out := posix.FD(posix.fcntl(out_pipe[1], .DUPFD, c.int(10)))
		tmp_err := posix.FD(posix.fcntl(err_pipe[1], .DUPFD, c.int(10)))

		_ = posix.close(cmd_pipe[0])
		_ = posix.close(rep_pipe[1])
		_ = posix.close(out_pipe[1])
		_ = posix.close(err_pipe[1])

		if tmp_cmd < 0 || tmp_rep < 0 || tmp_out < 0 || tmp_err < 0 {
			posix._exit(126)
		}

		// Redirect stdin (FD 0) to /dev/null so target code never blocks on terminal input.
		devnull := posix.open("/dev/null", {})
		if devnull >= 0 {
			if devnull != 0 {
				_ = posix.dup2(devnull, posix.FD(0))
				_ = posix.close(devnull)
			}
		}

		if posix.dup2(tmp_out, posix.FD(1)) < 0 ||
			posix.dup2(tmp_err, posix.FD(2)) < 0 ||
			posix.dup2(tmp_cmd, posix.FD(3)) < 0 ||
			posix.dup2(tmp_rep, posix.FD(4)) < 0 {
			posix._exit(126)
		}

		// Close all temporary and inherited file descriptors >= 5 before execvp.
		_proc_close_fds_from(posix.FD(5))

		_ = posix.execvp(c_bin, raw_data(argv[:]))
		posix._exit(127)
	}

	// Parent process: close child ends and configure non-blocking I/O.
	_ = posix.setpgid(pid, pid)
	if i32(pid) > 1 {
		_ = bproc.register_active_pgid(i32(pid))
	}
	_ = posix.close(cmd_pipe[0])
	_ = posix.close(rep_pipe[1])
	_ = posix.close(out_pipe[1])
	_ = posix.close(err_pipe[1])

	_set_nonblock(cmd_pipe[1])
	_set_nonblock(rep_pipe[0])
	_set_nonblock(out_pipe[0])
	_set_nonblock(err_pipe[0])

	w.pid = pid
	w.cmd_write = cmd_pipe[1]
	w.rep_read = rep_pipe[0]
	w.out_read = out_pipe[0]
	w.err_read = err_pipe[0]
	w.initialized = true
	w.alive = true
	return true
}

// Kill the entire worker process group with SIGKILL and reap cleanly via waitpid (zero zombies).
// Safe to call on zero-initialized or already-destroyed Worker_Process structs.
worker_kill_and_reap :: proc(w: ^Worker_Process) {
	if w == nil || !w.initialized {
		return
	}
	_close_fd(&w.cmd_write)
	_close_fd(&w.rep_read)
	_close_fd(&w.out_read)
	_close_fd(&w.err_read)

	if w.pid > 0 {
		pgid := w.pid
		// NEVER call kill(-1, SIGKILL)! Only signal process group when pid > 1.
		if w.pid > 1 {
			_ = posix.kill(-w.pid, .SIGKILL)
		}
		_ = posix.kill(w.pid, .SIGKILL)
		status: c.int = 0
		for {
			r := posix.waitpid(w.pid, &status, {})
			if r >= 0 {
				break
			}
			if posix.errno() != .EINTR {
				break
			}
		}
		if i32(pgid) > 1 {
			bproc.unregister_active_pgid(i32(pgid))
		}
		w.pid = -1
	}
	delete(w.stdout_tail)
	delete(w.stderr_tail)
	w.stdout_tail = nil
	w.stderr_tail = nil
	w.alive = false
	w.initialized = false
}

// Gracefully shut down the worker (sending MSG_SHUTDOWN, draining stdout/stderr while waiting,
// sweeping any surviving grandchildren in the PGID BEFORE reaping the leader via waitid(NOWAIT)
// to prevent any PID-recycling kill race, and freeing all buffers). Safe on zero-value or double-destroy.
worker_destroy :: proc(w: ^Worker_Process) {
	if w == nil || !w.initialized {
		return
	}
	pgid := w.pid
	if w.alive && w.cmd_write >= 0 && w.pid > 0 {
		_ = worker_send_frame(w, .Shutdown, nil, 150)
		_close_fd(&w.cmd_write)

		deadline := time.tick_add(time.tick_now(), 150 * time.Millisecond)
		exited := false
		already_gone := false
		for w.pid > 0 {
			_drain_pipe_nonblock(&w.out_read, &w.stdout_tail)
			_drain_pipe_nonblock(&w.err_read, &w.stderr_tail)
			sig_info: posix.siginfo_t
			wres := posix.waitid(.P_PID, posix.id_t(w.pid), &sig_info, {.EXITED, .NOHANG, .NOWAIT})
			if wres < 0 {
				if posix.errno() == .EINTR {
					continue
				}
				already_gone = true
				break
			}
			if sig_info.si_signo == .SIGCHLD {
				exited = true
				break
			}
			if time.tick_diff(time.tick_now(), deadline) <= 0 {
				break
			}
			time.sleep(2 * time.Millisecond)
		}

		// Sweep the worker's process group while leader `w.pid` is STILL unreaped (kernel cannot
		// recycle `w.pid` -> `pgid`), then synchronously reap `w.pid` LAST!
		if !already_gone {
			if pgid > 1 {
				_ = posix.kill(-pgid, .SIGKILL)
			}
			if !exited {
				_ = posix.kill(w.pid, .SIGKILL)
			}
			status: c.int = 0
			for {
				r := posix.waitpid(w.pid, &status, {})
				if r >= 0 {
					break
				}
				if posix.errno() != .EINTR {
					break
				}
			}
		}
		if i32(pgid) > 1 {
			bproc.unregister_active_pgid(i32(pgid))
		}
		_close_fd(&w.rep_read)
		_close_fd(&w.out_read)
		_close_fd(&w.err_read)
		delete(w.stdout_tail)
		delete(w.stderr_tail)
		w.stdout_tail = nil
		w.stderr_tail = nil
		w.pid = -1
		w.alive = false
		w.initialized = false
		return
	}
	worker_kill_and_reap(w)
}

@(private = "file")
_append_tail :: proc(dst: ^[dynamic]u8, chunk: []u8) {
	if dst == nil || len(chunk) == 0 {
		return
	}
	if len(chunk) >= _STDIO_TAIL_MAX {
		clear(dst)
		_, _ = append(dst, ..chunk[len(chunk) - _STDIO_TAIL_MAX:])
		return
	}
	if len(dst) + len(chunk) > _STDIO_TAIL_MAX {
		drop := len(dst) + len(chunk) - _STDIO_TAIL_MAX
		copy(dst[:len(dst) - drop], dst[drop:])
		resize(dst, len(dst) - drop)
	}
	_, _ = append(dst, ..chunk)
}

// Bounded non-blocking pipe drain (max 16 reads / 64 KiB per poll cycle) so an infinite
// stdout/stderr flood can never starve the OS poll() hang watchdog deadline.
@(private = "file")
_drain_pipe_nonblock :: proc(fd: ^posix.FD, tail: ^[dynamic]u8) {
	if fd == nil || fd^ < 0 {
		return
	}
	tmp: [4096]u8 = ---
	reads := 0
	total_bytes := 0
	for reads < _DRAIN_MAX_READS_PER_POLL && total_bytes < _DRAIN_MAX_BYTES_PER_POLL {
		n := posix.read(fd^, raw_data(tmp[:]), len(tmp))
		if n > 0 {
			_append_tail(tail, tmp[:int(n)])
			reads += 1
			total_bytes += int(n)
			continue
		}
		if n == 0 {
			_close_fd(fd)
			return
		}
		err := posix.errno()
		if err == .EINTR {
			continue
		}
		if err == .EAGAIN {
			return
		}
		_close_fd(fd)
		return
	}
}

// Send an "MMFZ" framed message to FD 3 while draining child stdout/stderr via poll() to avoid pipe deadlock.
@(require_results)
worker_send_frame :: proc(
	w: ^Worker_Process,
	msg_type: IPC_Msg_Type,
	payload: []u8,
	timeout_ms: int,
) -> IPC_Status {
	if w == nil || !w.initialized || !w.alive || w.cmd_write < 0 {
		return .IO_Error
	}
	if len(payload) > IPC_MAX_FRAME_BYTES {
		return .Protocol
	}

	hdr: [IPC_HEADER_SIZE]u8
	hdr[0] = IPC_MAGIC_0
	hdr[1] = IPC_MAGIC_1
	hdr[2] = IPC_MAGIC_2
	hdr[3] = IPC_MAGIC_3
	hdr[4] = u8(msg_type)
	endian.unchecked_put_u32le(hdr[8:12], u32(len(payload)))

	total := IPC_HEADER_SIZE + len(payload)
	sent := 0
	deadline := time.tick_add(time.tick_now(), time.Duration(max(timeout_ms, 50)) * time.Millisecond)

	for sent < total {
		if sent < IPC_HEADER_SIZE {
			rem_hdr := IPC_HEADER_SIZE - sent
			n := posix.write(w.cmd_write, raw_data(hdr[sent:]), c.size_t(rem_hdr))
			if n > 0 {
				sent += int(n)
				continue
			}
			if n < 0 {
				err := posix.errno()
				if err == .EINTR {
					continue
				}
				if err != .EAGAIN {
					return .IO_Error
				}
			}
		} else {
			off := sent - IPC_HEADER_SIZE
			rem_body := len(payload) - off
			n := posix.write(w.cmd_write, raw_data(payload[off:]), c.size_t(rem_body))
			if n > 0 {
				sent += int(n)
				continue
			}
			if n < 0 {
				err := posix.errno()
				if err == .EINTR {
					continue
				}
				if err != .EAGAIN {
					return .IO_Error
				}
			}
		}

		rem_ns := time.tick_diff(time.tick_now(), deadline)
		if rem_ns <= 0 {
			return .Timeout
		}
		wait_ms := c.int(max(1, i64(rem_ns / time.Millisecond)))

		pfds: [3]posix.pollfd
		nfds := posix.nfds_t(0)
		pfds[nfds] = posix.pollfd{fd = w.cmd_write, events = {.OUT}}
		nfds += 1
		if w.out_read >= 0 {
			pfds[nfds] = posix.pollfd{fd = w.out_read, events = {.IN}}
			nfds += 1
		}
		if w.err_read >= 0 {
			pfds[nfds] = posix.pollfd{fd = w.err_read, events = {.IN}}
			nfds += 1
		}

		pr := posix.poll(raw_data(pfds[:]), nfds, wait_ms)
		if pr < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			return .IO_Error
		}
		if pr == 0 {
			return .Timeout
		}
		if .ERR in pfds[0].revents || .HUP in pfds[0].revents || .NVAL in pfds[0].revents {
			return .IO_Error
		}
		for i in 1 ..< int(nfds) {
			if pfds[i].revents != {} {
				if pfds[i].fd == w.out_read {
					_drain_pipe_nonblock(&w.out_read, &w.stdout_tail)
				} else if pfds[i].fd == w.err_read {
					_drain_pipe_nonblock(&w.err_read, &w.stderr_tail)
				}
			}
		}
	}
	return .Ok
}

@(private = "file", require_results)
_read_exact_poll :: proc(
	w: ^Worker_Process,
	dst: []u8,
	deadline: time.Tick,
) -> IPC_Status {
	got := 0
	for got < len(dst) {
		rem := len(dst) - got
		n := posix.read(w.rep_read, raw_data(dst[got:]), c.size_t(rem))
		if n > 0 {
			got += int(n)
			continue
		}
		if n == 0 {
			_drain_pipe_nonblock(&w.out_read, &w.stdout_tail)
			_drain_pipe_nonblock(&w.err_read, &w.stderr_tail)
			return .Eof
		}
		err := posix.errno()
		if err == .EINTR {
			continue
		}
		if err != .EAGAIN {
			return .IO_Error
		}

		rem_ns := time.tick_diff(time.tick_now(), deadline)
		if rem_ns <= 0 {
			return .Timeout
		}
		wait_ms := c.int(max(1, i64(rem_ns / time.Millisecond)))

		pfds: [3]posix.pollfd
		nfds := posix.nfds_t(0)
		pfds[nfds] = posix.pollfd{fd = w.rep_read, events = {.IN}}
		nfds += 1
		if w.out_read >= 0 {
			pfds[nfds] = posix.pollfd{fd = w.out_read, events = {.IN}}
			nfds += 1
		}
		if w.err_read >= 0 {
			pfds[nfds] = posix.pollfd{fd = w.err_read, events = {.IN}}
			nfds += 1
		}

		pr := posix.poll(raw_data(pfds[:]), nfds, wait_ms)
		if pr < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			return .IO_Error
		}
		if pr == 0 {
			return .Timeout
		}
		for i in 1 ..< int(nfds) {
			if pfds[i].revents != {} {
				if pfds[i].fd == w.out_read {
					_drain_pipe_nonblock(&w.out_read, &w.stdout_tail)
				} else if pfds[i].fd == w.err_read {
					_drain_pipe_nonblock(&w.err_read, &w.stderr_tail)
				}
			}
		}
	}
	return .Ok
}

// Receive one "MMFZ" framed reply from FD 4 under a strict OS-level poll() deadline while
// simultaneously draining child FD 1 & FD 2.
@(require_results)
worker_recv_frame :: proc(
	w: ^Worker_Process,
	timeout_ms: int,
	allocator: mem.Allocator,
) -> (
	msg_type: IPC_Msg_Type,
	payload: []u8,
	status: IPC_Status,
) {
	if w == nil || !w.initialized || !w.alive || w.rep_read < 0 {
		return {}, nil, .IO_Error
	}

	deadline := time.tick_add(time.tick_now(), time.Duration(max(timeout_ms, 10)) * time.Millisecond)

	hdr: [IPC_HEADER_SIZE]u8
	st := _read_exact_poll(w, hdr[:], deadline)
	if st != .Ok {
		return {}, nil, st
	}
	if hdr[0] != IPC_MAGIC_0 || hdr[1] != IPC_MAGIC_1 || hdr[2] != IPC_MAGIC_2 || hdr[3] != IPC_MAGIC_3 {
		return {}, nil, .Protocol
	}
	mtype := IPC_Msg_Type(hdr[4])
	plen := endian.unchecked_get_u32le(hdr[8:12])
	if plen > IPC_MAX_FRAME_BYTES {
		return {}, nil, .Protocol
	}
	if plen == 0 {
		return mtype, nil, .Ok
	}

	buf, err := make([]u8, int(plen), allocator)
	if err != .None {
		return {}, nil, .IO_Error
	}
	st = _read_exact_poll(w, buf, deadline)
	if st != .Ok {
		delete(buf, allocator)
		return {}, nil, st
	}
	return mtype, buf, .Ok
}

// Encode and execute a RUN_BATCH command against the worker and decode the binary reply.
@(require_results)
worker_run_batch :: proc(
	w: ^Worker_Process,
	batch_wires: [][]u8,
	want_coverage: bool,
	timeout_ms: int,
	allocator: mem.Allocator,
) -> (
	reply: Worker_Batch_Reply,
	status: IPC_Status,
) {
	if w == nil || !w.initialized || !w.alive {
		return {}, .IO_Error
	}

	// Build binary payload: u8 want_coverage + u32 count + [u32 len + bytes]...
	est_size := u64(5)
	for item in batch_wires {
		est_size += 4 + u64(len(item))
		if est_size > u64(IPC_MAX_FRAME_BYTES) {
			return {}, .Protocol
		}
	}
	req, rerr := make([dynamic]u8, 0, int(est_size), allocator)
	if rerr != .None {
		return {}, .IO_Error
	}
	defer delete(req)

	_, _ = append(&req, u8(1) if want_coverage else u8(0))
	tmp4: [4]u8 = ---
	endian.unchecked_put_u32le(tmp4[:], u32(len(batch_wires)))
	_, _ = append(&req, ..tmp4[:])
	for item in batch_wires {
		endian.unchecked_put_u32le(tmp4[:], u32(len(item)))
		_, _ = append(&req, ..tmp4[:])
		if len(item) > 0 {
			_, _ = append(&req, ..item)
		}
	}

	send_st := worker_send_frame(w, .Run_Batch, req[:], timeout_ms)
	if send_st != .Ok {
		return {}, send_st
	}

	mtype, raw, recv_st := worker_recv_frame(w, timeout_ms, allocator)
	if recv_st != .Ok {
		return {}, recv_st
	}
	defer if len(raw) > 0 {
		delete(raw, allocator)
	}

	if mtype != .Batch_Result {
		return {}, .Protocol
	}

	decoded, ok := _decode_batch_reply(raw, allocator)
	if !ok {
		return {}, .Protocol
	}
	return decoded, .Ok
}

@(private = "file", require_results)
_read_str_u32 :: proc(data: []u8, off: ^int, allocator: mem.Allocator) -> (string, bool) {
	if off^ + 4 > len(data) {
		return "", false
	}
	n := int(endian.unchecked_get_u32le(data[off^:off^ + 4]))
	off^ += 4
	if n < 0 || n > len(data) - off^ {
		return "", false
	}
	if n == 0 {
		return "", true
	}
	s, err := strings.clone(string(data[off^:off^ + n]), allocator)
	if err != .None {
		return "", false
	}
	off^ += n
	return s, true
}

@(private = "package", require_results)
_decode_batch_reply :: proc(data: []u8, allocator: mem.Allocator) -> (Worker_Batch_Reply, bool) {
	// Header: u8 status_flags (bit0=crashed, bit1=dirty_proto) + u8 oracle + u32 executed_count + u32 edge_count = 10 bytes
	if len(data) < 10 {
		return {}, false
	}
	off := 0
	st_byte := data[off]; off += 1
	oracle_byte := data[off]; off += 1
	exec_cnt := endian.unchecked_get_u32le(data[off:off + 4]); off += 4
	edge_cnt := endian.unchecked_get_u32le(data[off:off + 4]); off += 4

	crashed := (st_byte & 1) != 0
	dirty_proto := (st_byte & 2) != 0

	if oracle_byte > u8(Fuzz_Oracle_Kind.Worker_Crash) {
		return {}, false
	}
	// Reject malformed crash replies carrying ORACLE_NONE so downstream diagnostic codes never assert!
	if crashed && oracle_byte == u8(Fuzz_Oracle_Kind.None) {
		return {}, false
	}
	if u64(edge_cnt) * 5 > u64(len(data) - off) {
		return {}, false
	}

	out := Worker_Batch_Reply{
		crashed        = crashed,
		dirty_proto    = dirty_proto || (crashed && Fuzz_Oracle_Kind(oracle_byte) == .Prototype_Pollution),
		oracle         = Fuzz_Oracle_Kind(oracle_byte),
		executed_count = exec_cnt,
	}

	if edge_cnt > 0 {
		edges, err := make([]Edge_Hit, int(edge_cnt), allocator)
		if err != .None {
			return {}, false
		}
		for i in 0 ..< int(edge_cnt) {
			eid := endian.unchecked_get_u32le(data[off:off + 4])
			bkt := data[off + 4]
			off += 5
			edges[i] = Edge_Hit{edge_id = eid, bucket = bkt}
		}
		out.edges = edges
	}

	if out.crashed {
		ok1, ok2, ok3, ok4, ok5: bool
		out.error_name, ok1 = _read_str_u32(data, &off, allocator)
		out.error_message, ok2 = _read_str_u32(data, &off, allocator)
		out.stack, ok3 = _read_str_u32(data, &off, allocator)
		out.polluted_target, ok4 = _read_str_u32(data, &off, allocator)
		out.polluted_key, ok5 = _read_str_u32(data, &off, allocator)
		if !ok1 || !ok2 || !ok3 || !ok4 || !ok5 {
			worker_batch_reply_destroy(&out, allocator)
			return {}, false
		}
	}
	return out, true
}
