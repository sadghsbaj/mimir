#+vet explicit-allocators
package astro_check

import "core:mem"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import astro "../../astro"
import binder "mimir_check:binder"
import checker "mimir_check:checker"
import program "mimir_check:program"

@(rodata)
ASTRO_SOURCE_EXTENSIONS := [1]string{".astro"}

// Per-`.astro` file metadata stored in `Program_File_Meta.user_data` (arena-owned by Program,
// tagged with `Program_File_Meta.user_data_host == .Astro`).
Astro_File_Data :: struct {
	raw_text:             string,
	doc:                  ^astro.Document,
	sem:                  ^astro.Semantic_Model,
	span_map:             Span_Map,
	has_props:            bool,
	has_generic_props:    bool,
	has_get_static_paths: bool,
}

// Reusable, thread-safe context for `astro_preprocess_hook` in single- or multi-host programs.
Astro_Preprocess_Context :: struct {
	check_astro_directives: bool,
	check_unused_css:       bool,
	scratch_alloc:          mem.Allocator,
}

// Configuration for Astro + TypeScript end-to-end project checking.
Astro_Check_Options :: struct {
	load:                   program.Load_Config,
	pool:                   checker.Check_Pool_Options,
	check_astro_directives: bool, // Validate Astro directive/frontmatter semantics (H5750..H5849)
	check_unused_css:       bool, // Report unused scoped `<style>` selectors (H5850..H5899)
	include_prelude:        bool, // Inject embedded Astro ambient `.d.ts` prelude
}

// Canonical compile-time default options.
DEFAULT_ASTRO_CHECK_OPTIONS :: Astro_Check_Options{
	load                   = program.DEFAULT_LOAD_CONFIG,
	pool                   = checker.DEFAULT_CHECK_POOL_OPTIONS,
	check_astro_directives = true,
	check_unused_css       = true,
	include_prelude        = true,
}

// Return canonical `Astro_Check_Options` with strict-first TS compiler defaults.
@(require_results)
default_astro_check_options :: proc "contextless" () -> Astro_Check_Options {
	return Astro_Check_Options{
		load                   = program.default_load_config(),
		pool                   = checker.DEFAULT_CHECK_POOL_OPTIONS,
		check_astro_directives = true,
		check_unused_css       = true,
		include_prelude        = true,
	}
}

// Complete output of checking an Astro + TypeScript project.
// Caller MUST release via `astro_check_result_destroy(&res)`.
Astro_Check_Result :: struct {
	prog:       ^program.Program,
	diags:      diag.Diag_Bag,
	stats:      checker.Check_Pool_Stats,
	allocator:  mem.Allocator,
	has_errors: bool,
	ok:         bool,
}

// Release all memory owned by `res` and zero `res^`. Safe no-op on nil.
astro_check_result_destroy :: proc(res: ^Astro_Check_Result) {
	if res == nil {
		return
	}
	diag.bag_destroy(&res.diags)
	if res.prog != nil {
		program.program_destroy(res.prog)
	}
	res^ = {}
}

// Return a `program.Preprocess_Hook` for wiring `.astro` parsing/lowering into any multi-host
// `program.Load_Config.preprocessors` pipeline (e.g. mixed `.ts` + `.svelte` + `.astro` projects).
@(require_results)
astro_preprocess_hook :: proc "contextless" (ctx: ^Astro_Preprocess_Context) -> program.Preprocess_Hook {
	return program.Preprocess_Hook{
		proc_     = _astro_preprocess_file,
		user_data = ctx,
	}
}

// Retrieve the arena-owned `^Astro_File_Data` for an `.astro` file in `prog`, if present.
@(require_results)
astro_file_data :: proc "contextless" (
	prog: ^program.Program,
	file_id: binder.File_Id,
) -> (
	^Astro_File_Data,
	bool,
) {
	meta, ok := program.program_file_by_id(prog, file_id)
	if !ok || meta == nil || meta.user_data == nil || meta.user_data_host != .Astro {
		return nil, false
	}
	return (^Astro_File_Data)(meta.user_data), true
}

// Resolve original file path and source text for `source_id` in `prog` (returns original `.astro`
// source for preprocessed components and normal `sf.text` for other files).
@(require_results)
astro_original_source :: proc "contextless" (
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
			if meta.user_data != nil && meta.user_data_host == .Astro {
				afd := (^Astro_File_Data)(meta.user_data)
				return meta.path, afd.raw_text, true
			}
			return meta.path, meta.sf.text, true
		}
	}
	return "", "", false
}

