#+build linux
#+vet explicit-allocators
package mimir_workspace

import "core:slice"
import "core:sys/linux"
import "mimir:arena"

@(private = "file")
_Linux_Walk_Scratch :: struct {
	dir_cstr_buf:  [4096]u8,
	name_cstr_buf: [512]u8,
	dent_buf:      [16 * 1024]u8,
	rel_buf:       [2048]u8,
	abs_buf:       [4096]u8,
	gi_buf:        [8192]u8,
}

@(private = "package")
_walk_dir_tree :: proc(ctx: ^_Walk_Context, root_abs: string, initial_rel_dir: string) {
	scratch, sc_err := new(_Linux_Walk_Scratch, ctx.scratch_alloc)
	if sc_err != .None || scratch == nil {
		ctx.oom = true
		return
	}
	defer free(scratch, ctx.scratch_alloc)

	work, w_err := make([dynamic]_Walk_Frame, 0, 32, ctx.scratch_alloc)
	if w_err != .None {
		ctx.oom = true
		return
	}
	defer delete(work)

	subdirs, sd_err := make([dynamic]_Walk_Subdir, 0, 32, ctx.scratch_alloc)
	if sd_err != .None {
		ctx.oom = true
		return
	}
	defer delete(subdirs)

	if _, app_err := append(&work, _Walk_Frame{
		abs_dir = root_abs,
		rel_dir = initial_rel_dir,
		depth   = 0,
	}); app_err != .None {
		ctx.oom = true
		return
	}

	for len(work) > 0 && !ctx.oom && !ctx.entry_limit_reached {
		frame := pop(&work)

		if frame.is_exit {
			if frame.pushed_gi {
				gitignore_pop_level(&ctx.gitignore)
			}
			if frame.pushed_ino && len(ctx.ancestors) > 0 {
				_ = pop(&ctx.ancestors)
			}
			continue
		}

		// Bound total directory expansions when following symlinks to defeat exponential DAG bombs.
		if ctx.follow_symlinks && frame.depth > 0 {
			if _followed_dir_visit_capped(ctx, frame.dev_ino) {
				ctx.skipped_dir_visit_limit += 1
				continue
			}
		}

		open_flags := linux.Open_Flags{.DIRECTORY, .CLOEXEC}
		if frame.depth > 0 && !ctx.follow_symlinks {
			open_flags += {.NOFOLLOW}
		}

		fd, open_err := _open_dir_linux(ctx, scratch.dir_cstr_buf[:], frame.abs_dir, open_flags)
		if open_err != .NONE {
			if frame.depth == 0 {
				ctx.root_io_error = true
				return
			}
			continue
		}

		// Track active ancestor `(dev, ino)` for cycle detection when following symlinks.
		pushed_ino := false
		if ctx.follow_symlinks {
			dir_id := frame.dev_ino
			if dir_id.ino == 0 {
				st: linux.Statx = ---
				if linux.statx(fd, "", {.EMPTY_PATH}, {.INO}, &st) == .NONE {
					dir_id = _statx_dev_ino(&st)
				}
			}
			if dir_id.ino != 0 {
				if _ancestors_contains(ctx.ancestors[:], dir_id) {
					_ = linux.close(fd)
					ctx.skipped_symlink_cycles += 1
					continue
				}
				if frame.depth > 0 && !_try_record_followed_dir_visit(ctx, dir_id) {
					_ = linux.close(fd)
					continue
				}
				if _, anc_err := append(&ctx.ancestors, dir_id); anc_err != .None {
					_ = linux.close(fd)
					ctx.oom = true
					return
				}
				pushed_ino = true
			} else if frame.depth > 0 && !_try_record_followed_dir_visit(ctx, {}) {
				_ = linux.close(fd)
				continue
			}
		}

		// Load directory-scoped `.gitignore` before evaluating any children in this directory.
		pushed_gi := false
		if ctx.respect_gitignore {
			pushed_gi = _load_gitignore_linux(ctx, fd, frame.rel_dir, scratch.gi_buf[:])
			if ctx.oom {
				if pushed_ino && len(ctx.ancestors) > 0 {
					_ = pop(&ctx.ancestors)
				}
				_ = linux.close(fd)
				return
			}
		}

		// Push exit sentinel BEFORE any child directories so pop order matches DFS exit.
		if pushed_gi || pushed_ino {
			if _, exit_err := append(&work, _Walk_Frame{
				is_exit    = true,
				pushed_gi  = pushed_gi,
				pushed_ino = pushed_ino,
			}); exit_err != .None {
				if pushed_gi {
					gitignore_pop_level(&ctx.gitignore)
				}
				if pushed_ino && len(ctx.ancestors) > 0 {
					_ = pop(&ctx.ancestors)
				}
				_ = linux.close(fd)
				ctx.oom = true
				return
			}
		}

		clear(&subdirs)

		for !ctx.oom && !ctx.entry_limit_reached {
			written, gerr := linux.getdents(fd, scratch.dent_buf[:])
			if gerr == .EINTR {
				continue
			}
			if gerr != .NONE || written <= 0 {
				break
			}

			offset := 0
			file_statx_mask :: linux.Statx_Mask{.TYPE, .SIZE, .MTIME, .CTIME, .INO}
			probe_statx_mask := file_statx_mask if ctx.collect_stat else linux.Statx_Mask{.TYPE, .INO}

			for d in linux.dirent_iterate_buf(scratch.dent_buf[:written], &offset) {
				if ctx.oom || ctx.entry_limit_reached {
					break
				}
				name := linux.dirent_name(d)
				if len(name) == 0 || name == "." || name == ".." {
					continue
				}

				is_dir := false
				is_reg := false
				child_dev_ino: _Dev_Ino
				file_stat: _File_Stat

				#partial switch d.type {
				case .DIR:
					is_dir = true
				case .REG:
					is_reg = true
				case .LNK:
					if ctx.follow_symlinks {
						if name_cstr, ok := _copy_cstr(scratch.name_cstr_buf[:], name); ok {
							st: linux.Statx = ---
							if _statx_linux(fd, name_cstr, {}, probe_statx_mask, &st) == .NONE {
								switch st.mode & linux.S_IFMT {
								case linux.S_IFDIR:
									is_dir = true
									child_dev_ino = _statx_dev_ino(&st)
								case linux.S_IFREG:
									is_reg = true
									if ctx.collect_stat {
										file_stat = _statx_to_file_stat(&st)
									}
								}
							}
						}
					}
				case .UNKNOWN:
					if name_cstr, ok := _copy_cstr(scratch.name_cstr_buf[:], name); ok {
						st: linux.Statx = ---
						if _statx_linux(fd, name_cstr, {.SYMLINK_NOFOLLOW}, probe_statx_mask, &st) == .NONE {
							switch st.mode & linux.S_IFMT {
							case linux.S_IFDIR:
								is_dir = true
								child_dev_ino = _statx_dev_ino(&st)
							case linux.S_IFREG:
								is_reg = true
								if ctx.collect_stat {
									file_stat = _statx_to_file_stat(&st)
								}
							case linux.S_IFLNK:
								if ctx.follow_symlinks {
									target_st: linux.Statx = ---
									if _statx_linux(fd, name_cstr, {}, probe_statx_mask, &target_st) == .NONE {
										switch target_st.mode & linux.S_IFMT {
										case linux.S_IFDIR:
											is_dir = true
											child_dev_ino = _statx_dev_ino(&target_st)
										case linux.S_IFREG:
											is_reg = true
											if ctx.collect_stat {
												file_stat = _statx_to_file_stat(&target_st)
											}
										}
									}
								}
							}
						}
					}
				}

				if !is_dir && !is_reg {
					continue
				}

				child_rel, rel_in_buf := _join_entry_buf(scratch.rel_buf[:], frame.rel_dir, name)
				if !rel_in_buf {
					ok: bool
					child_rel, ok = _join_rel_arena(ctx.arena, frame.rel_dir, name)
					if !ok {
						ctx.oom = true
						break
					}
				}

				if is_dir {
					// Always hard-skip `.git` subdirectories (unless `.git` itself was targeted as root_dir).
					if name == ".git" {
						continue
					}
					if _should_prune_dir(ctx, child_rel) {
						continue
					}
					if frame.depth + 1 > ctx.max_depth {
						ctx.skipped_depth_limit += 1
						continue
					}
					if ctx.follow_symlinks && _followed_dir_visit_capped(ctx, child_dev_ino) {
						ctx.skipped_dir_visit_limit += 1
						continue
					}
					if ctx.follow_symlinks && child_dev_ino.ino != 0 && _ancestors_contains(ctx.ancestors[:], child_dev_ino) {
						ctx.skipped_symlink_cycles += 1
						continue
					}
					owned_name, name_err := arena.alloc_string(ctx.arena, name)
					if name_err != nil {
						ctx.oom = true
						break
					}
					if _, sd_app_err := append(&subdirs, _Walk_Subdir{
						name    = owned_name,
						dev_ino = child_dev_ino,
					}); sd_app_err != .None {
						ctx.oom = true
						break
					}
				} else if is_reg {
					if !_should_include_file(ctx, child_rel) {
						continue
					}
					if ctx.collect_stat && !file_stat.has_stat {
						if name_cstr, ok := _copy_cstr(scratch.name_cstr_buf[:], name); ok {
							st: linux.Statx = ---
							if _statx_linux(fd, name_cstr, {.SYMLINK_NOFOLLOW}, file_statx_mask, &st) == .NONE {
								file_stat = _statx_to_file_stat(&st)
							}
						}
					}
					child_abs, abs_in_buf := _join_entry_buf(scratch.abs_buf[:], frame.abs_dir, name)
					if !abs_in_buf {
						ok: bool
						child_abs, ok = _join_abs_arena(ctx.arena, frame.abs_dir, name)
						if !ok {
							ctx.oom = true
							break
						}
					}
					_record_file(ctx, child_abs, child_rel, file_stat)
				}
			}
		}

		// Close FD BEFORE descending to keep open FD count O(1) regardless of tree depth.
		_ = linux.close(fd)

		if ctx.oom || ctx.entry_limit_reached || len(subdirs) == 0 {
			continue
		}

		if len(subdirs) > 1 {
			slice.sort_by(subdirs[:], proc(a, b: _Walk_Subdir) -> bool {
				return a.name < b.name
			})
		}

		// Push in reverse lexicographical order so DFS pops in ascending order.
		for i := len(subdirs) - 1; i >= 0; i -= 1 {
			sd := subdirs[i]
			child_rel, rel_ok := _join_rel_arena(ctx.arena, frame.rel_dir, sd.name)
			if !rel_ok {
				ctx.oom = true
				return
			}
			child_abs, abs_ok := _join_abs_arena(ctx.arena, frame.abs_dir, sd.name)
			if !abs_ok {
				ctx.oom = true
				return
			}
			if _, push_err := append(&work, _Walk_Frame{
				abs_dir = child_abs,
				rel_dir = child_rel,
				dev_ino = sd.dev_ino,
				depth   = frame.depth + 1,
			}); push_err != .None {
				ctx.oom = true
				return
			}
		}
	}
}

