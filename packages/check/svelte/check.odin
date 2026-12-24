#+vet explicit-allocators
package svelte_check

import "core:mem"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import svelte "../../svelte"
import binder "mimir_check:binder"
import checker "mimir_check:checker"
import program "mimir_check:program"

@(rodata)
SVELTE_SOURCE_EXTENSIONS := [1]string{".svelte"}

// Per-`.svelte` file metadata stored in `Program_File_Meta.user_data` (arena-owned by Program,
// tagged with `Program_File_Meta.user_data_host == .Svelte`).
Svelte_File_Data :: struct {
	raw_text:      string,
	doc:           ^svelte.Document,
	sem:           ^svelte.Semantic_Model,
	span_map:      Span_Map,
	is_runes_mode: bool,
	has_generics:  bool,
}

// Reusable, thread-safe context for `svelte_preprocess_hook` in single- or multi-host programs.
Svelte_Preprocess_Context :: struct {
	check_svelte_runes: bool,
	check_unused_css:   bool,
	scratch_alloc:      mem.Allocator,
}

// Configuration for Svelte 5 + TypeScript end-to-end project checking.
Svelte_Check_Options :: struct {
	load:               program.Load_Config,
	pool:               checker.Check_Pool_Options,
	check_svelte_runes: bool, // Run Svelte 5 rune validation on `.svelte` and `.svelte.ts`/`.svelte.js`
	check_unused_css:   bool, // Report unused scoped `<style>` selectors (`H5250`)
	include_prelude:    bool, // Inject embedded Svelte 5 ambient `.d.ts` prelude
}

// Canonical compile-time default options.
DEFAULT_SVELTE_CHECK_OPTIONS :: Svelte_Check_Options{
	load               = program.DEFAULT_LOAD_CONFIG,
	pool               = checker.DEFAULT_CHECK_POOL_OPTIONS,
	check_svelte_runes = true,
	check_unused_css   = true,
	include_prelude    = true,
}

// Return canonical `Svelte_Check_Options` with strict-first TS compiler defaults.
@(require_results)
default_svelte_check_options :: proc "contextless" () -> Svelte_Check_Options {
	return Svelte_Check_Options{
		load               = program.default_load_config(),
		pool               = checker.DEFAULT_CHECK_POOL_OPTIONS,
		check_svelte_runes = true,
		check_unused_css   = true,
		include_prelude    = true,
	}
}

// Complete output of checking a Svelte + TypeScript project.
// Caller MUST release via `svelte_check_result_destroy(&res)`.
Svelte_Check_Result :: struct {
	prog:       ^program.Program,
	diags:      diag.Diag_Bag,
	stats:      checker.Check_Pool_Stats,
	allocator:  mem.Allocator,
	has_errors: bool,
	ok:         bool,
}

// Release all memory owned by `res` and zero `res^`. Safe no-op on nil.
svelte_check_result_destroy :: proc(res: ^Svelte_Check_Result) {
	if res == nil {
		return
	}
	diag.bag_destroy(&res.diags)
	if res.prog != nil {
		program.program_destroy(res.prog)
	}
	res^ = {}
}

// Return a `program.Preprocess_Hook` for wiring `.svelte` / `.svelte.ts` / `.svelte.js`
// parsing and lowering into any multi-host `program.Load_Config.preprocessors` pipeline
// (e.g. mixed `.ts` + `.svelte` + `.astro` projects).
@(require_results)
svelte_preprocess_hook :: proc "contextless" (ctx: ^Svelte_Preprocess_Context) -> program.Preprocess_Hook {
	return program.Preprocess_Hook{
		proc_     = _svelte_preprocess_file,
		user_data = ctx,
	}
}

