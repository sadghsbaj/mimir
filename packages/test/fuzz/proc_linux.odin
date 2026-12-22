#+vet explicit-allocators
#+build linux
package fuzz

import "core:sys/linux"

// Request kernel-delivered SIGKILL when the parent thread exits (must be called in fork child
// spawned from a long-lived thread; always passes all 4 uint arguments to linux.prctl).
@(private = "package")
_proc_set_pdeathsig_child :: proc "contextless" () {
	PR_SET_PDEATHSIG :: i32(1)
	_ = linux.prctl(PR_SET_PDEATHSIG, uint(linux.Signal.SIGKILL), 0, 0, 0)
}
