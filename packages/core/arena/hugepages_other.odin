#+build !linux
#+vet explicit-allocators
package arena

@(private = "package")
_advise_block_huge_pages :: proc "contextless" (block: ^Block) {
	_ = block
}
