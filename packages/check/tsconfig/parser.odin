#+vet explicit-allocators
package tsconfig

import "core:mem"
import "core:strings"
import json "../../json"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"

// Default maximum depth for tsconfig `extends` chains before emitting an error.
DEFAULT_MAX_EXTENDS_DEPTH :: u32(32)

// Hard ceiling for `extends` chain depth to guarantee bounded stack space.
MAX_EXTENDS_DEPTH :: u32(64)

// Virtual filesystem callback returning `(contents, ok)` allocated with `alloc` (or static).
File_Reader :: #type proc(path: string, alloc: mem.Allocator, user_data: rawptr) -> (string, bool)

// Configuration for loading and resolving a tsconfig.json and its `extends` chain.
Load_Options :: struct {
	reader:            File_Reader,
	user_data:         rawptr,
	max_extends_depth: u32,
}

// Output of loading or parsing a tsconfig.json file.
Load_Result :: struct {
	config:     Tsconfig,
	has_errors: bool,
}

// Load a tsconfig.json from `path` using `opts.reader` (or `default_os_file_reader` if nil),
// resolving `extends` chains, `${configDir}`, and strict inheritance into arena `a`.
@(require_results)
load_tsconfig :: proc(
	a: ^arena.Arena,
	path: string,
	bag: ^diag.Diag_Bag = nil,
	opts: Load_Options = {},
) -> Load_Result {
	if a == nil {
		emit_error(bag, sp.SOURCE_ID_FIRST, sp.SPAN_EMPTY, "tsconfig.nil_arena", "arena", "nil", "arena must not be nil")
		return Load_Result{has_errors = true}
	}

	reader := opts.reader
	if reader == nil {
		reader = default_os_file_reader
	}
	norm_path := norm_path_arena(a, path)
	text, ok := reader(norm_path, arena.allocator(a), opts.user_data)
	if !ok && norm_path != path {
		text, ok = reader(path, arena.allocator(a), opts.user_data)
	}
	if !ok {
		emit_error(
			bag,
			sp.SOURCE_ID_FIRST,
			sp.SPAN_EMPTY,
			"tsconfig.file_not_found",
			"tsconfig.json",
			norm_path,
			"failed to read tsconfig file",
		)
		return Load_Result{has_errors = true}
	}

	return parse_tsconfig_source(a, norm_path, text, bag, opts)
}

// Parse an in-memory tsconfig.json source string located at `config_path`, resolving `extends`
// chains via `opts.reader` (or OS disk if nil), substituting `${configDir}`, and finalizing options.
@(require_results)
parse_tsconfig_source :: proc(
	a: ^arena.Arena,
	config_path: string,
	text: string,
	bag: ^diag.Diag_Bag = nil,
	opts: Load_Options = {},
) -> Load_Result {
	if a == nil {
		emit_error(bag, sp.SOURCE_ID_FIRST, sp.SPAN_EMPTY, "tsconfig.nil_arena", "arena", "nil", "arena must not be nil")
		return Load_Result{has_errors = true}
	}

	norm_path := norm_path_arena(a, config_path)
	root_dir := path_dir_arena(a, norm_path)

	max_depth := opts.max_extends_depth if opts.max_extends_depth > 0 else DEFAULT_MAX_EXTENDS_DEPTH
	if max_depth > MAX_EXTENDS_DEPTH {
		max_depth = MAX_EXTENDS_DEPTH
	}

	reader := opts.reader
	if reader == nil {
		reader = default_os_file_reader
	}

	ctx := Loader_Ctx{
		a               = a,
		bag             = bag,
		reader          = reader,
		user_data       = opts.user_data,
		root_config_dir = root_dir,
		max_depth       = max_depth,
		next_source_id  = u32(sp.SOURCE_ID_FIRST),
	}

	cfg := Tsconfig{
		config_path = norm_path,
		config_dir  = root_dir,
	}

	append(&ctx.active_stack, norm_path)
	parse_layer_into(&ctx, norm_path, text, &cfg, is_root = true)
	_, _ = pop_safe(&ctx.active_stack)

	finalize_compiler_options(&cfg.options)
	return Load_Result{
		config     = cfg,
		has_errors = ctx.has_errors,
	}
}

// Return true iff `cfg` is a solution-style tsconfig (`"files": []`, no `"include"`, and
// at least one project reference) that owns zero source files of its own.
@(require_results)
tsconfig_is_solution_only :: proc "contextless" (cfg: ^Tsconfig) -> bool {
	if cfg == nil {
		return false
	}
	return len(cfg.references) > 0 && cfg.has_files && len(cfg.files) == 0 && !cfg.has_include
}

// Resolve a single project reference `ref_path` relative to `config_dir` (handling both explicit
// `.json` config files and directory paths resolving to `<dir>/tsconfig.json`).
@(require_results)
resolve_reference_path :: proc(
	a: ^arena.Arena,
	config_dir: string,
	ref_path: string,
	opts: Load_Options = {},
) -> (
	resolved_path: string,
	ok: bool,
) {
	if a == nil || len(ref_path) == 0 {
		return "", false
	}
	resolved, _, found := _read_reference_candidate(a, config_dir, ref_path, opts)
	return resolved, found
}

// Recursively discover all runnable project tsconfig paths reachable from `root_path` via
// `"references": [{ "path": "..." }]`, with cycle detection and deduplication.
//
// Contract:
// - Pure solution-style tsconfigs (`"files": []`, no `"include"`, non-empty `"references"`) are
//   expanded into their referenced project tsconfigs and omitted from the returned slice.
// - Tsconfigs that have BOTH own source files AND `"references"` are included alongside their
//   referenced projects.
// - Returned `configs` slice and its strings are allocated in `a`.
@(require_results)
collect_project_tsconfigs :: proc(
	a: ^arena.Arena,
	root_path: string,
	bag: ^diag.Diag_Bag = nil,
	opts: Load_Options = {},
	scratch_alloc: mem.Allocator = context.allocator,
) -> (
	configs: []string,
	has_errors: bool,
) {
	if a == nil || len(root_path) == 0 {
		return nil, true
	}

	visited, v_err := make(map[string]struct{}, 16, scratch_alloc)
	if v_err != .None {
		return nil, true
	}
	defer delete(visited)

	out, o_err := make([dynamic]string, 0, 8, scratch_alloc)
	if o_err != .None {
		return nil, true
	}
	defer delete(out)

	reader := opts.reader
	if reader == nil {
		reader = default_os_file_reader
	}
	norm_root := norm_path_arena(a, root_path)
	root_text, read_ok := reader(norm_root, arena.allocator(a), opts.user_data)
	if !read_ok && norm_root != root_path {
		root_text, read_ok = reader(root_path, arena.allocator(a), opts.user_data)
	}
	if !read_ok {
		emit_error(
			bag,
			sp.SOURCE_ID_FIRST,
			sp.SPAN_EMPTY,
			"tsconfig.file_not_found",
			"tsconfig.json",
			norm_root,
			"failed to read tsconfig file",
		)
		return nil, true
	}

	_collect_project_rec(a, norm_root, root_text, bag, opts, &visited, &out, &has_errors, 0)

	if len(out) == 0 {
		return nil, has_errors
	}
	final_slice, s_err := arena.alloc_slice_clone(a, out[:])
	if s_err != nil {
		return nil, true
	}
	return final_slice, has_errors
}

