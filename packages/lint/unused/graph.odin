#+vet explicit-allocators
package lint_unused

import "core:os"
import "mimir:arena"
import sp "mimir:span"
import "mimir_check:resolver"
import workspace "../../workspace"

@(private = "package")
Unlisted_Dep_Hit :: struct {
	file_idx: int,
	pkg_name: string,
	span:     sp.Span,
}

@(private = "package")
Unresolved_Import_Hit :: struct {
	file_idx:  int,
	specifier: string,
	span:      sp.Span,
}

@(private = "package")
Graph_Output :: struct {
	unlisted_deps:      [dynamic]Unlisted_Dep_Hit,
	unresolved_imports: [dynamic]Unresolved_Import_Hit,
	used_pkgs_per_ws:   []map[string]struct{},
	used_node_per_ws:   []bool,
	glob_edges:         map[int][dynamic]int,
}

// Resolve all import/re-export/CSS/script edges across all workspaces, run reachability BFS
// from entry points, and propagate demand-driven export usage through re-export barrels.
// When `resolve_only` is true, stops after Pass 1 (resolving `imp.target_file` on every file).
@(private = "package")
build_and_propagate_graph :: proc(
	scratch: ^arena.Arena,
	pkgs: []Workspace_Pkg,
	files: []File_Module_Info,
	file_index_by_abs: map[string]int,
	resolve_only: bool = false,
) -> Graph_Output {
	alloc := arena.allocator(scratch)

	out := Graph_Output{
		unlisted_deps      = make([dynamic]Unlisted_Dep_Hit, 0, 16, alloc),
		unresolved_imports = make([dynamic]Unresolved_Import_Hit, 0, 16, alloc),
		used_pkgs_per_ws   = make([]map[string]struct{}, len(pkgs), alloc),
		used_node_per_ws   = make([]bool, len(pkgs), alloc),
		glob_edges         = make(map[int][dynamic]int, 4, alloc),
	}

	// Precompute declared dep sets per workspace + workspace-name lookup for monorepos.
	declared_per_ws := make([]map[string]struct{}, len(pkgs), alloc)
	ws_by_name := make(map[string]int, len(pkgs) + 4, alloc)
	resolvers := make([]resolver.Resolver, len(pkgs), alloc)
	extra_exts := [3]string{".svelte", ".astro", ".css"}

	for &pkg, pi in pkgs {
		out.used_pkgs_per_ws[pi] = make(map[string]struct{}, 16, alloc)
		declared_per_ws[pi] = make(map[string]struct{}, len(pkg.deps) + 4, alloc)
		for dep in pkg.deps {
			declared_per_ws[pi][dep.name] = {}
		}
		if len(pkg.name) > 0 {
			ws_by_name[pkg.name] = pi
		}
		resolver.resolver_init(&resolvers[pi], scratch, resolver.os_fs_hooks(), resolver.Resolve_Options{
			mode                          = .Bundler,
			base_dir                      = pkg.dir,
			paths_base_dir                = pkg.tsconfig_base_dir if len(pkg.tsconfig_base_dir) > 0 else pkg.dir,
			paths                         = pkg.tsconfig_paths,
			extra_source_extensions       = extra_exts[:],
			resolve_json_module           = true,
			allow_importing_ts_extensions = true,
			preserve_symlinks             = true,
		})
	}

	// Pass 1: resolve every import specifier in every file to either a workspace file edge,
	// an on-disk asset, a workspace/npm dependency, or an unresolved/unlisted hit.
	for &f, fi in files {
		pi := f.pkg_idx
		if pi < 0 || pi >= len(pkgs) {
			pi = 0
		}
		pkg := &pkgs[pi]
		res_inst := &resolvers[pi]

		// Vite `import.meta.glob(...)` calls (grouped positive + negated patterns per call).
		if !resolve_only {
			for &gc in f.glob_calls {
				_expand_glob_call(scratch, fi, f.abs_path, pkg.dir, &gc, files, &out.glob_edges)
			}
		}

		for &imp in f.imports {
			imp.target_file = -1

			raw_spec := imp.specifier
			if len(raw_spec) == 0 {
				continue
			}

			// Virtual / framework / URL specifiers (skip cleanly — neither X17005 nor X17008).
			if is_virtual_or_url_specifier(raw_spec) {
				continue
			}

			// SvelteKit `$lib` / `$lib/*` alias -> `<pkg.dir>/src/lib/*`.
			if is_sveltekit_lib_specifier(raw_spec) {
				if tgt, ok := _resolve_sveltekit_lib(scratch, res_inst, f.abs_path, pkg.dir, raw_spec, file_index_by_abs); ok {
					imp.target_file = tgt
				}
				continue
			}

			// Node.js built-in module (`node:fs`, `path`, etc.).
			if is_node_builtin(raw_spec) {
				continue
			}

			clean_spec := strip_specifier_query(raw_spec)
			if len(clean_spec) == 0 {
				continue
			}

			// Package `#imports` subpath import.
			if clean_spec[0] == '#' {
				if tgt, ok := _resolve_subpath_import(scratch, res_inst, f.abs_path, pkg, clean_spec, file_index_by_abs); ok {
					imp.target_file = tgt
				}
				continue
			}

			// Relative import (`./`, `../`, `/`).
			if is_relative_specifier(clean_spec) {
				tgt, resolved_on_disk := _resolve_local_specifier(scratch, res_inst, f.abs_path, pkg.dir, clean_spec, file_index_by_abs)
				if tgt >= 0 {
					imp.target_file = tgt
				} else if !resolved_on_disk {
					_, _ = append(&out.unresolved_imports, Unresolved_Import_Hit{
						file_idx  = fi,
						specifier = raw_spec,
						span      = imp.span,
					})
				}
				continue
			}

			// `tsconfig.json` `paths` alias check (must run before bare npm package check!).
			// In monorepos, child packages without their own `paths` inherit root `tsconfig.json` `paths`.
			if _matches_tsconfig_paths(pkg.tsconfig_paths, clean_spec) {
				tgt, resolved_on_disk := _resolve_tsconfig_alias(scratch, res_inst, f.abs_path, pkg, clean_spec, file_index_by_abs)
				if tgt >= 0 {
					imp.target_file = tgt
				} else if !resolved_on_disk {
					_, _ = append(&out.unresolved_imports, Unresolved_Import_Hit{
						file_idx  = fi,
						specifier = raw_spec,
						span      = imp.span,
					})
				}
				continue
			}
			if pi != 0 && _matches_tsconfig_paths(pkgs[0].tsconfig_paths, clean_spec) {
				tgt, resolved_on_disk := _resolve_tsconfig_alias(scratch, &resolvers[0], f.abs_path, &pkgs[0], clean_spec, file_index_by_abs)
				if tgt >= 0 {
					imp.target_file = tgt
				} else if !resolved_on_disk {
					_, _ = append(&out.unresolved_imports, Unresolved_Import_Hit{
						file_idx  = fi,
						specifier = raw_spec,
						span      = imp.span,
					})
				}
				continue
			}

			// `tsconfig.json` `baseUrl` implicit relative resolution (e.g. `baseUrl: "src"` -> `import "hello/world"`).
			if pkg.has_tsconfig_base_url && len(pkg.tsconfig_base_dir) > 0 {
				bu_cand := resolver.join_path(scratch, pkg.tsconfig_base_dir, clean_spec)
				if tgt, found := _probe_file_with_exts(scratch, bu_cand, file_index_by_abs); found {
					imp.target_file = tgt
					imp.resolved_via_baseurl = true
					continue
				}
				if os.exists(bu_cand) && !os.is_directory(bu_cand) {
					imp.resolved_via_baseurl = true
					continue
				}
			} else if pi != 0 && pkgs[0].has_tsconfig_base_url && len(pkgs[0].tsconfig_base_dir) > 0 {
				bu_cand := resolver.join_path(scratch, pkgs[0].tsconfig_base_dir, clean_spec)
				if tgt, found := _probe_file_with_exts(scratch, bu_cand, file_index_by_abs); found {
					imp.target_file = tgt
					imp.resolved_via_baseurl = true
					continue
				}
				if os.exists(bu_cand) && !os.is_directory(bu_cand) {
					imp.resolved_via_baseurl = true
					continue
				}
			}

			// Bare package specifier (`lodash`, `@scope/pkg/subpath`, or monorepo workspace pkg).
			bare_pkg, is_bare := extract_bare_package_name(clean_spec)
			if !is_bare {
				continue
			}

			// Self-package reference (`import ... from "<own-pkg-name>"`).
			if len(pkg.name) > 0 && bare_pkg == pkg.name {
				if tgt, ok := _resolve_workspace_pkg_import(scratch, res_inst, f.abs_path, pkg, clean_spec, bare_pkg, file_index_by_abs); ok {
					imp.target_file = tgt
				}
				continue
			}

			// Cross-workspace monorepo package reference (`package.json` `"workspaces"` / `pnpm-workspace.yaml`):
			// local workspace packages are never unlisted external npm dependencies.
			if ws_idx, is_ws := ws_by_name[bare_pkg]; is_ws {
				target_ws := &pkgs[ws_idx]
				if tgt, ok := _resolve_workspace_pkg_import(scratch, res_inst, f.abs_path, target_ws, clean_spec, bare_pkg, file_index_by_abs); ok {
					imp.target_file = tgt
				}
				continue
			}

			// Check if declared in owning workspace or root workspace `package.json`.
			is_declared := (bare_pkg in declared_per_ws[pi]) || (bare_pkg in declared_per_ws[0])
			if !is_declared && (pkg.has_pkg_json || pkgs[0].has_pkg_json) {
				_, _ = append(&out.unlisted_deps, Unlisted_Dep_Hit{
					file_idx = fi,
					pkg_name = bare_pkg,
					span     = imp.span,
				})
			}
		}
	}

	if resolve_only {
		return out
	}

	// Resolve implicit custom `jsxImportSource` runtime modules (`<src>/jsx-runtime`, `<src>/jsx-dev-runtime`)
	// when `.jsx`/`.tsx` files exist in a workspace.
	jsx_runtime_files, _ := make([dynamic]int, 0, 2, alloc)
	_collect_jsx_runtime_files(scratch, pkgs, resolvers, ws_by_name, files, file_index_by_abs, &jsx_runtime_files)

	// Pass 2: Reachability BFS starting from all entry-point files (and implicit JSX runtime files).
	queue, _ := make([dynamic]int, 0, len(files), alloc)
	for &f, fi in files {
		if f.is_entry {
			f.is_reachable = true
			_, _ = append(&queue, fi)
		}
	}
	for tgt in jsx_runtime_files {
		if tgt >= 0 && tgt < len(files) && !files[tgt].is_reachable {
			files[tgt].is_reachable = true
			_, _ = append(&queue, tgt)
		}
	}

	head := 0
	for head < len(queue) {
		u := queue[head]
		head += 1

		for &imp in files[u].imports {
			v := imp.target_file
			if v >= 0 && v < len(files) && !files[v].is_reachable {
				files[v].is_reachable = true
				_, _ = append(&queue, v)
			}
		}
		if g_targets, has_g := out.glob_edges[u]; has_g {
			for v in g_targets {
				if v >= 0 && v < len(files) && !files[v].is_reachable {
					files[v].is_reachable = true
					_, _ = append(&queue, v)
				}
			}
		}
	}

	// Pass 2.5: Record external & Node builtin dependency usage from REACHABLE files only
	// (prevents dead unreachable files from falsely marking unused dependencies as used).
	for &f in files {
		if !f.is_reachable {
			continue
		}
		pi := f.pkg_idx
		if pi < 0 || pi >= len(pkgs) {
			pi = 0
		}
		pkg := &pkgs[pi]
		for &imp in f.imports {
			if imp.resolved_via_baseurl || len(imp.specifier) == 0 {
				continue
			}
			if is_node_builtin(imp.specifier) {
				out.used_node_per_ws[pi] = true
				out.used_node_per_ws[0] = true
				continue
			}
			if is_virtual_or_url_specifier(imp.specifier) || is_sveltekit_lib_specifier(imp.specifier) {
				continue
			}
			clean := strip_specifier_query(imp.specifier)
			if len(clean) == 0 || clean[0] == '#' || is_relative_specifier(clean) {
				continue
			}
			if _matches_tsconfig_paths(pkg.tsconfig_paths, clean) || (pi != 0 && _matches_tsconfig_paths(pkgs[0].tsconfig_paths, clean)) {
				// If a path alias also matches a declared workspace dep (e.g. `@mono/core`), still mark it used.
				if bare_pkg, is_bare := extract_bare_package_name(clean); is_bare {
					if bare_pkg in declared_per_ws[pi] {
						out.used_pkgs_per_ws[pi][bare_pkg] = {}
					}
					if pi != 0 && (bare_pkg in declared_per_ws[0]) {
						out.used_pkgs_per_ws[0][bare_pkg] = {}
					}
				}
				continue
			}
			if bare_pkg, is_bare := extract_bare_package_name(clean); is_bare {
				if len(pkg.name) > 0 && bare_pkg == pkg.name {
					continue
				}
				out.used_pkgs_per_ws[pi][bare_pkg] = {}
				if pi != 0 && (bare_pkg in declared_per_ws[0]) {
					out.used_pkgs_per_ws[0][bare_pkg] = {}
				}
			}
		}
	}

	// Pass 3: Demand-driven export usage propagation from every REACHABLE file.
	visited := make(map[_Sym_Visit_Key]struct{}, 64, alloc)

	for &f, fi in files {
		if !f.is_reachable {
			continue
		}
		for &imp in f.imports {
			tgt := imp.target_file
			if tgt < 0 || tgt >= len(files) {
				continue
			}
			switch imp.kind {
			case .Named:
				_propagate_symbol_used(files, tgt, imp.imported_name, false, &visited)
			case .Default:
				_propagate_symbol_used(files, tgt, "default", false, &visited)
			case .Namespace:
				if imp.ns_escaped {
					_propagate_symbol_used(files, tgt, "*", false, &visited)
				} else {
					for m in imp.ns_members {
						_propagate_symbol_used(files, tgt, m, false, &visited)
					}
				}
			case .Dynamic, .Ts_Import_Equals:
				_propagate_symbol_used(files, tgt, "*", false, &visited)
			case .Side_Effect:
				// Side-effect imports keep target file reachable without marking its exports used.
			case .Re_Export_Named:
				// Entry-point re-exports are public API and demand the re-exported symbol.
				if f.is_entry {
					_propagate_symbol_used(files, tgt, imp.imported_name, false, &visited)
				}
			case .Re_Export_Star:
				if f.is_entry {
					_propagate_symbol_used(files, tgt, "*", true, &visited)
				}
			case .Re_Export_Namespace:
				if f.is_entry {
					_propagate_symbol_used(files, tgt, "*", false, &visited)
				}
			}
		}
		// Glob-imported files (e.g. `import.meta.glob("./pages/*.ts")`) are consumed dynamically.
		if g_targets, has_g := out.glob_edges[fi]; has_g {
			for tgt in g_targets {
				if tgt >= 0 && tgt < len(files) {
					_propagate_symbol_used(files, tgt, "*", false, &visited)
				}
			}
		}
	}

	// Mark implicit JSX automatic runtime exports (`jsx`, `jsxs`, `jsxDEV`, `Fragment`, `JSX`) as consumed.
	for tgt in jsx_runtime_files {
		if tgt < 0 || tgt >= len(files) {
			continue
		}
		for sym in ([?]string{"jsx", "jsxs", "jsxDEV", "Fragment", "JSX"}) {
			_propagate_symbol_used(files, tgt, sym, false, &visited)
		}
	}

	return out
}