// =============================================================================
// Linux Syscall & Buffer Helpers
// =============================================================================

@(private = "file", require_results)
_statx_linux :: proc "contextless" (
	dir_fd: linux.Fd,
	name: cstring,
	flags: linux.FD_Flags,
	mask: linux.Statx_Mask,
	out: ^linux.Statx,
) -> linux.Errno {
	for {
		err := linux.statx(dir_fd, name, flags, mask, out)
		if err == .EINTR {
			continue
		}
		return err
	}
}

@(private = "file", require_results)
_statx_to_file_stat :: #force_inline proc "contextless" (st: ^linux.Statx) -> _File_Stat {
	return _File_Stat{
		size_bytes = i64(st.size),
		mtime_ns   = st.mtime.sec * 1_000_000_000 + i64(st.mtime.nsec),
		ctime_ns   = st.ctime.sec * 1_000_000_000 + i64(st.ctime.nsec),
		dev        = (u64(st.dev_major) << 32) | u64(st.dev_minor),
		ino        = u64(st.ino),
		has_stat   = true,
	}
}

@(private = "file", require_results)
_statx_dev_ino :: #force_inline proc "contextless" (st: ^linux.Statx) -> _Dev_Ino {
	dev := (u64(st.dev_major) << 32) | u64(st.dev_minor)
	return _Dev_Ino{
		dev = dev,
		ino = u128(st.ino),
	}
}

