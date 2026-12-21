#+vet explicit-allocators
#+build linux
package sqlite

import "core:sys/linux"

@(private = "package")
_os_lock_open :: proc(cpath: cstring) -> (fd: i32, ok: bool) {
	for {
		raw_fd, err := linux.open(
			cpath,
			{.RDWR, .CREAT, .CLOEXEC},
			{.IRUSR, .IWUSR, .IRGRP, .IROTH},
		)
		if err == .EINTR {
			continue
		}
		if err != .NONE {
			return -1, false
		}
		return i32(raw_fd), true
	}
}

@(private = "file")
_linux_flock :: proc(fd: i32, op: linux.FLock_Op) -> bool {
	for {
		err := linux.flock(linux.Fd(fd), op)
		if err == .NONE {
			return true
		}
		if err == .EINTR {
			continue
		}
		return false
	}
}

@(private = "package")
_os_lock_shared :: proc(fd: i32) -> bool {
	return _linux_flock(fd, {.SH})
}

@(private = "package")
_os_lock_exclusive :: proc(fd: i32) -> bool {
	return _linux_flock(fd, {.EX})
}

@(private = "package")
_os_lock_try_exclusive :: proc(fd: i32) -> bool {
	return _linux_flock(fd, {.EX, .NB})
}

@(private = "package")
_os_lock_unlock :: proc(fd: i32) {
	_ = _linux_flock(fd, {.UN})
}

@(private = "package")
_os_lock_close :: proc(fd: i32) {
	_ = linux.close(linux.Fd(fd))
}
