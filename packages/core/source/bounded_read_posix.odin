#+build darwin, freebsd, netbsd, openbsd
#+vet explicit-allocators
package source

import "core:mem"
import "core:sys/posix"

@(private = "file", require_results)
_path_to_cstr :: proc(
	path: string,
	stack_buf: []u8,
	alloc: mem.Allocator,
) -> (
	cstr: cstring,
	heap_buf: []u8,
	err: Bounded_Read_Error,
) {
	if len(path) < len(stack_buf) {
		copy(stack_buf[:len(path)], path)
		stack_buf[len(path)] = 0
		return cstring(&stack_buf[0]), nil, .None
	}
	buf, aerr := make([]u8, len(path) + 1, alloc)
	if aerr != .None {
		return nil, nil, .OOM
	}
	copy(buf[:len(path)], path)
	buf[len(path)] = 0
	return cstring(&buf[0]), buf, .None
}

@(private = "package", require_results)
_read_file_bounded_platform :: proc(
	path: string,
	max_bytes: int,
	alloc: mem.Allocator,
) -> (
	data: []u8,
	err: Bounded_Read_Error,
) {
	stack_buf: [4096]u8 = ---
	cpath, heap_buf, cerr := _path_to_cstr(path, stack_buf[:], alloc)
	if cerr != .None {
		return nil, cerr
	}
	defer if len(heap_buf) > 0 {
		delete(heap_buf, alloc)
	}

	fd := posix.FD(-1)
	for {
		// O_RDONLY (0) | O_CLOEXEC | O_NONBLOCK prevents blocking on FIFOs and special devices.
		fd = posix.open(cpath, {.CLOEXEC, .NONBLOCK})
		if fd >= 0 {
			break
		}
		e := posix.get_errno()
		if e == .EINTR {
			continue
		}
		#partial switch e {
		case .ENOENT, .ENOTDIR:
			return nil, .Not_Found
		case .EACCES, .EPERM:
			return nil, .Permission_Denied
		case .EISDIR, .ENXIO, .ELOOP:
			return nil, .Not_Regular_File
		case .ENOMEM:
			return nil, .OOM
		case .EINVAL, .ENAMETOOLONG:
			return nil, .Invalid_Path
		}
		return nil, .IO_Error
	}
	defer _ = posix.close(fd)

	st: posix.stat_t = ---
	if posix.fstat(fd, &st) != .OK {
		return nil, .IO_Error
	}
	if !posix.S_ISREG(st.st_mode) {
		return nil, .Not_Regular_File
	}
	if i64(st.st_size) > i64(max_bytes) {
		return nil, .Too_Large
	}

	buf: [dynamic]u8
	has_buf := false
	if st.st_size > 0 {
		cap_hint := int(st.st_size)
		mk_buf, mk_err := make([dynamic]u8, 0, cap_hint, alloc)
		if mk_err != .None {
			return nil, .OOM
		}
		buf = mk_buf
		has_buf = true
	}

	chunk: [64 * 1024]u8 = ---
	for {
		n := posix.read(fd, &chunk[0], len(chunk))
		if n < 0 {
			if posix.get_errno() == .EINTR {
				continue
			}
			if has_buf {
				delete(buf)
			}
			return nil, .IO_Error
		}
		if n == 0 {
			break
		}
		ni := int(n)
		if len(buf) + ni > max_bytes {
			if has_buf {
				delete(buf)
			}
			return nil, .Too_Large
		}
		if !has_buf {
			mk_buf, mk_err := make([dynamic]u8, 0, min(max(ni, 4096), max_bytes), alloc)
			if mk_err != .None {
				return nil, .OOM
			}
			buf = mk_buf
			has_buf = true
		}
		if _, app_err := append(&buf, ..chunk[:ni]); app_err != .None {
			delete(buf)
			return nil, .OOM
		}
	}

	if !has_buf {
		return nil, .None
	}
	if len(buf) == 0 {
		delete(buf)
		return nil, .None
	}
	return buf[:], .None
}