// Retrieve the arena-owned `^Svelte_File_Data` for a `.svelte` file in `prog`, if present.
@(require_results)
svelte_file_data :: proc "contextless" (
	prog: ^program.Program,
	file_id: binder.File_Id,
) -> (
	^Svelte_File_Data,
	bool,
) {
	meta, ok := program.program_file_by_id(prog, file_id)
	if !ok || meta == nil || meta.user_data == nil || meta.user_data_host != .Svelte {
		return nil, false
	}
	return (^Svelte_File_Data)(meta.user_data), true
}

// Resolve original file path and source text for `source_id` in `prog` (returns original `.svelte`
// source for preprocessed components and normal `sf.text` for `.ts`/`.js` files).
@(require_results)
svelte_original_source :: proc "contextless" (
	prog: ^program.Program,
	source_id: sp.Source_Id,
) -> (
	path: string,
	text: string,
	ok: bool,
) {
	if prog == nil || source_id == sp.SOURCE_ID_NONE {
		return "", "", false
	}
	for meta in prog.files {
		if meta.sf != nil && meta.sf.id == source_id {
			if meta.user_data != nil && meta.user_data_host == .Svelte {
				sfd := (^Svelte_File_Data)(meta.user_data)
				return meta.path, sfd.raw_text, true
			}
			return meta.path, meta.sf.text, true
		}
	}
	return "", "", false
}

// Remap and filter a single diagnostic `d` against `prog`'s preprocessed `.svelte` span maps.
// Non-`.svelte` diagnostics and native Svelte diagnostics (`H5000..H5299`) are returned verbatim with `keep = true`.
// Secondary labels are NOT mutated in place (clone via `diag.bag_push` first if mutating labels).
@(require_results)
svelte_remap_diag :: proc "contextless" (
	prog: ^program.Program,
	d: diag.Diagnostic,
) -> (
	remapped: diag.Diagnostic,
	keep: bool,
) {
	if prog == nil {
		return d, true
	}
	sfd: ^Svelte_File_Data
	for meta in prog.files {
		if meta.sf != nil && meta.sf.id == d.source_id {
			if meta.user_data != nil && meta.user_data_host == .Svelte {
				sfd = (^Svelte_File_Data)(meta.user_data)
			}
			break
		}
	}
	if sfd == nil {
		return d, true
	}
	return _remap_single_svelte_diag(sfd, d)
}

// Load a `tsconfig.json` project (discovering `.ts`/`.tsx`/`.mts`/`.cts` AND `.svelte` files),
// lower `.svelte` components in parallel, and run multi-threaded TypeScript + Svelte 5 checking.
@(require_results)
check_svelte_tsconfig :: proc(
	tsconfig_path: string,
	opts: Svelte_Check_Options = DEFAULT_SVELTE_CHECK_OPTIONS,
	allocator: mem.Allocator = context.allocator,
) -> Svelte_Check_Result {
	ctx := Svelte_Preprocess_Context{
		check_svelte_runes = opts.check_svelte_runes,
		check_unused_css   = opts.check_unused_css,
		scratch_alloc      = allocator,
	}

	ambient_buf: [16]program.Memory_File
	extra_exts_buf: [16]string
	hooks_buf: [8]program.Preprocess_Hook
	eff_cfg, amb_owned, hooks_owned := _build_load_config(opts, &ctx, ambient_buf[:], extra_exts_buf[:], hooks_buf[:], allocator)
	defer {
		if amb_owned {
			delete(eff_cfg.extra_ambient_sources, allocator)
		}
		if hooks_owned {
			delete(eff_cfg.preprocessors, allocator)
		}
	}

	prog, _ := program.program_load_from_tsconfig(tsconfig_path, eff_cfg, allocator)
	return _finish_svelte_check(prog, opts, allocator)
}