@(private = "file")
_collect_project_rec :: proc(
	a: ^arena.Arena,
	norm_path: string,
	text: string,
	bag: ^diag.Diag_Bag,
	opts: Load_Options,
	visited: ^map[string]struct{},
	out: ^[dynamic]string,
	has_errors: ^bool,
	depth: u32,
) {
	if _, seen := visited^[norm_path]; seen {
		return
	}
	visited^[norm_path] = {}

	if depth > MAX_EXTENDS_DEPTH {
		has_errors^ = true
		emit_error(
			bag,
			sp.SOURCE_ID_FIRST,
			sp.SPAN_EMPTY,
			"tsconfig.references_depth_limit",
			"bounded project references graph",
			norm_path,
			"tsconfig project references exceeded maximum depth",
		)
		return
	}

	res := parse_tsconfig_source(a, norm_path, text, bag, opts)
	if res.has_errors {
		has_errors^ = true
	}

	if !tsconfig_is_solution_only(&res.config) {
		_, _ = append(out, norm_path)
	}

	for ref_path in res.config.references {
		ref_resolved, ref_text, ok := _read_reference_candidate(a, res.config.config_dir, ref_path, opts)
		if !ok {
			has_errors^ = true
			emit_error(
				bag,
				sp.SOURCE_ID_FIRST,
				sp.SPAN_EMPTY,
				"tsconfig.reference_not_found",
				"resolvable project reference tsconfig",
				ref_path,
				"could not find referenced tsconfig file",
			)
			continue
		}
		if _, seen := visited^[ref_resolved]; seen {
			continue
		}
		_collect_project_rec(a, ref_resolved, ref_text, bag, opts, visited, out, has_errors, depth + 1)
	}
}

@(private = "file", require_results)
_read_reference_candidate :: proc(
	a: ^arena.Arena,
	config_dir: string,
	ref_path: string,
	opts: Load_Options,
) -> (
	resolved_path: string,
	text: string,
	ok: bool,
) {
	reader := opts.reader
	if reader == nil {
		reader = default_os_file_reader
	}
	alloc := arena.allocator(a)
	base := norm_path_arena(a, ref_path) if is_abs_path(ref_path) else join_and_norm_arena(a, config_dir, ref_path)

	// 1. Exact tsconfig file path (e.g. `./tsconfig.app.json`).
	if data, hit := reader(base, alloc, opts.user_data); hit {
		return base, data, true
	}

	// 2. Directory containing `tsconfig.json` (e.g. `./packages/core` -> `./packages/core/tsconfig.json`).
	dir_cfg := join_and_norm_arena(a, base, "tsconfig.json")
	if data, hit := reader(dir_cfg, alloc, opts.user_data); hit {
		return dir_cfg, data, true
	}

	// 3. Fallback `.json` suffix when omitted (e.g. `./tsconfig.app` -> `./tsconfig.app.json`).
	if !ends_with_fold_str(base, ".json") {
		with_json, _ := arena.alloc_concat(a, base, ".json")
		if data, hit := reader(with_json, alloc, opts.user_data); hit {
			return with_json, data, true
		}
	}

	return base, "", false
}

// --- Internal Loader State & Recursive Layer Resolution ---

@(private = "file")
Loader_Ctx :: struct {
	a:               ^arena.Arena,
	bag:             ^diag.Diag_Bag,
	reader:          File_Reader,
	user_data:       rawptr,
	root_config_dir: string,
	max_depth:       u32,
	next_source_id:  u32,
	active_stack:    [dynamic; int(MAX_EXTENDS_DEPTH) + 1]string,
	has_errors:      bool,
}

@(private = "file")
parse_layer_into :: proc(
	ctx: ^Loader_Ctx,
	layer_path: string,
	text: string,
	dst: ^Tsconfig,
	is_root: bool,
) {
	sid := sp.Source_Id(ctx.next_source_id)
	ctx.next_source_id += 1

	sf, sf_err := source.from_string(sid, layer_path, text, {})
	if sf_err != nil {
		ctx.has_errors = true
		emit_error(ctx.bag, sid, sp.SPAN_EMPTY, "tsconfig.file_too_large", "tsconfig", layer_path, "tsconfig file exceeds maximum source size")
		return
	}

	res := json.parse(ctx.a, &sf, ctx.bag, json.JSON_OPTIONS_JSONC)
	if res.has_errors || res.doc == nil || !res.doc.has_root {
		ctx.has_errors = true
		err_span := res.doc.span if res.doc != nil else sp.SPAN_EMPTY
		emit_error(ctx.bag, sid, err_span, "tsconfig.invalid_json", "valid JSONC object", "", "malformed tsconfig.json syntax")
		return
	}

	root_obj, is_obj := json.value_object(&res.doc.root)
	if !is_obj {
		ctx.has_errors = true
		emit_error(
			ctx.bag,
			sid,
			res.doc.root.span,
			"tsconfig.root_not_object",
			"object",
			json_kind_name(res.doc.root.kind),
			"tsconfig root must be a JSON object",
		)
		return
	}

	layer_dir := path_dir_arena(ctx.a, layer_path)

	// 1. Resolve `extends` first so parent layers populate `dst` before this layer overrides them.
	if ext_member, has_ext := json.object_get(root_obj, "extends"); has_ext {
		resolve_extends_member(ctx, sid, layer_dir, ext_member, dst)
	}

	// 2. Parse `compilerOptions` and merge onto `dst.options` (this layer wins over parents).
	if co_member, has_co := json.object_get(root_obj, "compilerOptions"); has_co {
		if co_obj, ok := json.value_object(&co_member.value); ok {
			layer_opts: Compiler_Options
			parse_compiler_options(ctx, sid, layer_dir, co_obj, &layer_opts)
			merge_compiler_options(&dst.options, &layer_opts)
		} else {
			ctx.has_errors = true
			emit_error(
				ctx.bag,
				sid,
				co_member.value.span,
				"tsconfig.invalid_option_type",
				"object",
				json_kind_name(co_member.value.kind),
				"compilerOptions must be a JSON object",
			)
		}
	}

	// 3. Parse top-level `files`, `include`, `exclude` (child replaces parent when present).
	if files_m, has_f := json.object_get(root_obj, "files"); has_f {
		if arr, ok := parse_path_string_array(ctx, sid, layer_dir, &files_m.value, "files"); ok {
			dst.files = arr
			dst.has_files = true
		}
	}
	if inc_m, has_i := json.object_get(root_obj, "include"); has_i {
		if arr, ok := parse_path_string_array(ctx, sid, layer_dir, &inc_m.value, "include"); ok {
			dst.include = arr
			dst.has_include = true
		}
	}
	if exc_m, has_e := json.object_get(root_obj, "exclude"); has_e {
		if arr, ok := parse_path_string_array(ctx, sid, layer_dir, &exc_m.value, "exclude"); ok {
			dst.exclude = arr
			dst.has_exclude = true
		}
	}

	// 4. Parse `references` only on the root config (project references are not inherited in TS).
	if is_root {
		if ref_m, has_r := json.object_get(root_obj, "references"); has_r {
			parse_references(ctx, sid, layer_dir, &ref_m.value, dst)
		}
	}
}

