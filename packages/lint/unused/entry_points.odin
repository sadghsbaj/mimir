#+vet explicit-allocators
package lint_unused

import "mimir:arena"
import "mimir_check:resolver"
import workspace "../../workspace"

// Mark `File_Module_Info.is_entry` across all discovered workspace files based on:
// 1. `package.json` (`main`, `module`, `types`, `typings`, `svelte`, `browser`, `bin`, `exports`),
// 2. Local scripts invoked by `package.json` `scripts` (`node scripts/gen.mjs`),
// 3. User-configured `opts.entry_points` globs (from `mimir.toml`),
// 4. Framework auto-entries (SvelteKit routes/hooks/params, Astro pages/middleware/content/actions),
// 5. Common config, test/spec, and default project entry files.
@(private = "package")
resolve_entry_points :: proc(
	scratch: ^arena.Arena,
	pkgs: []Workspace_Pkg,
	files: []File_Module_Info,
	file_index_by_abs: map[string]int,
	user_entry_globs: []string,
	script_files_per_pkg: [][]Script_File_Ref,
) {
	if len(files) == 0 {
		return
	}

	tmp := arena.temp_begin(scratch)
	defer arena.temp_end(tmp)

	// Detect implicit framework presence per package from discovered file paths.
	pkg_has_sveltekit_files := make([]bool, len(pkgs), arena.allocator(scratch))
	pkg_has_astro_files := make([]bool, len(pkgs), arena.allocator(scratch))

	for &f in files {
		if f.pkg_idx < 0 || f.pkg_idx >= len(pkgs) {
			continue
		}
		if _is_sveltekit_route_path(f.pkg_rel_path) {
			pkg_has_sveltekit_files[f.pkg_idx] = true
		}
		if f.kind == .Astro || _is_astro_page_path(f.pkg_rel_path) {
			pkg_has_astro_files[f.pkg_idx] = true
		}
	}

	// 1. Resolve explicit `package.json` entry specifiers and `scripts` local file refs.
	for &pkg, pi in pkgs {
		for spec in pkg.entry_specs {
			if idx, ok := _resolve_pkg_entry_file(scratch, pkg.dir, spec, file_index_by_abs); ok {
				files[idx].is_entry = true
			}
		}
		if pi < len(script_files_per_pkg) {
			for sf_ref in script_files_per_pkg[pi] {
				if idx, ok := _resolve_pkg_entry_file(scratch, pkg.dir, sf_ref.path, file_index_by_abs); ok {
					files[idx].is_entry = true
				}
			}
		}
	}

	has_user_entries := len(user_entry_globs) > 0

	// 2. Match user-configured entry globs, framework auto-entries, config files, test files, and default entries.
	for &f in files {
		if f.is_entry {
			continue
		}

		// User-configured `entry_points` globs (matched against root-relative and package-relative paths).
		if has_user_entries {
			matched := false
			for pat in user_entry_globs {
				if workspace.glob_match(pat, f.rel_path) ||
				   (len(f.pkg_rel_path) > 0 && workspace.glob_match(pat, f.pkg_rel_path)) {
					matched = true
					break
				}
			}
			if matched {
				f.is_entry = true
				continue
			}
		}

		pkg_rel := f.pkg_rel_path
		if len(pkg_rel) == 0 {
			pkg_rel = f.rel_path
		}

		// Config files (`*.config.{js,mjs,cjs,ts,mts,cts}`) and test/spec files are always entry points.
		if _is_config_entry(pkg_rel) || _is_test_entry(pkg_rel) {
			f.is_entry = true
			continue
		}

		// SvelteKit framework auto-entries.
		is_sk := false
		is_astro := false
		if f.pkg_idx >= 0 && f.pkg_idx < len(pkgs) {
			is_sk = pkgs[f.pkg_idx].has_sveltekit_dep || pkg_has_sveltekit_files[f.pkg_idx]
			is_astro = pkgs[f.pkg_idx].has_astro_dep || pkg_has_astro_files[f.pkg_idx]
		}
		if is_sk && _is_sveltekit_entry(pkg_rel) {
			f.is_entry = true
			continue
		}
		if is_astro && _is_astro_entry(pkg_rel) {
			f.is_entry = true
			continue
		}

		// Default project root entries (`index.*`, `src/index.*`, `src/main.*`) when no explicit user entry globs override them.
		if !has_user_entries && _is_default_root_entry(pkg_rel) {
			f.is_entry = true
			continue
		}
	}
}

