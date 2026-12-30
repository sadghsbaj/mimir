#+build linux
#+vet explicit-allocators
package program

import "core:mem"
import "core:os"
import "core:slice"
import "core:sync"
import "core:sys/linux"
import "core:thread"
import "mimir:arena"
import tsconfig "mimir_check:tsconfig"

@(private = "file")
_WALK_PARALLEL_MIN_SUBDIRS :: 16

@(private = "file")
_WALK_PARALLEL_MAX_WORKERS :: 4

@(private = "file")
_MAX_INCLUDE_PREFIXES :: 32

@(private = "file")
_MAX_PREFIX_SEGS :: 16

@(private = "file")
_Include_Prefix :: struct {
	segs:    [_MAX_PREFIX_SEGS]string,
	seg_len: int,
}

@(private = "file")
_Include_Dir_Filter :: struct {
	active:   bool, // true iff every include/files pattern yielded a safe literal prefix
	prefixes: [_MAX_INCLUDE_PREFIXES]_Include_Prefix,
	count:    int,
}

@(private = "file", require_results)
_walk_is_sep :: #force_inline proc "contextless" (b: u8) -> bool {
	return b == '/' || b == '\\'
}

@(private = "file", require_results)
_walk_is_abs :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 {
		return false
	}
	if _walk_is_sep(s[0]) {
		return true
	}
	if len(s) >= 3 && ((s[0] >= 'A' && s[0] <= 'Z') || (s[0] >= 'a' && s[0] <= 'z')) && s[1] == ':' && _walk_is_sep(s[2]) {
		return true
	}
	return false
}

@(private = "file", require_results)
_walk_seg_has_wildcard :: proc "contextless" (seg: string) -> bool {
	for i in 0 ..< len(seg) {
		if seg[i] == '*' || seg[i] == '?' {
			return true
		}
	}
	return false
}

// Split a concrete directory path into normalized segments (no `.` or `..`).
// Returns `ok = false` if `..` is encountered or segment count exceeds `out`.
@(private = "file", require_results)
_split_clean_path_segs :: proc "contextless" (path: string, out: []string) -> (count: int, ok: bool) {
	i := 0
	n := len(path)
	for i < n {
		for i < n && _walk_is_sep(path[i]) {
			i += 1
		}
		if i >= n {
			break
		}
		start := i
		for i < n && !_walk_is_sep(path[i]) {
			i += 1
		}
		seg := path[start:i]
		if seg == "." {
			continue
		}
		if seg == ".." || count >= len(out) {
			return 0, false
		}
		out[count] = seg
		count += 1
	}
	return count, true
}

