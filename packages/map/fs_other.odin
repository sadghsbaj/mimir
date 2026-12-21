#+vet explicit-allocators
#+build !linux
#+build !darwin
#+build !freebsd
#+build !netbsd
#+build !openbsd
package mimir_map

import "core:mem"
import "core:os"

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

@(private = "package", require_results)
_current_pid :: proc "contextless" () -> i64 {
	return 1
}

@(private = "package", require_results)
_dir_is_writable :: proc(path: string, alloc: mem.Allocator) -> bool {
	_ = alloc
	return os.is_directory(path)
}

@(private = "package", require_results)
_stat_path :: proc(path: string, alloc: mem.Allocator) -> File_Stat {
	fi, err := os.stat(path, alloc)
	if err != nil {
		return {}
	}
	defer os.file_info_delete(fi, alloc)
	return File_Stat{
		size_bytes = fi.size,
		mtime_ns   = fi.modification_time._nsec,
		ctime_ns   = fi.creation_time._nsec,
		dev        = fi.device,
		ino        = u64(fi.inode),
		is_regular = fi.type == .Regular,
		ok         = true,
	}
}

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
	st = _stat_path(abs_path, alloc)
	if !st.ok {
		return nil, {}, false, .Not_Found
	}
	if !st.is_regular {
		return nil, st, false, .Not_Regular
	}
	if max_file_size > 0 && st.size_bytes > max_file_size {
		return nil, st, false, .Too_Large
	}
	data, err := os.read_entire_file(abs_path, alloc)
	if err != nil {
		return nil, st, false, .IO_Error
	}
	if max_file_size > 0 && i64(len(data)) > max_file_size {
		delete(data, alloc)
		return nil, st, false, .Too_Large
	}
	limit := min(len(data), 8192)
	for i in 0 ..< limit {
		if data[i] == 0 {
			delete(data, alloc)
			return nil, st, false, .Binary
		}
	}
	return data, st, false, .None
}
