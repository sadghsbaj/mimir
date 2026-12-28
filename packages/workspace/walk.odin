#+vet explicit-allocators
package mimir_workspace

import "base:runtime"
import "core:io"
import "core:mem"
import "core:os"
import "core:slice"
import "mimir:arena"

DEFAULT_MAX_WALK_DEPTH :: 64
MAX_ALLOWED_WALK_DEPTH :: 256
DEFAULT_MAX_WALK_ENTRIES :: 200_000
MAX_FOLLOWED_DIR_VISITS :: 50_000
MAX_FOLLOWED_PER_INO_VISITS :: 16

@(private = "package")
_MAX_GITIGNORE_FILE_BYTES :: 4 * 1024 * 1024

Walk_Options :: struct {
	root_dir:          string,
	// Optional ancestor project root; when set and an ancestor of `root_dir`,
	// emitted `rel_path`, `include`/`ignore` globs, and ancestor `.gitignore`
	// files are anchored to `project_root` (falls back to `root_dir` if unrelated).
	project_root:      string,
	include:           []string,
	ignore:            []string,
	// POSIX relative directory paths (e.g. ".mimir/cache") that are always
	// hard-skipped in `_should_prune_dir` BEFORE `include`/`ignore`/`.gitignore`
	// checks. Leading `./` and trailing `/` are normalized automatically.
	skip_rel_dirs:     []string,
	respect_gitignore: bool,
	max_depth:         int,
	max_entries:       int,
	follow_symlinks:   bool,
	// When true, populate stat metadata (`size_bytes`, `mtime_ns`, `ctime_ns`,
	// `dev`, `ino`, `has_stat`) on every emitted `Walk_Entry`. Defaults to
	// `false` so existing callers incur zero extra stat syscalls.
	collect_stat:      bool,
}

Walk_Entry :: struct {
	abs_path:   string,
	rel_path:   string,
	kind:       File_Kind,
	size_bytes: i64,
	mtime_ns:   i64,
	ctime_ns:   i64,
	dev:        u64,
	ino:        u64,
	has_stat:   bool,
}

Walk_Error :: enum u8 {
	None = 0,
	Invalid_Root,
	Not_Directory,
	Invalid_Glob,
	Depth_Limit,
	IO_Error,
	OOM,
}

Walk_Result :: struct {
	entries:                 []Walk_Entry,
	skipped_symlink_cycles:  u32,
	skipped_depth_limit:     u32,
	skipped_entry_limit:     u32,
	skipped_dir_visit_limit: u32,
	allocator:               mem.Allocator,
	_arena:                  arena.Arena,
}

