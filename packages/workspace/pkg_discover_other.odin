#+build !linux
#+build !darwin
#+build !freebsd
#+build !netbsd
#+build !openbsd
#+vet explicit-allocators
package mimir_workspace

import "core:mem"
import "core:os"

@(private = "package", require_results)
_pkg_resolve_realpath :: proc(path: string, alloc: mem.Allocator) -> (string, bool) {
	if len(path) == 0 || _pkg_has_nul(path) {
		return "", false
	}
	if !os.exists(path) {
		return "", false
	}
	abs_path, err := os.get_absolute_path(path, alloc)
	if err != nil {
		return "", false
	}
	// Normalize backslashes to forward slashes for consistent canonical comparisons.
	buf := transmute([]u8)abs_path
	for i in 0 ..< len(buf) {
		if buf[i] == '\\' {
			buf[i] = '/'
		}
	}
	return abs_path, true
}
