#+vet explicit-allocators
#+build !linux
#+build !darwin
#+build !freebsd
#+build !openbsd
#+build !netbsd
package browser_proc

import "core:mem"

@(require_results)
spawn_process :: proc(opts: Spawn_Options, allocator: mem.Allocator) -> (Child_Process, Proc_Error) {
	_ = opts
	_ = allocator
	return {}, .Unsupported_Platform
}

poll_fd_read :: proc(
	fd: i32,
	buf: []u8,
	timeout_ms: int,
) -> (n: int, eof: bool, timed_out: bool, err: bool) {
	_ = fd
	_ = buf
	_ = timeout_ms
	return 0, true, false, true
}

close_fd :: proc(fd: i32) {
	_ = fd
}

signal_process_group :: proc(pgid: i32, sig: Process_Signal) -> bool {
	_ = pgid
	_ = sig
	return false
}

signal_pid :: proc(pid: i32, sig: Process_Signal) -> bool {
	_ = pid
	_ = sig
	return false
}

try_wait :: proc(child: ^Child_Process) -> bool {
	if child != nil {
		child.alive = false
		unregister_active_pgid(child.pgid)
	}
	return true
}

try_wait_nowait :: proc(child: ^Child_Process) -> bool {
	return try_wait(child)
}

wait_timeout_nowait :: proc(child: ^Child_Process, timeout_ms: int) -> bool {
	_ = timeout_ms
	return try_wait_nowait(child)
}

reap_child :: proc(child: ^Child_Process) -> bool {
	return try_wait(child)
}

wait_timeout :: proc(child: ^Child_Process, timeout_ms: int) -> bool {
	_ = timeout_ms
	return try_wait(child)
}

@(require_results)
is_pid_alive :: proc(pid: i32) -> bool {
	_ = pid
	return false
}

@(require_results)
current_euid :: proc() -> u32 {
	return 0
}

@(require_results)
ensure_owner_only_dir :: proc(path: string, allocator: mem.Allocator) -> bool {
	_ = path
	_ = allocator
	return false
}

@(require_results)
mkdir_exclusive_0700 :: proc(path: string, allocator: mem.Allocator) -> bool {
	_ = path
	_ = allocator
	return false
}

@(require_results)
has_live_process_in_pgid :: proc(pgid: i32, allocator: mem.Allocator) -> bool {
	_ = pgid
	_ = allocator
	return false
}

@(require_results)
is_running_as_root :: proc() -> bool {
	return false
}

@(require_results)
is_in_container :: proc(allocator: mem.Allocator) -> bool {
	_ = allocator
	return false
}
