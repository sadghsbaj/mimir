#+build !linux
#+build !darwin
#+build !freebsd
#+build !netbsd
#+build !openbsd
#+vet explicit-allocators
package mimir_workspace

import "base:runtime"
import "core:os"
import "core:time"

@(private = "package", require_results)
_collect_file_stat_other :: proc(
	ctx: ^_Walk_Context,
	abs_path: string,
	follow_symlink: bool,
) -> _File_Stat {
	fi: os.File_Info
	st_err: os.Error
	if follow_symlink {
		fi, st_err = os.stat(abs_path, ctx.scratch_alloc)
	} else {
		fi, st_err = os.lstat(abs_path, ctx.scratch_alloc)
	}
	if st_err != nil {
		if _, is_oom := st_err.(runtime.Allocator_Error); is_oom {
			ctx.oom = true
		}
		return {}
	}
	defer os.file_info_delete(fi, ctx.scratch_alloc)

	mtime_ns := time.time_to_unix_nano(fi.modification_time)
	return _File_Stat{
		size_bytes = fi.size,
		mtime_ns   = mtime_ns,
		ctime_ns   = mtime_ns,
		dev        = fi.device,
		ino        = u64(fi.inode),
		has_stat   = true,
	}
}