// Load and check explicit root files (`.ts`, `.svelte.ts`, `.svelte`) and their transitive imports.
@(require_results)
check_svelte_files :: proc(
	root_paths: []string,
	opts: Svelte_Check_Options = DEFAULT_SVELTE_CHECK_OPTIONS,
	allocator: mem.Allocator = context.allocator,
) -> Svelte_Check_Result {
	ctx := Svelte_Preprocess_Context{
		check_svelte_runes = opts.check_svelte_runes,
		check_unused_css   = opts.check_unused_css,
		scratch_alloc      = allocator,
	}

	ambient_buf: [16]program.Memory_File
	extra_exts_buf: [16]string
	hooks_buf: [8]program.Preprocess_Hook
	eff_cfg, amb_owned, hooks_owned := _build_load_config(opts, &ctx, ambient_buf[:], extra_exts_buf[:], hooks_buf[:], allocator)
	defer {
		if amb_owned {
			delete(eff_cfg.extra_ambient_sources, allocator)
		}
		if hooks_owned {
			delete(eff_cfg.preprocessors, allocator)
		}
	}

	prog, _ := program.program_load_files(root_paths, eff_cfg, allocator)
	return _finish_svelte_check(prog, opts, allocator)
}

// Zero-disk end-to-end Svelte 5 + TypeScript check over an in-memory virtual file table.
@(require_results)
check_svelte_memory :: proc(
	files: []program.Memory_File,
	root_paths: []string,
	opts: Svelte_Check_Options = DEFAULT_SVELTE_CHECK_OPTIONS,
	allocator: mem.Allocator = context.allocator,
) -> Svelte_Check_Result {
	ctx := Svelte_Preprocess_Context{
		check_svelte_runes = opts.check_svelte_runes,
		check_unused_css   = opts.check_unused_css,
		scratch_alloc      = allocator,
	}

	ambient_buf: [16]program.Memory_File
	extra_exts_buf: [16]string
	hooks_buf: [8]program.Preprocess_Hook
	eff_cfg, amb_owned, hooks_owned := _build_load_config(opts, &ctx, ambient_buf[:], extra_exts_buf[:], hooks_buf[:], allocator)
	defer {
		if amb_owned {
			delete(eff_cfg.extra_ambient_sources, allocator)
		}
		if hooks_owned {
			delete(eff_cfg.preprocessors, allocator)
		}
	}

	prog, _ := program.program_load_memory(files, root_paths, eff_cfg, allocator)
	return _finish_svelte_check(prog, opts, allocator)
}

// =============================================================================
// Internal Preprocessing & Diagnostic Remapping Pipeline
// =============================================================================

@(private = "file", require_results)
_build_load_config :: proc(
	opts: Svelte_Check_Options,
	ctx: ^Svelte_Preprocess_Context,
	ambient_buf: []program.Memory_File,
	extra_exts_buf: []string,
	hooks_buf: []program.Preprocess_Hook,
	allocator: mem.Allocator,
) -> (
	cfg: program.Load_Config,
	ambient_heap_owned: bool,
	hooks_heap_owned: bool,
) {
	cfg = opts.load

	// Ensure `.svelte` is included in `extra_source_extensions` without duplicating caller entries.
	ext_n := 0
	has_svelte := false
	for ext in cfg.extra_source_extensions {
		if ext_n < len(extra_exts_buf) {
			extra_exts_buf[ext_n] = ext
			ext_n += 1
		}
		if _eq_ascii_ci(ext, ".svelte") {
			has_svelte = true
		}
	}
	if !has_svelte && ext_n < len(extra_exts_buf) {
		extra_exts_buf[ext_n] = ".svelte"
		ext_n += 1
	}
	cfg.extra_source_extensions = extra_exts_buf[:ext_n]

	// Inject embedded Svelte 5 ambient prelude while preserving any caller-supplied ambient sources.
	if opts.include_prelude {
		already := false
		for amb in cfg.extra_ambient_sources {
			if amb.path == SVELTE5_PRELUDE_PATH {
				already = true
				break
			}
		}
		if !already {
			needed := len(cfg.extra_ambient_sources) + 1
			prelude_file := program.Memory_File{
				path    = SVELTE5_PRELUDE_PATH,
				content = SVELTE5_PRELUDE_DTS,
			}
			if needed <= len(ambient_buf) {
				copy(ambient_buf[:len(cfg.extra_ambient_sources)], cfg.extra_ambient_sources)
				ambient_buf[len(cfg.extra_ambient_sources)] = prelude_file
				cfg.extra_ambient_sources = ambient_buf[:needed]
			} else if merged, merr := make([]program.Memory_File, needed, allocator); merr == .None {
				copy(merged[:len(cfg.extra_ambient_sources)], cfg.extra_ambient_sources)
				merged[len(cfg.extra_ambient_sources)] = prelude_file
				cfg.extra_ambient_sources = merged
				ambient_heap_owned = true
			}
		}
	}

	// Append Svelte hook to `preprocessors` while preserving any caller `preprocess_file` & `preprocessors`.
	svelte_hook := svelte_preprocess_hook(ctx)
	need_hooks := len(cfg.preprocessors) + 1
	if need_hooks <= len(hooks_buf) {
		copy(hooks_buf[:len(cfg.preprocessors)], cfg.preprocessors)
		hooks_buf[len(cfg.preprocessors)] = svelte_hook
		cfg.preprocessors = hooks_buf[:need_hooks]
	} else if merged, herr := make([]program.Preprocess_Hook, need_hooks, allocator); herr == .None {
		copy(merged[:len(cfg.preprocessors)], cfg.preprocessors)
		merged[len(cfg.preprocessors)] = svelte_hook
		cfg.preprocessors = merged
		hooks_heap_owned = true
	}

	return cfg, ambient_heap_owned, hooks_heap_owned
}

