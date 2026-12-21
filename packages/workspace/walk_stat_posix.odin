#+build darwin, freebsd, netbsd, openbsd
#+vet explicit-allocators
package mimir_workspace

import "base:runtime"
import "core:sys/posix"

@(private = "package", require_results)
_collect_file_stat_other :: proc(
	ctx: ^_Walk_Context,
	abs_path: string,
	follow_symlink: bool,
) -> _File_Stat {
	if len(abs_path) == 0 {
		return {}
	}

	stack_buf: [4096]u8 = ---
	heap_buf: []u8
	cstr: cstring

	if len(abs_path) < len(stack_buf) {
		for i in 0 ..< len(abs_path) {
			if abs_path[i] == 0 {
				return {}
			}
			stack_buf[i] = abs_path[i]
		}
		stack_buf[len(abs_path)] = 0
		cstr = cstring(&stack_buf[0])
	} else {
		for i in 0 ..< len(abs_path) {
			if abs_path[i] == 0 {
				return {}
			}
		}
		alloc_err: runtime.Allocator_Error
		heap_buf, alloc_err = make([]u8, len(abs_path) + 1, ctx.scratch_alloc)
		if alloc_err != .None {
			ctx.oom = true
			return {}
		}
		copy(heap_buf[:len(abs_path)], abs_path)
		heap_buf[len(abs_path)] = 0
		cstr = cstring(&heap_buf[0])
	}
	defer if len(heap_buf) > 0 {
		delete(heap_buf, ctx.scratch_alloc)
	}

	st: posix.stat_t = ---
	rc := posix.stat(cstr, &st) if follow_symlink else posix.lstat(cstr, &st)
	if rc != .OK {
		return {}
	}

	return _File_Stat{
		size_bytes = i64(st.st_size),
		mtime_ns   = i64(st.st_mtim.tv_sec) * 1_000_000_000 + i64(st.st_mtim.tv_nsec),
		ctime_ns   = i64(st.st_ctim.tv_sec) * 1_000_000_000 + i64(st.st_ctim.tv_nsec),
		dev        = u64(st.st_dev),
		ino        = u64(st.st_ino),
		has_stat   = true,
	}
}
