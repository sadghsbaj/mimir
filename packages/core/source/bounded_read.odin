#+vet explicit-allocators
package source

import "core:mem"

// Default maximum file size for source files (32 MiB).
DEFAULT_MAX_SOURCE_FILE_BYTES :: 32 * 1024 * 1024

// Default maximum file size for config/manifest files (4 MiB).
DEFAULT_MAX_MANIFEST_FILE_BYTES :: 4 * 1024 * 1024

// Error returned by `read_file_bounded`.
Bounded_Read_Error :: enum u8 {
	None              = 0,
	Invalid_Path      = 1,
	Not_Found         = 2,
	Permission_Denied = 3,
	Not_Regular_File  = 4,
	Too_Large         = 5,
	IO_Error          = 6,
	OOM               = 7,
}

// Human-readable error string for diagnostics and CLI error reporting.
@(require_results)
bounded_read_error_string :: proc "contextless" (err: Bounded_Read_Error) -> string {
	switch err {
	case .None:
		return ""
	case .Invalid_Path:
		return "invalid file path"
	case .Not_Found:
		return "file not found"
	case .Permission_Denied:
		return "permission denied"
	case .Not_Regular_File:
		return "not a regular file"
	case .Too_Large:
		return "file exceeds maximum supported size"
	case .IO_Error:
		return "I/O error"
	case .OOM:
		return "out of memory"
	}
	return "I/O error"
}

// Safely read a regular file from disk up to `max_bytes` into `alloc`.
// Opens non-blocking (`O_RDONLY | O_CLOEXEC | O_NONBLOCK` on POSIX/Linux), immediately rejects
// non-regular files (FIFOs, character/block devices like `/dev/zero`, sockets, directories),
// rejects files whose stat size exceeds `max_bytes` before allocating, and enforces `total <= max_bytes`
// on every chunked read. Returns `(nil, .None)` for valid 0-byte regular files.
@(require_results)
read_file_bounded :: proc(
	path: string,
	max_bytes: int,
	alloc: mem.Allocator,
) -> (
	data: []u8,
	err: Bounded_Read_Error,
) {
	if len(path) == 0 {
		return nil, .Invalid_Path
	}
	for i in 0 ..< len(path) {
		if path[i] == 0 {
			return nil, .Invalid_Path
		}
	}
	if max_bytes < 0 {
		return nil, .Too_Large
	}
	return _read_file_bounded_platform(path, max_bytes, alloc)
}
