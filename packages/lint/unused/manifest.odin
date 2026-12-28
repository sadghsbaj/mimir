#+vet explicit-allocators
package lint_unused

import "core:os"
import "core:slice"
import "mimir:arena"
import "mimir:source"
import sp "mimir:span"
import "mimir_check:resolver"
import "mimir_check:tsconfig"
import json "../../json"
import toml "../../toml"
import workspace "../../workspace"
import yaml "../../yaml"

// Discover root and monorepo workspace packages, parsing their `package.json`,
// `pnpm-workspace.yaml`, and `tsconfig.json` manifests into `out_arena`.
@(private = "package", require_results)
discover_workspaces :: proc(
	out_arena: ^arena.Arena,
	scratch: ^arena.Arena,
	root_dir: string,
	all_rel_paths: []string,
	source_files: []File_Module_Info = nil,
) -> ([]Workspace_Pkg, bool) {
	alloc := arena.allocator(out_arena)
	pkgs, mk_err := make([dynamic]Workspace_Pkg, 0, 8, alloc)
	if mk_err != nil {
		return nil, false
	}

	// 1. Parse root Workspace_Pkg.
	root_pkg := _load_workspace_pkg(out_arena, scratch, root_dir, "", true)

	// 2. Gather workspace glob patterns from root `package.json` and `pnpm-workspace.yaml`.
	tmp := arena.temp_begin(scratch)
	tmp_alloc := arena.allocator(scratch)
	ws_globs, _ := make([dynamic]string, 0, 8, tmp_alloc)
	for g in root_pkg.workspace_globs {
		_, _ = append(&ws_globs, g)
	}
	pnpm_path, p_err := arena.alloc_concat(scratch, root_dir, "/pnpm-workspace.yaml")
	if p_err == nil {
		_collect_pnpm_workspace_globs(out_arena, scratch, pnpm_path, &ws_globs)
	}

	_, _ = append(&pkgs, root_pkg)

	// 3. Expand workspace package directories when monorepo globs are present.
	if len(ws_globs) > 0 {
		seen_dirs := make(map[string]struct{}, 16, tmp_alloc)
		seen_dirs[root_dir] = {}

		// Candidate child package directories discovered from walked `package.json` paths
		// AND from walking immediate directories matched by simple `dir/*` workspace globs.
		cand_rel_dirs, _ := make([dynamic]string, 0, 16, tmp_alloc)
		_collect_candidate_pkg_dirs(scratch, root_dir, all_rel_paths, ws_globs[:], &cand_rel_dirs)

		if len(cand_rel_dirs) > 1 {
			slice.sort(cand_rel_dirs[:])
		}

		nested_mimir_cache := make(map[string]bool, 16, tmp_alloc)

		for rel_d in cand_rel_dirs {
			if !_matches_workspace_globs(ws_globs[:], rel_d) {
				continue
			}
			if _is_dir_in_nested_mimir_subproject(root_dir, rel_d, &nested_mimir_cache, scratch) {
				continue
			}
			abs_d, c_err := arena.alloc_concat(out_arena, root_dir, "/", rel_d)
			if c_err != nil {
				continue
			}
			if abs_d in seen_dirs {
				continue
			}
			pkg_json, pj_err := arena.alloc_concat(scratch, abs_d, "/package.json")
			if pj_err != nil || !os.exists(pkg_json) {
				continue
			}
			seen_dirs[abs_d] = {}
			owned_rel, r_err := arena.alloc_string(out_arena, rel_d)
			if r_err != nil {
				continue
			}
			child_pkg := _load_workspace_pkg(out_arena, scratch, abs_d, owned_rel, false)
			_, _ = append(&pkgs, child_pkg)
		}
	} else if !root_pkg.has_pkg_json && len(source_files) > 0 {
		// 4. Polyglot root discovery: when root has no `package.json` and no monorepo workspace globs,
		// discover independent sub-packages (e.g. `apps/desktop/frontend/`) by walking upward from the
		// unique parent directories of collected workspace source files (bounded strictly by `root_dir`,
		// skipping any directory at/inside a nested `mimir.toml` subproject).
		seen_parents := make(map[string]struct{}, 32, tmp_alloc)
		seen_cands := make(map[string]struct{}, 8, tmp_alloc)
		nested_mimir_cache := make(map[string]bool, 16, tmp_alloc)
		cand_rel_dirs, _ := make([dynamic]string, 0, 8, tmp_alloc)

		for &f in source_files {
			parent_rel := _rel_parent_dir(f.rel_path)
			if len(parent_rel) == 0 || parent_rel in seen_parents {
				continue
			}
			seen_parents[parent_rel] = {}

			found_pkg_dir := ""
			fallback_ts_dir := ""
			cur := parent_rel
			for len(cur) > 0 {
				if _is_dir_in_nested_mimir_subproject(root_dir, cur, &nested_mimir_cache, scratch) {
					found_pkg_dir = ""
					fallback_ts_dir = ""
					break
				}
				probe_tmp := arena.temp_begin(scratch)
				pkg_cand, pj_err := arena.alloc_concat(scratch, root_dir, "/", cur, "/package.json")
				has_pkg := pj_err == nil && os.is_file(pkg_cand)
				has_ts := false
				if !has_pkg && len(fallback_ts_dir) == 0 {
					ts_cand, ts_err := arena.alloc_concat(scratch, root_dir, "/", cur, "/tsconfig.json")
					has_ts = ts_err == nil && os.is_file(ts_cand)
				}
				arena.temp_end(probe_tmp)

				if has_pkg {
					found_pkg_dir = cur
					break
				}
				if has_ts {
					fallback_ts_dir = cur
				}
				cur = _rel_parent_dir(cur)
			}

			chosen := found_pkg_dir if len(found_pkg_dir) > 0 else fallback_ts_dir
			if len(chosen) > 0 && chosen not_in seen_cands {
				seen_cands[chosen] = {}
				_, _ = append(&cand_rel_dirs, chosen)
			}
		}

		if len(cand_rel_dirs) > 1 {
			slice.sort(cand_rel_dirs[:])
		}

		for rel_d in cand_rel_dirs {
			abs_d, c_err := arena.alloc_concat(out_arena, root_dir, "/", rel_d)
			if c_err != nil {
				continue
			}
			owned_rel, r_err := arena.alloc_string(out_arena, rel_d)
			if r_err != nil {
				continue
			}
			child_pkg := _load_workspace_pkg(out_arena, scratch, abs_d, owned_rel, false)
			_, _ = append(&pkgs, child_pkg)
		}
	}

	arena.temp_end(tmp)
	return pkgs[:], true
}

