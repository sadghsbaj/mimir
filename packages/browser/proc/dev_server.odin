#+vet explicit-allocators
package browser_proc

import "core:mem"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import bws "mimir_browser:ws"

@(require_results)
build_ready_url :: proc(base_url: string, ready_path: string, allocator: mem.Allocator) -> (string, Proc_Error) {
	base := strings.trim_right(strings.trim_space(base_url), "/")
	if len(base) == 0 {
		return "", .Invalid_Args
	}
	rp := strings.trim_space(ready_path)
	if len(rp) == 0 {
		rp = "/"
	}
	if rp[0] != '/' {
		joined, err := strings.concatenate({base, "/", rp}, allocator)
		if err != .None {
			return "", .Alloc_Failed
		}
		return joined, .None
	}
	joined, err := strings.concatenate({base, rp}, allocator)
	if err != .None {
		return "", .Alloc_Failed
	}
	return joined, .None
}

// Probe loopback HTTP GET `url + ready_path`.
// Accepts HTTP 200..399 ONLY (explicitly rejects 500 Vite cold-boot errors, 404, etc.).
// Dual-stack: `bws.http_get` probes both 127.0.0.1 and [::1] for `localhost`.
@(require_results)
probe_dev_server_ready :: proc(
	base_url: string,
	ready_path: string,
	timeout_ms: int,
	allocator: mem.Allocator,
) -> (ready: bool, status_code: int) {
	full_url, err := build_ready_url(base_url, ready_path, allocator)
	if err != .None {
		return false, 0
	}
	defer delete(full_url, allocator)

	resp, herr := bws.http_get(full_url, timeout_ms, allocator)
	if herr != .None {
		return false, 0
	}
	defer bws.http_response_destroy(&resp)

	return resp.status_code >= 200 && resp.status_code <= 399, resp.status_code
}