// Remap and filter a single diagnostic `d` against `prog`'s preprocessed `.astro` span maps.
// Non-`.astro` diagnostics and native Astro diagnostics (`H5600..H5899`) are returned verbatim with `keep = true`.
// Secondary labels are NOT mutated in place (clone via `diag.bag_push` first if mutating labels).
@(require_results)
astro_remap_diag :: proc "contextless" (
	prog: ^program.Program,
	d: diag.Diagnostic,
) -> (
	remapped: diag.Diagnostic,
	keep: bool,
) {
	if prog == nil {
		return d, true
	}
	afd: ^Astro_File_Data
	for meta in prog.files {
		if meta.sf != nil && meta.sf.id == d.source_id {
			if meta.user_data != nil && meta.user_data_host == .Astro {
				afd = (^Astro_File_Data)(meta.user_data)
			}
			break
		}
	}
	if afd == nil {
		return d, true
	}
	return _remap_single_astro_diag(afd, d, prog.options.check_js)
}

// Load a `tsconfig.json` project (discovering `.ts`/`.tsx`/`.mts`/`.cts` AND `.astro` files),
// lower `.astro` components in parallel, and run multi-threaded TypeScript + Astro checking.
@(require_results)
check_astro_tsconfig :: proc(
	tsconfig_path: string,
	opts: Astro_Check_Options = DEFAULT_ASTRO_CHECK_OPTIONS,
	allocator: mem.Allocator = context.allocator,
) -> Astro_Check_Result {
	ctx := Astro_Preprocess_Context{
		check_astro_directives = opts.check_astro_directives,
		check_unused_css       = opts.check_unused_css,
		scratch_alloc          = allocator,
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
	return _finish_astro_check(prog, opts, allocator)
}

// Load and check explicit root files (`.ts`, `.astro`, etc.) and their transitive imports.
@(require_results)
check_astro_files :: proc(
	root_paths: []string,
	opts: Astro_Check_Options = DEFAULT_ASTRO_CHECK_OPTIONS,
	allocator: mem.Allocator = context.allocator,
) -> Astro_Check_Result {
	ctx := Astro_Preprocess_Context{
		check_astro_directives = opts.check_astro_directives,
		check_unused_css       = opts.check_unused_css,
		scratch_alloc          = allocator,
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
	return _finish_astro_check(prog, opts, allocator)
}

// Zero-disk end-to-end Astro + TypeScript check over an in-memory virtual file table.
@(require_results)
check_astro_memory :: proc(
	files: []program.Memory_File,
	root_paths: []string,
	opts: Astro_Check_Options = DEFAULT_ASTRO_CHECK_OPTIONS,
	allocator: mem.Allocator = context.allocator,
) -> Astro_Check_Result {
	ctx := Astro_Preprocess_Context{
		check_astro_directives = opts.check_astro_directives,
		check_unused_css       = opts.check_unused_css,
		scratch_alloc          = allocator,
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
	return _finish_astro_check(prog, opts, allocator)
}

// =============================================================================
// Internal Preprocessing & Diagnostic Remapping Pipeline
// =============================================================================

@(private = "file", require_results)
_build_load_config :: proc(
	opts: Astro_Check_Options,
	ctx: ^Astro_Preprocess_Context,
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

	// Ensure `.astro` is included in `extra_source_extensions` without duplicating caller entries.
	ext_n := 0
	has_astro := false
	for ext in cfg.extra_source_extensions {
		if ext_n < len(extra_exts_buf) {
			extra_exts_buf[ext_n] = ext
			ext_n += 1
		}
		if _eq_ascii_ci(ext, ".astro") {
			has_astro = true
		}
	}
	if !has_astro && ext_n < len(extra_exts_buf) {
		extra_exts_buf[ext_n] = ".astro"
		ext_n += 1
	}
	cfg.extra_source_extensions = extra_exts_buf[:ext_n]

	// Inject embedded Astro ambient prelude while preserving any caller-supplied ambient sources.
	if opts.include_prelude {
		already := false
		for amb in cfg.extra_ambient_sources {
			if amb.path == ASTRO_PRELUDE_PATH {
				already = true
				break
			}
		}
		if !already {
			needed := len(cfg.extra_ambient_sources) + 1
			prelude_file := program.Memory_File{
				path    = ASTRO_PRELUDE_PATH,
				content = ASTRO_PRELUDE_DTS,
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

	// Append Astro hook to `preprocessors` while preserving any caller `preprocess_file` & `preprocessors`.
	astro_hook := astro_preprocess_hook(ctx)
	need_hooks := len(cfg.preprocessors) + 1
	if need_hooks <= len(hooks_buf) {
		copy(hooks_buf[:len(cfg.preprocessors)], cfg.preprocessors)
		hooks_buf[len(cfg.preprocessors)] = astro_hook
		cfg.preprocessors = hooks_buf[:need_hooks]
	} else if merged, herr := make([]program.Preprocess_Hook, need_hooks, allocator); herr == .None {
		copy(merged[:len(cfg.preprocessors)], cfg.preprocessors)
		merged[len(cfg.preprocessors)] = astro_hook
		cfg.preprocessors = merged
		hooks_heap_owned = true
	}

	return cfg, ambient_heap_owned, hooks_heap_owned
}

@(private = "file", require_results)
_is_fatal_astro_parse_code :: proc "contextless" (code: diag.Diag_Code) -> bool {
	switch code {
	case astro.DIAG_H_ASTRO_FILE_TOO_LARGE,
	     astro.DIAG_H_ASTRO_UNCLOSED_FRONTMATTER,
	     astro.DIAG_H_ASTRO_MISSING_FRONTMATTER_OPEN,
	     astro.DIAG_H_ASTRO_DEPTH_LIMIT,
	     astro.DIAG_H_ASTRO_RECOVERY_LIMIT,
	     diag.DIAG_X_ENGINE_OOM:
		return true
	}
	return false
}

// Thread-safe preprocessor invoked concurrently across wave workers (and serially on small waves).
@(private = "file")
_astro_preprocess_file :: proc(
	user_data: rawptr,
	path: string,
	raw_text: string,
	source_id: sp.Source_Id,
	worker_arena: ^arena.Arena,
	diags: ^diag.Diag_Bag,
) -> program.Preprocess_File_Result {
	ctx := (^Astro_Preprocess_Context)(user_data)
	if ctx == nil || worker_arena == nil {
		return {}
	}

	if !_ends_with_ascii_ci(path, ".astro") {
		return program.Preprocess_File_Result{handled = false}
	}

	astro_desc := source.Source_Descriptor{
		language    = .TypeScript,
		module_kind = .Module,
		extension   = .Astro,
		host        = .Astro,
		features    = {.TypeScript, .Embedded_Script},
	}

	sf_val, sf_err := source.from_string(source_id, path, raw_text, astro_desc)
	if sf_err != nil {
		if diags != nil {
			diag.bag_push(diags, diag.Diagnostic{
				span      = sp.SPAN_EMPTY,
				source_id = source_id,
				code      = astro.DIAG_H_ASTRO_FILE_TOO_LARGE,
				severity  = .Error,
				flags     = {.Fatal},
				tag       = "astro.file_too_large",
				expected  = "astro component within size limit",
				found     = path,
			})
		}
		return program.Preprocess_File_Result{desc = astro_desc, handled = true, failed = true}
	}

	// 1. Parse `.astro` component (frontmatter TS + template markup + embedded `<script>`/`<style>`).
	diag_before := len(diags.items) if diags != nil else 0
	pres := astro.parse(worker_arena, &sf_val, diags, astro.ASTRO_OPTIONS_DEFAULT)
	if pres.oom_hit || pres.doc == nil {
		return program.Preprocess_File_Result{desc = astro_desc, handled = true, failed = true}
	}

	// Bail out ONLY on fatal `.astro` structural parse errors to avoid cascading synthetic TS noise
	// (such as JS parser errors emitted while scanning unclosed frontmatter past markup).
	// Embedded JS/TS syntax errors inside properly closed frontmatter/scripts carry `.Fatal` from
	// Fail_Fast mode and MUST NOT trigger this bailout (they must be preserved alongside template errors).
	if diags != nil {
		fatal_idx := -1
		for idx := diag_before; idx < len(diags.items); idx += 1 {
			d := diags.items[idx]
			if _is_fatal_astro_parse_code(d.code) || (astro.is_astro_diag_code(d.code) && .Fatal in d.flags) {
				fatal_idx = idx
				break
			}
		}
		if fatal_idx >= 0 {
			// Retain only native Astro diagnostics from this parse, dropping secondary embedded JS errors.
			w := diag_before
			for idx := diag_before; idx < len(diags.items); idx += 1 {
				item := &diags.items[idx]
				if astro.is_astro_diag_code(item.code) || item.code == diag.DIAG_X_ENGINE_OOM {
					if w != idx {
						diags.items[w] = item^
					}
					w += 1
				} else {
					#partial switch item.severity {
					case .Error:
						if diags.error_count > 0 {
							diags.error_count -= 1
						}
					case .Warning:
						if diags.warning_count > 0 {
							diags.warning_count -= 1
						}
					}
					if diags.owns_cloned_strings {
						diag.diag_destroy_cloned(item, diags.allocator)
					}
				}
			}
			resize(&diags.items, w)
			if !diags.unlimited && diags.max_diagnostics > 0 && u32(w) < diags.max_diagnostics {
				diags.truncated = false
			}
			// Register `Astro_File_Data` with an empty virtual TS buffer (instead of `failed = true`)
			// so `prog.files` keeps the original `.astro` path & raw text for exact filename/line:col
			// formatting on fatal Astro diagnostics (e.g. unclosed/missing frontmatter) without any
			// cascading synthetic TS errors.
			if afd, afd_err := arena.alloc_clone(worker_arena, Astro_File_Data{
				raw_text = raw_text,
				doc      = pres.doc,
			}); afd_err == nil && afd != nil {
				ts_desc := source.descriptor_ts(.Module)
				ts_desc.host = .Astro
				ts_desc.extension = .Astro
				return program.Preprocess_File_Result{
					virtual_text = "",
					desc         = ts_desc,
					user_data    = afd,
					handled      = true,
					failed       = false,
				}
			}
			return program.Preprocess_File_Result{desc = astro_desc, handled = true, failed = true}
		}
	}

	// 2. Analyze Astro semantics (directives, frontmatter rules, scoped CSS unused-selector matching).
	sem_opts := astro.Semantic_Options{
		check_directives = ctx.check_astro_directives,
		check_unused_css = ctx.check_unused_css,
	}
	sres := astro.analyze(worker_arena, pres.doc, &sf_val, diags, sem_opts)
	if sres.oom_hit {
		return program.Preprocess_File_Result{desc = astro_desc, handled = true, failed = true}
	}

	// 3. Lower Astro AST into pure TypeScript + sorted byte-span map.
	scratch := ctx.scratch_alloc if ctx.scratch_alloc.procedure != nil else arena.allocator(worker_arena)
	lres := lower_astro_to_ts(worker_arena, pres.doc, raw_text, path, scratch, sres.model, diags, source_id)
	if lres.oom_hit {
		return program.Preprocess_File_Result{desc = astro_desc, handled = true, failed = true}
	}

	// Store per-file Astro metadata in `worker_arena` so it outlives wave parsing alongside `Program`.
	afd, afd_err := arena.alloc_clone(worker_arena, Astro_File_Data{
		raw_text             = raw_text,
		doc                  = pres.doc,
		sem                  = sres.model,
		span_map             = lres.span_map,
		has_props            = lres.has_props,
		has_generic_props    = lres.has_generic_props,
		has_get_static_paths = lres.has_get_static_paths,
	})
	if afd_err != nil || afd == nil {
		return program.Preprocess_File_Result{desc = astro_desc, handled = true, failed = true}
	}

	ts_desc := source.descriptor_ts(.Module)
	ts_desc.host = .Astro
	ts_desc.extension = .Astro

	return program.Preprocess_File_Result{
		virtual_text = lres.ts_text,
		desc         = ts_desc,
		user_data    = afd,
		handled      = true,
		failed       = false,
	}
}

@(private = "file", require_results)
_finish_astro_check :: proc(
	prog: ^program.Program,
	opts: Astro_Check_Options,
	allocator: mem.Allocator,
) -> Astro_Check_Result {
	res := Astro_Check_Result{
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
_is_suppressed_astro_ts_diag :: proc "contextless" (d: diag.Diagnostic) -> bool {
	// Suppress TS1108 (`return` outside function) — top-level `return` is valid in Astro frontmatter;
	// also suppress isolated-modules / JSX duplicate-attr noise if ever emitted by downstream passes.
	if d.code == diag.DIAG_P_UNEXPECTED_RETURN || d.code == diag.DIAG_S_ILLEGAL_RETURN {
		return true
	}
	if d.tag == "isolated_modules" || d.tag == "jsx_duplicate_attribute" {
		return true
	}
	return false
}

@(private = "file", require_results)
_is_parse_diag_code :: proc "contextless" (code: diag.Diag_Code) -> bool {
	return u16(code) >= 1000 && u16(code) < 2000
}

// Return true iff `span` lies within the body of an explicit `<script is:inline>` block.
// Matching `@astrojs/astro2tsx`, `<script is:inline>` bodies are plain inline JS and are not
// strict-TS-checked unless `checkJs: true` (while `define:vars` on the opening tag IS always checked).
@(private = "file", require_results)
_span_in_explicit_inline_script_body :: proc "contextless" (doc: ^astro.Document, span: sp.Span) -> bool {
	if doc == nil || !sp.is_valid(span) {
		return false
	}
	for sb in doc.scripts {
		if sb == nil || !sb.is_inline_explicit || !sp.is_valid(sb.body_span) || sp.is_empty(sb.body_span) {
			continue
		}
		if span.start >= sb.body_span.start && span.end <= sb.body_span.end {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_remap_single_astro_diag :: proc "contextless" (
	afd: ^Astro_File_Data,
	d: diag.Diagnostic,
	check_js: bool = false,
) -> (
	remapped: diag.Diagnostic,
	keep: bool,
) {
	// Native Astro parse/semantic/CSS diagnostics (H5600..H5899) already use `.astro` offsets.
	if astro.is_astro_diag_code(d.code) {
		return d, true
	}

	// Embedded JS/TS/CSS diagnostics emitted during `astro.parse` or lowering (`.Host_Span_Adjusted`)
	// already use `.astro` offsets; suppress TS type/check errors inside `<script is:inline>` bodies
	// when `!check_js` (preserving JS syntax errors).
	if .Host_Span_Adjusted in d.flags {
		if !check_js && !_is_parse_diag_code(d.code) && _span_in_explicit_inline_script_body(afd.doc, d.span) {
			return {}, false
		}
		return d, true
	}

	// Program-level module resolution / lib diagnostics are never dropped even if span is empty
	// (except imports inside unchecked `<script is:inline>` bodies when `!check_js`).
	is_program_diag := d.code == diag.DIAG_T_CANNOT_FIND_MODULE ||
		d.code == diag.DIAG_T_CANNOT_FIND_TYPE_DEF ||
		d.code == diag.DIAG_T_CANNOT_FIND_LIB

	remapped = d
	if is_program_diag {
		if sp.is_valid(d.span) && !sp.is_empty(d.span) {
			if orig, mapped := span_map_to_original(&afd.span_map, d.span); mapped {
				if !check_js && _span_in_explicit_inline_script_body(afd.doc, orig) {
					return {}, false
				}
				remapped.span = orig
			}
		}
		return remapped, true
	}

	if _is_suppressed_astro_ts_diag(d) {
		return {}, false
	}
	if span_map_is_ignored(&afd.span_map, d.span) {
		return {}, false
	}
	orig, mapped := span_map_to_original(&afd.span_map, d.span)
	if !mapped {
		return {}, false
	}
	if !check_js && !_is_parse_diag_code(d.code) && _span_in_explicit_inline_script_body(afd.doc, orig) {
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

	// Build O(1) lookup from Source_Id -> ^Astro_File_Data for preprocessed `.astro` files.
	sid_map, m_err := make(map[sp.Source_Id]^Astro_File_Data, 16, allocator)
	if m_err != .None {
		for d in raw_diags.items {
			diag.bag_push(out_diags, d)
		}
		return
	}
	defer delete(sid_map)

	for meta in prog.files {
		if meta.user_data != nil && meta.user_data_host == .Astro && meta.sf != nil {
			sid_map[meta.sf.id] = (^Astro_File_Data)(meta.user_data)
		}
	}

	for d in raw_diags.items {
		afd, is_astro := sid_map[d.source_id]
		if !is_astro || afd == nil {
			diag.bag_push(out_diags, d)
			continue
		}

		remapped, keep := _remap_single_astro_diag(afd, d, prog.options.check_js)
		if !keep {
			continue
		}

		prev_len := len(out_diags.items)
		diag.bag_push(out_diags, remapped)
		already_host_span := astro.is_astro_diag_code(d.code) || .Host_Span_Adjusted in d.flags
		if !already_host_span && len(out_diags.items) > prev_len {
			stored := &out_diags.items[len(out_diags.items) - 1]
			for &lbl in stored.labels {
				if lbl_afd, ok := sid_map[lbl.source_id]; ok && lbl_afd != nil {
					if orig_lbl, mapped := span_map_to_original(&lbl_afd.span_map, lbl.span); mapped {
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
