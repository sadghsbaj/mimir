#+vet explicit-allocators
package fuzz

import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "mimir:arena"
import "mimir:ast"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import "mimir:str"
import "mimir:syntax"
import binder "mimir_check:binder"
import checker "mimir_check:checker"
import libs "mimir_check:libs"
import program "mimir_check:program"
import resolver "mimir_check:resolver"
import tsconfig "mimir_check:tsconfig"
import ct "mimir_check:types"
import workspace "../../workspace"

MAX_SCHEMA_LOWER_DEPTH :: 12

// Parsed CLI/API target specification before loading.
Raw_Target :: struct {
	file_path:   string,
	export_name: string,
	mode:        Fuzz_Target_Mode,
}

@(private = "file")
_JSDoc_Param_Hint :: struct {
	name:        string,
	has_min:     bool,
	min_val:     f64,
	has_max:     bool,
	max_val:     f64,
	has_min_len: bool,
	min_len:     int,
	has_max_len: bool,
	max_len:     int,
	pattern:     string,
	force_int:   bool,
}

@(private = "file")
_JSDoc_Hints :: struct {
	has_mimir_fuzz: bool,
	allow_throws:   string,
	has_runs:       bool,
	runs:           int,
	time_ms:        int,
	params:         [dynamic]_JSDoc_Param_Hint,
}

// Check whether a normalized path belongs to workspace runtime code (NOT node_modules, NOT .d.ts).
@(require_results)
is_workspace_runtime_file :: proc(meta: program.Program_File_Meta) -> bool {
	is_json := strings.has_suffix(meta.path, ".json")
	if meta.kind == .Lib || (!is_json && meta.is_declaration_file) || meta.is_external_lib {
		return false
	}
	if len(meta.path) == 0 {
		return false
	}
	if strings.contains(meta.path, "/node_modules/") || strings.contains(meta.path, "\\node_modules\\") {
		return false
	}
	if strings.has_suffix(meta.path, ".d.ts") ||
		strings.has_suffix(meta.path, ".d.mts") ||
		strings.has_suffix(meta.path, ".d.cts") {
		return false
	}
	return true
}

// Resolve `raw_path` relative to `base_dir` via `os.get_absolute_path`, falling back to lexical
// `filepath.clean` against an absolute base directory when the target does not yet exist (ENOENT).
@(private = "package", require_results)
_resolve_abs_or_clean_path :: proc(
	base_dir: string,
	raw_path: string,
	allocator: mem.Allocator,
) -> (
	string,
	bool,
) {
	if len(raw_path) == 0 {
		return "", false
	}
	if filepath.is_abs(raw_path) {
		if p, err := os.get_absolute_path(raw_path, allocator); err == nil {
			return p, true
		}
		cl, cl_err := filepath.clean(raw_path, allocator)
		if cl_err != .None {
			return "", false
		}
		return cl, true
	}

	eff_base := base_dir if len(base_dir) > 0 else "."
	abs_base := eff_base
	owns_abs_base := false
	defer if owns_abs_base {
		delete(abs_base, allocator)
	}
	if !filepath.is_abs(eff_base) {
		if ab, err := os.get_absolute_path(eff_base, allocator); err == nil {
			abs_base = ab
			owns_abs_base = true
		} else if cwd, cerr := os.get_working_directory(allocator); cerr == nil {
			defer delete(cwd, allocator)
			if j, jerr := os.join_path({cwd, eff_base}, allocator); jerr == .None {
				defer delete(j, allocator)
				if cl, cl_err := filepath.clean(j, allocator); cl_err == .None {
					abs_base = cl
					owns_abs_base = true
				}
			}
		}
	}

	joined, jerr := os.join_path({abs_base, raw_path}, allocator)
	if jerr != .None {
		return "", false
	}
	defer delete(joined, allocator)

	if p, err := os.get_absolute_path(joined, allocator); err == nil {
		return p, true
	}
	cl, cl_err := filepath.clean(joined, allocator)
	if cl_err != .None {
		return "", false
	}
	return cl, true
}

// Parse a single target string (`path/file.ts#exportName` -> Mode A, else path/file -> Mode B).
// Uses last_index_byte('#') so directory paths containing '#' still parse cleanly.
@(require_results)
parse_target_arg :: proc(
	raw: string,
	base_dir: string,
	allocator: mem.Allocator,
) -> (
	res: Raw_Target,
	ok: bool,
) {
	if len(raw) == 0 {
		return {}, false
	}
	hash_idx := strings.last_index_byte(raw, '#')
	raw_path := raw
	export_name := ""
	mode := Fuzz_Target_Mode.Property_File
	if hash_idx >= 0 {
		// Only treat '#' as export separator if it appears after the last path separator.
		last_slash := max(strings.last_index_byte(raw, '/'), strings.last_index_byte(raw, '\\'))
		if hash_idx > last_slash {
			raw_path = raw[:hash_idx]
			export_name = strings.trim_space(raw[hash_idx + 1:])
			if len(raw_path) == 0 || len(export_name) == 0 {
				return {}, false
			}
			mode = .Export_Fn
		}
	}

	abs_path, aok := _resolve_abs_or_clean_path(base_dir, raw_path, allocator)
	if !aok {
		return {}, false
	}

	exp_copy := ""
	if len(export_name) > 0 {
		ec, eerr := strings.clone(export_name, allocator)
		if eerr != .None {
			delete(abs_path, allocator)
			return {}, false
		}
		exp_copy = ec
	}
	return Raw_Target{
		file_path   = abs_path,
		export_name = exp_copy,
		mode        = mode,
	}, true
}

@(rodata)
_DISCOVER_IGNORE_GLOBS := [4]string{
	"**/node_modules/**",
	"**/dist/**",
	"**/.git/**",
	"**/.mimir/**",
}

// Discover Mode B property test files matching `patterns` under `project_root`.
// Honors `[workspace].include`, `[workspace].ignore`, and `respect_gitignore` via
// `workspace.walk_workspace` so non-JS trees (e.g. Rust `crates/`, Android `android/`)
// are pruned and never walked.
@(require_results)
discover_fuzz_files :: proc(
	project_root: string,
	patterns: []string,
	allocator: mem.Allocator,
	cache_dir: string = "",
	workspace_include: []string = nil,
	workspace_ignore: []string = nil,
	respect_gitignore: bool = true,
	walk_project_root: string = "",
) -> (
	files: [dynamic]string,
	ok: bool,
) {
	out, err := make([dynamic]string, 0, 16, allocator)
	if err != .None {
		return out, false
	}
	if len(project_root) == 0 || !os.is_directory(project_root) {
		return out, true
	}

	eff_ignore, ig_err := make([dynamic]string, 0, len(_DISCOVER_IGNORE_GLOBS) + len(workspace_ignore), allocator)
	if ig_err != .None {
		return out, false
	}
	defer delete(eff_ignore)
	for g in _DISCOVER_IGNORE_GLOBS {
		_, _ = append(&eff_ignore, g)
	}
	for wi in workspace_ignore {
		if len(wi) > 0 {
			_, _ = append(&eff_ignore, wi)
		}
	}

	eff_proj_root := walk_project_root if len(walk_project_root) > 0 else project_root
	skip_buf := [5]string{".mimir", "node_modules", ".git", "dist", cache_dir}
	skip_dirs := skip_buf[:5] if len(cache_dir) > 0 else skip_buf[:4]
	wres, werr := workspace.walk_workspace(workspace.Walk_Options{
		root_dir          = project_root,
		project_root      = eff_proj_root,
		include           = workspace_include,
		ignore            = eff_ignore[:],
		skip_rel_dirs     = skip_dirs,
		respect_gitignore = respect_gitignore,
	}, allocator)
	if werr != .None {
		return out, false
	}
	defer workspace.walk_result_destroy(&wres)

	for entry in wres.entries {
		#partial switch entry.kind {
		case .JS, .MJS, .CJS, .TS, .MTS, .CTS:
		case:
			continue
		}
		matched := false
		for pat in patterns {
			if workspace.glob_match(pat, entry.rel_path) {
				matched = true
				break
			}
		}
		if !matched {
			continue
		}
		cloned, cerr := strings.clone(entry.abs_path, allocator)
		if cerr != .None {
			continue
		}
		if _, aerr := append(&out, cloned); aerr != .None {
			delete(cloned, allocator)
		}
	}
	if len(out) > 1 {
		slice.sort(out[:])
	}
	return out, true
}

// Zero-allocation POSIX/Windows parent directory slice helper.
@(private = "package", require_results)
_path_dirname :: proc "contextless" (p: string) -> string {
	end := len(p)
	for end > 1 && (p[end - 1] == '/' || p[end - 1] == '\\') {
		end -= 1
	}
	for i := end - 1; i >= 0; i -= 1 {
		if p[i] == '/' || p[i] == '\\' {
			if i == 0 {
				return p[:1]
			}
			return p[:i]
		}
	}
	return "."
}

// Auto-probe owning `tsconfig.json` (including solution-style `references` such as
// React+Vite's `tsconfig.json` -> `tsconfig.app.json`) bounded strictly by `project_root`.
@(private = "file", require_results)
_probe_tsconfig :: proc(
	explicit_tsconfig: string,
	project_root: string,
	target_file: string,
	allocator: mem.Allocator,
) -> string {
	if len(explicit_tsconfig) > 0 && os.is_file(explicit_tsconfig) {
		s, _ := strings.clone(explicit_tsconfig, allocator)
		return s
	}

	bound_root := project_root if len(project_root) > 0 else _path_dirname(target_file)
	if len(bound_root) == 0 {
		return ""
	}

	cache: tsconfig.Tsconfig_Discovery_Cache
	if !tsconfig.tsconfig_discovery_cache_init(&cache, bound_root, allocator) {
		return ""
	}
	defer tsconfig.tsconfig_discovery_cache_destroy(&cache)

	if ts_path, found := tsconfig.find_owning_tsconfig(&cache, target_file); found && len(ts_path) > 0 {
		if s, err := strings.clone(ts_path, allocator); err == .None {
			return s
		}
	}
	return ""
}