// Extract safe literal directory prefix segments for one tsconfig `include`/`files` pattern
// relative to `base_segs` (normalized `config_dir`).
// Returns:
//   - `unrestricted = true`: pattern can match arbitrary subdirs under `config_dir` (disable pruning).
//   - `matched_any = false`: pattern points completely outside `config_dir` (cannot match any subdir here).
//   - `matched_any = true, unrestricted = false`: `prefix` holds the exact literal leading segments.
@(private = "file", require_results)
_extract_pattern_literal_prefix :: proc "contextless" (
	pat: string,
	base_segs: []string,
	base_ok: bool,
) -> (
	prefix: _Include_Prefix,
	matched_any: bool,
	unrestricted: bool,
) {
	if len(pat) == 0 {
		return {}, false, false
	}
	// Be conservatively unrestricted on negation-like syntax.
	if pat[0] == '!' {
		return {}, false, true
	}

	if _walk_is_abs(pat) {
		if !base_ok || len(base_segs) == 0 {
			return {}, false, true
		}
		raw_segs: [64]string = ---
		raw_len := 0
		hit_wild := false
		i := 0
		n := len(pat)
		for i < n {
			for i < n && _walk_is_sep(pat[i]) {
				i += 1
			}
			if i >= n {
				break
			}
			start := i
			for i < n && !_walk_is_sep(pat[i]) {
				i += 1
			}
			seg := pat[start:i]
			if seg == "." {
				continue
			}
			if seg == ".." {
				return {}, false, true
			}
			if _walk_seg_has_wildcard(seg) {
				hit_wild = true
				break
			}
			if raw_len < len(raw_segs) {
				raw_segs[raw_len] = seg
				raw_len += 1
			} else {
				break
			}
		}

		common := min(raw_len, len(base_segs))
		for k in 0 ..< common {
			if raw_segs[k] != base_segs[k] {
				// Disjoint absolute root: cannot match anything under `config_dir`.
				return {}, false, false
			}
		}
		if raw_len <= len(base_segs) {
			// Pattern is an ancestor of (or equal to) `config_dir` (e.g. `/repo/**/*` or `/repo`).
			_ = hit_wild
			return {}, false, true
		}
		rem := raw_len - len(base_segs)
		take := min(rem, _MAX_PREFIX_SEGS)
		for k in 0 ..< take {
			prefix.segs[k] = raw_segs[len(base_segs) + k]
		}
		prefix.seg_len = take
		return prefix, true, false
	}

	// Relative pattern against `config_dir`.
	i := 0
	n := len(pat)
	seg_len := 0
	for i < n {
		for i < n && _walk_is_sep(pat[i]) {
			i += 1
		}
		if i >= n {
			break
		}
		start := i
		for i < n && !_walk_is_sep(pat[i]) {
			i += 1
		}
		seg := pat[start:i]
		if seg == "." {
			continue
		}
		if seg == ".." {
			return {}, false, true
		}
		if _walk_seg_has_wildcard(seg) {
			break
		}
		if seg_len < _MAX_PREFIX_SEGS {
			prefix.segs[seg_len] = seg
			seg_len += 1
		} else {
			break
		}
	}

	if seg_len == 0 {
		// Starts with wildcard (`**/*`, `*.ts`, `src*/**`) or `.` / `./`: unrestricted.
		return {}, false, true
	}
	prefix.seg_len = seg_len
	return prefix, true, false
}

@(private = "file", require_results)
_build_include_dir_filter :: proc "contextless" (cfg: ^tsconfig.Tsconfig, config_dir: string) -> _Include_Dir_Filter {
	if cfg == nil || !cfg.has_include {
		return _Include_Dir_Filter{active = false}
	}

	base_segs_buf: [64]string = ---
	base_len, base_ok := _split_clean_path_segs(config_dir, base_segs_buf[:])
	base_segs := base_segs_buf[:base_len] if base_ok else nil

	filter := _Include_Dir_Filter{active = true}

	for pat in cfg.include {
		pref, matched, unrestricted := _extract_pattern_literal_prefix(pat, base_segs, base_ok)
		if unrestricted {
			return _Include_Dir_Filter{active = false}
		}
		if !matched {
			continue
		}
		if filter.count >= _MAX_INCLUDE_PREFIXES {
			return _Include_Dir_Filter{active = false}
		}
		filter.prefixes[filter.count] = pref
		filter.count += 1
	}

	// Preserve any explicit `files` entries if a direct caller walks with both `has_files` and `has_include`.
	if cfg.has_files {
		for f in cfg.files {
			pref, matched, unrestricted := _extract_pattern_literal_prefix(f, base_segs, base_ok)
			if unrestricted {
				return _Include_Dir_Filter{active = false}
			}
			if !matched {
				continue
			}
			if filter.count >= _MAX_INCLUDE_PREFIXES {
				return _Include_Dir_Filter{active = false}
			}
			filter.prefixes[filter.count] = pref
			filter.count += 1
		}
	}

	return filter
}

// Return true iff `rel_dir` (or any descendant inside `rel_dir`) can possibly match
// at least one extracted literal prefix in `filter`. Guaranteed zero false negatives.
@(private = "file", require_results)
_include_filter_allows_dir :: proc "contextless" (filter: ^_Include_Dir_Filter, rel_dir: string) -> bool {
	if filter == nil || !filter.active {
		return true
	}
	if filter.count == 0 {
		return false
	}

	// Split `rel_dir` into up to `_MAX_PREFIX_SEGS` segments (extra trailing segments always match
	// any shorter prefix).
	dir_segs: [_MAX_PREFIX_SEGS]string = ---
	dir_len := 0
	i := 0
	n := len(rel_dir)
	for i < n && dir_len < _MAX_PREFIX_SEGS {
		for i < n && rel_dir[i] == '/' {
			i += 1
		}
		if i >= n {
			break
		}
		start := i
		for i < n && rel_dir[i] != '/' {
			i += 1
		}
		dir_segs[dir_len] = rel_dir[start:i]
		dir_len += 1
	}
	if dir_len == 0 {
		return true
	}

	for pi in 0 ..< filter.count {
		pref := &filter.prefixes[pi]
		cmp_len := min(dir_len, pref.seg_len)
		ok := true
		for k in 0 ..< cmp_len {
			if dir_segs[k] != pref.segs[k] {
				ok = false
				break
			}
		}
		if ok {
			return true
		}
	}
	return false
}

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
_Walk_Subdir_Entry :: struct {
	name:       string,
	check_loop: bool,
}

