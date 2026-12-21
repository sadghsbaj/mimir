#+vet explicit-allocators
#+build linux
package mimir_map

import "core:mem"
import "core:sys/linux"

// Cross-platform file stat matching `packages/workspace` (`dev = (major<<32)|minor` on Linux).
@(private = "package")
File_Stat :: struct {
	size_bytes: i64,
	mtime_ns:   i64,
	ctime_ns:   i64,
	dev:        u64,
	ino:        u64,
	is_regular: bool,
	ok:         bool,
}

@(private = "package")
Skip_Reason :: enum u8 {
	None = 0,
	Not_Found,
	Not_Regular,
	Too_Large,
	Binary,
	IO_Error,
}

@(private = "file")
_BINARY_SNIFF_BYTES :: 8192

@(private = "file")
_STATX_MASK :: linux.Statx_Mask{.TYPE, .INO, .SIZE, .MTIME, .CTIME}

@(private = "file", require_results)
_statx_to_stat :: #force_inline proc "contextless" (st: ^linux.Statx) -> File_Stat {
	return File_Stat{
		size_bytes = i64(st.size),
		mtime_ns   = st.mtime.sec * 1_000_000_000 + i64(st.mtime.nsec),
		ctime_ns   = st.ctime.sec * 1_000_000_000 + i64(st.ctime.nsec),
		dev        = (u64(st.dev_major) << 32) | u64(st.dev_minor),
		ino        = u64(st.ino),
		is_regular = (st.mode & linux.S_IFMT) == linux.S_IFREG,
		ok         = true,
	}
}

@(private = "file", require_results)
_to_cstr :: proc(path: string, stack_buf: []u8, alloc: mem.Allocator) -> (cstr: cstring, heap_buf: []u8, ok: bool) {
	if len(path) == 0 {
		return nil, nil, false
	}
	for i in 0 ..< len(path) {
		if path[i] == 0 {
			return nil, nil, false
		}
	}
	if len(path) < len(stack_buf) {
		copy(stack_buf[:len(path)], path)
		stack_buf[len(path)] = 0
		return cstring(&stack_buf[0]), nil, true
	}
	buf, err := make([]u8, len(path) + 1, alloc)
	if err != .None {
		return nil, nil, false
	}
	copy(buf[:len(path)], path)
	buf[len(path)] = 0
	return cstring(&buf[0]), buf, true
}

@(private = "package", require_results)
_current_pid :: proc "contextless" () -> i64 {
	return i64(linux.getpid())
}

@(private = "package", require_results)
_dir_is_writable :: proc(path: string, alloc: mem.Allocator) -> bool {
	stack_buf: [4096]u8 = ---
	cpath, heap_buf, ok := _to_cstr(path, stack_buf[:], alloc)
	if !ok {
		return false
	}
	defer if len(heap_buf) > 0 {
		delete(heap_buf, alloc)
	}

	for {
		err := linux.faccessat(linux.AT_FDCWD, cpath, linux.W_OK)
		if err == .EINTR {
			continue
		}
		return err == .NONE
	}
}

@(private = "package", require_results)
_stat_path :: proc(path: string, alloc: mem.Allocator) -> File_Stat {
	stack_buf: [4096]u8 = ---
	cpath, heap_buf, ok := _to_cstr(path, stack_buf[:], alloc)
	if !ok {
		return {}
	}
	defer if len(heap_buf) > 0 {
		delete(heap_buf, alloc)
	}

	st: linux.Statx = ---
	for {
		err := linux.statx(linux.AT_FDCWD, cpath, {}, _STATX_MASK, &st)
		if err == .EINTR {
			continue
		}
		if err != .NONE {
			return {}
		}
		return _statx_to_stat(&st)
	}
}

@(private = "file", require_results)
_stats_equal :: #force_inline proc "contextless" (a, b: File_Stat) -> bool {
	return a.ok && b.ok &&
		a.size_bytes == b.size_bytes &&
		a.mtime_ns == b.mtime_ns &&
		a.ctime_ns == b.ctime_ns &&
		a.dev == b.dev &&
		a.ino == b.ino
}

@(private = "file", require_results)
_has_nul_prefix :: proc "contextless" (data: []u8) -> bool {
	limit := min(len(data), _BINARY_SNIFF_BYTES)
	for i in 0 ..< limit {
		if data[i] == 0 {
			return true
		}
	}
	return false
}