@(private = "file")
resolve_extends_member :: proc(
	ctx: ^Loader_Ctx,
	sid: sp.Source_Id,
	layer_dir: string,
	member: ^json.Member,
	dst: ^Tsconfig,
) {
	if s, is_str := json.value_string(&member.value); is_str {
		resolve_single_extends(ctx, sid, layer_dir, s, member.value.span, dst)
		return
	}
	if arr, is_arr := json.value_array(&member.value); is_arr {
		// TS 5.0 array extends: applied in order so later entries override earlier entries.
		for &elem in arr {
			s, ok := json.value_string(&elem)
			if !ok {
				ctx.has_errors = true
				emit_error(
					ctx.bag,
					sid,
					elem.span,
					"tsconfig.invalid_extends",
					"string",
					json_kind_name(elem.kind),
					"each entry in extends array must be a string",
				)
				continue
			}
			resolve_single_extends(ctx, sid, layer_dir, s, elem.span, dst)
		}
		return
	}
	ctx.has_errors = true
	emit_error(
		ctx.bag,
		sid,
		member.value.span,
		"tsconfig.invalid_extends",
		"string | string[]",
		json_kind_name(member.value.kind),
		"extends must be a string or array of strings",
	)
}

@(private = "file")
resolve_single_extends :: proc(
	ctx: ^Loader_Ctx,
	sid: sp.Source_Id,
	layer_dir: string,
	raw_spec: string,
	val_span: sp.Span,
	dst: ^Tsconfig,
) {
	if len(raw_spec) == 0 {
		ctx.has_errors = true
		emit_error(ctx.bag, sid, val_span, "tsconfig.invalid_extends", "non-empty path", "", "extends path must not be empty")
		return
	}

	if u32(len(ctx.active_stack)) >= ctx.max_depth {
		ctx.has_errors = true
		emit_error(ctx.bag, sid, val_span, "tsconfig.extends_depth_limit", "", raw_spec, "tsconfig extends chain exceeded maximum depth")
		return
	}

	has_cfg_dir := strings.contains(raw_spec, CONFIG_DIR_VAR)
	resolved_path, text: string
	found: bool
	if has_cfg_dir {
		spec := substitute_config_dir(ctx.a, raw_spec, ctx.root_config_dir)
		resolved_path, text, found = try_read_config_candidates(ctx, spec)
	} else {
		resolved_path, text, found = probe_extends_target(ctx, layer_dir, raw_spec)
	}
	if !found {
		// Still check if the direct candidate would have been a cycle (e.g. self-referencing unfound path).
		ctx.has_errors = true
		emit_error(ctx.bag, sid, val_span, "tsconfig.extends_not_found", "resolvable tsconfig path", raw_spec, "could not resolve extends target")
		return
	}

	// Cycle detection against active extends stack.
	for active in ctx.active_stack {
		if active == resolved_path {
			ctx.has_errors = true
			emit_error(ctx.bag, sid, val_span, "tsconfig.extends_cycle", "acyclic extends chain", resolved_path, "circular tsconfig extends detected")
			return
		}
	}

	append(&ctx.active_stack, resolved_path)
	parse_layer_into(ctx, resolved_path, text, dst, is_root = false)
	_, _ = pop_safe(&ctx.active_stack)
}

// Probe relative, absolute, or bare-specifier (node_modules) extends targets via ctx.reader.
@(private = "file", require_results)
probe_extends_target :: proc(
	ctx: ^Loader_Ctx,
	layer_dir: string,
	spec: string,
) -> (
	resolved_path: string,
	text: string,
	ok: bool,
) {
	if is_relative_spec(spec) || is_abs_path(spec) {
		base := spec if is_abs_path(spec) else join_and_norm_arena(ctx.a, layer_dir, spec)
		if p, t, hit, blocked := try_read_package_json_extends(ctx, base, "", exports_only = true); hit {
			return p, t, true
		} else if blocked {
			return "", "", false
		}
		if p, t, hit := try_read_config_candidates(ctx, base); hit {
			return p, t, true
		}
		if p, t, hit, _ := try_read_package_json_extends(ctx, base, "", exports_only = false); hit {
			return p, t, true
		}
		return "", "", false
	}

	pkg_name, subpath := split_package_specifier(spec)

	// Bare package specifier: walk ancestor directories searching `<dir>/node_modules/<spec>`.
	// Per Node/TS ESM resolution, `<pkg>/package.json` `"exports"` takes precedence over
	// `<pkg>/tsconfig.json` and blocks fallback to `"main"` or direct file probes when declared.
	cur_dir := layer_dir
	for {
		nm_base := join_and_norm_arena(ctx.a, cur_dir, "node_modules")
		if len(pkg_name) > 0 {
			pkg_dir := join_and_norm_arena(ctx.a, nm_base, pkg_name)
			if p, t, hit, blocked := try_read_package_json_extends(ctx, pkg_dir, subpath, exports_only = true); hit {
				return p, t, true
			} else if blocked {
				return "", "", false
			}
		}
		cand := join_and_norm_arena(ctx.a, nm_base, spec)
		if p, t, hit := try_read_config_candidates(ctx, cand); hit {
			return p, t, true
		}
		if len(pkg_name) > 0 {
			pkg_dir := join_and_norm_arena(ctx.a, nm_base, pkg_name)
			if p, t, hit, _ := try_read_package_json_extends(ctx, pkg_dir, subpath, exports_only = false); hit {
				return p, t, true
			}
		}
		parent := path_dir_arena(ctx.a, cur_dir)
		if parent == cur_dir || len(cur_dir) == 0 {
			break
		}
		cur_dir = parent
	}
	return "", "", false
}