// Resolve `<jsxImportSource>/jsx-runtime` and `<jsxImportSource>/jsx-dev-runtime` to local project files
// whenever a workspace contains `.jsx`/`.tsx` files so custom JSX runtimes are reachable and their
// compiler-consumed runtime exports (`jsx`, `jsxs`, `jsxDEV`, `Fragment`) are never falsely flagged.
@(private = "file")
_collect_jsx_runtime_files :: proc(
	scratch: ^arena.Arena,
	pkgs: []Workspace_Pkg,
	resolvers: []resolver.Resolver,
	ws_by_name: map[string]int,
	files: []File_Module_Info,
	file_index_by_abs: map[string]int,
	out: ^[dynamic]int,
) {
	if len(pkgs) == 0 || len(files) == 0 {
		return
	}
	any_jsx := false
	for &pkg in pkgs {
		if pkg.has_jsx_files {
			any_jsx = true
			break
		}
	}
	if !any_jsx {
		return
	}

	for &pkg, pi in pkgs {
		if !pkg.has_jsx_files && !(pkg.is_root && any_jsx) {
			continue
		}
		jsx_src := pkg.tsconfig_jsx_import_src
		owner_pi := pi
		if len(jsx_src) == 0 && pi != 0 {
			jsx_src = pkgs[0].tsconfig_jsx_import_src
			owner_pi = 0
		}
		if len(jsx_src) == 0 {
			continue
		}
		owner_pkg := &pkgs[owner_pi]
		owner_res := &resolvers[owner_pi]
		dummy_from, derr := arena.alloc_concat(scratch, owner_pkg.dir, "/__jsx_entry__.tsx")
		if derr != nil {
			continue
		}

		for suffix in ([?]string{"/jsx-runtime", "/jsx-dev-runtime"}) {
			spec, serr := arena.alloc_concat(scratch, jsx_src, suffix)
			if serr != nil {
				continue
			}
			tgt := -1
			if is_relative_specifier(spec) {
				tgt, _ = _resolve_local_specifier(scratch, owner_res, dummy_from, owner_pkg.dir, spec, file_index_by_abs)
			} else if _matches_tsconfig_paths(owner_pkg.tsconfig_paths, spec) {
				tgt, _ = _resolve_tsconfig_alias(scratch, owner_res, dummy_from, owner_pkg, spec, file_index_by_abs)
			} else if owner_pi != 0 && _matches_tsconfig_paths(pkgs[0].tsconfig_paths, spec) {
				tgt, _ = _resolve_tsconfig_alias(scratch, &resolvers[0], dummy_from, &pkgs[0], spec, file_index_by_abs)
			} else if bare_pkg, is_bare := extract_bare_package_name(spec); is_bare {
				if ws_idx, is_ws := ws_by_name[bare_pkg]; is_ws {
					if w_tgt, ok := _resolve_workspace_pkg_import(scratch, owner_res, dummy_from, &pkgs[ws_idx], spec, bare_pkg, file_index_by_abs); ok {
						tgt = w_tgt
					}
				}
			}
			if tgt >= 0 && tgt < len(files) {
				already := false
				for existing in out^ {
					if existing == tgt {
						already = true
						break
					}
				}
				if !already {
					_, _ = append(out, tgt)
				}
			}
		}
	}
}

