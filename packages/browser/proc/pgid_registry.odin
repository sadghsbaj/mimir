#+vet explicit-allocators
package browser_proc

import "core:sync"

// Fixed-capacity lock-free, async-signal-safe table of active child process group IDs.
// Every slot holds either 0 (empty) or a valid PGID (> 1).
ACTIVE_PGID_CAPACITY :: 64

@(private = "package")
_active_pgids: [ACTIVE_PGID_CAPACITY]i32

// Register an active child process group ID so SIGINT/SIGTERM cleanup can kill the
// entire subprocess tree without leaving orphaned grandchildren.
// Returns true if registered (or already present); false if pgid <= 1 or table is full.
register_active_pgid :: proc(pgid: i32) -> bool {
	if pgid <= 1 {
		return false
	}
	// Fast path: avoid duplicate registration of the same PGID.
	for i in 0 ..< ACTIVE_PGID_CAPACITY {
		if sync.atomic_load_explicit(&_active_pgids[i], .Acquire) == pgid {
			return true
		}
	}
	for i in 0 ..< ACTIVE_PGID_CAPACITY {
		_, ok := sync.atomic_compare_exchange_strong_explicit(
			&_active_pgids[i],
			0,
			pgid,
			.Acq_Rel,
			.Acquire,
		)
		if ok {
			return true
		}
	}
	return false
}

// Unregister a child process group ID after its leader has been reaped.
// Safe to call redundantly or with pgid <= 1.
unregister_active_pgid :: proc(pgid: i32) {
	if pgid <= 1 {
		return
	}
	for i in 0 ..< ACTIVE_PGID_CAPACITY {
		if sync.atomic_load_explicit(&_active_pgids[i], .Acquire) == pgid {
			_, _ = sync.atomic_compare_exchange_strong_explicit(
				&_active_pgids[i],
				pgid,
				0,
				.Acq_Rel,
				.Acquire,
			)
		}
	}
}

// Return the number of currently registered active child PGIDs (primarily for tests).
@(require_results)
active_pgid_count :: proc() -> int {
	count := 0
	for i in 0 ..< ACTIVE_PGID_CAPACITY {
		if sync.atomic_load_explicit(&_active_pgids[i], .Acquire) > 1 {
			count += 1
		}
	}
	return count
}

// Return true if `pgid` is currently registered in the active PGID table.
@(require_results)
active_pgid_contains :: proc(pgid: i32) -> bool {
	if pgid <= 1 {
		return false
	}
	for i in 0 ..< ACTIVE_PGID_CAPACITY {
		if sync.atomic_load_explicit(&_active_pgids[i], .Acquire) == pgid {
			return true
		}
	}
	return false
}
