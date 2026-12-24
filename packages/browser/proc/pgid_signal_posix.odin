#+vet explicit-allocators
#+build linux, darwin, freebsd, openbsd, netbsd
package browser_proc

import "core:sync"
import "core:sys/posix"

// Saved previous dispositions for SIGINT and SIGTERM so CLI subprocess commands can
// install and cleanly restore PGID cleanup signal handlers without clobbering callers
// (such as the browser daemon's own wake-pipe signal handler).
Signal_Guard :: struct {
	installed: bool,
	old_int:   posix.sigaction_t,
	old_term:  posix.sigaction_t,
}

// Async-signal-safe sweep of every registered child process group.
// Only uses atomic loads and POSIX kill(2).
kill_active_pgids_async_signal_safe :: proc "c" () {
	// Pass 1: SIGTERM every active process group.
	for i in 0 ..< ACTIVE_PGID_CAPACITY {
		pgid := sync.atomic_load_explicit(&_active_pgids[i], .Acquire)
		if pgid > 1 {
			_ = posix.kill(posix.pid_t(-pgid), .SIGTERM)
		}
	}
	// Pass 2: immediately escalate to SIGKILL so Chrome/Node/Vite trees never survive Ctrl+C/SIGTERM.
	for i in 0 ..< ACTIVE_PGID_CAPACITY {
		pgid := sync.atomic_load_explicit(&_active_pgids[i], .Acquire)
		if pgid > 1 {
			_ = posix.kill(posix.pid_t(-pgid), .SIGKILL)
		}
	}
}

@(private = "file")
_active_pgid_signal_handler :: proc "c" (sig: posix.Signal) {
	kill_active_pgids_async_signal_safe()

	// Restore default signal disposition and re-raise so the parent process terminates
	// with the exact OS signal status (128 + signo) instead of swallowing SIGINT/SIGTERM.
	act: posix.sigaction_t
	act.sa_handler = transmute(proc "c" (posix.Signal))posix.SIG_DFL
	_ = posix.sigemptyset(&act.sa_mask)
	_ = posix.sigaction(sig, &act, nil)

	unblock: posix.sigset_t
	_ = posix.sigemptyset(&unblock)
	_ = posix.sigaddset(&unblock, sig)
	_ = posix.sigprocmask(.UNBLOCK, &unblock, nil)

	_ = posix.raise(sig)
}

// Install SIGINT/SIGTERM handlers that sweep all registered child PGIDs before
// restoring default disposition and re-raising.
@(require_results)
install_pgid_cleanup_signal_handlers :: proc() -> Signal_Guard {
	guard: Signal_Guard
	act: posix.sigaction_t
	act.sa_handler = _active_pgid_signal_handler
	_ = posix.sigemptyset(&act.sa_mask)

	int_ok := posix.sigaction(.SIGINT, &act, &guard.old_int) == .OK
	term_ok := posix.sigaction(.SIGTERM, &act, &guard.old_term) == .OK
	guard.installed = int_ok || term_ok
	if !int_ok && term_ok {
		_ = posix.sigaction(.SIGTERM, &guard.old_term, nil)
		guard.installed = false
	} else if int_ok && !term_ok {
		_ = posix.sigaction(.SIGINT, &guard.old_int, nil)
		guard.installed = false
	}
	return guard
}

// Restore the previous SIGINT/SIGTERM dispositions saved by `install_pgid_cleanup_signal_handlers`.
restore_pgid_cleanup_signal_handlers :: proc(guard: ^Signal_Guard) {
	if guard == nil || !guard.installed {
		return
	}
	_ = posix.sigaction(.SIGINT, &guard.old_int, nil)
	_ = posix.sigaction(.SIGTERM, &guard.old_term, nil)
	guard.installed = false
}