@(private = "file")
_Sym_Visit_Key :: struct {
	file_idx:           int,
	symbol:             string,
	exclude_default:    bool,
}

// Cycle-safe demand-driven export propagation through `export { a as b } from`, `export * from`,
// and `export * as ns from` barrels.
@(private = "file")
_propagate_symbol_used :: proc(
	files: []File_Module_Info,
	file_idx: int,
	symbol: string,
	exclude_default: bool,
	visited: ^map[_Sym_Visit_Key]struct{},
) {
	if file_idx < 0 || file_idx >= len(files) || len(symbol) == 0 {
		return
	}
	key := _Sym_Visit_Key{
		file_idx        = file_idx,
		symbol          = symbol,
		exclude_default = exclude_default,
	}
	if key in visited^ {
		return
	}
	visited^[key] = {}

	f := &files[file_idx]
	if symbol == "*" {
		if !exclude_default {
			f.all_exports_used = true
		}
		for exp, ei in f.exports {
			if exclude_default && exp.export_name == "default" {
				continue
			}
			if ei < len(f.export_used) {
				f.export_used[ei] = true
			}
		}
		for &imp in f.imports {
			tgt := imp.target_file
			if tgt < 0 || tgt >= len(files) {
				continue
			}
			#partial switch imp.kind {
			case .Re_Export_Named:
				if exclude_default && imp.local_name == "default" {
					continue
				}
				_propagate_symbol_used(files, tgt, imp.imported_name, false, visited)
			case .Re_Export_Star:
				_propagate_symbol_used(files, tgt, "*", true, visited)
			case .Re_Export_Namespace:
				if exclude_default && imp.local_name == "default" {
					continue
				}
				_propagate_symbol_used(files, tgt, "*", false, visited)
			}
		}
		return
	}

	// Specific named or `"default"` symbol demand.
	for exp, ei in f.exports {
		if exp.export_name == symbol && ei < len(f.export_used) {
			f.export_used[ei] = true
		}
	}

	for &imp in f.imports {
		tgt := imp.target_file
		if tgt < 0 || tgt >= len(files) {
			continue
		}
		#partial switch imp.kind {
		case .Re_Export_Named:
			if imp.local_name == symbol {
				_propagate_symbol_used(files, tgt, imp.imported_name, false, visited)
			}
		case .Re_Export_Namespace:
			if imp.local_name == symbol {
				_propagate_symbol_used(files, tgt, "*", false, visited)
			}
		case .Re_Export_Star:
			// Per ECMAScript, `export * from` forwards all named exports except `default`.
			if symbol != "default" {
				_propagate_symbol_used(files, tgt, symbol, false, visited)
			}
		}
	}
}

