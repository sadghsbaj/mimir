#+vet explicit-allocators
package mimir_perf

import "core:c"
import "core:crypto"
import "core:encoding/endian"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:time"
import "mimir:arena"
import "mimir:source"
import cdp "mimir_browser:cdp"
import bproc "mimir_browser:proc"
import json "../json"
import workspace "../workspace"

// =============================================================================
// Binary IPC Framing ("MMPF" + u8 type + 3B pad + u32 LE length, 32 MiB cap)
// =============================================================================

IPC_MAGIC_0 :: u8('M')
IPC_MAGIC_1 :: u8('M')
IPC_MAGIC_2 :: u8('P')
IPC_MAGIC_3 :: u8('F')
IPC_HEADER_SIZE :: 12
IPC_MAX_FRAME_BYTES :: 32 * 1024 * 1024

IPC_Msg_Type :: enum u8 {
	Discover    = 1,
	Run_Target  = 2,
	Shutdown    = 3,
	Discover_Ok = 101,
	Run_Ok      = 102,
	Error       = 103,
}

IPC_Status :: enum u8 {
	Ok = 0,
	Timeout,
	Eof,
	Protocol,
	IO_Error,
}

@(private = "file")
_Worker_Proc :: struct {
	pid:         posix.pid_t,
	cmd_write:   posix.FD, // parent -> child FD 3
	rep_read:    posix.FD, // parent <- child FD 4
	out_read:    posix.FD, // parent <- child FD 1
	err_read:    posix.FD, // parent <- child FD 2
	initialized: bool,
	alive:       bool,
	stdout_tail: [dynamic]u8,
	stderr_tail: [dynamic]u8,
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

@(private = "file")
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

@(private = "file")
_random_hex_16 :: proc(dst: ^[32]u8) {
	raw: [16]u8
	crypto.rand_bytes(raw[:])
	hex := "0123456789abcdef"
	for b, i in raw {
		dst[i * 2] = hex[b >> 4]
		dst[i * 2 + 1] = hex[b & 0x0F]
	}
}

@(private = "file", require_results)
_ensure_secure_tmp_dir :: proc(allocator: mem.Allocator) -> (string, bool) {
	euid := posix.geteuid()
	tmp_dir := fmt.aprintf("/tmp/mimir-perf-%d", u64(euid), allocator = allocator)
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
	forbidden := posix.mode_t{.IRGRP, .IWGRP, .IXGRP, .IROTH, .IWOTH, .IXOTH}
	if !posix.S_ISDIR(st.st_mode) || st.st_uid != euid || (st.st_mode & forbidden) != {} {
		delete(tmp_dir, allocator)
		return "", false
	}
	return tmp_dir, true
}

// Materialize the embedded Node worker script atomically via O_CREAT|O_EXCL|O_NOFOLLOW|O_CLOEXEC (0600).
@(private = "file", require_results)
_write_temp_worker_file :: proc(
	project_root: string,
	cache_dir: string,
	allocator: mem.Allocator,
) -> (string, bool) {
	dir := ""
	dir_owned := false
	defer if dir_owned {
		delete(dir, allocator)
	}

	// Prefer confined `<project_root>/<cache_dir>/perf` when available.
	if len(project_root) > 0 {
		if db_p, derr := resolve_store_path(project_root, cache_dir, true, allocator); derr == .None {
			d, d_ok := strings.clone(filepath.dir(db_p), allocator)
			delete(db_p, allocator)
			if d_ok == .None {
				dir = d
				dir_owned = true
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
		fname := fmt.aprintf(".mimir-perf-worker-%d-%s.mjs", pid, string(rand_hex[:]), allocator = allocator)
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
			eno := posix.errno()
			delete(full, allocator)
			if eno == .EEXIST {
				continue
			}
			return "", false
		}

		wrote := _write_all_fd(fd, data)
		_ = posix.close(fd)
		if !wrote {
			_ = os.remove(full)
			delete(full, allocator)
			return "", false
		}
		return full, true
	}
	return "", false
}

// Spawn `node --expose-gc --disable-warning=ExperimentalWarning <worker_script>` in its own PGID.
@(private = "file", require_results)
_worker_spawn :: proc(
	w: ^_Worker_Proc,
	node_binary: string,
	worker_script: string,
	cwd: string,
	allocator: mem.Allocator,
) -> bool {
	if w == nil || len(worker_script) == 0 {
		return false
	}
	_ignore_sigpipe_once()

	w^ = _Worker_Proc{
		pid       = -1,
		cmd_write = -1,
		rep_read  = -1,
		out_read  = -1,
		err_read  = -1,
		allocator = allocator,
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
	c_bin, berr := strings.clone_to_cstring(bin, allocator)
	if berr != .None {
		_close_fd(&cmd_pipe[0]); _close_fd(&cmd_pipe[1])
		_close_fd(&rep_pipe[0]); _close_fd(&rep_pipe[1])
		_close_fd(&out_pipe[0]); _close_fd(&out_pipe[1])
		_close_fd(&err_pipe[0]); _close_fd(&err_pipe[1])
		delete(w.stdout_tail)
		delete(w.stderr_tail)
		return false
	}
	defer delete(c_bin, allocator)

	c_script, serr := strings.clone_to_cstring(worker_script, allocator)
	if serr != .None {
		_close_fd(&cmd_pipe[0]); _close_fd(&cmd_pipe[1])
		_close_fd(&rep_pipe[0]); _close_fd(&rep_pipe[1])
		_close_fd(&out_pipe[0]); _close_fd(&out_pipe[1])
		_close_fd(&err_pipe[0]); _close_fd(&err_pipe[1])
		delete(w.stdout_tail)
		delete(w.stderr_tail)
		return false
	}
	defer delete(c_script, allocator)

	c_cwd: cstring = nil
	if len(cwd) > 0 {
		if cc, cerr := strings.clone_to_cstring(cwd, allocator); cerr == .None {
			c_cwd = cc
		}
	}
	defer if c_cwd != nil {
		delete(c_cwd, allocator)
	}

	c_flag_gc: cstring = "--expose-gc"
	c_flag_warn: cstring = "--disable-warning=ExperimentalWarning"
	argv := [5]cstring{c_bin, c_flag_gc, c_flag_warn, c_script, nil}

	parent_pid := posix.getpid()
	pid := posix.fork()
	if pid < 0 {
		_close_fd(&cmd_pipe[0]); _close_fd(&cmd_pipe[1])
		_close_fd(&rep_pipe[0]); _close_fd(&rep_pipe[1])
		_close_fd(&out_pipe[0]); _close_fd(&out_pipe[1])
		_close_fd(&err_pipe[0]); _close_fd(&err_pipe[1])
		delete(w.stdout_tail)
		delete(w.stderr_tail)
		return false
	}

	if pid == 0 {
		_ = posix.setpgid(0, 0)
		_proc_set_pdeathsig_child()
		if posix.getppid() != parent_pid {
			posix._exit(127)
		}
		_reset_sigpipe_default_child()

		if c_cwd != nil {
			_ = posix.chdir(c_cwd)
		}

		_ = posix.close(cmd_pipe[1])
		_ = posix.close(rep_pipe[0])
		_ = posix.close(out_pipe[0])
		_ = posix.close(err_pipe[0])

		tmp_cmd := posix.FD(posix.fcntl(cmd_pipe[0], .DUPFD_CLOEXEC, c.int(10)))
		tmp_rep := posix.FD(posix.fcntl(rep_pipe[1], .DUPFD_CLOEXEC, c.int(10)))
		tmp_out := posix.FD(posix.fcntl(out_pipe[1], .DUPFD_CLOEXEC, c.int(10)))
		tmp_err := posix.FD(posix.fcntl(err_pipe[1], .DUPFD_CLOEXEC, c.int(10)))

		_ = posix.close(cmd_pipe[0])
		_ = posix.close(rep_pipe[1])
		_ = posix.close(out_pipe[1])
		_ = posix.close(err_pipe[1])

		if tmp_cmd < 0 || tmp_rep < 0 || tmp_out < 0 || tmp_err < 0 {
			posix._exit(126)
		}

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

		_ = posix.close(tmp_out)
		_ = posix.close(tmp_err)
		_ = posix.close(tmp_cmd)
		_ = posix.close(tmp_rep)

		_proc_close_fds_from(posix.FD(5))
		_ = posix.execvp(c_bin, raw_data(argv[:]))
		posix._exit(127)
	}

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

@(private = "file")
_drain_pipe_nonblock :: proc(fd: ^posix.FD, tail: ^[dynamic]u8) {
	if fd == nil || fd^ < 0 {
		return
	}
	tmp: [4096]u8 = ---
	reads := 0
	total := 0
	for reads < _DRAIN_MAX_READS_PER_POLL && total < _DRAIN_MAX_BYTES_PER_POLL {
		n := posix.read(fd^, raw_data(tmp[:]), len(tmp))
		if n > 0 {
			_append_tail(tail, tmp[:int(n)])
			reads += 1
			total += int(n)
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

@(private = "file")
_worker_kill_and_reap :: proc(w: ^_Worker_Proc) {
	if w == nil || !w.initialized {
		return
	}
	_close_fd(&w.cmd_write)
	_close_fd(&w.rep_read)
	_close_fd(&w.out_read)
	_close_fd(&w.err_read)

	if w.pid > 0 {
		pgid := w.pid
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

@(private = "file", require_results)
_worker_send_frame :: proc(
	w: ^_Worker_Proc,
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
			n := posix.write(w.cmd_write, raw_data(hdr[sent:]), c.size_t(IPC_HEADER_SIZE - sent))
			if n > 0 {
				sent += int(n)
				continue
			}
			if n < 0 {
				err := posix.errno()
				if err == .EINTR { continue }
				if err != .EAGAIN { return .IO_Error }
			}
		} else {
			off := sent - IPC_HEADER_SIZE
			rem := len(payload) - off
			n := posix.write(w.cmd_write, raw_data(payload[off:]), c.size_t(rem))
			if n > 0 {
				sent += int(n)
				continue
			}
			if n < 0 {
				err := posix.errno()
				if err == .EINTR { continue }
				if err != .EAGAIN { return .IO_Error }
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
			if posix.errno() == .EINTR { continue }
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
_read_exact_poll :: proc(w: ^_Worker_Proc, dst: []u8, deadline: time.Tick) -> IPC_Status {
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
		if err == .EINTR { continue }
		if err != .EAGAIN { return .IO_Error }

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
			if posix.errno() == .EINTR { continue }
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

@(private = "file", require_results)
_worker_recv_frame :: proc(
	w: ^_Worker_Proc,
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
	deadline := time.tick_add(time.tick_now(), time.Duration(max(timeout_ms, 50)) * time.Millisecond)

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

@(private = "file")
_worker_destroy :: proc(w: ^_Worker_Proc) {
	if w == nil || !w.initialized {
		return
	}
	pgid := w.pid
	if w.alive && w.cmd_write >= 0 && w.pid > 0 {
		_ = _worker_send_frame(w, .Shutdown, nil, 150)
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

		// Sweep worker PGID while leader `w.pid` is STILL unreaped (zero PID-recycling race),
		// then synchronously reap `w.pid` LAST!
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
	_worker_kill_and_reap(w)
}

// =============================================================================
// Node Version Check & Target Resolution (Mode A & Mode B)
// =============================================================================

@(private = "package", require_results)
_parse_node_major_minor :: proc(ver: string) -> (major: int, minor: int, ok: bool) {
	s := strings.trim_space(ver)
	if strings.has_prefix(s, "v") || strings.has_prefix(s, "V") {
		s = s[1:]
	}
	dot1 := strings.index_byte(s, '.')
	maj_str := s[:dot1] if dot1 >= 0 else s
	maj, mok := strconv.parse_int(maj_str, 10)
	if !mok {
		return 0, 0, false
	}
	min_val := 0
	if dot1 >= 0 && dot1 + 1 < len(s) {
		rest := s[dot1 + 1:]
		dot2 := strings.index_byte(rest, '.')
		min_str := rest[:dot2] if dot2 >= 0 else rest
		if mv, mvok := strconv.parse_int(min_str, 10); mvok {
			min_val = mv
		} else {
			return 0, 0, false
		}
	}
	return maj, min_val, true
}

@(private = "package", require_results)
_is_supported_node_version :: proc "contextless" (major: int, minor: int) -> bool {
	return major > 22 || (major == 22 && minor >= 15)
}

@(private = "file", require_results)
_check_node_version :: proc(node_binary: string, allocator: mem.Allocator) -> (version: string, major: int, minor: int, ok: bool) {
	bin := node_binary if len(node_binary) > 0 else "node"
	desc := os.Process_Desc{
		command = {bin, "--version"},
	}
	state, stdout, stderr, err := os.process_exec(desc, allocator)
	defer delete(stderr, allocator)
	if err != nil || !state.exited || state.exit_code != 0 {
		delete(stdout, allocator)
		return "", 0, 0, false
	}
	ver_trim := strings.trim_space(string(stdout))
	ver_clone, _ := strings.clone(ver_trim, allocator)
	delete(stdout, allocator)

	maj, min_v, pok := _parse_node_major_minor(ver_clone)
	if !pok {
		delete(ver_clone, allocator)
		return "", 0, 0, false
	}
	return ver_clone, maj, min_v, true
}

@(private = "file", require_results)
_is_bench_suite_file :: proc(name: string) -> bool {
	return strings.has_suffix(name, ".bench.ts") ||
		strings.has_suffix(name, ".bench.js") ||
		strings.has_suffix(name, ".bench.mts") ||
		strings.has_suffix(name, ".bench.mjs") ||
		strings.has_suffix(name, ".perf.ts") ||
		strings.has_suffix(name, ".perf.js") ||
		strings.has_suffix(name, ".perf.mts") ||
		strings.has_suffix(name, ".perf.mjs")
}

@(private = "file")
@(rodata)
_BENCH_HARD_IGNORE_GLOBS := [3]string{
	"**/node_modules/**",
	"**/.git/**",
	"**/.mimir/**",
}

@(private = "package")
_walk_bench_files :: proc(
	dir: string,
	out: ^[dynamic]string,
	allocator: mem.Allocator,
	project_root: string = "",
	include: []string = nil,
	ignore: []string = nil,
	respect_gitignore: bool = false,
	cache_dir: string = "",
) {
	if len(dir) == 0 || out == nil {
		return
	}

	// Always skip node_modules, .git, and .mimir at any depth (plus dist when no workspace filters are set).
	eff_ignore, ierr := make([dynamic]string, 0, len(ignore) + 4, allocator)
	if ierr != .None {
		return
	}
	defer delete(eff_ignore)

	for pat in ignore {
		_, _ = append(&eff_ignore, pat)
	}
	for pat in _BENCH_HARD_IGNORE_GLOBS {
		_, _ = append(&eff_ignore, pat)
	}
	if len(ignore) == 0 && len(include) == 0 {
		_, _ = append(&eff_ignore, "**/dist/**")
	}

	skip_buf: [5]string
	skip_count := 0
	skip_buf[skip_count] = ".mimir"
	skip_count += 1
	skip_buf[skip_count] = "node_modules"
	skip_count += 1
	skip_buf[skip_count] = ".git"
	skip_count += 1
	if len(ignore) == 0 && len(include) == 0 {
		skip_buf[skip_count] = "dist"
		skip_count += 1
	}
	if len(cache_dir) > 0 {
		skip_buf[skip_count] = cache_dir
		skip_count += 1
	}

	wres, werr := workspace.walk_workspace(workspace.Walk_Options{
		root_dir          = dir,
		project_root      = project_root,
		include           = include,
		ignore            = eff_ignore[:],
		skip_rel_dirs     = skip_buf[:skip_count],
		respect_gitignore = respect_gitignore,
		follow_symlinks   = false,
	}, allocator)
	if werr != .None {
		return
	}
	defer workspace.walk_result_destroy(&wres)

	for ent in wres.entries {
		if _is_bench_suite_file(os.base(ent.abs_path)) {
			cloned, cerr := strings.clone(ent.abs_path, allocator)
			if cerr == .None {
				_, _ = append(out, cloned)
			}
		}
	}
}

// Resolve the owning JS/TS package root for `target_abs` within `project_root`,
// falling back to `fallback_cwd` when no owning `package.json` exists inside `project_root`.
@(private = "file", require_results)
_resolve_worker_cwd :: proc(
	target_abs: string,
	project_root: string,
	fallback_cwd: string,
	allocator: mem.Allocator,
) -> (
	dir: string,
	owned: bool,
) {
	if len(project_root) > 0 && len(target_abs) > 0 {
		if pkg_root, found := workspace.discover_owning_package_root(target_abs, project_root, allocator); found {
			return pkg_root, true
		}
	}
	return fallback_cwd, false
}

@(private = "file")
_Resolved_Target :: struct {
	display:     string, // e.g. "src/math.ts#fib"
	abs_file:    string,
	export_name: string,
}

@(private = "file")
_resolved_target_destroy :: proc(t: ^_Resolved_Target, a: mem.Allocator) {
	delete(t.display, a)
	delete(t.abs_file, a)
	delete(t.export_name, a)
	t^ = {}
}

@(private = "file", require_results)
_make_display_path :: proc(project_root: string, abs_file: string, export_name: string, allocator: mem.Allocator) -> string {
	rel := abs_file
	if len(project_root) > 0 && strings.has_prefix(abs_file, project_root) {
		rest := abs_file[len(project_root):]
		if len(rest) > 0 && rest[0] == '/' {
			rel = rest[1:]
		}
	}
	return fmt.aprintf("%s#%s", rel, export_name, allocator = allocator)
}

// Discover Mode B exports inside `abs_file` using a short-lived isolated worker.
@(private = "file", require_results)
_discover_file_exports :: proc(
	node_bin: string,
	worker_script: string,
	cwd: string,
	abs_file: string,
	filter: string,
	stub_assets: bool,
	timeout_ms: int,
	allocator: mem.Allocator,
) -> (
	exports: []string,
	err_msg: string,
	ok: bool,
) {
	w: _Worker_Proc
	if !_worker_spawn(&w, node_bin, worker_script, cwd, allocator) {
		return nil, fmt.aprintf("failed to spawn node worker for discovery of %s", abs_file, allocator = allocator), false
	}
	defer _worker_destroy(&w)

	jw: cdp.JSON_Writer
	if cdp.jw_init(&jw, 256, allocator) != .None {
		return nil, fmt.aprintf("out of memory", allocator = allocator), false
	}
	defer cdp.jw_destroy(&jw)
	cdp.jw_begin_object(&jw)
	cdp.jw_kv_string(&jw, "file_path", abs_file)
	cdp.jw_kv_string(&jw, "filter", filter)
	cdp.jw_kv_bool(&jw, "stub_assets", stub_assets)
	cdp.jw_end_object(&jw)

	req_bytes := transmute([]u8)cdp.jw_string(&jw)
	if _worker_send_frame(&w, .Discover, req_bytes, timeout_ms) != .Ok {
		return nil, fmt.aprintf("IPC send failed during discovery of %s", abs_file, allocator = allocator), false
	}

	mtype, raw, rstat := _worker_recv_frame(&w, timeout_ms, allocator)
	if rstat != .Ok {
		tail := strings.trim_space(string(w.stderr_tail[:]))
		if len(tail) > 0 {
			return nil, fmt.aprintf("discovery worker failed (%v): %s", rstat, tail, allocator = allocator), false
		}
		return nil, fmt.aprintf("discovery worker failed (%v)", rstat, allocator = allocator), false
	}
	defer delete(raw, allocator)

	a: arena.Arena
	if arena.init(&a, {mode = .Growing_VM, reserve_size = 512 * mem.Kilobyte}) != nil {
		return nil, fmt.aprintf("out of memory", allocator = allocator), false
	}
	defer arena.destroy(&a)

	sf := source.Source_File{text = string(raw)}
	pr := json.parse(&a, &sf, nil, json.Parse_Options{allow_lone_surrogates = true, max_depth = 64})
	if pr.has_errors || pr.doc == nil || !pr.doc.has_root {
		return nil, fmt.aprintf("malformed JSON reply from discovery worker", allocator = allocator), false
	}
	root_obj, rok := json.value_object(&pr.doc.root)
	if !rok {
		return nil, fmt.aprintf("unexpected reply from discovery worker", allocator = allocator), false
	}
	if mtype == .Error {
		msg, _ := json.object_get_string(root_obj, "message")
		return nil, strings.clone(msg if len(msg) > 0 else "discovery error", allocator), false
	}
	if mtype != .Discover_Ok {
		return nil, fmt.aprintf("unexpected IPC message type %v during discovery", mtype, allocator = allocator), false
	}

	arr, has_arr := json.object_get_array(root_obj, "exports")
	if !has_arr || len(arr) == 0 {
		return nil, "", true
	}

	out, oerr := make([dynamic]string, 0, len(arr), allocator)
	if oerr != .None {
		return nil, fmt.aprintf("out of memory", allocator = allocator), false
	}
	for &v in arr {
		if s, sok := json.value_string(&v); sok && len(s) > 0 {
			sc, _ := strings.clone(s, allocator)
			_, _ = append(&out, sc)
		}
	}
	return out[:], "", true
}

// Run a single benchmark target in its own FRESH isolated Node worker process!
@(private = "file", require_results)
_run_single_node_target :: proc(
	node_bin: string,
	worker_script: string,
	cwd: string,
	target: _Resolved_Target,
	opts: Node_Run_Options,
	allocator: mem.Allocator,
) -> Node_Bench_Result {
	res := Node_Bench_Result{
		target      = strings.clone(target.display, allocator),
		file_path   = strings.clone(target.abs_file, allocator),
		export_name = strings.clone(target.export_name, allocator),
		allocator   = allocator,
	}

	timeout_ms := opts.timeout_ms if opts.timeout_ms > 0 else 60_000
	w: _Worker_Proc
	if !_worker_spawn(&w, node_bin, worker_script, cwd, allocator) {
		res.error_code = DIAG_X_PERF_WORKER_ERROR
		res.error_message = fmt.aprintf("failed to spawn isolated Node worker for %s", target.display, allocator = allocator)
		return res
	}
	defer _worker_destroy(&w)

	jw: cdp.JSON_Writer
	if cdp.jw_init(&jw, 512, allocator) != .None {
		res.error_code = DIAG_X_PERF_WORKER_ERROR
		res.error_message = strings.clone("out of memory", allocator)
		return res
	}
	defer cdp.jw_destroy(&jw)

	cdp.jw_begin_object(&jw)
	cdp.jw_kv_string(&jw, "file_path", target.abs_file)
	cdp.jw_kv_string(&jw, "export_name", target.export_name)
	cdp.jw_kv_string(&jw, "args_json", opts.args_json)
	cdp.jw_kv_bool(&jw, "clone_args", opts.clone_args)
	cdp.jw_kv_int(&jw, "iterations", i64(opts.iterations))
	cdp.jw_kv_int(&jw, "warmup_ms", i64(opts.warmup_ms))
	cdp.jw_kv_int(&jw, "time_ms", i64(opts.time_ms if opts.time_ms > 0 else 500))
	cdp.jw_kv_int(&jw, "cpu_ms", i64(opts.cpu_ms if opts.cpu_ms > 0 else 500))
	cdp.jw_kv_int(&jw, "alloc_ms", i64(opts.alloc_ms if opts.alloc_ms > 0 else 300))
	cdp.jw_kv_bool(&jw, "no_profile", opts.no_profile)
	cdp.jw_kv_bool(&jw, "no_leak", opts.no_leak)
	cdp.jw_kv_int(&jw, "leak_cycles", i64(opts.leak_cycles if opts.leak_cycles > 0 else 8))
	cdp.jw_kv_bool(&jw, "stub_assets", opts.stub_assets)
	cdp.jw_end_object(&jw)

	req_bytes := transmute([]u8)cdp.jw_string(&jw)
	if _worker_send_frame(&w, .Run_Target, req_bytes, timeout_ms) != .Ok {
		res.error_code = DIAG_X_PERF_WORKER_ERROR
		res.error_message = fmt.aprintf("IPC write failed for %s", target.display, allocator = allocator)
		return res
	}

	mtype, raw, rstat := _worker_recv_frame(&w, timeout_ms, allocator)
	if rstat != .Ok {
		tail := strings.trim_space(string(w.stderr_tail[:]))
		res.error_code = DIAG_X_PERF_WORKER_ERROR
		if len(tail) > 0 {
			res.error_message = fmt.aprintf("worker failed (%v): %s", rstat, tail, allocator = allocator)
		} else {
			res.error_message = fmt.aprintf("worker failed (%v) for %s", rstat, target.display, allocator = allocator)
		}
		return res
	}
	defer delete(raw, allocator)

	parse_arena: arena.Arena
	if arena.init(&parse_arena, {mode = .Growing_VM, reserve_size = 32 * mem.Megabyte, commit_size = 256 * mem.Kilobyte}) != nil {
		res.error_code = DIAG_X_PERF_WORKER_ERROR
		res.error_message = strings.clone("out of memory parsing worker reply", allocator)
		return res
	}
	defer arena.destroy(&parse_arena)

	sf := source.Source_File{text = string(raw)}
	pr := json.parse(&parse_arena, &sf, nil, json.Parse_Options{allow_lone_surrogates = true, max_depth = 512})
	if pr.has_errors || pr.doc == nil || !pr.doc.has_root {
		res.error_code = DIAG_X_PERF_WORKER_ERROR
		res.error_message = strings.clone("malformed JSON reply from worker", allocator)
		return res
	}
	root_obj, rok := json.value_object(&pr.doc.root)
	if !rok {
		res.error_code = DIAG_X_PERF_WORKER_ERROR
		res.error_message = strings.clone("unexpected root reply from worker", allocator)
		return res
	}

	if mtype == .Error {
		msg, _ := json.object_get_string(root_obj, "message")
		err_kind, _ := json.object_get_string(root_obj, "code")
		if err_kind == "target_not_found" {
			res.error_code = DIAG_X_PERF_TARGET_NOT_FOUND
		} else {
			res.error_code = DIAG_X_PERF_WORKER_ERROR
		}
		res.error_message = strings.clone(msg if len(msg) > 0 else "target execution failed", allocator)
		return res
	}
	if mtype != .Run_Ok {
		res.error_code = DIAG_X_PERF_WORKER_ERROR
		res.error_message = fmt.aprintf("unexpected IPC reply type %v", mtype, allocator = allocator)
		return res
	}

	worker_url, _ := json.object_get_string(root_obj, "worker_url")
	res.is_async, _ = json.object_get_bool(root_obj, "is_async")
	if bops, bok := json.object_get_int(root_obj, "batch_ops"); bok {
		res.batch_ops = int(bops)
	}

	// 1. Samples & timing stats (ns/op).
	if s_arr, has_s := json.object_get_array(root_obj, "samples_ns"); has_s && len(s_arr) > 0 {
		samples, serr := make([]f64, len(s_arr), allocator)
		if serr == .None {
			for &v, i in s_arr {
				num, _ := json.value_number(&v)
				samples[i] = num
			}
			res.samples_ns = samples
			res.stats = compute_stats(samples, allocator, 1e9)
			res.noisy = len(samples) >= 5 && res.stats.cv_pct > 15.0
		}
	}

	// 2. Collect referenced sourcemaps map (borrowed views into parse_arena).
	sm_map, sm_err := make(map[string]string, 8, allocator)
	if sm_err == .None {
		if sm_obj, has_sm := json.object_get_object(root_obj, "sourcemaps"); has_sm {
			for &m in sm_obj.members {
				if sv, sok := json.value_string(&m.value); sok && len(sv) > 0 {
					sm_map[m.key] = sv
				}
			}
		}
	}
	defer delete(sm_map)

	top_n := opts.top_n if opts.top_n > 0 else 5

	// 3. CPU Profile aggregation + SourceMap remapping.
	if cpu_obj, has_cpu := json.object_get_object(root_obj, "cpu_profile"); has_cpu {
		if cpu_sum, cpu_ok := parse_cpu_profile_object(cpu_obj, top_n, worker_url, sm_map, allocator); cpu_ok {
			res.has_cpu = true
			res.cpu = cpu_sum
		}
	}

	// 4. Sampling Heap Profile aggregation + SourceMap remapping.
	if heap_obj, has_heap := json.object_get_object(root_obj, "heap_profile"); has_heap {
		alloc_ops, _ := json.object_get_number(root_obj, "alloc_ops")
		alloc_dur, _ := json.object_get_number(root_obj, "alloc_duration_sec")
		if heap_sum, heap_ok := parse_heap_profile_object(heap_obj, alloc_ops, alloc_dur, top_n, worker_url, sm_map, allocator); heap_ok {
			res.has_heap = true
			res.heap = heap_sum
		}
	}

	// 5. Memory snapshot.
	if mem_obj, has_mem := json.object_get_object(root_obj, "memory"); has_mem {
		res.memory.rss_bytes, _ = json.object_get_number(mem_obj, "rss")
		res.memory.heap_used_bytes, _ = json.object_get_number(mem_obj, "heap_used")
		res.memory.external_bytes, _ = json.object_get_number(mem_obj, "external")
		res.memory.array_buffers_bytes, _ = json.object_get_number(mem_obj, "array_buffers")
	}

	// 6. Leak check OLS regression & suspect verdict (evaluated strictly in Odin).
	if leak_obj, has_leak := json.object_get_object(root_obj, "leak"); has_leak {
		ran, _ := json.object_get_bool(leak_obj, "ran")
		res.leak.ran = ran
		if cyc, cok := json.object_get_int(leak_obj, "cycles"); cok {
			res.leak.cycles = int(cyc)
		}
		if opc, ook := json.object_get_int(leak_obj, "ops_per_cycle"); ook {
			res.leak.ops_per_cycle = int(opc)
		}

		if h_arr, has_h := json.object_get_array(leak_obj, "heap_series"); has_h && len(h_arr) > 0 {
			hs, herr := make([]f64, len(h_arr), allocator)
			if herr == .None {
				for &v, i in h_arr {
					hs[i], _ = json.value_number(&v)
				}
				res.leak.heap_series = hs
				res.leak.heap_ols = ols_regression(hs)
				if res.leak.ops_per_cycle > 0 {
					res.leak.heap_bytes_per_op = res.leak.heap_ols.slope / f64(res.leak.ops_per_cycle)
				}
				res.leak.heap_leak_suspect =
					res.leak.heap_ols.slope > 0.0 &&
					res.leak.heap_ols.r2 >= 0.75 &&
					res.leak.heap_ols.t_stat >= 2.5 &&
					res.leak.heap_ols.total_delta >= 65536.0 &&
					(res.leak.heap_bytes_per_op >= 16.0 || res.leak.heap_ols.slope >= 16384.0)
			}
		}

		if e_arr, has_e := json.object_get_array(leak_obj, "external_series"); has_e && len(e_arr) > 0 {
			es, eerr := make([]f64, len(e_arr), allocator)
			if eerr == .None {
				for &v, i in e_arr {
					es[i], _ = json.value_number(&v)
				}
				res.leak.external_series = es
				res.leak.external_ols = ols_regression(es)
				if res.leak.ops_per_cycle > 0 {
					res.leak.ext_bytes_per_op = res.leak.external_ols.slope / f64(res.leak.ops_per_cycle)
				}
				res.leak.ext_leak_suspect =
					res.leak.external_ols.slope > 0.0 &&
					res.leak.external_ols.r2 >= 0.75 &&
					res.leak.external_ols.t_stat >= 2.5 &&
					res.leak.external_ols.total_delta >= 65536.0 &&
					(res.leak.ext_bytes_per_op >= 16.0 || res.leak.external_ols.slope >= 16384.0)
			}
		}

		res.leak.leak_suspect = res.leak.heap_leak_suspect || res.leak.ext_leak_suspect
	}

	res.ok = true
	return res
}

// Run Stufe 1 Node / Library performance & leak profiling across all specified targets.
@(require_results)
run_node_perf :: proc(
	opts: Node_Run_Options,
	allocator: mem.Allocator,
) -> Node_Run_Report {
	diags, derr := make([dynamic]Perf_Diag, 0, 8, allocator)
	if derr != .None {
		return {}
	}
	results, rerr := make([dynamic]Node_Bench_Result, 0, 8, allocator)
	if rerr != .None {
		delete(diags)
		return {}
	}

	// 1. Check Node.js >= 22.15 support (module.registerHooks + native TS stripping).
	node_bin := opts.node_binary if len(opts.node_binary) > 0 else "node"
	node_ver, node_maj, node_min, node_ok := _check_node_version(node_bin, allocator)
	if !node_ok || !_is_supported_node_version(node_maj, node_min) {
		msg := fmt.aprintf(
			"Node.js >= 22.15 is required for native TypeScript stripping, module.registerHooks, and inspector profiling (found: %s)",
			node_ver if len(node_ver) > 0 else "not found",
			allocator = allocator,
		)
		delete(node_ver, allocator)
		_, _ = append(&diags, Perf_Diag{
			code     = DIAG_X_PERF_NODE_UNSUPPORTED,
			severity = .Error,
			message  = msg,
		})
		return Node_Run_Report{
			results   = results[:],
			diags     = diags[:],
			ok        = false,
			allocator = allocator,
		}
	}

	// 2. Write embedded worker atomically and guarantee cleanup.
	worker_script, w_ok := _write_temp_worker_file(opts.project_root, opts.cache_dir, allocator)
	if !w_ok {
		_, _ = append(&diags, Perf_Diag{
			code     = DIAG_X_PERF_WORKER_ERROR,
			severity = .Error,
			message  = strings.clone("failed to write temporary perf worker script", allocator),
		})
		return Node_Run_Report{
			node_version = node_ver,
			results      = results[:],
			diags        = diags[:],
			ok           = false,
			allocator    = allocator,
		}
	}
	defer {
		_ = os.remove(worker_script)
		delete(worker_script, allocator)
	}

	// 3. Resolve all targets (Mode A `file#export` and Mode B `*.bench.*` / `*.perf.*` / directories).
	resolved, res_err := make([dynamic]_Resolved_Target, 0, 16, allocator)
	if res_err != .None {
		return Node_Run_Report{
			node_version = node_ver,
			results      = results[:],
			diags        = diags[:],
			ok           = false,
			allocator    = allocator,
		}
	}
	defer {
		for &rt in resolved {
			_resolved_target_destroy(&rt, allocator)
		}
		delete(resolved)
	}

	seen_targets, st_err := make(map[string]struct{}, 16, allocator)
	if st_err != .None {
		return Node_Run_Report{
			node_version = node_ver,
			results      = results[:],
			diags        = diags[:],
			ok           = false,
			allocator    = allocator,
		}
	}
	defer delete(seen_targets)

	cwd := opts.project_root if len(opts.project_root) > 0 else "."
	timeout_ms := opts.timeout_ms if opts.timeout_ms > 0 else 60_000
	has_fatal := false

	raw_targets := opts.targets
	default_targets := [1]string{"."}
	if len(raw_targets) == 0 {
		raw_targets = default_targets[:]
	}

	for raw in raw_targets {
		if len(raw) == 0 {
			continue
		}
		hash_idx := strings.index_byte(raw, '#')
		if hash_idx >= 0 {
			// Mode A: file.ts#exportName
			file_part := raw[:hash_idx]
			exp_part := raw[hash_idx + 1:]
			if len(file_part) == 0 || len(exp_part) == 0 {
				_, _ = append(&diags, Perf_Diag{
					code     = DIAG_X_PERF_INVALID_TARGET,
					severity = .Error,
					target   = strings.clone(raw, allocator),
					message  = fmt.aprintf("invalid Mode A target '%s' (expected <file>#<exportName>)", raw, allocator = allocator),
				})
				has_fatal = true
				continue
			}

			joined := file_part
			owns_joined := false
			if !os.is_absolute_path(file_part) && len(cwd) > 0 {
				if j, jerr := os.join_path({cwd, file_part}, allocator); jerr == .None {
					joined = j
					owns_joined = true
				}
			}
			abs_p, aerr := os.get_absolute_path(joined, allocator)
			if owns_joined {
				delete(joined, allocator)
			}
			if aerr != nil || !os.exists(abs_p) || os.is_directory(abs_p) {
				delete(abs_p, allocator)
				_, _ = append(&diags, Perf_Diag{
					code     = DIAG_X_PERF_TARGET_NOT_FOUND,
					severity = .Error,
					target   = strings.clone(raw, allocator),
					message  = fmt.aprintf("target file not found: '%s'", file_part, allocator = allocator),
				})
				has_fatal = true
				continue
			}

			disp := _make_display_path(opts.project_root, abs_p, exp_part, allocator)
			if _, dup := seen_targets[disp]; dup {
				delete(disp, allocator)
				delete(abs_p, allocator)
			} else {
				seen_targets[disp] = {}
				_, _ = append(&resolved, _Resolved_Target{
					display     = disp,
					abs_file    = abs_p,
					export_name = strings.clone(exp_part, allocator),
				})
			}
		} else {
			// Mode B: file or directory
			joined := raw
			owns_joined := false
			if !os.is_absolute_path(raw) && len(cwd) > 0 {
				if j, jerr := os.join_path({cwd, raw}, allocator); jerr == .None {
					joined = j
					owns_joined = true
				}
			}
			abs_p, aerr := os.get_absolute_path(joined, allocator)
			if owns_joined {
				delete(joined, allocator)
			}
			if aerr != nil || !os.exists(abs_p) {
				delete(abs_p, allocator)
				_, _ = append(&diags, Perf_Diag{
					code     = DIAG_X_PERF_TARGET_NOT_FOUND,
					severity = .Error,
					target   = strings.clone(raw, allocator),
					message  = fmt.aprintf("target path not found: '%s'", raw, allocator = allocator),
				})
				has_fatal = true
				continue
			}
			defer delete(abs_p, allocator)

			files, ferr := make([dynamic]string, 0, 8, allocator)
			if ferr != .None {
				has_fatal = true
				continue
			}
			defer {
				for f in files {
					delete(f, allocator)
				}
				delete(files)
			}

			if os.is_directory(abs_p) {
				use_include := len(opts.targets) == 0
				if !use_include && len(opts.project_root) > 0 {
					if root_abs, rerr := os.get_absolute_path(opts.project_root, allocator); rerr == nil {
						use_include = strings.trim_right(abs_p, "/") == strings.trim_right(root_abs, "/")
						delete(root_abs, allocator)
					}
				}
				walk_include := opts.workspace_include if use_include else nil
				_walk_bench_files(
					abs_p,
					&files,
					allocator,
					project_root      = opts.project_root,
					include           = walk_include,
					ignore            = opts.workspace_ignore,
					respect_gitignore = opts.respect_gitignore,
					cache_dir         = opts.cache_dir,
				)
			} else {
				_, _ = append(&files, strings.clone(abs_p, allocator))
			}

			for fpath in files {
				disc_cwd, owns_disc_cwd := _resolve_worker_cwd(fpath, opts.project_root, cwd, allocator)
				exports, derr_msg, dok := _discover_file_exports(
					node_bin,
					worker_script,
					disc_cwd,
					fpath,
					opts.filter,
					opts.stub_assets,
					timeout_ms,
					allocator,
				)
				if owns_disc_cwd {
					delete(disc_cwd, allocator)
				}
				if !dok {
					_, _ = append(&diags, Perf_Diag{
						code     = DIAG_X_PERF_WORKER_ERROR,
						severity = .Error,
						target   = strings.clone(fpath, allocator),
						message  = derr_msg,
					})
					has_fatal = true
					continue
				}
				delete(derr_msg, allocator)
				for exp_name in exports {
					disp := _make_display_path(opts.project_root, fpath, exp_name, allocator)
					if _, dup := seen_targets[disp]; dup {
						delete(disp, allocator)
						delete(exp_name, allocator)
					} else {
						seen_targets[disp] = {}
						_, _ = append(&resolved, _Resolved_Target{
							display     = disp,
							abs_file    = strings.clone(fpath, allocator),
							export_name = exp_name,
						})
					}
				}
				delete(exports, allocator)
			}
		}
	}

	if len(resolved) == 0 && !has_fatal {
		_, _ = append(&diags, Perf_Diag{
			code     = DIAG_X_PERF_TARGET_NOT_FOUND,
			severity = .Error,
			message  = strings.clone("no benchmark targets found (expected <file>#<export> or *.bench.{ts,js} / *.perf.{ts,js})", allocator),
		})
		has_fatal = true
	}

	// 4. Execute each resolved target in its OWN fresh isolated Node worker!
	for rt in resolved {
		run_cwd, owns_run_cwd := _resolve_worker_cwd(rt.abs_file, opts.project_root, cwd, allocator)
		r := _run_single_node_target(node_bin, worker_script, run_cwd, rt, opts, allocator)
		if owns_run_cwd {
			delete(run_cwd, allocator)
		}
		if !r.ok {
			has_fatal = true
			_, _ = append(&diags, Perf_Diag{
				code     = r.error_code if r.error_code != 0 else DIAG_X_PERF_WORKER_ERROR,
				severity = .Error,
				target   = strings.clone(r.target, allocator),
				message  = strings.clone(r.error_message, allocator),
			})
		} else {
			if r.noisy {
				_, _ = append(&diags, Perf_Diag{
					code     = DIAG_X_PERF_NOISY_RESULT,
					severity = .Warning,
					target   = strings.clone(r.target, allocator),
					message  = fmt.aprintf("high variance CV=%.1f%% (> 15.0%%)", r.stats.cv_pct, allocator = allocator),
				})
			}
			if r.leak.leak_suspect {
				sev := Perf_Diag_Severity.Error if opts.fail_on_leak else .Warning
				if opts.fail_on_leak {
					has_fatal = true
				}
				leak_msg := ""
				if r.leak.heap_leak_suspect && r.leak.ext_leak_suspect {
					leak_msg = fmt.aprintf(
						"memory leak suspect: heap +%.1f KB/cycle (R2=%.2f, t=%.2f, delta=+%.1f KB), external +%.1f KB/cycle (R2=%.2f, t=%.2f, delta=+%.1f KB)",
						r.leak.heap_ols.slope / 1024.0,
						r.leak.heap_ols.r2,
						r.leak.heap_ols.t_stat,
						r.leak.heap_ols.total_delta / 1024.0,
						r.leak.external_ols.slope / 1024.0,
						r.leak.external_ols.r2,
						r.leak.external_ols.t_stat,
						r.leak.external_ols.total_delta / 1024.0,
						allocator = allocator,
					)
				} else if r.leak.ext_leak_suspect {
					leak_msg = fmt.aprintf(
						"memory leak suspect: external +%.1f KB/cycle (R2=%.2f, t=%.2f, delta=+%.1f KB)",
						r.leak.external_ols.slope / 1024.0,
						r.leak.external_ols.r2,
						r.leak.external_ols.t_stat,
						r.leak.external_ols.total_delta / 1024.0,
						allocator = allocator,
					)
				} else {
					leak_msg = fmt.aprintf(
						"memory leak suspect: heap +%.1f KB/cycle (R2=%.2f, t=%.2f, delta=+%.1f KB)",
						r.leak.heap_ols.slope / 1024.0,
						r.leak.heap_ols.r2,
						r.leak.heap_ols.t_stat,
						r.leak.heap_ols.total_delta / 1024.0,
						allocator = allocator,
					)
				}
				_, _ = append(&diags, Perf_Diag{
					code     = DIAG_X_PERF_LEAK_SUSPECT,
					severity = sev,
					target   = strings.clone(r.target, allocator),
					message  = leak_msg,
				})
			}
		}
		_, _ = append(&results, r)
	}

	return Node_Run_Report{
		node_version = node_ver,
		results      = results[:],
		diags        = diags[:],
		ok           = !has_fatal,
		allocator    = allocator,
	}
}

// Convert a `Node_Run_Report` into `[]Baseline_Record` for SQLite persistence or comparison.
@(require_results)
node_report_to_baseline_records :: proc(
	rep: ^Node_Run_Report,
	allocator: mem.Allocator,
) -> []Baseline_Record {
	if rep == nil || len(rep.results) == 0 {
		return nil
	}
	out, err := make([dynamic]Baseline_Record, 0, len(rep.results), allocator)
	if err != .None {
		return nil
	}
	for r in rep.results {
		if !r.ok {
			continue
		}
		samples_clone, serr := make([]f64, len(r.samples_ns), allocator)
		if serr == .None && len(r.samples_ns) > 0 {
			copy(samples_clone, r.samples_ns)
		}
		hot_json := format_hotspots_json_array(r.cpu.hotspots if r.has_cpu else nil, allocator)
		leak_slope := 0.0
		if r.leak.ran {
			if r.leak.ext_leak_suspect && !r.leak.heap_leak_suspect {
				leak_slope = r.leak.external_ols.slope
			} else if r.leak.heap_leak_suspect && !r.leak.ext_leak_suspect {
				leak_slope = r.leak.heap_ols.slope
			} else {
				leak_slope = max(r.leak.heap_ols.slope, r.leak.external_ols.slope)
			}
		}
		_, _ = append(&out, Baseline_Record{
			target             = strings.clone(r.target, allocator),
			kind               = strings.clone("node", allocator),
			p50_ns             = r.stats.p50,
			p95_ns             = r.stats.p95,
			p99_ns             = r.stats.p99,
			mean_ns            = r.stats.mean,
			cv_pct             = r.stats.cv_pct,
			ops_per_sec        = r.stats.ops_per_sec,
			alloc_bytes_per_op = r.heap.bytes_per_op if r.has_heap else 0.0,
			gc_pct             = r.cpu.gc_pct if r.has_cpu else 0.0,
			leak_slope         = leak_slope,
			leak_suspect       = r.leak.leak_suspect,
			samples            = samples_clone,
			hotspots_json      = hot_json,
			metrics_json       = strings.clone("{}", allocator),
		})
	}
	return out[:]
}