// Split a bare package specifier into `(pkg_name, subpath)` handling scoped (`@scope/pkg/sub`)
// and unscoped (`pkg/sub`) specifiers.
@(private = "file", require_results)
split_package_specifier :: proc "contextless" (spec: string) -> (pkg_name: string, subpath: string) {
	if len(spec) == 0 {
		return "", ""
	}
	if spec[0] == '@' {
		first_slash := -1
		for i in 1 ..< len(spec) {
			if spec[i] == '/' || spec[i] == '\\' {
				first_slash = i
				break
			}
		}
		if first_slash < 0 || first_slash + 1 >= len(spec) {
			return "", ""
		}
		second_slash := -1
		for i in first_slash + 1 ..< len(spec) {
			if spec[i] == '/' || spec[i] == '\\' {
				second_slash = i
				break
			}
		}
		if second_slash < 0 {
			return spec, ""
		}
		return spec[:second_slash], spec[second_slash + 1:]
	}
	for i in 0 ..< len(spec) {
		if spec[i] == '/' || spec[i] == '\\' {
			return spec[:i], spec[i + 1:]
		}
	}
	return spec, ""
}

// Probe `<pkg_dir>/package.json` `"exports"` and `"main"` fields to resolve a tsconfig `extends` target.
// If `"exports"` is declared on `package.json` and does not resolve `subpath`, returns `blocked_by_exports = true`
// so callers do NOT fall back to `"main"` or direct `<pkg_dir>/tsconfig.json` per Node/TS ESM rules.
@(private = "file", require_results)
try_read_package_json_extends :: proc(
	ctx: ^Loader_Ctx,
	pkg_dir: string,
	subpath: string,
	exports_only: bool,
) -> (
	resolved_path: string,
	text: string,
	ok: bool,
	blocked_by_exports: bool,
) {
	pkg_json_path := join_and_norm_arena(ctx.a, pkg_dir, "package.json")
	alloc := arena.allocator(ctx.a)
	pkg_data, hit := ctx.reader(pkg_json_path, alloc, ctx.user_data)
	if !hit || len(pkg_data) == 0 {
		return "", "", false, false
	}

	sf, sf_err := source.from_string(sp.SOURCE_ID_NONE, pkg_json_path, pkg_data, {})
	if sf_err != nil {
		return "", "", false, false
	}
	res := json.parse(ctx.a, &sf, nil, json.JSON_OPTIONS_JSONC)
	if res.has_errors || res.doc == nil || !res.doc.has_root {
		return "", "", false, false
	}
	root_obj, is_obj := json.value_object(&res.doc.root)
	if !is_obj {
		return "", "", false, false
	}

	// 1. Check `"exports"` (supports string, condition object, subpath map, and `*` wildcard patterns).
	if exp_m, has_exp := json.object_get(root_obj, "exports"); has_exp {
		if target, ok_exp := resolve_pkg_exports_target(ctx.a, &exp_m.value, subpath); ok_exp && len(target) > 0 {
			target_abs := target if is_abs_path(target) else join_and_norm_arena(ctx.a, pkg_dir, target)
			if p, t, r_hit := try_read_config_candidates(ctx, target_abs); r_hit {
				return p, t, true, false
			}
		}
		// `"exports"` is authoritative: never fall through to `"main"` or direct file probes.
		return "", "", false, true
	}

	if exports_only {
		return "", "", false, false
	}

	// 2. Fallback to `"main"` only when `"exports"` is absent and extending the package root (`subpath == ""`).
	if len(subpath) == 0 {
		if main_m, has_main := json.object_get(root_obj, "main"); has_main {
			if main_s, is_s := json.value_string(&main_m.value); is_s && len(main_s) > 0 {
				target_abs := main_s if is_abs_path(main_s) else join_and_norm_arena(ctx.a, pkg_dir, main_s)
				if p, t, r_hit := try_read_config_candidates(ctx, target_abs); r_hit {
					return p, t, true, false
				}
			}
		}
	}

	return "", "", false, false
}

@(private = "file", require_results)
resolve_pkg_exports_target :: proc(
	a: ^arena.Arena,
	exports_val: ^json.Value,
	subpath: string,
) -> (string, bool) {
	if exports_val == nil {
		return "", false
	}

	// Shorthand `"exports": "./tsconfig.json"` applies only to package root (`subpath == ""`).
	if s, is_s := json.value_string(exports_val); is_s {
		if len(subpath) == 0 {
			return s, true
		}
		return "", false
	}

	obj, is_obj := json.value_object(exports_val)
	if !is_obj || len(obj.members) == 0 {
		return "", false
	}

	// Detect whether this object is a subpath map (keys start with `.`) or a condition map.
	has_subpath_keys := false
	for &m in obj.members {
		if len(m.key) > 0 && m.key[0] == '.' {
			has_subpath_keys = true
			break
		}
	}

	if !has_subpath_keys {
		if len(subpath) == 0 {
			return resolve_exports_condition_value(exports_val, 0)
		}
		return "", false
	}

	req_key: string
	if len(subpath) == 0 {
		req_key = "."
	} else {
		req_key, _ = arena.alloc_concat(a, "./", subpath)
	}

	// 1. Exact subpath match.
	if m, found := json.object_get(obj, req_key); found {
		return resolve_exports_condition_value(&m.value, 0)
	}

	// 2. Wildcard subpath pattern match (e.g. `"./tsconfigs/*": "./tsconfigs/*.json"`),
	// selecting the longest matching prefix.
	best_prefix_len := -1
	best_target := ""
	best_capture := ""
	for &m in obj.members {
		star_idx := strings.index_byte(m.key, '*')
		if star_idx < 0 {
			continue
		}
		pre := m.key[:star_idx]
		suf := m.key[star_idx + 1:]
		if len(req_key) < len(pre) + len(suf) {
			continue
		}
		if !strings.has_prefix(req_key, pre) || !strings.has_suffix(req_key, suf) {
			continue
		}
		if len(pre) > best_prefix_len {
			if raw_t, ok := resolve_exports_condition_value(&m.value, 0); ok && len(raw_t) > 0 {
				best_prefix_len = len(pre)
				best_target = raw_t
				best_capture = req_key[len(pre):len(req_key) - len(suf)]
			}
		}
	}

	if best_prefix_len >= 0 {
		if strings.index_byte(best_target, '*') >= 0 {
			replaced, _ := strings.replace_all(best_target, "*", best_capture, arena.allocator(a))
			return replaced, true
		}
		return best_target, true
	}

	return "", false
}

