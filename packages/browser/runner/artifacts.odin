#+vet explicit-allocators
package browser_runner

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
		e2e_root, _ = strings.clone(artifacts_root_override, allocator)
		driver.ensure_artifacts_gitignore(e2e_root, allocator)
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

		cache_root := ""
		if len(cache_dir) > 0 {
			if filepath.is_abs(cache_dir) {
				cleaned, cl_err := filepath.clean(cache_dir, allocator)
				if cl_err != .None {
					return "", "", .Alloc_Failed
				}
				cache_root = cleaned
			} else {
				joined_c, cj_err := filepath.join({base, cache_dir}, allocator)
				if cj_err != .None {
					return "", "", .Alloc_Failed
				}
				cache_root = joined_c
			}
		} else {
			joined_c, cj_err := filepath.join({base, ".mimir", "cache"}, allocator)
			if cj_err != .None {
				return "", "", .Alloc_Failed
			}
			cache_root = joined_c
		}
		defer delete(cache_root, allocator)

		driver.ensure_artifacts_gitignore(cache_root, allocator)

		joined, jerr := filepath.join({cache_root, "e2e"}, allocator)
		if jerr != .None {
			return "", "", .Alloc_Failed
		}
		e2e_root = joined
	}
	defer delete(e2e_root, allocator)

	runs_root, rjerr := filepath.join({e2e_root, "runs"}, allocator)
	if rjerr != .None {
		return "", "", .Alloc_Failed
	}
	defer delete(runs_root, allocator)

	if !os.is_directory(runs_root) {
		if mk_err := os.make_directory_all(runs_root, os.perm(0o755)); mk_err != nil && !os.is_directory(runs_root) {
			return "", "", .IO_Error
		}
	}

	now_ms := time.to_unix_nanoseconds(time.now()) / 1_000_000
	rnd: [4]u8
	crypto.rand_bytes(rnd[:])
	rnd_hex := u32(rnd[0]) | (u32(rnd[1]) << 8) | (u32(rnd[2]) << 16) | (u32(rnd[3]) << 24)

	id := fmt.aprintf("%013d-%d-%08x", now_ms, os.get_pid(), rnd_hex, allocator = allocator)
	dir, djerr := filepath.join({runs_root, id}, allocator)
	if djerr != .None {
		delete(id, allocator)
		return "", "", .Alloc_Failed
	}

	if !os.is_directory(dir) {
		if mk_err := os.make_directory_all(dir, os.perm(0o755)); mk_err != nil && !os.is_directory(dir) {
			delete(id, allocator)
			delete(dir, allocator)
			return "", "", .IO_Error
		}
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