// Auto-probe TypeScript stdlib directory via `libs.detect_node_modules_lib_dir`,
// probing `tsconfig_dir` first, then `project_root` (falling back to embedded libs when empty).
@(private = "file", require_results)
_probe_lib_dir :: proc(
	explicit_lib_dir: string,
	tsconfig_dir: string,
	project_root: string,
	allocator: mem.Allocator,
) -> string {
	if len(explicit_lib_dir) > 0 && os.is_directory(explicit_lib_dir) {
		s, _ := strings.clone(explicit_lib_dir, allocator)
		return s
	}
	if len(tsconfig_dir) > 0 {
		if detected, ok := libs.detect_node_modules_lib_dir(tsconfig_dir, allocator); ok {
			return detected
		}
	}
	if len(project_root) > 0 && project_root != tsconfig_dir {
		if detected, ok := libs.detect_node_modules_lib_dir(project_root, allocator); ok {
			return detected
		}
	}
	return ""
}

// Load target file(s) via Mimir's Program + Checker, returning lowered Fuzz_Target_Spec(s).
// For Mode A (`file#export`), produces exactly 1 spec; for Mode B (`*.fuzz.ts`), discovers all fuzz exports.
@(require_results)
load_target_specs :: proc(
	raw_target: Raw_Target,
	project_root: string,
	explicit_tsconfig: string,
	explicit_lib_dir: string,
	diags: ^diag.Diag_Bag,
	allocator: mem.Allocator,
) -> (
	specs: [dynamic]Fuzz_Target_Spec,
	ok: bool,
) {
	specs, _ = make([dynamic]Fuzz_Target_Spec, 0, 4, allocator)

	if strings.has_suffix(strings.to_lower(raw_target.file_path, context.temp_allocator), ".tsx") {
		free_all(context.temp_allocator)
		msg := fmt.aprintf("TSX target '%s' is not yet supported by the native Node TypeScript loader", raw_target.file_path, allocator = allocator)
		defer delete(msg, allocator)
		push_fuzz_diag(diags, DIAG_X_FUZZ_UNSUPPORTED_SIG, .Error, msg)
		return specs, false
	}
	free_all(context.temp_allocator)

	if !os.is_file(raw_target.file_path) {
		msg := fmt.aprintf("fuzz target file not found: '%s'", raw_target.file_path, allocator = allocator)
		defer delete(msg, allocator)
		push_fuzz_diag(diags, DIAG_X_FUZZ_TARGET_NOT_FOUND, .Error, msg)
		return specs, false
	}

	eff_root := project_root
	if len(eff_root) == 0 {
		eff_root = _path_dirname(raw_target.file_path)
	}

	ts_path := _probe_tsconfig(explicit_tsconfig, eff_root, raw_target.file_path, allocator)
	defer if len(ts_path) > 0 {
		delete(ts_path, allocator)
	}

	tsconfig_dir := _path_dirname(ts_path) if len(ts_path) > 0 else ""
	lib_dir := _probe_lib_dir(explicit_lib_dir, tsconfig_dir, eff_root, allocator)
	defer if len(lib_dir) > 0 {
		delete(lib_dir, allocator)
	}

	ts_arena: arena.Arena
	ts_arena_ok := false
	defer if ts_arena_ok {
		arena.destroy(&ts_arena)
	}

	FUZZ_EXTRA_AMBIENT_DTS :: `interface Buffer extends Uint8Array {}
`

	ambient_buf := [1]program.Memory_File{{
		path    = "/__mimir_fuzz_ambient__.d.ts",
		content = FUZZ_EXTRA_AMBIENT_DTS,
	}}

	load_cfg := program.Load_Config{
		base_dir                     = eff_root,
		lib_dir                      = lib_dir,
		use_embedded_libs            = len(lib_dir) == 0,
		use_builtin_prelude          = false,
		extra_ambient_sources        = ambient_buf[:] if len(lib_dir) == 0 else nil,
		emit_unresolved_module_diags = false,
		options                      = tsconfig.default_compiler_options(),
	}

	if len(ts_path) > 0 {
		if arena.init(&ts_arena, arena.Arena_Options{
			mode         = .Growing_VM,
			reserve_size = 256 * mem.Kilobyte,
		}) == nil {
			ts_arena_ok = true
			ts_res := tsconfig.load_tsconfig(&ts_arena, ts_path)
			load_cfg.options = ts_res.config.options
			if len(ts_res.config.config_dir) > 0 {
				load_cfg.base_dir = ts_res.config.config_dir
			}
		}
	}
	load_cfg.options.skip_lib_check = true
	load_cfg.options.present += {.Skip_Lib_Check}
	load_cfg.options.resolve_json_module = true
	load_cfg.options.present += {.Resolve_Json_Module}

	root_arr := [1]string{raw_target.file_path}
	prog, _ := program.program_load_files(root_arr[:], load_cfg, allocator)
	if prog == nil {
		msg := fmt.aprintf("failed to parse or load target '%s'", raw_target.file_path, allocator = allocator)
		defer delete(msg, allocator)
		push_fuzz_diag(diags, DIAG_X_FUZZ_TARGET_NOT_FOUND, .Error, msg)
		return specs, false
	}
	defer program.program_destroy(prog)

	target_fid := binder.FILE_ID_NONE
	if fid, found := prog.path_to_file[raw_target.file_path]; found {
		target_fid = fid
	} else if len(prog.root_file_ids) > 0 {
		target_fid = prog.root_file_ids[0]
	}
	if target_fid == binder.FILE_ID_NONE || int(target_fid) >= len(prog.files) {
		msg := fmt.aprintf("target file missing from bound program: '%s'", raw_target.file_path, allocator = allocator)
		defer delete(msg, allocator)
		push_fuzz_diag(diags, DIAG_X_FUZZ_TARGET_NOT_FOUND, .Error, msg)
		return specs, false
	}

	chk_diags: diag.Diag_Bag
	_ = diag.bag_init(&chk_diags, diag.Bag_Options{unlimited = true}, allocator)
	defer diag.bag_destroy(&chk_diags)

	chk: checker.Checker
	if cerr := checker.checker_init(&chk, prog, &chk_diags, allocator); cerr != nil {
		push_fuzz_diag(diags, DIAG_X_FUZZ_WORKER_ERROR, .Error, "out of memory initializing type checker")
		return specs, false
	}
	defer checker.checker_destroy(&chk)

	// Mode A: single explicit `file#exportName`.
	if raw_target.mode == .Export_Fn {
		spec, sok := _build_single_export_spec(prog, &chk, target_fid, raw_target.export_name, .Export_Fn, eff_root, true, diags, allocator)
		if !sok {
			return specs, false
		}
		_, _ = append(&specs, spec)
		return specs, true
	}

	// Mode B: discover all exported `fuzz*`/`prop*` functions, `@mimir-fuzz` exports, and `{ params, run }` descriptors.
	target_file := binder.get_file(&prog.pb, target_fid)
	if target_file == nil || target_file.module_symbol == binder.SYMBOL_ID_NONE {
		return specs, true
	}
	mod_sym := binder.get_symbol(&prog.pb, binder.get_canonical_symbol(&prog.pb, target_file.module_symbol))
	if mod_sym == nil || mod_sym.exports == binder.SYMBOL_TABLE_ID_NONE {
		return specs, true
	}

	entries := binder.symbol_table_pool_entries(&prog.pb.tables, mod_sym.exports)
	for entry in entries {
		exp_name := str.interner_str(&prog.pb.interner, entry.key)
		if len(exp_name) == 0 {
			continue
		}
		sym_id := binder.get_canonical_symbol(&prog.pb, entry.sym)
		sym := binder.get_symbol(&prog.pb, sym_id)
		if sym == nil {
			continue
		}

		is_desc := _symbol_is_descriptor_object(prog, target_fid, sym)
		hints := _extract_jsdoc_hints(prog, target_fid, sym, allocator)
		has_tag := hints.has_mimir_fuzz
		delete(hints.params)

		is_prefix_match := strings.has_prefix(exp_name, "fuzz") || strings.has_prefix(exp_name, "prop")
		if !is_desc && !has_tag && !is_prefix_match {
			continue
		}

		// In Mode B, silently skip non-callable helper constants like `export const fuzzVersion = "1.0"`
		// unless explicitly tagged with `@mimir-fuzz` (P2-5)!
		emit_non_callable_err := has_tag || is_desc
		spec, sok := _build_single_export_spec(prog, &chk, target_fid, exp_name, .Property_File, eff_root, emit_non_callable_err, diags, allocator)
		if sok {
			_, _ = append(&specs, spec)
		}
	}

	if len(specs) == 0 {
		msg := fmt.aprintf("no fuzz targets found in '%s' (export 'fuzz*(...)' or '{ params, run }')", raw_target.file_path, allocator = allocator)
		defer delete(msg, allocator)
		push_fuzz_diag(diags, DIAG_X_FUZZ_TARGET_NOT_FOUND, .Warning, msg)
	}
	return specs, len(specs) > 0
}

@(private = "file", require_results)
_decl_node_span :: proc "contextless" (node: ast.Ast_Node) -> sp.Span {
	#partial switch n in node {
	case ^ast.Function_Node:
		if n != nil {
			if n.name != nil && sp.is_valid(n.name.span) {
				return n.name.span
			}
			return n.span
		}
	case ^ast.Variable_Declarator:
		if n != nil {
			if bi, ok := n.binding.(^ast.Binding_Ident); ok && bi != nil && sp.is_valid(bi.span) {
				return bi.span
			}
			return n.span
		}
	case ^ast.Class_Node:
		if n != nil {
			if n.name != nil && sp.is_valid(n.name.span) {
				return n.name.span
			}
			return n.span
		}
	case ^ast.Export_Default_Declaration:
		if n != nil {
			#partial switch d in n.declaration {
			case ^ast.Function_Node:
				if d != nil {
					if d.name != nil && sp.is_valid(d.name.span) {
						return d.name.span
					}
					return d.span
				}
			case ^ast.Class_Node:
				if d != nil {
					if d.name != nil && sp.is_valid(d.name.span) {
						return d.name.span
					}
					return d.span
				}
			}
			return n.span
		}
	case ^ast.Export_Specifier:
		if n != nil {
			return n.span
		}
	}
	return ast.node_span(node)
}

