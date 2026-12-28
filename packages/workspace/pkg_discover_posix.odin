#+build linux, darwin, freebsd, netbsd, openbsd
#+vet explicit-allocators
package mimir_workspace

import "core:mem"
import "core:strings"
import "core:sys/posix"

@(private = "package", require_results)
_pkg_resolve_realpath :: proc(path: string, alloc: mem.Allocator) -> (string, bool) {
	if len(path) == 0 || _pkg_has_nul(path) {
		return "", false
	}
	cpath, cerr := strings.clone_to_cstring(path, alloc)
	if cerr != .None {
		return "", false
	}
	defer delete(cpath, alloc)

	// Buffer >= PATH_MAX on both Linux (4096) and Darwin (1024).
	buf: [4096]u8 = ---
	res := posix.realpath(cpath, &buf[0])
	if res == nil {
		return "", false
	}
	cloned, clone_err := strings.clone(string(res), alloc)
	if clone_err != .None {
		return "", false
	}
	return cloned, true
}