// Parse a single `Workspace_Pkg` from `<dir>/package.json` and `<dir>/tsconfig.json`.
@(private = "file", require_results)
_load_workspace_pkg :: proc(
	out_arena: ^arena.Arena,
	scratch: ^arena.Arena,
	dir: string,
	rel_dir: string,
	is_root: bool,
) -> Workspace_Pkg {
	pkg := Workspace_Pkg{
		dir     = dir,
		rel_dir = rel_dir,
		is_root = is_root,
	}

	pkg_json_path, pj_err := arena.alloc_concat(out_arena, dir, "/package.json")
	if pj_err == nil && os.exists(pkg_json_path) {
		pkg.pkg_json_path = pkg_json_path
		pkg.has_pkg_json = true
		_parse_package_json(out_arena, scratch, pkg_json_path, &pkg)
	}

	tsconfig_path, tc_err := arena.alloc_concat(scratch, dir, "/tsconfig.json")
	if tc_err == nil && os.exists(tsconfig_path) {
		pkg.has_tsconfig = true
		_load_workspace_tsconfig(out_arena, scratch, tsconfig_path, &pkg)
	}

	if is_root {
		mimir_toml_path, mt_err := arena.alloc_concat(scratch, dir, "/mimir.toml")
		if mt_err == nil && os.exists(mimir_toml_path) {
			_load_mimir_test_and_fuzz_patterns(out_arena, scratch, mimir_toml_path, &pkg)
		}
	}

	// Infer declared framework dependencies (used for entry-point discovery, NOT implicit dep usage).
	for dep in pkg.deps {
		switch dep.name {
		case "svelte":
			pkg.has_svelte_dep = true
		case "@sveltejs/kit":
			pkg.has_svelte_dep = true
			pkg.has_sveltekit_dep = true
		case "astro":
			pkg.has_astro_dep = true
		}
	}

	return pkg
}

