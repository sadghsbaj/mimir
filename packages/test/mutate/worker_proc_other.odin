#+vet explicit-allocators
#+build !linux
#+build !darwin
#+build !freebsd
#+build !netbsd
#+build !openbsd
package test_mutate

import "core:mem"
import "core:os"

@(private = "package", require_results)
_is_executable_file_platform :: proc(path: string, alloc: mem.Allocator) -> bool {
	_ = alloc
	return os.is_file(path)
}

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
_warm_worker_write_all_platform :: proc(w: ^Warm_Worker_Proc, data: string, timeout_ms: i64) -> bool {
	_ = w
	_ = data
	_ = timeout_ms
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