@(private = "file")
_Walk_Work_Item :: struct {
	abs_dir:    string,
	rel_dir:    string,
	depth:      int,
	check_loop: bool, // true only for root or DT_UNKNOWN dirs; plain DT_DIR under O_NOFOLLOW skips statx
}

@(private = "file")
_Walk_Dev_Ino :: struct {
	dev_major: u32,
	dev_minor: u32,
	ino:       u64,
}

@(private = "file")
_Walk_Parallel_Shared :: struct {
	cfg:        ^tsconfig.Tsconfig,
	extra_exts: []string,
	filter:     ^_Include_Dir_Filter,
	items:      []_Walk_Work_Item,
	next_idx:   int, // atomic work cursor
}

@(private = "file")
_Walk_Worker_Slot :: struct #align(64) {
	shared:        ^_Walk_Parallel_Shared,
	is_main:       bool,
	main_arena:    ^arena.Arena,
	main_out:      ^[dynamic]string,
	main_scratch:  mem.Allocator,
	worker_arena:  arena.Arena,
	has_arena:     bool,
	worker_hits:   [dynamic]string,
}

#assert(align_of(_Walk_Worker_Slot) == 64)

// Read a single directory `item`, append matched files into `out`, and collect unpruned child
// directories into `subdirs`. Skips per-dir `statx(EMPTY_PATH)` for plain `DT_DIR` entries opened
// with `O_NOFOLLOW` (since symlinks are rejected by both `d_type` and `O_NOFOLLOW`, and bind-mount
// loops remain strictly bounded by `MAX_WALK_DEPTH`).
@(private = "file")
_walk_scan_one_dir :: proc(
	str_arena: ^arena.Arena,
	cfg: ^tsconfig.Tsconfig,
	extra_exts: []string,
	filter: ^_Include_Dir_Filter,
	item: _Walk_Work_Item,
	scratch: ^_Walk_Scratch,
	visited_dirs: ^map[_Walk_Dev_Ino]struct{},
	visited_ready: ^bool,
	subdirs: ^[dynamic]_Walk_Subdir_Entry,
	out: ^[dynamic]string,
	scratch_alloc: mem.Allocator,
) {
	clear(subdirs)
	if item.depth >= MAX_WALK_DEPTH {
		return
	}

	dir_cstr, cstr_ok := _copy_path_cstr(scratch.dir_cstr_buf[:], item.abs_dir)
	if !cstr_ok {
		_walk_tsconfig_dir_portable(str_arena, cfg, item.abs_dir, item.rel_dir, extra_exts, out, scratch_alloc, item.depth)
		return
	}

	open_flags := linux.Open_Flags{.DIRECTORY, .CLOEXEC}
	if item.depth > 0 {
		open_flags += {.NOFOLLOW}
	}
	fd, open_err := linux.open(dir_cstr, open_flags)
	if open_err != .NONE {
		return
	}

	// Only pay `statx(EMPTY_PATH)` + `(dev, ino)` tracking for root or `DT_UNKNOWN` dirs;
	// plain `DT_DIR` entries are already opened with `O_NOFOLLOW` and never follow symlinks.
	if item.check_loop && visited_dirs != nil && visited_ready != nil {
		if !visited_ready^ {
			if vd, vd_err := make(map[_Walk_Dev_Ino]struct{}, 16, scratch_alloc); vd_err == .None {
				visited_dirs^ = vd
				visited_ready^ = true
			}
		}
		if visited_ready^ {
			dir_st: linux.Statx = ---
			if linux.statx(fd, "", {.EMPTY_PATH}, {.INO}, &dir_st) == .NONE && dir_st.ino != 0 {
				dir_key := _Walk_Dev_Ino{
					dev_major = dir_st.dev_major,
					dev_minor = dir_st.dev_minor,
					ino       = u64(dir_st.ino),
				}
				if dir_key in visited_dirs^ {
					_ = linux.close(fd)
					return
				}
				visited_dirs^[dir_key] = {}
			}
		}
	}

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
			needs_loop_check := false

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
							needs_loop_check = true
						case linux.S_IFREG:
							is_reg = true
						case linux.S_IFLNK:
							is_reg = _statx_follow_is_reg(child_cstr)
						}
					}
				}
			}

			if is_dir {
				if name == ".git" || item.depth + 1 >= MAX_WALK_DEPTH {
					continue
				}
				child_rel, rel_ok := _join_dir_entry_buf(scratch.rel_buf[:], item.rel_dir, name)
				if !rel_ok {
					if len(item.rel_dir) == 0 {
						child_rel, _ = arena.alloc_string(str_arena, name)
					} else {
						child_rel, _ = arena.alloc_concat(str_arena, item.rel_dir, "/", name)
					}
				}
				if filter != nil && filter.active && !_include_filter_allows_dir(filter, child_rel) {
					continue
				}
				if tsconfig.tsconfig_is_dir_excluded(cfg, child_rel) {
					continue
				}
				owned_name, name_err := arena.alloc_string(str_arena, name)
				if name_err == nil {
					_, _ = append(subdirs, _Walk_Subdir_Entry{
						name       = owned_name,
						check_loop = needs_loop_check,
					})
				}
			} else if is_reg {
				child_rel, rel_ok := _join_dir_entry_buf(scratch.rel_buf[:], item.rel_dir, name)
				if !rel_ok {
					if len(item.rel_dir) == 0 {
						child_rel, _ = arena.alloc_string(str_arena, name)
					} else {
						child_rel, _ = arena.alloc_concat(str_arena, item.rel_dir, "/", name)
					}
				}
				if tsconfig.tsconfig_matches_file_with_extensions(cfg, child_rel, extra_exts) {
					child_abs: string
					if abs_joined, abs_ok := _join_dir_entry_buf(scratch.abs_buf[:], item.abs_dir, name); abs_ok {
						child_abs, _ = arena.alloc_string(str_arena, abs_joined)
					} else {
						child_abs = _join_norm_arena(str_arena, item.abs_dir, name)
					}
					_, _ = append(out, child_abs)
				}
			}
		}
	}

	// Close directory descriptor BEFORE descending to bound open FD count on deep trees.
	_ = linux.close(fd)
}

