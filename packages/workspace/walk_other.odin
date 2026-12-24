#+build !linux
#+vet explicit-allocators
package mimir_workspace

import "core:os"
import "core:slice"
import "mimir:arena"

@(private = "package")
_walk_dir_tree :: proc(ctx: ^_Walk_Context, root_abs: string, initial_rel_dir: string) {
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

	root_dev_ino: _Dev_Ino
	if ctx.follow_symlinks {
		if root_fi, st_err := os.stat(root_abs, ctx.scratch_alloc); st_err == nil {
			root_dev_ino = _Dev_Ino{dev = root_fi.device, ino = root_fi.inode}
			os.file_info_delete(root_fi, ctx.scratch_alloc)
		}
	}

	if _, app_err := append(&work, _Walk_Frame{
		abs_dir = root_abs,
		rel_dir = initial_rel_dir,
		dev_ino = root_dev_ino,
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

		dir_entries, read_err := os.read_all_directory_by_path(frame.abs_dir, ctx.scratch_alloc)
		if read_err != nil {
			if frame.depth == 0 {
				ctx.root_io_error = true
				return
			}
			continue
		}

		pushed_ino := false
		if ctx.follow_symlinks {
			if frame.dev_ino.ino != 0 && _ancestors_contains(ctx.ancestors[:], frame.dev_ino) {
				os.file_info_slice_delete(dir_entries, ctx.scratch_alloc)
				ctx.skipped_symlink_cycles += 1
				continue
			}
			if frame.depth > 0 && !_try_record_followed_dir_visit(ctx, frame.dev_ino) {
				os.file_info_slice_delete(dir_entries, ctx.scratch_alloc)
				continue
			}
			if frame.dev_ino.ino != 0 {
				if _, anc_err := append(&ctx.ancestors, frame.dev_ino); anc_err != .None {
					os.file_info_slice_delete(dir_entries, ctx.scratch_alloc)
					ctx.oom = true
					return
				}
				pushed_ino = true
			}
		}

		pushed_gi := false
		if ctx.respect_gitignore {
			pushed_gi = _load_gitignore_portable(ctx, frame.abs_dir, frame.rel_dir)
			if ctx.oom {
				if pushed_ino && len(ctx.ancestors) > 0 {
					_ = pop(&ctx.ancestors)
				}
				os.file_info_slice_delete(dir_entries, ctx.scratch_alloc)
				return
			}
		}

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
				os.file_info_slice_delete(dir_entries, ctx.scratch_alloc)
				ctx.oom = true
				return
			}
		}

		clear(&subdirs)

		for fi in dir_entries {
			if ctx.oom || ctx.entry_limit_reached {
				break
			}
			name := fi.name
			if len(name) == 0 || name == "." || name == ".." {
				continue
			}

			is_dir := false
			is_reg := false
			is_followed_symlink := false
			child_dev_ino: _Dev_Ino

			#partial switch fi.type {
			case .Directory:
				is_dir = true
				child_dev_ino = _Dev_Ino{dev = fi.device, ino = fi.inode}
			case .Regular:
				is_reg = true
			case .Symlink:
				if ctx.follow_symlinks {
					child_abs_tmp, tmp_err := _join_temp_path(frame.abs_dir, name, ctx.scratch_alloc)
					if tmp_err != .None {
						ctx.oom = true
						break
					}
					target_fi, st_err := os.stat(child_abs_tmp, ctx.scratch_alloc)
					delete(child_abs_tmp, ctx.scratch_alloc)
					if st_err == nil {
						#partial switch target_fi.type {
						case .Directory:
							is_dir = true
							child_dev_ino = _Dev_Ino{dev = target_fi.device, ino = target_fi.inode}
						case .Regular:
							is_reg = true
							is_followed_symlink = true
						}
						os.file_info_delete(target_fi, ctx.scratch_alloc)
					}
				}
			}

			if !is_dir && !is_reg {
				continue
			}

			child_rel, rel_ok := _join_rel_arena(ctx.arena, frame.rel_dir, name)
			if !rel_ok {
				ctx.oom = true
				break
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
				child_abs, abs_ok := _join_abs_arena(ctx.arena, frame.abs_dir, name)
				if !abs_ok {
					ctx.oom = true
					break
				}
				file_stat: _File_Stat
				if ctx.collect_stat {
					file_stat = _collect_file_stat_other(ctx, child_abs, is_followed_symlink)
					if ctx.oom {
						break
					}
				}
				_record_file(ctx, child_abs, child_rel, file_stat)
			}
		}

		os.file_info_slice_delete(dir_entries, ctx.scratch_alloc)

		if ctx.oom || ctx.entry_limit_reached || len(subdirs) == 0 {
			continue
		}

		if len(subdirs) > 1 {
			slice.sort_by(subdirs[:], proc(a, b: _Walk_Subdir) -> bool {
				return a.name < b.name
			})
		}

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
