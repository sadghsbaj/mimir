#+vet explicit-allocators
package browser_proc

import "core:testing"
import "core:time"

@(test)
test_rt3_active_pgid_registry_lifecycle :: proc(t: ^testing.T) {
	// Invalid PGIDs (<= 1) must NEVER be registered (prevents kill(-1, SIGKILL)!).
	testing.expect(t, !register_active_pgid(0))
	testing.expect(t, !register_active_pgid(1))
	testing.expect(t, !register_active_pgid(-42))
	testing.expect(t, !active_pgid_contains(0))
	testing.expect(t, !active_pgid_contains(1))

	base := active_pgid_count()
	// Use high synthetic PGIDs that are unregistered before returning.
	testing.expect(t, register_active_pgid(990001))
	testing.expect(t, register_active_pgid(990002))
	// Duplicate registration is idempotent and does not consume an extra slot.
	testing.expect(t, register_active_pgid(990001))
	testing.expect_value(t, active_pgid_count(), base + 2)
	testing.expect(t, active_pgid_contains(990001))
	testing.expect(t, active_pgid_contains(990002))

	unregister_active_pgid(990001)
	testing.expect(t, !active_pgid_contains(990001))
	testing.expect(t, active_pgid_contains(990002))
	testing.expect_value(t, active_pgid_count(), base + 1)

	// Redundant unregister is safe.
	unregister_active_pgid(990001)
	unregister_active_pgid(990002)
	testing.expect_value(t, active_pgid_count(), base)
}

@(test)
test_rt3_signal_handler_install_and_restore :: proc(t: ^testing.T) {
	guard := install_pgid_cleanup_signal_handlers()
	when ODIN_OS == .Linux || ODIN_OS == .Darwin || ODIN_OS == .FreeBSD || ODIN_OS == .OpenBSD || ODIN_OS == .NetBSD {
		testing.expect(t, guard.installed)
	}
	restore_pgid_cleanup_signal_handlers(&guard)
	testing.expect(t, !guard.installed)
	// Idempotent restore.
	restore_pgid_cleanup_signal_handlers(&guard)
}

@(test)
test_rt3_spawn_registers_pgid_and_waitid_nowait_keeps_unreaped :: proc(t: ^testing.T) {
	when ODIN_OS == .Linux || ODIN_OS == .Darwin {
		alloc := context.allocator
		child, serr := spawn_process(
			Spawn_Options{
				argv                 = {"/bin/sh", "-c", "sleep 0.05"},
				merge_stdout_to_null = true,
				new_process_group    = true,
			},
			alloc,
		)
		testing.expect_value(t, serr, Proc_Error.None)
		if serr != .None {
			return
		}
		defer {
			terminate_child_pgid(&child, 200, alloc)
			close_fd(child.stderr_fd)
			close_fd(child.stdout_fd)
		}

		// Spawn with new_process_group registers PGID immediately.
		testing.expect(t, child.pgid > 1)
		testing.expect(t, active_pgid_contains(child.pgid))

		// Wait via NOWAIT until leader exits -> must detect exit while leaving leader unreaped (child.alive == true)!
		exited := wait_timeout_nowait(&child, 2000)
		testing.expect(t, exited)
		testing.expect(t, child.alive, "wait_timeout_nowait must keep leader unreaped to prevent PID recycling")
		testing.expect(t, active_pgid_contains(child.pgid))

		// Final terminate_child_pgid sweeps -pgid and reaps LAST, unregistering the PGID.
		saved_pgid := child.pgid
		terminate_child_pgid(&child, 200, alloc)
		testing.expect(t, !child.alive)
		testing.expect(t, !active_pgid_contains(saved_pgid))

		// Double terminate on already-reaped child must be a safe no-op.
		time.sleep(1 * time.Millisecond)
		terminate_child_pgid(&child, 50, alloc)
	}
}
