#+build !linux
#+vet explicit-allocators
package program

import "core:mem"
import "mimir:arena"
import tsconfig "mimir_check:tsconfig"

@(private = "package")
_walk_tsconfig_dir :: proc(
	a: ^arena.Arena,
	cfg: ^tsconfig.Tsconfig,
	abs_dir: string,
	rel_dir: string,
	extra_exts: []string,
	out: ^[dynamic]string,
	scratch_alloc: mem.Allocator,
) {
	_walk_tsconfig_dir_portable(a, cfg, abs_dir, rel_dir, extra_exts, out, scratch_alloc)
}
