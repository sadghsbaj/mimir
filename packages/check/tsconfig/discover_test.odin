#+vet explicit-allocators
package tsconfig

import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"

@(private = "file")
_disc_write_file :: proc(t: ^testing.T, root: string, rel_parts: []string, content: string, alloc: mem.Allocator) -> string {
	parts, p_err := make([]string, len(rel_parts) + 1, alloc)
	testing.expect_value(t, p_err, mem.Allocator_Error.None)
	defer delete(parts, alloc)
	parts[0] = root
	for i in 0 ..< len(rel_parts) {
		parts[i + 1] = rel_parts[i]
	}
	full, j_err := os.join_path(parts, alloc)
	testing.expect_value(t, j_err, mem.Allocator_Error.None)

	parent := os.dir(full)
	if len(parent) > 0 {
		_ = os.make_directory_all(parent)
	}
	w_err := os.write_entire_file_from_string(full, content)
	testing.expect_value(t, w_err, nil)
	return full
}

// Polyglot repo with a single nested frontend (`apps/desktop/frontend/tsconfig.json`),
// NO root `tsconfig.json`.
@(test)
test_discover_polyglot_single_frontend :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp_root, tmp_err := os.make_directory_temp("", "mimir-ts-disc-single-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	ts_fe := _disc_write_file(t, tmp_root, {"apps", "desktop", "frontend", "tsconfig.json"}, `{
  "compilerOptions": { "target": "ES2022", "jsx": "react-jsx", "strict": true },
  "include": ["src"]
}
`, alloc)
	defer delete(ts_fe, alloc)

	app_tsx := _disc_write_file(t, tmp_root, {"apps", "desktop", "frontend", "src", "App.tsx"}, `export const App = () => null;`, alloc)
	defer delete(app_tsx, alloc)

	// Non-included sibling script inside frontend falls back to nearest non-excluding concrete tsconfig.json.
	vite_cfg := _disc_write_file(t, tmp_root, {"apps", "desktop", "frontend", "vite.config.ts"}, `export default {};`, alloc)
	defer delete(vite_cfg, alloc)

	// Excluded file under dist/ must NOT fall back to frontend/tsconfig.json.
	dist_js := _disc_write_file(t, tmp_root, {"apps", "desktop", "frontend", "node_modules", "pkg", "index.ts"}, `export const x = 1;`, alloc)
	defer delete(dist_js, alloc)

	cache: Tsconfig_Discovery_Cache
	testing.expect(t, tsconfig_discovery_cache_init(&cache, tmp_root, alloc), "cache init must succeed")
	defer tsconfig_discovery_cache_destroy(&cache)

	owner_app, ok_app := find_owning_tsconfig(&cache, app_tsx)
	testing.expect(t, ok_app, "App.tsx must discover frontend/tsconfig.json")
	testing.expect_value(t, owner_app, ts_fe)

	owner_vite, ok_vite := find_owning_tsconfig(&cache, vite_cfg)
	testing.expect(t, ok_vite, "vite.config.ts must fall back to non-excluding frontend/tsconfig.json")
	testing.expect_value(t, owner_vite, ts_fe)

	_, ok_nm := find_owning_tsconfig(&cache, dist_js)
	testing.expect(t, !ok_nm, "node_modules file must NOT match frontend/tsconfig.json")

	// Partitioning both files puts them in one group owned by apps/desktop/frontend/tsconfig.json.
	files := [2]string{app_tsx, vite_cfg}
	groups, grp_ok := partition_files_by_tsconfig(tmp_root, files[:], alloc)
	testing.expect(t, grp_ok, "partition_files_by_tsconfig must succeed")
	defer tsconfig_file_groups_destroy(groups, alloc)

	testing.expect_value(t, len(groups), 1)
	testing.expect_value(t, groups[0].tsconfig_path, ts_fe)
	testing.expect_value(t, len(groups[0].files), 2)

	// Actionable hint helper discovers the relative sub-package tsconfig path.
	sample, sample_ok := find_any_subpackage_tsconfig(tmp_root, files[:], alloc)
	testing.expect(t, sample_ok, "find_any_subpackage_tsconfig must find sub-package tsconfig")
	defer delete(sample, alloc)
	testing.expect_value(t, sample, "apps/desktop/frontend/tsconfig.json")
}

// Polyglot repo with TWO independent frontends (`apps/desktop/frontend/tsconfig.json` and
// `apps/admin/tsconfig.json`) plus a root-level script with NO owning tsconfig.
@(test)
test_discover_polyglot_two_frontends :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp_root, tmp_err := os.make_directory_temp("", "mimir-ts-disc-two-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	ts_fe := _disc_write_file(t, tmp_root, {"apps", "desktop", "frontend", "tsconfig.json"}, `{
  "compilerOptions": { "target": "ES2022", "jsx": "react-jsx" },
  "include": ["src"]
}
`, alloc)
	defer delete(ts_fe, alloc)

	ts_admin := _disc_write_file(t, tmp_root, {"apps", "admin", "tsconfig.json"}, `{
  "compilerOptions": { "target": "ES2022", "strict": true },
  "include": ["src"]
}
`, alloc)
	defer delete(ts_admin, alloc)

	fe_file := _disc_write_file(t, tmp_root, {"apps", "desktop", "frontend", "src", "main.tsx"}, `export const a = 1;`, alloc)
	defer delete(fe_file, alloc)

	admin_file := _disc_write_file(t, tmp_root, {"apps", "admin", "src", "index.ts"}, `export const b = 2;`, alloc)
	defer delete(admin_file, alloc)

	orphan_file := _disc_write_file(t, tmp_root, {"scripts", "gen.ts"}, `export const c = 3;`, alloc)
	defer delete(orphan_file, alloc)

	files := [3]string{fe_file, admin_file, orphan_file}
	groups, ok := partition_files_by_tsconfig(tmp_root, files[:], alloc)
	testing.expect(t, ok, "partition_files_by_tsconfig must succeed")
	defer tsconfig_file_groups_destroy(groups, alloc)

	testing.expect_value(t, len(groups), 3)
	testing.expect_value(t, groups[0].tsconfig_path, ts_fe)
	testing.expect_value(t, len(groups[0].files), 1)
	testing.expect_value(t, groups[0].files[0], fe_file)

	testing.expect_value(t, groups[1].tsconfig_path, ts_admin)
	testing.expect_value(t, len(groups[1].files), 1)
	testing.expect_value(t, groups[1].files[0], admin_file)

	testing.expect_value(t, groups[2].tsconfig_path, "")
	testing.expect_value(t, len(groups[2].files), 1)
	testing.expect_value(t, groups[2].files[0], orphan_file)
}

// Solution-style subpackage `tsconfig.json` (`"files": []` + `"references"`) routing
// `src/App.tsx` -> `tsconfig.app.json` and `vite.config.ts` -> `tsconfig.node.json`.
@(test)
test_discover_solution_style_subpackage :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp_root, tmp_err := os.make_directory_temp("", "mimir-ts-disc-sol-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	ts_sol := _disc_write_file(t, tmp_root, {"apps", "web", "tsconfig.json"}, `{
  "files": [],
  "references": [
    { "path": "./tsconfig.app.json" },
    { "path": "./tsconfig.node.json" }
  ]
}
`, alloc)
	defer delete(ts_sol, alloc)

	ts_app := _disc_write_file(t, tmp_root, {"apps", "web", "tsconfig.app.json"}, `{
  "compilerOptions": { "target": "ES2022", "lib": ["ES2022", "DOM"], "jsx": "react-jsx" },
  "include": ["src"]
}
`, alloc)
	defer delete(ts_app, alloc)

	ts_node := _disc_write_file(t, tmp_root, {"apps", "web", "tsconfig.node.json"}, `{
  "compilerOptions": { "target": "ES2022", "lib": ["ES2022"], "types": ["node"] },
  "include": ["vite.config.ts"]
}
`, alloc)
	defer delete(ts_node, alloc)

	app_file := _disc_write_file(t, tmp_root, {"apps", "web", "src", "App.tsx"}, `export const App = () => null;`, alloc)
	defer delete(app_file, alloc)

	vite_file := _disc_write_file(t, tmp_root, {"apps", "web", "vite.config.ts"}, `export default {};`, alloc)
	defer delete(vite_file, alloc)

	files := [2]string{app_file, vite_file}
	groups, ok := partition_files_by_tsconfig(tmp_root, files[:], alloc)
	testing.expect(t, ok, "partition must succeed")
	defer tsconfig_file_groups_destroy(groups, alloc)

	testing.expect_value(t, len(groups), 2)
	testing.expect_value(t, groups[0].tsconfig_path, ts_app)
	testing.expect_value(t, groups[0].files[0], app_file)
	testing.expect_value(t, groups[1].tsconfig_path, ts_node)
	testing.expect_value(t, groups[1].files[0], vite_file)
}

// Security & boundary invariants:
// 1. A parent `/tmp/outer/tsconfig.json` above `project_root` is NEVER picked up.
// 2. A sibling directory sharing the same string prefix (`<root>-sibling`) is NEVER matched.
// 3. A `..` traversal escaping above `project_root` is NEVER matched.
// 4. A nested standalone `mimir.toml` subproject stops upward traversal so the outer root
//    `tsconfig.json` is NOT inherited across the nested `mimir.toml` boundary.
@(test)
test_discover_security_root_and_mimir_toml_boundaries :: proc(t: ^testing.T) {
	alloc := context.allocator
	outer_root, tmp_err := os.make_directory_temp("", "mimir-ts-disc-sec-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(outer_root)
		delete(outer_root, alloc)
	}

	// Poisoned parent tsconfig ABOVE project_root.
	outer_ts := _disc_write_file(t, outer_root, {"tsconfig.json"}, `{
  "compilerOptions": { "strict": false },
  "include": ["**/*"]
}
`, alloc)
	defer delete(outer_ts, alloc)

	project_root, pr_err := os.join_path({outer_root, "project"}, alloc)
	testing.expect_value(t, pr_err, mem.Allocator_Error.None)
	defer delete(project_root, alloc)

	inner_file := _disc_write_file(t, outer_root, {"project", "src", "index.ts"}, `export const x = 1;`, alloc)
	defer delete(inner_file, alloc)

	// Sibling prefix directory `/tmp/.../project-evil/src/evil.ts` with its own tsconfig.
	sib_ts := _disc_write_file(t, outer_root, {"project-evil", "tsconfig.json"}, `{"include":["**/*"]}`, alloc)
	defer delete(sib_ts, alloc)
	sib_file := _disc_write_file(t, outer_root, {"project-evil", "src", "evil.ts"}, `export const y = 2;`, alloc)
	defer delete(sib_file, alloc)

	// Escape attempt via `..` segment from inside project_root.
	escape_file, esc_err := strings.concatenate({project_root, "/../project-evil/src/evil.ts"}, alloc)
	testing.expect_value(t, esc_err, mem.Allocator_Error.None)
	defer delete(escape_file, alloc)

	{
		cache: Tsconfig_Discovery_Cache
		testing.expect(t, tsconfig_discovery_cache_init(&cache, project_root, alloc), "cache init must succeed")
		defer tsconfig_discovery_cache_destroy(&cache)

		// 1. Parent tsconfig above project_root must NEVER be picked up.
		got_inner, found_inner := find_owning_tsconfig(&cache, inner_file)
		testing.expect(t, !found_inner, "parent tsconfig above project_root must NEVER be picked up")
		testing.expect_value(t, got_inner, "")

		// 2. Sibling prefix directory must NEVER match.
		got_sib, found_sib := find_owning_tsconfig(&cache, sib_file)
		testing.expect(t, !found_sib, "sibling prefix path must NOT be treated as within project_root")
		testing.expect_value(t, got_sib, "")

		// 3. Lexical `..` traversal escaping project_root must NEVER match.
		got_esc, found_esc := find_owning_tsconfig(&cache, escape_file)
		testing.expect(t, !found_esc, "path traversal escaping project_root must NEVER match")
		testing.expect_value(t, got_esc, "")
	}

	// 4. Nested standalone `mimir.toml` boundary:
	//    `project/tsconfig.json` exists at project_root, `project/standalone/mimir.toml` exists
	//    with NO `project/standalone/tsconfig.json`. Files inside `project/standalone/` must NOT
	//    cross upward out of `project/standalone/` into `project/tsconfig.json`.
	//    Meanwhile `project/src/index.ts` (outside standalone) DOES match `project/tsconfig.json`.
	proj_ts := _disc_write_file(t, outer_root, {"project", "tsconfig.json"}, `{
  "compilerOptions": { "strict": true },
  "include": ["**/*"]
}
`, alloc)
	defer delete(proj_ts, alloc)

	nested_mimir := _disc_write_file(t, outer_root, {"project", "standalone", "mimir.toml"}, "[check]\ntsconfig = \"\"\n", alloc)
	defer delete(nested_mimir, alloc)

	nested_file := _disc_write_file(t, outer_root, {"project", "standalone", "src", "local.ts"}, `export const z = 3;`, alloc)
	defer delete(nested_file, alloc)

	{
		cache: Tsconfig_Discovery_Cache
		testing.expect(t, tsconfig_discovery_cache_init(&cache, project_root, alloc), "cache init must succeed")
		defer tsconfig_discovery_cache_destroy(&cache)

		got_proj, found_proj := find_owning_tsconfig(&cache, inner_file)
		testing.expect(t, found_proj, "project/src/index.ts must match project/tsconfig.json")
		testing.expect_value(t, got_proj, proj_ts)

		got_nested, found_nested := find_owning_tsconfig(&cache, nested_file)
		testing.expect(t, !found_nested, "nested standalone mimir.toml subproject must NOT inherit outer project/tsconfig.json")
		testing.expect_value(t, got_nested, "")
	}
}
