package mimir_map

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"

@(private = "file")
_Map_Parallel_Cache_Arg :: struct {
	ws_root:   string,
	cache_dir: string,
	map_dir:   string,
	barrier:   ^sync.Barrier,
	alloc:     mem.Allocator,
	ok:        bool,
}

@(private = "file")
_map_parallel_cache_worker :: proc(t: ^thread.Thread) {
	arg := (^_Map_Parallel_Cache_Arg)(t.data)
	defer free_all(context.temp_allocator)
	sync.barrier_wait(arg.barrier)
	arg.ok = ensure_map_cache_dirs(arg.cache_dir, arg.map_dir, arg.alloc, arg.ws_root)
}

@(private = "file")
_map_make_symlink :: proc(target: string, link_path: string, alloc: mem.Allocator) -> bool {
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
test_map_schema_parallel_fresh_cache_and_symlink_confinement :: proc(t: ^testing.T) {
	alloc := context.allocator

	ws_root, e1 := os.make_directory_temp("", "mimir-map-schema-ws-*", alloc)
	testing.expect_value(t, e1, nil)
	defer {
		_ = os.remove_all(ws_root)
		delete(ws_root, alloc)
	}

	outside, e2 := os.make_directory_temp("", "mimir-map-schema-out-*", alloc)
	testing.expect_value(t, e2, nil)
	defer {
		_ = os.remove_all(outside)
		delete(outside, alloc)
	}

	// 1. 8 threads racing on brand-new `<ws>/.mimir/cache` + `<ws>/.mimir/cache/map`.
	cache_dir, _ := _join_path_alloc(ws_root, ".mimir/cache", alloc)
	defer delete(cache_dir, alloc)
	map_dir, _ := _join_path_alloc(cache_dir, "map", alloc)
	defer delete(map_dir, alloc)

	THREADS :: 8
	barrier: sync.Barrier
	sync.barrier_init(&barrier, THREADS)
	args: [THREADS]_Map_Parallel_Cache_Arg
	threads: [THREADS]^thread.Thread
	for i in 0 ..< THREADS {
		args[i] = _Map_Parallel_Cache_Arg{
			ws_root   = ws_root,
			cache_dir = cache_dir,
			map_dir   = map_dir,
			barrier   = &barrier,
			alloc     = alloc,
		}
		threads[i] = thread.create(_map_parallel_cache_worker)
		threads[i].data = &args[i]
		thread.start(threads[i])
	}
	for i in 0 ..< THREADS {
		thread.join(threads[i])
		thread.destroy(threads[i])
		testing.expectf(t, args[i].ok, "worker %d ensure_map_cache_dirs failed", i)
	}

	gi_path, _ := _join_path_alloc(cache_dir, ".gitignore", alloc)
	defer delete(gi_path, alloc)
	gi_bytes, rerr := os.read_entire_file(gi_path, alloc)
	testing.expect_value(t, rerr, nil)
	if rerr == nil {
		defer delete(gi_bytes, alloc)
		testing.expect_value(t, string(gi_bytes), "*\n")
	}

	// 2. Symlink escape fails closed (both with explicit project_root and without).
	esc_link, _ := _join_path_alloc(ws_root, ".esc-cache", alloc)
	defer delete(esc_link, alloc)
	testing.expect(t, _map_make_symlink(outside, esc_link, alloc))
	esc_map, _ := _join_path_alloc(esc_link, "map", alloc)
	defer delete(esc_map, alloc)

	testing.expect(t, !ensure_map_cache_dirs(esc_link, esc_map, alloc, ws_root))
	testing.expect(t, !ensure_map_cache_dirs(esc_link, esc_map, alloc))

	outside_gi, _ := _join_path_alloc(outside, ".gitignore", alloc)
	defer delete(outside_gi, alloc)
	testing.expect(t, !os.exists(outside_gi), "symlink escape must NEVER write outside/.gitignore")

	// 3. Dangling symlink fails closed.
	dang_target := fmt.aprintf("%s/no-create", outside, allocator = alloc)
	defer delete(dang_target, alloc)
	dang_link, _ := _join_path_alloc(ws_root, ".dang-cache", alloc)
	defer delete(dang_link, alloc)
	testing.expect(t, _map_make_symlink(dang_target, dang_link, alloc))
	testing.expect(t, !ensure_cache_dir_and_gitignore(dang_link, alloc, ws_root))
	testing.expect(t, !os.exists(dang_target))
}
