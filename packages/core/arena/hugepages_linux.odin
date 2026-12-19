#+build linux
#+vet explicit-allocators
package arena

import "core:mem"
import "core:sys/linux"

@(private = "file")
HUGE_PAGE_MIN_COMMIT :: 2 * mem.Megabyte

@(private = "package")
_advise_block_huge_pages :: proc "contextless" (block: ^Block) {
	when !ASAN_ENABLED {
		if block == nil || block.huge_advised || block.raw_comm < HUGE_PAGE_MIN_COMMIT || block.raw_size < HUGE_PAGE_MIN_COMMIT {
			return
		}
		_ = linux.madvise(block, block.raw_size, .HUGEPAGE)
		block.huge_advised = true
	} else {
		_ = block
		_ = linux.MAdvice.HUGEPAGE
	}
}
