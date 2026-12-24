#+vet explicit-allocators
package test_mutate

import "core:strings"
import "core:testing"
import "core:time"

@(test)
test_rt3_trim_non_proto_lines_bounded :: proc(t: ^testing.T) {
	alloc := context.allocator
	buf, err := make([dynamic]u8, 0, 1024, alloc)
	testing.expect_value(t, err, nil)
	defer delete(buf)

	// Leading noise lines are discarded while protocol line is preserved intact.
	_, _ = append(&buf, ..transmute([]u8)string("console spam 1\nconsole spam 2\n__MIMIR_PROTO__:{\"ready\":true}\ntrailing"))
	_trim_non_proto_lines_bounded(&buf)
	testing.expect_value(t, string(buf[:]), "__MIMIR_PROTO__:{\"ready\":true}\ntrailing")

	// Huge single non-protocol line without newline is bounded/discarded.
	clear(&buf)
	for _ in 0 ..< 300 {
		for _ in 0 ..< 1024 {
			_, _ = append(&buf, u8('x'))
		}
	}
	_trim_non_proto_lines_bounded(&buf)
	testing.expect_value(t, len(buf), 0)
}

@(test)
test_rt3_warm_worker_write_timeout_no_deadlock :: proc(t: ^testing.T) {
	when ODIN_OS == .Linux || ODIN_OS == .Darwin {
		alloc := context.allocator

		// Subprocess that sleeps without reading stdin -> filling pipe buffer MUST time out cleanly
		// under `timeout_ms` instead of deadlocking forever on a blocking write(2)!
		w, ok := warm_worker_start(
			Warm_Worker_Options{
				argv = {"/bin/sh", "-c", "sleep 5"},
			},
			alloc,
		)
		testing.expect(t, ok)
		if !ok {
			return
		}
		defer {
			warm_worker_kill_pgid(&w, 50)
			warm_worker_close(&w)
		}

		// Build a 512 KiB payload (> default 64 KiB Linux/Darwin pipe capacity) so write MUST block/EAGAIN.
		big, berr := make([]u8, 512 * 1024, alloc)
		testing.expect_value(t, berr, nil)
		defer delete(big, alloc)
		for i in 0 ..< len(big) - 1 {
			big[i] = 'a'
		}
		big[len(big) - 1] = '\n'

		t0 := time.tick_now()
		wrote := warm_worker_write_line(&w, string(big), 150)
		elapsed_ms := i64(time.duration_milliseconds(time.tick_since(t0)))

		testing.expect(t, !wrote, "write to wedged worker with full pipe must time out and return false")
		testing.expectf(t, elapsed_ms < 2000, "write must time out promptly near 150ms, took %dms", elapsed_ms)
	}
}

@(test)
test_rt3_warm_worker_write_drains_noisy_stdout_without_deadlock :: proc(t: ^testing.T) {
	when ODIN_OS == .Linux || ODIN_OS == .Darwin {
		alloc := context.allocator

		// Classic bidirectional pipe deadlock scenario:
		// Child writes ~160 KiB of noisy stdout BEFORE reading stdin and echoing protocol reply!
		// Without multiplexed poll(POLLOUT | POLLIN) + stdout draining, both parent and child deadlock!
		script := "python3 -c 'import sys; [sys.stdout.write(\"noise \" + \"x\"*100 + \"\\n\") for _ in range(1600)]; sys.stdout.flush(); line = sys.stdin.readline(); sys.stdout.write(\"__MIMIR_PROTO__:{\\\"len\\\":\" + str(len(line)) + \"}\\n\"); sys.stdout.flush()'"
		w, ok := warm_worker_start(
			Warm_Worker_Options{
				argv = {"/bin/sh", "-c", script},
			},
			alloc,
		)
		testing.expect(t, ok)
		if !ok {
			return
		}
		defer {
			warm_worker_kill_pgid(&w, 50)
			warm_worker_close(&w)
		}

		// Write 256 KiB line (> pipe buffer) while child is simultaneously flooding stdout!
		big, berr := make([]u8, 256 * 1024, alloc)
		testing.expect_value(t, berr, nil)
		defer delete(big, alloc)
		for i in 0 ..< len(big) - 1 {
			big[i] = 'b'
		}
		big[len(big) - 1] = '\n'

		wrote := warm_worker_write_line(&w, string(big), 5000)
		testing.expect(t, wrote, "multiplexed write must drain noisy stdout and complete without deadlock")

		payload, status := warm_worker_read_proto_line(&w, 5000, alloc)
		defer delete(payload, alloc)
		testing.expect_value(t, status, Warm_Read_Status.Ok)
		testing.expect(t, strings.contains(payload, "262144"))
	}
}