// Walks `opts.root_dir` deterministically, applying `opts.ignore`, optional `.gitignore`
// hierarchy, and `opts.include`, with early directory pruning, depth capping, and symlink cycle guards.
// Returned entries are sorted lexicographically by `rel_path` (ASCII byte order).
// Free the returned `Walk_Result` with `walk_result_destroy`.
@(require_results)
walk_workspace :: proc(
	opts: Walk_Options,
	allocator: mem.Allocator = context.allocator,
) -> (
	Walk_Result,
	Walk_Error,
) {
	if len(opts.root_dir) == 0 || _string_has_nul(opts.root_dir) {
		return {}, .Invalid_Root
	}
	if len(opts.project_root) > 0 && _string_has_nul(opts.project_root) {
		return {}, .Invalid_Root
	}

	effective_max_depth := opts.max_depth
	if effective_max_depth == 0 {
		effective_max_depth = DEFAULT_MAX_WALK_DEPTH
	} else if effective_max_depth < 0 || effective_max_depth > MAX_ALLOWED_WALK_DEPTH {
		return {}, .Depth_Limit
	}

	effective_max_entries := opts.max_entries
	if effective_max_entries <= 0 {
		effective_max_entries = DEFAULT_MAX_WALK_ENTRIES
	}

	// Validate globs upfront so invalid globs report `.Invalid_Glob` distinctly from `.OOM`.
	for pat in opts.include {
		if ok, _ := validate_glob(pat); !ok {
			return {}, .Invalid_Glob
		}
	}
	for pat in opts.ignore {
		if ok, _ := validate_glob(pat); !ok {
			return {}, .Invalid_Glob
		}
	}

	// Verify root exists and is a directory before allocating workspace structures.
	root_fi, stat_err := os.stat(opts.root_dir, allocator)
	if stat_err != nil {
		return {}, _classify_root_stat_error(stat_err)
	}
	root_type := root_fi.type
	os.file_info_delete(root_fi, allocator)
	if root_type != .Directory {
		return {}, .Not_Directory
	}

	abs_raw, abs_err := os.get_absolute_path(opts.root_dir, allocator)
	if abs_err != nil {
		return {}, _classify_root_stat_error(abs_err)
	}
	defer delete(abs_raw, allocator)

	include_set, inc_ok := glob_set_init(opts.include, allocator)
	if !inc_ok {
		return {}, .OOM
	}
	defer glob_set_destroy(&include_set)

	ignore_set, ign_ok := glob_set_init(opts.ignore, allocator)
	if !ign_ok {
		return {}, .OOM
	}
	defer glob_set_destroy(&ignore_set)

	res := Walk_Result{
		allocator = allocator,
	}
	if a_err := arena.init(&res._arena, {
		mode         = .Growing_VM,
		reserve_size = 1 * mem.Megabyte,
	}); a_err != nil {
		return {}, .OOM
	}
	success := false
	defer if !success {
		arena.destroy(&res._arena)
	}

	root_abs, norm_ok := _normalize_root_abs(&res._arena, abs_raw)
	if !norm_ok {
		return {}, .OOM
	}

	proj_abs := ""
	rel_prefix := ""
	if len(opts.project_root) > 0 {
		proj_raw, proj_err := os.get_absolute_path(opts.project_root, allocator)
		if proj_err != nil {
			if _, is_alloc_err := proj_err.(runtime.Allocator_Error); is_alloc_err {
				return {}, .OOM
			}
		} else {
			defer delete(proj_raw, allocator)
			proj_norm, pnorm_ok := _normalize_root_abs(&res._arena, proj_raw)
			if !pnorm_ok {
				return {}, .OOM
			}
			if pfx, is_anc := _compute_ancestor_rel_prefix(proj_norm, root_abs); is_anc {
				proj_abs = proj_norm
				rel_prefix = pfx
			}
		}
	}

	skip_dirs, skip_backing, skip_ok := _normalize_skip_rel_dirs(opts.skip_rel_dirs, allocator)
	if !skip_ok {
		return {}, .OOM
	}
	defer {
		delete(skip_dirs)
		delete(skip_backing, allocator)
	}

	gi_matcher: Gitignore_Matcher
	if opts.respect_gitignore {
		gi_ok: bool
		gi_matcher, gi_ok = gitignore_matcher_init(allocator)
		if !gi_ok {
			return {}, .OOM
		}
	}
	defer gitignore_matcher_destroy(&gi_matcher)

	ancestors, anc_err := make([dynamic]_Dev_Ino, 0, 16, allocator)
	if anc_err != .None {
		return {}, .OOM
	}
	defer delete(ancestors)

	visited_dirs: map[_Dev_Ino]u32
	if opts.follow_symlinks {
		vd, vd_err := make(map[_Dev_Ino]u32, 64, allocator)
		if vd_err != .None {
			return {}, .OOM
		}
		visited_dirs = vd
	}
	defer delete(visited_dirs)

	entries, ent_err := make([dynamic]Walk_Entry, 0, 64, allocator)
	if ent_err != .None {
		return {}, .OOM
	}
	defer delete(entries)

	ctx := _Walk_Context{
		arena                   = &res._arena,
		include_set             = include_set,
		ignore_set              = ignore_set,
		skip_rel_dirs           = skip_dirs[:],
		has_include             = len(opts.include) > 0,
		respect_gitignore       = opts.respect_gitignore,
		follow_symlinks         = opts.follow_symlinks,
		collect_stat            = opts.collect_stat,
		max_depth               = effective_max_depth,
		max_entries             = effective_max_entries,
		max_followed_dir_visits = MAX_FOLLOWED_DIR_VISITS,
		gitignore               = gi_matcher,
		ancestors               = ancestors,
		visited_dirs            = visited_dirs,
		entries                 = entries,
		scratch_alloc           = allocator,
	}
	defer {
		// Sync dynamic array / map headers back for outer defers in case they reallocated.
		gi_matcher = ctx.gitignore
		ancestors = ctx.ancestors
		visited_dirs = ctx.visited_dirs
		entries = ctx.entries
	}

	pruned := false
	if len(rel_prefix) > 0 {
		pruned = _seed_ancestor_context(&ctx, proj_abs, rel_prefix)
	}
	if !pruned && !ctx.oom {
		_walk_dir_tree(&ctx, root_abs, rel_prefix)
	}

	if ctx.oom {
		return {}, .OOM
	}
	if ctx.root_io_error {
		return {}, .IO_Error
	}

	if len(ctx.entries) > 1 {
		slice.sort_by(ctx.entries[:], proc(a, b: Walk_Entry) -> bool {
			return a.rel_path < b.rel_path
		})
	}

	final_entries, clone_err := arena.alloc_slice_clone(&res._arena, ctx.entries[:])
	if clone_err != nil {
		return {}, .OOM
	}

	res.entries = final_entries
	res.skipped_symlink_cycles = ctx.skipped_symlink_cycles
	res.skipped_depth_limit = ctx.skipped_depth_limit
	res.skipped_entry_limit = ctx.skipped_entry_limit
	res.skipped_dir_visit_limit = ctx.skipped_dir_visit_limit
	success = true
	return res, .None
}

