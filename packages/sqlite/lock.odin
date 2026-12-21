#+vet explicit-allocators
package sqlite

import "core:mem"
import "core:strings"

// Cross-platform process-wide advisory file lock backed by `flock(2)` on Linux
// and macOS (NEVER `fcntl`, whose per-process unlock-on-close semantics break
// multi-handle and multi-thread concurrency).
//
// Invariants (Red-Team B2):
// - Sentinel lockfiles are opened with `O_CREAT | O_RDWR` and NEVER unlinked,
//   preventing inode-replacement races between concurrent processes.
// - Never upgrade a shared lock (`LOCK_SH`) directly to an exclusive lock
//   (`LOCK_EX`); doing so deadlocks if two readers upgrade simultaneously.
//   Always call `lock_unlock(&l)`, then `lock_exclusive(&l)`, and then re-check
//   on-disk state before mutating.
File_Lock :: struct {
	fd:      i32,
	is_open: bool,
}

// Opens or creates a sentinel lockfile (`O_CREAT | O_RDWR | O_CLOEXEC`).
// Never unlinks the sentinel file on close.
lock_open :: proc(path: string, allocator: mem.Allocator) -> (lock: File_Lock, ok: bool) {
	if len(path) == 0 {
		return File_Lock{}, false
	}
	cpath, err := strings.clone_to_cstring(path, allocator)
	if err != nil {
		return File_Lock{}, false
	}
	defer delete(cpath, allocator)

	fd, open_ok := _os_lock_open(cpath)
	if !open_ok {
		return File_Lock{}, false
	}
	return File_Lock{fd = fd, is_open = true}, true
}

// Acquires a blocking shared lock (`LOCK_SH`). Multiple processes/handles may
// hold shared locks concurrently.
lock_shared :: proc(l: ^File_Lock) -> bool {
	if l == nil || !l.is_open {
		return false
	}
	return _os_lock_shared(l.fd)
}

// Acquires a blocking exclusive lock (`LOCK_EX`).
// WARNING: Never call directly while holding `lock_shared`; always `lock_unlock`
// first, acquire `lock_exclusive`, and re-check state.
lock_exclusive :: proc(l: ^File_Lock) -> bool {
	if l == nil || !l.is_open {
		return false
	}
	return _os_lock_exclusive(l.fd)
}

// Attempts to acquire an exclusive lock without blocking (`LOCK_EX | LOCK_NB`).
// Returns `false` if another handle currently holds a shared or exclusive lock.
lock_try_exclusive :: proc(l: ^File_Lock) -> bool {
	if l == nil || !l.is_open {
		return false
	}
	return _os_lock_try_exclusive(l.fd)
}

// Releases any held lock (`LOCK_UN`). Safe to call on a closed/nil lock.
lock_unlock :: proc(l: ^File_Lock) {
	if l == nil || !l.is_open {
		return
	}
	_os_lock_unlock(l.fd)
}

// Closes the underlying file descriptor (automatically releasing any held flock).
// Never unlinks the sentinel lockfile.
lock_close :: proc(l: ^File_Lock) {
	if l == nil || !l.is_open {
		return
	}
	_os_lock_close(l.fd)
	l.fd = -1
	l.is_open = false
}