@(private = "file", require_results)
_resolve_pkg_entry_file :: proc(
	scratch: ^arena.Arena,
	pkg_dir: string,
	raw_spec: string,
	file_index_by_abs: map[string]int,
) -> (int, bool) {
	spec := strip_specifier_query(raw_spec)
	if len(spec) == 0 {
		return -1, false
	}
	// Strip leading `./`.
	if str_has_prefix(spec, "./") {
		spec = spec[2:]
	}
	if len(spec) == 0 {
		return -1, false
	}
	// Skip wildcard export patterns (`./*`, `./dist/*.js`) — handled via glob match if needed.
	for i in 0 ..< len(spec) {
		if spec[i] == '*' {
			return -1, false
		}
	}

	joined := resolver.join_path(scratch, pkg_dir, spec)
	if idx, ok := file_index_by_abs[joined]; ok {
		return idx, true
	}

	// Extension probing for extensionless package entry specs (`"main": "src/index"`).
	EXTS :: [?]string{".ts", ".tsx", ".mts", ".cts", ".js", ".jsx", ".mjs", ".cjs", ".svelte", ".astro"}
	for ext in EXTS {
		if cand, err := arena.alloc_concat(scratch, joined, ext); err == nil {
			if idx, ok := file_index_by_abs[cand]; ok {
				return idx, true
			}
		}
	}
	for ext in EXTS {
		if cand, err := arena.alloc_concat(scratch, joined, "/index", ext); err == nil {
			if idx, ok := file_index_by_abs[cand]; ok {
				return idx, true
			}
		}
	}
	return -1, false
}

@(private = "file", require_results)
_is_config_entry :: proc "contextless" (pkg_rel: string) -> bool {
	// Root-level `*.config.{js,mjs,cjs,ts,mts,cts}` (no `/` in pkg_rel).
	for i in 0 ..< len(pkg_rel) {
		if pkg_rel[i] == '/' {
			return false
		}
	}
	return workspace.glob_match("*.config.{js,mjs,cjs,ts,mts,cts}", pkg_rel)
}

@(private = "file", require_results)
_is_test_entry :: proc "contextless" (pkg_rel: string) -> bool {
	return workspace.glob_match("**/*.test.{js,mjs,cjs,jsx,ts,mts,cts,tsx}", pkg_rel) ||
		workspace.glob_match("*.test.{js,mjs,cjs,jsx,ts,mts,cts,tsx}", pkg_rel) ||
		workspace.glob_match("**/*.spec.{js,mjs,cjs,jsx,ts,mts,cts,tsx}", pkg_rel) ||
		workspace.glob_match("*.spec.{js,mjs,cjs,jsx,ts,mts,cts,tsx}", pkg_rel)
}

@(private = "package", require_results)
_is_sveltekit_route_path :: proc "contextless" (pkg_rel: string) -> bool {
	return workspace.glob_match("src/routes/**/+*.{js,mjs,ts,mts,svelte}", pkg_rel) ||
		workspace.glob_match("src/routes/+*.{js,mjs,ts,mts,svelte}", pkg_rel)
}

@(private = "file", require_results)
_is_sveltekit_entry :: proc "contextless" (pkg_rel: string) -> bool {
	if _is_sveltekit_route_path(pkg_rel) {
		return true
	}
	return workspace.glob_match("src/hooks.{js,mjs,ts,mts}", pkg_rel) ||
		workspace.glob_match("src/hooks.{client,server,universal}.{js,mjs,ts,mts}", pkg_rel) ||
		workspace.glob_match("src/params/*.{js,mjs,ts,mts}", pkg_rel) ||
		workspace.glob_match("src/service-worker.{js,mjs,ts,mts}", pkg_rel)
}

@(private = "file", require_results)
_is_astro_page_path :: proc "contextless" (pkg_rel: string) -> bool {
	return workspace.glob_match("src/pages/**/*.{astro,ts,js,mjs,mts,md,mdx}", pkg_rel) ||
		workspace.glob_match("src/pages/*.{astro,ts,js,mjs,mts,md,mdx}", pkg_rel)
}

@(private = "file", require_results)
_is_astro_entry :: proc "contextless" (pkg_rel: string) -> bool {
	if _is_astro_page_path(pkg_rel) {
		return true
	}
	return workspace.glob_match("src/middleware.{ts,js,mjs,mts}", pkg_rel) ||
		workspace.glob_match("src/middleware/index.{ts,js,mjs,mts}", pkg_rel) ||
		workspace.glob_match("src/content/config.{ts,js,mjs,mts}", pkg_rel) ||
		workspace.glob_match("src/content.config.{ts,js,mjs,mts}", pkg_rel) ||
		workspace.glob_match("src/actions/index.{ts,js,mjs,mts}", pkg_rel)
}

@(private = "file", require_results)
_is_default_root_entry :: proc "contextless" (pkg_rel: string) -> bool {
	return workspace.glob_match("index.{js,mjs,cjs,jsx,ts,mts,cts,tsx}", pkg_rel) ||
		workspace.glob_match("src/index.{js,mjs,cjs,jsx,ts,mts,cts,tsx}", pkg_rel) ||
		workspace.glob_match("src/main.{js,mjs,cjs,jsx,ts,mts,cts,tsx}", pkg_rel)
}
