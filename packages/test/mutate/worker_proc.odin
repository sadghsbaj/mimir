#+vet explicit-allocators
package test_mutate

import "core:mem"
import "core:os"
import "core:strings"
import test_core "mimir_test:core"

WARM_PROTO_PREFIX :: "__MIMIR_PROTO__:"

Warm_Read_Status :: enum u8 {
	Ok = 0,
	Timeout,
	Eof,
	Error,
}

// Persistent PGID-isolated worker subprocess communicating over JSONL stdin/stdout
// with file-redirected stderr and exact per-request poll timeouts.
//
// P0-7: Tracks explicit `stdin_open` / `stdout_open` booleans (and resets closed FDs to -1)
// so calling `warm_worker_close` on a zero-initialized struct or twice NEVER closes FD 0!
Warm_Worker_Proc :: struct {
	pid:         i64,
	pgid:        i64,
	stdin_fd:    i32,
	stdout_fd:   i32,
	stdin_open:  bool,
	stdout_open: bool,
	alive:       bool,
	read_buf:    [dynamic]u8,
	_alloc:      mem.Allocator,
}

Warm_Worker_Options :: struct {
	argv:          []string,
	working_dir:   string,
	env_overrides: []test_core.Env_Var,
	stderr_path:   string,
}

// Spawns a persistent worker process in its own process group (`PGID == child PID`).
@(require_results)
warm_worker_start :: proc(
	opts: Warm_Worker_Options,
	alloc: mem.Allocator,
) -> (
	w: Warm_Worker_Proc,
	ok: bool,
) {
	if len(opts.argv) == 0 || len(opts.argv[0]) == 0 {
		return {}, false
	}
	return _warm_worker_start_platform(opts, alloc)
}

// Writes a single `\n`-terminated line to the worker's stdin pipe using non-blocking
// multiplexed poll(stdin POLLOUT | stdout POLLIN) under `timeout_ms` while draining stdout
// into bounded `w.read_buf` to prevent pipe-buffer deadlocks. Returns false on timeout/error.
@(require_results)
warm_worker_write_line :: proc(w: ^Warm_Worker_Proc, line: string, timeout_ms: i64 = 5_000) -> bool {
	if w == nil || !w.alive || !w.stdin_open || w.stdin_fd < 0 {
		return false
	}
	return _warm_worker_write_all_platform(w, line, timeout_ms)
}

// Drains worker stdout until a complete line starting with `WARM_PROTO_PREFIX` arrives
// (ignoring arbitrary user `console.log` noise to prevent pipe deadlocks), or until
// `timeout_ms` elapses. Caller owns returned `payload` on `.Ok` and must free via `delete`.
@(require_results)
warm_worker_read_proto_line :: proc(
	w: ^Warm_Worker_Proc,
	timeout_ms: i64,
	alloc: mem.Allocator,
) -> (
	payload: string,
	status: Warm_Read_Status,
) {
	if w == nil || !w.alive || !w.stdout_open || w.stdout_fd < 0 {
		return "", .Error
	}
	return _warm_worker_read_proto_platform(w, timeout_ms, alloc)
}

// Immediately terminates the worker's ENTIRE process group (`SIGTERM` -> grace -> `SIGKILL`)
// using a race-free `waitid(WNOWAIT)` protocol before synchronously reaping the leader,
// guaranteeing zero zombies, zero orphan grandchildren, and zero PID-recycling races.
warm_worker_kill_pgid :: proc(w: ^Warm_Worker_Proc, grace_ms: i64 = 150) {
	if w == nil {
		return
	}
	_warm_worker_kill_platform(w, grace_ms)
}

// Closes pipes, waits briefly for graceful exit (sweeping `-pgid` before final reap if needed),
// and releases buffer memory. Safe to call on zero-initialized structs and idempotent on double close.
warm_worker_close :: proc(w: ^Warm_Worker_Proc) {
	if w == nil {
		return
	}
	_warm_worker_close_platform(w)
	delete(w.read_buf)
	w^ = {}
}

// =============================================================================
// Shared Buffer & Environment Helpers
// =============================================================================

WARM_READ_BUF_MAX_BYTES :: 256 * 1024

// Discards complete leading non-protocol lines from `buf` so draining noisy worker stdout
// during `warm_worker_write_line` keeps memory bounded while preserving any protocol line.
@(private = "package")
_trim_non_proto_lines_bounded :: proc(buf: ^[dynamic]u8) {
	pos := 0
	for pos < len(buf^) {
		nl := -1
		for i in pos ..< len(buf^) {
			if buf^[i] == '\n' {
				nl = i
				break
			}
		}
		if nl < 0 {
			tail_len := len(buf^) - pos
			if tail_len > WARM_READ_BUF_MAX_BYTES {
				tail := string(buf^[pos:])
				is_proto := len(tail) >= len(WARM_PROTO_PREFIX) && tail[:len(WARM_PROTO_PREFIX)] == WARM_PROTO_PREFIX
				if !is_proto {
					resize(buf, pos)
				}
			}
			break
		}

		line_end := nl
		if line_end > pos && buf^[line_end - 1] == '\r' {
			line_end -= 1
		}
		line := string(buf^[pos:line_end])
		if len(line) >= len(WARM_PROTO_PREFIX) && line[:len(WARM_PROTO_PREFIX)] == WARM_PROTO_PREFIX {
			// Preserve protocol line for subsequent `warm_worker_read_proto_line`.
			break
		}
		pos = nl + 1
	}

	if pos > 0 {
		rem := len(buf^) - pos
		if rem > 0 {
			copy(buf^[:rem], buf^[pos:])
		}
		resize(buf, rem)
	}
}