// =============================================================================
// Resolution Helpers
// =============================================================================

@(private = "file", require_results)
_resolve_local_specifier :: proc(
	scratch: ^arena.Arena,
	res_inst: ^resolver.Resolver,
	containing_file: string,
	pkg_dir: string,
	spec: string,
	file_index_by_abs: map[string]int,
) -> (target_idx: int, exists_on_disk: bool) {
	// Root-relative path (`/src/...` or `/scripts/...` common in Astro/Vite `<script src="/...">`).
	if len(spec) > 0 && spec[0] == '/' {
		cand := resolver.join_path(scratch, pkg_dir, spec[1:])
		if idx, ok := _probe_file_with_exts(scratch, cand, file_index_by_abs); ok {
			return idx, true
		}
		if os.exists(cand) {
			return -1, true
		}
		// Also check `public/<spec>` for Astro/SvelteKit static assets.
		pub_cand, perr := arena.alloc_concat(scratch, pkg_dir, "/public", spec)
		if perr == nil && os.exists(pub_cand) {
			return -1, true
		}
		static_cand, serr := arena.alloc_concat(scratch, pkg_dir, "/static", spec)
		if serr == nil && os.exists(static_cand) {
			return -1, true
		}
		return -1, false
	}

	// Primary: use `mimir_check:resolver` (handles `.js`->`.ts` ESM mapping, `index.*`, etc.).
	rm := resolver.resolve_module(res_inst, containing_file, spec, .ESM_Import)
	if resolver.resolved_is_found(rm) && len(rm.resolved_path) > 0 {
		if idx, ok := _resolve_index_preferring_runtime(scratch, rm.resolved_path, file_index_by_abs); ok {
			return idx, true
		}
		return -1, true
	}

	// Fallback: direct path + `.svelte`/`.astro`/`.css`/static asset check on disk.
	dir := resolver.dirname(containing_file)
	cand := resolver.join_path(scratch, dir, spec)
	if idx, ok := _probe_file_with_exts(scratch, cand, file_index_by_abs); ok {
		return idx, true
	}
	if os.exists(cand) {
		return -1, true
	}
	return -1, false
}