// Parse `package.json` via `mimir_json` into `pkg` with exact byte spans.
@(private = "file")
_parse_package_json :: proc(
	out_arena: ^arena.Arena,
	scratch: ^arena.Arena,
	pkg_json_path: string,
	pkg: ^Workspace_Pkg,
) {
	tmp := arena.temp_begin(scratch)
	defer arena.temp_end(tmp)

	raw_bytes, read_err := source.read_file_bounded(pkg_json_path, source.DEFAULT_MAX_MANIFEST_FILE_BYTES, arena.allocator(scratch))
	if read_err != .None || len(raw_bytes) == 0 {
		return
	}
	text := string(raw_bytes)
	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, pkg_json_path, text, {})
	if sf_err != nil {
		return
	}

	res := json.parse(scratch, &sf, nil, json.JSON_OPTIONS_JSONC)
	if res.doc == nil || !res.doc.has_root {
		return
	}
	root_obj, ok := json.value_object(&res.doc.root)
	if !ok || root_obj == nil {
		return
	}

	out_alloc := arena.allocator(out_arena)

	if name, has_name := json.object_get_string(root_obj, "name"); has_name && len(name) > 0 {
		if cloned, cerr := arena.alloc_string(out_arena, name); cerr == nil {
			pkg.name = cloned
		}
	}

	// Collect dependencies from all 4 sections with exact key spans.
	deps, _ := make([dynamic]Dep_Entry, 0, 16, out_alloc)
	_collect_dep_section(out_arena, root_obj, "dependencies", .Dependencies, &deps)
	_collect_dep_section(out_arena, root_obj, "devDependencies", .Dev_Dependencies, &deps)
	_collect_dep_section(out_arena, root_obj, "peerDependencies", .Peer_Dependencies, &deps)
	_collect_dep_section(out_arena, root_obj, "optionalDependencies", .Optional_Dependencies, &deps)
	pkg.deps = deps[:]

	// Collect scripts with exact key & value spans.
	if scripts_obj, has_scripts := json.object_get_object(root_obj, "scripts"); has_scripts && scripts_obj != nil {
		scripts, _ := make([dynamic]Script_Entry, 0, len(scripts_obj.members), out_alloc)
		for &m in scripts_obj.members {
			if cmd, is_str := json.value_string(&m.value); is_str {
				k_str, k_err := arena.alloc_string(out_arena, m.key)
				v_str, v_err := arena.alloc_string(out_arena, cmd)
				if k_err == nil && v_err == nil {
					_, _ = append(&scripts, Script_Entry{
						name       = k_str,
						command    = v_str,
						key_span   = m.key_span,
						value_span = m.value.span,
					})
				}
			}
		}
		pkg.scripts = scripts[:]
	}

	// Collect entry point specifiers (`main`, `module`, `types`, `typings`, `svelte`, `browser`, `bin`, `exports`).
	entries, _ := make([dynamic]string, 0, 8, out_alloc)
	_collect_string_field(out_arena, root_obj, "main", &entries)
	_collect_string_field(out_arena, root_obj, "module", &entries)
	_collect_string_field(out_arena, root_obj, "types", &entries)
	_collect_string_field(out_arena, root_obj, "typings", &entries)
	_collect_string_field(out_arena, root_obj, "svelte", &entries)
	_collect_string_field(out_arena, root_obj, "browser", &entries)

	if bin_member, has_bin := json.object_get(root_obj, "bin"); has_bin && bin_member != nil {
		_collect_json_string_leaves(out_arena, &bin_member.value, &entries, 0)
	}
	if exp_member, has_exp := json.object_get(root_obj, "exports"); has_exp && exp_member != nil {
		_collect_json_string_leaves(out_arena, &exp_member.value, &entries, 0)
		exp_entries, _ := make([dynamic]Export_Map_Entry, 0, 8, out_alloc)
		_collect_export_map_entries(out_arena, &exp_member.value, &exp_entries)
		pkg.export_entries = exp_entries[:]
	}
	pkg.entry_specs = entries[:]

	// Collect `#imports` subpath imports.
	if imp_obj, has_imp := json.object_get_object(root_obj, "imports"); has_imp && imp_obj != nil {
		subpaths, _ := make([dynamic]Subpath_Import, 0, len(imp_obj.members), out_alloc)
		for &m in imp_obj.members {
			if !str_has_prefix(m.key, "#") {
				continue
			}
			pat, p_err := arena.alloc_string(out_arena, m.key)
			if p_err != nil {
				continue
			}
			targets, _ := make([dynamic]string, 0, 4, out_alloc)
			_collect_json_string_leaves(out_arena, &m.value, &targets, 0)
			_, _ = append(&subpaths, Subpath_Import{
				pattern = pat,
				targets = targets[:],
				span    = m.key_span,
			})
		}
		pkg.subpath_imports = subpaths[:]
	}

	// Collect `workspaces` globs (array or `{ "packages": [...] }`).
	if ws_member, has_ws := json.object_get(root_obj, "workspaces"); has_ws && ws_member != nil {
		ws_list, _ := make([dynamic]string, 0, 4, out_alloc)
		if arr, is_arr := json.value_array(&ws_member.value); is_arr {
			for &item in arr {
				if s, ok_s := json.value_string(&item); ok_s && len(s) > 0 {
					if cloned, cerr := arena.alloc_string(out_arena, _trim_trailing_slash(s)); cerr == nil {
						_, _ = append(&ws_list, cloned)
					}
				}
			}
		} else if obj, is_obj := json.value_object(&ws_member.value); is_obj && obj != nil {
			if arr2, has_p := json.object_get_array(obj, "packages"); has_p {
				for &item in arr2 {
					if s, ok_s := json.value_string(&item); ok_s && len(s) > 0 {
						if cloned, cerr := arena.alloc_string(out_arena, _trim_trailing_slash(s)); cerr == nil {
							_, _ = append(&ws_list, cloned)
						}
					}
				}
			}
		}
		pkg.workspace_globs = ws_list[:]
	}
}

