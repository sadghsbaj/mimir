#+build !linux
#+build !darwin
#+build !freebsd
#+build !netbsd
#+build !openbsd
#+vet explicit-allocators
package source

import "base:runtime"
import "core:io"
import "core:mem"
import "core:os"

@(private = "package", require_results)
_read_file_bounded_platform :: proc(
	path: string,
	max_bytes: int,
	alloc: mem.Allocator,
) -> (
	data: []u8,
	err: Bounded_Read_Error,
) {
	f, open_err := os.open(path, {.Read})
	if open_err != nil {
		switch e in open_err {
		case os.General_Error:
			#partial switch e {
			case .Not_Exist:
				return nil, .Not_Found
			case .Is_Dir, .Invalid_File:
				return nil, .Not_Regular_File
			case .Invalid_Path:
				return nil, .Invalid_Path
			}
		case io.Error:
			if e == .Permission_Denied {
				return nil, .Permission_Denied
			}
		case runtime.Allocator_Error:
			return nil, .OOM
		case os.Platform_Error:
		}
		return nil, .IO_Error
	}
	defer _ = os.close(f)

	fi, st_err := os.fstat(f, alloc)
	if st_err != nil {
		if _, is_oom := st_err.(runtime.Allocator_Error); is_oom {
			return nil, .OOM
		}
		return nil, .IO_Error
	}
	ftype := fi.type
	fsize := fi.size
	os.file_info_delete(fi, alloc)

	if ftype != .Regular {
		return nil, .Not_Regular_File
	}
	if fsize > i64(max_bytes) {
		return nil, .Too_Large
	}

	buf: [dynamic]u8
	has_buf := false
	if fsize > 0 {
		mk_buf, mk_err := make([dynamic]u8, 0, int(fsize), alloc)
		if mk_err != .None {
			return nil, .OOM
		}
		buf = mk_buf
		has_buf = true
	}

	chunk: [64 * 1024]u8 = ---
	for {
		n, rerr := os.read(f, chunk[:])
		if n > 0 {
			if len(buf) + n > max_bytes {
				if has_buf {
					delete(buf)
				}
				return nil, .Too_Large
			}
			if !has_buf {
				mk_buf, mk_err := make([dynamic]u8, 0, min(max(n, 4096), max_bytes), alloc)
				if mk_err != .None {
					return nil, .OOM
				}
				buf = mk_buf
				has_buf = true
			}
			if _, app_err := append(&buf, ..chunk[:n]); app_err != .None {
				delete(buf)
				return nil, .OOM
			}
		}
		if rerr != nil {
			if rerr == .EOF {
				break
			}
			if has_buf {
				delete(buf)
			}
			return nil, .IO_Error
		}
		if n == 0 {
			break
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