@(private = "file", rodata)
EXPORTS_COND_PRIORITY := [5]string{"default", "import", "require", "node", "types"}

@(private = "file", require_results)
resolve_exports_condition_value :: proc(val: ^json.Value, depth: int) -> (string, bool) {
	if val == nil || depth >= 8 {
		return "", false
	}
	if s, is_s := json.value_string(val); is_s {
		return s, len(s) > 0
	}
	if arr, is_arr := json.value_array(val); is_arr {
		for &elem in arr {
			if s, ok := resolve_exports_condition_value(&elem, depth + 1); ok {
				return s, true
			}
		}
		return "", false
	}
	if obj, is_obj := json.value_object(val); is_obj {
		for cond in EXPORTS_COND_PRIORITY {
			if m, found := json.object_get(obj, cond); found {
				if s, ok := resolve_exports_condition_value(&m.value, depth + 1); ok {
					return s, true
				}
			}
		}
		for &m in obj.members {
			if s, ok := resolve_exports_condition_value(&m.value, depth + 1); ok {
				return s, true
			}
		}
	}
	return "", false
}

@(private = "file", require_results)
try_read_config_candidates :: proc(
	ctx: ^Loader_Ctx,
	base: string,
) -> (
	resolved_path: string,
	text: string,
	ok: bool,
) {
	norm := norm_path_arena(ctx.a, base)
	alloc := arena.allocator(ctx.a)

	// 1. Exact path (e.g. "./base.json").
	if data, hit := ctx.reader(norm, alloc, ctx.user_data); hit {
		return norm, data, true
	}

	// 2. Auto-append ".json" if omitted (e.g. "./base" -> "./base.json").
	if !ends_with_fold_str(norm, ".json") {
		with_json, _ := arena.alloc_concat(ctx.a, norm, ".json")
		if data, hit := ctx.reader(with_json, alloc, ctx.user_data); hit {
			return with_json, data, true
		}
	}

	// 3. Directory containing `tsconfig.json`.
	dir_cfg := join_and_norm_arena(ctx.a, norm, "tsconfig.json")
	if data, hit := ctx.reader(dir_cfg, alloc, ctx.user_data); hit {
		return dir_cfg, data, true
	}

	return "", "", false
}

// --- compilerOptions Parsing ---

