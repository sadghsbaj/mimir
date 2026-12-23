#+vet explicit-allocators
package test_mutate

import "core:mem"
import "core:os"
import "core:strings"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import astro_check "mimir_check:astro"
import checker "mimir_check:checker"
import libs "mimir_check:libs"
import program "mimir_check:program"
import resolver "mimir_check:resolver"
import svelte_check "mimir_check:svelte"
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
	override_norm:  string,
	override_src:   string,
	has_override:   bool,
}

@(private = "file", require_results)
_overlay_paths_match :: proc "contextless" (ov: ^_Overlay_FS, path: string) -> bool {
	if ov == nil || !ov.has_override || len(path) == 0 {
		return false
	}
	if path == ov.override_abs ||
	   (len(ov.override_canon) > 0 && path == ov.override_canon) ||
	   (len(ov.override_norm) > 0 && path == ov.override_norm) {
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
	if _overlay_paths_match(ov, path) {
		return false
	}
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
// project `tsconfig.json` compiler options reused across all TypeScript, Svelte TS,
// and Astro target files.
Type_Filter_Context :: struct {
	lib_cache:    libs.Lib_Cache,
	ts_arena:     arena.Arena,
	compiler_opt: tsconfig.Compiler_Options,
	base_dir:     string,
	lib_dir:      string,
	uses_astro:   bool,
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

	if len(ctx.base_dir) > 0 {
		ctx.uses_astro = astro_check.workspace_uses_astro(ctx.base_dir, nil, alloc)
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

@(private = "file")
_Line_Remap :: struct {
	enabled:          bool,
	patch_end_offset: u32,
	line_delta:       int,
}

// Type-checks each `.Pending` mutant in `file_abs` individually in memory via `Overlay_FS`
// (NEVER checking the combined schemata, which breaks TypeScript CFA narrowing!).
//
// Supports `.ts`, `.mts`, `.cts`, `.tsx`, `.svelte` (`<script lang="ts">`), and `.astro`
// (TS frontmatter via `mimir_check:svelte` / `mimir_check:astro` hooks + preludes).
//
// Hardening:
// - P0-4 / P1-4: Wraps `.Expr` / `.Optional_Chain` single-mutant replacements in `(...)`
//   (with leading `;` when `m.needs_stmt_semi`) and inspects both `prog.diags` & `bag`.
// - P0-10: Remaps diagnostic lines after `patch_end_offset` by `orig_newlines - repl_newlines`
//   so multi-line mutants NEVER misattribute shifted pre-existing baseline errors!
// - P1-4: Normalizes `override_abs` with `resolver.normalize_path` rebased against `ctx.base_dir`.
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

	// Only type-filter `.svelte` files that actually opt into TypeScript (`lang="ts"` / `lang='ts'`).
	if kind == .Svelte && !_svelte_source_has_ts(source_text) {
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

	// P1-4: Canonicalize and normalize `file_abs` (rebased against `ctx.base_dir` if relative).
	norm_arena: arena.Arena
	if arena.init(&norm_arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 64 * mem.Kilobyte,
		commit_size  = 16 * mem.Kilobyte,
	}) != nil {
		return 0
	}
	defer arena.destroy(&norm_arena)

	rebased_abs := file_abs
	rebased_owned := false
	if len(file_abs) > 0 && file_abs[0] != '/' && len(ctx.base_dir) > 0 {
		if joined, jok := _join_path_alloc(ctx.base_dir, file_abs, alloc); jok {
			rebased_abs = joined
			rebased_owned = true
		}
	}
	defer if rebased_owned {
		delete(rebased_abs, alloc)
	}

	norm_abs := resolver.normalize_path(&norm_arena, rebased_abs)

	canon_abs := norm_abs
	canon_owned := false
	if real, rerr := os.get_absolute_path(rebased_abs, alloc); rerr == nil && len(real) > 0 {
		canon_abs = real
		canon_owned = true
	}
	defer if canon_owned {
		delete(canon_abs, alloc)
	}

	ov := _Overlay_FS{
		base           = resolver.os_fs_hooks(),
		override_abs   = rebased_abs,
		override_canon = canon_abs,
		override_norm  = norm_abs,
		override_src   = source_text,
		has_override   = true,
	}

	opts := ctx.compiler_opt
	if kind == .TSX && opts.jsx == .None {
		opts.jsx = .Preserve
		opts.present += {.Jsx}
	}

	// P1-8: Wire Svelte/Astro preprocessor hooks + ambient preludes when checking SFCs.
	svelte_ctx := svelte_check.Svelte_Preprocess_Context{
		check_svelte_runes = true,
		check_unused_css   = false,
		scratch_alloc      = alloc,
	}
	astro_ctx := astro_check.Astro_Preprocess_Context{
		check_astro_directives = true,
		check_unused_css       = false,
		scratch_alloc          = alloc,
	}

	extra_exts_buf: [2]string
	extra_exts_len := 0
	ambient_buf: [2]program.Memory_File
	ambient_len := 0
	hooks_buf: [2]program.Preprocess_Hook
	hooks_len := 0

	if kind == .Svelte {
		extra_exts_buf[extra_exts_len] = ".svelte"
		extra_exts_len += 1
		hooks_buf[hooks_len] = svelte_check.svelte_preprocess_hook(&svelte_ctx)
		hooks_len += 1
		ambient_buf[ambient_len] = program.Memory_File{
			path    = svelte_check.SVELTE5_PRELUDE_PATH,
			content = svelte_check.SVELTE5_PRELUDE_DTS,
		}
		ambient_len += 1
	}
	if kind == .Astro || ctx.uses_astro {
		extra_exts_buf[extra_exts_len] = ".astro"
		extra_exts_len += 1
		hooks_buf[hooks_len] = astro_check.astro_preprocess_hook(&astro_ctx)
		hooks_len += 1
		ambient_buf[ambient_len] = program.Memory_File{
			path    = astro_check.ASTRO_PRELUDE_PATH,
			content = astro_check.ASTRO_PRELUDE_DTS,
		}
		ambient_len += 1
	}

	load_cfg := program.Load_Config{
		options                      = opts,
		base_dir                     = ctx.base_dir,
		fs                           = _overlay_fs_hooks(&ov),
		lib_cache                    = &ctx.lib_cache,
		lib_dir                      = ctx.lib_dir,
		use_builtin_prelude          = len(ctx.lib_dir) == 0,
		emit_unresolved_module_diags = false,
		extra_source_extensions      = extra_exts_buf[:extra_exts_len],
		extra_ambient_sources        = ambient_buf[:ambient_len],
		preprocessors                = hooks_buf[:hooks_len],
	}

	// 1. Baseline check on original unmutated source.
	base_counts := make(map[_Error_Sig]int, 16, alloc)
	defer delete(base_counts)
	base_total_errors := _check_single_overlay_file(
		norm_abs,
		source_text,
		kind,
		load_cfg,
		_Line_Remap{},
		&base_counts,
		alloc,
	)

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

		// P1-1: Patch `.Switch_Case_Body` identically to schemata (`<header> if (true) {} else {<body...>}`)
		// so `var`-hoisted switch cases (`case 1: var x = 1; break; case 2: x = 2;`) do not trigger false TS2304!
		use_switch_wrap := m.schemata_kind == .Switch_Case_Body &&
			m.schemata_aux_offset > m.span.start &&
			m.schemata_aux_offset < m.span.end

		// P0-4 / P1-4: Wrap `.Expr` / `.Optional_Chain` replacements in `(...)` (with leading `;`
		// when `m.needs_stmt_semi`) so precedence & keyword separation (`return!flag` -> `return(flag)`,
		// `a && b ?? c` -> `(a && b) ?? c`) never cause false Compile_Errors!
		wrap_expr := m.schemata_kind == .Expr || m.schemata_kind == .Optional_Chain
		add_semi := wrap_expr && m.needs_stmt_semi

		clear(&patch_buf)
		patch_end: u32 = 0
		repl_nl := 0
		if use_switch_wrap {
			SWITCH_WRAP_OPEN :: " if (true) {} else {"
			SWITCH_WRAP_CLOSE :: "}"
			needed := len(source_text) + len(SWITCH_WRAP_OPEN) + len(SWITCH_WRAP_CLOSE)
			if reserve(&patch_buf, needed) != .None {
				continue
			}
			_, _ = append(&patch_buf, ..transmute([]u8)source_text[:m.schemata_aux_offset])
			_, _ = append(&patch_buf, ..transmute([]u8)string(SWITCH_WRAP_OPEN))
			_, _ = append(&patch_buf, ..transmute([]u8)source_text[m.schemata_aux_offset:m.span.end])
			_, _ = append(&patch_buf, ..transmute([]u8)string(SWITCH_WRAP_CLOSE))
			patch_end = u32(len(patch_buf))
			_, _ = append(&patch_buf, ..transmute([]u8)source_text[m.span.end:])
			repl_nl = _count_newlines(source_text[m.span.start:m.span.end])
		} else {
			extra_bytes := (3 if add_semi else 2) if wrap_expr else 0
			needed := int(m.span.start) + len(m.replacement) + extra_bytes + (len(source_text) - int(m.span.end))
			if reserve(&patch_buf, needed) != .None {
				continue
			}
			_, _ = append(&patch_buf, ..transmute([]u8)source_text[:m.span.start])
			if add_semi {
				_, _ = append(&patch_buf, ';')
			}
			if wrap_expr {
				_, _ = append(&patch_buf, '(')
			}
			_, _ = append(&patch_buf, ..transmute([]u8)m.replacement)
			if wrap_expr {
				_, _ = append(&patch_buf, ')')
			}
			patch_end = u32(len(patch_buf))
			_, _ = append(&patch_buf, ..transmute([]u8)source_text[m.span.end:])
			repl_nl = _count_newlines(m.replacement)
		}

		// P0-10: Remap shifted line numbers of errors occurring strictly after the mutated span!
		orig_nl := _count_newlines(source_text[m.span.start:m.span.end])
		remap := _Line_Remap{
			enabled          = orig_nl != repl_nl,
			patch_end_offset = patch_end,
			line_delta       = orig_nl - repl_nl,
		}

		patched := string(patch_buf[:])
		ov.override_src = patched

		clear(&mut_counts)
		mut_total_errors := _check_single_overlay_file(
			norm_abs,
			patched,
			kind,
			load_cfg,
			remap,
			&mut_counts,
			alloc,
		)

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
	kind: workspace.File_Kind,
	load_cfg: program.Load_Config,
	remap: _Line_Remap,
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

	sf, sf_err := source.from_string(root_sid, file_abs, source_text, _descriptor_for_kind(kind))
	if sf_err == nil {
		_ = source.line_index_ensure(&sf, alloc)
	}
	defer if sf_err == nil {
		source.destroy(&sf)
	}

	// P1-4: Inspect `bag.items` (which includes `prog.diags` merged by `check_program`), and fall
	// back to `prog.diags.items` if `bag.items` is empty (e.g., if checker init exited early).
	items := bag.items[:] if len(bag.items) > 0 else prog.diags.items[:]

	for raw_d in items {
		d := raw_d
		if d.severity != .Error {
			continue
		}
		if root_sid != sp.SOURCE_ID_NONE && d.source_id != sp.SOURCE_ID_NONE && d.source_id != root_sid {
			continue
		}

		// P1-8: Remap lowered virtual TS spans back to host `.svelte` / `.astro` coordinates!
		if kind == .Svelte {
			remapped, keep := svelte_check.svelte_remap_diag(prog, d)
			if !keep {
				continue
			}
			d = remapped
		} else if kind == .Astro {
			remapped, keep := astro_check.astro_remap_diag(prog, d)
			if !keep {
				continue
			}
			d = remapped
		}

		line: u32 = 0
		if sf_err == nil && sp.is_valid(d.span) {
			lc := source.offset_to_line_col(&sf, d.span.start)
			line = lc.line + 1
			// P0-10: Rebase post-mutation diagnostic lines back to baseline coordinates!
			if remap.enabled && d.span.start >= remap.patch_end_offset {
				adjusted := int(line) + remap.line_delta
				line = u32(max(1, adjusted))
			}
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

@(private = "file", require_results)
_count_newlines :: proc "contextless" (s: string) -> int {
	cnt := 0
	for i in 0 ..< len(s) {
		if s[i] == '\n' {
			cnt += 1
		}
	}
	return cnt
}

@(private = "file", require_results)
_svelte_source_has_ts :: proc(src: string) -> bool {
	return strings.contains(src, `lang="ts"`) ||
		strings.contains(src, `lang='ts'`) ||
		strings.contains(src, `lang="typescript"`) ||
		strings.contains(src, `lang='typescript'`)
}
