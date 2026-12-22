#+vet explicit-allocators
#+build !linux
#+build !darwin
#+build !freebsd
#+build !netbsd
#+build !openbsd
package test_mutate

import "core:mem"

@(private = "package", require_results)
_warm_worker_start_platform :: proc(
	opts: Warm_Worker_Options,
	alloc: mem.Allocator,
) -> (
	w: Warm_Worker_Proc,
	ok: bool,
) {
	_ = opts
	_ = alloc
	// Non-POSIX platforms cleanly fall back to `test_core.run_vitest` per mutant.
	return {}, false
}

@(private = "package", require_results)
_warm_worker_write_all_platform :: proc(fd_raw: i32, data: string) -> bool {
	_ = fd_raw
	_ = data
	return false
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
	_ = w
	_ = timeout_ms
	_ = alloc
	return "", .Error
}

@(private = "package")
_warm_worker_kill_platform :: proc(w: ^Warm_Worker_Proc, grace_ms: i64) {
	_ = w
	_ = grace_ms
}

@(private = "package")
_warm_worker_close_platform :: proc(w: ^Warm_Worker_Proc) {
	_ = w
}
