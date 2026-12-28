#+vet explicit-allocators
package mimir_map

import "core:mem"
import "core:os"
import "core:slice"
import "mimir:arena"
import "mimir:source"
import sp "mimir:span"
import "mimir_check:resolver"
import "mimir_check:tsconfig"
import sqlite "mimir_sqlite:."
import json "../json"
import workspace "../workspace"
import yaml "../yaml"

// =============================================================================
// Manifest & Workspace Package Metadata
// =============================================================================

@(private = "package")
Manifest_Record :: struct {
	rel_path:     string,
	abs_path:     string,
	kind:         string,
	size_bytes:   i64,
	mtime_ns:     i64,
	ctime_ns:     i64,
	content_hash: u64,
}

@(private = "package")
Subpath_Import_Rule :: struct {
	pattern: string,
	targets: []string,
}

@(private = "package")
Export_Map_Rule :: struct {
	subpath: string,
	targets: []string,
}

@(private = "package")
Workspace_Pkg_Info :: struct {
	dir:                   string,
	rel_dir:               string,
	name:                  string,
	entry_specs:           []string,
	export_entries:        []Export_Map_Rule,
	subpath_imports:       []Subpath_Import_Rule,
	workspace_globs:       []string,
	tsconfig_base_dir:     string,
	has_tsconfig_base_url: bool,
	tsconfig_paths:        []resolver.Path_Rule,
	has_sveltekit_dep:     bool,
	has_astro_dep:         bool,
	is_root:               bool,
}

@(private = "package")
Workspace_Graph_Env :: struct {
	root_dir:   string,
	pkgs:       []Workspace_Pkg_Info,
	manifests:  []Manifest_Record,
	ws_by_name: map[string]int,
	resolvers:  []resolver.Resolver,
}

@(private = "file", rodata)
_MAP_EXTRA_EXTS := [3]string{".svelte", ".astro", ".css"}

// =============================================================================
// Node Builtins & Specifier Classification (Red-Team I5)
// =============================================================================

@(private = "file", rodata)
_NODE_BUILTINS := [?]string{
	"_http_agent",
	"_http_client",
	"_http_common",
	"_http_incoming",
	"_http_outgoing",
	"_http_server",
	"_stream_duplex",
	"_stream_passthrough",
	"_stream_readable",
	"_stream_transform",
	"_stream_wrap",
	"_stream_writable",
	"_tls_common",
	"_tls_wrap",
	"assert",
	"assert/strict",
	"async_hooks",
	"buffer",
	"child_process",
	"cluster",
	"console",
	"constants",
	"crypto",
	"dgram",
	"diagnostics_channel",
	"dns",
	"dns/promises",
	"domain",
	"events",
	"fs",
	"fs/promises",
	"http",
	"http2",
	"https",
	"inspector",
	"inspector/promises",
	"module",
	"net",
	"os",
	"path",
	"path/posix",
	"path/win32",
	"perf_hooks",
	"process",
	"punycode",
	"querystring",
	"readline",
	"readline/promises",
	"repl",
	"sea",
	"sqlite",
	"stream",
	"stream/consumers",
	"stream/promises",
	"stream/web",
	"string_decoder",
	"sys",
	"test",
	"test/reporters",
	"timers",
	"timers/promises",
	"tls",
	"trace_events",
	"tty",
	"url",
	"util",
	"util/types",
	"v8",
	"vm",
	"wasi",
	"worker_threads",
	"zlib",
}

@(private = "file", require_results)
_sorted_str_contains :: proc "contextless" (table: []string, key: string) -> bool {
	lo := 0
	hi := len(table)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		cand := table[mid]
		if cand < key {
			lo = mid + 1
		} else if cand > key {
			hi = mid
		} else {
			return true
		}
	}
	return false
}

@(private = "package", require_results)
_is_node_builtin :: proc "contextless" (spec: string) -> bool {
	if len(spec) == 0 {
		return false
	}
	if _str_has_prefix(spec, "node:") {
		return true
	}
	tbl := _NODE_BUILTINS
	if _sorted_str_contains(tbl[:], spec) {
		return true
	}
	for i in 0 ..< len(spec) {
		if spec[i] == '/' {
			return _sorted_str_contains(tbl[:], spec[:i])
		}
	}
	return false
}

@(private = "package", require_results)
_is_virtual_or_url :: proc "contextless" (spec: string) -> bool {
	if len(spec) == 0 {
		return true
	}
	if _str_has_prefix(spec, "$app/") ||
	   _str_has_prefix(spec, "$env/") ||
	   spec == "$service-worker" ||
	   _str_has_prefix(spec, "astro:") ||
	   _str_has_prefix(spec, "virtual:") ||
	   _str_has_prefix(spec, "bun:") ||
	   _str_has_prefix(spec, "cloudflare:") ||
	   _str_has_prefix(spec, "deno:") ||
	   _str_has_prefix(spec, "jsr:") ||
	   _str_has_prefix(spec, "npm:") ||
	   _str_has_prefix(spec, "http://") ||
	   _str_has_prefix(spec, "https://") ||
	   _str_has_prefix(spec, "data:") ||
	   _str_has_prefix(spec, "file:") ||
	   _str_has_prefix(spec, "blob:") ||
	   _str_has_prefix(spec, "mailto:") ||
	   _str_has_prefix(spec, "tel:") ||
	   _str_has_prefix(spec, "//") ||
	   spec[0] == 0 {
		return true
	}
	return false
}

@(private = "package", require_results)
_is_sveltekit_lib :: #force_inline proc "contextless" (spec: string) -> bool {
	return spec == "$lib" || _str_has_prefix(spec, "$lib/")
}

@(private = "package", require_results)
_is_relative_spec :: proc "contextless" (spec: string) -> bool {
	if len(spec) == 0 {
		return false
	}
	if spec[0] == '/' {
		return true
	}
	if spec[0] == '.' {
		if len(spec) == 1 || spec[1] == '/' {
			return true
		}
		if spec[1] == '.' && (len(spec) == 2 || spec[2] == '/') {
			return true
		}
	}
	return false
}

@(private = "package", require_results)
_strip_spec_query :: proc "contextless" (spec: string) -> string {
	if len(spec) == 0 {
		return spec
	}
	start := 1 if spec[0] == '#' else 0
	for i in start ..< len(spec) {
		if spec[i] == '?' || spec[i] == '#' {
			return spec[:i]
		}
	}
	return spec
}

@(private = "package", require_results)
_extract_bare_pkg_name :: proc "contextless" (spec: string) -> (string, bool) {
	s := _strip_spec_query(spec)
	if len(s) == 0 || s[0] == '.' || s[0] == '/' || s[0] == '#' || s[0] == '$' || s[0] == '~' {
		return "", false
	}
	for i in 0 ..< len(s) {
		c := s[i]
		if c == ':' {
			return "", false
		}
		if c == '/' {
			break
		}
	}
	if s[0] == '@' {
		first_slash := -1
		for i in 1 ..< len(s) {
			if s[i] == '/' {
				first_slash = i
				break
			}
		}
		if first_slash <= 1 || first_slash + 1 >= len(s) {
			return "", false
		}
		for i in first_slash + 1 ..< len(s) {
			if s[i] == '/' {
				return s[:i], true
			}
		}
		return s, true
	}
	for i in 0 ..< len(s) {
		if s[i] == '/' {
			return s[:i], true
		}
	}
	return s, true
}

// =============================================================================
// Workspace Manifest Discovery (mimir.toml, package.json, pnpm-workspace.yaml,
// all tsconfig*.json + transitive `extends` chains — Red-Team B6)
// =============================================================================