@(private = "file")
_collect_dep_section :: proc(
	out_arena: ^arena.Arena,
	root_obj: ^json.Object,
	field: string,
	section: Dep_Section,
	out: ^[dynamic]Dep_Entry,
) {
	sec_obj, ok := json.object_get_object(root_obj, field)
	if !ok || sec_obj == nil {
		return
	}
	for &m in sec_obj.members {
		if len(m.key) == 0 {
			continue
		}
		name, n_err := arena.alloc_string(out_arena, m.key)
		if n_err != nil {
			continue
		}
		ver := ""
		if v, is_str := json.value_string(&m.value); is_str {
			if vc, v_err := arena.alloc_string(out_arena, v); v_err == nil {
				ver = vc
			}
		}
		_, _ = append(out, Dep_Entry{
			name    = name,
			version = ver,
			span    = m.key_span,
			section = section,
		})
	}
}

@(private = "file")
_collect_string_field :: proc(
	out_arena: ^arena.Arena,
	root_obj: ^json.Object,
	field: string,
	out: ^[dynamic]string,
) {
	if val, ok := json.object_get_string(root_obj, field); ok && len(val) > 0 {
		if cloned, cerr := arena.alloc_string(out_arena, val); cerr == nil {
			_, _ = append(out, cloned)
		}
	}
}

@(private = "file")
_collect_export_map_entries :: proc(
	out_arena: ^arena.Arena,
	v: ^json.Value,
	out: ^[dynamic]Export_Map_Entry,
) {
	if v == nil {
		return
	}
	out_alloc := arena.allocator(out_arena)
	if obj, is_obj := json.value_object(v); is_obj && obj != nil {
		// Detect subpath map (`"."`, `"./utils"`, `"./*"`) vs root condition map (`"import"`, `"default"`).
		has_subpath_keys := false
		for &m in obj.members {
			if m.key == "." || str_has_prefix(m.key, "./") {
				has_subpath_keys = true
				break
			}
		}
		if has_subpath_keys {
			for &m in obj.members {
				if m.key != "." && !str_has_prefix(m.key, "./") {
					continue
				}
				if m.value.kind == .Null {
					continue
				}
				sub, s_err := arena.alloc_string(out_arena, m.key)
				if s_err != nil {
					continue
				}
				targets, _ := make([dynamic]string, 0, 4, out_alloc)
				_collect_json_string_leaves(out_arena, &m.value, &targets, 0)
				if len(targets) > 0 {
					_, _ = append(out, Export_Map_Entry{
						subpath = sub,
						targets = targets[:],
					})
				}
			}
			return
		}
	}

	// Shorthand root export (string, array, or conditional object without subpath keys).
	targets, _ := make([dynamic]string, 0, 4, out_alloc)
	_collect_json_string_leaves(out_arena, v, &targets, 0)
	if len(targets) > 0 {
		if root_sub, r_err := arena.alloc_string(out_arena, "."); r_err == nil {
			_, _ = append(out, Export_Map_Entry{
				subpath = root_sub,
				targets = targets[:],
			})
		}
	}
}

@(private = "file")
_collect_json_string_leaves :: proc(
	out_arena: ^arena.Arena,
	v: ^json.Value,
	out: ^[dynamic]string,
	depth: int,
) {
	if v == nil || depth > 16 {
		return
	}
	#partial switch v.kind {
	case .String:
		if s, ok := json.value_string(v); ok && len(s) > 0 {
			if cloned, cerr := arena.alloc_string(out_arena, s); cerr == nil {
				_, _ = append(out, cloned)
			}
		}
	case .Array:
		if arr, ok := json.value_array(v); ok {
			for &item in arr {
				_collect_json_string_leaves(out_arena, &item, out, depth + 1)
			}
		}
	case .Object:
		if obj, ok := json.value_object(v); ok && obj != nil {
			for &m in obj.members {
				_collect_json_string_leaves(out_arena, &m.value, out, depth + 1)
			}
		}
	}
}

// Parse `[test].test_patterns` and `[test.fuzz].patterns` from `<dir>/mimir.toml` (when present)
// so `unused/files` automatically treats configured test & fuzz/property files as implicit entry points.
@(private = "file")
_load_mimir_test_and_fuzz_patterns :: proc(
	out_arena: ^arena.Arena,
	scratch: ^arena.Arena,
	mimir_toml_path: string,
	pkg: ^Workspace_Pkg,
) {
	tmp := arena.temp_begin(scratch)
	defer arena.temp_end(tmp)

	raw_bytes, read_err := source.read_file_bounded(mimir_toml_path, source.DEFAULT_MAX_MANIFEST_FILE_BYTES, arena.allocator(scratch))
	if read_err != .None || len(raw_bytes) == 0 {
		return
	}
	res := toml.parse_string(scratch, string(raw_bytes))
	if res.doc == nil || res.doc.root == nil {
		return
	}
	test_tbl, has_test := toml.table_get_table(res.doc.root, "test")
	if !has_test || test_tbl == nil {
		return
	}
	out_alloc := arena.allocator(out_arena)
	if tp_arr, has_tp := toml.table_get_array(test_tbl, "test_patterns"); has_tp && len(tp_arr) > 0 {
		pats, _ := make([dynamic]string, 0, len(tp_arr), out_alloc)
		for &el in tp_arr {
			if el.kind == .String && len(el.str_val) > 0 {
				if cloned, cerr := arena.alloc_string(out_arena, el.str_val); cerr == nil {
					_, _ = append(&pats, cloned)
				}
			}
		}
		pkg.mimir_test_patterns = pats[:]
	}
	if fuzz_tbl, has_fuzz := toml.table_get_table(test_tbl, "fuzz"); has_fuzz && fuzz_tbl != nil {
		if fp_arr, has_fp := toml.table_get_array(fuzz_tbl, "patterns"); has_fp && len(fp_arr) > 0 {
			pats, _ := make([dynamic]string, 0, len(fp_arr), out_alloc)
			for &el in fp_arr {
				if el.kind == .String && len(el.str_val) > 0 {
					if cloned, cerr := arena.alloc_string(out_arena, el.str_val); cerr == nil {
						_, _ = append(&pats, cloned)
					}
				}
			}
			pkg.mimir_fuzz_patterns = pats[:]
		}
	}
}