// Start or reuse a dev server for E2E runs.
// Spawns `opts.start_command` directly via execve (argv-only, NO /bin/sh -c) on the caller's thread.
// Returns captured stderr tail in `detail_err` on `.Premature_Exit` or `.Dev_Server_Not_Ready`.
@(require_results)
dev_server_start :: proc(
	opts: Dev_Server_Options,
	allocator: mem.Allocator,
) -> (ds_out: ^Dev_Server, detail_err: string, err: Proc_Error) {
	ready_url, rerr := build_ready_url(opts.url, opts.ready_path, allocator)
	if rerr != .None {
		return nil, "", rerr
	}

	// 1. Reuse existing server if configured and already returning HTTP 200..399.
	if opts.reuse_existing {
		if ok, _ := probe_dev_server_ready(opts.url, opts.ready_path, 1000, allocator); ok {
			ds, derr := new(Dev_Server, allocator)
			if derr != .None {
				delete(ready_url, allocator)
				return nil, "", .Alloc_Failed
			}
			url_copy, uerr := strings.clone(opts.url, allocator)
			if uerr != .None {
				delete(ready_url, allocator)
				free(ds, allocator)
				return nil, "", .Alloc_Failed
			}
			ds^ = Dev_Server{
				url       = url_copy,
				ready_url = ready_url,
				reused    = true,
				started   = false,
				allocator = allocator,
			}
			return ds, "", .None
		}
	}

	if len(opts.start_command) == 0 || len(opts.start_command[0]) == 0 {
		delete(ready_url, allocator)
		return nil, "", .Invalid_Args
	}

	resolved_exe, found := find_in_path(opts.start_command[0], allocator)
	if !found {
		delete(ready_url, allocator)
		return nil, "", .Exec_Failed
	}
	defer delete(resolved_exe, allocator)

	argv, aerr := make([]string, len(opts.start_command), allocator)
	if aerr != .None {
		delete(ready_url, allocator)
		return nil, "", .Alloc_Failed
	}
	defer delete(argv, allocator)
	argv[0] = resolved_exe
	for i in 1 ..< len(opts.start_command) {
		argv[i] = opts.start_command[i]
	}

	child, serr := spawn_process(
		Spawn_Options{
			argv                 = argv,
			cwd                  = opts.cwd,
			env                  = opts.env,
			merge_stdout_to_null = true,
			capture_stderr       = true,
			new_process_group    = true,
			pdeathsig_kill       = true,
		},
		allocator,
	)
	if serr != .None {
		delete(ready_url, allocator)
		return nil, "", serr
	}

	ring, ring_err := new(Stderr_Ring, allocator)
	if ring_err != .None {
		terminate_child_pgid(&child, 2000, allocator)
		close_fd(child.stderr_fd)
		delete(ready_url, allocator)
		return nil, "", .Alloc_Failed
	}

	url_copy, uerr := strings.clone(opts.url, allocator)
	if uerr != .None {
		free(ring, allocator)
		terminate_child_pgid(&child, 2000, allocator)
		close_fd(child.stderr_fd)
		delete(ready_url, allocator)
		return nil, "", .Alloc_Failed
	}

	ds, derr := new(Dev_Server, allocator)
	if derr != .None {
		delete(url_copy, allocator)
		free(ring, allocator)
		terminate_child_pgid(&child, 2000, allocator)
		close_fd(child.stderr_fd)
		delete(ready_url, allocator)
		return nil, "", .Alloc_Failed
	}

	ds^ = Dev_Server{
		child       = child,
		url         = url_copy,
		ready_url   = ready_url,
		stderr_ring = ring,
		reused      = false,
		started     = true,
		allocator   = allocator,
	}
	ds.drain_thread = start_stderr_drain(
		ds.child.stderr_fd,
		ds.stderr_ring,
		&ds.stop_drain,
		allocator,
	)

	timeout_ms := opts.startup_timeout_ms if opts.startup_timeout_ms > 0 else 30_000
	poll_ms := opts.poll_interval_ms if opts.poll_interval_ms > 0 else 150
	deadline := time.Tick{
		_nsec = time.tick_now()._nsec + i64(timeout_ms) * i64(time.Millisecond),
	}

	for {
		// Check premature exit BEFORE probing.
		if try_wait(&ds.child) {
			time.sleep(20 * time.Millisecond)
			snap := stderr_ring_snapshot(ds.stderr_ring, allocator)
			dev_server_stop(ds)
			return nil, snap, .Premature_Exit
		}
		now := time.tick_now()
		if now._nsec >= deadline._nsec {
			snap := stderr_ring_snapshot(ds.stderr_ring, allocator)
			dev_server_stop(ds)
			return nil, snap, .Dev_Server_Not_Ready
		}
		rem_ms := int(time.tick_diff(now, deadline) / time.Millisecond)
		if rem_ms <= 0 {
			rem_ms = 1
		}
		probe_timeout := min(rem_ms, 3000)
		if ok, _ := probe_dev_server_ready(opts.url, opts.ready_path, probe_timeout, allocator); ok {
			return ds, "", .None
		}
		// Check premature exit AFTER probing as well.
		if try_wait(&ds.child) {
			time.sleep(20 * time.Millisecond)
			snap := stderr_ring_snapshot(ds.stderr_ring, allocator)
			dev_server_stop(ds)
			return nil, snap, .Premature_Exit
		}
		if time.tick_now()._nsec >= deadline._nsec {
			snap := stderr_ring_snapshot(ds.stderr_ring, allocator)
			dev_server_stop(ds)
			return nil, snap, .Dev_Server_Not_Ready
		}
		time.sleep(time.Duration(poll_ms) * time.Millisecond)
	}
}

// Tear down a dev server started by us (never touches reused servers):
// SIGTERM to -pgid (2s) -> SIGKILL to -pgid -> reap -> join drain thread.
dev_server_stop :: proc(ds: ^Dev_Server) {
	if ds == nil {
		return
	}
	if !ds.reused && ds.started {
		terminate_child_pgid(&ds.child, 2000, ds.allocator)
	}
	sync.atomic_store_explicit(&ds.stop_drain, true, .Release)
	if ds.drain_thread != nil {
		thread.join(ds.drain_thread)
		thread.destroy(ds.drain_thread)
		ds.drain_thread = nil
	}
	if ds.child.stderr_fd >= 0 {
		close_fd(ds.child.stderr_fd)
		ds.child.stderr_fd = -1
	}

	alloc := ds.allocator
	if len(ds.url) > 0 {
		delete(ds.url, alloc)
	}
	if len(ds.ready_url) > 0 {
		delete(ds.ready_url, alloc)
	}
	if ds.stderr_ring != nil {
		free(ds.stderr_ring, alloc)
	}
	free(ds, alloc)
}