// Releases all arena-backed strings and entry storage owned by `res` and zeroes `res^`.
walk_result_destroy :: proc(res: ^Walk_Result) {
	if res == nil {
		return
	}
	arena.destroy(&res._arena)
	res^ = {}
}

// =============================================================================
// Package-Private Shared Walker Context & Helpers
// =============================================================================

@(private = "package")
_Dev_Ino :: struct {
	dev: u64,
	ino: u128,
}

@(private = "package")
_Walk_Frame :: struct {
	abs_dir:    string,
	rel_dir:    string,
	dev_ino:    _Dev_Ino,
	depth:      int,
	is_exit:    bool,
	pushed_gi:  bool,
	pushed_ino: bool,
}

@(private = "package")
_Walk_Subdir :: struct {
	name:    string,
	dev_ino: _Dev_Ino,
}

@(private = "package")
_File_Stat :: struct {
	size_bytes: i64,
	mtime_ns:   i64,
	ctime_ns:   i64,
	dev:        u64,
	ino:        u64,
	has_stat:   bool,
}

@(private = "package")
_Walk_Context :: struct {
	arena:                   ^arena.Arena,
	include_set:             Glob_Set,
	ignore_set:              Glob_Set,
	skip_rel_dirs:           []string,
	has_include:             bool,
	respect_gitignore:       bool,
	follow_symlinks:         bool,
	collect_stat:            bool,
	max_depth:               int,
	max_entries:             int,
	max_followed_dir_visits: int,
	followed_dir_visits:     int,
	gitignore:               Gitignore_Matcher,
	ancestors:               [dynamic]_Dev_Ino,
	visited_dirs:            map[_Dev_Ino]u32,
	entries:                 [dynamic]Walk_Entry,
	skipped_symlink_cycles:  u32,
	skipped_depth_limit:     u32,
	skipped_entry_limit:     u32,
	skipped_dir_visit_limit: u32,
	entry_limit_reached:     bool,
	oom:                     bool,
	root_io_error:           bool,
	scratch_alloc:           mem.Allocator,
}

@(private = "package", require_results)
_ancestors_contains :: proc "contextless" (ancestors: []_Dev_Ino, id: _Dev_Ino) -> bool {
	if id.ino == 0 {
		return false
	}
	for a in ancestors {
		if a.ino == id.ino && a.dev == id.dev {
			return true
		}
	}
	return false
}

