#+vet explicit-allocators
#+build !linux
#+build !darwin
package sqlite

@(private = "package")
_os_lock_open :: proc(cpath: cstring) -> (fd: i32, ok: bool) {
	_ = cpath
	return -1, false
}

@(private = "package")
_os_lock_shared :: proc(fd: i32) -> bool {
	_ = fd
	return false
}

@(private = "package")
_os_lock_exclusive :: proc(fd: i32) -> bool {
	_ = fd
	return false
}

@(private = "package")
_os_lock_try_exclusive :: proc(fd: i32) -> bool {
	_ = fd
	return false
}

@(private = "package")
_os_lock_unlock :: proc(fd: i32) {
	_ = fd
}

@(private = "package")
_os_lock_close :: proc(fd: i32) {
	_ = fd
}
