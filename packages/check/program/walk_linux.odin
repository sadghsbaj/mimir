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

@(private = "file")
_Walk_Scratch :: struct {
	dir_cstr_buf: [4096]u8,
	dent_buf:     [16 * 1024]u8,
	rel_buf:      [1024]u8,
	abs_buf:      [4096]u8,
}

@(private = "file")
_Walk_Work_Item :: struct {
	abs_dir: string,
	rel_dir: string,
	depth:   int,
}

@(private = "file")
_Walk_Dev_Ino :: struct {
	dev_major: u32,
	dev_minor: u32,
	ino:       u64,
}

// Fast Linux directory discovery using `getdents64` + `d_type`, avoiding per-entry `statx` /
// `readlink` syscalls for regular files and subdirectories while falling back to `statx` for
// `DT_UNKNOWN` and `DT_LNK` entries to preserve exact OS and symlink semantics.
// Uses a single heap-allocated scratch struct and an explicit iterative DFS worklist capped at
// `MAX_WALK_DEPTH` so deep directory trees use O(1) stack space.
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
	scratch, sc_err := new(_Walk_Scratch, scratch_alloc)
	if sc_err != .None || scratch == nil {
		return
	}
	defer free(scratch, scratch_alloc)

	work, w_err := make([dynamic]_Walk_Work_Item, 0, 32, scratch_alloc)
	if w_err != .None {
		return
	}
	defer delete(work)

	subdirs, sd_err := make([dynamic]string, 0, 32, scratch_alloc)
	if sd_err != .None {
		return
	}
	defer delete(subdirs)

	visited_dirs, vd_err := make(map[_Walk_Dev_Ino]struct{}, 64, scratch_alloc)
	if vd_err != .None {
		return
	}
	defer delete(visited_dirs)

	if _, app_err := append(&work, _Walk_Work_Item{
		abs_dir = abs_dir,
		rel_dir = rel_dir,
		depth   = 0,
	}); app_err != .None {
		return
	}

	for len(work) > 0 {
		item := pop(&work)
		if item.depth >= MAX_WALK_DEPTH {
			continue
		}

		dir_cstr, cstr_ok := _copy_path_cstr(scratch.dir_cstr_buf[:], item.abs_dir)
		if !cstr_ok {
			_walk_tsconfig_dir_portable(a, cfg, item.abs_dir, item.rel_dir, extra_exts, out, scratch_alloc, item.depth)
			continue
		}

		open_flags := linux.Open_Flags{.DIRECTORY, .CLOEXEC}
		if item.depth > 0 {
			open_flags += {.NOFOLLOW}
		}
		fd, open_err := linux.open(dir_cstr, open_flags)
		if open_err != .NONE {
			continue
		}

		// Track visited `(dev, ino)` directories so symlink/bind-mount loops can never cycle.
		dir_st: linux.Statx = ---
		if linux.statx(fd, "", {.EMPTY_PATH}, {.INO}, &dir_st) == .NONE && dir_st.ino != 0 {
			dir_key := _Walk_Dev_Ino{
				dev_major = dir_st.dev_major,
				dev_minor = dir_st.dev_minor,
				ino       = u64(dir_st.ino),
			}
			if dir_key in visited_dirs {
				_ = linux.close(fd)
				continue
			}
			visited_dirs[dir_key] = {}
		}

		clear(&subdirs)

		for {
			written, gerr := linux.getdents(fd, scratch.dent_buf[:])
			if gerr == .EINTR {
				continue
			}
			if gerr != .NONE || written <= 0 {
				break
			}

			offset := 0
			for d in linux.dirent_iterate_buf(scratch.dent_buf[:written], &offset) {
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
					if child_cstr, _, ok := _join_dir_entry_cstr(scratch.abs_buf[:], item.abs_dir, name); ok {
						is_reg = _statx_follow_is_reg(child_cstr)
					}
				case .UNKNOWN:
					if child_cstr, _, ok := _join_dir_entry_cstr(scratch.abs_buf[:], item.abs_dir, name); ok {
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
					child_rel, rel_ok := _join_dir_entry_buf(scratch.rel_buf[:], item.rel_dir, name)
					if !rel_ok {
						if len(item.rel_dir) == 0 {
							child_rel, _ = arena.alloc_string(a, name)
						} else {
							child_rel, _ = arena.alloc_concat(a, item.rel_dir, "/", name)
						}
					}
					if tsconfig.tsconfig_is_dir_excluded(cfg, child_rel) {
						continue
					}
					owned_name, name_err := arena.alloc_string(a, name)
					if name_err == nil {
						_, _ = append(&subdirs, owned_name)
					}
				} else if is_reg {
					child_rel, rel_ok := _join_dir_entry_buf(scratch.rel_buf[:], item.rel_dir, name)
					if !rel_ok {
						if len(item.rel_dir) == 0 {
							child_rel, _ = arena.alloc_string(a, name)
						} else {
							child_rel, _ = arena.alloc_concat(a, item.rel_dir, "/", name)
						}
					}
					if tsconfig.tsconfig_matches_file_with_extensions(cfg, child_rel, extra_exts) {
						child_abs: string
						if abs_joined, abs_ok := _join_dir_entry_buf(scratch.abs_buf[:], item.abs_dir, name); abs_ok {
							child_abs, _ = arena.alloc_string(a, abs_joined)
						} else {
							child_abs = _join_norm_arena(a, item.abs_dir, name)
						}
						_, _ = append(out, child_abs)
					}
				}
			}
		}

		// Close directory descriptor BEFORE descending to bound open FD count on deep trees.
		_ = linux.close(fd)

		if item.depth + 1 >= MAX_WALK_DEPTH || len(subdirs) == 0 {
			continue
		}

		if len(subdirs) > 1 {
			slice.sort(subdirs[:])
		}

		// Push in reverse order so popping visits subdirectories in ascending lexicographical DFS order.
		for i := len(subdirs) - 1; i >= 0; i -= 1 {
			name := subdirs[i]
			child_rel: string
			if len(item.rel_dir) == 0 {
				child_rel = name
			} else {
				child_rel, _ = arena.alloc_concat(a, item.rel_dir, "/", name)
			}
			child_abs := _join_norm_arena(a, item.abs_dir, name)
			_, _ = append(&work, _Walk_Work_Item{
				abs_dir = child_abs,
				rel_dir = child_rel,
				depth   = item.depth + 1,
			})
		}
	}
}
