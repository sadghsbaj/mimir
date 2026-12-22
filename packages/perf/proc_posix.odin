#+vet explicit-allocators
#+build darwin, freebsd, openbsd, netbsd
package mimir_perf

import "core:c"
import "core:sys/posix"

// POSIX non-Linux parity stub: Darwin/BSD workers rely on FD 3 EOF detection + explicit
// PGID SIGKILL reaping from the parent process.
@(private = "package")
_proc_set_pdeathsig_child :: proc "contextless" () {
}

// Create a pipe and immediately set FD_CLOEXEC on both ends.
@(private = "package", require_results)
_proc_pipe_cloexec :: proc(fds: ^[2]posix.FD) -> bool {
	if fds == nil {
		return false
	}
	if posix.pipe(fds) != .OK {
		return false
	}
	_ = posix.fcntl(fds[0], .SETFD, c.int(posix.FD_CLOEXEC))
	_ = posix.fcntl(fds[1], .SETFD, c.int(posix.FD_CLOEXEC))
	return true
}

// Close inherited file descriptors >= lo in the forked child before execvp.
@(private = "package")
_proc_close_fds_from :: proc(lo: posix.FD) {
	for fd := int(lo); fd < 1024; fd += 1 {
		_ = posix.close(posix.FD(fd))
	}
}