// Thread-safe preprocessor invoked concurrently across wave workers (and serially on small waves).
@(private = "file")
_svelte_preprocess_file :: proc(
	user_data: rawptr,
	path: string,
	raw_text: string,
	source_id: sp.Source_Id,
	worker_arena: ^arena.Arena,
	diags: ^diag.Diag_Bag,
) -> program.Preprocess_File_Result {
	ctx := (^Svelte_Preprocess_Context)(user_data)
	if ctx == nil || worker_arena == nil {
		return {}
	}
	scratch := ctx.scratch_alloc if ctx.scratch_alloc.procedure != nil else arena.allocator(worker_arena)

	// Standalone `.svelte.ts` / `.svelte.js` rune modules: validate Svelte rune placement rules,
	// then let `program` parse and check the file normally as standard TypeScript/JavaScript.
	if ctx.check_svelte_runes && (_ends_with_ascii_ci(path, ".svelte.ts") || _ends_with_ascii_ci(path, ".svelte.js")) {
		desc := source.descriptor_ts(.Module) if _ends_with_ascii_ci(path, ".svelte.ts") else source.descriptor_js(.Module)
		desc.host = .Svelte
		desc.features += {.Svelte_Runes}
		if sf_val, sf_err := source.from_string(source_id, path, raw_text, desc); sf_err == nil {
			mod_bag: diag.Diag_Bag
			if diag.bag_init(&mod_bag, diag.Bag_Options{unlimited = true}, scratch) == .None {
				defer diag.bag_destroy(&mod_bag)
				_ = svelte.analyze_svelte_module(worker_arena, &sf_val, &mod_bag, svelte.Semantic_Options{
					check_runes      = true,
					check_unused_css = false,
				})
				// Forward only Svelte-specific diagnostics (H5xxx); TS syntax/type errors come from `program`+`checker`.
				if diags != nil {
					for d in mod_bag.items {
						if svelte.is_svelte_diag_code(d.code) {
							diag.bag_push(diags, d)
						}
					}
				}
			}
		}
		return program.Preprocess_File_Result{handled = false}
	}

	if !_ends_with_ascii_ci(path, ".svelte") {
		return program.Preprocess_File_Result{handled = false}
	}

	svelte_desc := source.Source_Descriptor{
		language    = .TypeScript,
		module_kind = .Module,
		extension   = .Svelte,
		host        = .Svelte,
		features    = {.TypeScript, .Svelte_Runes},
	}

	sf_val, sf_err := source.from_string(source_id, path, raw_text, svelte_desc)
	if sf_err != nil {
		if diags != nil {
			diag.bag_push(diags, diag.Diagnostic{
				span      = sp.SPAN_EMPTY,
				source_id = source_id,
				code      = svelte.DIAG_H_SVELTE_FILE_TOO_LARGE,
				severity  = .Error,
				tag       = "svelte.file_too_large",
				expected  = "svelte component within size limit",
				found     = path,
			})
		}
		return program.Preprocess_File_Result{handled = true, failed = true}
	}

	// 1. Parse `.svelte` SFC (markup + embedded `<script>`/`<style>`).
	pres := svelte.parse(worker_arena, &sf_val, diags, svelte.SVELTE_OPTIONS_DEFAULT)
	if pres.oom_hit || pres.doc == nil {
		return program.Preprocess_File_Result{handled = true, failed = true}
	}

	// 2. Analyze Svelte 5 semantics (runes, `$store` subscriptions, scoped CSS matching).
	sem_opts := svelte.Semantic_Options{
		check_runes      = ctx.check_svelte_runes,
		check_unused_css = ctx.check_unused_css,
	}
	sres := svelte.analyze(worker_arena, pres.doc, &sf_val, diags, sem_opts)
	if sres.oom_hit {
		return program.Preprocess_File_Result{handled = true, failed = true}
	}

	// 3. Lower Svelte 5 AST into pure TypeScript + sorted byte-span map.
	lres := lower_svelte_to_ts(worker_arena, pres.doc, raw_text, sres.model, scratch, diags, source_id)
	if lres.oom_hit {
		return program.Preprocess_File_Result{handled = true, failed = true}
	}

	// Store per-file Svelte metadata in `worker_arena` so it outlives wave parsing alongside `Program`.
	sfd, sfd_err := arena.alloc_clone(worker_arena, Svelte_File_Data{
		raw_text      = raw_text,
		doc           = pres.doc,
		sem           = sres.model,
		span_map      = lres.span_map,
		is_runes_mode = lres.is_runes_mode,
		has_generics  = lres.has_generics,
	})
	if sfd_err != nil || sfd == nil {
		return program.Preprocess_File_Result{handled = true, failed = true}
	}

	// Lowered output is always pure TypeScript (no JSX), even for JS `<script>` components,
	// because synthetic type assertions (`as ...`) and helper types are emitted in pure TS.
	ts_desc := source.descriptor_ts(.Module)
	ts_desc.host = .Svelte
	ts_desc.features += {.Svelte_Runes}

	return program.Preprocess_File_Result{
		virtual_text = lres.ts_text,
		desc         = ts_desc,
		user_data    = sfd,
		handled      = true,
		failed       = false,
	}
}