@(private = "package", require_results)
_discover_workspace_env :: proc(
	out_arena: ^arena.Arena,
	scratch: ^arena.Arena,
	root_dir: string,
	walk_entries: []workspace.Walk_Entry,
	heap_alloc: mem.Allocator,
) -> Workspace_Graph_Env {
	out_alloc := arena.allocator(out_arena)
	scratch_alloc := arena.allocator(scratch)

	env := Workspace_Graph_Env{
		root_dir   = _clone_arena_str(out_arena, root_dir),
		ws_by_name = make(map[string]int, 16, out_alloc),
	}

	manifests_dyn := make([dynamic]Manifest_Record, 0, 16, out_alloc)
	seen_manifests := make(map[string]struct{}, 32, scratch_alloc)

	// Record root `mimir.toml` & `pnpm-workspace.yaml` if present.
	_record_manifest_if_exists(out_arena, &manifests_dyn, &seen_manifests, root_dir, "mimir.toml", "mimir_toml", heap_alloc)
	_record_manifest_if_exists(out_arena, &manifests_dyn, &seen_manifests, root_dir, "pnpm-workspace.yaml", "pnpm_workspace", heap_alloc)

	pkgs_dyn := make([dynamic]Workspace_Pkg_Info, 0, 8, out_alloc)
	root_pkg := _load_pkg_info(out_arena, scratch, root_dir, root_dir, "", true, &manifests_dyn, &seen_manifests, heap_alloc)

	ws_globs := make([dynamic]string, 0, 8, scratch_alloc)
	for g in root_pkg.workspace_globs {
		_, _ = append(&ws_globs, g)
	}
	pnpm_path, p_err := arena.alloc_concat(scratch, root_dir, "/pnpm-workspace.yaml")
	if p_err == nil && os.exists(pnpm_path) {
		_read_pnpm_globs(out_arena, scratch, pnpm_path, &ws_globs)
	}

	_, _ = append(&pkgs_dyn, root_pkg)

	// Collect all walked `package.json` & `tsconfig*.json` manifests (B6).
	seen_pkg_dirs := make(map[string]struct{}, 16, scratch_alloc)
	seen_pkg_dirs[root_dir] = {}

	for ent in walk_entries {
		base := _path_basename(ent.rel_path)
		if base == "package.json" {
			_record_manifest_if_exists(out_arena, &manifests_dyn, &seen_manifests, root_dir, ent.rel_path, "package_json", heap_alloc)
			if _str_has_suffix(ent.rel_path, "/package.json") {
				rel_d := ent.rel_path[:len(ent.rel_path) - len("/package.json")]
				if len(rel_d) > 0 && (len(ws_globs) == 0 || _matches_any_ws_glob(ws_globs[:], rel_d)) {
					if abs_d, cerr := arena.alloc_concat(out_arena, root_dir, "/", rel_d); cerr == nil && (abs_d not_in seen_pkg_dirs) {
						seen_pkg_dirs[abs_d] = {}
						child_pkg := _load_pkg_info(out_arena, scratch, root_dir, abs_d, _clone_arena_str(out_arena, rel_d), false, &manifests_dyn, &seen_manifests, heap_alloc)
						_, _ = append(&pkgs_dyn, child_pkg)
					}
				}
			}
		} else if (_str_has_prefix(base, "tsconfig") || _str_has_prefix(base, "jsconfig")) && _str_has_suffix(base, ".json") {
			_record_manifest_if_exists(out_arena, &manifests_dyn, &seen_manifests, root_dir, ent.rel_path, "tsconfig", heap_alloc)
		}
	}

	// Polyglot ancestor package discovery: when `[workspace].include` scopes walking to a nested
	// subdirectory (e.g. `apps/desktop/frontend/src/**`), enclosing `package.json` and
	// `tsconfig.json`/`jsconfig.json` files do not appear in `walk_entries`. Walk upward from
	// unique parent directories (bounded by `root_dir`, skipping nested `mimir.toml` dirs) so
	// path aliases and manifest invalidation work seamlessly.
	if len(ws_globs) == 0 {
		probed_ancestor_dirs := make(map[string]struct{}, 32, scratch_alloc)
		for ent in walk_entries {
			rel_d := _rel_parent_dir(ent.rel_path)
			for len(rel_d) > 0 {
				if rel_d in probed_ancestor_dirs {
					break
				}
				probed_ancestor_dirs[rel_d] = {}

				if _ancestor_has_nested_mimir_toml(scratch, root_dir, rel_d) {
					break
				}

				if abs_probe, cerr := arena.alloc_concat(scratch, root_dir, "/", rel_d); cerr == nil && (abs_probe not_in seen_pkg_dirs) {
					has_pkg := _file_exists_non_dir(scratch, abs_probe, "package.json")
					has_tc := _file_exists_non_dir(scratch, abs_probe, "tsconfig.json") || _file_exists_non_dir(scratch, abs_probe, "jsconfig.json")
					if has_pkg || has_tc {
						if owned_abs, aerr := arena.alloc_concat(out_arena, root_dir, "/", rel_d); aerr == nil {
							seen_pkg_dirs[owned_abs] = {}
							child_pkg := _load_pkg_info(out_arena, scratch, root_dir, owned_abs, _clone_arena_str(out_arena, rel_d), false, &manifests_dyn, &seen_manifests, heap_alloc)
							_, _ = append(&pkgs_dyn, child_pkg)
						}
					}
				}

				rel_d = _rel_parent_dir(rel_d)
			}
		}
	}

	if len(manifests_dyn) > 1 {
		slice.sort_by(manifests_dyn[:], proc(a, b: Manifest_Record) -> bool {
			return a.rel_path < b.rel_path
		})
	}

	env.manifests = manifests_dyn[:]
	env.pkgs = pkgs_dyn[:]

	if len(env.pkgs) > 0 {
		env.resolvers = make([]resolver.Resolver, len(env.pkgs), out_alloc)
		for &pkg, pi in env.pkgs {
			if len(pkg.name) > 0 {
				env.ws_by_name[pkg.name] = pi
			}
			extra_exts := _MAP_EXTRA_EXTS[:]
			resolver.resolver_init(&env.resolvers[pi], out_arena, resolver.os_fs_hooks(), resolver.Resolve_Options{
				mode                          = .Bundler,
				base_dir                      = pkg.dir,
				paths_base_dir                = pkg.tsconfig_base_dir if len(pkg.tsconfig_base_dir) > 0 else pkg.dir,
				paths                         = pkg.tsconfig_paths,
				extra_source_extensions       = extra_exts,
				resolve_json_module           = true,
				allow_importing_ts_extensions = true,
				preserve_symlinks             = true,
			})
		}
	}

	return env
}

@(private = "file", require_results)
_rel_parent_dir :: proc "contextless" (rel_path: string) -> string {
	for i := len(rel_path) - 1; i >= 0; i -= 1 {
		if rel_path[i] == '/' {
			return rel_path[:i]
		}
	}
	return ""
}

@(private = "file", require_results)
_file_exists_non_dir :: proc(scratch: ^arena.Arena, abs_dir: string, filename: string) -> bool {
	tmp := arena.temp_begin(scratch)
	defer arena.temp_end(tmp)
	cand, err := arena.alloc_concat(scratch, abs_dir, "/", filename)
	if err != nil {
		return false
	}
	return os.exists(cand) && !os.is_directory(cand)
}

@(private = "file", require_results)
_ancestor_has_nested_mimir_toml :: proc(scratch: ^arena.Arena, root_dir: string, rel_dir: string) -> bool {
	tmp := arena.temp_begin(scratch)
	defer arena.temp_end(tmp)
	cur := rel_dir
	for len(cur) > 0 {
		cand, err := arena.alloc_concat(scratch, root_dir, "/", cur, "/mimir.toml")
		if err == nil && os.exists(cand) && !os.is_directory(cand) {
			return true
		}
		cur = _rel_parent_dir(cur)
	}
	return false
}

@(private = "file")
_record_manifest_if_exists :: proc(
	out_arena: ^arena.Arena,
	out: ^[dynamic]Manifest_Record,
	seen: ^map[string]struct{},
	root_dir: string,
	rel_or_abs: string,
	kind: string,
	heap_alloc: mem.Allocator,
) {
	abs_path: string
	rel_path: string
	if _str_has_prefix(rel_or_abs, "/") {
		abs_path = rel_or_abs
		if _str_has_prefix(abs_path, root_dir) && len(abs_path) > len(root_dir) + 1 && abs_path[len(root_dir)] == '/' {
			rel_path = abs_path[len(root_dir) + 1:]
		} else {
			rel_path = abs_path
		}
	} else {
		rel_path = rel_or_abs
		joined, jerr := arena.alloc_concat(out_arena, root_dir, "/", rel_or_abs)
		if jerr != nil {
			return
		}
		abs_path = joined
	}

	if rel_path in seen^ {
		return
	}
	st := _stat_path(abs_path, heap_alloc)
	if !st.ok || !st.is_regular {
		return
	}
	data, _, _, skip := _read_file_verified(abs_path, 4 * 1024 * 1024, heap_alloc)
	if skip != .None {
		return
	}
	h := _xxh3_64_bytes(data)
	delete(data, heap_alloc)

	owned_rel := _clone_arena_str(out_arena, rel_path)
	owned_abs := _clone_arena_str(out_arena, abs_path)
	seen^[owned_rel] = {}
	_, _ = append(out, Manifest_Record{
		rel_path     = owned_rel,
		abs_path     = owned_abs,
		kind         = kind,
		size_bytes   = st.size_bytes,
		mtime_ns     = st.mtime_ns,
		ctime_ns     = st.ctime_ns,
		content_hash = h,
	})
}

@(private = "file", require_results)
_load_pkg_info :: proc(
	out_arena: ^arena.Arena,
	scratch: ^arena.Arena,
	root_dir: string,
	dir: string,
	rel_dir: string,
	is_root: bool,
	manifests: ^[dynamic]Manifest_Record,
	seen_manifests: ^map[string]struct{},
	heap_alloc: mem.Allocator,
) -> Workspace_Pkg_Info {
	pkg := Workspace_Pkg_Info{
		dir     = dir,
		rel_dir = rel_dir,
		is_root = is_root,
	}

	pj_path, pj_err := arena.alloc_concat(scratch, dir, "/package.json")
	if pj_err == nil && os.exists(pj_path) {
		_record_manifest_if_exists(out_arena, manifests, seen_manifests, root_dir, pj_path, "package_json", heap_alloc)
		_parse_pkg_json_for_map(out_arena, scratch, pj_path, &pkg)
	}

	// Walk upward from `dir` to `root_dir` for the nearest `tsconfig.json` / `jsconfig.json`
	// without stopping at intermediate `package.json` boundaries (matches TypeScript/Vite/esbuild).
	if tc_path, found := _find_nearest_tsconfig_upward(scratch, dir, root_dir); found {
		_load_tsconfig_chain_for_map(out_arena, scratch, root_dir, tc_path, &pkg, manifests, seen_manifests, heap_alloc)
	}

	if !pkg.has_tsconfig_base_url || len(pkg.tsconfig_base_dir) == 0 {
		pkg.tsconfig_base_dir = pkg.dir
	}
	return pkg
}

@(private = "file", require_results)
_find_nearest_tsconfig_upward :: proc(scratch: ^arena.Arena, start_dir: string, root_dir: string) -> (string, bool) {
	cur := _trim_trailing_slash(start_dir)
	if len(cur) == 0 && len(start_dir) > 0 && start_dir[0] == '/' {
		cur = "/"
	}
	norm_root := _trim_trailing_slash(root_dir)
	if len(norm_root) == 0 && len(root_dir) > 0 && root_dir[0] == '/' {
		norm_root = "/"
	}
	for _ in 0 ..< 64 {
		if len(cur) == 0 {
			break
		}
		for name in ([?]string{"tsconfig.json", "jsconfig.json"}) {
			cand := resolver.join_path(scratch, cur, name)
			if os.exists(cand) && !os.is_directory(cand) {
				return cand, true
			}
		}
		if cur == norm_root {
			break
		}
		parent := _trim_trailing_slash(resolver.dirname(cur))
		if len(parent) == 0 && len(cur) > 1 && cur[0] == '/' {
			parent = "/"
		}
		if len(parent) == 0 || parent == cur {
			break
		}
		if len(norm_root) > 0 && norm_root != "/" {
			if len(parent) < len(norm_root) {
				break
			}
			if parent != norm_root && !(_str_has_prefix(parent, norm_root) && parent[len(norm_root)] == '/') {
				break
			}
		}
		cur = parent
	}
	return "", false
}

