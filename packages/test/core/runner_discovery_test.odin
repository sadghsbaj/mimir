package test_core

import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"

@(private = "file")
_Parallel_Sandbox_Arg :: struct {
	ws_root:   string,
	cache_dir: string,
	barrier:   ^sync.Barrier,
	alloc:     mem.Allocator,
	sb:        Run_Sandbox,
	ok:        bool,
}

@(private = "file")
_parallel_sandbox_worker :: proc(t: ^thread.Thread) {
	arg := (^_Parallel_Sandbox_Arg)(t.data)
	defer free_all(context.temp_allocator)
	sync.barrier_wait(arg.barrier)
	arg.sb, arg.ok = create_run_sandbox(arg.cache_dir, arg.ws_root, arg.alloc)
}

@(private = "file")
_rd_test_make_symlink :: proc(target: string, link_path: string, alloc: mem.Allocator) -> bool {
	tc, e1 := strings.clone_to_cstring(target, alloc)
	if e1 != .None {
		return false
	}
	defer delete(tc, alloc)
	lc, e2 := strings.clone_to_cstring(link_path, alloc)
	if e2 != .None {
		return false
	}
	defer delete(lc, alloc)
	return posix.symlink(tc, lc) == .OK
}

@(test)
test_create_run_sandbox_parallel_fresh_cache_and_symlink_confinement :: proc(t: ^testing.T) {
	alloc := context.allocator

	ws_root, e1 := os.make_directory_temp("", "mimir-tcore-race-ws-*", alloc)
	testing.expect_value(t, e1, nil)
	defer {
		_ = os.remove_all(ws_root)
		delete(ws_root, alloc)
	}

	outside, e2 := os.make_directory_temp("", "mimir-tcore-race-out-*", alloc)
	testing.expect_value(t, e2, nil)
	defer {
		_ = os.remove_all(outside)
		delete(outside, alloc)
	}

	// 1. 8 threads racing on brand-new `<ws>/.mimir/cache` -> all succeed without falling back to temp!
	cache_dir, _ := _join_path_alloc(ws_root, ".mimir/cache", alloc)
	defer delete(cache_dir, alloc)

	THREADS :: 8
	barrier: sync.Barrier
	sync.barrier_init(&barrier, THREADS)
	args: [THREADS]_Parallel_Sandbox_Arg
	threads: [THREADS]^thread.Thread
	for i in 0 ..< THREADS {
		args[i] = _Parallel_Sandbox_Arg{
			ws_root   = ws_root,
			cache_dir = cache_dir,
			barrier   = &barrier,
			alloc     = alloc,
		}
		threads[i] = thread.create(_parallel_sandbox_worker)
		threads[i].data = &args[i]
		thread.start(threads[i])
	}
	for i in 0 ..< THREADS {
		thread.join(threads[i])
		thread.destroy(threads[i])
	}
	defer {
		for i in 0 ..< THREADS {
			destroy_run_sandbox(&args[i].sb)
		}
	}

	for i in 0 ..< THREADS {
		testing.expectf(t, args[i].ok, "worker %d create_run_sandbox failed", i)
		testing.expect(t, !args[i].sb.used_temp_fallback, "fresh writable cache must not fall back to temp under race")
		testing.expect(t, os.is_directory(args[i].sb.run_dir), "run_dir must exist")
	}

	gi_path, _ := _join_path_alloc(cache_dir, ".gitignore", alloc)
	defer delete(gi_path, alloc)
	gi_bytes, rerr := os.read_entire_file(gi_path, alloc)
	testing.expect_value(t, rerr, nil)
	if rerr == nil {
		defer delete(gi_bytes, alloc)
		testing.expect_value(t, string(gi_bytes), "*\n")
	}

	// 2. Symlinked cache_dir escaping workspace fails closed without writing outside/.gitignore!
	esc_link, _ := _join_path_alloc(ws_root, ".esc-cache", alloc)
	defer delete(esc_link, alloc)
	testing.expect(t, _rd_test_make_symlink(outside, esc_link, alloc))

	sb_esc, ok_esc := create_run_sandbox(esc_link, ws_root, alloc)
	defer destroy_run_sandbox(&sb_esc)
	testing.expect(t, !ok_esc, "symlinked cache_dir escaping workspace must fail closed")

	outside_gi, _ := _join_path_alloc(outside, ".gitignore", alloc)
	defer delete(outside_gi, alloc)
	testing.expect(t, !os.exists(outside_gi), "symlink escape must NEVER write outside/.gitignore")
}