@(private = "file", require_results)
_copy_cstr :: proc "contextless" (buf: []u8, s: string) -> (cstring, bool) {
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

@(private = "file", require_results)
_join_entry_buf :: proc "contextless" (buf: []u8, dir, name: string) -> (string, bool) {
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

@(private = "file", require_results)
_open_dir_linux :: proc(
	ctx: ^_Walk_Context,
	stack_buf: []u8,
	path: string,
	flags: linux.Open_Flags,
) -> (
	linux.Fd,
	linux.Errno,
) {
	if cstr, ok := _copy_cstr(stack_buf, path); ok {
		for {
			fd, err := linux.open(cstr, flags)
			if err == .EINTR {
				continue
			}
			return fd, err
		}
	}

	// Fallback for paths >= 4096 bytes (with NUL guard).
	for i in 0 ..< len(path) {
		if path[i] == 0 {
			return -1, .EINVAL
		}
	}
	heap_buf, alloc_err := make([]u8, len(path) + 1, ctx.scratch_alloc)
	if alloc_err != .None {
		ctx.oom = true
		return -1, .ENOMEM
	}
	defer delete(heap_buf, ctx.scratch_alloc)
	copy(heap_buf[:len(path)], path)
	heap_buf[len(path)] = 0
	cstr := cstring(&heap_buf[0])
	for {
		fd, err := linux.open(cstr, flags)
		if err == .EINTR {
			continue
		}
		return fd, err
	}
}

@(private = "file", require_results)
_load_gitignore_linux :: proc(
	ctx: ^_Walk_Context,
	dir_fd: linux.Fd,
	rel_dir: string,
	gi_buf: []u8,
) -> (
	pushed: bool,
) {
	gi_fd: linux.Fd
	open_err: linux.Errno
	for {
		gi_fd, open_err = linux.openat(dir_fd, ".gitignore", {.CLOEXEC})
		if open_err == .EINTR {
			continue
		}
		break
	}
	if open_err != .NONE {
		return false
	}
	defer _ = linux.close(gi_fd)

	st: linux.Statx = ---
	if linux.statx(gi_fd, "", {.EMPTY_PATH}, {.TYPE, .SIZE}, &st) != .NONE {
		return false
	}
	if (st.mode & linux.S_IFMT) != linux.S_IFREG || st.size == 0 || st.size > _MAX_GITIGNORE_FILE_BYTES {
		return false
	}

	// Fast path: fits in the pre-allocated 8 KiB scratch buffer (zero heap allocs).
	if st.size <= u64(len(gi_buf)) {
		total := 0
		for total < int(st.size) {
			n, rerr := linux.read(gi_fd, gi_buf[total:int(st.size)])
			if rerr == .EINTR {
				continue
			}
			if rerr != .NONE || n <= 0 {
				break
			}
			total += n
		}
		if total == 0 {
			return false
		}
		if !gitignore_push_level(&ctx.gitignore, rel_dir, string(gi_buf[:total])) {
			ctx.oom = true
			return false
		}
		return true
	}

	// Slow path for `.gitignore` files > 8 KiB.
	buf, alloc_err := make([]u8, int(st.size), ctx.scratch_alloc)
	if alloc_err != .None {
		ctx.oom = true
		return false
	}
	defer delete(buf, ctx.scratch_alloc)

	total := 0
	for total < len(buf) {
		n, rerr := linux.read(gi_fd, buf[total:])
		if rerr == .EINTR {
			continue
		}
		if rerr != .NONE || n <= 0 {
			break
		}
		total += n
	}
	if total == 0 {
		return false
	}
	if !gitignore_push_level(&ctx.gitignore, rel_dir, string(buf[:total])) {
		ctx.oom = true
		return false
	}
	return true
}
