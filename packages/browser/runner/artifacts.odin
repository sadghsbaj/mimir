#+vet explicit-allocators
package browser_runner

import "core:c"
import "core:crypto"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sys/posix"
import "core:time"
import driver "mimir_browser:driver"

DEFAULT_MAX_RUNS :: 20

// Concurrent-safe `mkdir -p`: retries on `.Exist` when sibling processes race on
// intermediate segments (on Linux, Odin's `os.make_directory_all` aborts on `EEXIST`
// for an intermediate `mkdirat` before creating leaf components).
@(private = "file", require_results)
_mkdir_all_concurrent :: proc(dir: string, perm: os.Permissions) -> bool {
	if len(dir) == 0 {
		return false
	}
	if os.is_directory(dir) {
		return true
	}
	if os.exists(dir) {
		return false
	}
	attempts := 8
	for i in 0 ..< len(dir) {
		if dir[i] == '/' || dir[i] == '\\' {
			attempts += 1
		}
	}
	for _ in 0 ..< attempts {
		err := os.make_directory_all(dir, perm)
		if err == nil || os.is_directory(dir) {
			return true
		}
		if err != .Exist {
			return false
		}
		if os.exists(dir) && !os.is_directory(dir) {
			return false
		}
	}
	return os.is_directory(dir)
}

@(private = "file", require_results)
_ensure_gitignore_atomic :: proc(dir: string, allocator: mem.Allocator) -> bool {
	if len(dir) == 0 {
		return false
	}
	if !_mkdir_all_concurrent(dir, os.perm(0o755)) {
		return false
	}
	gi_path, jerr := filepath.join({dir, ".gitignore"}, allocator)
	if jerr != .None {
		return false
	}
	defer delete(gi_path, allocator)

	if os.exists(gi_path) {
		return true
	}

	payload := transmute([]u8)string("*\n")
	pid := os.get_pid()
	for _ in 0 ..< 8 {
		rnd: [8]u8
		crypto.rand_bytes(rnd[:])
		tag := u64(rnd[0]) | (u64(rnd[1]) << 8) | (u64(rnd[2]) << 16) | (u64(rnd[3]) << 24) |
			(u64(rnd[4]) << 32) | (u64(rnd[5]) << 40) | (u64(rnd[6]) << 48) | (u64(rnd[7]) << 56)

		tmp_path := fmt.aprintf("%s.tmp.%d.%016x", gi_path, pid, tag, allocator = allocator)
		tmp_c, tcerr := strings.clone_to_cstring(tmp_path, allocator)
		if tcerr != .None {
			delete(tmp_path, allocator)
			return false
		}

		fd := posix.open(
			tmp_c,
			{.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC},
			{.IRUSR, .IWUSR, .IRGRP, .IROTH},
		)
		if fd < 0 {
			eno := posix.errno()
			delete(tmp_c, allocator)
			delete(tmp_path, allocator)
			if eno == .EEXIST {
				continue
			}
			return os.exists(gi_path)
		}

		off := 0
		write_ok := true
		for off < len(payload) {
			rem := len(payload) - off
			n := posix.write(fd, &payload[off], c.size_t(rem))
			if n < 0 {
				if posix.errno() == .EINTR {
					continue
				}
				write_ok = false
				break
			}
			if n == 0 {
				write_ok = false
				break
			}
			off += int(n)
		}
		close_ok := posix.close(fd) == .OK
		if !write_ok || !close_ok {
			_ = posix.unlink(tmp_c)
			delete(tmp_c, allocator)
			delete(tmp_path, allocator)
			return os.exists(gi_path)
		}

		if rerr := os.rename(tmp_path, gi_path); rerr != nil {
			_ = posix.unlink(tmp_c)
			delete(tmp_c, allocator)
			delete(tmp_path, allocator)
			return os.exists(gi_path)
		}
		delete(tmp_c, allocator)
		delete(tmp_path, allocator)
		return true
	}
	return os.exists(gi_path)
}