// Consumes buffered complete lines from `w.read_buf`, discarding non-protocol lines and
// returning the first line matching `WARM_PROTO_PREFIX` (with prefix and `\r\n` stripped).
@(private = "package", require_results)
_pop_buffered_proto_line :: proc(
	buf: ^[dynamic]u8,
	alloc: mem.Allocator,
) -> (
	payload: string,
	found: bool,
	oom: bool,
) {
	for {
		nl := -1
		for i in 0 ..< len(buf^) {
			if buf^[i] == '\n' {
				nl = i
				break
			}
		}
		if nl < 0 {
			// Guard against pathological unbounded single-line stdout spam without newlines.
			if len(buf^) > 256 * 1024 {
				clear(buf)
			}
			return "", false, false
		}

		line_end := nl
		if line_end > 0 && buf^[line_end - 1] == '\r' {
			line_end -= 1
		}
		line := string(buf^[:line_end])

		has_proto := len(line) >= len(WARM_PROTO_PREFIX) && line[:len(WARM_PROTO_PREFIX)] == WARM_PROTO_PREFIX
		out_str := ""
		if has_proto {
			cloned, cerr := strings.clone(line[len(WARM_PROTO_PREFIX):], alloc)
			if cerr != .None {
				return "", false, true
			}
			out_str = cloned
		}

		// Shift remaining unread bytes to front of buffer.
		rem := len(buf^) - (nl + 1)
		if rem > 0 {
			copy(buf^[:rem], buf^[nl + 1:])
		}
		resize(buf, rem)

		if has_proto {
			return out_str, true, false
		}
	}
}

@(private = "package", require_results)
_resolve_node_executable :: proc(working_dir: string, alloc: mem.Allocator) -> (string, bool) {
	_ = working_dir
	path_env, ok := os.lookup_env("PATH", alloc)
	if !ok || len(path_env) == 0 {
		if ok {
			delete(path_env, alloc)
		}
		return "", false
	}
	defer delete(path_env, alloc)

	dirs, derr := os.split_path_list(path_env, alloc)
	if derr != nil {
		return "", false
	}
	defer {
		for d in dirs {
			delete(d, alloc)
		}
		delete(dirs, alloc)
	}

	for d in dirs {
		if len(d) == 0 {
			continue
		}
		cand, cok := _join_path_alloc(d, "node", alloc)
		if !cok {
			continue
		}
		// P2-6: Verify regular file + X_OK executable permission on POSIX/Linux!
		if _is_executable_file_platform(cand, alloc) {
			return cand, true
		}
		delete(cand, alloc)
	}
	return "", false
}

@(private = "package", require_results)
_build_worker_env :: proc(
	overrides: []test_core.Env_Var,
	alloc: mem.Allocator,
) -> (
	env_list: []string,
	ok: bool,
) {
	items, mk_err := make([dynamic]string, 0, len(overrides) + 32, alloc)
	if mk_err != .None {
		return nil, false
	}
	cleanup := true
	defer if cleanup {
		for s in items {
			delete(s, alloc)
		}
		delete(items)
	}

	parent_env, env_err := os.environ(alloc)
	if env_err != nil {
		return nil, false
	}
	defer {
		for s in parent_env {
			delete(s, alloc)
		}
		delete(parent_env, alloc)
	}

	for entry in parent_env {
		eq := strings.index_byte(entry, '=')
		if eq <= 0 {
			continue
		}
		key := entry[:eq]
		overridden := false
		for ov in overrides {
			if ov.key == key {
				overridden = true
				break
			}
		}
		if overridden {
			continue
		}
		cloned, cerr := strings.clone(entry, alloc)
		if cerr != .None {
			return nil, false
		}
		if _, aerr := append(&items, cloned); aerr != .None {
			delete(cloned, alloc)
			return nil, false
		}
	}

	for ov, idx in overrides {
		if len(ov.key) == 0 {
			continue
		}
		later := false
		for j := idx + 1; j < len(overrides); j += 1 {
			if overrides[j].key == ov.key {
				later = true
				break
			}
		}
		if later {
			continue
		}
		buf, berr := make([]u8, len(ov.key) + 1 + len(ov.value), alloc)
		if berr != .None {
			return nil, false
		}
		copy(buf[:len(ov.key)], ov.key)
		buf[len(ov.key)] = '='
		copy(buf[len(ov.key) + 1:], ov.value)
		if _, aerr := append(&items, string(buf)); aerr != .None {
			delete(buf, alloc)
			return nil, false
		}
	}

	cleanup = false
	return items[:], true
}

@(private = "package")
_free_string_slice :: proc(items: []string, alloc: mem.Allocator) {
	for s in items {
		delete(s, alloc)
	}
	delete(items, alloc)
}
