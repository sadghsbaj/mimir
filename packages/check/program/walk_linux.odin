#+build linux
#+vet explicit-allocators
package program

import "core:mem"
import "core:slice"
import "core:sys/linux"
import "mimir:arena"
import tsconfig "mimir_check:tsconfig"

@(private = "file")
_copy_path_cstr :: proc "contextless" (buf: []u8, s: string) -> (cstring, bool) {
	if len(s) == 0 || len(s) >= len(buf) {
		return nil, false
	}
	for i in 0 ..< len(s) {
		if s[i] == 0 {
			return nil, false
		}
		buf[i] = s[i]
	}
	buf[len(s)] = 0
	return cstring(&buf[0]), true
}

@(private = "file")
_join_dir_entry_buf :: proc "contextless" (buf: []u8, dir, name: string) -> (string, bool) {
	if len(dir) == 0 {
		if len(name) > len(buf) {
			return "", false
		}
		copy(buf[:len(name)], name)
		return string(buf[:len(name)]), true
	}
	has_sep := dir[len(dir) - 1] == '/'
	needed := len(dir) + len(name) + (0 if has_sep else 1)
	if needed > len(buf) {
		return "", false
	}
	copy(buf[:len(dir)], dir)
	off := len(dir)
	if !has_sep {
		buf[off] = '/'
		off += 1
	}
	copy(buf[off:off + len(name)], name)
	return string(buf[:off + len(name)]), true
}

@(private = "file")
_join_dir_entry_cstr :: proc "contextless" (buf: []u8, dir, name: string) -> (cstring, string, bool) {
	if len(buf) < 2 {
		return nil, "", false
	}
	joined, ok := _join_dir_entry_buf(buf[:len(buf) - 1], dir, name)
	if !ok {
		return nil, "", false
	}
	for i in 0 ..< len(joined) {
		if joined[i] == 0 {
			return nil, "", false
		}
	}
	buf[len(joined)] = 0
	return cstring(&buf[0]), joined, true
}

@(private = "file")
_statx_follow_is_reg :: proc "contextless" (cpath: cstring) -> bool {
	st: linux.Statx = ---
	err := linux.statx(linux.AT_FDCWD, cpath, {}, {.TYPE}, &st)
	return err == .NONE && (st.mode & linux.S_IFMT) == linux.S_IFREG
}

// Fast Linux directory discovery using `getdents64` + `d_type`, avoiding per-entry `statx` /
// `readlink` syscalls for regular files and subdirectories while falling back to `statx` for
// `DT_UNKNOWN` and `DT_LNK` entries to preserve exact OS and symlink semantics.
@(private = "package")
_walk_tsconfig_dir :: proc(
	a: ^arena.Arena,
	cfg: ^tsconfig.Tsconfig,
	abs_dir: string,
	rel_dir: string,
	extra_exts: []string,
	out: ^[dynamic]string,
	scratch_alloc: mem.Allocator,
) {
	dir_cstr_buf: [4096]u8 = ---
	dir_cstr, cstr_ok := _copy_path_cstr(dir_cstr_buf[:], abs_dir)
	if !cstr_ok {
		_walk_tsconfig_dir_portable(a, cfg, abs_dir, rel_dir, extra_exts, out, scratch_alloc)
		return
	}

	fd, open_err := linux.open(dir_cstr, {.DIRECTORY, .CLOEXEC})
	if open_err != .NONE {
		return
	}

	subdirs, sd_err := make([dynamic]string, 0, 8, scratch_alloc)
	if sd_err != .None {
		_ = linux.close(fd)
		return
	}
	defer delete(subdirs)

	dent_buf: [16 * 1024]u8 = ---
	rel_buf: [1024]u8 = ---
	abs_buf: [4096]u8 = ---

	for {
		written, gerr := linux.getdents(fd, dent_buf[:])
		if gerr == .EINTR {
			continue
		}
		if gerr != .NONE || written <= 0 {
			break
		}

		offset := 0
		for d in linux.dirent_iterate_buf(dent_buf[:written], &offset) {
			name := linux.dirent_name(d)
			if len(name) == 0 || name == "." || name == ".." {
				continue
			}

			is_dir := false
			is_reg := false

			#partial switch d.type {
			case .DIR:
				is_dir = true
			case .REG:
				is_reg = true
			case .LNK:
				if child_cstr, _, ok := _join_dir_entry_cstr(abs_buf[:], abs_dir, name); ok {
					is_reg = _statx_follow_is_reg(child_cstr)
				}
			case .UNKNOWN:
				if child_cstr, _, ok := _join_dir_entry_cstr(abs_buf[:], abs_dir, name); ok {
					st: linux.Statx = ---
					if linux.statx(linux.AT_FDCWD, child_cstr, {.SYMLINK_NOFOLLOW}, {.TYPE}, &st) == .NONE {
						switch st.mode & linux.S_IFMT {
						case linux.S_IFDIR:
							is_dir = true
						case linux.S_IFREG:
							is_reg = true
						case linux.S_IFLNK:
							is_reg = _statx_follow_is_reg(child_cstr)
						}
					}
				}
			}

			if is_dir {
				if name == ".git" {
					continue
				}
				if !cfg.has_exclude && tsconfig.is_default_excluded(name) {
					continue
				}
				owned_name, name_err := arena.alloc_string(a, name)
				if name_err == nil {
					_, _ = append(&subdirs, owned_name)
				}
			} else if is_reg {
				child_rel, rel_ok := _join_dir_entry_buf(rel_buf[:], rel_dir, name)
				if !rel_ok {
					if len(rel_dir) == 0 {
						child_rel, _ = arena.alloc_string(a, name)
					} else {
						child_rel, _ = arena.alloc_concat(a, rel_dir, "/", name)
					}
				}
				if tsconfig.tsconfig_matches_file_with_extensions(cfg, child_rel, extra_exts) {
					child_abs: string
					if abs_joined, abs_ok := _join_dir_entry_buf(abs_buf[:], abs_dir, name); abs_ok {
						child_abs, _ = arena.alloc_string(a, abs_joined)
					} else {
						child_abs = _join_norm_arena(a, abs_dir, name)
					}
					_, _ = append(out, child_abs)
				}
			}
		}
	}

	// Close directory descriptor BEFORE recursing to bound open FD count on deep trees.
	_ = linux.close(fd)

	if len(subdirs) > 1 {
		slice.sort(subdirs[:])
	}

	for name in subdirs {
		child_rel: string
		if len(rel_dir) == 0 {
			child_rel = name
		} else {
			child_rel, _ = arena.alloc_concat(a, rel_dir, "/", name)
		}
		child_abs := _join_norm_arena(a, abs_dir, name)
		_walk_tsconfig_dir(a, cfg, child_abs, child_rel, extra_exts, out, scratch_alloc)
	}
}
