#+vet explicit-allocators
package browser_proc

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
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

// Regression test for BUG-2B-6: `dev_server_start` auto-detect EOF path must NOT reap the leader
// before `dev_server_stop` sweeps `-pgid`, so background grandchildren in the process group are killed!
@(test)
test_dev_server_autodetect_eof_sweeps_pgid_grandchildren :: proc(t: ^testing.T) {
	when ODIN_OS == .Linux || ODIN_OS == .Darwin {
		alloc := context.allocator
		tmp_dir, terr := os.make_directory_temp("", "mimir-devsrv-eof-*", alloc)
		testing.expect_value(t, terr, nil)
		if terr != nil {
			return
		}
		defer {
			_ = os.remove_all(tmp_dir)
			delete(tmp_dir, alloc)
		}

		pid_file, jerr := os.join_path({tmp_dir, "grandchild.pid"}, alloc)
		testing.expect_value(t, jerr, nil)
		defer delete(pid_file, alloc)

		// Leader spawns a long-lived grandchild in the same process group, closes stdout/stderr (EOF!),
		// and exits immediately with status 1 before printing any URL.
		cmd := fmt.aprintf("sleep 30 >/dev/null 2>&1 & echo $! > %q; exec 1>&- 2>&-; exit 1", pid_file, allocator = alloc)
		defer delete(cmd, alloc)

		ds, detail, derr := dev_server_start(
			Dev_Server_Options{
				start_command      = {"/bin/sh", "-c", cmd},
				startup_timeout_ms = 3000,
			},
			alloc,
		)
		delete(detail, alloc)
		if ds != nil {
			dev_server_stop(ds)
		}
		testing.expect_value(t, derr, Proc_Error.Premature_Exit)

		// Verify the grandchild PID was written and is now DEAD (swept by `-pgid`!).
		raw, rerr := os.read_entire_file(pid_file, alloc)
		testing.expect_value(t, rerr, nil)
		if rerr == nil {
			defer delete(raw, alloc)
			gp_str := strings.trim_space(string(raw))
			gp, pok := strconv.parse_int(gp_str, 10)
			testing.expect(t, pok && gp > 1)
			if pok && gp > 1 {
				// On Linux inside containers without a reaping PID 1, a killed reparented
				// grandchild becomes a dead zombie ('Z') for which `kill(pid, 0)` still succeeds.
				// Check `/proc/<pid>/stat` so we assert the grandchild is truly dead/not-sleeping!
				is_live_non_zombie :: proc(pid: i32, alloc: mem.Allocator) -> bool {
					if !is_pid_alive(pid) {
						return false
					}
					when ODIN_OS == .Linux {
						stat_path := fmt.aprintf("/proc/%d/stat", pid, allocator = alloc)
						defer delete(stat_path, alloc)
						data, rerr := os.read_entire_file(stat_path, alloc)
						if rerr != nil {
							return false
						}
						defer delete(data, alloc)
						s := string(data)
						if rparen := strings.last_index_byte(s, ')'); rparen >= 0 && rparen + 2 < len(s) {
							rest := strings.trim_left_space(s[rparen + 1:])
							if len(rest) > 0 && (rest[0] == 'Z' || rest[0] == 'X') {
								return false
							}
						}
					}
					return true
				}

				alive := true
				for _ in 0 ..< 25 {
					if !is_live_non_zombie(i32(gp), alloc) {
						alive = false
						break
					}
					time.sleep(20 * time.Millisecond)
				}
				if alive {
					_ = posix.kill(posix.pid_t(gp), .SIGKILL)
				}
				testing.expectf(t, !alive, "grandchild pid %d survived dev_server_start EOF premature exit", gp)
			}
		}
	}
}