@(private = "file", require_results)
_extract_symbol_location :: proc(
	prog: ^program.Program,
	sym: ^binder.Check_Symbol,
) -> (
	file_path: string,
	decl_span: sp.Span,
	line: u32,
	col: u32,
	ok: bool,
) {
	if prog == nil || sym == nil {
		return "", sp.SPAN_NONE, 0, 0, false
	}
	decl_ref := sym.value_declaration
	if decl_ref == binder.NODE_REF_NONE && binder.symbol_has_decls(sym) {
		decl_ref = binder.symbol_first_decl(sym)
	}
	if decl_ref == binder.NODE_REF_NONE || decl_ref.file == binder.FILE_ID_NONE || int(decl_ref.file) >= len(prog.files) {
		return "", sp.SPAN_NONE, 0, 0, false
	}
	meta := prog.files[decl_ref.file]
	f := binder.get_file(&prog.pb, decl_ref.file)
	if meta.sf == nil || f == nil || decl_ref.node == syntax.NODE_ID_NONE || int(decl_ref.node) >= len(f.nodes) {
		return "", sp.SPAN_NONE, 0, 0, false
	}
	s := _decl_node_span(f.nodes[decl_ref.node])
	if !sp.is_valid(s) {
		return "", sp.SPAN_NONE, 0, 0, false
	}
	lc := source.offset_to_line_col(meta.sf, s.start)
	return meta.path, s, lc.line + 1, lc.col_utf16 + 1, true
}

@(private = "file", require_results)
_build_single_export_spec :: proc(
	prog: ^program.Program,
	chk: ^checker.Checker,
	target_fid: binder.File_Id,
	export_name: string,
	mode: Fuzz_Target_Mode,
	project_root: string,
	emit_non_callable_err: bool,
	diags: ^diag.Diag_Bag,
	allocator: mem.Allocator,
) -> (
	Fuzz_Target_Spec,
	bool,
) {
	target_meta := prog.files[target_fid]

	exp_atom, atom_ok := str.interner_lookup(&prog.pb.interner, export_name)
	sym_id := binder.SYMBOL_ID_NONE
	if atom_ok {
		sid, _ := binder.resolve_module_export(&prog.pb, target_fid, exp_atom, false)
		sym_id = sid
	}
	if sym_id == binder.SYMBOL_ID_NONE {
		msg := fmt.aprintf("export '%s' not found in '%s'", export_name, target_meta.path, allocator = allocator)
		defer delete(msg, allocator)
		push_fuzz_diag(diags, DIAG_X_FUZZ_TARGET_NOT_FOUND, .Error, msg)
		return {}, false
	}

	orig_sym_id := sym_id
	if resolved_alias, aok := binder.resolve_alias(&prog.pb, sym_id, true); aok && resolved_alias != binder.SYMBOL_ID_NONE {
		sym_id = resolved_alias
	}
	sym := binder.get_symbol(&prog.pb, binder.get_canonical_symbol(&prog.pb, sym_id))
	if sym == nil {
		msg := fmt.aprintf("export '%s' could not be resolved in '%s'", export_name, target_meta.path, allocator = allocator)
		defer delete(msg, allocator)
		push_fuzz_diag(diags, DIAG_X_FUZZ_TARGET_NOT_FOUND, .Error, msg)
		return {}, false
	}

	decl_file, decl_span, decl_line, decl_col, loc_ok := _extract_symbol_location(prog, sym)
	if !loc_ok && orig_sym_id != sym_id {
		orig_sym := binder.get_symbol(&prog.pb, binder.get_canonical_symbol(&prog.pb, orig_sym_id))
		decl_file, decl_span, decl_line, decl_col, loc_ok = _extract_symbol_location(prog, orig_sym)
	}
	diag_span_same_file := decl_span if (loc_ok && decl_file == target_meta.path) else sp.Span{}

	spec := Fuzz_Target_Spec{
		allocator   = allocator,
		mode        = mode,
		export_span = decl_span if loc_ok else sp.SPAN_NONE,
		export_line = decl_line if loc_ok else 0,
		export_col  = decl_col if loc_ok else 0,
	}
	if aerr := arena.init(&spec.arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 256 * mem.Kilobyte,
	}); aerr != nil {
		return {}, false
	}
	if derr := fuzz_dict_init(&spec.dict, allocator); derr != .None {
		arena.destroy(&spec.arena)
		return {}, false
	}

	success := false
	defer if !success {
		fuzz_target_spec_destroy(&spec)
	}

	a_alloc := arena.allocator(&spec.arena)
	spec.file_path, _ = arena.alloc_string(&spec.arena, target_meta.path)
	if loc_ok && len(decl_file) > 0 {
		spec.decl_file_path, _ = arena.alloc_string(&spec.arena, decl_file)
	} else {
		spec.decl_file_path = spec.file_path
	}
	spec.export_name, _ = arena.alloc_string(&spec.arena, export_name)

	rel_file := target_meta.path
	if len(project_root) > 0 && strings.has_prefix(target_meta.path, project_root) && len(target_meta.path) > len(project_root) + 1 {
		if target_meta.path[len(project_root)] == '/' {
			rel_file = target_meta.path[len(project_root) + 1:]
		}
	}
	tid_tmp := fmt.aprintf("%s#%s", rel_file, export_name, allocator = allocator)
	spec.target_id, _ = arena.alloc_string(&spec.arena, tid_tmp)
	delete(tid_tmp, allocator)

	hints := _extract_jsdoc_hints(prog, target_fid, sym, allocator)
	defer delete(hints.params)
	if len(hints.allow_throws) > 0 {
		spec.allow_throws_override, _ = arena.alloc_string(&spec.arena, hints.allow_throws)
	}
	spec.has_runs_override = hints.has_runs
	spec.runs_override = hints.runs
	spec.time_ms_override = hints.time_ms

	// Check if this export is a Mode B `{ params: [...], run(...) }` descriptor object.
	if obj_expr := _find_descriptor_object_expr(prog, sym); obj_expr != nil {
		spec.is_descriptor_obj = true
		parsed_params, static_ok := _parse_descriptor_ast_params(&spec.arena, obj_expr)
		if static_ok {
			spec.params = parsed_params
		} else {
			spec.needs_runtime_schema = true
		}
	} else {
		sym_type := checker.get_type_of_symbol(chk, sym_id)
		sig := _extract_call_signature(chk, sym_type)
		if sig == nil {
			if emit_non_callable_err {
				msg := fmt.aprintf("export '%s' in '%s' is not callable", export_name, target_meta.path, allocator = allocator)
				defer delete(msg, allocator)
				push_fuzz_diag(diags, DIAG_X_FUZZ_UNSUPPORTED_SIG, .Error, msg, span = diag_span_same_file)
			}
			return {}, false
		}

		params_slice, perr := make([]^Fuzz_Schema, len(sig.params), a_alloc)
		if perr != .None {
			return {}, false
		}
		for pi, idx in sig.params {
			seen_types: [dynamic; 32]ct.Type_Id
			lowered, unsupported, cyclic := _lower_ts_type(&spec.arena, chk, pi.type_id, &seen_types, 0)
			if unsupported || cyclic || lowered == nil {
				if pi.is_optional {
					s, _ := arena.alloc(&spec.arena, Fuzz_Schema)
					s.kind = .Undefined
					lowered = s
				} else {
					pname := _checker_atom_str(chk, pi.name)
					msg := fmt.aprintf(
						"unsupported parameter type for '%s' in '%s#%s' (non-synthesizable callback, symbol, class with methods, or uninhabited cycle)",
						pname,
						rel_file,
						export_name,
						allocator = allocator,
					)
					defer delete(msg, allocator)
					push_fuzz_diag(diags, DIAG_X_FUZZ_UNSUPPORTED_SIG, .Error, msg, span = diag_span_same_file)
					return {}, false
				}
			}
			pname := _checker_atom_str(chk, pi.name)
			if len(pname) > 0 {
				lowered.name, _ = arena.alloc_string(&spec.arena, pname)
			}
			lowered.optional = pi.is_optional
			lowered.is_rest = pi.is_rest
			if pi.is_rest && idx == len(sig.params) - 1 {
				spec.has_rest_param = true
				if lowered.kind != .Array && lowered.kind != .Tuple {
					arr := _new_schema(&spec.arena, .Array)
					arr.elem = lowered
					arr.name = lowered.name
					arr.is_rest = true
					lowered = arr
				}
			}
			_apply_jsdoc_param_hint(&spec.arena, lowered, &hints)
			params_slice[idx] = lowered
		}
		spec.params = params_slice
	}

	_build_resolve_map_and_dict(&spec, prog, target_fid, allocator)

	success = true
	return spec, true
}

// =============================================================================
// TypeScript Type -> Fuzz_Schema Lowering (Cycle-Safe + Strict Unconstructible Rejection)
// =============================================================================

@(private = "file", require_results)
_checker_atom_str :: #force_inline proc "contextless" (c: ^checker.Checker, atom: str.Atom) -> string {
	if c == nil || atom == str.ATOM_NONE {
		return ""
	}
	if u32(atom) < c.pb_atom_count {
		return str.interner_str(&c.pb.interner, atom)
	}
	return str.interner_str(&c.interner, str.Atom(u32(atom) - c.pb_atom_count))
}

@(private = "file", require_results)
_extract_call_signature :: proc(chk: ^checker.Checker, tid: ct.Type_Id) -> ^ct.Signature {
	if tid == ct.TYPE_NONE || tid == ct.TYPE_ERROR {
		return nil
	}
	h := ct.store_header(&chk.store, tid)
	if h == nil {
		return nil
	}
	if h.kind == .Object {
		checker.ensure_object_members_resolved(chk, tid)
		obj := ct.store_object(&chk.store, tid)
		call_sigs := ct.object_call_sigs(&chk.store, obj)
		if obj != nil && len(call_sigs) > 0 {
			best: ^ct.Signature = nil
			for sid in call_sigs {
				sig := ct.store_signature(&chk.store, sid)
				if sig != nil && (best == nil || len(sig.params) > len(best.params)) {
					best = sig
				}
			}
			return best
		}
	} else if h.kind == .Intersection {
		inter := ct.store_intersection(&chk.store, tid)
		if inter != nil {
			for m in inter.types {
				if sig := _extract_call_signature(chk, m); sig != nil {
					return sig
				}
			}
		}
	}
	return nil
}

@(private = "file", require_results)
_new_schema :: proc(a: ^arena.Arena, kind: Fuzz_Schema_Kind) -> ^Fuzz_Schema {
	s, err := arena.alloc(a, Fuzz_Schema)
	if err != nil {
		return nil
	}
	s.kind = kind
	return s
}

