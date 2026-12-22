#+vet explicit-allocators
package test_mutate

import "core:mem"
import "core:os"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import checker "mimir_check:checker"
import libs "mimir_check:libs"
import program "mimir_check:program"
import resolver "mimir_check:resolver"
import tsconfig "mimir_check:tsconfig"
import workspace "../../workspace"

// =============================================================================
// Lightweight In-Memory Overlay_FS over OS Filesystem (`resolver.FS_Hooks`)
// =============================================================================

@(private = "file")
_Overlay_FS :: struct {
	base:           resolver.FS_Hooks,
	override_abs:   string,
	override_canon: string,
	override_src:   string,
	has_override:   bool,
}

@(private = "file", require_results)
_overlay_paths_match :: proc "contextless" (ov: ^_Overlay_FS, path: string) -> bool {
	if ov == nil || !ov.has_override || len(path) == 0 {
		return false
	}
	if path == ov.override_abs || (len(ov.override_canon) > 0 && path == ov.override_canon) {
		return true
	}
	return false
}

@(private = "file")
_overlay_file_exists :: proc(ud: rawptr, path: string) -> bool {
	ov := (^_Overlay_FS)(ud)
	if _overlay_paths_match(ov, path) {
		return true
	}
	if ov.base.file_exists != nil {
		return ov.base.file_exists(ov.base.user_data, path)
	}
	return os.is_file(path)
}

@(private = "file")
_overlay_dir_exists :: proc(ud: rawptr, path: string) -> bool {
	ov := (^_Overlay_FS)(ud)
	if ov.base.dir_exists != nil {
		return ov.base.dir_exists(ov.base.user_data, path)
	}
	return os.is_directory(path)
}

@(private = "file")
_overlay_read_file :: proc(ud: rawptr, path: string, a: ^arena.Arena) -> (string, bool) {
	ov := (^_Overlay_FS)(ud)
	if _overlay_paths_match(ov, path) {
		if a != nil {
			cloned, err := arena.alloc_string(a, ov.override_src)
			if err != nil {
				return "", false
			}
			return cloned, true
		}
		return ov.override_src, true
	}
	if ov.base.read_file != nil {
		return ov.base.read_file(ov.base.user_data, path, a)
	}
	return "", false
}

@(private = "file")
_overlay_realpath :: proc(ud: rawptr, path: string, a: ^arena.Arena) -> (string, bool) {
	ov := (^_Overlay_FS)(ud)
	if _overlay_paths_match(ov, path) {
		target := ov.override_canon if len(ov.override_canon) > 0 else ov.override_abs
		if a != nil {
			cloned, err := arena.alloc_string(a, target)
			if err != nil {
				return "", false
			}
			return cloned, true
		}
		return target, true
	}
	if ov.base.realpath != nil {
		return ov.base.realpath(ov.base.user_data, path, a)
	}
	return path, true
}

@(private = "file", require_results)
_overlay_fs_hooks :: proc "contextless" (ov: ^_Overlay_FS) -> resolver.FS_Hooks {
	return resolver.FS_Hooks{
		user_data   = ov,
		file_exists = _overlay_file_exists,
		dir_exists  = _overlay_dir_exists,
		read_file   = _overlay_read_file,
		realpath    = _overlay_realpath,
	}
}

// =============================================================================
// Single-File Type-Check Pre-Filter (`packages/check` + Shared `Lib_Cache`)
// =============================================================================

// Shared type-check pre-filter session owning a single `libs.Lib_Cache` and parsed
// project `tsconfig.json` compiler options reused across all TypeScript target files.
Type_Filter_Context :: struct {
	lib_cache:    libs.Lib_Cache,
	ts_arena:     arena.Arena,
	compiler_opt: tsconfig.Compiler_Options,
	base_dir:     string,
	lib_dir:      string,
	initialized:  bool,
	_alloc:       mem.Allocator,
}