@(private = "file")
_walk_drain_subtree :: proc(
	str_arena: ^arena.Arena,
	cfg: ^tsconfig.Tsconfig,
	extra_exts: []string,
	filter: ^_Include_Dir_Filter,
	root_item: _Walk_Work_Item,
	scratch: ^_Walk_Scratch,
	work: ^[dynamic]_Walk_Work_Item,
	subdirs: ^[dynamic]_Walk_Subdir_Entry,
	visited_dirs: ^map[_Walk_Dev_Ino]struct{},
	visited_ready: ^bool,
	out: ^[dynamic]string,
	scratch_alloc: mem.Allocator,
) {
	clear(work)
	if _, err := append(work, root_item); err != .None {
		return
	}
	for len(work^) > 0 {
		item := pop(work)
		_walk_scan_one_dir(str_arena, cfg, extra_exts, filter, item, scratch, visited_dirs, visited_ready, subdirs, out, scratch_alloc)
		if item.depth + 1 >= MAX_WALK_DEPTH || len(subdirs^) == 0 {
			continue
		}
		for sd in subdirs^ {
			child_rel: string
			if len(item.rel_dir) == 0 {
				child_rel = sd.name
			} else {
				child_rel, _ = arena.alloc_concat(str_arena, item.rel_dir, "/", sd.name)
			}
			child_abs := _join_norm_arena(str_arena, item.abs_dir, sd.name)
			_, _ = append(work, _Walk_Work_Item{
				abs_dir    = child_abs,
				rel_dir    = child_rel,
				depth      = item.depth + 1,
				check_loop = sd.check_loop,
			})
		}
	}
}