@(private = "file", require_results)
_lower_ts_type :: proc(
	a: ^arena.Arena,
	chk: ^checker.Checker,
	tid_in: ct.Type_Id,
	seen: ^[dynamic; 32]ct.Type_Id,
	depth: int,
) -> (
	schema: ^Fuzz_Schema,
	unsupported: bool,
	cyclic: bool,
) {
	if tid_in == ct.TYPE_NONE || tid_in == ct.TYPE_ANY || tid_in == ct.TYPE_ERROR {
		return _new_schema(a, .Any), false, false
	}
	if tid_in == ct.TYPE_UNKNOWN {
		return _new_schema(a, .Unknown), false, false
	}

	h := ct.store_header(&chk.store, tid_in)
	if h == nil {
		return _new_schema(a, .Any), false, false
	}

	// Lower non-recursive leaf types BEFORE depth/cycle guards so leaf fields (e.g. `label: string`)
	// inside deeply unrolled recursive interfaces never falsely report `cyclic = true`.
	#partial switch h.kind {
	case .Intrinsic:
		if .String in h.flags {
			return _new_schema(a, .String), false, false
		}
		if .Number in h.flags {
			return _new_schema(a, .Number), false, false
		}
		if .Boolean in h.flags {
			return _new_schema(a, .Boolean), false, false
		}
		if .BigInt in h.flags {
			return _new_schema(a, .BigInt), false, false
		}
		if .Null in h.flags {
			return _new_schema(a, .Null), false, false
		}
		if .Undefined in h.flags || .Void in h.flags {
			return _new_schema(a, .Undefined), false, false
		}
		if .Non_Primitive in h.flags {
			s := _new_schema(a, .Record)
			s.key_schema = _new_schema(a, .String)
			s.val_schema = _new_schema(a, .Any)
			return s, false, false
		}
		if .ES_Symbol in h.flags {
			return nil, true, false
		}
		return _new_schema(a, .Any), false, false

	case .Unique_Symbol:
		return nil, true, false

	case .Literal:
		lit := ct.store_literal(&chk.store, tid_in)
		if lit == nil {
			return _new_schema(a, .Any), false, false
		}
		switch lit.kind {
		case .String:
			s := _new_schema(a, .Literal_String)
			str_val := _checker_atom_str(chk, lit.str_atom)
			if len(str_val) == 0 {
				str_val = lit.raw_text
			}
			s.lit_str, _ = arena.alloc_string(a, str_val)
			return s, false, false
		case .Number:
			s := _new_schema(a, .Literal_Number)
			s.lit_num = lit.num_val
			return s, false, false
		case .Boolean:
			s := _new_schema(a, .Literal_Bool)
			s.lit_bool = lit.bool_val
			return s, false, false
		case .BigInt:
			return _new_schema(a, .BigInt), false, false
		}
		return _new_schema(a, .Any), false, false
	}

	if depth >= MAX_SCHEMA_LOWER_DEPTH {
		return nil, false, true
	}

	// Cycle detection (Study 3 P1 #3): allow a recursive `Type_Id` to unroll up to 2 levels
	// (`cycle_count < 2` in the active recursion stack) before triggering the `cyclic` terminator
	// so recursive interfaces like `TreeNode { label: string; children: TreeNode[]; next?: TreeNode }`
	// generate non-empty 1-2 level trees while uninhabited required cycles (`A { self: A }`) still reject!
	cycle_count := 0
	for prev in seen {
		if prev == tid_in {
			cycle_count += 1
		}
	}
	if cycle_count >= 2 {
		return nil, false, true
	}
	pushed := false
	if len(seen) < cap(seen) {
		append(seen, tid_in)
		pushed = true
	}
	defer if pushed {
		_, _ = pop_safe(seen)
	}

	#partial switch h.kind {

	case .Type_Parameter:
		con := checker.get_type_param_constraint(chk, tid_in)
		if con != ct.TYPE_NONE && con != tid_in {
			return _lower_ts_type(a, chk, con, seen, depth + 1)
		}
		return _new_schema(a, .Any), false, false

	case .Substitution:
		if sub := ct.store_substitution(&chk.store, tid_in); sub != nil {
			return _lower_ts_type(a, chk, sub.base_type, seen, depth + 1)
		}
		return _new_schema(a, .Any), false, false

	case .Mapped:
		resolved := checker.resolve_mapped_type(chk, tid_in)
		if resolved != ct.TYPE_NONE && resolved != tid_in {
			return _lower_ts_type(a, chk, resolved, seen, depth + 1)
		}
		s := _new_schema(a, .Record)
		s.key_schema = _new_schema(a, .String)
		s.val_schema = _new_schema(a, .Any)
		return s, false, false

	case .Conditional:
		resolved := checker.evaluate_conditional_type(chk, tid_in)
		if resolved != ct.TYPE_NONE && resolved != tid_in {
			return _lower_ts_type(a, chk, resolved, seen, depth + 1)
		}
		return _new_schema(a, .Any), false, false

	case .Template_Literal, .String_Mapping, .Index:
		return _new_schema(a, .String), false, false

	case .Indexed_Access:
		return _new_schema(a, .Any), false, false

	case .Tuple:
		tup := ct.store_tuple(&chk.store, tid_in)
		if tup == nil {
			return _new_schema(a, .Array), false, false
		}
		s := _new_schema(a, .Tuple)
		a_alloc := arena.allocator(a)
		vars, err := make([]^Fuzz_Schema, len(tup.elem_types), a_alloc)
		if err == .None {
			for et, i in tup.elem_types {
				es, unsup, cyc := _lower_ts_type(a, chk, et, seen, depth + 1)
				if unsup {
					return nil, true, false
				}
				if cyc {
					return nil, false, true
				}
				vars[i] = es
			}
			s.variants = vars
		}
		return s, false, false

	case .Union:
		u := ct.store_union(&chk.store, tid_in)
		if u == nil || len(u.types) == 0 {
			return _new_schema(a, .Any), false, false
		}
		if len(u.types) == 2 &&
			((u.types[0] == ct.TYPE_TRUE && u.types[1] == ct.TYPE_FALSE) ||
				(u.types[0] == ct.TYPE_FALSE && u.types[1] == ct.TYPE_TRUE)) {
			return _new_schema(a, .Boolean), false, false
		}
		a_alloc := arena.allocator(a)
		vars, _ := make([dynamic]^Fuzz_Schema, 0, len(u.types), a_alloc)
		has_true := false
		has_false := false
		saw_cyclic := false
		for mt in u.types {
			if mt == ct.TYPE_NEVER || mt == ct.TYPE_SILENT_NEVER {
				continue
			}
			if mt == ct.TYPE_TRUE {
				has_true = true
				continue
			}
			if mt == ct.TYPE_FALSE {
				has_false = true
				continue
			}
			ms, unsup, cyc := _lower_ts_type(a, chk, mt, seen, depth + 1)
			if cyc {
				saw_cyclic = true
				continue
			}
			if !unsup && ms != nil {
				_, _ = append(&vars, ms)
			}
		}
		if has_true && has_false {
			_, _ = append(&vars, _new_schema(a, .Boolean))
		} else if has_true {
			s := _new_schema(a, .Literal_Bool)
			s.lit_bool = true
			_, _ = append(&vars, s)
		} else if has_false {
			s := _new_schema(a, .Literal_Bool)
			s.lit_bool = false
			_, _ = append(&vars, s)
		}
		if len(vars) == 0 {
			if saw_cyclic {
				return nil, false, true
			}
			return nil, true, false
		}
		if len(vars) == 1 {
			return vars[0], false, false
		}
		s := _new_schema(a, .Union)
		s.variants = vars[:]
		return s, false, false

	case .Intersection:
		inter := ct.store_intersection(&chk.store, tid_in)
		if inter == nil || len(inter.types) == 0 {
			return _new_schema(a, .Any), false, false
		}
		a_alloc := arena.allocator(a)
		merged_fields, _ := make([dynamic]Fuzz_Schema_Field, 0, 8, a_alloc)
		all_objects := true
		for mt in inter.types {
			ms, unsup, cyc := _lower_ts_type(a, chk, mt, seen, depth + 1)
			if unsup {
				return nil, true, false
			}
			if cyc {
				return nil, false, true
			}
			if ms != nil && ms.kind == .Object {
				for f in ms.fields {
					_, _ = append(&merged_fields, f)
				}
			} else {
				all_objects = false
			}
		}
		if all_objects && len(merged_fields) > 0 {
			s := _new_schema(a, .Object)
			s.fields = merged_fields[:]
			return s, false, false
		}
		return _lower_ts_type(a, chk, inter.types[0], seen, depth + 1)

	case .Object:
		// 1. Arrays (`T[]`, `Array<T>`, `readonly T[]`).
		if elem_t, _, is_arr := checker.get_array_element_type(chk, tid_in); is_arr {
			es, unsup, cyc := _lower_ts_type(a, chk, elem_t, seen, depth + 1)
			if unsup {
				return nil, true, false
			}
			s := _new_schema(a, .Array)
			if cyc {
				// Cycle boundary inside Array<Node>: terminate cleanly with empty `[]`!
				s.has_max_len = true
				s.max_len = 0
				s.elem = _new_schema(a, .Any)
				return s, false, false
			}
			s.elem = es
			return s, false, false
		}

		obj := ct.store_object(&chk.store, tid_in)
		if obj == nil {
			return _new_schema(a, .Any), false, false
		}

		// 2. Well-known runtime built-in object types by symbol/object name.
		type_name := _checker_atom_str(chk, obj.name)
		if len(type_name) == 0 && h.symbol != binder.SYMBOL_ID_NONE {
			if bsym := binder.get_symbol(chk.pb, binder.get_canonical_symbol(chk.pb, h.symbol)); bsym != nil {
				type_name = str.interner_str(&chk.pb.interner, bsym.name)
			}
		}
		switch type_name {
		case "Uint8Array", "Buffer", "ArrayBufferView", "Int8Array", "Uint8ClampedArray":
			return _new_schema(a, .Bytes), false, false
		case "Date":
			return _new_schema(a, .Date), false, false
		case "Map", "ReadonlyMap":
			s := _new_schema(a, .Map)
			targs := ct.object_type_args(&chk.store, obj)
			if len(targs) >= 2 {
				k_tid := targs[0]
				v_tid := targs[1]
				ks, kunsup, kcyc := _lower_ts_type(a, chk, k_tid, seen, depth + 1)
				vs, vunsup, vcyc := _lower_ts_type(a, chk, v_tid, seen, depth + 1)
				if kunsup || vunsup {
					return nil, true, false
				}
				if kcyc || vcyc {
					s.has_max_len = true
					s.max_len = 0
					s.key_schema = _new_schema(a, .String)
					s.val_schema = _new_schema(a, .Any)
					return s, false, false
				}
				s.key_schema = ks
				s.val_schema = vs
			} else {
				s.key_schema = _new_schema(a, .String)
				s.val_schema = _new_schema(a, .Any)
			}
			return s, false, false
		case "Set", "ReadonlySet":
			s := _new_schema(a, .Set)
			targs := ct.object_type_args(&chk.store, obj)
			if len(targs) >= 1 {
				es, unsup, cyc := _lower_ts_type(a, chk, targs[0], seen, depth + 1)
				if unsup {
					return nil, true, false
				}
				if cyc {
					s.has_max_len = true
					s.max_len = 0
					s.elem = _new_schema(a, .Any)
					return s, false, false
				}
				s.elem = es
			} else {
				s.elem = _new_schema(a, .Any)
			}
			return s, false, false
		case "Array", "ReadonlyArray":
			s := _new_schema(a, .Array)
			targs := ct.object_type_args(&chk.store, obj)
			if len(targs) >= 1 {
				es, unsup, cyc := _lower_ts_type(a, chk, targs[0], seen, depth + 1)
				if unsup {
					return nil, true, false
				}
				if cyc {
					s.has_max_len = true
					s.max_len = 0
					s.elem = _new_schema(a, .Any)
					return s, false, false
				}
				s.elem = es
			} else {
				s.elem = _new_schema(a, .Any)
			}
			return s, false, false
		case "Function":
			return nil, true, false
		case "String":
			return _new_schema(a, .String), false, false
		case "Number":
			return _new_schema(a, .Number), false, false
		case "Boolean":
			return _new_schema(a, .Boolean), false, false
		case "BigInt":
			return _new_schema(a, .BigInt), false, false
		}

		// 3. Structural object / interface / Record<K, V>.
		checker.ensure_object_members_resolved(chk, tid_in)
		obj = ct.store_object(&chk.store, tid_in)
		if obj == nil {
			return _new_schema(a, .Any), false, false
		}

		obj_props := ct.object_props(&chk.store, obj)
		obj_calls := ct.object_call_sigs(&chk.store, obj)
		obj_ctors := ct.object_construct_sigs(&chk.store, obj)
		obj_idxs := ct.object_index_infos(&chk.store, obj)

		// Reject pure callback function types as required fuzz parameters!
		if (len(obj_calls) > 0 || len(obj_ctors) > 0) && len(obj_props) == 0 && len(obj_idxs) == 0 {
			return nil, true, false
		}

		// Record<K, V> / index signature object with no fixed properties.
		if len(obj_props) == 0 && len(obj_idxs) > 0 {
			s := _new_schema(a, .Record)
			k_tid := obj_idxs[0].key_type
			v_tid := obj_idxs[0].value_type
			ks, kunsup, kcyc := _lower_ts_type(a, chk, k_tid, seen, depth + 1)
			vs, vunsup, vcyc := _lower_ts_type(a, chk, v_tid, seen, depth + 1)
			if kunsup || vunsup {
				return nil, true, false
			}
			if kcyc || vcyc {
				s.has_max_len = true
				s.max_len = 0
				s.key_schema = _new_schema(a, .String)
				s.val_schema = _new_schema(a, .Any)
				return s, false, false
			}
			s.key_schema = ks
			s.val_schema = vs
			return s, false, false
		}

		// Fixed property object `{ a: string; b?: number }`.
		// Reject objects/classes requiring unconstructible methods or private members (P0-16)!
		a_alloc := arena.allocator(a)
		prop_count := len(obj_props)
		fields, _ := make([dynamic]Fuzz_Schema_Field, 0, prop_count, a_alloc)
		for pi in 0 ..< prop_count {
			prop := ct.object_props(&chk.store, ct.store_object(&chk.store, tid_in))[pi]
			if .Static in prop.flags {
				continue
			}
			if .Private in prop.flags {
				return nil, true, false
			}
			if .Method in prop.flags {
				if .Optional in prop.flags {
					continue
				}
				return nil, true, false
			}
			pname := _checker_atom_str(chk, prop.name)
			if len(pname) == 0 {
				continue
			}
			ps, unsup, cyc := _lower_ts_type(a, chk, prop.type_id, seen, depth + 1)
			if unsup {
				if .Optional in prop.flags {
					continue
				}
				return nil, true, false
			}
			if cyc {
				if .Optional in prop.flags {
					// Omit cyclic optional property cleanly (e.g. `next?: TreeNode`).
					continue
				}
				// Uninhabited required cycle (e.g. `interface A { self: A }`) -> X19101!
				return nil, true, false
			}
			ncopy, _ := arena.alloc_string(a, pname)
			_, _ = append(&fields, Fuzz_Schema_Field{
				name     = ncopy,
				schema   = ps,
				optional = .Optional in prop.flags,
			})
		}

		if len(fields) == 0 {
			s := _new_schema(a, .Record)
			s.key_schema = _new_schema(a, .String)
			s.val_schema = _new_schema(a, .Any)
			return s, false, false
		}
		s := _new_schema(a, .Object)
		s.fields = fields[:]
		return s, false, false
	}

	return _new_schema(a, .Any), false, false
}