@(private = "file")
parse_compiler_options :: proc(
	ctx: ^Loader_Ctx,
	sid: sp.Source_Id,
	layer_dir: string,
	obj: ^json.Object,
	out: ^Compiler_Options,
) {
	// Strict family
	read_opt_bool(ctx, sid, obj, "strict", &out.strict, &out.present, .Strict)
	read_opt_bool(ctx, sid, obj, "strictNullChecks", &out.strict_null_checks, &out.present, .Strict_Null_Checks)
	read_opt_bool(ctx, sid, obj, "noImplicitAny", &out.no_implicit_any, &out.present, .No_Implicit_Any)
	read_opt_bool(ctx, sid, obj, "strictFunctionTypes", &out.strict_function_types, &out.present, .Strict_Function_Types)
	read_opt_bool(ctx, sid, obj, "strictBindCallApply", &out.strict_bind_call_apply, &out.present, .Strict_Bind_Call_Apply)
	read_opt_bool(ctx, sid, obj, "strictPropertyInitialization", &out.strict_property_initialization, &out.present, .Strict_Property_Initialization)
	read_opt_bool(ctx, sid, obj, "noImplicitThis", &out.no_implicit_this, &out.present, .No_Implicit_This)
	read_opt_bool(ctx, sid, obj, "useUnknownInCatchVariables", &out.use_unknown_in_catch_variables, &out.present, .Use_Unknown_In_Catch_Variables)
	read_opt_bool(ctx, sid, obj, "alwaysStrict", &out.always_strict, &out.present, .Always_Strict)

	// Additional strictness / check flags
	read_opt_bool(ctx, sid, obj, "exactOptionalPropertyTypes", &out.exact_optional_property_types, &out.present, .Exact_Optional_Property_Types)
	read_opt_bool(ctx, sid, obj, "noUncheckedIndexedAccess", &out.no_unchecked_indexed_access, &out.present, .No_Unchecked_Indexed_Access)
	read_opt_bool(ctx, sid, obj, "noImplicitOverride", &out.no_implicit_override, &out.present, .No_Implicit_Override)
	read_opt_bool(ctx, sid, obj, "noImplicitReturns", &out.no_implicit_returns, &out.present, .No_Implicit_Returns)
	read_opt_bool(ctx, sid, obj, "noFallthroughCasesInSwitch", &out.no_fallthrough_cases_in_switch, &out.present, .No_Fallthrough_Cases_In_Switch)
	read_opt_bool(ctx, sid, obj, "noPropertyAccessFromIndexSignature", &out.no_property_access_from_index_signature, &out.present, .No_Property_Access_From_Index_Signature)
	read_opt_bool(ctx, sid, obj, "noUnusedLocals", &out.no_unused_locals, &out.present, .No_Unused_Locals)
	read_opt_bool(ctx, sid, obj, "noUnusedParameters", &out.no_unused_parameters, &out.present, .No_Unused_Parameters)
	read_opt_bool(ctx, sid, obj, "allowUnreachableCode", &out.allow_unreachable_code, &out.present, .Allow_Unreachable_Code)

	// Module / interop / emit flags
	read_opt_bool(ctx, sid, obj, "verbatimModuleSyntax", &out.verbatim_module_syntax, &out.present, .Verbatim_Module_Syntax)
	read_opt_bool(ctx, sid, obj, "isolatedModules", &out.isolated_modules, &out.present, .Isolated_Modules)
	read_opt_bool(ctx, sid, obj, "erasableSyntaxOnly", &out.erasable_syntax_only, &out.present, .Erasable_Syntax_Only)
	read_opt_bool(ctx, sid, obj, "esModuleInterop", &out.es_module_interop, &out.present, .Es_Module_Interop)
	read_opt_bool(ctx, sid, obj, "allowSyntheticDefaultImports", &out.allow_synthetic_default_imports, &out.present, .Allow_Synthetic_Default_Imports)
	read_opt_bool(ctx, sid, obj, "forceConsistentCasingInFileNames", &out.force_consistent_casing_in_file_names, &out.present, .Force_Consistent_Casing_In_File_Names)
	read_opt_bool(ctx, sid, obj, "skipLibCheck", &out.skip_lib_check, &out.present, .Skip_Lib_Check)
	read_opt_bool(ctx, sid, obj, "noLib", &out.no_lib, &out.present, .No_Lib)
	read_opt_bool(ctx, sid, obj, "noEmit", &out.no_emit, &out.present, .No_Emit)
	read_opt_bool(ctx, sid, obj, "resolveJsonModule", &out.resolve_json_module, &out.present, .Resolve_Json_Module)
	read_opt_bool(ctx, sid, obj, "allowImportingTsExtensions", &out.allow_importing_ts_extensions, &out.present, .Allow_Importing_Ts_Extensions)
	read_opt_bool(ctx, sid, obj, "allowArbitraryExtensions", &out.allow_arbitrary_extensions, &out.present, .Allow_Arbitrary_Extensions)
	read_opt_bool(ctx, sid, obj, "allowJs", &out.allow_js, &out.present, .Allow_Js)
	read_opt_bool(ctx, sid, obj, "checkJs", &out.check_js, &out.present, .Check_Js)

	// Enum options
	if m, has := json.object_get(obj, "target"); has {
		if s, ok := expect_string(ctx, sid, &m.value, "target"); ok {
			if v, valid := parse_target(s); valid {
				out.target = v
				out.present += {.Target}
			} else {
				ctx.has_errors = true
				emit_error(ctx.bag, sid, m.value.span, "tsconfig.invalid_target", "ES2015..ES2024 | ESNext", s, "unsupported compilerOptions.target value")
			}
		}
	}
	if m, has := json.object_get(obj, "module"); has {
		if s, ok := expect_string(ctx, sid, &m.value, "module"); ok {
			if v, valid := parse_module_kind(s); valid {
				out.module = v
				out.present += {.Module}
			} else {
				ctx.has_errors = true
				emit_error(ctx.bag, sid, m.value.span, "tsconfig.invalid_module", "ESNext | ES2022 | ES2020 | ES2015 | Node16 | NodeNext | Preserve | CommonJS", s, "unsupported compilerOptions.module value")
			}
		}
	}
	if m, has := json.object_get(obj, "moduleResolution"); has {
		if s, ok := expect_string(ctx, sid, &m.value, "moduleResolution"); ok {
			if v, valid := parse_module_resolution(s); valid {
				out.module_resolution = v
				out.present += {.Module_Resolution}
			} else {
				ctx.has_errors = true
				emit_error(ctx.bag, sid, m.value.span, "tsconfig.invalid_module_resolution", "Bundler | Node16 | NodeNext | Node10", s, "unsupported compilerOptions.moduleResolution value")
			}
		}
	}
	if m, has := json.object_get(obj, "jsx"); has {
		if s, ok := expect_string(ctx, sid, &m.value, "jsx"); ok {
			if v, valid := parse_jsx_mode(s); valid {
				out.jsx = v
				out.present += {.Jsx}
			} else {
				ctx.has_errors = true
				emit_error(ctx.bag, sid, m.value.span, "tsconfig.invalid_jsx", "preserve | react | react-jsx | react-jsxdev | react-native", s, "unsupported compilerOptions.jsx value")
			}
		}
	}
	if m, has := json.object_get(obj, "moduleDetection"); has {
		if s, ok := expect_string(ctx, sid, &m.value, "moduleDetection"); ok {
			if v, valid := parse_module_detection(s); valid {
				out.module_detection = v
				out.present += {.Module_Detection}
			} else {
				ctx.has_errors = true
				emit_error(ctx.bag, sid, m.value.span, "tsconfig.invalid_module_detection", "auto | legacy | force", s, "unsupported compilerOptions.moduleDetection value")
			}
		}
	}

	// String / slice options
	if m, has := json.object_get(obj, "jsxImportSource"); has {
		if s, ok := expect_string(ctx, sid, &m.value, "jsxImportSource"); ok {
			cloned, _ := arena.alloc_string(ctx.a, s)
			out.jsx_import_source = cloned
			out.present += {.Jsx_Import_Source}
		}
	}
	if m, has := json.object_get(obj, "jsxFactory"); has {
		if s, ok := expect_string(ctx, sid, &m.value, "jsxFactory"); ok {
			cloned, _ := arena.alloc_string(ctx.a, s)
			out.jsx_factory = cloned
			out.present += {.Jsx_Factory}
		}
	}
	if m, has := json.object_get(obj, "jsxFragmentFactory"); has {
		if s, ok := expect_string(ctx, sid, &m.value, "jsxFragmentFactory"); ok {
			cloned, _ := arena.alloc_string(ctx.a, s)
			out.jsx_fragment_factory = cloned
			out.present += {.Jsx_Fragment_Factory}
		}
	}
	if m, has := json.object_get(obj, "lib"); has {
		if arr, ok := parse_raw_string_array(ctx, sid, &m.value, "lib"); ok {
			out.lib = arr
			out.present += {.Lib}
		}
	}
	if m, has := json.object_get(obj, "types"); has {
		if arr, ok := parse_raw_string_array(ctx, sid, &m.value, "types"); ok {
			out.types = arr
			out.present += {.Types}
		}
	}
	if m, has := json.object_get(obj, "customConditions"); has {
		if arr, ok := parse_raw_string_array(ctx, sid, &m.value, "customConditions"); ok {
			out.custom_conditions = arr
			out.present += {.Custom_Conditions}
		}
	}
	if m, has := json.object_get(obj, "typeRoots"); has {
		if arr, ok := parse_path_string_array(ctx, sid, layer_dir, &m.value, "typeRoots"); ok {
			out.type_roots = arr
			out.present += {.Type_Roots}
		}
	}
	if m, has := json.object_get(obj, "rootDirs"); has {
		if arr, ok := parse_path_string_array(ctx, sid, layer_dir, &m.value, "rootDirs"); ok {
			out.root_dirs = arr
			out.present += {.Root_Dirs}
		}
	}
	if m, has := json.object_get(obj, "baseUrl"); has {
		if s, ok := expect_string(ctx, sid, &m.value, "baseUrl"); ok {
			out.base_url = resolve_config_path_value(ctx, layer_dir, s)
			out.present += {.Base_Url}
		}
	}
	if m, has := json.object_get(obj, "outDir"); has {
		if s, ok := expect_string(ctx, sid, &m.value, "outDir"); ok {
			out.out_dir = resolve_config_path_value(ctx, layer_dir, s)
			out.present += {.Out_Dir}
		}
	}
	if m, has := json.object_get(obj, "declarationDir"); has {
		if s, ok := expect_string(ctx, sid, &m.value, "declarationDir"); ok {
			out.declaration_dir = resolve_config_path_value(ctx, layer_dir, s)
			out.present += {.Declaration_Dir}
		}
	}
	if m, has := json.object_get(obj, "rootDir"); has {
		if s, ok := expect_string(ctx, sid, &m.value, "rootDir"); ok {
			out.root_dir = resolve_config_path_value(ctx, layer_dir, s)
			out.present += {.Root_Dir}
		}
	}
	if m, has := json.object_get(obj, "paths"); has {
		if entries, ok := parse_paths_object(ctx, sid, layer_dir, &m.value); ok {
			out.paths = entries
			out.present += {.Paths}
		}
	}
}