// Red-Team I2/I3: `open(fd)` -> `fstat(fd)` (`st_before`) -> bounded read + NUL binary sniff
// -> `stat(path)` (`st_after`). Retries once on concurrent modification; if still racy,
// zeroes `mtime_ns`/`ctime_ns` so the next sync always re-verifies content.
@(private = "package", require_results)
_read_file_verified :: proc(
	abs_path: string,
	max_file_size: i64,
	alloc: mem.Allocator,
) -> (
	bytes: []u8,
	st: File_Stat,
	racy: bool,
	skip: Skip_Reason,
) {
	stack_buf: [4096]u8 = ---
	cpath, heap_buf, c_ok := _to_cstr(abs_path, stack_buf[:], alloc)
	if !c_ok {
		return nil, {}, false, .IO_Error
	}
	defer if len(heap_buf) > 0 {
		delete(heap_buf, alloc)
	}

	for attempt in 0 ..< 2 {
		fd: linux.Fd
		open_err: linux.Errno
		for {
			fd, open_err = linux.open(cpath, {.CLOEXEC})
			if open_err == .EINTR {
				continue
			}
			break
		}
		if open_err != .NONE {
			if open_err == .ENOENT || open_err == .ENOTDIR {
				return nil, {}, false, .Not_Found
			}
			return nil, {}, false, .IO_Error
		}

		raw_before: linux.Statx = ---
		fstat_err: linux.Errno
		for {
			fstat_err = linux.statx(fd, "", {.EMPTY_PATH}, _STATX_MASK, &raw_before)
			if fstat_err == .EINTR {
				continue
			}
			break
		}
		if fstat_err != .NONE {
			_ = linux.close(fd)
			return nil, {}, false, .IO_Error
		}
		st_before := _statx_to_stat(&raw_before)
		if !st_before.is_regular {
			_ = linux.close(fd)
			return nil, st_before, false, .Not_Regular
		}
		if max_file_size > 0 && st_before.size_bytes > max_file_size {
			_ = linux.close(fd)
			return nil, st_before, false, .Too_Large
		}

		cap_hint := int(max(st_before.size_bytes, 0))
		buf, mk_err := make([dynamic]u8, 0, cap_hint, alloc)
		if mk_err != .None {
			_ = linux.close(fd)
			return nil, st_before, false, .IO_Error
		}

		chunk: [16384]u8 = ---
		too_large := false
		read_failed := false
		for {
			n, rerr := linux.read(fd, chunk[:])
			if rerr == .EINTR {
				continue
			}
			if rerr != .NONE {
				read_failed = true
				break
			}
			if n == 0 {
				break
			}
			if max_file_size > 0 && i64(len(buf) + n) > max_file_size {
				too_large = true
				break
			}
			if _, app_err := append(&buf, ..chunk[:n]); app_err != .None {
				read_failed = true
				break
			}
		}
		_ = linux.close(fd)

		if too_large {
			delete(buf)
			return nil, st_before, false, .Too_Large
		}
		if read_failed {
			delete(buf)
			return nil, st_before, false, .IO_Error
		}
		if _has_nul_prefix(buf[:]) {
			delete(buf)
			return nil, st_before, false, .Binary
		}

		raw_after: linux.Statx = ---
		stat_err: linux.Errno
		for {
			stat_err = linux.statx(linux.AT_FDCWD, cpath, {}, _STATX_MASK, &raw_after)
			if stat_err == .EINTR {
				continue
			}
			break
		}
		st_after := _statx_to_stat(&raw_after) if stat_err == .NONE else File_Stat{}
		matched := _stats_equal(st_before, st_after) && i64(len(buf)) == st_before.size_bytes
		if matched {
			if len(buf) == 0 {
				delete(buf)
				return nil, st_before, false, .None
			}
			return buf[:], st_before, false, .None
		}
		if attempt == 0 {
			delete(buf)
			continue
		}
		// Still racy after retry: zero mtime_ns/ctime_ns so next sync re-verifies content.
		st_before.size_bytes = i64(len(buf))
		st_before.mtime_ns = 0
		st_before.ctime_ns = 0
		if len(buf) == 0 {
			delete(buf)
			return nil, st_before, true, .None
		}
		return buf[:], st_before, true, .None
	}

	return nil, {}, false, .IO_Error
}