// Track `(dev, ino)` directory expansion counts when `follow_symlinks = true`.
// Returns false (and increments `skipped_dir_visit_limit`) when either the global visit cap
// (`MAX_FOLLOWED_DIR_VISITS`) or the per-directory DAG expansion cap (`MAX_FOLLOWED_PER_INO_VISITS`)
// is exceeded, defeating exponential 2^N symlink DAG bombs in milliseconds.
@(private = "package", require_results)
_try_record_followed_dir_visit :: proc(ctx: ^_Walk_Context, id: _Dev_Ino) -> bool {
	if ctx.followed_dir_visits >= ctx.max_followed_dir_visits {
		ctx.skipped_dir_visit_limit += 1
		return false
	}
	if id.ino != 0 {
		prev := ctx.visited_dirs[id]
		if prev >= MAX_FOLLOWED_PER_INO_VISITS {
			ctx.skipped_dir_visit_limit += 1
			return false
		}
		ctx.visited_dirs[id] = prev + 1
	}
	ctx.followed_dir_visits += 1
	return true
}

@(private = "package", require_results)
_followed_dir_visit_capped :: proc "contextless" (ctx: ^_Walk_Context, id: _Dev_Ino) -> bool {
	if ctx.followed_dir_visits >= ctx.max_followed_dir_visits {
		return true
	}
	if id.ino != 0 {
		if cnt, ok := ctx.visited_dirs[id]; ok && cnt >= MAX_FOLLOWED_PER_INO_VISITS {
			return true
		}
	}
	return false
}

@(private = "package", require_results)
_should_prune_dir :: proc "contextless" (ctx: ^_Walk_Context, rel_dir: string) -> bool {
	for skip in ctx.skip_rel_dirs {
		if _paths_equal_platform(rel_dir, skip) {
			return true
		}
		if len(rel_dir) > len(skip) &&
			_paths_equal_platform(rel_dir[:len(skip)], skip) &&
			rel_dir[len(skip)] == '/' {
			return true
		}
	}
	if ctx.has_include && !glob_set_can_enter_dir(&ctx.include_set, rel_dir) {
		return true
	}
	if glob_set_can_prune_dir(&ctx.ignore_set, rel_dir) {
		return true
	}
	if ctx.respect_gitignore && gitignore_can_prune_dir(&ctx.gitignore, rel_dir) {
		return true
	}
	return false
}

@(private = "package", require_results)
_should_include_file :: proc "contextless" (ctx: ^_Walk_Context, rel_path: string) -> bool {
	if glob_set_matches(&ctx.ignore_set, rel_path, false) {
		return false
	}
	if ctx.respect_gitignore && gitignore_is_ignored_direct(&ctx.gitignore, rel_path, false) {
		return false
	}
	if ctx.has_include && !glob_set_matches(&ctx.include_set, rel_path, false) {
		return false
	}
	return true
}

@(private = "package")
_record_file :: proc(ctx: ^_Walk_Context, abs_path: string, rel_path: string, stat: _File_Stat = {}) {
	if ctx.max_entries > 0 && len(ctx.entries) >= ctx.max_entries {
		ctx.skipped_entry_limit += 1
		ctx.entry_limit_reached = true
		return
	}
	owned_abs, abs_err := arena.alloc_string(ctx.arena, abs_path)
	if abs_err != nil {
		ctx.oom = true
		return
	}
	owned_rel, rel_err := arena.alloc_string(ctx.arena, rel_path)
	if rel_err != nil {
		ctx.oom = true
		return
	}
	if _, app_err := append(&ctx.entries, Walk_Entry{
		abs_path   = owned_abs,
		rel_path   = owned_rel,
		kind       = classify_path(owned_rel),
		size_bytes = stat.size_bytes,
		mtime_ns   = stat.mtime_ns,
		ctime_ns   = stat.ctime_ns,
		dev        = stat.dev,
		ino        = stat.ino,
		has_stat   = stat.has_stat,
	}); app_err != nil {
		ctx.oom = true
	}
}

@(private = "package", require_results)
_join_rel_arena :: proc(a: ^arena.Arena, rel_dir: string, name: string) -> (string, bool) {
	if len(rel_dir) == 0 {
		s, err := arena.alloc_string(a, name)
		return s, err == nil
	}
	s, err := arena.alloc_concat(a, rel_dir, "/", name)
	return s, err == nil
}

@(private = "package", require_results)
_join_abs_arena :: proc(a: ^arena.Arena, abs_dir: string, name: string) -> (string, bool) {
	if len(abs_dir) == 0 {
		s, err := arena.alloc_string(a, name)
		return s, err == nil
	}
	if abs_dir[len(abs_dir) - 1] == '/' {
		s, err := arena.alloc_concat(a, abs_dir, name)
		return s, err == nil
	}
	s, err := arena.alloc_concat(a, abs_dir, "/", name)
	return s, err == nil
}