@(private = "file")
read_opt_bool :: proc(
	ctx: ^Loader_Ctx,
	sid: sp.Source_Id,
	obj: ^json.Object,
	key: string,
	dst: ^bool,
	present: ^Option_Presence,
	flag: Option_Flag,
) {
	m, has := json.object_get(obj, key)
	if !has {
		return
	}
	v, ok := json.value_bool(&m.value)
	if !ok {
		ctx.has_errors = true
		emit_error(ctx.bag, sid, m.value.span, "tsconfig.invalid_option_type", "boolean", json_kind_name(m.value.kind), key)
		return
	}
	dst^ = v
	present^ += {flag}
}

@(private = "file", require_results)
expect_string :: proc(
	ctx: ^Loader_Ctx,
	sid: sp.Source_Id,
	val: ^json.Value,
	option_name: string,
) -> (
	string,
	bool,
) {
	s, ok := json.value_string(val)
	if !ok {
		ctx.has_errors = true
		emit_error(ctx.bag, sid, val.span, "tsconfig.invalid_option_type", "string", json_kind_name(val.kind), option_name)
		return "", false
	}
	return s, true
}

@(private = "file", require_results)
parse_raw_string_array :: proc(
	ctx: ^Loader_Ctx,
	sid: sp.Source_Id,
	val: ^json.Value,
	option_name: string,
) -> (
	[]string,
	bool,
) {
	arr, ok := json.value_array(val)
	if !ok {
		ctx.has_errors = true
		emit_error(ctx.bag, sid, val.span, "tsconfig.invalid_option_type", "string[]", json_kind_name(val.kind), option_name)
		return nil, false
	}
	if len(arr) == 0 {
		return nil, true
	}
	out, _ := arena.alloc_slice(ctx.a, string, len(arr))
	n := 0
	for &elem in arr {
		s, is_s := json.value_string(&elem)
		if !is_s {
			ctx.has_errors = true
			emit_error(ctx.bag, sid, elem.span, "tsconfig.invalid_option_type", "string", json_kind_name(elem.kind), option_name)
			continue
		}
		cloned, _ := arena.alloc_string(ctx.a, s)
		out[n] = cloned
		n += 1
	}
	return out[:n], true
}

@(private = "file", require_results)
parse_path_string_array :: proc(
	ctx: ^Loader_Ctx,
	sid: sp.Source_Id,
	layer_dir: string,
	val: ^json.Value,
	option_name: string,
) -> (
	[]string,
	bool,
) {
	arr, ok := json.value_array(val)
	if !ok {
		ctx.has_errors = true
		emit_error(ctx.bag, sid, val.span, "tsconfig.invalid_option_type", "string[]", json_kind_name(val.kind), option_name)
		return nil, false
	}
	if len(arr) == 0 {
		return nil, true
	}
	out, _ := arena.alloc_slice(ctx.a, string, len(arr))
	n := 0
	for &elem in arr {
		s, is_s := json.value_string(&elem)
		if !is_s {
			ctx.has_errors = true
			emit_error(ctx.bag, sid, elem.span, "tsconfig.invalid_option_type", "string", json_kind_name(elem.kind), option_name)
			continue
		}
		out[n] = resolve_config_path_value(ctx, layer_dir, s)
		n += 1
	}
	return out[:n], true
}

@(private = "file", require_results)
parse_paths_object :: proc(
	ctx: ^Loader_Ctx,
	sid: sp.Source_Id,
	layer_dir: string,
	val: ^json.Value,
) -> (
	[]Path_Entry,
	bool,
) {
	obj, ok := json.value_object(val)
	if !ok {
		ctx.has_errors = true
		emit_error(ctx.bag, sid, val.span, "tsconfig.invalid_option_type", "Record<string, string[]>", json_kind_name(val.kind), "paths")
		return nil, false
	}
	if len(obj.members) == 0 {
		return nil, true
	}
	out, _ := arena.alloc_slice(ctx.a, Path_Entry, len(obj.members))
	n := 0
	for &m in obj.members {
		targets, arr_ok := parse_path_string_array(ctx, sid, layer_dir, &m.value, "paths")
		if !arr_ok {
			continue
		}
		pat_cloned, _ := arena.alloc_string(ctx.a, m.key)
		out[n] = Path_Entry{
			pattern = pat_cloned,
			targets = targets,
		}
		n += 1
	}
	return out[:n], true
}

@(private = "file")
parse_references :: proc(
	ctx: ^Loader_Ctx,
	sid: sp.Source_Id,
	layer_dir: string,
	val: ^json.Value,
	dst: ^Tsconfig,
) {
	arr, ok := json.value_array(val)
	if !ok {
		ctx.has_errors = true
		emit_error(ctx.bag, sid, val.span, "tsconfig.invalid_option_type", "{ path: string }[]", json_kind_name(val.kind), "references")
		return
	}
	if len(arr) == 0 {
		dst.references = nil
		return
	}
	out, _ := arena.alloc_slice(ctx.a, string, len(arr))
	n := 0
	for &elem in arr {
		ref_obj, is_obj := json.value_object(&elem)
		if !is_obj {
			ctx.has_errors = true
			emit_error(ctx.bag, sid, elem.span, "tsconfig.invalid_option_type", "object", json_kind_name(elem.kind), "references[]")
			continue
		}
		pm, has_p := json.object_get(ref_obj, "path")
		if !has_p {
			ctx.has_errors = true
			emit_error(ctx.bag, sid, elem.span, "tsconfig.invalid_reference", "path", "", "project reference entry missing 'path'")
			continue
		}
		ps, is_s := expect_string(ctx, sid, &pm.value, "references[].path")
		if !is_s {
			continue
		}
		out[n] = resolve_config_path_value(ctx, layer_dir, ps)
		n += 1
	}
	dst.references = out[:n]
}

// --- Path Normalization & ${configDir} Substitution ---

@(private = "file")
CONFIG_DIR_VAR :: "${configDir}"