@(private = "file")
_parse_pkg_json_for_map :: proc(
	out_arena: ^arena.Arena,
	scratch: ^arena.Arena,
	pj_path: string,
	pkg: ^Workspace_Pkg_Info,
) {
	tmp := arena.temp_begin(scratch)
	defer arena.temp_end(tmp)

	raw_bytes, rerr := os.read_entire_file(pj_path, arena.allocator(scratch))
	if rerr != nil || len(raw_bytes) == 0 {
		return
	}
	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, pj_path, string(raw_bytes), {})
	if sf_err != nil {
		return
	}
	jres := json.parse(scratch, &sf, nil, json.JSON_OPTIONS_JSONC)
	if jres.doc == nil || !jres.doc.has_root {
		return
	}
	root_obj, ok := json.value_object(&jres.doc.root)
	if !ok || root_obj == nil {
		return
	}
	out_alloc := arena.allocator(out_arena)

	if name, has_n := json.object_get_string(root_obj, "name"); has_n && len(name) > 0 {
		pkg.name = _clone_arena_str(out_arena, name)
	}

	for dep_sec in ([?]string{"dependencies", "devDependencies", "peerDependencies"}) {
		if sec_obj, has_s := json.object_get_object(root_obj, dep_sec); has_s && sec_obj != nil {
			for &m in sec_obj.members {
				if m.key == "@sveltejs/kit" {
					pkg.has_sveltekit_dep = true
				} else if m.key == "astro" {
					pkg.has_astro_dep = true
				}
			}
		}
	}

	entries := make([dynamic]string, 0, 8, out_alloc)
	for field in ([?]string{"main", "module", "types", "typings", "svelte", "browser"}) {
		if val, has_v := json.object_get_string(root_obj, field); has_v && len(val) > 0 {
			_, _ = append(&entries, _clone_arena_str(out_arena, val))
		}
	}
	if bin_m, has_bin := json.object_get(root_obj, "bin"); has_bin && bin_m != nil {
		_collect_json_strings(out_arena, &bin_m.value, &entries, 0)
	}
	if exp_m, has_exp := json.object_get(root_obj, "exports"); has_exp && exp_m != nil {
		_collect_json_strings(out_arena, &exp_m.value, &entries, 0)
		exps := make([dynamic]Export_Map_Rule, 0, 8, out_alloc)
		_collect_export_rules(out_arena, &exp_m.value, &exps)
		pkg.export_entries = exps[:]
	}
	pkg.entry_specs = entries[:]

	if imp_obj, has_imp := json.object_get_object(root_obj, "imports"); has_imp && imp_obj != nil {
		subpaths := make([dynamic]Subpath_Import_Rule, 0, len(imp_obj.members), out_alloc)
		for &m in imp_obj.members {
			if !_str_has_prefix(m.key, "#") {
				continue
			}
			tgts := make([dynamic]string, 0, 4, out_alloc)
			_collect_json_strings(out_arena, &m.value, &tgts, 0)
			if len(tgts) > 0 {
				_, _ = append(&subpaths, Subpath_Import_Rule{
					pattern = _clone_arena_str(out_arena, m.key),
					targets = tgts[:],
				})
			}
		}
		pkg.subpath_imports = subpaths[:]
	}

	if ws_m, has_ws := json.object_get(root_obj, "workspaces"); has_ws && ws_m != nil {
		ws_list := make([dynamic]string, 0, 4, out_alloc)
		if arr, is_arr := json.value_array(&ws_m.value); is_arr {
			for &item in arr {
				if s, ok_s := json.value_string(&item); ok_s && len(s) > 0 {
					_, _ = append(&ws_list, _clone_arena_str(out_arena, _trim_trailing_slash(s)))
				}
			}
		} else if obj, is_obj := json.value_object(&ws_m.value); is_obj && obj != nil {
			if arr2, has_p := json.object_get_array(obj, "packages"); has_p {
				for &item in arr2 {
					if s, ok_s := json.value_string(&item); ok_s && len(s) > 0 {
						_, _ = append(&ws_list, _clone_arena_str(out_arena, _trim_trailing_slash(s)))
					}
				}
			}
		}
		pkg.workspace_globs = ws_list[:]
	}
}

@(private = "file")
_collect_export_rules :: proc(out_arena: ^arena.Arena, v: ^json.Value, out: ^[dynamic]Export_Map_Rule) {
	if v == nil {
		return
	}
	out_alloc := arena.allocator(out_arena)
	if obj, is_obj := json.value_object(v); is_obj && obj != nil {
		has_sub := false
		for &m in obj.members {
			if m.key == "." || _str_has_prefix(m.key, "./") {
				has_sub = true
				break
			}
		}
		if has_sub {
			for &m in obj.members {
				if (m.key != "." && !_str_has_prefix(m.key, "./")) || m.value.kind == .Null {
					continue
				}
				tgts := make([dynamic]string, 0, 4, out_alloc)
				_collect_json_strings(out_arena, &m.value, &tgts, 0)
				if len(tgts) > 0 {
					_, _ = append(out, Export_Map_Rule{
						subpath = _clone_arena_str(out_arena, m.key),
						targets = tgts[:],
					})
				}
			}
			return
		}
	}
	tgts := make([dynamic]string, 0, 4, out_alloc)
	_collect_json_strings(out_arena, v, &tgts, 0)
	if len(tgts) > 0 {
		_, _ = append(out, Export_Map_Rule{
			subpath = _clone_arena_str(out_arena, "."),
			targets = tgts[:],
		})
	}
}

@(private = "file")
_collect_json_strings :: proc(out_arena: ^arena.Arena, v: ^json.Value, out: ^[dynamic]string, depth: int) {
	if v == nil || depth > 16 {
		return
	}
	#partial switch v.kind {
	case .String:
		if s, ok := json.value_string(v); ok && len(s) > 0 {
			_, _ = append(out, _clone_arena_str(out_arena, s))
		}
	case .Array:
		if arr, ok := json.value_array(v); ok {
			for &item in arr {
				_collect_json_strings(out_arena, &item, out, depth + 1)
			}
		}
	case .Object:
		if obj, ok := json.value_object(v); ok && obj != nil {
			for &m in obj.members {
				_collect_json_strings(out_arena, &m.value, out, depth + 1)
			}
		}
	}
}

@(private = "file")
_read_pnpm_globs :: proc(out_arena: ^arena.Arena, scratch: ^arena.Arena, pnpm_path: string, out: ^[dynamic]string) {
	tmp := arena.temp_begin(scratch)
	defer arena.temp_end(tmp)

	raw_bytes, rerr := os.read_entire_file(pnpm_path, arena.allocator(scratch))
	if rerr != nil || len(raw_bytes) == 0 {
		return
	}
	yres := yaml.parse_string(scratch, string(raw_bytes))
	if yres.doc == nil || !yres.doc.has_root {
		return
	}
	rmap, ok := yaml.value_map(&yres.doc.root)
	if !ok || rmap == nil {
		return
	}
	seq, has_p := yaml.map_get_seq(rmap, "packages")
	if !has_p {
		return
	}
	for &item in seq {
		if s, is_s := yaml.value_string(&item); is_s && len(s) > 0 {
			_, _ = append(out, _clone_arena_str(out_arena, _trim_trailing_slash(s)))
		}
	}
}

@(private = "file")
_Tsconfig_Map_Accum :: struct {
	out_arena:      ^arena.Arena,
	scratch:        ^arena.Arena,
	root_dir:       string,
	pkg:            ^Workspace_Pkg_Info,
	manifests:      ^[dynamic]Manifest_Record,
	seen_manifests: ^map[string]struct{},
	heap_alloc:     mem.Allocator,
	visited:        map[string]struct{},
	seen_patterns:  map[string]struct{},
	paths:          [dynamic]resolver.Path_Rule,
}

@(private = "file")
_load_tsconfig_chain_for_map :: proc(
	out_arena: ^arena.Arena,
	scratch: ^arena.Arena,
	root_dir: string,
	tc_path: string,
	pkg: ^Workspace_Pkg_Info,
	manifests: ^[dynamic]Manifest_Record,
	seen_manifests: ^map[string]struct{},
	heap_alloc: mem.Allocator,
) {
	tmp := arena.temp_begin(scratch)
	defer arena.temp_end(tmp)

	acc := _Tsconfig_Map_Accum{
		out_arena      = out_arena,
		scratch        = scratch,
		root_dir       = root_dir,
		pkg            = pkg,
		manifests      = manifests,
		seen_manifests = seen_manifests,
		heap_alloc     = heap_alloc,
		visited        = make(map[string]struct{}, 8, arena.allocator(scratch)),
		seen_patterns  = make(map[string]struct{}, 8, arena.allocator(scratch)),
		paths          = make([dynamic]resolver.Path_Rule, 0, 8, arena.allocator(out_arena)),
	}
	_visit_tsconfig_for_map(&acc, tc_path, 0)
	pkg.tsconfig_paths = acc.paths[:]
}