@(private = "package", require_results)
_load_gitignore_portable :: proc(ctx: ^_Walk_Context, abs_dir: string, rel_dir: string) -> (pushed: bool) {
	gi_path, path_err := _join_temp_path(abs_dir, ".gitignore", ctx.scratch_alloc)
	if path_err != .None {
		ctx.oom = true
		return false
	}
	defer delete(gi_path, ctx.scratch_alloc)

	fi, st_err := os.stat(gi_path, ctx.scratch_alloc)
	if st_err != nil {
		if _, is_oom := st_err.(runtime.Allocator_Error); is_oom {
			ctx.oom = true
		}
		return false
	}
	is_reg := fi.type == .Regular
	size := fi.size
	os.file_info_delete(fi, ctx.scratch_alloc)
	if !is_reg || size <= 0 || size > _MAX_GITIGNORE_FILE_BYTES {
		return false
	}

	data, read_err := os.read_entire_file(gi_path, ctx.scratch_alloc)
	if read_err != nil {
		if _, is_oom := read_err.(runtime.Allocator_Error); is_oom {
			ctx.oom = true
		}
		return false
	}
	defer delete(data, ctx.scratch_alloc)

	if !gitignore_push_level(&ctx.gitignore, rel_dir, string(data)) {
		ctx.oom = true
		return false
	}
	return true
}

@(private = "package", require_results)
_join_temp_path :: proc(dir: string, name: string, alloc: mem.Allocator) -> (res: string, err: runtime.Allocator_Error) {
	has_sep := len(dir) > 0 && dir[len(dir) - 1] == '/'
	total := len(dir) + len(name) + (0 if has_sep else 1)
	buf := make([]u8, total, alloc) or_return
	copy(buf[:len(dir)], dir)
	off := len(dir)
	if !has_sep {
		buf[off] = '/'
		off += 1
	}
	copy(buf[off:], name)
	return string(buf), .None
}

@(private = "file", require_results)
_paths_equal_platform :: #force_inline proc "contextless" (a: string, b: string) -> bool {
	if len(a) != len(b) {
		return false
	}
	when ODIN_OS == .Windows {
		for i in 0 ..< len(a) {
			ca := a[i]
			cb := b[i]
			if ca >= 'A' && ca <= 'Z' {
				ca += 'a' - 'A'
			}
			if cb >= 'A' && cb <= 'Z' {
				cb += 'a' - 'A'
			}
			if ca != cb {
				return false
			}
		}
		return true
	} else {
		return a == b
	}
}

@(private = "file", require_results)
_compute_ancestor_rel_prefix :: proc "contextless" (
	proj_abs: string,
	root_abs: string,
) -> (
	rel_prefix: string,
	is_ancestor: bool,
) {
	if len(proj_abs) == 0 || len(root_abs) == 0 {
		return "", false
	}
	if _paths_equal_platform(proj_abs, root_abs) {
		return "", true
	}
	if proj_abs == "/" {
		if len(root_abs) > 1 && root_abs[0] == '/' {
			return root_abs[1:], true
		}
		return "", false
	}
	when ODIN_OS == .Windows {
		if len(proj_abs) == 3 && proj_abs[1] == ':' && proj_abs[2] == '/' {
			if len(root_abs) > 3 && _paths_equal_platform(root_abs[:3], proj_abs) {
				return root_abs[3:], true
			}
			return "", false
		}
	}
	if len(root_abs) > len(proj_abs) + 1 &&
		_paths_equal_platform(root_abs[:len(proj_abs)], proj_abs) &&
		root_abs[len(proj_abs)] == '/' {
		return root_abs[len(proj_abs) + 1:], true
	}
	return "", false
}