// =============================================================================
// JSDoc @mimir-fuzz / @mimir-param Parsing (Whitespace-Safe + Union Propagation)
// =============================================================================

@(private = "file", require_results)
_next_ws_token :: proc "contextless" (rest: ^string) -> (tok: string, ok: bool) {
	s := rest^
	i := 0
	for i < len(s) && (s[i] == ' ' || s[i] == '\t' || s[i] == '\r') {
		i += 1
	}
	if i >= len(s) {
		rest^ = ""
		return "", false
	}
	start := i
	for i < len(s) && s[i] != ' ' && s[i] != '\t' && s[i] != '\r' {
		i += 1
	}
	rest^ = s[i:]
	return s[start:i], true
}

@(private = "file")
_extract_jsdoc_hints :: proc(
	prog: ^program.Program,
	target_fid: binder.File_Id,
	sym: ^binder.Check_Symbol,
	allocator: mem.Allocator,
) -> _JSDoc_Hints {
	out := _JSDoc_Hints{}
	out.params, _ = make([dynamic]_JSDoc_Param_Hint, 0, 4, allocator)
	if prog == nil || sym == nil {
		return out
	}

	decl_ref := sym.value_declaration
	if decl_ref == binder.NODE_REF_NONE && binder.symbol_has_decls(sym) {
		decl_ref = binder.symbol_first_decl(sym)
	}
	fid := decl_ref.file if decl_ref.file != binder.FILE_ID_NONE else target_fid
	if int(fid) >= len(prog.files) {
		return out
	}
	meta := prog.files[fid]
	f := binder.get_file(&prog.pb, fid)
	if meta.prog == nil || meta.sf == nil || f == nil || int(decl_ref.node) >= len(f.nodes) {
		return out
	}

	node_id := decl_ref.node
	decl_span := ast.node_span(f.nodes[node_id])
	for step := 0; step < 3; step += 1 {
		if int(node_id) >= len(f.parents) {
			break
		}
		pid := f.parents[node_id]
		if pid == syntax.NODE_ID_NONE || int(pid) >= len(f.nodes) {
			break
		}
		pnode := f.nodes[pid]
		#partial switch p in pnode {
		case ^ast.Export_Declaration, ^ast.Export_Default_Declaration, ^ast.Variable_Declaration:
			decl_span = ast.node_span(pnode)
			node_id = pid
		case:
			step = 3
		}
	}

	src := meta.sf.text
	for ci := len(meta.prog.comments) - 1; ci >= 0; ci -= 1 {
		cmt := meta.prog.comments[ci]
		if cmt.span.end > decl_span.start {
			continue
		}
		between := src[cmt.span.end:decl_span.start]
		only_ws := true
		for i in 0 ..< len(between) {
			b := between[i]
			if b != ' ' && b != '\t' && b != '\r' && b != '\n' {
				only_ws = false
				break
			}
		}
		if !only_ws {
			break
		}
		text := src[cmt.content_span.start:cmt.content_span.end]
		_parse_jsdoc_text(text, &out)
		decl_span.start = cmt.span.start
	}

	return out
}

@(private = "file")
_parse_jsdoc_text :: proc(text: string, out: ^_JSDoc_Hints) {
	rest := text
	for len(rest) > 0 {
		nl := strings.index_byte(rest, '\n')
		line := rest if nl < 0 else rest[:nl]
		rest = "" if nl < 0 else rest[nl + 1:]

		trimmed := strings.trim_left(line, " \t\r*")
		trimmed = strings.trim_right(trimmed, " \t\r*")
		if strings.has_prefix(trimmed, "@mimir-fuzz") {
			out.has_mimir_fuzz = true
			args_part := trimmed[len("@mimir-fuzz"):]
			for tok, ok := _next_ws_token(&args_part); ok; tok, ok = _next_ws_token(&args_part) {
				if eq := strings.index_byte(tok, '='); eq > 0 {
					k := tok[:eq]
					v := tok[eq + 1:]
					switch k {
					case "runs":
						if n, pok := strconv.parse_int(v, 10); pok && n >= 0 {
							out.has_runs = true
							out.runs = n
						}
					case "time", "timeMs":
						if n, pok := strconv.parse_int(v, 10); pok && n > 0 {
							out.time_ms = n
						}
					case "allowThrows", "allow_throws":
						out.allow_throws = v
					}
				}
			}
		} else if strings.has_prefix(trimmed, "@mimir-param") {
			args_part := trimmed[len("@mimir-param"):]
			pname, has_name := _next_ws_token(&args_part)
			if !has_name {
				continue
			}
			hint := _JSDoc_Param_Hint{name = pname}
			for tok, ok := _next_ws_token(&args_part); ok; tok, ok = _next_ws_token(&args_part) {
				if tok == "int" || tok == "integer" {
					hint.force_int = true
					continue
				}
				if eq := strings.index_byte(tok, '='); eq > 0 {
					k := tok[:eq]
					v := tok[eq + 1:]
					switch k {
					case "min":
						if fv, pok := strconv.parse_f64(v); pok && !math.is_nan(fv) && !math.is_inf(fv, 0) {
							hint.has_min = true
							hint.min_val = fv
						}
					case "max":
						if fv, pok := strconv.parse_f64(v); pok && !math.is_nan(fv) && !math.is_inf(fv, 0) {
							hint.has_max = true
							hint.max_val = fv
						}
					case "minLen":
						if iv, pok := strconv.parse_int(v, 10); pok && iv >= 0 {
							hint.has_min_len = true
							hint.min_len = min(iv, 4096)
						}
					case "maxLen":
						if iv, pok := strconv.parse_int(v, 10); pok && iv >= 0 {
							hint.has_max_len = true
							hint.max_len = min(iv, 4096)
						}
					case "pattern":
						hint.pattern = v
					}
				}
			}
			_, _ = append(&out.params, hint)
		}
	}
}