@(private = "file")
_visit_tsconfig_for_map :: proc(acc: ^_Tsconfig_Map_Accum, raw_path: string, depth: int) {
	if depth > 32 || len(raw_path) == 0 {
		return
	}
	norm := resolver.normalize_path(acc.scratch, raw_path)
	resolved := norm
	if os.is_directory(norm) {
		cand := resolver.join_path(acc.scratch, norm, "tsconfig.json")
		if !os.exists(cand) || os.is_directory(cand) {
			return
		}
		resolved = cand
	} else if !os.exists(norm) {
		if !_str_has_suffix(norm, ".json") {
			if with_j, err := arena.alloc_concat(acc.scratch, norm, ".json"); err == nil && os.exists(with_j) && !os.is_directory(with_j) {
				resolved = with_j
			} else {
				return
			}
		} else {
			return
		}
	}

	if resolved in acc.visited {
		return
	}
	acc.visited[resolved] = {}

	// Track every transitive `tsconfig*.json` file in `manifests` using workspace `root_dir` (Red-Team B6/M13)!
	_record_manifest_if_exists(acc.out_arena, acc.manifests, acc.seen_manifests, acc.root_dir, resolved, "tsconfig", acc.heap_alloc)

	cfg_dir := resolver.dirname(resolved)
	scratch_alloc := arena.allocator(acc.scratch)
	local_exts := make([dynamic]string, 0, 2, scratch_alloc)
	ref_paths := make([dynamic]string, 0, 4, scratch_alloc)

	if raw_bytes, rerr := os.read_entire_file(resolved, scratch_alloc); rerr == nil && len(raw_bytes) > 0 {
		sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, resolved, string(raw_bytes), {})
		if sf_err == nil {
			jres := json.parse(acc.scratch, &sf, nil, json.JSON_OPTIONS_JSONC)
			if jres.doc != nil && jres.doc.has_root {
				if obj, ok := json.value_object(&jres.doc.root); ok && obj != nil {
					if ext_m, has_ext := json.object_get(obj, "extends"); has_ext && ext_m != nil {
						raw_exts := make([dynamic]string, 0, 2, scratch_alloc)
						_collect_json_strings(acc.scratch, &ext_m.value, &raw_exts, 0)
						for ext in raw_exts {
							exp_ext := _expand_config_dir(acc.scratch, ext, cfg_dir)
							if _is_relative_spec(exp_ext) {
								next := exp_ext if _str_has_prefix(exp_ext, "/") else resolver.join_path(acc.scratch, cfg_dir, exp_ext)
								_, _ = append(&local_exts, next)
							}
						}
					}
					if refs_arr, has_r := json.object_get_array(obj, "references"); has_r {
						for &item in refs_arr {
							if robj, is_o := json.value_object(&item); is_o && robj != nil {
								if rp, has_rp := json.object_get_string(robj, "path"); has_rp && len(rp) > 0 {
									exp_r := _expand_config_dir(acc.scratch, rp, cfg_dir)
									next := exp_r if _str_has_prefix(exp_r, "/") else resolver.join_path(acc.scratch, cfg_dir, exp_r)
									_, _ = append(&ref_paths, next)
								}
							}
						}
					}
				}
			}
		}
	}

	tres := tsconfig.load_tsconfig(acc.scratch, resolved)
	cfg := &tres.config
	layer_base := cfg_dir
	if len(cfg.options.base_url) > 0 {
		if _str_has_prefix(cfg.options.base_url, "/") {
			layer_base = cfg.options.base_url
		} else {
			layer_base = resolver.join_path(acc.scratch, cfg_dir, cfg.options.base_url)
		}
		if !acc.pkg.has_tsconfig_base_url {
			acc.pkg.has_tsconfig_base_url = true
			acc.pkg.tsconfig_base_dir = _clone_arena_str(acc.out_arena, layer_base)
		}
	}

	if len(cfg.options.paths) > 0 {
		pkg_base := acc.pkg.tsconfig_base_dir if (acc.pkg.has_tsconfig_base_url && len(acc.pkg.tsconfig_base_dir) > 0) else acc.pkg.dir
		need_rebase := len(layer_base) > 0 && layer_base != pkg_base
		for p in cfg.options.paths {
			if len(p.pattern) == 0 || (p.pattern in acc.seen_patterns) {
				continue
			}
			pat := _clone_arena_str(acc.out_arena, p.pattern)
			targets, terr := arena.alloc_slice(acc.out_arena, string, len(p.targets))
			if terr != nil {
				continue
			}
			for tgt, ti in p.targets {
				if need_rebase && !_str_has_prefix(tgt, "/") {
					targets[ti] = resolver.join_path(acc.out_arena, layer_base, tgt)
				} else {
					targets[ti] = _clone_arena_str(acc.out_arena, tgt)
				}
			}
			acc.seen_patterns[pat] = {}
			_, _ = append(&acc.paths, resolver.Path_Rule{pattern = pat, targets = targets})
		}
	}

	for next_ext in local_exts {
		_visit_tsconfig_for_map(acc, next_ext, depth + 1)
	}
	for next_ref in ref_paths {
		_visit_tsconfig_for_map(acc, next_ref, depth + 1)
	}
}

