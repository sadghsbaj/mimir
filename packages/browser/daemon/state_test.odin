package browser_daemon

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
_Parallel_GI_Arg :: struct {
	ws_root:    string,
	cache_root: string,
	barrier:    ^sync.Barrier,
	alloc:      mem.Allocator,
}

@(private = "file")
_parallel_gi_worker :: proc(t: ^thread.Thread) {
	arg := (^_Parallel_GI_Arg)(t.data)
	defer free_all(context.temp_allocator)
	sync.barrier_wait(arg.barrier)
	ensure_cache_root_gitignore(arg.cache_root, arg.alloc, arg.ws_root)
}

@(private = "file")
_state_make_symlink :: proc(target: string, link_path: string, alloc: mem.Allocator) -> bool {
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
test_daemon_state_fresh_cache_parallel_gitignore_and_symlink_confinement :: proc(t: ^testing.T) {
	alloc := context.allocator

	ws_root, e1 := os.make_directory_temp("", "mimir-daemon-state-ws-*", alloc)
	testing.expect_value(t, e1, nil)
	defer {
		_ = os.remove_all(ws_root)
		delete(ws_root, alloc)
	}

	outside, e2 := os.make_directory_temp("", "mimir-daemon-state-out-*", alloc)
	testing.expect_value(t, e2, nil)
	defer {
		_ = os.remove_all(outside)
		delete(outside, alloc)
	}

	// 1. 8 threads simultaneously creating fresh `<ws>/.mimir/cache/.gitignore` -> zero race errors, exact "*\n".
	cache_root, jerr := filepath.join({ws_root, ".mimir", "cache"}, alloc)
	testing.expect_value(t, jerr, mem.Allocator_Error.None)
	defer delete(cache_root, alloc)

	THREADS :: 8
	barrier: sync.Barrier
	sync.barrier_init(&barrier, THREADS)
	args: [THREADS]_Parallel_GI_Arg
	threads: [THREADS]^thread.Thread
	for i in 0 ..< THREADS {
		args[i] = _Parallel_GI_Arg{
			ws_root    = ws_root,
			cache_root = cache_root,
			barrier    = &barrier,
			alloc      = alloc,
		}
		threads[i] = thread.create(_parallel_gi_worker)
		threads[i].data = &args[i]
		thread.start(threads[i])
	}
	for i in 0 ..< THREADS {
		thread.join(threads[i])
		thread.destroy(threads[i])
	}

	gi_path, _ := filepath.join({cache_root, ".gitignore"}, alloc)
	defer delete(gi_path, alloc)
	gi_bytes, rerr := os.read_entire_file(gi_path, alloc)
	testing.expect_value(t, rerr, nil)
	if rerr == nil {
		defer delete(gi_bytes, alloc)
		testing.expect_value(t, string(gi_bytes), "*\n")
	}

	// 2. Symlink escape in `resolve_browser_cache_dirs` and `ensure_cache_root_gitignore` fails closed!
	esc_link, _ := filepath.join({ws_root, ".esc-cache"}, alloc)
	defer delete(esc_link, alloc)
	testing.expect(t, _state_make_symlink(outside, esc_link, alloc))

	c1, b1, err1 := resolve_browser_cache_dirs(ws_root, ".esc-cache", alloc)
	defer delete(c1, alloc)
	defer delete(b1, alloc)
	testing.expect_value(t, err1, Daemon_Error.Invalid_Argument)

	ensure_cache_root_gitignore(esc_link, alloc, ws_root)
	ensure_cache_root_gitignore(esc_link, alloc)
	outside_gi, _ := filepath.join({outside, ".gitignore"}, alloc)
	defer delete(outside_gi, alloc)
	testing.expect(t, !os.exists(outside_gi), "symlink escape must NEVER write outside/.gitignore")

	// 3. Dangling symlink fails closed!
	dang_target := fmt.aprintf("%s/dangling-target", outside, allocator = alloc)
	defer delete(dang_target, alloc)
	dang_link, _ := filepath.join({ws_root, ".dang-cache"}, alloc)
	defer delete(dang_link, alloc)
	testing.expect(t, _state_make_symlink(dang_target, dang_link, alloc))

	c2, b2, err2 := resolve_browser_cache_dirs(ws_root, ".dang-cache", alloc)
	defer delete(c2, alloc)
	defer delete(b2, alloc)
	testing.expect_value(t, err2, Daemon_Error.Invalid_Argument)
	ensure_cache_root_gitignore(dang_link, alloc, ws_root)
	testing.expect(t, !os.exists(dang_target))

	// 4. Symlink to `.` (workspace root itself) fails closed!
	self_link, _ := filepath.join({ws_root, ".self-cache"}, alloc)
	defer delete(self_link, alloc)
	testing.expect(t, _state_make_symlink(".", self_link, alloc))

	c3, b3, err3 := resolve_browser_cache_dirs(ws_root, ".self-cache", alloc)
	defer delete(c3, alloc)
	defer delete(b3, alloc)
	testing.expect_value(t, err3, Daemon_Error.Invalid_Argument)
}