// Initializes a reusable `Type_Filter_Context` for `project_root`.
// Automatically discovers `<project_root>/tsconfig.json` and `<project_root>/node_modules/typescript/lib`
// (falling back cleanly to Mimir's fast zero-disk built-in ES+DOM prelude).
@(require_results)
type_filter_init :: proc(
	ctx: ^Type_Filter_Context,
	project_root: string,
	alloc: mem.Allocator,
) -> bool {
	if ctx == nil {
		return false
	}
	ctx^ = {}
	ctx._alloc = alloc

	if arena.init(&ctx.ts_arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 256 * mem.Kilobyte,
		commit_size  = 32 * mem.Kilobyte,
	}) != nil {
		return false
	}

	ctx.compiler_opt = tsconfig.default_compiler_options()
	ctx.compiler_opt.skip_lib_check = true
	ctx.compiler_opt.present += {.Skip_Lib_Check}

	if len(project_root) > 0 {
		if root_a, err := arena.alloc_string(&ctx.ts_arena, _strip_trailing_slashes(project_root)); err == nil {
			ctx.base_dir = root_a
		}

		// Load project tsconfig.json if present.
		if ts_path, ok := _join_path_alloc(project_root, "tsconfig.json", alloc); ok {
			if os.is_file(ts_path) {
				ts_res := tsconfig.load_tsconfig(&ctx.ts_arena, ts_path)
				ctx.compiler_opt = ts_res.config.options
				ctx.compiler_opt.skip_lib_check = true
				ctx.compiler_opt.present += {.Skip_Lib_Check}
				if len(ts_res.config.config_dir) > 0 {
					ctx.base_dir = ts_res.config.config_dir
				}
			}
			delete(ts_path, alloc)
		}

		// Prefer local TypeScript lib dir if installed, else built-in prelude.
		if nm_lib, ok := _join_path_alloc(project_root, "node_modules/typescript/lib", alloc); ok {
			if os.is_directory(nm_lib) {
				if lib_a, err := arena.alloc_string(&ctx.ts_arena, nm_lib); err == nil {
					ctx.lib_dir = lib_a
				}
			}
			delete(nm_lib, alloc)
		}
	}

	if libs.cache_init(&ctx.lib_cache, libs.Lib_Cache_Options{
		lib_dir = ctx.lib_dir,
	}, alloc) != nil {
		arena.destroy(&ctx.ts_arena)
		ctx^ = {}
		return false
	}

	ctx.initialized = true
	return true
}

type_filter_destroy :: proc(ctx: ^Type_Filter_Context) {
	if ctx == nil {
		return
	}
	if ctx.initialized {
		libs.cache_destroy(&ctx.lib_cache)
		arena.destroy(&ctx.ts_arena)
	}
	ctx^ = {}
}

@(private = "file")
_Error_Sig :: struct {
	code: diag.Diag_Code,
	line: u32,
}

// Type-checks each `.Pending` mutant in `file_abs` individually in memory via `Overlay_FS`
// (NEVER checking the combined schemata, which breaks TypeScript CFA narrowing!).
//
// First checks the unmutated baseline source to record pre-existing `(code, line)` error
// counts so pre-existing errors are NEVER misattributed to a mutant. Any mutant that
// introduces at least one new error is marked `Mutant_Status.Compile_Error`.
// Returns the number of mutants marked `.Compile_Error`.
type_filter_file_mutants :: proc(
	ctx: ^Type_Filter_Context,
	file_abs: string,
	source_text: string,
	kind: workspace.File_Kind,
	mutants: []Mutant,
	alloc: mem.Allocator,
) -> (
	filtered_count: int,
) {
	if ctx == nil || !ctx.initialized || !file_kind_is_ts_checkable(kind) || len(mutants) == 0 {
		return 0
	}

	has_pending := false
	for m in mutants {
		if m.status == .Pending {
			has_pending = true
			break
		}
	}
	if !has_pending {
		return 0
	}

	canon_abs := file_abs
	canon_owned := false
	if real, rerr := os.get_absolute_path(file_abs, alloc); rerr == nil && len(real) > 0 {
		canon_abs = real
		canon_owned = true
	}
	defer if canon_owned {
		delete(canon_abs, alloc)
	}

	ov := _Overlay_FS{
		base           = resolver.os_fs_hooks(),
		override_abs   = file_abs,
		override_canon = canon_abs,
		override_src   = source_text,
		has_override   = true,
	}

	opts := ctx.compiler_opt
	if kind == .TSX && opts.jsx == .None {
		opts.jsx = .Preserve
		opts.present += {.Jsx}
	}

	load_cfg := program.Load_Config{
		options                      = opts,
		base_dir                     = ctx.base_dir,
		fs                           = _overlay_fs_hooks(&ov),
		lib_cache                    = &ctx.lib_cache,
		lib_dir                      = ctx.lib_dir,
		use_builtin_prelude          = len(ctx.lib_dir) == 0,
		emit_unresolved_module_diags = false,
	}

	// 1. Baseline check on original unmutated source.
	base_counts := make(map[_Error_Sig]int, 16, alloc)
	defer delete(base_counts)
	base_total_errors := _check_single_overlay_file(file_abs, source_text, load_cfg, &base_counts, alloc)

	// 2. Check each pending mutant individually with single-span in-memory patch.
	mut_counts := make(map[_Error_Sig]int, 16, alloc)
	defer delete(mut_counts)

	patch_buf, p_err := make([dynamic]u8, 0, len(source_text) + 64, alloc)
	if p_err != .None {
		return 0
	}
	defer delete(patch_buf)

	src_len := u32(len(source_text))
	for &m in mutants {
		if m.status != .Pending {
			continue
		}
		if !sp.is_valid(m.span) || m.span.end > src_len {
			continue
		}

		// Apply exact single-mutant replacement: orig[:start] + replacement + orig[end:].
		clear(&patch_buf)
		needed := int(m.span.start) + len(m.replacement) + (len(source_text) - int(m.span.end))
		if reserve(&patch_buf, needed) != .None {
			continue
		}
		_, _ = append(&patch_buf, ..transmute([]u8)source_text[:m.span.start])
		_, _ = append(&patch_buf, ..transmute([]u8)m.replacement)
		_, _ = append(&patch_buf, ..transmute([]u8)source_text[m.span.end:])

		patched := string(patch_buf[:])
		ov.override_src = patched

		clear(&mut_counts)
		mut_total_errors := _check_single_overlay_file(file_abs, patched, load_cfg, &mut_counts, alloc)

		if _has_new_type_error(base_total_errors, &base_counts, mut_total_errors, &mut_counts) {
			m.status = .Compile_Error
			filtered_count += 1
		}
	}

	return filtered_count
}

