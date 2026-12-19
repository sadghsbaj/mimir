#+build !linux
#+vet explicit-allocators
package resolver

import "core:os"
import "mimir:arena"

@(private = "package")
_os_file_exists :: proc(_: rawptr, path: string) -> bool {
	if len(path) == 0 {
		return false
	}
	return os.is_file(path)
}

@(private = "package")
_os_dir_exists :: proc(_: rawptr, path: string) -> bool {
	if len(path) == 0 {
		return false
	}
	return os.is_directory(path)
}

@(private = "package")
_os_read_file :: proc(_: rawptr, path: string, a: ^arena.Arena) -> (string, bool) {
	if len(path) == 0 || a == nil {
		return "", false
	}
	data, err := os.read_entire_file(path, arena.allocator(a))
	if err != nil {
		return "", false
	}
	return string(data), true
}