@(private = "file", require_results)
_resolve_realpath_if_exists :: proc(p: string, allocator: mem.Allocator) -> (string, bool) {
	pc, err := strings.clone_to_cstring(p, allocator)
	if err != .None {
		return "", false
	}
	defer delete(pc, allocator)
	buf: [4096]u8
	res := posix.realpath(pc, &buf[0])
	if res == nil {
		return "", false
	}
	cloned, cerr := strings.clone(string(res), allocator)
	return cloned, cerr == .None
}

@(private = "file", require_results)
_confine_strict_child :: proc(
	root: string,
	candidate: string,
	allocator: mem.Allocator,
) -> (string, Runner_Error) {
	confined, cerr := driver.confine_path_to_workspace(root, candidate, allocator)
	if cerr == .Path_Escape {
		return "", .Path_Escape
	}
	if cerr != .None {
		return "", .IO_Error
	}

	// Refuse `confined == canonical(root)` so we never write `<project_root>/.gitignore`.
	lex_root, lerr := filepath.clean(root, allocator)
	if lerr != .None {
		delete(confined, allocator)
		return "", .Alloc_Failed
	}
	defer delete(lex_root, allocator)

	canon_root := lex_root
	owns_canon := false
	if rp, ok := _resolve_realpath_if_exists(lex_root, allocator); ok {
		canon_root = rp
		owns_canon = true
	}
	defer if owns_canon {
		delete(canon_root, allocator)
	}

	if confined == canon_root || confined == lex_root {
		delete(confined, allocator)
		return "", .Path_Escape
	}
	return confined, .None
}

@(require_results)
create_run_dir :: proc(
	workspace_root: string,
	artifacts_root_override: string,
	max_runs: int,
	allocator: mem.Allocator,
	cache_dir: string = "",
) -> (run_id: string, run_dir: string, err: Runner_Error) {
	e2e_root := ""
	if len(artifacts_root_override) > 0 {
		cl, cerr := strings.clone(artifacts_root_override, allocator)
		if cerr != .None {
			return "", "", .Alloc_Failed
		}
		e2e_root = cl
		if !_ensure_gitignore_atomic(e2e_root, allocator) {
			delete(e2e_root, allocator)
			return "", "", .IO_Error
		}
	} else {
		base := workspace_root
		owns_base := false
		if len(base) == 0 {
			cwd, cerr := os.get_working_directory(allocator)
			if cerr != nil {
				return "", "", .IO_Error
			}
			base = cwd
			owns_base = true
		}
		defer if owns_base {
			delete(base, allocator)
		}

		raw_cache := cache_dir if len(cache_dir) > 0 else ".mimir/cache"
		cache_root, cerr := _confine_strict_child(base, raw_cache, allocator)
		if cerr != .None {
			return "", "", cerr
		}
		defer delete(cache_root, allocator)

		if !_ensure_gitignore_atomic(cache_root, allocator) {
			return "", "", .IO_Error
		}

		confined_e2e, eerr := _confine_strict_child(cache_root, "e2e", allocator)
		if eerr != .None {
			return "", "", eerr
		}
		e2e_root = confined_e2e
	}
	defer delete(e2e_root, allocator)

	runs_root, rerr := _confine_strict_child(e2e_root, "runs", allocator)
	if rerr != .None {
		return "", "", rerr
	}
	defer delete(runs_root, allocator)

	if !_mkdir_all_concurrent(runs_root, os.perm(0o755)) {
		return "", "", .IO_Error
	}

	id := ""
	dir := ""
	created := false
	for _ in 0 ..< 16 {
		now_ms := time.to_unix_nanoseconds(time.now()) / 1_000_000
		rnd: [4]u8
		crypto.rand_bytes(rnd[:])
		rnd_hex := u32(rnd[0]) | (u32(rnd[1]) << 8) | (u32(rnd[2]) << 16) | (u32(rnd[3]) << 24)

		cand_id := fmt.aprintf("%013d-%d-%08x", now_ms, os.get_pid(), rnd_hex, allocator = allocator)
		cand_dir, djerr := filepath.join({runs_root, cand_id}, allocator)
		if djerr != .None {
			delete(cand_id, allocator)
			return "", "", .Alloc_Failed
		}
		cand_c, ccerr := strings.clone_to_cstring(cand_dir, allocator)
		if ccerr != .None {
			delete(cand_id, allocator)
			delete(cand_dir, allocator)
			return "", "", .Alloc_Failed
		}

		mk_res := posix.mkdir(cand_c, {.IRUSR, .IWUSR, .IXUSR, .IRGRP, .IXGRP, .IROTH, .IXOTH})
		eno := posix.errno()
		delete(cand_c, allocator)
		if mk_res == .OK {
			id = cand_id
			dir = cand_dir
			created = true
			break
		}
		delete(cand_id, allocator)
		delete(cand_dir, allocator)
		if eno == .EEXIST {
			continue
		}
		if eno == .ENOENT {
			_ = _mkdir_all_concurrent(runs_root, os.perm(0o755))
			continue
		}
		return "", "", .IO_Error
	}
	if !created {
		return "", "", .IO_Error
	}

	// B-P0-8: Pass `exclude_name = id` so pruning NEVER deletes the active run directory!
	cap_runs := max_runs if max_runs > 0 else DEFAULT_MAX_RUNS
	_ = prune_old_runs(runs_root, cap_runs, allocator, id)
	return id, dir, .None
}

