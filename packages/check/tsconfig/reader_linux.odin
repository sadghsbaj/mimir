#+build linux
#+vet explicit-allocators
package tsconfig

import "core:mem"
import "core:os"
import "core:sys/linux"

@(private = "file")
_OS_PATH_STACK_CAP :: 4096

@(private = "file")
_OS_READ_STACK_CAP :: 8192

@(private = "file", require_results)
_path_to_cstr :: proc "contextless" (buf: []u8, path: string) -> (cstring, bool) {
	if len(path) == 0 || len(path) >= len(buf) {
		return nil, false
	}
	for i in 0 ..< len(path) {
		if path[i] == 0 {
			return nil, false
		}
	}
	copy(buf[:len(path)], path)
	buf[len(path)] = 0
	return cstring(raw_data(buf)), true
}

// Default OS-backed File_Reader reading files from disk into `alloc`.
// Uses direct Linux syscalls with an 8 KiB stack buffer fast path to avoid
// core:os temp-allocator allocations and /proc/self/fd readlink overhead.
default_os_file_reader :: proc(
	path: string,
	alloc: mem.Allocator,
	user_data: rawptr,
) -> (
	string,
	bool,
) {
	_ = user_data
	if len(path) == 0 {
		return "", false
	}
	if len(path) >= _OS_PATH_STACK_CAP {
		data, err := os.read_entire_file(path, alloc)
		if err != nil {
			return "", false
		}
		return string(data), true
	}

	path_buf: [_OS_PATH_STACK_CAP]u8 = ---
	cpath, ok := _path_to_cstr(path_buf[:], path)
	if !ok {
		return "", false
	}

	fd, open_err := linux.open(cpath, {.CLOEXEC})
	if open_err != .NONE {
		return "", false
	}
	defer linux.close(fd)

	// Fast path: read up to 8 KiB on stack without statx, readlink, or temp allocator.
	buf: [_OS_READ_STACK_CAP]u8 = ---
	total := 0
	for total < len(buf) {
		n, r_err := linux.read(fd, buf[total:])
		if r_err == .EINTR {
			continue
		}
		if r_err != .NONE {
			return "", false
		}
		if n == 0 {
			if total == 0 {
				return "", true
			}
			dst, m_err := non_zero_make([]u8, total, alloc)
			if m_err != .None {
				return "", false
			}
			copy(dst, buf[:total])
			return string(dst), true
		}
		total += n
	}

	return _read_file_large(fd, buf[:total], alloc)
}

@(private = "file", cold, require_results)
_read_file_large :: #force_no_inline proc(
	fd: linux.Fd,
	initial: []u8,
	alloc: mem.Allocator,
) -> (
	string,
	bool,
) {
	st: linux.Statx
	st_err := linux.statx(fd, "", {.EMPTY_PATH}, {.SIZE}, &st)
	if st_err == .NONE && st.size >= u64(len(initial)) && st.size <= u64(max(int)) {
		size := int(st.size)
		dst, m_err := non_zero_make([]u8, size, alloc)
		if m_err != .None {
			return "", false
		}
		copy(dst, initial)
		total := len(initial)
		reached_eof := false
		for total < size {
			n, r_err := linux.read(fd, dst[total:])
			if r_err == .EINTR {
				continue
			}
			if r_err != .NONE {
				delete(dst, alloc)
				return "", false
			}
			if n == 0 {
				reached_eof = true
				break
			}
			total += n
		}
		if reached_eof {
			return string(dst[:total]), true
		}

		// Probe for EOF in case the file grew past the size reported by statx.
		probe: [64]u8 = ---
		for {
			n, r_err := linux.read(fd, probe[:])
			if r_err == .EINTR {
				continue
			}
			if r_err != .NONE {
				delete(dst, alloc)
				return "", false
			}
			if n == 0 {
				return string(dst[:total]), true
			}
			res, dyn_ok := _read_rest_dynamic(fd, dst[:total], probe[:n], alloc)
			delete(dst, alloc)
			return res, dyn_ok
		}
	}

	return _read_rest_dynamic(fd, initial, nil, alloc)
}

@(private = "file", cold, require_results)
_read_rest_dynamic :: #force_no_inline proc(
	fd: linux.Fd,
	initial: []u8,
	extra: []u8,
	alloc: mem.Allocator,
) -> (
	string,
	bool,
) {
	init_cap := max(len(initial) + len(extra) + _OS_READ_STACK_CAP, _OS_READ_STACK_CAP * 2)
	dyn, m_err := make([dynamic]u8, 0, init_cap, alloc)
	if m_err != .None {
		return "", false
	}
	if _, app_err := append(&dyn, ..initial); app_err != .None {
		delete(dyn)
		return "", false
	}
	if len(extra) > 0 {
		if _, app_err := append(&dyn, ..extra); app_err != .None {
			delete(dyn)
			return "", false
		}
	}

	chunk: [_OS_READ_STACK_CAP]u8 = ---
	for {
		n, r_err := linux.read(fd, chunk[:])
		if r_err == .EINTR {
			continue
		}
		if r_err != .NONE {
			delete(dyn)
			return "", false
		}
		if n == 0 {
			return string(dyn[:]), true
		}
		if _, app_err := append(&dyn, ..chunk[:n]); app_err != .None {
			delete(dyn)
			return "", false
		}
	}
}