// Parse `pnpm-workspace.yaml` via `mimir_yaml` and append `packages:` globs.
@(private = "file")
_collect_pnpm_workspace_globs :: proc(
	out_arena: ^arena.Arena,
	scratch: ^arena.Arena,
	pnpm_path: string,
	ws_globs: ^[dynamic]string,
) {
	if !os.exists(pnpm_path) {
		return
	}
	tmp := arena.temp_begin(scratch)
	defer arena.temp_end(tmp)

	raw_bytes, read_err := source.read_file_bounded(pnpm_path, source.DEFAULT_MAX_MANIFEST_FILE_BYTES, arena.allocator(scratch))
	if read_err != .None || len(raw_bytes) == 0 {
		return
	}
	res := yaml.parse_string(scratch, string(raw_bytes))
	if res.doc == nil || !res.doc.has_root {
		return
	}
	root_map, ok := yaml.value_map(&res.doc.root)
	if !ok || root_map == nil {
		return
	}
	seq, has_pkgs := yaml.map_get_seq(root_map, "packages")
	if !has_pkgs {
		return
	}
	for &item in seq {
		if s, ok_s := yaml.value_string(&item); ok_s && len(s) > 0 {
			if cloned, cerr := arena.alloc_string(out_arena, _trim_trailing_slash(s)); cerr == nil {
				_, _ = append(ws_globs, cloned)
			}
		}
	}
}

@(private = "file")
_Tsconfig_Accum :: struct {
	out_arena:          ^arena.Arena,
	scratch:            ^arena.Arena,
	pkg:                ^Workspace_Pkg,
	visited:            map[string]struct{},
	seen_extends:       map[string]struct{},
	seen_types:         map[string]struct{},
	seen_path_patterns: map[string]struct{},
	extends_list:       [dynamic]string,
	types_list:         [dynamic]string,
	paths_list:         [dynamic]resolver.Path_Rule,
}

// Load `tsconfig.json` and recursively follow project `references` and local `extends` chains
// (supporting JSONC comments/trailing commas, string & array `extends`, `compilerOptions.types`,
// `paths`, `baseUrl`, and `jsxImportSource`).
@(private = "file")
_load_workspace_tsconfig :: proc(
	out_arena: ^arena.Arena,
	scratch: ^arena.Arena,
	tsconfig_path: string,
	pkg: ^Workspace_Pkg,
) {
	tmp := arena.temp_begin(scratch)
	defer arena.temp_end(tmp)

	scratch_alloc := arena.allocator(scratch)
	out_alloc := arena.allocator(out_arena)

	acc := _Tsconfig_Accum{
		out_arena          = out_arena,
		scratch            = scratch,
		pkg                = pkg,
		visited            = make(map[string]struct{}, 8, scratch_alloc),
		seen_extends       = make(map[string]struct{}, 8, scratch_alloc),
		seen_types         = make(map[string]struct{}, 8, scratch_alloc),
		seen_path_patterns = make(map[string]struct{}, 8, scratch_alloc),
		extends_list       = make([dynamic]string, 0, 4, out_alloc),
		types_list         = make([dynamic]string, 0, 4, out_alloc),
		paths_list         = make([dynamic]resolver.Path_Rule, 0, 4, out_alloc),
	}

	_visit_tsconfig(&acc, tsconfig_path, 0)

	if !pkg.has_tsconfig_base_url || len(pkg.tsconfig_base_dir) == 0 {
		pkg.tsconfig_base_dir = pkg.dir
	}
	pkg.tsconfig_extends = acc.extends_list[:]
	pkg.tsconfig_types = acc.types_list[:]
	pkg.tsconfig_paths = acc.paths_list[:]
}