@(private = "file")
_apply_hint_to_schema_rec :: proc(a: ^arena.Arena, schema: ^Fuzz_Schema, h: _JSDoc_Param_Hint, depth: int) {
	if schema == nil || depth > 4 {
		return
	}
	#partial switch schema.kind {
	case .Optional, .Nullable:
		_apply_hint_to_schema_rec(a, schema.elem, h, depth + 1)
		return
	case .Union:
		// Propagate hints (e.g. `x?: number` -> `number | undefined`) into non-nullish inner variants (P1-7)!
		for v in schema.variants {
			if v != nil && v.kind != .Undefined && v.kind != .Null {
				_apply_hint_to_schema_rec(a, v, h, depth + 1)
			}
		}
		return
	}

	if h.force_int && schema.kind == .Number {
		schema.kind = .Int
	}
	if h.has_min {
		schema.has_min = true
		schema.min_val = h.min_val
	}
	if h.has_max {
		schema.has_max = true
		schema.max_val = h.max_val
	}
	if h.has_min_len {
		schema.has_min_len = true
		schema.min_len = h.min_len
	}
	if h.has_max_len {
		schema.has_max_len = true
		schema.max_len = h.max_len
	}
	if len(h.pattern) > 0 {
		schema.pattern, _ = arena.alloc_string(a, h.pattern)
	}
}

@(private = "file")
_apply_jsdoc_param_hint :: proc(a: ^arena.Arena, schema: ^Fuzz_Schema, hints: ^_JSDoc_Hints) {
	if schema == nil || hints == nil || len(schema.name) == 0 {
		return
	}
	for h in hints.params {
		if h.name != schema.name {
			continue
		}
		_apply_hint_to_schema_rec(a, schema, h, 0)
	}
}

// =============================================================================
// Mode B Zero-Dep Descriptor Object (`{ params: [...], run(...) { ... } }`)
// =============================================================================

@(private = "file", require_results)
_symbol_is_descriptor_object :: proc(prog: ^program.Program, fid: binder.File_Id, sym: ^binder.Check_Symbol) -> bool {
	_ = fid
	return _find_descriptor_object_expr(prog, sym) != nil
}

@(private = "file", require_results)
_prop_key_name :: proc "contextless" (p: ^ast.Object_Property) -> (string, bool) {
	if p == nil {
		return "", false
	}
	if p.key == nil {
		return p.ident_key.name, len(p.ident_key.name) > 0
	}
	#partial switch k in p.key {
	case ^ast.Ident_Name:
		return k.name, k != nil
	case ^ast.Ident_Ref:
		return k.name, k != nil
	case ^ast.String_Literal:
		return string(k.value), k != nil
	}
	return "", false
}

@(private = "file", require_results)
_method_key_name :: proc "contextless" (m: ^ast.Object_Method_Property) -> (string, bool) {
	if m == nil || m.key == nil {
		return "", false
	}
	#partial switch k in m.key {
	case ^ast.Ident_Name:
		return k.name, k != nil
	case ^ast.Ident_Ref:
		return k.name, k != nil
	case ^ast.String_Literal:
		return string(k.value), k != nil
	}
	return "", false
}

// Unwrap `as const`, `satisfies ...`, and parenthesized expressions around a descriptor literal (P1-7).
@(private = "file", require_results)
_unwrap_expr_wrappers :: proc "contextless" (expr_in: ast.Expr) -> ast.Expr {
	cur := expr_in
	for step := 0; step < 8; step += 1 {
		#partial switch e in cur {
		case ^ast.Paren_Expr:
			if e == nil {
				return cur
			}
			cur = e.expression
		case ^ast.Ts_As_Expr:
			if e == nil {
				return cur
			}
			cur = e.expression
		case ^ast.Ts_Satisfies_Expr:
			if e == nil {
				return cur
			}
			cur = e.expression
		case:
			return cur
		}
	}
	return cur
}

@(private = "file", require_results)
_find_descriptor_object_expr :: proc(prog: ^program.Program, sym: ^binder.Check_Symbol) -> ^ast.Object_Expr {
	if prog == nil || sym == nil {
		return nil
	}
	decl_ref := sym.value_declaration
	if decl_ref == binder.NODE_REF_NONE && binder.symbol_has_decls(sym) {
		decl_ref = binder.symbol_first_decl(sym)
	}
	if decl_ref == binder.NODE_REF_NONE {
		return nil
	}
	f := binder.get_file(&prog.pb, decl_ref.file)
	if f == nil || int(decl_ref.node) >= len(f.nodes) {
		return nil
	}

	init_expr: ast.Expr = nil
	#partial switch n in f.nodes[decl_ref.node] {
	case ^ast.Variable_Declarator:
		if n != nil {
			init_expr = n.init
		}
	case ^ast.Export_Default_Declaration:
		if n != nil {
			if ex, is_ex := n.declaration.(ast.Expr); is_ex {
				init_expr = ex
			}
		}
	}
	if init_expr == nil {
		return nil
	}
	unwrapped := _unwrap_expr_wrappers(init_expr)
	obj, is_obj := unwrapped.(^ast.Object_Expr)
	if !is_obj || obj == nil {
		return nil
	}
	has_params := false
	has_run := false
	for prop in obj.properties {
		switch p in prop {
		case ^ast.Object_Property:
			if name, ok := _prop_key_name(p); ok {
				if name == "params" {
					has_params = true
				} else if name == "run" {
					has_run = true
				}
			}
		case ^ast.Object_Method_Property:
			if name, ok := _method_key_name(p); ok && name == "run" {
				has_run = true
			}
		case ^ast.Spread_Element:
		}
	}
	if has_params && has_run {
		return obj
	}
	return nil
}

@(private = "file", require_results)
_expr_as_number :: proc "contextless" (e: ast.Expr) -> (f64, bool) {
	un := _unwrap_expr_wrappers(e)
	#partial switch v in un {
	case ^ast.Numeric_Literal:
		if v != nil && !math.is_nan(v.value) && !math.is_inf(v.value, 0) {
			return v.value, true
		}
	case ^ast.Unary_Expr:
		if v != nil {
			inner, ok := _expr_as_number(v.argument)
			if !ok {
				return 0, false
			}
			if v.op == .Unary_Negation {
				return -inner, true
			}
			if v.op == .Unary_Plus {
				return inner, true
			}
		}
	}
	return 0, false
}

@(private = "file", require_results)
_array_elem_as_expr :: proc "contextless" (elem: ast.Array_Elem) -> (ast.Expr, bool) {
	#partial switch e in elem {
	case ^ast.Boolean_Literal:
		return e, true
	case ^ast.Null_Literal:
		return e, true
	case ^ast.Numeric_Literal:
		return e, true
	case ^ast.String_Literal:
		return e, true
	case ^ast.Array_Expr:
		return e, true
	case ^ast.Object_Expr:
		return e, true
	case ^ast.Unary_Expr:
		return e, true
	case ^ast.Paren_Expr:
		return e, true
	case ^ast.Ts_As_Expr:
		return e, true
	case ^ast.Ts_Satisfies_Expr:
		return e, true
	}
	return nil, false
}

@(private = "file", require_results)
_parse_descriptor_ast_params :: proc(a: ^arena.Arena, obj: ^ast.Object_Expr) -> ([]^Fuzz_Schema, bool) {
	for prop in obj.properties {
		p, is_p := prop.(^ast.Object_Property)
		if !is_p || p == nil {
			continue
		}
		name, ok := _prop_key_name(p)
		if !ok || name != "params" {
			continue
		}
		arr, is_arr := _unwrap_expr_wrappers(p.value).(^ast.Array_Expr)
		if !is_arr || arr == nil {
			return nil, false
		}
		a_alloc := arena.allocator(a)
		out, err := make([]^Fuzz_Schema, len(arr.elements), a_alloc)
		if err != .None {
			return nil, false
		}
		for elem, i in arr.elements {
			ex, ex_ok := _array_elem_as_expr(elem)
			if !ex_ok {
				return nil, false
			}
			sc, sc_ok := _parse_descriptor_ast_node(a, ex, 0)
			if !sc_ok {
				return nil, false
			}
			out[i] = sc
		}
		return out, true
	}
	return nil, false
}

