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

@(private = "package")
_MAX_GITIGNORE_FILE_BYTES :: 4 * 1024 * 1024

Walk_Options :: struct {
	root_dir:          string,
	include:           []string,
	ignore:            []string,
	respect_gitignore: bool,
	max_depth:         int,
	follow_symlinks:   bool,
}

Walk_Entry :: struct {
	abs_path: string,
	rel_path: string,
	kind:     File_Kind,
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
	entries:                []Walk_Entry,
	skipped_symlink_cycles: u32,
	skipped_depth_limit:    u32,
	allocator:              mem.Allocator,
	_arena:                 arena.Arena,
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

	effective_max_depth := opts.max_depth
	if effective_max_depth == 0 {
		effective_max_depth = DEFAULT_MAX_WALK_DEPTH
	} else if effective_max_depth < 0 || effective_max_depth > MAX_ALLOWED_WALK_DEPTH {
		return {}, .Depth_Limit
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

	entries, ent_err := make([dynamic]Walk_Entry, 0, 64, allocator)
	if ent_err != .None {
		return {}, .OOM
	}
	defer delete(entries)

	ctx := _Walk_Context{
		arena             = &res._arena,
		include_set       = include_set,
		ignore_set        = ignore_set,
		has_include       = len(opts.include) > 0,
		respect_gitignore = opts.respect_gitignore,
		follow_symlinks   = opts.follow_symlinks,
		max_depth         = effective_max_depth,
		gitignore         = gi_matcher,
		ancestors         = ancestors,
		entries           = entries,
		scratch_alloc     = allocator,
	}
	defer {
		// Sync dynamic array headers back for outer defers in case they reallocated.
		gi_matcher = ctx.gitignore
		ancestors = ctx.ancestors
		entries = ctx.entries
	}

	_walk_dir_tree(&ctx, root_abs)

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
_Walk_Context :: struct {
	arena:                  ^arena.Arena,
	include_set:            Glob_Set,
	ignore_set:             Glob_Set,
	has_include:            bool,
	respect_gitignore:      bool,
	follow_symlinks:        bool,
	max_depth:              int,
	gitignore:              Gitignore_Matcher,
	ancestors:              [dynamic]_Dev_Ino,
	entries:                [dynamic]Walk_Entry,
	skipped_symlink_cycles: u32,
	skipped_depth_limit:    u32,
	oom:                    bool,
	root_io_error:          bool,
	scratch_alloc:          mem.Allocator,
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

@(private = "package", require_results)
_should_prune_dir :: proc "contextless" (ctx: ^_Walk_Context, rel_dir: string) -> bool {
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
_record_file :: proc(ctx: ^_Walk_Context, abs_path: string, rel_path: string) {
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
		abs_path = owned_abs,
		rel_path = owned_rel,
		kind     = classify_path(owned_rel),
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