@(private = "file", require_results)
_resolve_tsconfig_file_path :: proc(scratch: ^arena.Arena, raw_path: string) -> (string, bool) {
	if len(raw_path) == 0 {
		return "", false
	}
	norm := resolver.normalize_path(scratch, raw_path)
	if os.is_directory(norm) {
		cand := resolver.join_path(scratch, norm, "tsconfig.json")
		if os.exists(cand) && !os.is_directory(cand) {
			return cand, true
		}
		return "", false
	}
	if os.exists(norm) {
		return norm, true
	}
	if !str_has_suffix(norm, ".json") {
		if with_json, err := arena.alloc_concat(scratch, norm, ".json"); err == nil && os.exists(with_json) && !os.is_directory(with_json) {
			return with_json, true
		}
	}
	return "", false
}

@(private = "file")
_accum_add_extend :: proc(acc: ^_Tsconfig_Accum, val: string) {
	if len(val) == 0 || val in acc.seen_extends {
		return
	}
	if cloned, cerr := arena.alloc_string(acc.out_arena, val); cerr == nil {
		acc.seen_extends[cloned] = {}
		_, _ = append(&acc.extends_list, cloned)
	}
}

@(private = "file")
_accum_add_type :: proc(acc: ^_Tsconfig_Accum, val: string) {
	if len(val) == 0 || val in acc.seen_types {
		return
	}
	if cloned, cerr := arena.alloc_string(acc.out_arena, val); cerr == nil {
		acc.seen_types[cloned] = {}
		_, _ = append(&acc.types_list, cloned)
	}
}

@(private = "file")
_visit_tsconfig :: proc(acc: ^_Tsconfig_Accum, raw_path: string, depth: int) {
	if depth > 32 || len(raw_path) == 0 {
		return
	}

	resolved_path, found := _resolve_tsconfig_file_path(acc.scratch, raw_path)
	if !found || resolved_path in acc.visited {
		return
	}
	acc.visited[resolved_path] = {}

	cfg_dir := resolver.dirname(resolved_path)
	scratch_alloc := arena.allocator(acc.scratch)

	local_extends, _ := make([dynamic]string, 0, 2, scratch_alloc)
	ref_paths, _ := make([dynamic]string, 0, 4, scratch_alloc)

	// 1. Parse raw JSONC to capture `extends` (string or string[]), `references[].path`,
	// and `compilerOptions.types` directly (even if an extended npm package isn't installed locally).
	if raw_bytes, rerr := source.read_file_bounded(resolved_path, source.DEFAULT_MAX_MANIFEST_FILE_BYTES, scratch_alloc); rerr == .None && len(raw_bytes) > 0 {
		sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, resolved_path, string(raw_bytes), {})
		if sf_err == nil {
			jres := json.parse(acc.scratch, &sf, nil, json.JSON_OPTIONS_JSONC)
			if jres.doc != nil && jres.doc.has_root {
				if obj, ok := json.value_object(&jres.doc.root); ok && obj != nil {
					if ext_m, has_ext := json.object_get(obj, "extends"); has_ext && ext_m != nil {
						raw_exts, _ := make([dynamic]string, 0, 2, scratch_alloc)
						_collect_json_string_leaves(acc.scratch, &ext_m.value, &raw_exts, 0)
						for ext in raw_exts {
							_accum_add_extend(acc, ext)
							resolved_ext := _expand_config_dir_var(acc.scratch, ext, cfg_dir)
							if is_relative_specifier(resolved_ext) {
								next_ext := resolved_ext if str_has_prefix(resolved_ext, "/") else resolver.join_path(acc.scratch, cfg_dir, resolved_ext)
								_, _ = append(&local_extends, next_ext)
							}
						}
					}

					if co_obj, has_co := json.object_get_object(obj, "compilerOptions"); has_co && co_obj != nil {
						if types_arr, has_t := json.object_get_array(co_obj, "types"); has_t {
							for &item in types_arr {
								if s, is_s := json.value_string(&item); is_s {
									_accum_add_type(acc, s)
								}
							}
						}
						if jsx_src, has_jsx := json.object_get_string(co_obj, "jsxImportSource"); has_jsx && len(jsx_src) > 0 && len(acc.pkg.tsconfig_jsx_import_src) == 0 {
							if cloned, cerr := arena.alloc_string(acc.out_arena, jsx_src); cerr == nil {
								acc.pkg.tsconfig_jsx_import_src = cloned
							}
						}
					}

					if refs_arr, has_refs := json.object_get_array(obj, "references"); has_refs {
						for &item in refs_arr {
							if ref_obj, is_obj := json.value_object(&item); is_obj && ref_obj != nil {
								if rp, has_rp := json.object_get_string(ref_obj, "path"); has_rp && len(rp) > 0 {
									resolved_ref := _expand_config_dir_var(acc.scratch, rp, cfg_dir)
									full_ref := resolved_ref if str_has_prefix(resolved_ref, "/") else resolver.join_path(acc.scratch, cfg_dir, resolved_ref)
									_, _ = append(&ref_paths, full_ref)
								}
							}
						}
					}
				}
			}
		}
	}

	// 2. Load via `mimir_check:tsconfig` for full `extends` inheritance (including installed node_modules),
	// `${configDir}` substitution, `baseUrl`, `paths`, `types`, and `jsxImportSource`.
	res := tsconfig.load_tsconfig(acc.scratch, resolved_path)
	cfg := &res.config

	layer_base_dir := cfg_dir
	if len(cfg.options.base_url) > 0 {
		if str_has_prefix(cfg.options.base_url, "/") {
			layer_base_dir = cfg.options.base_url
		} else {
			layer_base_dir = resolver.join_path(acc.scratch, cfg_dir, cfg.options.base_url)
		}
		if !acc.pkg.has_tsconfig_base_url {
			acc.pkg.has_tsconfig_base_url = true
			if cloned, cerr := arena.alloc_string(acc.out_arena, layer_base_dir); cerr == nil {
				acc.pkg.tsconfig_base_dir = cloned
			}
		}
	}

	if len(cfg.options.paths) > 0 {
		pkg_effective_base := acc.pkg.tsconfig_base_dir if (acc.pkg.has_tsconfig_base_url && len(acc.pkg.tsconfig_base_dir) > 0) else acc.pkg.dir
		need_rebase := len(layer_base_dir) > 0 && layer_base_dir != pkg_effective_base
		for p in cfg.options.paths {
			if len(p.pattern) == 0 || p.pattern in acc.seen_path_patterns {
				continue
			}
			pat, p_err := arena.alloc_string(acc.out_arena, p.pattern)
			if p_err != nil {
				continue
			}
			targets, t_err := arena.alloc_slice(acc.out_arena, string, len(p.targets))
			if t_err != nil {
				continue
			}
			for tgt, ti in p.targets {
				if need_rebase && !str_has_prefix(tgt, "/") {
					targets[ti] = resolver.join_path(acc.out_arena, layer_base_dir, tgt)
				} else {
					targets[ti], _ = arena.alloc_string(acc.out_arena, tgt)
				}
			}
			acc.seen_path_patterns[pat] = {}
			_, _ = append(&acc.paths_list, resolver.Path_Rule{
				pattern = pat,
				targets = targets,
			})
		}
	}

	for t in cfg.options.types {
		_accum_add_type(acc, t)
	}

	if len(cfg.options.jsx_import_source) > 0 && len(acc.pkg.tsconfig_jsx_import_src) == 0 {
		if cloned, cerr := arena.alloc_string(acc.out_arena, cfg.options.jsx_import_source); cerr == nil {
			acc.pkg.tsconfig_jsx_import_src = cloned
		}
	}

	// 3. Recurse into local `extends` configs and project `references`.
	for next_ext in local_extends {
		_visit_tsconfig(acc, next_ext, depth + 1)
	}
	for next_ref in ref_paths {
		_visit_tsconfig(acc, next_ref, depth + 1)
	}
}