@(private = "file", require_results)
_resolve_sveltekit_lib :: proc(
	scratch: ^arena.Arena,
	res_inst: ^resolver.Resolver,
	containing_file: string,
	pkg_dir: string,
	raw_spec: string,
	file_index_by_abs: map[string]int,
) -> (int, bool) {
	clean := strip_specifier_query(raw_spec)
	sub := ""
	if str_has_prefix(clean, "$lib/") {
		sub = clean[len("$lib/"):]
	}
	lib_base, lerr := arena.alloc_concat(scratch, pkg_dir, "/src/lib")
	if lerr != nil {
		return -1, false
	}
	cand := lib_base if len(sub) == 0 else resolver.join_path(scratch, lib_base, sub)
	if idx, ok := _probe_file_with_exts(scratch, cand, file_index_by_abs); ok {
		return idx, true
	}
	// Fallback to resolver in case `tsconfig.json` maps `$lib/*` elsewhere.
	rm := resolver.resolve_module(res_inst, containing_file, clean, .ESM_Import)
	if resolver.resolved_is_found(rm) {
		if idx, ok := _resolve_index_preferring_runtime(scratch, rm.resolved_path, file_index_by_abs); ok {
			return idx, true
		}
	}
	return -1, false
}

@(private = "file", require_results)
_resolve_subpath_import :: proc(
	scratch: ^arena.Arena,
	res_inst: ^resolver.Resolver,
	containing_file: string,
	pkg: ^Workspace_Pkg,
	spec: string,
	file_index_by_abs: map[string]int,
) -> (int, bool) {
	rm := resolver.resolve_module(res_inst, containing_file, spec, .ESM_Import)
	if resolver.resolved_is_found(rm) {
		if idx, ok := _resolve_index_preferring_runtime(scratch, rm.resolved_path, file_index_by_abs); ok {
			return idx, true
		}
	}
	for sp_imp in pkg.subpath_imports {
		if match, ok := _match_star_pattern(scratch, sp_imp.pattern, spec); ok {
			for tgt in sp_imp.targets {
				mapped := _subst_star(scratch, tgt, match)
				cand := resolver.join_path(scratch, pkg.dir, mapped)
				if idx, found := _probe_file_with_exts(scratch, cand, file_index_by_abs); found {
					return idx, true
				}
			}
		}
	}
	return -1, false
}