@(private = "file", require_results)
_check_single_overlay_file :: proc(
	file_abs: string,
	source_text: string,
	load_cfg: program.Load_Config,
	out_sigs: ^map[_Error_Sig]int,
	alloc: mem.Allocator,
) -> (
	error_count: int,
) {
	roots := [1]string{file_abs}
	prog, _ := program.program_load_files(roots[:], load_cfg, alloc)
	if prog == nil {
		return 0
	}
	defer program.program_destroy(prog)

	bag: diag.Diag_Bag
	if diag.bag_init(&bag, diag.Bag_Options{unlimited = true}, alloc) != .None {
		return 0
	}
	defer diag.bag_destroy(&bag)

	_ = checker.check_program(prog, &bag, alloc)

	// Identify the root file's Source_Id so diagnostics from imported untouched files are ignored.
	root_sid := sp.SOURCE_ID_NONE
	if len(prog.root_file_ids) > 0 {
		fid := prog.root_file_ids[0]
		if int(fid) < len(prog.files) && prog.files[fid].sf != nil {
			root_sid = prog.files[fid].sf.id
		}
	}

	sf, sf_err := source.from_string(root_sid, file_abs, source_text, source.descriptor_ts(.Unambiguous))
	if sf_err == nil {
		_ = source.line_index_ensure(&sf, alloc)
	}
	defer if sf_err == nil {
		source.destroy(&sf)
	}

	for d in bag.items {
		if d.severity != .Error {
			continue
		}
		if root_sid != sp.SOURCE_ID_NONE && d.source_id != sp.SOURCE_ID_NONE && d.source_id != root_sid {
			continue
		}
		line: u32 = 0
		if sf_err == nil && sp.is_valid(d.span) {
			lc := source.offset_to_line_col(&sf, d.span.start)
			line = lc.line + 1
		}
		sig := _Error_Sig{code = d.code, line = line}
		out_sigs[sig] = out_sigs[sig] + 1
		error_count += 1
	}

	return error_count
}

@(private = "file", require_results)
_has_new_type_error :: proc(
	base_total: int,
	base_sigs: ^map[_Error_Sig]int,
	mut_total: int,
	mut_sigs: ^map[_Error_Sig]int,
) -> bool {
	if mut_total == 0 {
		return false
	}
	if mut_total > base_total {
		return true
	}
	for sig, m_cnt in mut_sigs {
		b_cnt := base_sigs[sig]
		if m_cnt > b_cnt {
			return true
		}
	}
	return false
}