@(private = "file", require_results)
_expand_config_dir_var :: proc(scratch: ^arena.Arena, raw: string, cfg_dir: string) -> string {
	PREFIX :: "${configDir}"
	if !str_has_prefix(raw, PREFIX) {
		return raw
	}
	rest := raw[len(PREFIX):]
	if len(rest) == 0 {
		return cfg_dir
	}
	if rest[0] == '/' || rest[0] == '\\' {
		rest = rest[1:]
	}
	return resolver.join_path(scratch, cfg_dir, rest)
}

// Read `bin` binary names from `node_modules/<pkg>/package.json` if installed on disk.
@(private = "package", require_results)
read_installed_pkg_bins :: proc(
	out_arena: ^arena.Arena,
	scratch: ^arena.Arena,
	start_dir: string,
	root_dir: string,
	pkg_name: string,
) -> []string {
	use_temp := scratch != nil && scratch != out_arena
	tmp: arena.Temp
	if use_temp {
		tmp = arena.temp_begin(scratch)
	}
	defer if use_temp {
		arena.temp_end(tmp)
	}

	// Walk from `start_dir` up to `root_dir` looking for `node_modules/<pkg_name>/package.json`.
	cur := start_dir
	for _ in 0 ..< 16 {
		cand, c_err := arena.alloc_concat(scratch, cur, "/node_modules/", pkg_name, "/package.json")
		if c_err == nil && os.exists(cand) {
			raw_bytes, rerr := source.read_file_bounded(cand, source.DEFAULT_MAX_MANIFEST_FILE_BYTES, arena.allocator(scratch))
			if rerr != .None || len(raw_bytes) == 0 {
				return nil
			}
			sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, cand, string(raw_bytes), {})
			if sf_err != nil {
				return nil
			}
			res := json.parse(scratch, &sf, nil, json.JSON_OPTIONS_JSONC)
			if res.doc == nil || !res.doc.has_root {
				return nil
			}
			obj, ok := json.value_object(&res.doc.root)
			if !ok || obj == nil {
				return nil
			}
			bin_m, has_bin := json.object_get(obj, "bin")
			if !has_bin || bin_m == nil {
				return nil
			}
			bins, _ := make([dynamic]string, 0, 4, arena.allocator(out_arena))
			if _, is_str := json.value_string(&bin_m.value); is_str {
				// String `bin` defaults binary name to unscoped package name.
				unscoped := _unscoped_pkg_name(pkg_name)
				if cloned, cerr := arena.alloc_string(out_arena, unscoped); cerr == nil {
					_, _ = append(&bins, cloned)
				}
			} else if bin_obj, is_obj := json.value_object(&bin_m.value); is_obj && bin_obj != nil {
				for &m in bin_obj.members {
					if cloned, cerr := arena.alloc_string(out_arena, m.key); cerr == nil {
						_, _ = append(&bins, cloned)
					}
				}
			}
			return bins[:]
		}
		if cur == root_dir || len(cur) <= 1 {
			break
		}
		parent := resolver.dirname(cur)
		if parent == cur {
			break
		}
		cur = parent
	}
	return nil
}