@(private = "file", require_results)
_finish_svelte_check :: proc(
	prog: ^program.Program,
	opts: Svelte_Check_Options,
	allocator: mem.Allocator,
) -> Svelte_Check_Result {
	res := Svelte_Check_Result{
		prog      = prog,
		allocator = allocator,
	}

	if prog == nil {
		return res
	}

	raw_diags: diag.Diag_Bag
	if diag.bag_init(&raw_diags, diag.Bag_Options{unlimited = true}, allocator) != .None {
		program.program_destroy(prog)
		res.prog = nil
		return res
	}
	defer diag.bag_destroy(&raw_diags)

	_, stats := checker.check_program_parallel(prog, &raw_diags, opts.pool, allocator)
	res.stats = stats

	if diag.bag_init(&res.diags, diag.Bag_Options{unlimited = true}, allocator) != .None {
		program.program_destroy(prog)
		res.prog = nil
		return res
	}
	res.diags.owns_cloned_strings = true

	_remap_and_filter_diags(prog, &raw_diags, &res.diags, allocator)
	diag.bag_sort_and_dedup(&res.diags)

	res.has_errors = diag.bag_has_errors(&res.diags)
	res.ok = !res.has_errors
	return res
}

@(private = "file", require_results)
_remap_single_svelte_diag :: proc "contextless" (
	sfd: ^Svelte_File_Data,
	d: diag.Diagnostic,
) -> (
	remapped: diag.Diagnostic,
	keep: bool,
) {
	// Native Svelte parse/semantic/CSS diagnostics (H5000..H5299) already use `.svelte` offsets.
	if svelte.is_svelte_diag_code(d.code) {
		return d, true
	}

	// Program-level module resolution / I/O diagnostics are never dropped even if span is empty.
	is_program_diag := d.code == diag.DIAG_T_CANNOT_FIND_MODULE ||
		d.code == diag.DIAG_T_CANNOT_FIND_TYPE_DEF ||
		d.code == diag.DIAG_T_CANNOT_FIND_LIB

	remapped = d
	if is_program_diag {
		if sp.is_valid(d.span) && !sp.is_empty(d.span) {
			if orig, mapped := span_map_to_original(&sfd.span_map, d.span); mapped {
				remapped.span = orig
			}
		}
		return remapped, true
	}

	if span_map_is_ignored(&sfd.span_map, d.span) {
		return {}, false
	}
	orig, mapped := span_map_to_original(&sfd.span_map, d.span)
	if !mapped {
		return {}, false
	}
	remapped.span = orig
	return remapped, true
}