// Resolve an artifact output path strictly confined inside `run_dir` (blocks `..`, symlinks, & absolute escapes).
@(require_results)
resolve_artifact_path :: proc(
	run_dir: string,
	requested: string,
	default_name: string,
	allocator: mem.Allocator,
) -> (string, Runner_Error) {
	rel := strings.trim_space(requested)
	if len(rel) == 0 {
		rel = default_name
	}
	if filepath.is_abs(rel) {
		return "", .Path_Escape
	}
	confined, cerr := driver.confine_path_to_workspace(run_dir, rel, allocator)
	if cerr == .Path_Escape {
		return "", .Path_Escape
	}
	if cerr != .None {
		return "", .IO_Error
	}
	return confined, .None
}

@(private = "file")
is_real_directory_not_symlink :: proc(path: string, allocator: mem.Allocator) -> bool {
	pc, cerr := strings.clone_to_cstring(path, allocator)
	if cerr != .None {
		return false
	}
	defer delete(pc, allocator)
	st: posix.stat_t
	if posix.lstat(pc, &st) != .OK {
		return false
	}
	if posix.S_ISLNK(st.st_mode) {
		return false
	}
	return posix.S_ISDIR(st.st_mode)
}

// Prune oldest run directories in `runs_root` so at most `max_runs` directories remain.
// B-P0-8: Never removes `exclude_name` (active run), never follows symlinks, and verifies containment!
prune_old_runs :: proc(
	runs_root: string,
	max_runs: int,
	allocator: mem.Allocator,
	exclude_name: string = "",
) -> int {
	if max_runs <= 0 || len(runs_root) == 0 || !is_real_directory_not_symlink(runs_root, allocator) {
		return 0
	}
	entries, err := os.read_directory_by_path(runs_root, 0, allocator)
	if err != nil {
		return 0
	}
	defer os.file_info_slice_delete(entries, allocator)

	Dir_Entry :: struct {
		name:     string,
		fullpath: string,
	}
	dirs, merr := make([dynamic]Dir_Entry, 0, len(entries), allocator)
	if merr != .None {
		return 0
	}
	defer delete(dirs)

	total_dirs := 0
	for fi in entries {
		if !is_real_directory_not_symlink(fi.fullpath, allocator) {
			continue
		}
		total_dirs += 1
		if len(exclude_name) > 0 && fi.name == exclude_name {
			continue
		}
		_, _ = append(&dirs, Dir_Entry{name = fi.name, fullpath = fi.fullpath})
	}

	if total_dirs <= max_runs {
		return 0
	}

	// Sort ascending by sortable timestamped run-id name (oldest first).
	slice.sort_by(dirs[:], proc(a, b: Dir_Entry) -> bool {
		return a.name < b.name
	})

	to_remove := min(total_dirs - max_runs, len(dirs))
	removed := 0
	for i in 0 ..< to_remove {
		// Verify canonical containment inside `runs_root` before recursive removal.
		confined, cerr := driver.confine_path_to_workspace(runs_root, dirs[i].name, allocator)
		if cerr != .None {
			continue
		}
		if os.remove_all(confined) == nil {
			removed += 1
		}
		delete(confined, allocator)
	}
	return removed
}