// Resolve a path-valued option:
// 1. Substitute `${configDir}` with the root (leaf) config's directory (TS 5.5).
// 2. If defined in a parent config in another directory and still relative, rebase against `layer_dir`.
@(private = "file", require_results)
resolve_config_path_value :: proc(ctx: ^Loader_Ctx, layer_dir: string, raw: string) -> string {
	if strings.contains(raw, CONFIG_DIR_VAR) {
		return substitute_config_dir(ctx.a, raw, ctx.root_config_dir)
	}
	if layer_dir != ctx.root_config_dir && len(layer_dir) > 0 && !is_abs_path(raw) {
		return join_and_norm_arena(ctx.a, layer_dir, raw)
	}
	return norm_path_arena(ctx.a, raw)
}

@(private = "file", require_results)
substitute_config_dir :: proc(a: ^arena.Arena, raw: string, root_dir: string) -> string {
	if !strings.contains(raw, CONFIG_DIR_VAR) {
		return norm_path_arena(a, raw)
	}
	repl := root_dir if len(root_dir) > 0 else "."
	replaced, _ := strings.replace_all(raw, CONFIG_DIR_VAR, repl, arena.allocator(a))
	return norm_path_arena(a, replaced)
}

@(private = "file", require_results)
is_relative_spec :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 {
		return false
	}
	if s == "." || s == ".." {
		return true
	}
	if len(s) >= 2 && s[0] == '.' && (s[1] == '/' || s[1] == '\\') {
		return true
	}
	if len(s) >= 3 && s[0] == '.' && s[1] == '.' && (s[2] == '/' || s[2] == '\\') {
		return true
	}
	return false
}

@(private = "file", require_results)
is_abs_path :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 {
		return false
	}
	if s[0] == '/' || s[0] == '\\' {
		return true
	}
	// Windows drive letter prefix like "C:/..."
	if len(s) >= 3 && ((s[0] >= 'A' && s[0] <= 'Z') || (s[0] >= 'a' && s[0] <= 'z')) && s[1] == ':' && (s[2] == '/' || s[2] == '\\') {
		return true
	}
	return false
}

@(private = "file", require_results)
ends_with_fold_str :: proc "contextless" (s, suffix: string) -> bool {
	if len(s) < len(suffix) {
		return false
	}
	return ascii_eq_fold(s[len(s) - len(suffix):], suffix)
}

@(private = "file", require_results)
path_dir_arena :: proc(a: ^arena.Arena, path: string) -> string {
	norm := norm_path_arena(a, path)
	if len(norm) == 0 || norm == "/" {
		return norm
	}
	last_slash := -1
	for i := len(norm) - 1; i >= 0; i -= 1 {
		if norm[i] == '/' {
			last_slash = i
			break
		}
	}
	if last_slash < 0 {
		return ""
	}
	if last_slash == 0 {
		return "/"
	}
	return norm[:last_slash]
}

@(private = "file", require_results)
join_and_norm_arena :: proc(a: ^arena.Arena, base, rel: string) -> string {
	if len(base) == 0 || base == "." {
		return norm_path_arena(a, rel)
	}
	if len(rel) == 0 || rel == "." {
		return norm_path_arena(a, base)
	}
	if is_abs_path(rel) {
		return norm_path_arena(a, rel)
	}
	joined, _ := arena.alloc_concat(a, base, "/", rel)
	return norm_path_arena(a, joined)
}

// Normalize a path to clean forward-slash lexical form, resolving `.` and `..` segments cleanly.
@(private = "file", require_results)
norm_path_arena :: proc(a: ^arena.Arena, raw: string) -> string {
	if len(raw) == 0 {
		return ""
	}

	abs := raw[0] == '/' || raw[0] == '\\'
	drive_prefix := ""
	start_idx := 0
	if !abs && len(raw) >= 3 && ((raw[0] >= 'A' && raw[0] <= 'Z') || (raw[0] >= 'a' && raw[0] <= 'z')) && raw[1] == ':' && (raw[2] == '/' || raw[2] == '\\') {
		drive_prefix = raw[:2]
		abs = true
		start_idx = 3
	}

	segs: [dynamic; 128]string
	n := len(raw)
	i := start_idx
	for i < n {
		for i < n && (raw[i] == '/' || raw[i] == '\\') {
			i += 1
		}
		if i >= n {
			break
		}
		s := i
		for i < n && raw[i] != '/' && raw[i] != '\\' {
			i += 1
		}
		seg := raw[s:i]
		if seg == "." {
			continue
		}
		if seg == ".." {
			if len(segs) > 0 && segs[len(segs) - 1] != ".." {
				_, _ = pop_safe(&segs)
			} else if !abs {
				append(&segs, "..")
			}
			continue
		}
		append(&segs, seg)
	}

	if len(segs) == 0 {
		if len(drive_prefix) > 0 {
			res, _ := arena.alloc_concat(a, drive_prefix, "/")
			return res
		}
		if abs {
			res, _ := arena.alloc_string(a, "/")
			return res
		}
		res, _ := arena.alloc_string(a, ".")
		return res
	}

	total := len(drive_prefix) + (1 if abs else 0)
	for seg, idx in segs {
		if idx > 0 {
			total += 1
		}
		total += len(seg)
	}

	buf, err := arena.alloc_slice(a, u8, total)
	if err != nil {
		return ""
	}
	pos := 0
	if len(drive_prefix) > 0 {
		copy(buf[pos:], drive_prefix)
		pos += len(drive_prefix)
	}
	if abs {
		buf[pos] = '/'
		pos += 1
	}
	for seg, idx in segs {
		if idx > 0 {
			buf[pos] = '/'
			pos += 1
		}
		copy(buf[pos:], seg)
		pos += len(seg)
	}
	return string(buf)
}

// --- Diagnostics Helpers ---

@(private = "file")
emit_error :: proc(
	bag: ^diag.Diag_Bag,
	sid: sp.Source_Id,
	s: sp.Span,
	tag: string,
	expected: string,
	found: string,
	hint: string,
) {
	if bag == nil {
		return
	}
	diag.bag_push(bag, diag.Diagnostic{
		span      = s,
		source_id = sid,
		code      = diag.DIAG_T_TSCONFIG_ERROR,
		severity  = .Error,
		tag       = tag,
		expected  = expected,
		found     = found,
		hint      = hint,
	})
}

@(private = "file", require_results)
json_kind_name :: proc "contextless" (k: json.Value_Kind) -> string {
	switch k {
	case .Null:
		return "null"
	case .Bool:
		return "boolean"
	case .Int, .Float:
		return "number"
	case .String:
		return "string"
	case .Array:
		return "array"
	case .Object:
		return "object"
	}
	return "unknown"
}