@(private = "file")
_walk_worker_entry :: proc(data: rawptr) {
	slot := (^_Walk_Worker_Slot)(data)
	shared := slot.shared

	str_arena: ^arena.Arena
	local_alloc: mem.Allocator
	out: ^[dynamic]string

	if slot.is_main {
		str_arena = slot.main_arena
		local_alloc = slot.main_scratch
		out = slot.main_out
	} else {
		str_arena = &slot.worker_arena
		local_alloc = arena.allocator(str_arena)
		hits, h_err := make([dynamic]string, 0, 64, local_alloc)
		if h_err != .None {
			return
		}
		slot.worker_hits = hits
		out = &slot.worker_hits
	}

	scratch, sc_err := new(_Walk_Scratch, local_alloc)
	if sc_err != .None || scratch == nil {
		return
	}
	defer if slot.is_main {
		free(scratch, local_alloc)
	}

	work, w_err := make([dynamic]_Walk_Work_Item, 0, 32, local_alloc)
	if w_err != .None {
		return
	}
	defer if slot.is_main {
		delete(work)
	}

	subdirs, sd_err := make([dynamic]_Walk_Subdir_Entry, 0, 32, local_alloc)
	if sd_err != .None {
		return
	}
	defer if slot.is_main {
		delete(subdirs)
	}

	visited_dirs: map[_Walk_Dev_Ino]struct{}
	visited_ready := false
	defer if slot.is_main && visited_ready {
		delete(visited_dirs)
	}

	total_items := len(shared.items)
	for {
		idx := sync.atomic_add_explicit(&shared.next_idx, 1, .Acq_Rel)
		if idx >= total_items {
			break
		}
		root_item := shared.items[idx]
		_walk_drain_subtree(
			str_arena,
			shared.cfg,
			shared.extra_exts,
			shared.filter,
			root_item,
			scratch,
			&work,
			&subdirs,
			&visited_dirs,
			&visited_ready,
			out,
			local_alloc,
		)
	}
}

@(private = "file")
_walk_fanout_parallel :: proc(
	a: ^arena.Arena,
	cfg: ^tsconfig.Tsconfig,
	extra_exts: []string,
	filter: ^_Include_Dir_Filter,
	items: []_Walk_Work_Item,
	out: ^[dynamic]string,
	scratch_alloc: mem.Allocator,
) {
	if len(items) == 0 {
		return
	}

	out_start := len(out^)
	cores := os.get_processor_core_count()
	num_workers := min(_WALK_PARALLEL_MAX_WORKERS, max(1, cores))
	max_by_items := max(1, len(items) / 4)
	if num_workers > max_by_items {
		num_workers = max_by_items
	}

	shared := _Walk_Parallel_Shared{
		cfg        = cfg,
		extra_exts = extra_exts,
		filter     = filter,
		items      = items,
	}
	sync.atomic_store_explicit(&shared.next_idx, 0, .Release)

	slots: [_WALK_PARALLEL_MAX_WORKERS]_Walk_Worker_Slot
	slots[0] = _Walk_Worker_Slot{
		shared       = &shared,
		is_main      = true,
		main_arena   = a,
		main_out     = out,
		main_scratch = scratch_alloc,
	}

	threads: [_WALK_PARALLEL_MAX_WORKERS - 1]^thread.Thread
	spawned := 0

	for w in 1 ..< num_workers {
		slots[w].shared = &shared
		if a_err := arena.init(&slots[w].worker_arena, arena.Arena_Options{
			mode         = .Growing_VM,
			reserve_size = 64 * mem.Kilobyte,
		}); a_err != nil {
			continue
		}
		slots[w].has_arena = true
		t := thread.create_and_start_with_data(&slots[w], _walk_worker_entry)
		if t == nil {
			arena.destroy(&slots[w].worker_arena)
			slots[w].has_arena = false
			continue
		}
		threads[spawned] = t
		spawned += 1
	}

	// Worker 0 executes directly on the calling thread (also transparently picks up any work
	// if thread creation failed for any sibling worker).
	_walk_worker_entry(&slots[0])

	for i in 0 ..< spawned {
		thread.join(threads[i])
		thread.destroy(threads[i])
	}

	// Copy hits from isolated per-worker arenas into `a` and release all worker arenas cleanly.
	for w in 1 ..< num_workers {
		if !slots[w].has_arena {
			continue
		}
		for h in slots[w].worker_hits {
			if owned, err := arena.alloc_string(a, h); err == nil {
				_, _ = append(out, owned)
			}
		}
		arena.destroy(&slots[w].worker_arena)
		slots[w].has_arena = false
	}

	// Keep `_walk_tsconfig_dir` output 100% deterministic even after parallel fan-out.
	if len(out^) - out_start > 1 {
		slice.sort(out^[out_start:])
	}
}