@(private = "file", require_results)
_expand_config_dir :: proc(scratch: ^arena.Arena, raw: string, cfg_dir: string) -> string {
	PREFIX :: "${configDir}"
	if !_str_has_prefix(raw, PREFIX) {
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

// =============================================================================
// Edge Resolution & Entry/Test Classification
// =============================================================================

@(private = "package", require_results)
_owning_pkg_index :: proc "contextless" (env: ^Workspace_Graph_Env, rel_path: string) -> int {
	best_idx := 0
	best_len := -1
	for &pkg, pi in env.pkgs {
		if len(pkg.rel_dir) == 0 {
			if best_len < 0 {
				best_idx = pi
				best_len = 0
			}
			continue
		}
		if len(rel_path) > len(pkg.rel_dir) && _str_has_prefix(rel_path, pkg.rel_dir) && rel_path[len(pkg.rel_dir)] == '/' {
			if len(pkg.rel_dir) > best_len {
				best_idx = pi
				best_len = len(pkg.rel_dir)
			}
		}
	}
	return best_idx
}

// Resolves a single module/asset/link specifier from `src_abs_path` against `file_id_by_abs`.
// Never classifies external npm packages, Node builtins, or virtual/URL specifiers as `.Unresolved` (I5!).
@(private = "package", require_results)
_resolve_edge_target :: proc(
	scratch: ^arena.Arena,
	env: ^Workspace_Graph_Env,
	src_abs_path: string,
	src_rel_path: string,
	raw_spec: string,
	is_dynamic: bool,
	is_type_only: bool,
	file_id_by_abs: map[string]i64,
) -> (dst_file_id: i64, target_kind: Target_Kind) {
	if is_dynamic {
		return 0, .Dynamic
	}
	if len(raw_spec) == 0 {
		return 0, .Unresolved
	}
	if _is_virtual_or_url(raw_spec) {
		return 0, .Virtual
	}
	if _is_node_builtin(raw_spec) {
		return 0, .Node_Builtin
	}

	pi := _owning_pkg_index(env, src_rel_path)
	pkg := &env.pkgs[pi]
	res_inst := &env.resolvers[pi]

	// SvelteKit `$lib` / `$lib/*`
	if _is_sveltekit_lib(raw_spec) {
		clean := _strip_spec_query(raw_spec)
		sub := clean[len("$lib/"):] if _str_has_prefix(clean, "$lib/") else ""
		lib_base, lerr := arena.alloc_concat(scratch, pkg.dir, "/src/lib")
		if lerr == nil {
			cand := lib_base if len(sub) == 0 else resolver.join_path(scratch, lib_base, sub)
			if fid, ok := _probe_file_id_with_exts(scratch, cand, is_type_only, file_id_by_abs); ok {
				return fid, .Workspace_File
			}
		}
		rm := resolver.resolve_module(res_inst, src_abs_path, clean, .ESM_Import)
		if resolver.resolved_is_found(rm) {
			if fid, ok := _resolve_found_file_id(scratch, rm.resolved_path, clean, is_type_only, file_id_by_abs); ok {
				return fid, .Workspace_File
			}
			return 0, .Asset
		}
		return 0, .Unresolved
	}

	clean_spec := _strip_spec_query(raw_spec)
	if len(clean_spec) == 0 {
		return 0, .Virtual
	}

	// `#imports` package subpath imports
	if clean_spec[0] == '#' {
		rm := resolver.resolve_module(res_inst, src_abs_path, clean_spec, .ESM_Import)
		if resolver.resolved_is_found(rm) {
			if fid, ok := _resolve_found_file_id(scratch, rm.resolved_path, clean_spec, is_type_only, file_id_by_abs); ok {
				return fid, .Workspace_File
			}
			return 0, .Asset
		}
		for rule in pkg.subpath_imports {
			if matched, ok := _match_star(scratch, rule.pattern, clean_spec); ok {
				for tgt in rule.targets {
					mapped := _subst_star(scratch, tgt, matched)
					cand := resolver.join_path(scratch, pkg.dir, mapped)
					if fid, found := _probe_file_id_with_exts(scratch, cand, is_type_only, file_id_by_abs); found {
						return fid, .Workspace_File
					}
					if os.exists(cand) && !os.is_directory(cand) {
						return 0, .Asset
					}
				}
			}
		}
		return 0, .Unresolved
	}

	// Relative or root-anchored path (`./`, `../`, `/`)
	if _is_relative_spec(clean_spec) {
		if clean_spec[0] == '/' {
			cand := resolver.join_path(scratch, pkg.dir, clean_spec[1:])
			if fid, ok := _probe_file_id_with_exts(scratch, cand, is_type_only, file_id_by_abs); ok {
				return fid, .Workspace_File
			}
			if os.exists(cand) && !os.is_directory(cand) {
				return 0, .Asset
			}
			if pub_c, perr := arena.alloc_concat(scratch, pkg.dir, "/public", clean_spec); perr == nil && os.exists(pub_c) {
				return 0, .Asset
			}
			if sta_c, serr := arena.alloc_concat(scratch, pkg.dir, "/static", clean_spec); serr == nil && os.exists(sta_c) {
				return 0, .Asset
			}
			return 0, .Unresolved
		}

		rm := resolver.resolve_module(res_inst, src_abs_path, clean_spec, .ESM_Import)
		if resolver.resolved_is_found(rm) && len(rm.resolved_path) > 0 {
			if fid, ok := _resolve_found_file_id(scratch, rm.resolved_path, clean_spec, is_type_only, file_id_by_abs); ok {
				return fid, .Workspace_File
			}
			return 0, .Asset
		}
		dir := resolver.dirname(src_abs_path)
		cand := resolver.join_path(scratch, dir, clean_spec)
		if fid, ok := _probe_file_id_with_exts(scratch, cand, is_type_only, file_id_by_abs); ok {
			return fid, .Workspace_File
		}
		if os.exists(cand) && !os.is_directory(cand) {
			return 0, .Asset
		}
		return 0, .Unresolved
	}

	// `tsconfig.json` `paths` alias check (MUST run before bare npm package classification!)
	// Catch-all `"*"` rules (e.g. `"*": ["types/*"]`) resolve local files if present, then fall
	// through to `baseUrl` / workspace / `.External_Pkg` instead of marking npm packages `.Unresolved`!
	if matched_any, matched_specific := _classify_tsconfig_path_match(pkg.tsconfig_paths, clean_spec); matched_any {
		rm := resolver.resolve_module(res_inst, src_abs_path, clean_spec, .ESM_Import)
		if resolver.resolved_is_found(rm) && len(rm.resolved_path) > 0 {
			if fid, ok := _resolve_found_file_id(scratch, rm.resolved_path, clean_spec, is_type_only, file_id_by_abs); ok {
				return fid, .Workspace_File
			}
			return 0, .Asset
		}
		base := pkg.tsconfig_base_dir if len(pkg.tsconfig_base_dir) > 0 else pkg.dir
		// Probe specific rules first, then catch-all `"*"` rules.
		for pass in 0 ..< 2 {
			want_catchall := pass == 1
			for rule in pkg.tsconfig_paths {
				is_catchall := rule.pattern == "*"
				if is_catchall != want_catchall {
					continue
				}
				if matched, ok := _match_star(scratch, rule.pattern, clean_spec); ok {
					for tgt in rule.targets {
						mapped := _subst_star(scratch, tgt, matched)
						cand := resolver.join_path(scratch, base, mapped)
						if fid, found := _probe_file_id_with_exts(scratch, cand, is_type_only, file_id_by_abs); found {
							return fid, .Workspace_File
						}
						if os.exists(cand) && !os.is_directory(cand) {
							return 0, .Asset
						}
					}
				}
			}
		}
		if matched_specific {
			return 0, .Unresolved
		}
	}

	// `tsconfig.json` `baseUrl` implicit relative lookup
	if pkg.has_tsconfig_base_url && len(pkg.tsconfig_base_dir) > 0 {
		bu_cand := resolver.join_path(scratch, pkg.tsconfig_base_dir, clean_spec)
		if fid, ok := _probe_file_id_with_exts(scratch, bu_cand, is_type_only, file_id_by_abs); ok {
			return fid, .Workspace_File
		}
		if os.exists(bu_cand) && !os.is_directory(bu_cand) {
			return 0, .Asset
		}
	}

	// Bare specifier: check self/workspace monorepo package first, else classify cleanly as `.External_Pkg`!
	if bare_pkg, is_bare := _extract_bare_pkg_name(clean_spec); is_bare {
		if len(pkg.name) > 0 && bare_pkg == pkg.name {
			if fid, ok := _resolve_ws_pkg_target(scratch, res_inst, src_abs_path, pkg, clean_spec, bare_pkg, is_type_only, file_id_by_abs); ok {
				return fid, .Workspace_File
			}
		}
		if ws_idx, is_ws := env.ws_by_name[bare_pkg]; is_ws {
			target_ws := &env.pkgs[ws_idx]
			if fid, ok := _resolve_ws_pkg_target(scratch, res_inst, src_abs_path, target_ws, clean_spec, bare_pkg, is_type_only, file_id_by_abs); ok {
				return fid, .Workspace_File
			}
		}
		return 0, .External_Pkg
	}

	return 0, .Unresolved
}

// Expands a Vite `import.meta.glob(...)` edge (positive patterns minus `!`-negated patterns)
// against all indexed files `(rel_path -> file_id)`.
@(private = "package")
_expand_glob_edge_targets :: proc(
	scratch: ^arena.Arena,
	env: ^Workspace_Graph_Env,
	src_abs_path: string,
	src_rel_path: string,
	positives: []string,
	negatives: []string,
	all_files: []_DB_File_Path_Entry,
	out_dst_ids: ^[dynamic]i64,
) {
	if len(positives) == 0 {
		return
	}
	pi := _owning_pkg_index(env, src_rel_path)
	pkg_dir := env.pkgs[pi].dir
	src_dir := resolver.dirname(src_abs_path)

	seen := make(map[i64]struct{}, 16, arena.allocator(scratch))
	for &f in all_files {
		matched_pos := false
		for pos in positives {
			pat_abs := _resolve_glob_abs(scratch, src_dir, pkg_dir, pos)
			if len(pat_abs) > 0 && workspace.glob_match(pat_abs, f.abs_path) {
				matched_pos = true
				break
			}
		}
		if !matched_pos {
			continue
		}
		excluded := false
		for neg in negatives {
			pat_abs := _resolve_glob_abs(scratch, src_dir, pkg_dir, neg)
			if len(pat_abs) > 0 && workspace.glob_match(pat_abs, f.abs_path) {
				excluded = true
				break
			}
		}
		if !excluded && (f.id not_in seen) {
			seen[f.id] = {}
			_, _ = append(out_dst_ids, f.id)
		}
	}
}

@(private = "package")
_DB_File_Path_Entry :: struct {
	id:       i64,
	rel_path: string,
	abs_path: string,
}

@(private = "file", require_results)
_resolve_glob_abs :: proc(scratch: ^arena.Arena, src_dir, pkg_dir, pat: string) -> string {
	if len(pat) == 0 {
		return ""
	}
	if pat[0] == '/' {
		rest := pat
		for len(rest) > 0 && rest[0] == '/' {
			rest = rest[1:]
		}
		return resolver.join_path(scratch, pkg_dir, rest)
	}
	return resolver.join_path(scratch, src_dir, pat)
}

@(private = "package", require_results)
_classify_file_test :: proc "contextless" (rel_path: string, test_patterns: []string) -> bool {
	for pat in test_patterns {
		if workspace.glob_match(pat, rel_path) {
			return true
		}
	}
	return false
}

@(private = "package", require_results)
_classify_file_entry :: proc(
	scratch: ^arena.Arena,
	env: ^Workspace_Graph_Env,
	rel_path: string,
	abs_path: string,
	is_test: bool,
	user_entry_globs: []string,
) -> bool {
	if is_test {
		return true
	}
	for pat in user_entry_globs {
		if workspace.glob_match(pat, rel_path) {
			return true
		}
	}

	pi := _owning_pkg_index(env, rel_path)
	pkg := &env.pkgs[pi]
	pkg_rel := rel_path
	if len(pkg.rel_dir) > 0 && len(rel_path) > len(pkg.rel_dir) + 1 && _str_has_prefix(rel_path, pkg.rel_dir) {
		pkg_rel = rel_path[len(pkg.rel_dir) + 1:]
	}

	// Check `package.json` entry specifiers (`main`, `module`, `types`, `bin`, `exports`).
	for spec in pkg.entry_specs {
		clean := _strip_spec_query(spec)
		if _str_has_prefix(clean, "./") {
			clean = clean[2:]
		}
		if len(clean) == 0 {
			continue
		}
		if _str_has_star(clean) {
			if workspace.glob_match(clean, pkg_rel) {
				return true
			}
		} else {
			cand := resolver.join_path(scratch, pkg.dir, clean)
			if cand == abs_path {
				return true
			}
			// Handle TS `.js` -> `.ts`/`.tsx` mapping in package.json main/exports.
			if _str_has_suffix(cand, ".js") {
				stem := cand[:len(cand) - 3]
				for ext in ([?]string{".ts", ".tsx", ".d.ts", ".jsx"}) {
					if p, err := arena.alloc_concat(scratch, stem, ext); err == nil && p == abs_path {
						return true
					}
				}
			}
		}
	}

	// Config files at package root (`*.config.{js,mjs,cjs,ts,mts,cts}`).
	has_slash := false
	for i in 0 ..< len(pkg_rel) {
		if pkg_rel[i] == '/' {
			has_slash = true
			break
		}
	}
	if !has_slash && workspace.glob_match("*.config.{js,mjs,cjs,ts,mts,cts}", pkg_rel) {
		return true
	}

	// SvelteKit routes & hooks.
	if workspace.glob_match("src/routes/**/+*.{js,mjs,ts,mts,svelte}", pkg_rel) ||
	   workspace.glob_match("src/routes/+*.{js,mjs,ts,mts,svelte}", pkg_rel) ||
	   workspace.glob_match("src/hooks.{js,mjs,ts,mts}", pkg_rel) ||
	   workspace.glob_match("src/hooks.{client,server,universal}.{js,mjs,ts,mts}", pkg_rel) {
		return true
	}

	// Astro pages & middleware.
	if workspace.glob_match("src/pages/**/*.{astro,ts,js,mjs,mts,md,mdx}", pkg_rel) ||
	   workspace.glob_match("src/pages/*.{astro,ts,js,mjs,mts,md,mdx}", pkg_rel) ||
	   workspace.glob_match("src/middleware.{ts,js,mjs,mts}", pkg_rel) {
		return true
	}

	// Default root entries (`index.*`, `src/index.*`, `src/main.*`, `index.html`).
	if len(user_entry_globs) == 0 {
		if workspace.glob_match("index.{js,mjs,cjs,jsx,ts,mts,cts,tsx,html}", pkg_rel) ||
		   workspace.glob_match("src/index.{js,mjs,cjs,jsx,ts,mts,cts,tsx}", pkg_rel) ||
		   workspace.glob_match("src/main.{js,mjs,cjs,jsx,ts,mts,cts,tsx}", pkg_rel) {
			return true
		}
	}

	return false
}

// =============================================================================
// Canonical Barrel Export Resolution & Cross-File Ref Linking (B5, B6, B7)
// =============================================================================

@(private = "file")
_Export_Sym_Entry :: struct {
	sym_id:           i64,
	canonical_sym_id: i64,
	export_name:      string,
	ns:               Target_Namespace,
	is_reexport:      bool,
	is_export_alias:  bool,
}

@(private = "file")
_Reexport_Edge_Entry :: struct {
	edge_id:       i64,
	dst_file_id:   i64,
	kind:          string, // "reexport_named", "reexport_all", "reexport_ns"
	imported_name: string,
	exported_name: string,
	is_type_only:  bool,
}

@(private = "file")
_Barrel_Visit_Key :: struct {
	file_id: i64,
	name:    string,
	ns:      Target_Namespace,
}

@(private = "file")
_Barrel_Table :: struct {
	exports_by_file:  map[i64][dynamic]_Export_Sym_Entry,
	reexports_by_file: map[i64][dynamic]_Reexport_Edge_Entry,
	ambiguous_count:  i64,
}

@(private = "file", require_results)
_ns_compatible :: #force_inline proc "contextless" (sym_ns, want_ns: Target_Namespace) -> bool {
	if want_ns == .Any || sym_ns == .Any {
		return true
	}
	return sym_ns == want_ns
}

// Resolves `(file_id, export_name, want_ns)` across arbitrary barrel chains to its canonical
// `symbols.id`, enforcing ECMAScript/TS semantics:
// - Local export overrides `export *`
// - `export *` skips `"default"`
// - Ambiguous multi-star collisions stay unresolved (return `0, true`) and increment `ambiguous_count`
// - Circular barrels (`a <-> b`) terminate cleanly via `visited` + `MAX_REEXPORT_DEPTH = 32`
// - Dual namespace `(value vs type)` separates TS declaration merges (`interface User` + `const User`).
@(private = "file", require_results)
_resolve_canonical_export :: proc(
	tbl: ^_Barrel_Table,
	file_id: i64,
	export_name: string,
	want_ns: Target_Namespace,
	depth: int,
	visited: ^map[_Barrel_Visit_Key]struct{},
) -> (sym_id: i64, ambiguous: bool) {
	if file_id <= 0 || len(export_name) == 0 || depth > MAX_REEXPORT_DEPTH {
		return 0, false
	}
	key := _Barrel_Visit_Key{file_id = file_id, name = export_name, ns = want_ns}
	if key in visited^ {
		return 0, false
	}
	visited^[key] = {}

	// 1. Local non-reexport export in `file_id` overrides `export *`.
	if syms, has_s := tbl.exports_by_file[file_id]; has_s {
		for s in syms {
			if !s.is_reexport && s.export_name == export_name && _ns_compatible(s.ns, want_ns) {
				if s.is_export_alias && s.canonical_sym_id > 0 {
					return s.canonical_sym_id, false
				}
				return s.sym_id, false
			}
		}
	}

	// 2. Explicit named re-export `export { orig as export_name } from dst` or `export * as export_name from dst`.
	if edges, has_e := tbl.reexports_by_file[file_id]; has_e {
		for e in edges {
			if e.kind == "reexport_named" && e.exported_name == export_name {
				if want_ns == .Value && e.is_type_only {
					continue
				}
				if e.dst_file_id > 0 {
					cid, amb := _resolve_canonical_export(tbl, e.dst_file_id, e.imported_name, want_ns, depth + 1, visited)
					if cid > 0 || amb {
						return cid, amb
					}
				}
			} else if e.kind == "reexport_ns" && e.exported_name == export_name {
				// Return the namespace re-export symbol itself (if present).
				if syms, has_s := tbl.exports_by_file[file_id]; has_s {
					for s in syms {
						if s.is_reexport && s.export_name == export_name {
							return s.sym_id, false
						}
					}
				}
			}
		}

		// 3. `export * from dst` — per ECMAScript, skips `"default"`!
		if export_name != "default" {
			found_id := i64(0)
			for e in edges {
				if e.kind != "reexport_all" || e.dst_file_id <= 0 {
					continue
				}
				if want_ns == .Value && e.is_type_only {
					continue
				}
				cid, amb := _resolve_canonical_export(tbl, e.dst_file_id, export_name, want_ns, depth + 1, visited)
				if amb {
					return 0, true
				}
				if cid > 0 {
					if found_id == 0 {
						found_id = cid
					} else if found_id != cid {
						// Ambiguous multi-star collision!
						return 0, true
					}
				}
			}
			if found_id > 0 {
				return found_id, false
			}
		}
	}

	return 0, false
}

// Re-links `symbols.canonical_symbol_id` and cross-file `refs.dst_symbol_id` for all files
// in `target_file_ids` (or ALL files if `link_all == true`) inside the active SQLite transaction.
// When `!link_all`, uses indexed per-file lookups (`idx_symbols_file_id` and `idx_refs_src_file`)
// to avoid full-table scans on 10k-file repos.
// When `recount_global_ambiguous` is true and `!link_all`, recomputes the exact global count
// of ambiguous multi-star collisions across unresolved reexports/refs so resolved conflicts
// clear back to 0 cleanly.
@(private = "package", require_results)
_relink_canonical_and_refs :: proc(
	db: ^sqlite.DB,
	scratch: ^arena.Arena,
	target_file_ids: map[i64]struct{},
	link_all: bool,
	recount_global_ambiguous: bool = false,
) -> (ambiguous_reexports: i64, ok: bool) {
	tmp := arena.temp_begin(scratch)
	defer arena.temp_end(tmp)
	alloc := arena.allocator(scratch)

	tbl := _Barrel_Table{
		exports_by_file   = make(map[i64][dynamic]_Export_Sym_Entry, 64, alloc),
		reexports_by_file = make(map[i64][dynamic]_Reexport_Edge_Entry, 32, alloc),
	}

	// Load all exported symbols into RAM table.
	{
		stmt, _, rc := sqlite.prepare(db, "SELECT id, file_id, export_name, ns, kind, COALESCE(canonical_symbol_id, 0) FROM symbols WHERE export_name IS NOT NULL;")
		if rc != .OK {
			return 0, false
		}
		defer _ = sqlite.finalize(&stmt)

		for sqlite.step(&stmt) == .ROW {
			sid := sqlite.column_int64(&stmt, 0)
			fid := sqlite.column_int64(&stmt, 1)
			ename := _clone_arena_str(scratch, sqlite.column_text(&stmt, 2))
			ns := parse_target_ns(sqlite.column_text(&stmt, 3))
			kind_str := sqlite.column_text(&stmt, 4)
			is_reexp := kind_str == "reexport"
			is_alias := kind_str == "export_alias"
			cid := sqlite.column_int64(&stmt, 5)

			_, list_ptr, inserted, _ := map_entry(&tbl.exports_by_file, fid)
			if list_ptr != nil {
				if inserted {
					list_ptr^ = make([dynamic]_Export_Sym_Entry, 0, 8, alloc)
				}
				_, _ = append(list_ptr, _Export_Sym_Entry{
					sym_id           = sid,
					canonical_sym_id = cid,
					export_name      = ename,
					ns               = ns,
					is_reexport      = is_reexp,
					is_export_alias  = is_alias,
				})
			}
		}
	}

	// Load all re-export edges into RAM table.
	{
		stmt, _, rc := sqlite.prepare(db, "SELECT id, src_file_id, dst_file_id, kind, imported_name, exported_name, is_type_only FROM edges WHERE kind IN ('reexport_named','reexport_all','reexport_ns') AND dst_file_id IS NOT NULL;")
		if rc != .OK {
			return 0, false
		}
		defer _ = sqlite.finalize(&stmt)

		for sqlite.step(&stmt) == .ROW {
			eid := sqlite.column_int64(&stmt, 0)
			sfid := sqlite.column_int64(&stmt, 1)
			dfid := sqlite.column_int64(&stmt, 2)
			kind := _clone_arena_str(scratch, sqlite.column_text(&stmt, 3))
			iname := _clone_arena_str(scratch, sqlite.column_text(&stmt, 4))
			ename := _clone_arena_str(scratch, sqlite.column_text(&stmt, 5))
			is_t := sqlite.column_int64(&stmt, 6) != 0

			_, list_ptr, inserted, _ := map_entry(&tbl.reexports_by_file, sfid)
			if list_ptr != nil {
				if inserted {
					list_ptr^ = make([dynamic]_Reexport_Edge_Entry, 0, 4, alloc)
				}
				_, _ = append(list_ptr, _Reexport_Edge_Entry{
					edge_id       = eid,
					dst_file_id   = dfid,
					kind          = kind,
					imported_name = iname,
					exported_name = ename,
					is_type_only  = is_t,
				})
			}
		}
	}

	// 1. Update `symbols.canonical_symbol_id` for re-export symbols in scope.
	{
		Reexp_Sym_Row :: struct {
			sym_id:      i64,
			file_id:     i64,
			export_name: string,
			ns:          Target_Namespace,
		}
		reexp_rows := make([dynamic]Reexp_Sym_Row, 0, 32, alloc)
		if link_all {
			q_stmt, _, q_rc := sqlite.prepare(db, "SELECT id, file_id, export_name, ns FROM symbols WHERE kind = 'reexport' AND export_name IS NOT NULL;")
			if q_rc != .OK {
				return 0, false
			}
			for sqlite.step(&q_stmt) == .ROW {
				_, _ = append(&reexp_rows, Reexp_Sym_Row{
					sym_id      = sqlite.column_int64(&q_stmt, 0),
					file_id     = sqlite.column_int64(&q_stmt, 1),
					export_name = _clone_arena_str(scratch, sqlite.column_text(&q_stmt, 2)),
					ns          = parse_target_ns(sqlite.column_text(&q_stmt, 3)),
				})
			}
			_ = sqlite.finalize(&q_stmt)
		} else {
			q_stmt, _, q_rc := sqlite.prepare(db, "SELECT id, file_id, export_name, ns FROM symbols WHERE file_id = ? AND kind = 'reexport' AND export_name IS NOT NULL;")
			if q_rc != .OK {
				return 0, false
			}
			for fid in target_file_ids {
				_ = sqlite.reset(&q_stmt)
				_ = sqlite.bind_int64(&q_stmt, 1, fid)
				for sqlite.step(&q_stmt) == .ROW {
					_, _ = append(&reexp_rows, Reexp_Sym_Row{
						sym_id      = sqlite.column_int64(&q_stmt, 0),
						file_id     = sqlite.column_int64(&q_stmt, 1),
						export_name = _clone_arena_str(scratch, sqlite.column_text(&q_stmt, 2)),
						ns          = parse_target_ns(sqlite.column_text(&q_stmt, 3)),
					})
				}
			}
			_ = sqlite.finalize(&q_stmt)
		}

		upd_stmt, _, u_rc := sqlite.prepare(db, "UPDATE symbols SET canonical_symbol_id = ? WHERE id = ?;")
		if u_rc != .OK {
			return 0, false
		}
		defer _ = sqlite.finalize(&upd_stmt)

		visited := make(map[_Barrel_Visit_Key]struct{}, 16, alloc)
		for row in reexp_rows {
			clear(&visited)
			cid, amb := _resolve_canonical_export(&tbl, row.file_id, row.export_name, row.ns, 0, &visited)
			if amb {
				tbl.ambiguous_count += 1
			}
			_ = sqlite.reset(&upd_stmt)
			if cid > 0 && cid != row.sym_id {
				_ = sqlite.bind_int64(&upd_stmt, 1, cid)
			} else {
				_ = sqlite.bind_null(&upd_stmt, 1)
			}
			_ = sqlite.bind_int64(&upd_stmt, 2, row.sym_id)
			_ = sqlite.step(&upd_stmt)
		}
	}

	// 2. Re-link cross-file `refs.dst_symbol_id` using `(edge_id, target_name, target_ns)`.
	{
		Ref_Link_Row :: struct {
			ref_id:      i64,
			src_file_id: i64,
			dst_file_id: i64,
			target_name: string,
			target_ns:   Target_Namespace,
		}
		ref_rows := make([dynamic]Ref_Link_Row, 0, 128, alloc)
		if link_all {
			q_stmt, _, q_rc := sqlite.prepare(
				db,
				"SELECT r.id, r.src_file_id, COALESCE(e.dst_file_id, 0), r.target_name, r.target_ns FROM refs r JOIN edges e ON e.id = r.edge_id WHERE r.edge_id IS NOT NULL;",
			)
			if q_rc != .OK {
				return 0, false
			}
			for sqlite.step(&q_stmt) == .ROW {
				_, _ = append(&ref_rows, Ref_Link_Row{
					ref_id      = sqlite.column_int64(&q_stmt, 0),
					src_file_id = sqlite.column_int64(&q_stmt, 1),
					dst_file_id = sqlite.column_int64(&q_stmt, 2),
					target_name = _clone_arena_str(scratch, sqlite.column_text(&q_stmt, 3)),
					target_ns   = parse_target_ns(sqlite.column_text(&q_stmt, 4)),
				})
			}
			_ = sqlite.finalize(&q_stmt)
		} else {
			q_stmt, _, q_rc := sqlite.prepare(
				db,
				"SELECT r.id, r.src_file_id, COALESCE(e.dst_file_id, 0), r.target_name, r.target_ns FROM refs r JOIN edges e ON e.id = r.edge_id WHERE r.src_file_id = ? AND r.edge_id IS NOT NULL;",
			)
			if q_rc != .OK {
				return 0, false
			}
			for fid in target_file_ids {
				_ = sqlite.reset(&q_stmt)
				_ = sqlite.bind_int64(&q_stmt, 1, fid)
				for sqlite.step(&q_stmt) == .ROW {
					_, _ = append(&ref_rows, Ref_Link_Row{
						ref_id      = sqlite.column_int64(&q_stmt, 0),
						src_file_id = sqlite.column_int64(&q_stmt, 1),
						dst_file_id = sqlite.column_int64(&q_stmt, 2),
						target_name = _clone_arena_str(scratch, sqlite.column_text(&q_stmt, 3)),
						target_ns   = parse_target_ns(sqlite.column_text(&q_stmt, 4)),
					})
				}
			}
			_ = sqlite.finalize(&q_stmt)
		}

		upd_stmt, _, u_rc := sqlite.prepare(db, "UPDATE refs SET dst_symbol_id = ? WHERE id = ?;")
		if u_rc != .OK {
			return 0, false
		}
		defer _ = sqlite.finalize(&upd_stmt)

		visited := make(map[_Barrel_Visit_Key]struct{}, 16, alloc)
		for row in ref_rows {
			cid := i64(0)
			if row.dst_file_id > 0 && len(row.target_name) > 0 {
				clear(&visited)
				amb: bool
				cid, amb = _resolve_canonical_export(&tbl, row.dst_file_id, row.target_name, row.target_ns, 0, &visited)
				if amb {
					tbl.ambiguous_count += 1
				}
				// Fallback: if value/type query didn't find exact namespace match, try `.Any` (e.g. `import { Foo }` referencing a type/class).
				if cid == 0 && !amb && row.target_ns != .Any {
					clear(&visited)
					cid, _ = _resolve_canonical_export(&tbl, row.dst_file_id, row.target_name, .Any, 0, &visited)
				}
			}
			_ = sqlite.reset(&upd_stmt)
			if cid > 0 {
				_ = sqlite.bind_int64(&upd_stmt, 1, cid)
			} else {
				_ = sqlite.bind_null(&upd_stmt, 1)
			}
			_ = sqlite.bind_int64(&upd_stmt, 2, row.ref_id)
			_ = sqlite.step(&upd_stmt)
		}
	}

	if !link_all && recount_global_ambiguous {
		return _count_global_ambiguous_reexports(&tbl, db, scratch), true
	}

	return tbl.ambiguous_count, true
}

// Recomputes exact global ambiguous multi-star re-export count across only unresolved
// re-export symbols and unresolved cross-file refs so resolved conflicts clear cleanly.
@(private = "file", require_results)
_count_global_ambiguous_reexports :: proc(
	tbl: ^_Barrel_Table,
	db: ^sqlite.DB,
	scratch: ^arena.Arena,
) -> i64 {
	alloc := arena.allocator(scratch)
	visited := make(map[_Barrel_Visit_Key]struct{}, 16, alloc)
	total := i64(0)

	{
		stmt, _, rc := sqlite.prepare(
			db,
			"SELECT file_id, export_name, ns FROM symbols WHERE kind = 'reexport' AND export_name IS NOT NULL AND canonical_symbol_id IS NULL;",
		)
		if rc == .OK {
			defer _ = sqlite.finalize(&stmt)
			for sqlite.step(&stmt) == .ROW {
				fid := sqlite.column_int64(&stmt, 0)
				ename := sqlite.column_text(&stmt, 1)
				ns := parse_target_ns(sqlite.column_text(&stmt, 2))
				clear(&visited)
				if _, amb := _resolve_canonical_export(tbl, fid, ename, ns, 0, &visited); amb {
					total += 1
				}
			}
		}
	}

	{
		stmt, _, rc := sqlite.prepare(
			db,
			"SELECT e.dst_file_id, r.target_name, r.target_ns FROM refs r JOIN edges e ON e.id = r.edge_id WHERE r.edge_id IS NOT NULL AND r.dst_symbol_id IS NULL AND e.dst_file_id IS NOT NULL;",
		)
		if rc == .OK {
			defer _ = sqlite.finalize(&stmt)
			for sqlite.step(&stmt) == .ROW {
				dfid := sqlite.column_int64(&stmt, 0)
				tname := sqlite.column_text(&stmt, 1)
				tns := parse_target_ns(sqlite.column_text(&stmt, 2))
				if len(tname) == 0 {
					continue
				}
				clear(&visited)
				if _, amb := _resolve_canonical_export(tbl, dfid, tname, tns, 0, &visited); amb {
					total += 1
				}
			}
		}
	}

	return total
}

// =============================================================================
// Internal Path Probing & Wildcard Helpers
// =============================================================================

@(private = "file", require_results)
_resolve_found_file_id :: proc(
	scratch: ^arena.Arena,
	resolved_path: string,
	clean_spec: string,
	is_type_only: bool,
	file_id_by_abs: map[string]i64,
) -> (i64, bool) {
	// For runtime (non-`import type`) imports, prevent sibling `.d.mts`/`.d.cts`/`.d.ts`
	// type declarations from shadowing existing runtime `.mjs`/`.cjs`/`.js`/`.ts` files!
	if !is_type_only {
		if _str_has_suffix(resolved_path, ".d.mts") {
			stem := resolved_path[:len(resolved_path) - 6]
			exts := [2]string{".mjs", ".mts"} if _str_has_suffix(clean_spec, ".mjs") else [2]string{".mts", ".mjs"}
			for ext in exts {
				if p, err := arena.alloc_concat(scratch, stem, ext); err == nil {
					if fid, ok := file_id_by_abs[p]; ok {
						return fid, true
					}
				}
			}
		} else if _str_has_suffix(resolved_path, ".d.cts") {
			stem := resolved_path[:len(resolved_path) - 6]
			exts := [2]string{".cjs", ".cts"} if _str_has_suffix(clean_spec, ".cjs") else [2]string{".cts", ".cjs"}
			for ext in exts {
				if p, err := arena.alloc_concat(scratch, stem, ext); err == nil {
					if fid, ok := file_id_by_abs[p]; ok {
						return fid, true
					}
				}
			}
		} else if _str_has_suffix(resolved_path, ".d.ts") {
			stem := resolved_path[:len(resolved_path) - 5]
			for ext in ([?]string{".ts", ".tsx", ".js", ".jsx"}) {
				if p, err := arena.alloc_concat(scratch, stem, ext); err == nil {
					if fid, ok := file_id_by_abs[p]; ok {
						return fid, true
					}
				}
			}
		}
	}
	if fid, ok := file_id_by_abs[resolved_path]; ok {
		return fid, true
	}
	return 0, false
}

@(private = "file", require_results)
_probe_file_id_with_exts :: proc(
	scratch: ^arena.Arena,
	cand: string,
	is_type_only: bool,
	file_id_by_abs: map[string]i64,
) -> (i64, bool) {
	// TS ESM `.js` -> `.ts`/`.tsx`/`.jsx`/`.d.ts`, `.mjs` -> `.mjs`/`.mts`/`.d.mts`, `.cjs` -> `.cjs`/`.cts`/`.d.cts`.
	// For runtime (non-`import type`) imports, prioritize runtime files over sibling `.d.*` declarations;
	// for `import type`, prefer declaration/TS files first.
	if _str_has_suffix(cand, ".js") {
		stem := cand[:len(cand) - 3]
		if is_type_only {
			for ext in ([?]string{".ts", ".tsx", ".d.ts", ".js", ".jsx"}) {
				if p, err := arena.alloc_concat(scratch, stem, ext); err == nil {
					if fid, ok := file_id_by_abs[p]; ok {
						return fid, true
					}
				}
			}
		} else {
			for ext in ([?]string{".ts", ".tsx", ".js", ".jsx", ".d.ts"}) {
				if p, err := arena.alloc_concat(scratch, stem, ext); err == nil {
					if fid, ok := file_id_by_abs[p]; ok {
						return fid, true
					}
				}
			}
		}
	} else if _str_has_suffix(cand, ".mjs") {
		stem := cand[:len(cand) - 4]
		if is_type_only {
			for ext in ([?]string{".mts", ".d.mts", ".mjs"}) {
				if p, err := arena.alloc_concat(scratch, stem, ext); err == nil {
					if fid, ok := file_id_by_abs[p]; ok {
						return fid, true
					}
				}
			}
		} else {
			for ext in ([?]string{".mjs", ".mts", ".d.mts"}) {
				if p, err := arena.alloc_concat(scratch, stem, ext); err == nil {
					if fid, ok := file_id_by_abs[p]; ok {
						return fid, true
					}
				}
			}
		}
	} else if _str_has_suffix(cand, ".cjs") {
		stem := cand[:len(cand) - 4]
		if is_type_only {
			for ext in ([?]string{".cts", ".d.cts", ".cjs"}) {
				if p, err := arena.alloc_concat(scratch, stem, ext); err == nil {
					if fid, ok := file_id_by_abs[p]; ok {
						return fid, true
					}
				}
			}
		} else {
			for ext in ([?]string{".cjs", ".cts", ".d.cts"}) {
				if p, err := arena.alloc_concat(scratch, stem, ext); err == nil {
					if fid, ok := file_id_by_abs[p]; ok {
						return fid, true
					}
				}
			}
		}
	}

	if fid, ok := file_id_by_abs[cand]; ok {
		return fid, true
	}

	EXTS :: [?]string{
		".ts", ".tsx", ".mts", ".cts",
		".js", ".jsx", ".mjs", ".cjs",
		".svelte", ".astro", ".css", ".d.ts", ".d.mts", ".d.cts", ".json", ".md",
	}
	for ext in EXTS {
		if p, err := arena.alloc_concat(scratch, cand, ext); err == nil {
			if fid, ok := file_id_by_abs[p]; ok {
				return fid, true
			}
		}
	}
	for ext in EXTS {
		if p, err := arena.alloc_concat(scratch, cand, "/index", ext); err == nil {
			if fid, ok := file_id_by_abs[p]; ok {
				return fid, true
			}
		}
	}
	return 0, false
}

@(private = "file", require_results)
_resolve_ws_pkg_target :: proc(
	scratch: ^arena.Arena,
	res_inst: ^resolver.Resolver,
	src_abs: string,
	target_ws: ^Workspace_Pkg_Info,
	spec: string,
	bare_pkg: string,
	is_type_only: bool,
	file_id_by_abs: map[string]i64,
) -> (i64, bool) {
	subpath_key := "."
	if len(spec) > len(bare_pkg) + 1 && spec[len(bare_pkg)] == '/' {
		if sk, err := arena.alloc_concat(scratch, "./", spec[len(bare_pkg) + 1:]); err == nil {
			subpath_key = sk
		}
	}
	for exp_ent in target_ws.export_entries {
		if exp_ent.subpath == subpath_key {
			for tgt in exp_ent.targets {
				clean := _strip_spec_query(tgt)
				if _str_has_prefix(clean, "./") {
					clean = clean[2:]
				}
				cand := resolver.join_path(scratch, target_ws.dir, clean)
				if fid, ok := _probe_file_id_with_exts(scratch, cand, is_type_only, file_id_by_abs); ok {
					return fid, true
				}
			}
		}
	}
	for exp_ent in target_ws.export_entries {
		if matched, ok := _match_star(scratch, exp_ent.subpath, subpath_key); ok {
			for tgt in exp_ent.targets {
				mapped := _subst_star(scratch, _strip_spec_query(tgt), matched)
				if _str_has_prefix(mapped, "./") {
					mapped = mapped[2:]
				}
				cand := resolver.join_path(scratch, target_ws.dir, mapped)
				if fid, ok2 := _probe_file_id_with_exts(scratch, cand, is_type_only, file_id_by_abs); ok2 {
					return fid, true
				}
			}
		}
	}
	if len(spec) > len(bare_pkg) + 1 && spec[len(bare_pkg)] == '/' {
		sub := spec[len(bare_pkg) + 1:]
		cand := resolver.join_path(scratch, target_ws.dir, sub)
		if fid, ok := _probe_file_id_with_exts(scratch, cand, is_type_only, file_id_by_abs); ok {
			return fid, true
		}
		if src_c, serr := arena.alloc_concat(scratch, target_ws.dir, "/src/", sub); serr == nil {
			if fid, ok := _probe_file_id_with_exts(scratch, src_c, is_type_only, file_id_by_abs); ok {
				return fid, true
			}
		}
	}
	for espec in target_ws.entry_specs {
		clean := _strip_spec_query(espec)
		if _str_has_prefix(clean, "./") {
			clean = clean[2:]
		}
		cand := resolver.join_path(scratch, target_ws.dir, clean)
		if fid, ok := _probe_file_id_with_exts(scratch, cand, is_type_only, file_id_by_abs); ok {
			return fid, true
		}
	}
	for fallback in ([?]string{"src/index", "index"}) {
		cand := resolver.join_path(scratch, target_ws.dir, fallback)
		if fid, ok := _probe_file_id_with_exts(scratch, cand, is_type_only, file_id_by_abs); ok {
			return fid, true
		}
	}
	rm := resolver.resolve_module(res_inst, src_abs, spec, .ESM_Import)
	if resolver.resolved_is_found(rm) {
		if fid, ok := _resolve_found_file_id(scratch, rm.resolved_path, spec, is_type_only, file_id_by_abs); ok {
			return fid, true
		}
	}
	return 0, false
}

@(private = "file", require_results)
_classify_tsconfig_path_match :: proc "contextless" (rules: []resolver.Path_Rule, spec: string) -> (matched_any: bool, matched_specific: bool) {
	for rule in rules {
		pat := rule.pattern
		star := -1
		for i in 0 ..< len(pat) {
			if pat[i] == '*' {
				star = i
				break
			}
		}
		hit := false
		if star < 0 {
			hit = spec == pat
		} else {
			prefix := pat[:star]
			suffix := pat[star + 1:]
			hit = len(spec) >= len(prefix) + len(suffix) && _str_has_prefix(spec, prefix) && _str_has_suffix(spec, suffix)
		}
		if hit {
			matched_any = true
			if pat != "*" {
				matched_specific = true
			}
		}
	}
	return matched_any, matched_specific
}

@(private = "file", require_results)
_match_star :: proc(scratch: ^arena.Arena, pat: string, val: string) -> (string, bool) {
	_ = scratch
	star := -1
	for i in 0 ..< len(pat) {
		if pat[i] == '*' {
			star = i
			break
		}
	}
	if star < 0 {
		return "", val == pat
	}
	prefix := pat[:star]
	suffix := pat[star + 1:]
	if len(val) < len(prefix) + len(suffix) {
		return "", false
	}
	if !_str_has_prefix(val, prefix) || !_str_has_suffix(val, suffix) {
		return "", false
	}
	return val[len(prefix):len(val) - len(suffix)], true
}

@(private = "file", require_results)
_subst_star :: proc(scratch: ^arena.Arena, tpl: string, replacement: string) -> string {
	star := -1
	for i in 0 ..< len(tpl) {
		if tpl[i] == '*' {
			star = i
			break
		}
	}
	if star < 0 {
		return tpl
	}
	res, err := arena.alloc_concat(scratch, tpl[:star], replacement, tpl[star + 1:])
	if err != nil {
		return tpl
	}
	return res
}

@(private = "file", require_results)
_trim_trailing_slash :: proc "contextless" (s: string) -> string {
	end := len(s)
	for end > 0 && s[end - 1] == '/' {
		end -= 1
	}
	return s[:end]
}

@(private = "file", require_results)
_str_has_star :: proc "contextless" (s: string) -> bool {
	for i in 0 ..< len(s) {
		if s[i] == '*' {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_matches_any_ws_glob :: proc "contextless" (globs: []string, rel_dir: string) -> bool {
	matched := false
	for g in globs {
		if len(g) == 0 {
			continue
		}
		if g[0] == '!' {
			if len(g) > 1 && workspace.glob_match(g[1:], rel_dir) {
				matched = false
			}
		} else if workspace.glob_match(g, rel_dir) {
			matched = true
		}
	}
	return matched
}
