#+build !linux
#+vet explicit-allocators
package tsconfig

import "core:mem"
import "core:os"

// Default OS-backed File_Reader reading files from disk into `alloc`.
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
	data, err := os.read_entire_file(path, alloc)
	if err != nil {
		return "", false
	}
	return string(data), true
}