@(private = "file", require_results)
_parse_descriptor_ast_node :: proc(a: ^arena.Arena, expr_in: ast.Expr, depth: int) -> (^Fuzz_Schema, bool) {
	if depth > 12 {
		return _new_schema(a, .Any), true
	}
	expr := _unwrap_expr_wrappers(expr_in)
	if sl, is_s := expr.(^ast.String_Literal); is_s && sl != nil {
		return _schema_from_kind_name(a, string(sl.value)), true
	}
	obj, is_obj := expr.(^ast.Object_Expr)
	if !is_obj || obj == nil {
		return nil, false
	}

	kind_str := ""
	for prop in obj.properties {
		p, is_p := prop.(^ast.Object_Property)
		if !is_p || p == nil {
			continue
		}
		if name, ok := _prop_key_name(p); ok && name == "kind" {
			if sl, is_s := _unwrap_expr_wrappers(p.value).(^ast.String_Literal); is_s && sl != nil {
				kind_str = string(sl.value)
			}
		}
	}
	if len(kind_str) == 0 {
		return nil, false
	}

	s := _schema_from_kind_name(a, kind_str)
	is_literal_kind := kind_str == "literal"
	a_alloc := arena.allocator(a)

	for prop in obj.properties {
		p, is_p := prop.(^ast.Object_Property)
		if !is_p || p == nil {
			continue
		}
		name, ok := _prop_key_name(p)
		if !ok {
			continue
		}
		val_expr := _unwrap_expr_wrappers(p.value)
		switch name {
		case "min":
			if fv, fok := _expr_as_number(val_expr); fok {
				s.has_min = true
				s.min_val = fv
			}
		case "max":
			if fv, fok := _expr_as_number(val_expr); fok {
				s.has_max = true
				s.max_val = fv
			}
		case "minLen":
			if fv, fok := _expr_as_number(val_expr); fok && fv >= 0 {
				s.has_min_len = true
				s.min_len = int(min(fv, 4096.0))
			}
		case "maxLen":
			if fv, fok := _expr_as_number(val_expr); fok && fv >= 0 {
				s.has_max_len = true
				s.max_len = int(min(fv, 4096.0))
			}
		case "pattern":
			if sl, is_s := val_expr.(^ast.String_Literal); is_s && sl != nil {
				s.pattern, _ = arena.alloc_string(a, string(sl.value))
			}
		case "value":
			// CRITICAL (P0-17): ONLY treat "value" as a literal payload when kind === "literal"!
			// For kind === "record" / "map", ALWAYS parse "value" recursively into s.val_schema!
			if is_literal_kind {
				#partial switch v in val_expr {
				case ^ast.String_Literal:
					s.kind = .Literal_String
					s.lit_str, _ = arena.alloc_string(a, string(v.value))
				case ^ast.Boolean_Literal:
					s.kind = .Literal_Bool
					s.lit_bool = v.value
				case ^ast.Null_Literal:
					s.kind = .Null
				case:
					if fv, fok := _expr_as_number(val_expr); fok {
						s.kind = .Literal_Number
						s.lit_num = fv
					}
				}
			} else if sc, sok := _parse_descriptor_ast_node(a, val_expr, depth + 1); sok {
				s.val_schema = sc
			} else {
				return nil, false
			}
		case "items", "inner", "of":
			if arr, is_arr := val_expr.(^ast.Array_Expr); is_arr && arr != nil && s.kind == .Tuple {
				vars, verr := make([]^Fuzz_Schema, len(arr.elements), a_alloc)
				if verr == .None {
					for el, i in arr.elements {
						if ex, eok := _array_elem_as_expr(el); eok {
							if sc, sok := _parse_descriptor_ast_node(a, ex, depth + 1); sok {
								vars[i] = sc
							} else {
								return nil, false
							}
						} else {
							return nil, false
						}
					}
					s.variants = vars
				}
			} else if sc, sok := _parse_descriptor_ast_node(a, val_expr, depth + 1); sok {
				s.elem = sc
			}
		case "key":
			if sc, sok := _parse_descriptor_ast_node(a, val_expr, depth + 1); sok {
				s.key_schema = sc
			}
		case "values", "variants":
			if arr, is_arr := val_expr.(^ast.Array_Expr); is_arr && arr != nil {
				vars, verr := make([]^Fuzz_Schema, len(arr.elements), a_alloc)
				if verr == .None {
					for el, i in arr.elements {
						if ex, eok := _array_elem_as_expr(el); eok {
							un_ex := _unwrap_expr_wrappers(ex)
							#partial switch ev in un_ex {
							case ^ast.String_Literal:
								ls := _new_schema(a, .Literal_String)
								ls.lit_str, _ = arena.alloc_string(a, string(ev.value))
								vars[i] = ls
							case ^ast.Boolean_Literal:
								lb := _new_schema(a, .Literal_Bool)
								lb.lit_bool = ev.value
								vars[i] = lb
							case ^ast.Null_Literal:
								vars[i] = _new_schema(a, .Null)
							case ^ast.Object_Expr:
								if sc, sok := _parse_descriptor_ast_node(a, un_ex, depth + 1); sok {
									vars[i] = sc
								} else {
									return nil, false
								}
							case:
								if fv, fok := _expr_as_number(un_ex); fok {
									ln := _new_schema(a, .Literal_Number)
									ln.lit_num = fv
									vars[i] = ln
								} else {
									return nil, false
								}
							}
						} else {
							return nil, false
						}
					}
					s.variants = vars
				}
			}
		case "fields":
			if fobj, is_fo := val_expr.(^ast.Object_Expr); is_fo && fobj != nil {
				flist, _ := make([dynamic]Fuzz_Schema_Field, 0, len(fobj.properties), a_alloc)
				for fp in fobj.properties {
					fprop, is_fp := fp.(^ast.Object_Property)
					if !is_fp || fprop == nil {
						continue
					}
					fname, fnok := _prop_key_name(fprop)
					if !fnok {
						continue
					}
					fsc, fsok := _parse_descriptor_ast_node(a, fprop.value, depth + 1)
					if !fsok {
						return nil, false
					}
					fc, _ := arena.alloc_string(a, fname)
					_, _ = append(&flist, Fuzz_Schema_Field{
						name     = fc,
						schema   = fsc,
						optional = fsc.kind == .Optional,
					})
				}
				s.fields = flist[:]
			}
		}
	}
	return s, true
}

@(private = "file", require_results)
_schema_from_kind_name :: proc(a: ^arena.Arena, name: string) -> ^Fuzz_Schema {
	switch name {
	case "string":
		return _new_schema(a, .String)
	case "int", "integer":
		return _new_schema(a, .Int)
	case "float":
		return _new_schema(a, .Float)
	case "number":
		return _new_schema(a, .Number)
	case "boolean", "bool":
		return _new_schema(a, .Boolean)
	case "null":
		return _new_schema(a, .Null)
	case "undefined":
		return _new_schema(a, .Undefined)
	case "bigint":
		return _new_schema(a, .BigInt)
	case "literal":
		return _new_schema(a, .Literal_String)
	case "oneOf", "union":
		return _new_schema(a, .Union)
	case "array":
		return _new_schema(a, .Array)
	case "tuple":
		return _new_schema(a, .Tuple)
	case "object":
		return _new_schema(a, .Object)
	case "record":
		return _new_schema(a, .Record)
	case "map":
		return _new_schema(a, .Map)
	case "set":
		return _new_schema(a, .Set)
	case "bytes", "uint8array":
		return _new_schema(a, .Bytes)
	case "date":
		return _new_schema(a, .Date)
	case "nullable":
		return _new_schema(a, .Nullable)
	case "optional":
		return _new_schema(a, .Optional)
	}
	return _new_schema(a, .Any)
}

// Lower a runtime JSON array of Mode B parameter descriptors returned by worker INIT_OK.
@(require_results)
parse_json_param_schemas :: proc(a: ^arena.Arena, val: json.Value) -> ([]^Fuzz_Schema, bool) {
	arr, is_arr := val.(json.Array)
	if !is_arr {
		return nil, false
	}
	a_alloc := arena.allocator(a)
	out, err := make([]^Fuzz_Schema, len(arr), a_alloc)
	if err != .None {
		return nil, false
	}
	for elem, i in arr {
		sc, ok := _parse_json_schema_node(a, elem, 0)
		if !ok {
			return nil, false
		}
		out[i] = sc
	}
	return out, true
}

@(private = "file", require_results)
_json_as_f64 :: proc "contextless" (v: json.Value) -> (f64, bool) {
	#partial switch n in v {
	case json.Float:
		fv := f64(n)
		if !math.is_nan(fv) && !math.is_inf(fv, 0) {
			return fv, true
		}
	case json.Integer:
		return f64(n), true
	}
	return 0, false
}

@(private = "file", require_results)
_parse_json_schema_node :: proc(a: ^arena.Arena, v: json.Value, depth: int) -> (^Fuzz_Schema, bool) {
	if depth > 12 {
		return _new_schema(a, .Any), true
	}
	if s_str, is_s := v.(json.String); is_s {
		return _schema_from_kind_name(a, string(s_str)), true
	}
	obj, is_obj := v.(json.Object)
	if !is_obj {
		return nil, false
	}
	kind_v, has_kind := obj["kind"]
	if !has_kind {
		return nil, false
	}
	kind_s, is_ks := kind_v.(json.String)
	if !is_ks {
		return nil, false
	}
	kind_str := string(kind_s)
	s := _schema_from_kind_name(a, kind_str)
	is_literal_kind := kind_str == "literal"
	a_alloc := arena.allocator(a)

	if mv, ok := obj["min"]; ok {
		if fv, fok := _json_as_f64(mv); fok {
			s.has_min = true
			s.min_val = fv
		}
	}
	if mv, ok := obj["max"]; ok {
		if fv, fok := _json_as_f64(mv); fok {
			s.has_max = true
			s.max_val = fv
		}
	}
	if mv, ok := obj["minLen"]; ok {
		if fv, fok := _json_as_f64(mv); fok && fv >= 0 {
			s.has_min_len = true
			s.min_len = int(min(fv, 4096.0))
		}
	}
	if mv, ok := obj["maxLen"]; ok {
		if fv, fok := _json_as_f64(mv); fok && fv >= 0 {
			s.has_max_len = true
			s.max_len = int(min(fv, 4096.0))
		}
	}
	if pv, ok := obj["pattern"]; ok {
		if ps, is_ps := pv.(json.String); is_ps {
			s.pattern, _ = arena.alloc_string(a, string(ps))
		}
	}
	if vv, ok := obj["value"]; ok {
		// CRITICAL (P0-17): ONLY treat "value" as a literal when kind === "literal"!
		if is_literal_kind {
			#partial switch val in vv {
			case json.String:
				s.kind = .Literal_String
				s.lit_str, _ = arena.alloc_string(a, string(val))
			case json.Boolean:
				s.kind = .Literal_Bool
				s.lit_bool = bool(val)
			case json.Null:
				s.kind = .Null
			case:
				if fv, fok := _json_as_f64(vv); fok {
					s.kind = .Literal_Number
					s.lit_num = fv
				}
			}
		} else if sc, sok := _parse_json_schema_node(a, vv, depth + 1); sok {
			s.val_schema = sc
		} else {
			return nil, false
		}
	}
	for elem_key in ([3]string{"items", "inner", "of"}) {
		if iv, ok := obj[elem_key]; ok {
			if iarr, is_arr := iv.(json.Array); is_arr && s.kind == .Tuple {
				vars, _ := make([]^Fuzz_Schema, len(iarr), a_alloc)
				for el, i in iarr {
					sc, sok := _parse_json_schema_node(a, el, depth + 1)
					if !sok {
						return nil, false
					}
					vars[i] = sc
				}
				s.variants = vars
			} else if sc, sok := _parse_json_schema_node(a, iv, depth + 1); sok {
				s.elem = sc
			}
		}
	}
	if kv, ok := obj["key"]; ok {
		if sc, sok := _parse_json_schema_node(a, kv, depth + 1); sok {
			s.key_schema = sc
		}
	}
	for var_key in ([2]string{"values", "variants"}) {
		if vv, ok := obj[var_key]; ok {
			if varr, is_arr := vv.(json.Array); is_arr {
				vars, _ := make([]^Fuzz_Schema, len(varr), a_alloc)
				for el, i in varr {
					#partial switch ev in el {
					case json.String:
						ls := _new_schema(a, .Literal_String)
						ls.lit_str, _ = arena.alloc_string(a, string(ev))
						vars[i] = ls
					case json.Boolean:
						lb := _new_schema(a, .Literal_Bool)
						lb.lit_bool = bool(ev)
						vars[i] = lb
					case json.Null:
						vars[i] = _new_schema(a, .Null)
					case json.Object:
						sc, sok := _parse_json_schema_node(a, el, depth + 1)
						if !sok {
							return nil, false
						}
						vars[i] = sc
					case:
						if fv, fok := _json_as_f64(el); fok {
							ln := _new_schema(a, .Literal_Number)
							ln.lit_num = fv
							vars[i] = ln
						} else {
							vars[i] = _new_schema(a, .Any)
						}
					}
				}
				s.variants = vars
			}
		}
	}
	if fv, ok := obj["fields"]; ok {
		if fobj, is_fo := fv.(json.Object); is_fo {
			flist, _ := make([dynamic]Fuzz_Schema_Field, 0, len(fobj), a_alloc)
			for k, val in fobj {
				fsc, fsok := _parse_json_schema_node(a, val, depth + 1)
				if !fsok {
					return nil, false
				}
				kc, _ := arena.alloc_string(a, k)
				_, _ = append(&flist, Fuzz_Schema_Field{
					name     = kc,
					schema   = fsc,
					optional = fsc.kind == .Optional,
				})
			}
			s.fields = flist[:]
		}
	}
	return s, true
}

