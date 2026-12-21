#+vet explicit-allocators
#+build darwin
package sqlite

import "core:c"
import "core:sys/darwin"
import "core:sys/posix"

@(private = "package")
_os_lock_open :: proc(cpath: cstring) -> (fd: i32, ok: bool) {
	for {
		raw_fd := posix.open(
			cpath,
			{.RDWR, .CREAT, .CLOEXEC},
			posix.mode_t{.IRUSR, .IWUSR, .IRGRP, .IROTH},
		)
		if raw_fd >= 0 {
			return i32(raw_fd), true
		}
		if posix.get_errno() == .EINTR {
			continue
		}
		return -1, false
	}
}

@(private = "file")
_darwin_flock :: proc(fd: i32, op: c.int) -> bool {
	for {
		ret := darwin.syscall_flock(c.int(fd), op)
		if ret == 0 {
			return true
		}
		if ret == c.int(posix.Errno.EINTR) || ret == -c.int(posix.Errno.EINTR) {
			continue
		}
		return false
	}
}

@(private = "package")
_os_lock_shared :: proc(fd: i32) -> bool {
	return _darwin_flock(fd, darwin.LOCK_SH)
}

@(private = "package")
_os_lock_exclusive :: proc(fd: i32) -> bool {
	return _darwin_flock(fd, darwin.LOCK_EX)
}

@(private = "package")
_os_lock_try_exclusive :: proc(fd: i32) -> bool {
	return _darwin_flock(fd, darwin.LOCK_EX | darwin.LOCK_NB)
}

@(private = "package")
_os_lock_unlock :: proc(fd: i32) {
	_ = _darwin_flock(fd, darwin.LOCK_UN)
}

@(private = "package")
_os_lock_close :: proc(fd: i32) {
	_ = posix.close(posix.FD(fd))
}
