#+vet explicit-allocators
#+build !linux
#+build !darwin
#+build !freebsd
#+build !openbsd
#+build !netbsd
package browser_proc

Signal_Guard :: struct {
	installed: bool,
}

kill_active_pgids_async_signal_safe :: proc "c" () {
}

@(require_results)
install_pgid_cleanup_signal_handlers :: proc() -> Signal_Guard {
	return {}
}

restore_pgid_cleanup_signal_handlers :: proc(guard: ^Signal_Guard) {
	if guard != nil {
		guard.installed = false
	}
}