@(private = "file", require_results)
_matches_tsconfig_paths :: proc "contextless" (rules: []resolver.Path_Rule, spec: string) -> bool {
	for rule in rules {
		pat := rule.pattern
		star := -1
		for i in 0 ..< len(pat) {
			if pat[i] == '*' {
				star = i
				break
			}
		}
		if star < 0 {
			if spec == pat {
				return true
			}
		} else {
			prefix := pat[:star]
			suffix := pat[star + 1:]
			if len(spec) >= len(prefix) + len(suffix) &&
			   str_has_prefix(spec, prefix) &&
			   str_has_suffix(spec, suffix) {
				return true
			}
		}
	}
	return false
}

@(private = "file", require_results)
_resolve_tsconfig_alias :: proc(
	scratch: ^arena.Arena,
	res_inst: ^resolver.Resolver,
	containing_file: string,
	pkg: ^Workspace_Pkg,
	spec: string,
	file_index_by_abs: map[string]int,
) -> (target_idx: int, exists_on_disk: bool) {
	rm := resolver.resolve_module(res_inst, containing_file, spec, .ESM_Import)
	if resolver.resolved_is_found(rm) && len(rm.resolved_path) > 0 {
		if idx, ok := _resolve_index_preferring_runtime(scratch, rm.resolved_path, file_index_by_abs); ok {
			return idx, true
		}
		return -1, true
	}

	// Fallback extension probing for `.svelte`, `.astro`, `.css` targets mapped by `tsconfig` `paths`.
	base := pkg.tsconfig_base_dir if len(pkg.tsconfig_base_dir) > 0 else pkg.dir
	for rule in pkg.tsconfig_paths {
		matched_star, ok := _match_star_pattern(scratch, rule.pattern, spec)
		if !ok {
			continue
		}
		for tgt in rule.targets {
			mapped := _subst_star(scratch, tgt, matched_star)
			cand := resolver.join_path(scratch, base, mapped)
			if idx, found := _probe_file_with_exts(scratch, cand, file_index_by_abs); found {
				return idx, true
			}
			if os.exists(cand) {
				return -1, true
			}
		}
	}
	return -1, false
}