@(private = "file")
_collect_candidate_pkg_dirs :: proc(
	scratch: ^arena.Arena,
	root_dir: string,
	all_rel_paths: []string,
	ws_globs: []string,
	out: ^[dynamic]string,
) {
	alloc := arena.allocator(scratch)
	seen := make(map[string]struct{}, 16, alloc)

	// 1. Any directory containing a walked `package.json` file.
	for rel in all_rel_paths {
		if str_has_suffix(rel, "/package.json") {
			d := rel[:len(rel) - len("/package.json")]
			if len(d) > 0 && d not_in seen {
				seen[d] = {}
				_, _ = append(out, d)
			}
		}
	}

	// 2. Also probe direct subdirectories for patterns like `packages/*` or literal `packages/foo`
	// in case the caller supplied an explicit `opts.files` list without `package.json` entries.
	for raw_g in ws_globs {
		if len(raw_g) == 0 || raw_g[0] == '!' {
			continue
		}
		g := _trim_leading_dot_slash(_trim_trailing_slash(raw_g))
		if len(g) == 0 {
			continue
		}
		if !str_has_suffix(g, "/*") && !_has_glob_char(g) {
			if g not_in seen {
				seen[g] = {}
				_, _ = append(out, g)
			}
			continue
		}
		if str_has_suffix(g, "/*") {
			parent_rel := g[:len(g) - 2]
			if !_has_glob_char(parent_rel) && len(parent_rel) > 0 {
				parent_abs, p_err := arena.alloc_concat(scratch, root_dir, "/", parent_rel)
				if p_err == nil {
					if entries, rd_err := os.read_all_directory_by_path(parent_abs, alloc); rd_err == nil {
						for ent in entries {
							if ent.type != .Directory {
								continue
							}
							rel_d, j_err := arena.alloc_concat(scratch, parent_rel, "/", ent.name)
							if j_err == nil && rel_d not_in seen {
								seen[rel_d] = {}
								_, _ = append(out, rel_d)
							}
						}
					}
				}
			}
		}
	}
}

@(private = "file", require_results)
_matches_workspace_globs :: proc "contextless" (globs: []string, rel_dir: string) -> bool {
	matched := false
	for raw_g in globs {
		if len(raw_g) == 0 {
			continue
		}
		negated := raw_g[0] == '!'
		pat := raw_g[1:] if negated else raw_g
		pat = _trim_leading_dot_slash(_trim_trailing_slash(pat))
		if len(pat) == 0 {
			continue
		}
		if workspace.glob_match(pat, rel_dir) {
			matched = !negated
		}
	}
	return matched
}

@(private = "file", require_results)
_unscoped_pkg_name :: proc "contextless" (pkg: string) -> string {
	if len(pkg) > 0 && pkg[0] == '@' {
		for i in 1 ..< len(pkg) {
			if pkg[i] == '/' && i + 1 < len(pkg) {
				return pkg[i + 1:]
			}
		}
	}
	return pkg
}

@(private = "file", require_results)
_trim_trailing_slash :: proc "contextless" (s: string) -> string {
	end := len(s)
	for end > 0 && (s[end - 1] == '/' || s[end - 1] == '\\') {
		end -= 1
	}
	return s[:end]
}

@(private = "file", require_results)
_trim_leading_dot_slash :: proc "contextless" (s: string) -> string {
	if str_has_prefix(s, "./") {
		return s[2:]
	}
	return s
}

@(private = "file", require_results)
_rel_parent_dir :: proc "contextless" (rel: string) -> string {
	for i := len(rel) - 1; i >= 0; i -= 1 {
		if rel[i] == '/' {
			return rel[:i]
		}
	}
	return ""
}

@(private = "file", require_results)
_has_glob_char :: proc "contextless" (s: string) -> bool {
	for i in 0 ..< len(s) {
		switch s[i] {
		case '*', '?', '[', '{':
			return true
		}
	}
	return false
}