// =============================================================================
// Workspace-Only Non-.d.ts ResolveMap + Module Format + AST Dictionary Builder
// =============================================================================

@(private = "file")
_Spec_Import_Collector :: struct {
	specs: ^[dynamic]string,
}

@(private = "file")
_collect_import_specifiers :: proc(ctx: ^ast.Walk_Ctx, node: ast.Ast_Node) -> ast.Walk_Control {
	col := (^_Spec_Import_Collector)(ctx.user_data)
	if col == nil || col.specs == nil {
		return .Stop
	}
	#partial switch n in node {
	case ^ast.Import_Declaration:
		if n != nil && n.import_kind != .Type && n.source != nil {
			_, _ = append(col.specs, string(n.source.value))
		}
	case ^ast.Export_From_Declaration:
		if n != nil && n.export_kind != .Type && n.source != nil {
			_, _ = append(col.specs, string(n.source.value))
		}
	case ^ast.Export_All_Declaration:
		if n != nil && n.export_kind != .Type && n.source != nil {
			_, _ = append(col.specs, string(n.source.value))
		}
	case ^ast.Ts_Import_Equals_Declaration:
		if n != nil && n.import_kind != .Type {
			if ext, is_ext := n.module_reference.(^ast.Ts_External_Module_Reference); is_ext && ext != nil && ext.expression != nil {
				_, _ = append(col.specs, string(ext.expression.value))
			}
		}
	case ^ast.Import_Expr:
		if n != nil {
			if sl, is_s := n.source.(^ast.String_Literal); is_s && sl != nil {
				_, _ = append(col.specs, string(sl.value))
			}
		}
	case ^ast.Call_Expr:
		if n != nil && len(n.arguments) == 1 {
			if id, is_id := n.callee.(^ast.Ident_Ref); is_id && id != nil && id.name == "require" {
				if sl, is_s := n.arguments[0].(^ast.String_Literal); is_s && sl != nil {
					_, _ = append(col.specs, string(sl.value))
				}
			}
		}
	}
	return .Continue
}

@(private = "file", require_results)
_detect_file_module_format :: proc(
	meta: program.Program_File_Meta,
	f: ^binder.File_Bind_Result,
	res: ^resolver.Resolver,
) -> string {
	p := meta.path
	if strings.has_suffix(p, ".json") {
		return "json"
	}
	if strings.has_suffix(p, ".mjs") || strings.has_suffix(p, ".mts") {
		return "module"
	}
	if strings.has_suffix(p, ".cjs") || strings.has_suffix(p, ".cts") {
		return "commonjs"
	}
	if f != nil && f.is_external_module {
		return "module"
	}
	if res != nil {
		dir := resolver.dirname(p)
		if pkg := resolver.find_nearest_package_json(res, dir); pkg != nil && pkg.valid {
			if pkg.type_is_module {
				return "module"
			}
			return "commonjs"
		}
	}
	if strings.has_suffix(p, ".ts") || strings.has_suffix(p, ".tsx") {
		return "module"
	}
	return "commonjs"
}

@(private = "file")
_build_resolve_map_and_dict :: proc(
	spec: ^Fuzz_Target_Spec,
	prog: ^program.Program,
	target_fid: binder.File_Id,
	allocator: mem.Allocator,
) {
	a_alloc := arena.allocator(&spec.arena)
	edges_dyn, _ := make([dynamic]Resolve_Edge, 0, 16, a_alloc)
	formats_dyn, _ := make([dynamic]File_Format_Entry, 0, 16, a_alloc)
	ws_files_dyn, _ := make([dynamic]string, 0, 16, a_alloc)

	res_arena: arena.Arena
	res_inited := false
	res: resolver.Resolver
	if arena.init(&res_arena, arena.Arena_Options{mode = .Growing_VM, reserve_size = 128 * mem.Kilobyte}) == nil {
		res_inited = true
		resolver.resolver_init(&res, &res_arena, resolver.os_fs_hooks(), {})
	}
	defer if res_inited {
		resolver.resolver_destroy(&res)
		arena.destroy(&res_arena)
	}

	direct_imports, _ := make(map[binder.File_Id]struct{}, 16, allocator)
	defer delete(direct_imports)
	direct_import_order, _ := make([dynamic]binder.File_Id, 0, 16, allocator)
	defer delete(direct_import_order)
	direct_imports[target_fid] = {}
	_, _ = append(&direct_import_order, target_fid)

	spec_buf, _ := make([dynamic]string, 0, 16, allocator)
	defer delete(spec_buf)

	for meta in prog.files {
		if !is_workspace_runtime_file(meta) {
			continue
		}

		f := binder.get_file(&prog.pb, meta.file_id)
		path_copy, _ := arena.alloc_string(&spec.arena, meta.path)
		_, _ = append(&ws_files_dyn, path_copy)

		fmt_str := _detect_file_module_format(meta, f, &res if res_inited else nil)
		_, _ = append(&formats_dyn, File_Format_Entry{
			file_path = path_copy,
			format    = fmt_str,
		})

		if meta.prog == nil || strings.has_suffix(meta.path, ".json") {
			continue
		}
		clear(&spec_buf)
		col := _Spec_Import_Collector{specs = &spec_buf}
		wctx: ast.Walk_Ctx
		ast.walk_ctx_init(&wctx, allocator, &col)
		visitor := ast.Visitor{enter_node = _collect_import_specifiers}
		ast.walk_program(meta.prog, &visitor, &wctx)
		ast.walk_ctx_destroy(&wctx)

		for imp_spec in spec_buf {
			to_fid, found := binder.program_binder_get_module_edge(&prog.pb, meta.file_id, imp_spec)
			if !found || int(to_fid) >= len(prog.files) {
				continue
			}
			to_meta := prog.files[to_fid]
			if !is_workspace_runtime_file(to_meta) {
				continue
			}
			spec_copy, _ := arena.alloc_string(&spec.arena, imp_spec)
			target_copy, _ := arena.alloc_string(&spec.arena, to_meta.path)
			_, _ = append(&edges_dyn, Resolve_Edge{
				from_file   = path_copy,
				specifier   = spec_copy,
				target_file = target_copy,
			})
			if meta.file_id == target_fid {
				if _, seen_di := direct_imports[to_fid]; !seen_di {
					direct_imports[to_fid] = {}
					_, _ = append(&direct_import_order, to_fid)
				}
			}
		}
	}

	seen_json, _ := make(map[string]struct{}, 8, allocator)
	defer delete(seen_json)

	// Iterate in deterministic insertion order (target file first, then direct imports in AST order)
	// so `--seed` reproducibility never depends on randomized map iteration order!
	for fid in direct_import_order {
		if int(fid) >= len(prog.files) {
			continue
		}
		fmeta := prog.files[fid]
		if strings.has_suffix(fmeta.path, ".json") {
			seen_json[fmeta.path] = {}
			// Note: `program` synthesizes a `.d.ts` declaration into `fmeta.sf.text` for `resolveJsonModule`,
			// so always read the raw `.json` text on disk to extract literal dictionary tokens.
			fuzz_dict_extract_json_file(&spec.dict, fmeta.path, allocator)
		} else if fmeta.prog != nil {
			fuzz_dict_extract_program(&spec.dict, fmeta.prog)
		}
	}

	// Also seed static dictionary tokens from any resolved workspace `.json` module (including transitive
	// imports and tsconfig path aliases like `@lib/meta.json` — Study 3 P1 #1).
	for edge in edges_dyn {
		if !strings.has_suffix(edge.target_file, ".json") {
			continue
		}
		if _, dup := seen_json[edge.target_file]; dup {
			continue
		}
		seen_json[edge.target_file] = {}
		fuzz_dict_extract_json_file(&spec.dict, edge.target_file, allocator)
	}

	spec.resolve_edges = edges_dyn[:]
	spec.file_formats = formats_dyn[:]
	spec.workspace_files = ws_files_dyn[:]
}