@(private = "file", require_results)
_resolve_workspace_pkg_import :: proc(
	scratch: ^arena.Arena,
	res_inst: ^resolver.Resolver,
	containing_file: string,
	target_ws: ^Workspace_Pkg,
	spec: string,
	bare_pkg: string,
	file_index_by_abs: map[string]int,
) -> (int, bool) {
	// 1. Match `target_ws.export_entries` (exact subpath first, then wildcard patterns like `"./*": "./src/*.ts"`).
	subpath_key := "."
	if len(spec) > len(bare_pkg) + 1 && spec[len(bare_pkg)] == '/' {
		if sk, sk_err := arena.alloc_concat(scratch, "./", spec[len(bare_pkg) + 1:]); sk_err == nil {
			subpath_key = sk
		}
	}
	if len(target_ws.export_entries) > 0 {
		// Exact subpath match first.
		for exp_ent in target_ws.export_entries {
			if exp_ent.subpath == subpath_key {
				for tgt in exp_ent.targets {
					clean := strip_specifier_query(tgt)
					if str_has_prefix(clean, "./") {
						clean = clean[2:]
					}
					cand := resolver.join_path(scratch, target_ws.dir, clean)
					if idx, ok := _probe_file_with_exts(scratch, cand, file_index_by_abs); ok {
						return idx, true
					}
				}
			}
		}
		// Wildcard subpath pattern match (e.g. `"./components/*": "./src/ui/*.ts"`).
		for exp_ent in target_ws.export_entries {
			if matched_star, ok := _match_star_pattern(scratch, exp_ent.subpath, subpath_key); ok {
				for tgt in exp_ent.targets {
					mapped := _subst_star(scratch, strip_specifier_query(tgt), matched_star)
					if str_has_prefix(mapped, "./") {
						mapped = mapped[2:]
					}
					cand := resolver.join_path(scratch, target_ws.dir, mapped)
					if idx, found := _probe_file_with_exts(scratch, cand, file_index_by_abs); found {
						return idx, true
					}
				}
			}
		}
	}

	// 2. Fallback: direct subpath import into workspace package (e.g. `@repo/ui/Button`).
	if len(spec) > len(bare_pkg) + 1 && spec[len(bare_pkg)] == '/' {
		sub := spec[len(bare_pkg) + 1:]
		cand := resolver.join_path(scratch, target_ws.dir, sub)
		if idx, ok := _probe_file_with_exts(scratch, cand, file_index_by_abs); ok {
			return idx, true
		}
		src_cand, serr := arena.alloc_concat(scratch, target_ws.dir, "/src/", sub)
		if serr == nil {
			if idx, ok := _probe_file_with_exts(scratch, src_cand, file_index_by_abs); ok {
				return idx, true
			}
		}
	}

	// 3. Root import of workspace package -> resolve via its `package.json` entry specs or `src/index.*`.
	for espec in target_ws.entry_specs {
		clean := strip_specifier_query(espec)
		if str_has_prefix(clean, "./") {
			clean = clean[2:]
		}
		cand := resolver.join_path(scratch, target_ws.dir, clean)
		if idx, ok := _probe_file_with_exts(scratch, cand, file_index_by_abs); ok {
			return idx, true
		}
	}
	for fallback in ([?]string{"src/index", "index"}) {
		cand := resolver.join_path(scratch, target_ws.dir, fallback)
		if idx, ok := _probe_file_with_exts(scratch, cand, file_index_by_abs); ok {
			return idx, true
		}
	}

	rm := resolver.resolve_module(res_inst, containing_file, spec, .ESM_Import)
	if resolver.resolved_is_found(rm) {
		if idx, ok := _resolve_index_preferring_runtime(scratch, rm.resolved_path, file_index_by_abs); ok {
			return idx, true
		}
	}
	return -1, false
}

// When TS module resolution selects a sibling declaration file (`.d.mts`, `.d.cts`, `.d.ts`)
// over a co-located runtime JS file (`.mjs`, `.cjs`, `.js`), prefer the runtime file in the
// module graph so `unused/files` and `unused/exports` mark the runtime module reachable & used.
@(private = "file", require_results)
_resolve_index_preferring_runtime :: proc(
	scratch: ^arena.Arena,
	resolved_path: string,
	file_index_by_abs: map[string]int,
) -> (int, bool) {
	if str_has_suffix(resolved_path, ".d.mts") {
		stem := resolved_path[:len(resolved_path) - len(".d.mts")]
		if rt, err := arena.alloc_concat(scratch, stem, ".mjs"); err == nil {
			if idx, ok := file_index_by_abs[rt]; ok {
				return idx, true
			}
		}
	} else if str_has_suffix(resolved_path, ".d.cts") {
		stem := resolved_path[:len(resolved_path) - len(".d.cts")]
		if rt, err := arena.alloc_concat(scratch, stem, ".cjs"); err == nil {
			if idx, ok := file_index_by_abs[rt]; ok {
				return idx, true
			}
		}
	} else if str_has_suffix(resolved_path, ".d.ts") {
		stem := resolved_path[:len(resolved_path) - len(".d.ts")]
		for ext in ([?]string{".js", ".mjs", ".cjs"}) {
			if rt, err := arena.alloc_concat(scratch, stem, ext); err == nil {
				if idx, ok := file_index_by_abs[rt]; ok {
					return idx, true
				}
			}
		}
	}
	if idx, ok := file_index_by_abs[resolved_path]; ok {
		return idx, true
	}
	return -1, false
}

