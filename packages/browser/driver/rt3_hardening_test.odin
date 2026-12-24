#+vet explicit-allocators
package browser_driver

import "core:strings"
import "core:testing"

@(test)
test_rt3_screencast_frame_and_byte_caps :: proc(t: ^testing.T) {
	// Normal frame accepted below both caps.
	testing.expect(t, screencast_should_accept_frame(0, 0, 1024))
	testing.expect(t, screencast_should_accept_frame(MAX_SCREENCAST_FRAMES - 1, 0, 1024))
	testing.expect(t, screencast_should_accept_frame(10, i64(MAX_SCREENCAST_TOTAL_BYTES) - 1024, 1024))

	// Frame count boundary rejected cleanly.
	testing.expect(t, !screencast_should_accept_frame(MAX_SCREENCAST_FRAMES, 0, 1024))
	testing.expect(t, !screencast_should_accept_frame(MAX_SCREENCAST_FRAMES + 10, 0, 1024))

	// Aggregate byte boundary rejected cleanly without overflow.
	testing.expect(t, !screencast_should_accept_frame(10, i64(MAX_SCREENCAST_TOTAL_BYTES), 1))
	testing.expect(t, !screencast_should_accept_frame(10, i64(MAX_SCREENCAST_TOTAL_BYTES) - 100, 101))

	// Zero or negative frame sizes rejected.
	testing.expect(t, !screencast_should_accept_frame(0, 0, 0))
	testing.expect(t, !screencast_should_accept_frame(0, 0, -5))
}

@(test)
test_rt3_delayed_mock_bounded_queue_and_deadline_pop :: proc(t: ^testing.T) {
	alloc := context.allocator

	queue, qerr := make([dynamic]Delayed_Mock_Entry, 0, 16, alloc)
	testing.expect_value(t, qerr, nil)
	defer {
		for &e in queue {
			delayed_mock_entry_destroy(&e, alloc)
		}
		delete(queue)
	}

	// Fill up to MAX_DELAYED_MOCK_REQUESTS (256): all accepted.
	for i in 0 ..< MAX_DELAYED_MOCK_REQUESTS {
		sid, _ := strings.clone("sid-1", alloc)
		rid, _ := strings.clone("rid", alloc)
		ok := enqueue_delayed_mock(&queue, Delayed_Mock_Entry{
			session_id    = sid,
			request_id    = rid,
			release_at_ns = i64(1000 + i * 10),
		})
		testing.expect(t, ok)
	}
	testing.expect_value(t, len(queue), MAX_DELAYED_MOCK_REQUESTS)

	// 257th entry MUST be rejected by MAX_DELAYED_MOCK_REQUESTS cap!
	extra_sid, _ := strings.clone("sid-overflow", alloc)
	extra_rid, _ := strings.clone("rid-overflow", alloc)
	overflow_entry := Delayed_Mock_Entry{
		session_id    = extra_sid,
		request_id    = extra_rid,
		release_at_ns = 999999,
	}
	ok_overflow := enqueue_delayed_mock(&queue, overflow_entry)
	testing.expect(t, !ok_overflow)
	delayed_mock_entry_destroy(&overflow_entry, alloc)
	testing.expect_value(t, len(queue), MAX_DELAYED_MOCK_REQUESTS)

	// Pop entries due at t=1025: entries 0 (1000), 1 (1010), 2 (1020) must pop.
	due, derr := make([dynamic]Delayed_Mock_Entry, 0, 8, alloc)
	testing.expect_value(t, derr, nil)
	defer {
		for &d in due {
			delayed_mock_entry_destroy(&d, alloc)
		}
		delete(due)
	}

	popped := pop_due_delayed_mocks(&queue, 1025, &due)
	testing.expect_value(t, popped, 3)
	testing.expect_value(t, len(due), 3)
	testing.expect_value(t, len(queue), MAX_DELAYED_MOCK_REQUESTS - 3)
}
