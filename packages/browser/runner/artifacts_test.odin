package browser_runner

import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"

@(private = "file")
_Parallel_Run_Dir_Arg :: struct {
	ws_root: string,
	cache:   string,
	barrier: ^sync.Barrier,
	alloc:   mem.Allocator,
	run_id:  string,
	run_dir: string,
	err:     Runner_Error,
}

@(private = "file")
_parallel_run_dir_worker :: proc(t: ^thread.Thread) {
	arg := (^_Parallel_Run_Dir_Arg)(t.data)
	defer free_all(context.temp_allocator)
	sync.barrier_wait(arg.barrier)
	id, dir, err := create_run_dir(arg.ws_root, "", 20, arg.alloc, arg.cache)
	arg.run_id = id
	arg.run_dir = dir
	arg.err = err
}

@(private = "file")
_make_symlink :: proc(target: string, link_path: string, alloc: mem.Allocator) -> bool {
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
test_create_run_dir_fresh_cache_parallel_contention :: proc(t: ^testing.T) {
	alloc := context.allocator

	// Repeat 5 fresh-cache rounds with 8 simultaneous threads racing from zero `.mimir/cache`!
	THREADS :: 8
	for round in 0 ..< 5 {
		ws_root, err := os.make_directory_temp("", "mimir-runner-race-*", alloc)
		testing.expect_value(t, err, nil)
		if err != nil {
			return
		}
		defer {
			_ = os.remove_all(ws_root)
			delete(ws_root, alloc)
		}

		barrier: sync.Barrier
		sync.barrier_init(&barrier, THREADS)

		args: [THREADS]_Parallel_Run_Dir_Arg
		threads: [THREADS]^thread.Thread
		for i in 0 ..< THREADS {
			args[i] = _Parallel_Run_Dir_Arg{
				ws_root = ws_root,
				cache   = ".mimir/cache",
				barrier = &barrier,
				alloc   = alloc,
			}
			threads[i] = thread.create(_parallel_run_dir_worker)
			threads[i].data = &args[i]
			thread.start(threads[i])
		}
		for i in 0 ..< THREADS {
			thread.join(threads[i])
			thread.destroy(threads[i])
		}

		seen_ids, serr := make(map[string]struct{}, THREADS * 2, alloc)
		testing.expect_value(t, serr, mem.Allocator_Error.None)
		defer delete(seen_ids)

		for i in 0 ..< THREADS {
			testing.expectf(
				t,
				args[i].err == .None,
				"round %d worker %d failed with %v",
				round,
				i,
				args[i].err,
			)
			testing.expect(t, len(args[i].run_id) > 0, "run_id must be non-empty")
			testing.expect(t, os.is_directory(args[i].run_dir), "run_dir must exist on disk")
			_, dup := seen_ids[args[i].run_id]
			testing.expect(t, !dup, "concurrent run_ids must be unique")
			seen_ids[args[i].run_id] = {}
		}

		gi_path, jerr := filepath.join({ws_root, ".mimir", "cache", ".gitignore"}, alloc)
		testing.expect_value(t, jerr, mem.Allocator_Error.None)
		defer delete(gi_path, alloc)
		gi_bytes, rerr := os.read_entire_file(gi_path, alloc)
		testing.expect_value(t, rerr, nil)
		if rerr == nil {
			defer delete(gi_bytes, alloc)
			testing.expect_value(t, string(gi_bytes), "*\n")
		}

		for i in 0 ..< THREADS {
			delete(args[i].run_id, alloc)
			delete(args[i].run_dir, alloc)
		}
	}
}

@(test)
test_create_run_dir_symlink_escape_fails_closed :: proc(t: ^testing.T) {
	alloc := context.allocator

	ws_root, e1 := os.make_directory_temp("", "mimir-runner-sym-ws-*", alloc)
	testing.expect_value(t, e1, nil)
	defer {
		_ = os.remove_all(ws_root)
		delete(ws_root, alloc)
	}

	outside, e2 := os.make_directory_temp("", "mimir-runner-sym-out-*", alloc)
	testing.expect_value(t, e2, nil)
	defer {
		_ = os.remove_all(outside)
		delete(outside, alloc)
	}

	// 1. Direct cache_dir symlink pointing outside workspace -> .Path_Escape, nothing written outside!
	esc_link, _ := filepath.join({ws_root, ".esc-cache"}, alloc)
	defer delete(esc_link, alloc)
	testing.expect(t, _make_symlink(outside, esc_link, alloc))

	rid1, rdir1, err1 := create_run_dir(ws_root, "", 5, alloc, ".esc-cache")
	defer delete(rid1, alloc)
	defer delete(rdir1, alloc)
	testing.expect_value(t, err1, Runner_Error.Path_Escape)

	outside_gi, _ := filepath.join({outside, ".gitignore"}, alloc)
	defer delete(outside_gi, alloc)
	testing.expect(t, !os.exists(outside_gi), "symlink escape must NEVER write outside/.gitignore")

	// 2. Dangling symlink pointing to nonexistent outside dir -> .Path_Escape!
	dangling_target := fmt.aprintf("%s/never-create-me", outside, allocator = alloc)
	defer delete(dangling_target, alloc)
	dang_link, _ := filepath.join({ws_root, ".dangling-cache"}, alloc)
	defer delete(dang_link, alloc)
	testing.expect(t, _make_symlink(dangling_target, dang_link, alloc))

	rid2, rdir2, err2 := create_run_dir(ws_root, "", 5, alloc, ".dangling-cache")
	defer delete(rid2, alloc)
	defer delete(rdir2, alloc)
	testing.expect_value(t, err2, Runner_Error.Path_Escape)
	testing.expect(t, !os.exists(dangling_target), "dangling symlink must NEVER create outside target")

	// 3. Intermediate ancestor symlink escaping workspace (`sub/cache` where `sub -> outside`) -> .Path_Escape!
	sub_link, _ := filepath.join({ws_root, "sub"}, alloc)
	defer delete(sub_link, alloc)
	testing.expect(t, _make_symlink(outside, sub_link, alloc))

	rid3, rdir3, err3 := create_run_dir(ws_root, "", 5, alloc, "sub/cache")
	defer delete(rid3, alloc)
	defer delete(rdir3, alloc)
	testing.expect_value(t, err3, Runner_Error.Path_Escape)

	// 4. Symlink pointing back to workspace root itself -> .Path_Escape (must never write <ws>/.gitignore)!
	self_link, _ := filepath.join({ws_root, ".self-cache"}, alloc)
	defer delete(self_link, alloc)
	testing.expect(t, _make_symlink(".", self_link, alloc))

	rid4, rdir4, err4 := create_run_dir(ws_root, "", 5, alloc, ".self-cache")
	defer delete(rid4, alloc)
	defer delete(rdir4, alloc)
	testing.expect_value(t, err4, Runner_Error.Path_Escape)

	ws_gi, _ := filepath.join({ws_root, ".gitignore"}, alloc)
	defer delete(ws_gi, alloc)
	testing.expect(t, !os.exists(ws_gi), "cache symlink to '.' must NEVER write <workspace_root>/.gitignore")
}