@(private = "file", require_results)
_probe_file_with_exts :: proc(
	scratch: ^arena.Arena,
	cand: string,
	file_index_by_abs: map[string]int,
) -> (int, bool) {
	if idx, ok := file_index_by_abs[cand]; ok {
		return idx, true
	}

	// Handle TS ESM `.js` -> `.ts`/`.tsx` and `.mjs` -> `.mts`, `.cjs` -> `.cts` mapping.
	if str_has_suffix(cand, ".js") {
		stem := cand[:len(cand) - 3]
		for ext in ([?]string{".ts", ".tsx", ".d.ts", ".jsx"}) {
			if p, err := arena.alloc_concat(scratch, stem, ext); err == nil {
				if idx, ok := file_index_by_abs[p]; ok {
					return idx, true
				}
			}
		}
	} else if str_has_suffix(cand, ".mjs") {
		stem := cand[:len(cand) - 4]
		for ext in ([?]string{".mts", ".d.mts"}) {
			if p, err := arena.alloc_concat(scratch, stem, ext); err == nil {
				if idx, ok := file_index_by_abs[p]; ok {
					return idx, true
				}
			}
		}
	} else if str_has_suffix(cand, ".cjs") {
		stem := cand[:len(cand) - 4]
		for ext in ([?]string{".cts", ".d.cts"}) {
			if p, err := arena.alloc_concat(scratch, stem, ext); err == nil {
				if idx, ok := file_index_by_abs[p]; ok {
					return idx, true
				}
			}
		}
	}

	EXTS :: [?]string{
		".ts",
		".tsx",
		".mts",
		".cts",
		".js",
		".jsx",
		".mjs",
		".cjs",
		".svelte",
		".astro",
		".css",
		".d.ts",
	}
	for ext in EXTS {
		if p, err := arena.alloc_concat(scratch, cand, ext); err == nil {
			if idx, ok := file_index_by_abs[p]; ok {
				return idx, true
			}
		}
	}
	for ext in EXTS {
		if p, err := arena.alloc_concat(scratch, cand, "/index", ext); err == nil {
			if idx, ok := file_index_by_abs[p]; ok {
				return idx, true
			}
		}
	}
	return -1, false
}

@(private = "file", require_results)
_resolve_glob_pattern :: proc(
	scratch: ^arena.Arena,
	containing_file: string,
	pkg_dir: string,
	pattern: string,
) -> string {
	if len(pattern) == 0 {
		return ""
	}
	if pattern[0] == '/' {
		rest := pattern
		for len(rest) > 0 && rest[0] == '/' {
			rest = rest[1:]
		}
		return resolver.join_path(scratch, pkg_dir, rest)
	}
	dir := resolver.dirname(containing_file)
	return resolver.join_path(scratch, dir, pattern)
}

@(private = "file")
_expand_glob_call :: proc(
	scratch: ^arena.Arena,
	src_idx: int,
	containing_file: string,
	pkg_dir: string,
	gc: ^Glob_Import_Call,
	files: []File_Module_Info,
	glob_edges: ^map[int][dynamic]int,
) {
	if gc == nil || len(gc.positives) == 0 {
		return
	}
	alloc := arena.allocator(scratch)
	pos_pats, perr := make([]string, len(gc.positives), alloc)
	if perr != .None {
		return
	}
	for p, i in gc.positives {
		pos_pats[i] = _resolve_glob_pattern(scratch, containing_file, pkg_dir, p)
	}

	neg_pats: []string
	if len(gc.negatives) > 0 {
		if np, nerr := make([]string, len(gc.negatives), alloc); nerr == .None {
			neg_pats = np
			for n, i in gc.negatives {
				neg_pats[i] = _resolve_glob_pattern(scratch, containing_file, pkg_dir, n)
			}
		}
	}

	for &f, fi in files {
		if fi == src_idx {
			continue
		}
		matched_pos := false
		for pp in pos_pats {
			if len(pp) > 0 && workspace.glob_match(pp, f.abs_path) {
				matched_pos = true
				break
			}
		}
		if !matched_pos {
			continue
		}
		excluded := false
		for np in neg_pats {
			if len(np) > 0 && workspace.glob_match(np, f.abs_path) {
				excluded = true
				break
			}
		}
		if excluded {
			continue
		}
		_, list_ptr, just_inserted, _ := map_entry(glob_edges, src_idx)
		if list_ptr != nil {
			if just_inserted {
				list_ptr^ = make([dynamic]int, 0, 4, alloc)
			}
			_, _ = append(list_ptr, fi)
		}
	}
}

@(private = "file", require_results)
_match_star_pattern :: proc(scratch: ^arena.Arena, pat: string, spec: string) -> (string, bool) {
	_ = scratch
	star := -1
	for i in 0 ..< len(pat) {
		if pat[i] == '*' {
			star = i
			break
		}
	}
	if star < 0 {
		return "", spec == pat
	}
	prefix := pat[:star]
	suffix := pat[star + 1:]
	if len(spec) < len(prefix) + len(suffix) {
		return "", false
	}
	if !str_has_prefix(spec, prefix) || !str_has_suffix(spec, suffix) {
		return "", false
	}
	return spec[len(prefix):len(spec) - len(suffix)], true
}

@(private = "file", require_results)
_subst_star :: proc(scratch: ^arena.Arena, tmpl: string, repl: string) -> string {
	for i in 0 ..< len(tmpl) {
		if tmpl[i] == '*' {
			out, err := arena.alloc_concat(scratch, tmpl[:i], repl, tmpl[i + 1:])
			if err == nil {
				return out
			}
			return tmpl
		}
	}
	return tmpl
}