@(private = "file", require_results)
_seed_ancestor_context :: proc(
	ctx: ^_Walk_Context,
	proj_abs: string,
	rel_prefix: string,
) -> (
	pruned: bool,
) {
	if len(rel_prefix) == 0 {
		return false
	}

	if ctx.respect_gitignore {
		_ = _load_gitignore_portable(ctx, proj_abs, "")
		if ctx.oom {
			return false
		}
	}

	pos := 0
	for pos < len(rel_prefix) {
		slash := pos
		for slash < len(rel_prefix) && rel_prefix[slash] != '/' {
			slash += 1
		}
		seg_rel := rel_prefix[:slash]
		if _should_prune_dir(ctx, seg_rel) {
			return true
		}

		if slash < len(rel_prefix) {
			if ctx.respect_gitignore {
				seg_abs, join_err := _join_temp_path(proj_abs, seg_rel, ctx.scratch_alloc)
				if join_err != .None {
					ctx.oom = true
					return false
				}
				_ = _load_gitignore_portable(ctx, seg_abs, seg_rel)
				delete(seg_abs, ctx.scratch_alloc)
				if ctx.oom {
					return false
				}
			}
			pos = slash + 1
		} else {
			break
		}
	}

	return false
}

@(private = "file", require_results)
_normalize_skip_rel_dirs :: proc(
	raw_dirs: []string,
	alloc: mem.Allocator,
) -> (
	dirs: [dynamic]string,
	backing: []u8,
	ok: bool,
) {
	if len(raw_dirs) == 0 {
		return nil, nil, true
	}

	total_bytes := 0
	for raw in raw_dirs {
		total_bytes += len(raw)
	}
	if total_bytes == 0 {
		return nil, nil, true
	}

	buf, buf_err := make([]u8, total_bytes, alloc)
	if buf_err != .None {
		return nil, nil, false
	}

	out, out_err := make([dynamic]string, 0, len(raw_dirs), alloc)
	if out_err != .None {
		delete(buf, alloc)
		return nil, nil, false
	}

	write_off := 0
	for raw in raw_dirs {
		if len(raw) == 0 || _string_has_nul(raw) {
			continue
		}

		start := write_off
		prev_slash := false
		for i in 0 ..< len(raw) {
			ch := '/' if raw[i] == '\\' else raw[i]
			if ch == '/' {
				if prev_slash {
					continue
				}
				prev_slash = true
			} else {
				prev_slash = false
			}
			buf[write_off] = ch
			write_off += 1
		}

		norm := string(buf[start:write_off])
		for {
			if len(norm) >= 2 && norm[0] == '.' && norm[1] == '/' {
				norm = norm[2:]
			} else if len(norm) > 0 && norm[0] == '/' {
				norm = norm[1:]
			} else {
				break
			}
		}
		for {
			if len(norm) > 0 && norm[len(norm) - 1] == '/' {
				norm = norm[:len(norm) - 1]
			} else if len(norm) >= 2 && norm[len(norm) - 2] == '/' && norm[len(norm) - 1] == '.' {
				norm = norm[:len(norm) - 2]
			} else {
				break
			}
		}
		if len(norm) == 0 || norm == "." {
			continue
		}
		if _, app_err := append(&out, norm); app_err != .None {
			delete(out)
			delete(buf, alloc)
			return nil, nil, false
		}
	}

	return out, buf, true
}

@(private = "file", require_results)
_string_has_nul :: proc "contextless" (s: string) -> bool {
	for i in 0 ..< len(s) {
		if s[i] == 0 {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_normalize_root_abs :: proc(a: ^arena.Arena, raw: string) -> (string, bool) {
	if len(raw) == 0 {
		return "", false
	}
	buf, err := arena.alloc_slice(a, u8, len(raw))
	if err != nil {
		return "", false
	}
	for i in 0 ..< len(raw) {
		buf[i] = '/' if raw[i] == '\\' else raw[i]
	}
	end := len(buf)
	for end > 1 && buf[end - 1] == '/' {
		when ODIN_OS == .Windows {
			if end == 3 && buf[1] == ':' {
				break
			}
		}
		end -= 1
	}
	return string(buf[:end]), true
}

@(private = "file", require_results)
_classify_root_stat_error :: proc "contextless" (err: os.Error) -> Walk_Error {
	switch e in err {
	case os.General_Error:
		return .Invalid_Root
	case io.Error:
		if e == .Permission_Denied {
			return .IO_Error
		}
		return .Invalid_Root
	case runtime.Allocator_Error:
		return .OOM
	case os.Platform_Error:
		return .Invalid_Root
	}
	return .Invalid_Root
}
