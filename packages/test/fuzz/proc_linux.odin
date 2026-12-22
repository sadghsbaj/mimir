#+vet explicit-allocators
#+build linux
package fuzz

import "core:sys/linux"
import "core:sys/posix"

// Request kernel-delivered SIGKILL when the parent thread exits (must be called in fork child
// spawned from a long-lived thread; always passes all 4 uint arguments to linux.prctl).
@(private = "package")
_proc_set_pdeathsig_child :: proc "contextless" () {
	PR_SET_PDEATHSIG :: i32(1)
	_ = linux.prctl(PR_SET_PDEATHSIG, uint(linux.Signal.SIGKILL), 0, 0, 0)
}

// Atomically create a pipe with FD_CLOEXEC set on both descriptors via pipe2(2).
@(private = "package", require_results)
_proc_pipe_cloexec :: proc(fds: ^[2]posix.FD) -> bool {
	if fds == nil {
		return false
	}
	lpipes: [2]linux.Fd = {-1, -1}
	if linux.pipe2(&lpipes, {.CLOEXEC}) != .NONE {
		return false
	}
	fds[0] = posix.FD(lpipes[0])
	fds[1] = posix.FD(lpipes[1])
	return true
}

// Close all open file descriptors >= lo in the forked child before execvp.
@(private = "package")
_proc_close_fds_from :: proc "contextless" (lo: posix.FD) {
	err := linux.close_range(linux.Fd(lo), linux.Fd(max(i32)), {})
	if err == .NONE {
		return
	}
	// Fallback for kernels older than 5.9 or restricted seccomp profiles.
	for fd := i32(lo); fd < 1024; fd += 1 {
		_ = linux.close(linux.Fd(fd))
	}
}