// Fast Linux directory discovery using `getdents64` + `d_type`, avoiding per-entry `statx` /
// `readlink` syscalls for regular files and subdirectories while falling back to `statx` for
// `DT_UNKNOWN` and `DT_LNK` entries to preserve exact OS and symlink semantics.
// Optimizations (Wave-3 Perf-8):
// - Prunes subdirectories that cannot match any literal prefix in `tsconfig.include`.
// - Skips redundant per-dir `statx(EMPTY_PATH)` for plain `DT_DIR` entries opened with `O_NOFOLLOW`.
// - Drops redundant per-directory `slice.sort(subdirs[:])` (final results are sorted deterministically).
// - Fans out across up to 4 worker threads when a directory yields >= 16 unpruned subdirs.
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

	subdirs, sd_err := make([dynamic]_Walk_Subdir_Entry, 0, 32, scratch_alloc)
	if sd_err != .None {
		return
	}
	defer delete(subdirs)

	visited_dirs: map[_Walk_Dev_Ino]struct{}
	visited_ready := false
	defer if visited_ready {
		delete(visited_dirs)
	}

	filter_base := cfg.config_dir if (cfg != nil && len(cfg.config_dir) > 0) else abs_dir
	filter := _build_include_dir_filter(cfg, filter_base) if len(rel_dir) == 0 else _Include_Dir_Filter{active = false}

	if _, app_err := append(&work, _Walk_Work_Item{
		abs_dir    = abs_dir,
		rel_dir    = rel_dir,
		depth      = 0,
		check_loop = true,
	}); app_err != .None {
		return
	}

	for len(work) > 0 {
		item := pop(&work)
		_walk_scan_one_dir(a, cfg, extra_exts, &filter, item, scratch, &visited_dirs, &visited_ready, &subdirs, out, scratch_alloc)
		if item.depth + 1 >= MAX_WALK_DEPTH || len(subdirs) == 0 {
			continue
		}

		// Fan out across up to 4 worker threads on wide directories (e.g. date-fns `src/` with 250 subdirs).
		if len(subdirs) >= _WALK_PARALLEL_MIN_SUBDIRS {
			total_fan := len(work) + len(subdirs)
			if fan_items, f_err := make([]_Walk_Work_Item, total_fan, scratch_alloc); f_err == .None {
				defer delete(fan_items, scratch_alloc)
				copy(fan_items[:len(work)], work[:])
				k := len(work)
				for sd in subdirs {
					child_rel: string
					if len(item.rel_dir) == 0 {
						child_rel = sd.name
					} else {
						child_rel, _ = arena.alloc_concat(a, item.rel_dir, "/", sd.name)
					}
					child_abs := _join_norm_arena(a, item.abs_dir, sd.name)
					fan_items[k] = _Walk_Work_Item{
						abs_dir    = child_abs,
						rel_dir    = child_rel,
						depth      = item.depth + 1,
						check_loop = sd.check_loop,
					}
					k += 1
				}
				clear(&work)
				_walk_fanout_parallel(a, cfg, extra_exts, &filter, fan_items, out, scratch_alloc)
				return
			}
		}

		for sd in subdirs {
			child_rel: string
			if len(item.rel_dir) == 0 {
				child_rel = sd.name
			} else {
				child_rel, _ = arena.alloc_concat(a, item.rel_dir, "/", sd.name)
			}
			child_abs := _join_norm_arena(a, item.abs_dir, sd.name)
			_, _ = append(&work, _Walk_Work_Item{
				abs_dir    = child_abs,
				rel_dir    = child_rel,
				depth      = item.depth + 1,
				check_loop = sd.check_loop,
			})
		}
	}
}