@(private = "file")
_remap_and_filter_diags :: proc(
	prog: ^program.Program,
	raw_diags: ^diag.Diag_Bag,
	out_diags: ^diag.Diag_Bag,
	allocator: mem.Allocator,
) {
	if raw_diags == nil || len(raw_diags.items) == 0 {
		return
	}

	// Build O(1) lookup from Source_Id -> ^Svelte_File_Data for preprocessed `.svelte` files.
	sid_map, m_err := make(map[sp.Source_Id]^Svelte_File_Data, 16, allocator)
	if m_err != .None {
		// Allocation fallback: forward diagnostics unmapped rather than silently losing them.
		for d in raw_diags.items {
			diag.bag_push(out_diags, d)
		}
		return
	}
	defer delete(sid_map)

	for meta in prog.files {
		if meta.user_data != nil && meta.user_data_host == .Svelte && meta.sf != nil {
			sid_map[meta.sf.id] = (^Svelte_File_Data)(meta.user_data)
		}
	}

	for d in raw_diags.items {
		sfd, is_svelte := sid_map[d.source_id]
		if !is_svelte || sfd == nil {
			diag.bag_push(out_diags, d)
			continue
		}

		remapped, keep := _remap_single_svelte_diag(sfd, d)
		if !keep {
			continue
		}

		prev_len := len(out_diags.items)
		diag.bag_push(out_diags, remapped)
		if len(out_diags.items) > prev_len {
			stored := &out_diags.items[len(out_diags.items) - 1]
			for &lbl in stored.labels {
				if lbl_sfd, ok := sid_map[lbl.source_id]; ok && lbl_sfd != nil {
					if orig_lbl, mapped := span_map_to_original(&lbl_sfd.span_map, lbl.span); mapped {
						lbl.span = orig_lbl
					}
				}
			}
		}
	}
}

@(private = "file", require_results)
_eq_ascii_ci :: proc "contextless" (a, b: string) -> bool {
	if len(a) != len(b) {
		return false
	}
	for i in 0 ..< len(a) {
		ca := a[i]
		cb := b[i]
		if ca >= 'A' && ca <= 'Z' {
			ca += 32
		}
		if cb >= 'A' && cb <= 'Z' {
			cb += 32
		}
		if ca != cb {
			return false
		}
	}
	return true
}

@(private = "file", require_results)
_ends_with_ascii_ci :: proc "contextless" (s, suffix: string) -> bool {
	if len(s) < len(suffix) {
		return false
	}
	return _eq_ascii_ci(s[len(s) - len(suffix):], suffix)
}
