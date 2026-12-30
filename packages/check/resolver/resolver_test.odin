package resolver

import "base:runtime"
import "core:os"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:diag"
import "mimir:parser"
import "mimir:source"
import sp "mimir:span"

// =============================================================================
// In-Memory Virtual Filesystem Harness (Zero Disk I/O)
// =============================================================================

Mem_FS :: struct {
	files:      map[string]string,
	dirs:       map[string]struct{},
	symlinks:   map[string]string,
	read_count: int,
}

mem_fs_init :: proc(fs: ^Mem_FS, alloc := context.allocator) {
	fs^ = {}
	fs.files = make(map[string]string, 64, alloc)
	fs.dirs = make(map[string]struct{}, 64, alloc)
	fs.symlinks = make(map[string]string, 16, alloc)
	fs.dirs["/"] = {}
}

mem_fs_destroy :: proc(fs: ^Mem_FS) {
	delete(fs.files)
	delete(fs.dirs)
	delete(fs.symlinks)
	fs^ = {}
}

mem_fs_add_file :: proc(fs: ^Mem_FS, path: string, content := "") {
	fs.files[path] = content
	dir := dirname(path)
	for len(dir) > 0 {
		fs.dirs[dir] = {}
		parent := dirname(dir)
		if parent == dir {
			break
		}
		dir = parent
	}
}

mem_fs_add_symlink :: proc(fs: ^Mem_FS, link_path, target_path: string) {
	fs.symlinks[link_path] = target_path
}

mem_fs_hooks :: proc(fs: ^Mem_FS) -> FS_Hooks {
	return FS_Hooks{
		user_data   = fs,
		file_exists = _mem_file_exists,
		dir_exists  = _mem_dir_exists,
		read_file   = _mem_read_file,
		realpath    = _mem_realpath,
	}
}

_mem_file_exists :: proc(ud: rawptr, path: string) -> bool {
	fs := (^Mem_FS)(ud)
	_, ok := fs.files[path]
	return ok
}

_mem_dir_exists :: proc(ud: rawptr, path: string) -> bool {
	fs := (^Mem_FS)(ud)
	_, ok := fs.dirs[path]
	return ok
}

_mem_read_file :: proc(ud: rawptr, path: string, _: ^arena.Arena) -> (string, bool) {
	fs := (^Mem_FS)(ud)
	fs.read_count += 1
	content, ok := fs.files[path]
	return content, ok
}

_mem_realpath :: proc(ud: rawptr, path: string, _: ^arena.Arena) -> (string, bool) {
	fs := (^Mem_FS)(ud)
	if target, ok := fs.symlinks[path]; ok {
		return target, true
	}
	return path, true
}

// =============================================================================
// 1. Path Utility Tests
// =============================================================================

@(test)
test_path_utilities :: proc(t: ^testing.T) {
	a: arena.Arena
	err := arena.init(&a, {reserve_size = 1024 * 1024, commit_size = 64 * 1024})
	testing.expect_value(t, err, nil)
	defer arena.destroy(&a)

	// Zero-allocation fast path on already-clean paths.
	clean := "/proj/src/utils.ts"
	used_before := arena.total_used(&a)
	norm_clean := normalize_path(&a, clean)
	testing.expect_value(t, norm_clean, "/proj/src/utils.ts")
	testing.expect_value(t, arena.total_used(&a), used_before)

	// Normalization of `.`, `..`, `//`, backslashes, trailing slash.
	testing.expect_value(t, normalize_path(&a, "/proj/src/../lib//./a.ts"), "/proj/lib/a.ts")
	testing.expect_value(t, normalize_path(&a, "/proj/src/"), "/proj/src")
	testing.expect_value(t, normalize_path(&a, "/"), "/")
	testing.expect_value(t, normalize_path(&a, "/a/b/../../../c"), "/c")
	testing.expect_value(t, normalize_path(&a, "a\\b\\..\\c"), "a/c")

	// join_path, dirname, basename.
	testing.expect_value(t, join_path(&a, "/proj/src", "./utils/math.ts"), "/proj/src/utils/math.ts")
	testing.expect_value(t, join_path(&a, "/proj/src", "../shared/index.ts"), "/proj/shared/index.ts")
	testing.expect_value(t, join_path(&a, "/proj/src", "/abs/file.ts"), "/abs/file.ts")

	testing.expect_value(t, dirname("/proj/src/app.ts"), "/proj/src")
	testing.expect_value(t, dirname("/app.ts"), "/")
	testing.expect_value(t, dirname("/"), "/")
	testing.expect_value(t, basename("/proj/src/app.ts"), "app.ts")
	testing.expect_value(t, basename("/proj/node_modules"), "node_modules")

	// Relative specifier & package name parsing + `@types` mangling.
	testing.expect(t, is_relative_specifier("./a"))
	testing.expect(t, is_relative_specifier("../a"))
	testing.expect(t, is_relative_specifier("."))
	testing.expect(t, is_relative_specifier(".."))
	testing.expect(t, is_relative_specifier("/abs/a"))
	testing.expect(t, !is_relative_specifier("lodash"))
	testing.expect(t, !is_relative_specifier("@babel/core"))
	testing.expect(t, !is_relative_specifier("#internal"))

	p1, s1 := parse_package_name("lodash/fp/map")
	testing.expect_value(t, p1, "lodash")
	testing.expect_value(t, s1, "fp/map")

	p2, s2 := parse_package_name("@babel/core/lib/parse")
	testing.expect_value(t, p2, "@babel/core")
	testing.expect_value(t, s2, "lib/parse")

	p3, s3 := parse_package_name("@scope/pkg")
	testing.expect_value(t, p3, "@scope/pkg")
	testing.expect_value(t, s3, "")

	testing.expect_value(t, mangle_scoped_package_name(&a, "@babel/core"), "babel__core")
	testing.expect_value(t, mangle_scoped_package_name(&a, "@babel/core/sub"), "babel__core/sub")
	testing.expect_value(t, mangle_scoped_package_name(&a, "node"), "node")
}

// =============================================================================
// 2. Relative Extension Substitution (.js -> .ts/.d.ts, .mjs -> .mts/.d.mts, .cjs -> .cts/.d.cts)
// =============================================================================

@(test)
test_relative_extension_substitution :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a, {reserve_size = 1024 * 1024, commit_size = 64 * 1024}), nil)
	defer arena.destroy(&a)

	fs: Mem_FS
	mem_fs_init(&fs)
	defer mem_fs_destroy(&fs)

	mem_fs_add_file(&fs, "/proj/src/entry.ts")
	mem_fs_add_file(&fs, "/proj/src/ts_mod.ts")
	mem_fs_add_file(&fs, "/proj/src/tsx_mod.tsx")
	mem_fs_add_file(&fs, "/proj/src/dts_mod.d.ts")
	mem_fs_add_file(&fs, "/proj/src/js_only.js")
	mem_fs_add_file(&fs, "/proj/src/esm_ts.mts")
	mem_fs_add_file(&fs, "/proj/src/esm_dts.d.mts")
	mem_fs_add_file(&fs, "/proj/src/cjs_ts.cts")
	mem_fs_add_file(&fs, "/proj/src/cjs_dts.d.cts")
	mem_fs_add_file(&fs, "/proj/src/data.json")
	mem_fs_add_file(&fs, "/proj/src/typed_data.json")
	mem_fs_add_file(&fs, "/proj/src/typed_data.d.json.ts")
	mem_fs_add_file(&fs, "/proj/src/styles.d.css.ts")

	r: Resolver
	resolver_init(&r, &a, mem_fs_hooks(&fs), Resolve_Options{
		mode                = .NodeNext,
		base_dir            = "/proj",
		resolve_json_module = true,
	})
	defer resolver_destroy(&r)

	// .js -> .ts / .tsx / .d.ts / .js fallback
	res_ts := resolve_module(&r, "/proj/src/entry.ts", "./ts_mod.js", .ESM_Import)
	testing.expect_value(t, res_ts.kind, Resolved_Module_Kind.Source_TS)
	testing.expect_value(t, res_ts.resolved_path, "/proj/src/ts_mod.ts")
	testing.expect(t, !res_ts.resolved_using_ts_extension)

	res_tsx := resolve_module(&r, "/proj/src/entry.ts", "./tsx_mod.js", .ESM_Import)
	testing.expect_value(t, res_tsx.kind, Resolved_Module_Kind.Source_TS)
	testing.expect_value(t, res_tsx.resolved_path, "/proj/src/tsx_mod.tsx")

	res_jsx := resolve_module(&r, "/proj/src/entry.ts", "./tsx_mod.jsx", .ESM_Import)
	testing.expect_value(t, res_jsx.kind, Resolved_Module_Kind.Source_TS)
	testing.expect_value(t, res_jsx.resolved_path, "/proj/src/tsx_mod.tsx")

	res_dts := resolve_module(&r, "/proj/src/entry.ts", "./dts_mod.js", .ESM_Import)
	testing.expect_value(t, res_dts.kind, Resolved_Module_Kind.Source_DTS)
	testing.expect_value(t, res_dts.resolved_path, "/proj/src/dts_mod.d.ts")

	res_js := resolve_module(&r, "/proj/src/entry.ts", "./js_only.js", .ESM_Import)
	testing.expect_value(t, res_js.kind, Resolved_Module_Kind.Source_JS)
	testing.expect_value(t, res_js.resolved_path, "/proj/src/js_only.js")

	// .mjs -> .mts / .d.mts
	res_mts := resolve_module(&r, "/proj/src/entry.ts", "./esm_ts.mjs", .ESM_Import)
	testing.expect_value(t, res_mts.kind, Resolved_Module_Kind.Source_TS)
	testing.expect_value(t, res_mts.resolved_path, "/proj/src/esm_ts.mts")

	res_dmts := resolve_module(&r, "/proj/src/entry.ts", "./esm_dts.mjs", .ESM_Import)
	testing.expect_value(t, res_dmts.kind, Resolved_Module_Kind.Source_DTS)
	testing.expect_value(t, res_dmts.resolved_path, "/proj/src/esm_dts.d.mts")

	// .cjs -> .cts / .d.cts
	res_cts := resolve_module(&r, "/proj/src/entry.ts", "./cjs_ts.cjs", .ESM_Import)
	testing.expect_value(t, res_cts.kind, Resolved_Module_Kind.Source_TS)
	testing.expect_value(t, res_cts.resolved_path, "/proj/src/cjs_ts.cts")

	res_dcts := resolve_module(&r, "/proj/src/entry.ts", "./cjs_dts.cjs", .ESM_Import)
	testing.expect_value(t, res_dcts.kind, Resolved_Module_Kind.Source_DTS)
	testing.expect_value(t, res_dcts.resolved_path, "/proj/src/cjs_dts.d.cts")

	// Direct .ts specifier flags resolved_using_ts_extension = true
	res_direct_ts := resolve_module(&r, "/proj/src/entry.ts", "./ts_mod.ts", .ESM_Import)
	testing.expect_value(t, res_direct_ts.kind, Resolved_Module_Kind.Source_TS)
	testing.expect_value(t, res_direct_ts.resolved_path, "/proj/src/ts_mod.ts")
	testing.expect(t, res_direct_ts.resolved_using_ts_extension)

	// JSON & .d.json.ts precedence
	res_json := resolve_module(&r, "/proj/src/entry.ts", "./data.json", .ESM_Import)
	testing.expect_value(t, res_json.kind, Resolved_Module_Kind.Json)
	testing.expect_value(t, res_json.resolved_path, "/proj/src/data.json")

	res_djson := resolve_module(&r, "/proj/src/entry.ts", "./typed_data.json", .ESM_Import)
	testing.expect_value(t, res_djson.kind, Resolved_Module_Kind.Source_DTS)
	testing.expect_value(t, res_djson.resolved_path, "/proj/src/typed_data.d.json.ts")

	// Arbitrary extension declaration file: ./styles.css -> ./styles.d.css.ts
	res_arb := resolve_module(&r, "/proj/src/entry.ts", "./styles.css", .ESM_Import)
	testing.expect_value(t, res_arb.kind, Resolved_Module_Kind.Source_DTS)
	testing.expect_value(t, res_arb.resolved_path, "/proj/src/styles.d.css.ts")

	// JSON disabled returns Unresolved
	r_no_json: Resolver
	resolver_init(&r_no_json, &a, mem_fs_hooks(&fs), Resolve_Options{
		mode                = .NodeNext,
		base_dir            = "/proj",
		resolve_json_module = false,
	})
	defer resolver_destroy(&r_no_json)
	res_json_off := resolve_module(&r_no_json, "/proj/src/entry.ts", "./data.json", .ESM_Import)
	testing.expect_value(t, res_json_off.kind, Resolved_Module_Kind.Unresolved)
}

// =============================================================================
// 3. Bundler Extensionless / index.ts vs NodeNext Strict ESM Enforcement
// =============================================================================

@(test)
test_bundler_vs_nodenext_strict_esm :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a, {reserve_size = 1024 * 1024, commit_size = 64 * 1024}), nil)
	defer arena.destroy(&a)

	fs: Mem_FS
	mem_fs_init(&fs)
	defer mem_fs_destroy(&fs)

	mem_fs_add_file(&fs, "/proj/src/app.ts")
	mem_fs_add_file(&fs, "/proj/src/app.mts")
	mem_fs_add_file(&fs, "/proj/src/app.cts")
	mem_fs_add_file(&fs, "/proj/src/utils.ts")
	mem_fs_add_file(&fs, "/proj/src/app.config.ts")
	mem_fs_add_file(&fs, "/proj/src/mod_mts.mts")
	mem_fs_add_file(&fs, "/proj/src/dir/index.ts")
	mem_fs_add_file(&fs, "/proj/src/typed_dir/index.d.ts")

	// Bundler mode allows extensionless, dotted filenames, and `/index.ts` / `/index.d.ts`.
	rb: Resolver
	resolver_init(&rb, &a, mem_fs_hooks(&fs), Resolve_Options{
		mode     = .Bundler,
		base_dir = "/proj",
	})
	defer resolver_destroy(&rb)

	r1 := resolve_module(&rb, "/proj/src/app.ts", "./utils", .ESM_Import)
	testing.expect_value(t, r1.kind, Resolved_Module_Kind.Source_TS)
	testing.expect_value(t, r1.resolved_path, "/proj/src/utils.ts")

	r2 := resolve_module(&rb, "/proj/src/app.ts", "./dir", .ESM_Import)
	testing.expect_value(t, r2.kind, Resolved_Module_Kind.Source_TS)
	testing.expect_value(t, r2.resolved_path, "/proj/src/dir/index.ts")

	r3 := resolve_module(&rb, "/proj/src/app.ts", "./typed_dir", .ESM_Import)
	testing.expect_value(t, r3.kind, Resolved_Module_Kind.Source_DTS)
	testing.expect_value(t, r3.resolved_path, "/proj/src/typed_dir/index.d.ts")

	r4 := resolve_module(&rb, "/proj/src/app.ts", "./app.config", .ESM_Import)
	testing.expect_value(t, r4.kind, Resolved_Module_Kind.Source_TS)
	testing.expect_value(t, r4.resolved_path, "/proj/src/app.config.ts")

	r5 := resolve_module(&rb, "/proj/src/app.ts", "./mod_mts", .ESM_Import)
	testing.expect_value(t, r5.kind, Resolved_Module_Kind.Source_TS)
	testing.expect_value(t, r5.resolved_path, "/proj/src/mod_mts.mts")

	// NodeNext mode strictly rejects extensionless relative ESM imports & directory index imports.
	rn: Resolver
	resolver_init(&rn, &a, mem_fs_hooks(&fs), Resolve_Options{
		mode     = .NodeNext,
		base_dir = "/proj",
	})
	defer resolver_destroy(&rn)

	n_err1 := resolve_module(&rn, "/proj/src/app.ts", "./utils", .ESM_Import)
	testing.expect_value(t, n_err1.kind, Resolved_Module_Kind.Unresolved)

	n_err2 := resolve_module(&rn, "/proj/src/app.ts", "./dir", .ESM_Import)
	testing.expect_value(t, n_err2.kind, Resolved_Module_Kind.Unresolved)

	n_ok := resolve_module(&rn, "/proj/src/app.ts", "./utils.js", .ESM_Import)
	testing.expect_value(t, n_ok.kind, Resolved_Module_Kind.Source_TS)
	testing.expect_value(t, n_ok.resolved_path, "/proj/src/utils.ts")

	// NodeNext CJS require allows extensionless & directory index.
	n_cjs := resolve_module(&rn, "/proj/src/app.ts", "./dir", .CJS_Require)
	testing.expect_value(t, n_cjs.kind, Resolved_Module_Kind.Source_TS)
	testing.expect_value(t, n_cjs.resolved_path, "/proj/src/dir/index.ts")

	// NodeNext Type_Import differentiates `.mts` (strict ESM) vs `.cts` (CJS) in the same directory!
	n_type_mts := resolve_module(&rn, "/proj/src/app.mts", "./utils", .Type_Import)
	testing.expect_value(t, n_type_mts.kind, Resolved_Module_Kind.Unresolved)

	n_type_cts := resolve_module(&rn, "/proj/src/app.cts", "./utils", .Type_Import)
	testing.expect_value(t, n_type_cts.kind, Resolved_Module_Kind.Source_TS)
	testing.expect_value(t, n_type_cts.resolved_path, "/proj/src/utils.ts")
}

// =============================================================================
// 4. `tsconfig` `paths` & `rootDirs` Virtual Merge
// =============================================================================

@(test)
test_tsconfig_paths_and_root_dirs :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a, {reserve_size = 1024 * 1024, commit_size = 64 * 1024}), nil)
	defer arena.destroy(&a)

	fs: Mem_FS
	mem_fs_init(&fs)
	defer mem_fs_destroy(&fs)

	mem_fs_add_file(&fs, "/proj/src/app.ts")
	mem_fs_add_file(&fs, "/proj/src/config.ts")
	mem_fs_add_file(&fs, "/proj/src/utils/math.ts")
	mem_fs_add_file(&fs, "/proj/src/ui/Button.tsx")
	mem_fs_add_file(&fs, "/proj/gen/views/header.ts")
	mem_fs_add_file(&fs, "/proj/src/views/page.ts")
	mem_fs_add_file(&fs, "/proj/src/views/local.ts")
	mem_fs_add_file(&fs, "/proj/gen/views/local.ts")

	targets_exact := [?]string{"./src/config.ts"}
	targets_star := [?]string{"./gen/*", "./src/*"}
	targets_comp := [?]string{"./src/ui/*"}

	paths := [?]Path_Rule{
		{pattern = "app-config", targets = targets_exact[:]},
		{pattern = "@/*", targets = targets_star[:]},
		{pattern = "@/components/*", targets = targets_comp[:]},
	}
	root_dirs := [?]string{"/proj/src", "/proj/gen"}

	r: Resolver
	resolver_init(&r, &a, mem_fs_hooks(&fs), Resolve_Options{
		mode           = .Bundler,
		base_dir       = "/proj",
		paths_base_dir = "/proj",
		paths          = paths[:],
		root_dirs      = root_dirs[:],
	})
	defer resolver_destroy(&r)

	// Exact path rule.
	p_exact := resolve_module(&r, "/proj/src/app.ts", "app-config", .ESM_Import)
	testing.expect_value(t, p_exact.kind, Resolved_Module_Kind.Source_TS)
	testing.expect_value(t, p_exact.resolved_path, "/proj/src/config.ts")
	testing.expect(t, !p_exact.resolved_using_ts_extension)

	// Wildcard with multiple targets fallback (`./gen/utils/math` missing -> falls back to `./src/utils/math.ts`).
	p_fallback := resolve_module(&r, "/proj/src/app.ts", "@/utils/math", .ESM_Import)
	testing.expect_value(t, p_fallback.kind, Resolved_Module_Kind.Source_TS)
	testing.expect_value(t, p_fallback.resolved_path, "/proj/src/utils/math.ts")

	// Longest-prefix priority: `@/components/*` beats `@/*`.
	p_longest := resolve_module(&r, "/proj/src/app.ts", "@/components/Button", .ESM_Import)
	testing.expect_value(t, p_longest.kind, Resolved_Module_Kind.Source_TS)
	testing.expect_value(t, p_longest.resolved_path, "/proj/src/ui/Button.tsx")

	// rootDirs virtual merge: `./header` from `/proj/src/views/page.ts` resolves into `/proj/gen/views/header.ts`.
	rd_gen := resolve_module(&r, "/proj/src/views/page.ts", "./header", .ESM_Import)
	testing.expect_value(t, rd_gen.kind, Resolved_Module_Kind.Source_TS)
	testing.expect_value(t, rd_gen.resolved_path, "/proj/gen/views/header.ts")

	// rootDirs primary directory takes precedence when file exists in both.
	rd_prim := resolve_module(&r, "/proj/src/views/page.ts", "./local", .ESM_Import)
	testing.expect_value(t, rd_prim.kind, Resolved_Module_Kind.Source_TS)
	testing.expect_value(t, rd_prim.resolved_path, "/proj/src/views/local.ts")
}

// =============================================================================
// 5. `package.json` `exports` (Conditions, Nested, Wildcards, Null-Block, Self-Ref)
// =============================================================================

@(test)
test_package_json_exports :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a, {reserve_size = 1024 * 1024, commit_size = 64 * 1024}), nil)
	defer arena.destroy(&a)

	fs: Mem_FS
	mem_fs_init(&fs)
	defer mem_fs_destroy(&fs)

	// Self-referencing project package.
	mem_fs_add_file(&fs, "/proj/package.json", `{
		"name": "my-app",
		"version": "1.0.0",
		"type": "module",
		"exports": {
			".": "./src/index.ts",
			"./utils": "./src/utils.ts"
		}
	}`)
	mem_fs_add_file(&fs, "/proj/src/index.ts")
	mem_fs_add_file(&fs, "/proj/src/utils.ts")
	mem_fs_add_file(&fs, "/proj/src/consumer.ts")

	// External library with rich conditional exports, wildcards, nested conditions, null-blocks.
	mem_fs_add_file(&fs, "/proj/node_modules/cool-lib/package.json", `{
		"name": "cool-lib",
		"version": "2.3.0",
		"exports": {
			".": {
				"svelte": "./dist/svelte.d.ts",
				"import": {
					"types": "./dist/esm/index.d.mts",
					"default": "./dist/esm/index.mjs"
				},
				"require": {
					"types": "./dist/cjs/index.d.cts",
					"default": "./dist/cjs/index.cjs"
				},
				"default": "./dist/fallback.js"
			},
			"./*": "./dist/sub/*.d.ts",
			"./features/*.js": "./dist/features/*.d.ts",
			"./internal": null,
			"./internal/*": null,
			"./array-fb": ["./dist/missing.d.ts", "./dist/found.d.ts"]
		}
	}`)
	mem_fs_add_file(&fs, "/proj/node_modules/cool-lib/dist/esm/index.d.mts")
	mem_fs_add_file(&fs, "/proj/node_modules/cool-lib/dist/esm/index.mjs")
	mem_fs_add_file(&fs, "/proj/node_modules/cool-lib/dist/cjs/index.d.cts")
	mem_fs_add_file(&fs, "/proj/node_modules/cool-lib/dist/cjs/index.cjs")
	mem_fs_add_file(&fs, "/proj/node_modules/cool-lib/dist/svelte.d.ts")
	mem_fs_add_file(&fs, "/proj/node_modules/cool-lib/dist/sub/helper.d.ts")
	mem_fs_add_file(&fs, "/proj/node_modules/cool-lib/dist/features/auth.d.ts")
	mem_fs_add_file(&fs, "/proj/node_modules/cool-lib/dist/found.d.ts")
	// Physical files that MUST NOT be accessible because of strict `exports` encapsulation:
	mem_fs_add_file(&fs, "/proj/node_modules/cool-lib/internal.ts")
	mem_fs_add_file(&fs, "/proj/node_modules/cool-lib/dist/sub/internal/secret.d.ts")
	mem_fs_add_file(&fs, "/proj/node_modules/cool-lib/secret.ts")

	r: Resolver
	resolver_init(&r, &a, mem_fs_hooks(&fs), Resolve_Options{
		mode     = .NodeNext,
		base_dir = "/proj",
	})
	defer resolver_destroy(&r)

	// Nested `import` -> `types` condition.
	r_esm := resolve_module(&r, "/proj/src/consumer.ts", "cool-lib", .ESM_Import)
	testing.expect_value(t, r_esm.kind, Resolved_Module_Kind.Source_DTS)
	testing.expect_value(t, r_esm.resolved_path, "/proj/node_modules/cool-lib/dist/esm/index.d.mts")
	testing.expect_value(t, r_esm.package_name, "cool-lib")
	testing.expect(t, r_esm.is_external_library)

	// Nested `require` -> `types` condition.
	r_cjs := resolve_module(&r, "/proj/src/consumer.ts", "cool-lib", .CJS_Require)
	testing.expect_value(t, r_cjs.kind, Resolved_Module_Kind.Source_DTS)
	testing.expect_value(t, r_cjs.resolved_path, "/proj/node_modules/cool-lib/dist/cjs/index.d.cts")

	// Wildcard `./*` export.
	r_wild := resolve_module(&r, "/proj/src/consumer.ts", "cool-lib/helper", .ESM_Import)
	testing.expect_value(t, r_wild.kind, Resolved_Module_Kind.Source_DTS)
	testing.expect_value(t, r_wild.resolved_path, "/proj/node_modules/cool-lib/dist/sub/helper.d.ts")

	// Pattern with trailer `./features/*.js` beats `./*` by longest prefix.
	r_trailer := resolve_module(&r, "/proj/src/consumer.ts", "cool-lib/features/auth.js", .ESM_Import)
	testing.expect_value(t, r_trailer.kind, Resolved_Module_Kind.Source_DTS)
	testing.expect_value(t, r_trailer.resolved_path, "/proj/node_modules/cool-lib/dist/features/auth.d.ts")

	// Fallback array skips missing entry and resolves second entry.
	r_arr := resolve_module(&r, "/proj/src/consumer.ts", "cool-lib/array-fb", .ESM_Import)
	testing.expect_value(t, r_arr.kind, Resolved_Module_Kind.Source_DTS)
	testing.expect_value(t, r_arr.resolved_path, "/proj/node_modules/cool-lib/dist/found.d.ts")

	// Null-blocked exact subpath (`./internal: null`) MUST NOT leak physical `internal.ts`.
	r_null1 := resolve_module(&r, "/proj/src/consumer.ts", "cool-lib/internal", .ESM_Import)
	testing.expect_value(t, r_null1.kind, Resolved_Module_Kind.Unresolved)

	// Null-blocked wildcard subpath (`./internal/*: null`) overrides `./*` by longest prefix!
	r_null2 := resolve_module(&r, "/proj/src/consumer.ts", "cool-lib/internal/secret", .ESM_Import)
	testing.expect_value(t, r_null2.kind, Resolved_Module_Kind.Unresolved)

	// Unexported physical file blocked by strict `exports` encapsulation.
	r_unexp := resolve_module(&r, "/proj/src/consumer.ts", "cool-lib/secret", .ESM_Import)
	testing.expect_value(t, r_unexp.kind, Resolved_Module_Kind.Unresolved)

	// Self-referencing package name via nearest `package.json` `exports`.
	r_self := resolve_module(&r, "/proj/src/consumer.ts", "my-app/utils", .ESM_Import)
	testing.expect_value(t, r_self.kind, Resolved_Module_Kind.Source_TS)
	testing.expect_value(t, r_self.resolved_path, "/proj/src/utils.ts")
	testing.expect_value(t, r_self.package_name, "my-app")
	testing.expect(t, !r_self.is_external_library)

	// Custom condition `"svelte"` matches first in `exports["."]`.
	custom := [?]string{"svelte"}
	r_custom: Resolver
	resolver_init(&r_custom, &a, mem_fs_hooks(&fs), Resolve_Options{
		mode              = .Bundler,
		base_dir          = "/proj",
		custom_conditions = custom[:],
	})
	defer resolver_destroy(&r_custom)

	r_sv := resolve_module(&r_custom, "/proj/src/consumer.ts", "cool-lib", .ESM_Import)
	testing.expect_value(t, r_sv.kind, Resolved_Module_Kind.Source_DTS)
	testing.expect_value(t, r_sv.resolved_path, "/proj/node_modules/cool-lib/dist/svelte.d.ts")
}

// =============================================================================
// 6. `package.json` Subpath `#imports`
// =============================================================================

@(test)
test_package_json_subpath_imports :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a, {reserve_size = 1024 * 1024, commit_size = 64 * 1024}), nil)
	defer arena.destroy(&a)

	fs: Mem_FS
	mem_fs_init(&fs)
	defer mem_fs_destroy(&fs)

	mem_fs_add_file(&fs, "/proj/package.json", `{
		"name": "subpath-app",
		"imports": {
			"#utils": "./src/utils.ts",
			"#internal/*": "./src/internal/*.ts",
			"#env": {
				"node": "./src/env-node.ts",
				"default": "./src/env-browser.ts"
			},
			"#dep": "real-pkg",
			"#blocked": null
		}
	}`)
	mem_fs_add_file(&fs, "/proj/src/nested/page.ts")
	mem_fs_add_file(&fs, "/proj/src/utils.ts")
	mem_fs_add_file(&fs, "/proj/src/internal/crypto.ts")
	mem_fs_add_file(&fs, "/proj/src/env-node.ts")
	mem_fs_add_file(&fs, "/proj/src/env-browser.ts")
	mem_fs_add_file(&fs, "/proj/node_modules/real-pkg/package.json", `{"name":"real-pkg","types":"./index.d.ts"}`)
	mem_fs_add_file(&fs, "/proj/node_modules/real-pkg/index.d.ts")

	// NodeNext enables `"node"` condition.
	rn: Resolver
	resolver_init(&rn, &a, mem_fs_hooks(&fs), Resolve_Options{
		mode     = .NodeNext,
		base_dir = "/proj",
	})
	defer resolver_destroy(&rn)

	r1 := resolve_module(&rn, "/proj/src/nested/page.ts", "#utils", .ESM_Import)
	testing.expect_value(t, r1.kind, Resolved_Module_Kind.Source_TS)
	testing.expect_value(t, r1.resolved_path, "/proj/src/utils.ts")

	r2 := resolve_module(&rn, "/proj/src/nested/page.ts", "#internal/crypto", .ESM_Import)
	testing.expect_value(t, r2.kind, Resolved_Module_Kind.Source_TS)
	testing.expect_value(t, r2.resolved_path, "/proj/src/internal/crypto.ts")

	r3 := resolve_module(&rn, "/proj/src/nested/page.ts", "#env", .ESM_Import)
	testing.expect_value(t, r3.kind, Resolved_Module_Kind.Source_TS)
	testing.expect_value(t, r3.resolved_path, "/proj/src/env-node.ts")

	// Remapped bare package specifier via `#imports`.
	r4 := resolve_module(&rn, "/proj/src/nested/page.ts", "#dep", .ESM_Import)
	testing.expect_value(t, r4.kind, Resolved_Module_Kind.Source_DTS)
	testing.expect_value(t, r4.resolved_path, "/proj/node_modules/real-pkg/index.d.ts")
	testing.expect(t, r4.is_external_library)

	// Null-blocked `#imports`.
	r5 := resolve_module(&rn, "/proj/src/nested/page.ts", "#blocked", .ESM_Import)
	testing.expect_value(t, r5.kind, Resolved_Module_Kind.Unresolved)

	// Bundler does NOT enable `"node"` condition -> hits `"default"`.
	rb: Resolver
	resolver_init(&rb, &a, mem_fs_hooks(&fs), Resolve_Options{
		mode     = .Bundler,
		base_dir = "/proj",
	})
	defer resolver_destroy(&rb)

	r_b := resolve_module(&rb, "/proj/src/nested/page.ts", "#env", .ESM_Import)
	testing.expect_value(t, r_b.kind, Resolved_Module_Kind.Source_TS)
	testing.expect_value(t, r_b.resolved_path, "/proj/src/env-browser.ts")
}

// =============================================================================
// 7. `@types/*`, Scoped Mangling, Ancestor Walk, `typesVersions`, Symlinks & `type_roots`
// =============================================================================

@(test)
test_node_modules_at_types_and_type_roots :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a, {reserve_size = 1024 * 1024, commit_size = 64 * 1024}), nil)
	defer arena.destroy(&a)

	fs: Mem_FS
	mem_fs_init(&fs)
	defer mem_fs_destroy(&fs)

	mem_fs_add_file(&fs, "/repo/packages/web/src/index.ts")
	// Root hoisted `@types/node` and `@types/babel__core`.
	mem_fs_add_file(&fs, "/repo/node_modules/@types/node/package.json", `{"name":"@types/node","types":"./index.d.ts"}`)
	mem_fs_add_file(&fs, "/repo/node_modules/@types/node/index.d.ts")
	mem_fs_add_file(&fs, "/repo/node_modules/@types/babel__core/package.json", `{"name":"@types/babel__core","types":"./index.d.ts"}`)
	mem_fs_add_file(&fs, "/repo/node_modules/@types/babel__core/index.d.ts")
	mem_fs_add_file(&fs, "/repo/node_modules/@types/babel__core/sub.d.ts")

	// Untyped JS package in closer `node_modules` + hoisted `@types/legacy-lib` in root `node_modules`.
	// TypeScript two-pass resolution MUST prefer hoisted `@types/legacy-lib` over closer untyped `.js`!
	mem_fs_add_file(&fs, "/repo/packages/web/node_modules/legacy-lib/package.json", `{"name":"legacy-lib","main":"./index.js"}`)
	mem_fs_add_file(&fs, "/repo/packages/web/node_modules/legacy-lib/index.js")
	mem_fs_add_file(&fs, "/repo/node_modules/@types/legacy-lib/index.d.ts")

	// Package using `typesVersions`.
	mem_fs_add_file(&fs, "/repo/node_modules/tv-pkg/package.json", `{
		"name": "tv-pkg",
		"types": "./index.d.ts",
		"typesVersions": {
			">=4.0": {
				"*": ["ts4/*"]
			}
		}
	}`)
	mem_fs_add_file(&fs, "/repo/node_modules/tv-pkg/index.d.ts")
	mem_fs_add_file(&fs, "/repo/node_modules/tv-pkg/ts4/index.d.ts")
	mem_fs_add_file(&fs, "/repo/node_modules/tv-pkg/ts4/sub.d.ts")

	// Symlinked package in pnpm-style store.
	mem_fs_add_file(&fs, "/repo/node_modules/linked-pkg/index.d.ts")
	mem_fs_add_file(&fs, "/repo/store/linked-pkg@1.0.0/index.d.ts")
	mem_fs_add_symlink(&fs, "/repo/node_modules/linked-pkg/index.d.ts", "/repo/store/linked-pkg@1.0.0/index.d.ts")

	// Custom `type_roots`.
	mem_fs_add_file(&fs, "/repo/custom_types/my-global/index.d.ts")

	type_roots := [?]string{"/repo/custom_types"}

	r: Resolver
	resolver_init(&r, &a, mem_fs_hooks(&fs), Resolve_Options{
		mode       = .Bundler,
		base_dir   = "/repo/packages/web",
		type_roots = type_roots[:],
	})
	defer resolver_destroy(&r)

	// `@types/node` via ancestor walk.
	r_node := resolve_module(&r, "/repo/packages/web/src/index.ts", "node", .ESM_Import)
	testing.expect_value(t, r_node.kind, Resolved_Module_Kind.Source_DTS)
	testing.expect_value(t, r_node.resolved_path, "/repo/node_modules/@types/node/index.d.ts")
	testing.expect(t, r_node.is_external_library)

	// Scoped `@babel/core` -> `@types/babel__core` + subpath.
	r_babel := resolve_module(&r, "/repo/packages/web/src/index.ts", "@babel/core", .ESM_Import)
	testing.expect_value(t, r_babel.kind, Resolved_Module_Kind.Source_DTS)
	testing.expect_value(t, r_babel.resolved_path, "/repo/node_modules/@types/babel__core/index.d.ts")

	r_babel_sub := resolve_module(&r, "/repo/packages/web/src/index.ts", "@babel/core/sub", .ESM_Import)
	testing.expect_value(t, r_babel_sub.kind, Resolved_Module_Kind.Source_DTS)
	testing.expect_value(t, r_babel_sub.resolved_path, "/repo/node_modules/@types/babel__core/sub.d.ts")

	// Two-pass priority: hoisted `@types/legacy-lib` wins over closer untyped JS.
	r_legacy := resolve_module(&r, "/repo/packages/web/src/index.ts", "legacy-lib", .ESM_Import)
	testing.expect_value(t, r_legacy.kind, Resolved_Module_Kind.Source_DTS)
	testing.expect_value(t, r_legacy.resolved_path, "/repo/node_modules/@types/legacy-lib/index.d.ts")

	// `typesVersions` redirect for both root and subpath.
	r_tv_root := resolve_module(&r, "/repo/packages/web/src/index.ts", "tv-pkg", .ESM_Import)
	testing.expect_value(t, r_tv_root.kind, Resolved_Module_Kind.Source_DTS)
	testing.expect_value(t, r_tv_root.resolved_path, "/repo/node_modules/tv-pkg/ts4/index.d.ts")

	r_tv_sub := resolve_module(&r, "/repo/packages/web/src/index.ts", "tv-pkg/sub", .ESM_Import)
	testing.expect_value(t, r_tv_sub.kind, Resolved_Module_Kind.Source_DTS)
	testing.expect_value(t, r_tv_sub.resolved_path, "/repo/node_modules/tv-pkg/ts4/sub.d.ts")

	// Symlink canonicalized via `realpath`.
	r_link := resolve_module(&r, "/repo/packages/web/src/index.ts", "linked-pkg", .ESM_Import)
	testing.expect_value(t, r_link.kind, Resolved_Module_Kind.Source_DTS)
	testing.expect_value(t, r_link.resolved_path, "/repo/store/linked-pkg@1.0.0/index.d.ts")

	// `resolve_type_reference_directive`: custom `type_roots` primary + `@types` secondary.
	tr_custom := resolve_type_reference_directive(&r, "my-global", "/repo/packages/web/src/index.ts")
	testing.expect_value(t, tr_custom.kind, Resolved_Module_Kind.Source_DTS)
	testing.expect_value(t, tr_custom.resolved_path, "/repo/custom_types/my-global/index.d.ts")

	tr_node := resolve_module(&r, "/repo/packages/web/src/index.ts", "node", .Triple_Slash_Types)
	testing.expect_value(t, tr_node.kind, Resolved_Module_Kind.Source_DTS)
	testing.expect_value(t, tr_node.resolved_path, "/repo/node_modules/@types/node/index.d.ts")
}

// =============================================================================
// 8. Ambient Modules (Exact, Wildcard, Specificity, Physical Precedence)
// =============================================================================

@(test)
test_ambient_modules :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a, {reserve_size = 1024 * 1024, commit_size = 64 * 1024}), nil)
	defer arena.destroy(&a)

	fs: Mem_FS
	mem_fs_init(&fs)
	defer mem_fs_destroy(&fs)

	mem_fs_add_file(&fs, "/proj/src/app.ts")
	mem_fs_add_file(&fs, "/proj/src/real.d.css.ts")

	ambient := [?]string{
		"virtual:env",
		"virtual:*",
		"virtual:env/*",
		"*.svelte",
		"*.css",
		"$app/*",
	}

	r: Resolver
	resolver_init(&r, &a, mem_fs_hooks(&fs), Resolve_Options{
		mode            = .Bundler,
		base_dir        = "/proj",
		ambient_modules = ambient[:],
	})
	defer resolver_destroy(&r)

	// Exact match beats wildcard `virtual:*`.
	r1 := resolve_module(&r, "/proj/src/app.ts", "virtual:env", .ESM_Import)
	testing.expect_value(t, r1.kind, Resolved_Module_Kind.Ambient_Module)
	testing.expect_value(t, r1.matched_ambient, "virtual:env")

	// More-specific wildcard `virtual:env/*` beats `virtual:*`.
	r2 := resolve_module(&r, "/proj/src/app.ts", "virtual:env/public", .ESM_Import)
	testing.expect_value(t, r2.kind, Resolved_Module_Kind.Ambient_Module)
	testing.expect_value(t, r2.matched_ambient, "virtual:env/*")

	// Relative `.svelte` / `.css` fallback to wildcard ambient module.
	r3 := resolve_module(&r, "/proj/src/app.ts", "./Button.svelte", .ESM_Import)
	testing.expect_value(t, r3.kind, Resolved_Module_Kind.Ambient_Module)
	testing.expect_value(t, r3.matched_ambient, "*.svelte")

	r4 := resolve_module(&r, "/proj/src/app.ts", "./theme.css", .ESM_Import)
	testing.expect_value(t, r4.kind, Resolved_Module_Kind.Ambient_Module)
	testing.expect_value(t, r4.matched_ambient, "*.css")

	// SvelteKit-style `$app/stores`.
	r5 := resolve_module(&r, "/proj/src/app.ts", "$app/stores", .ESM_Import)
	testing.expect_value(t, r5.kind, Resolved_Module_Kind.Ambient_Module)
	testing.expect_value(t, r5.matched_ambient, "$app/*")

	// Physical `.d.css.ts` file takes precedence over ambient `*.css`!
	r6 := resolve_module(&r, "/proj/src/app.ts", "./real.css", .ESM_Import)
	testing.expect_value(t, r6.kind, Resolved_Module_Kind.Source_DTS)
	testing.expect_value(t, r6.resolved_path, "/proj/src/real.d.css.ts")
}

// =============================================================================
// 9. Triple-Slash Directives (Real Parser Integration + Spans + Stop After Code)
// =============================================================================

@(test)
test_triple_slash_directives :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a, {reserve_size = 1024 * 1024, commit_size = 64 * 1024}), nil)
	defer arena.destroy(&a)

	src :=
		"// leading normal comment\n" +
		"/* block license */\n" +
		"/// <reference path=\"./globals.d.ts\" />\n" +
		"///   <reference   types = 'node'  resolution-mode=\"import\" preserve=\"true\" />\n" +
		"/// <reference lib='es2022' />\n" +
		"/// <reference NO-DEFAULT-LIB=\"TRUE\" />\n" +
		"/// <amd-module name=\"LegacyMod\" />\n" +
		"/// not an xml directive\n" +
		"export const x = 1;\n" +
		"/// <reference path=\"./after-code.d.ts\" />\n"

	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "entry.ts", src, {language = .TypeScript})
	testing.expect_value(t, sf_err, nil)

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, context.allocator), nil)
	defer diag.bag_destroy(&bag)

	parsed := parser.parse(&a, &sf, &bag)
	testing.expect(t, parsed.program != nil)
	testing.expect(t, !parsed.has_errors)

	res := scan_triple_slash_directives(&a, parsed.program, sf.text)
	testing.expect(t, res.no_default_lib)
	testing.expect_value(t, len(res.directives), 4)

	// 1. path
	d0 := res.directives[0]
	testing.expect_value(t, d0.kind, Triple_Slash_Kind.Path)
	testing.expect_value(t, d0.value, "./globals.d.ts")
	s0, ok0 := sp.slice(d0.value_span, sf.text)
	testing.expect(t, ok0)
	testing.expect_value(t, s0, "./globals.d.ts")

	// 2. types with single quotes, resolution-mode, preserve
	d1 := res.directives[1]
	testing.expect_value(t, d1.kind, Triple_Slash_Kind.Types)
	testing.expect_value(t, d1.value, "node")
	testing.expect_value(t, d1.resolution_mode, Triple_Slash_Resolution_Mode.Import)
	testing.expect(t, d1.preserve)
	s1, ok1 := sp.slice(d1.value_span, sf.text)
	testing.expect(t, ok1)
	testing.expect_value(t, s1, "node")

	// 3. lib
	d2 := res.directives[2]
	testing.expect_value(t, d2.kind, Triple_Slash_Kind.Lib)
	testing.expect_value(t, d2.value, "es2022")
	s2, ok2 := sp.slice(d2.value_span, sf.text)
	testing.expect(t, ok2)
	testing.expect_value(t, s2, "es2022")

	// 4. case-insensitive no-default-lib
	d3 := res.directives[3]
	testing.expect_value(t, d3.kind, Triple_Slash_Kind.No_Default_Lib)
	testing.expect_value(t, d3.value, "TRUE")
	s3, ok3 := sp.slice(d3.value_span, sf.text)
	testing.expect(t, ok3)
	testing.expect_value(t, s3, "TRUE")

	// Verify directive after `"use strict"` is also ignored.
	src2 :=
		"\"use strict\";\n" +
		"/// <reference path=\"./ignored.d.ts\" />\n"
	sf2, sf2_err := source.from_string(sp.SOURCE_ID_FIRST, "strict.ts", src2, {language = .TypeScript})
	testing.expect_value(t, sf2_err, nil)
	parsed2 := parser.parse(&a, &sf2, &bag)
	res2 := scan_triple_slash_directives(&a, parsed2.program, sf2.text)
	testing.expect_value(t, len(res2.directives), 0)
	testing.expect(t, !res2.no_default_lib)
}

// =============================================================================
// 10. Cache Hit Determinism & Zero Implicit `context.allocator` Proof
// =============================================================================

@(test)
test_cache_determinism_and_zero_context_alloc :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a, {reserve_size = 2 * 1024 * 1024, commit_size = 64 * 1024}), nil)
	defer arena.destroy(&a)

	fs: Mem_FS
	mem_fs_init(&fs)
	defer mem_fs_destroy(&fs)

	mem_fs_add_file(&fs, "/proj/package.json", `{"name":"app","type":"module"}`)
	mem_fs_add_file(&fs, "/proj/src/a.ts")
	mem_fs_add_file(&fs, "/proj/src/b.ts")
	mem_fs_add_file(&fs, "/proj/node_modules/pkg/package.json", `{
		"name": "pkg",
		"exports": { ".": { "types": "./index.d.ts", "default": "./index.js" } }
	}`)
	mem_fs_add_file(&fs, "/proj/node_modules/pkg/index.d.ts")

	// Prove ZERO implicit context.allocator usage across init, resolution, package.json parsing, and caching!
	prev_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	defer {
		context.allocator = prev_alloc
	}

	r: Resolver
	resolver_init(&r, &a, mem_fs_hooks(&fs), Resolve_Options{
		mode     = .NodeNext,
		base_dir = "/proj",
	})
	defer resolver_destroy(&r)

	res1 := resolve_module(&r, "/proj/src/a.ts", "pkg", .ESM_Import)
	testing.expect_value(t, res1.kind, Resolved_Module_Kind.Source_DTS)
	testing.expect_value(t, res1.resolved_path, "/proj/node_modules/pkg/index.d.ts")
	testing.expect_value(t, r.cache_misses, u64(1))
	testing.expect_value(t, r.cache_hits, u64(0))
	reads_after_first := fs.read_count

	// Second call from a different file in the SAME directory hits the resolution cache with ZERO arena growth!
	used_before_hit := arena.total_used(&a)
	res2 := resolve_module(&r, "/proj/src/b.ts", "pkg", .ESM_Import)
	testing.expect_value(t, res2, res1)
	testing.expect_value(t, r.cache_hits, u64(1))
	testing.expect_value(t, r.cache_misses, u64(1))
	testing.expect_value(t, fs.read_count, reads_after_first)
	testing.expect_value(t, arena.total_used(&a), used_before_hit)

	// Different import kind misses result cache, but hits `package.json` cache (zero extra reads!).
	res3 := resolve_module(&r, "/proj/src/a.ts", "pkg", .CJS_Require)
	testing.expect_value(t, res3.kind, Resolved_Module_Kind.Source_DTS)
	testing.expect_value(t, r.cache_misses, u64(2))
	testing.expect_value(t, fs.read_count, reads_after_first)
	testing.expect(t, r.pkg_cache_hits > 0)
}

// =============================================================================
// 11. Node10 Legacy Mode, Node16 Dynamic Import, String Shorthand Exports,
//     preserve_symlinks, Embedded base_offset Spans, and OS FS Hooks
// =============================================================================

@(test)
test_modes_shorthand_exports_and_embedded_spans :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a, {reserve_size = 1024 * 1024, commit_size = 64 * 1024}), nil)
	defer arena.destroy(&a)

	fs: Mem_FS
	mem_fs_init(&fs)
	defer mem_fs_destroy(&fs)

	mem_fs_add_file(&fs, "/proj/src/app.ts")
	mem_fs_add_file(&fs, "/proj/src/ref.d.ts")
	mem_fs_add_file(&fs, "/proj/src/lazy.ts")

	// Package with string shorthand exports pointing to `.js` with sibling `.d.ts`.
	mem_fs_add_file(&fs, "/proj/node_modules/short-pkg/package.json", `{
		"name": "short-pkg",
		"main": "./legacy.js",
		"types": "./legacy.d.ts",
		"exports": "./dist/entry.js"
	}`)
	mem_fs_add_file(&fs, "/proj/node_modules/short-pkg/dist/entry.js")
	mem_fs_add_file(&fs, "/proj/node_modules/short-pkg/dist/entry.d.ts")
	mem_fs_add_file(&fs, "/proj/node_modules/short-pkg/legacy.d.ts")

	// Symlinked package for preserve_symlinks test.
	mem_fs_add_file(&fs, "/proj/node_modules/sym-pkg/index.d.ts")
	mem_fs_add_file(&fs, "/proj/store/sym-pkg/index.d.ts")
	mem_fs_add_symlink(&fs, "/proj/node_modules/sym-pkg/index.d.ts", "/proj/store/sym-pkg/index.d.ts")

	// Node16: string shorthand `exports` resolves sibling `.d.ts`; Dynamic_Import enforces strict ESM;
	// Triple_Slash_Path allows extensionless relative ref; preserve_symlinks keeps symlink path.
	r16: Resolver
	resolver_init(&r16, &a, mem_fs_hooks(&fs), Resolve_Options{
		mode              = .Node16,
		base_dir          = "/proj",
		preserve_symlinks = true,
	})
	defer resolver_destroy(&r16)

	r_short := resolve_module(&r16, "/proj/src/app.ts", "short-pkg", .ESM_Import)
	testing.expect_value(t, r_short.kind, Resolved_Module_Kind.Source_DTS)
	testing.expect_value(t, r_short.resolved_path, "/proj/node_modules/short-pkg/dist/entry.d.ts")

	r_dyn_bad := resolve_module(&r16, "/proj/src/app.ts", "./lazy", .Dynamic_Import)
	testing.expect_value(t, r_dyn_bad.kind, Resolved_Module_Kind.Unresolved)

	r_dyn_ok := resolve_module(&r16, "/proj/src/app.ts", "./lazy.js", .Dynamic_Import)
	testing.expect_value(t, r_dyn_ok.kind, Resolved_Module_Kind.Source_TS)
	testing.expect_value(t, r_dyn_ok.resolved_path, "/proj/src/lazy.ts")

	r_tspath := resolve_module(&r16, "/proj/src/app.ts", "./ref", .Triple_Slash_Path)
	testing.expect_value(t, r_tspath.kind, Resolved_Module_Kind.Source_DTS)
	testing.expect_value(t, r_tspath.resolved_path, "/proj/src/ref.d.ts")

	r_sym := resolve_module(&r16, "/proj/src/app.ts", "sym-pkg", .ESM_Import)
	testing.expect_value(t, r_sym.kind, Resolved_Module_Kind.Source_DTS)
	testing.expect_value(t, r_sym.resolved_path, "/proj/node_modules/sym-pkg/index.d.ts")

	// Node10 ignores `exports` and resolves `types` field instead.
	r10: Resolver
	resolver_init(&r10, &a, mem_fs_hooks(&fs), Resolve_Options{
		mode     = .Node10,
		base_dir = "/proj",
	})
	defer resolver_destroy(&r10)

	r_legacy := resolve_module(&r10, "/proj/src/app.ts", "short-pkg", .ESM_Import)
	testing.expect_value(t, r_legacy.kind, Resolved_Module_Kind.Source_DTS)
	testing.expect_value(t, r_legacy.resolved_path, "/proj/node_modules/short-pkg/legacy.d.ts")

	// Embedded script with non-zero `base_offset` (e.g. Svelte/Vue `<script lang="ts">`) preserves host spans!
	emb_src := "/// <reference types=\"svelte\" resolution-mode=\"require\" />\nconst n = 1;\n"
	sf, sf_err := source.from_string(
		sp.SOURCE_ID_FIRST,
		"Comp.svelte",
		emb_src,
		{language = .TypeScript, base_offset = 100},
	)
	testing.expect_value(t, sf_err, nil)

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, context.allocator), nil)
	defer diag.bag_destroy(&bag)

	parsed := parser.parse(&a, &sf, &bag)
	ts_res := scan_triple_slash_directives(&a, parsed.program, sf.text)
	testing.expect_value(t, len(ts_res.directives), 1)
	testing.expect_value(t, ts_res.directives[0].kind, Triple_Slash_Kind.Types)
	testing.expect_value(t, ts_res.directives[0].value, "svelte")
	testing.expect_value(t, ts_res.directives[0].resolution_mode, Triple_Slash_Resolution_Mode.Require)
	unshifted, ok := sp.unshift(ts_res.directives[0].value_span, 100)
	testing.expect(t, ok)
	val_slice, ok_slice := sp.slice(unshifted, sf.text)
	testing.expect(t, ok_slice)
	testing.expect_value(t, val_slice, "svelte")

	// Smoke-test default OS FS_Hooks read-only on repo Makefile.
	os_hooks := os_fs_hooks()
	testing.expect(t, os_hooks.file_exists(nil, "Makefile"))
	testing.expect(t, os_hooks.dir_exists(nil, "packages/check/resolver"))
	testing.expect(t, !os_hooks.file_exists(nil, "nonexistent_file_xyz_12345"))
	mk_content, mk_ok := os_hooks.read_file(nil, "Makefile", &a)
	testing.expect(t, mk_ok)
	testing.expect(t, len(mk_content) > 0)
	rp, rp_ok := os_hooks.realpath(nil, "Makefile", &a)
	testing.expect(t, rp_ok)
	testing.expect(t, len(rp) > 0 && rp[0] == '/')
}

// =============================================================================
// 12. Direct OS FS Hooks (8 KiB Stack Fast Path, Boundaries, Symlinks & Errors)
// =============================================================================

@(private = "file")
_make_pattern_bytes :: proc(n: int, alloc := context.allocator) -> []u8 {
	buf := make([]u8, n, alloc)
	for i in 0 ..< n {
		buf[i] = u8(32 + ((i * 37 + i / 257) % 95))
	}
	return buf
}

@(test)
test_os_fs_hooks_io_boundaries_and_symlinks :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a, {reserve_size = 2 * 1024 * 1024, commit_size = 64 * 1024}), nil)
	defer arena.destroy(&a)

	tmp_dir, tmp_err := os.make_directory_temp("", "mimir-resolver-os-io-*", context.allocator)
	testing.expect_value(t, tmp_err, nil)
	defer delete(tmp_dir, context.allocator)
	defer _ = os.remove(tmp_dir)

	sub_dir := strings.concatenate({tmp_dir, "/subdir"}, context.allocator)
	defer delete(sub_dir, context.allocator)
	testing.expect_value(t, os.make_directory(sub_dir), nil)
	defer _ = os.remove(sub_dir)

	p_empty := strings.concatenate({tmp_dir, "/empty.txt"}, context.allocator)
	p_small := strings.concatenate({tmp_dir, "/small.txt"}, context.allocator)
	p_exact := strings.concatenate({tmp_dir, "/exact_8192.txt"}, context.allocator)
	p_plus1 := strings.concatenate({tmp_dir, "/plus1_8193.txt"}, context.allocator)
	p_large := strings.concatenate({tmp_dir, "/large_24000.txt"}, context.allocator)
	p_link_file := strings.concatenate({tmp_dir, "/link_to_file"}, context.allocator)
	p_link_dir := strings.concatenate({tmp_dir, "/link_to_dir"}, context.allocator)
	p_link_broken := strings.concatenate({tmp_dir, "/link_broken"}, context.allocator)
	p_missing := strings.concatenate({tmp_dir, "/does_not_exist.txt"}, context.allocator)
	defer {
		delete(p_empty, context.allocator)
		delete(p_small, context.allocator)
		delete(p_exact, context.allocator)
		delete(p_plus1, context.allocator)
		delete(p_large, context.allocator)
		delete(p_link_file, context.allocator)
		delete(p_link_dir, context.allocator)
		delete(p_link_broken, context.allocator)
		delete(p_missing, context.allocator)
	}

	b_small := _make_pattern_bytes(500)
	b_exact := _make_pattern_bytes(8192)
	b_plus1 := _make_pattern_bytes(8193)
	b_large := _make_pattern_bytes(24000)
	defer {
		delete(b_small, context.allocator)
		delete(b_exact, context.allocator)
		delete(b_plus1, context.allocator)
		delete(b_large, context.allocator)
	}

	testing.expect_value(t, os.write_entire_file(p_empty, []u8{}), nil)
	defer _ = os.remove(p_empty)
	testing.expect_value(t, os.write_entire_file(p_small, b_small), nil)
	defer _ = os.remove(p_small)
	testing.expect_value(t, os.write_entire_file(p_exact, b_exact), nil)
	defer _ = os.remove(p_exact)
	testing.expect_value(t, os.write_entire_file(p_plus1, b_plus1), nil)
	defer _ = os.remove(p_plus1)
	testing.expect_value(t, os.write_entire_file(p_large, b_large), nil)
	defer _ = os.remove(p_large)

	testing.expect_value(t, os.symlink(p_small, p_link_file), nil)
	defer _ = os.remove(p_link_file)
	testing.expect_value(t, os.symlink(sub_dir, p_link_dir), nil)
	defer _ = os.remove(p_link_dir)
	testing.expect_value(t, os.symlink(p_missing, p_link_broken), nil)
	defer _ = os.remove(p_link_broken)

	hooks := os_fs_hooks()

	// On Linux, direct syscalls must never touch context.allocator or temp allocator.
	when ODIN_OS == .Linux {
		saved_alloc := context.allocator
		saved_temp := context.temp_allocator
		context.allocator = runtime.panic_allocator()
		context.temp_allocator = runtime.panic_allocator()
		defer {
			context.allocator = saved_alloc
			context.temp_allocator = saved_temp
		}
	}

	// Existence checks: regular file, directory, symlinks, broken symlink, nonexistent, invalid paths.
	testing.expect(t, hooks.file_exists(nil, p_small))
	testing.expect(t, !hooks.dir_exists(nil, p_small))

	testing.expect(t, !hooks.file_exists(nil, sub_dir))
	testing.expect(t, hooks.dir_exists(nil, sub_dir))

	testing.expect(t, hooks.file_exists(nil, p_link_file))
	testing.expect(t, !hooks.dir_exists(nil, p_link_file))

	testing.expect(t, !hooks.file_exists(nil, p_link_dir))
	testing.expect(t, hooks.dir_exists(nil, p_link_dir))

	testing.expect(t, !hooks.file_exists(nil, p_link_broken))
	testing.expect(t, !hooks.dir_exists(nil, p_link_broken))

	testing.expect(t, !hooks.file_exists(nil, p_missing))
	testing.expect(t, !hooks.dir_exists(nil, p_missing))

	testing.expect(t, !hooks.file_exists(nil, ""))
	testing.expect(t, !hooks.dir_exists(nil, ""))
	testing.expect(t, !hooks.file_exists(nil, "bad\x00path"))
	testing.expect(t, !hooks.dir_exists(nil, "bad\x00path"))

	// File reads: 0 B, 500 B (< 8 KiB), 8192 B (exact), 8193 B (+1), 24000 B (large), symlink.
	s_empty, ok_empty := hooks.read_file(nil, p_empty, &a)
	testing.expect(t, ok_empty)
	testing.expect_value(t, len(s_empty), 0)

	s_small, ok_small := hooks.read_file(nil, p_small, &a)
	testing.expect(t, ok_small)
	testing.expect_value(t, s_small, string(b_small))

	s_exact, ok_exact := hooks.read_file(nil, p_exact, &a)
	testing.expect(t, ok_exact)
	testing.expect_value(t, len(s_exact), 8192)
	testing.expect_value(t, s_exact, string(b_exact))

	s_plus1, ok_plus1 := hooks.read_file(nil, p_plus1, &a)
	testing.expect(t, ok_plus1)
	testing.expect_value(t, len(s_plus1), 8193)
	testing.expect_value(t, s_plus1, string(b_plus1))

	s_large, ok_large := hooks.read_file(nil, p_large, &a)
	testing.expect(t, ok_large)
	testing.expect_value(t, len(s_large), 24000)
	testing.expect_value(t, s_large, string(b_large))

	s_link, ok_link := hooks.read_file(nil, p_link_file, &a)
	testing.expect(t, ok_link)
	testing.expect_value(t, s_link, string(b_small))

	// Negative read cases: directory, symlink to directory, broken symlink, nonexistent, empty, NUL.
	_, ok_dir := hooks.read_file(nil, sub_dir, &a)
	testing.expect(t, !ok_dir)

	_, ok_ldir := hooks.read_file(nil, p_link_dir, &a)
	testing.expect(t, !ok_ldir)

	_, ok_lbrk := hooks.read_file(nil, p_link_broken, &a)
	testing.expect(t, !ok_lbrk)

	_, ok_miss := hooks.read_file(nil, p_missing, &a)
	testing.expect(t, !ok_miss)

	_, ok_empty_path := hooks.read_file(nil, "", &a)
	testing.expect(t, !ok_empty_path)

	_, ok_nul := hooks.read_file(nil, "bad\x00path", &a)
	testing.expect(t, !ok_nul)
}

@(test)
test_extra_source_extensions_relative_and_package_exports :: proc(t: ^testing.T) {
	fs: Mem_FS
	mem_fs_init(&fs)
	defer mem_fs_destroy(&fs)

	mem_fs_add_file(&fs, "/app/src/index.ts", "")
	mem_fs_add_file(&fs, "/app/src/Comp.svelte", "")
	mem_fs_add_file(&fs, "/app/src/Widget.SVELTE", "")
	mem_fs_add_file(&fs, "/app/src/Legacy.d.svelte.ts", "")
	mem_fs_add_file(&fs, "/app/src/theme.d.css.ts", "")
	mem_fs_add_file(&fs, "/app/node_modules/ui/package.json", `{
		"name": "ui",
		"exports": {
			".": { "svelte": "./src/Button.svelte", "default": "./src/Button.svelte" },
			"./button": "./src/Button.svelte"
		}
	}`)
	mem_fs_add_file(&fs, "/app/node_modules/ui/src/Button.svelte", "")

	// 1. With `extra_source_extensions = {".svelte"}`: resolves direct relative and package.json exports.
	{
		a: arena.Arena
		testing.expect_value(t, arena.init(&a, {reserve_size = 1024 * 1024, commit_size = 64 * 1024}), nil)
		defer arena.destroy(&a)

		extra_exts := [?]string{".svelte"}
		r: Resolver
		resolver_init(&r, &a, mem_fs_hooks(&fs), Resolve_Options{
			mode                    = .Bundler,
			base_dir                = "/app",
			extra_source_extensions = extra_exts[:],
		})
		defer resolver_destroy(&r)

		m_rel := resolve_module(&r, "/app/src/index.ts", "./Comp.svelte", .ESM_Import)
		testing.expect(t, resolved_is_found(m_rel))
		testing.expect_value(t, m_rel.kind, Resolved_Module_Kind.Source_TS)
		testing.expect_value(t, m_rel.resolved_path, "/app/src/Comp.svelte")

		// Case-insensitive match on extension.
		m_ci := resolve_module(&r, "/app/src/index.ts", "./Widget.SVELTE", .ESM_Import)
		testing.expect(t, resolved_is_found(m_ci))
		testing.expect_value(t, m_ci.kind, Resolved_Module_Kind.Source_TS)
		testing.expect_value(t, m_ci.resolved_path, "/app/src/Widget.SVELTE")

		// Package.json exports pointing to `.svelte` file (root and subpath).
		m_pkg_root := resolve_module(&r, "/app/src/index.ts", "ui", .ESM_Import)
		testing.expect(t, resolved_is_found(m_pkg_root))
		testing.expect_value(t, m_pkg_root.kind, Resolved_Module_Kind.Source_TS)
		testing.expect_value(t, m_pkg_root.resolved_path, "/app/node_modules/ui/src/Button.svelte")
		testing.expect(t, m_pkg_root.is_external_library)

		m_pkg_sub := resolve_module(&r, "/app/src/index.ts", "ui/button", .ESM_Import)
		testing.expect(t, resolved_is_found(m_pkg_sub))
		testing.expect_value(t, m_pkg_sub.kind, Resolved_Module_Kind.Source_TS)
		testing.expect_value(t, m_pkg_sub.resolved_path, "/app/node_modules/ui/src/Button.svelte")

		// `.d.<ext>.ts` fallback still works when direct `.svelte` does not exist, and for `.css`.
		m_dts_fallback := resolve_module(&r, "/app/src/index.ts", "./Legacy.svelte", .ESM_Import)
		testing.expect(t, resolved_is_found(m_dts_fallback))
		testing.expect_value(t, m_dts_fallback.kind, Resolved_Module_Kind.Source_DTS)
		testing.expect_value(t, m_dts_fallback.resolved_path, "/app/src/Legacy.d.svelte.ts")

		m_css := resolve_module(&r, "/app/src/index.ts", "./theme.css", .ESM_Import)
		testing.expect(t, resolved_is_found(m_css))
		testing.expect_value(t, m_css.kind, Resolved_Module_Kind.Source_DTS)
		testing.expect_value(t, m_css.resolved_path, "/app/src/theme.d.css.ts")
	}

	// 2. Without `extra_source_extensions`: `.svelte` files do NOT resolve directly.
	{
		a: arena.Arena
		testing.expect_value(t, arena.init(&a, {reserve_size = 1024 * 1024, commit_size = 64 * 1024}), nil)
		defer arena.destroy(&a)

		r: Resolver
		resolver_init(&r, &a, mem_fs_hooks(&fs), Resolve_Options{
			mode     = .Bundler,
			base_dir = "/app",
		})
		defer resolver_destroy(&r)

		m_rel := resolve_module(&r, "/app/src/index.ts", "./Comp.svelte", .ESM_Import)
		testing.expect(t, !resolved_is_found(m_rel))

		m_pkg_root := resolve_module(&r, "/app/src/index.ts", "ui", .ESM_Import)
		testing.expect(t, !resolved_is_found(m_pkg_root))

		m_pkg_sub := resolve_module(&r, "/app/src/index.ts", "ui/button", .ESM_Import)
		testing.expect(t, !resolved_is_found(m_pkg_sub))

		// `.d.svelte.ts` declaration file still works without `extra_source_extensions`.
		m_dts := resolve_module(&r, "/app/src/index.ts", "./Legacy.svelte", .ESM_Import)
		testing.expect(t, resolved_is_found(m_dts))
		testing.expect_value(t, m_dts.kind, Resolved_Module_Kind.Source_DTS)
		testing.expect_value(t, m_dts.resolved_path, "/app/src/Legacy.d.svelte.ts")
	}
}

@(test)
test_package_exports_backslash_traversal_blocked :: proc(t: ^testing.T) {
	fs: Mem_FS
	mem_fs_init(&fs)
	defer mem_fs_destroy(&fs)

	mem_fs_add_file(&fs, "/proj/secret.js", "export const leaked = true;")
	mem_fs_add_file(&fs, "/proj/node_modules/pkg/package.json", `{
		"name": "pkg",
		"exports": {
			"./*": "./dist/*",
			"./escape-bs": "./dist\\..\\..\\..\\secret.js",
			"./escape-slash": "./dist/../../../secret.js",
			"./ok": "./dist/ok.js"
		}
	}`)
	mem_fs_add_file(&fs, "/proj/node_modules/pkg/dist/ok.js", "export const ok = 1;")
	mem_fs_add_file(&fs, "/proj/src/index.ts", "")

	a: arena.Arena
	testing.expect_value(t, arena.init(&a, {reserve_size = 1024 * 1024, commit_size = 64 * 1024}), nil)
	defer arena.destroy(&a)

	r: Resolver
	resolver_init(&r, &a, mem_fs_hooks(&fs), Resolve_Options{
		mode     = .Bundler,
		base_dir = "/proj",
	})
	defer resolver_destroy(&r)

	// Valid export inside package still resolves cleanly.
	m_ok := resolve_module(&r, "/proj/src/index.ts", "pkg/ok", .ESM_Import)
	testing.expect(t, resolved_is_found(m_ok))
	testing.expect_value(t, m_ok.resolved_path, "/proj/node_modules/pkg/dist/ok.js")

	// Backslash and forward-slash traversals via wildcard subpath or literal target MUST be blocked.
	traversal_specs := [?]string{
		"pkg/..\\..\\..\\secret.js",
		"pkg/sub\\..\\..\\..\\..\\secret.js",
		"pkg/../../../secret.js",
		"pkg/escape-bs",
		"pkg/escape-slash",
	}
	for spec in traversal_specs {
		m := resolve_module(&r, "/proj/src/index.ts", spec, .ESM_Import)
		testing.expect(t, !resolved_is_found(m), "path traversal in package.json exports must be blocked")
	}
}

@(test)
test_os_realpath_ancestor_symlink_and_loop_detection :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a, {reserve_size = 1024 * 1024, commit_size = 64 * 1024}), nil)
	defer arena.destroy(&a)

	tmp_dir, tmp_err := os.make_directory_temp("", "mimir-resolver-rp-*", context.allocator)
	testing.expect_value(t, tmp_err, nil)
	defer delete(tmp_dir, context.allocator)
	defer _ = os.remove_all(tmp_dir)

	// Layout:
	//   <tmp>/packages/pkg/dist/index.js
	//   <tmp>/app/node_modules/pkg -> ../../packages/pkg
	real_dist := strings.concatenate({tmp_dir, "/packages/pkg/dist"}, context.allocator)
	defer delete(real_dist, context.allocator)
	testing.expect_value(t, os.make_directory_all(real_dist), nil)

	real_index := strings.concatenate({real_dist, "/index.js"}, context.allocator)
	defer delete(real_index, context.allocator)
	testing.expect_value(t, os.write_entire_file(real_index, "export const x = 1;\n"), nil)

	nm_dir := strings.concatenate({tmp_dir, "/app/node_modules"}, context.allocator)
	defer delete(nm_dir, context.allocator)
	testing.expect_value(t, os.make_directory_all(nm_dir), nil)

	nm_pkg_link := strings.concatenate({nm_dir, "/pkg"}, context.allocator)
	defer delete(nm_pkg_link, context.allocator)
	testing.expect_value(t, os.symlink("../../packages/pkg", nm_pkg_link), nil)

	via_link := strings.concatenate({nm_pkg_link, "/dist/index.js"}, context.allocator)
	defer delete(via_link, context.allocator)

	hooks := os_fs_hooks()
	// Canonicalize temp dir itself first (e.g. /var -> /private/var on macOS).
	canon_real_index, canon_ok := hooks.realpath(nil, real_index, &a)
	testing.expect(t, canon_ok)

	rp, rp_ok := hooks.realpath(nil, via_link, &a)
	testing.expect(t, rp_ok, "symlinked ancestor directory must resolve")
	testing.expect_value(t, rp, canon_real_index)

	// Symlink loops (self-loop and mutual 2-cycle) must exhaust MAX_SYMLINK_HOPS and return ("", false).
	loop_self := strings.concatenate({tmp_dir, "/self_loop"}, context.allocator)
	defer delete(loop_self, context.allocator)
	testing.expect_value(t, os.symlink("self_loop", loop_self), nil)

	lp1, lp1_ok := hooks.realpath(nil, loop_self, &a)
	testing.expect(t, !lp1_ok, "self-referential symlink loop must return ok=false")
	testing.expect_value(t, lp1, "")

	loop_a := strings.concatenate({tmp_dir, "/loop_a"}, context.allocator)
	loop_b := strings.concatenate({tmp_dir, "/loop_b"}, context.allocator)
	defer delete(loop_a, context.allocator)
	defer delete(loop_b, context.allocator)
	testing.expect_value(t, os.symlink("loop_b", loop_a), nil)
	testing.expect_value(t, os.symlink("loop_a", loop_b), nil)

	lp2, lp2_ok := hooks.realpath(nil, loop_a, &a)
	testing.expect(t, !lp2_ok, "mutual symlink loop must return ok=false")
	testing.expect_value(t, lp2, "")
}

@(test)
test_package_imports_root_wildcard_json_attr_and_esm_helper :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a, {reserve_size = 1024 * 1024, commit_size = 64 * 1024}), nil)
	defer arena.destroy(&a)

	fs: Mem_FS
	mem_fs_init(&fs)
	defer mem_fs_destroy(&fs)

	mem_fs_add_file(&fs, "/proj/package.json", `{
		"name": "root-wild",
		"private": true,
		"type": "module",
		"imports": {
			"#/*": "./src/*"
		}
	}`)
	mem_fs_add_file(&fs, "/proj/src/foo.ts")
	mem_fs_add_file(&fs, "/proj/src/features/bar.ts")
	mem_fs_add_file(&fs, "/proj/src/nested/deep/baz.ts")
	mem_fs_add_file(&fs, "/proj/index.ts")
	mem_fs_add_file(&fs, "/proj/index.mts")
	mem_fs_add_file(&fs, "/proj/index.cts")
	mem_fs_add_file(&fs, "/proj/data.json", `{"k": 1}`)
	mem_fs_add_file(&fs, "/proj/cjs-pkg/package.json", `{"name": "cjs-pkg", "type": "commonjs"}`)
	mem_fs_add_file(&fs, "/proj/cjs-pkg/index.ts")
	mem_fs_add_file(&fs, "/proj/cjs-pkg/esm.mts")

	r: Resolver
	resolver_init(&r, &a, mem_fs_hooks(&fs), Resolve_Options{
		mode                = .NodeNext,
		base_dir            = "/proj",
		resolve_json_module = false,
	})
	defer resolver_destroy(&r)

	// 1. `#/*` root wildcard resolves from both ESM and CJS containing files.
	r_esm := resolve_module(&r, "/proj/index.mts", "#/foo.js", .ESM_Import)
	testing.expect_value(t, r_esm.kind, Resolved_Module_Kind.Source_TS)
	testing.expect_value(t, r_esm.resolved_path, "/proj/src/foo.ts")

	r_deep := resolve_module(&r, "/proj/index.cts", "#/nested/deep/baz.js", .CJS_Require)
	testing.expect_value(t, r_deep.kind, Resolved_Module_Kind.Source_TS)
	testing.expect_value(t, r_deep.resolved_path, "/proj/src/nested/deep/baz.ts")

	// Bare "#" and "#/" remain rejected.
	testing.expect_value(t, resolve_module(&r, "/proj/index.ts", "#", .ESM_Import).kind, Resolved_Module_Kind.Unresolved)
	testing.expect_value(t, resolve_module(&r, "/proj/index.ts", "#/", .ESM_Import).kind, Resolved_Module_Kind.Unresolved)

	// Under Node16, `#/*` root wildcard is NOT supported (Node 20.10+ / NodeNext / Bundler only).
	r16: Resolver
	resolver_init(&r16, &a, mem_fs_hooks(&fs), Resolve_Options{
		mode     = .Node16,
		base_dir = "/proj",
	})
	defer resolver_destroy(&r16)
	testing.expect_value(t, resolve_module(&r16, "/proj/index.ts", "#/foo.js", .ESM_Import).kind, Resolved_Module_Kind.Unresolved)

	// 2. Explicit JSON attribute allowance resolves `.json` without polluting default cache entries.
	r_json_plain := resolve_module(&r, "/proj/index.mts", "./data.json", .ESM_Import)
	testing.expect_value(t, r_json_plain.kind, Resolved_Module_Kind.Unresolved)

	r_json_attr := resolve_module_with_json(&r, "/proj/index.mts", "./data.json", .ESM_Import, true)
	testing.expect_value(t, r_json_attr.kind, Resolved_Module_Kind.Json)
	testing.expect_value(t, r_json_attr.resolved_path, "/proj/data.json")

	// Plain lookup must still hit its own cache entry and remain unresolved.
	r_json_plain2 := resolve_module(&r, "/proj/index.mts", "./data.json", .ESM_Import)
	testing.expect_value(t, r_json_plain2.kind, Resolved_Module_Kind.Unresolved)

	// 3. Exported `file_is_esm_module` helper handles extensions + nearest package.json `"type"`.
	testing.expect(t, file_is_esm_module(&r, "/proj/index.ts"))
	testing.expect(t, file_is_esm_module(&r, "/proj/index.mts"))
	testing.expect(t, !file_is_esm_module(&r, "/proj/index.cts"))
	testing.expect(t, !file_is_esm_module(&r, "/proj/cjs-pkg/index.ts"))
	testing.expect(t, file_is_esm_module(&r, "/proj/cjs-pkg/esm.mts"))
}

@(test)
test_is_arbitrary_extension_dts :: proc(t: ^testing.T) {
	testing.expect(t, is_arbitrary_extension_dts("/proj/component.d.html.ts"))
	testing.expect(t, is_arbitrary_extension_dts("/proj/data.d.json.ts"))
	testing.expect(t, is_arbitrary_extension_dts("/proj/styles.d.css.ts"))
	testing.expect(t, is_arbitrary_extension_dts("icon.min.d.svg.ts"))

	testing.expect(t, !is_arbitrary_extension_dts("/proj/foo.d.ts"))
	testing.expect(t, !is_arbitrary_extension_dts("/proj/foo.d.mts"))
	testing.expect(t, !is_arbitrary_extension_dts("/proj/foo.d.cts"))
	testing.expect(t, !is_arbitrary_extension_dts("/proj/foo.ts"))
	testing.expect(t, !is_arbitrary_extension_dts("/proj/.d.html.ts"))
	testing.expect(t, !is_arbitrary_extension_dts("/proj/foo.d..ts"))
	testing.expect(t, !is_arbitrary_extension_dts("/proj/foo.d.html.js"))
}

@(test)
test_default_type_roots_primary_before_containing_dir :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a, {reserve_size = 1024 * 1024, commit_size = 64 * 1024}), nil)
	defer arena.destroy(&a)

	fs: Mem_FS
	mem_fs_init(&fs)
	defer mem_fs_destroy(&fs)

	// Project's own `@types/node@22` vs pnpm peer's `@types/node@24` next to electron.d.ts.
	mem_fs_add_file(&fs, "/repo/apps/desktop/node_modules/@types/node/index.d.ts")
	mem_fs_add_file(&fs, "/repo/node_modules/.pnpm/electron@45.8.2/node_modules/electron/electron.d.ts")
	mem_fs_add_file(&fs, "/repo/node_modules/.pnpm/electron@45.8.2/node_modules/@types/node/index.d.ts")

	// 1. Omitted `type_roots`: Primary default `<base_dir>/node_modules/@types` wins over containing_dir!
	r_def: Resolver
	resolver_init(&r_def, &a, mem_fs_hooks(&fs), Resolve_Options{
		mode     = .Bundler,
		base_dir = "/repo/apps/desktop",
	})
	defer resolver_destroy(&r_def)

	tr_primary := resolve_type_reference_directive(
		&r_def,
		"node",
		"/repo/node_modules/.pnpm/electron@45.8.2/node_modules/electron/electron.d.ts",
	)
	testing.expect_value(t, tr_primary.kind, Resolved_Module_Kind.Source_DTS)
	testing.expect_value(t, tr_primary.resolved_path, "/repo/apps/desktop/node_modules/@types/node/index.d.ts")

	// 2. Explicit `"typeRoots": []` (`disable_default_type_roots = true`): skips Primary lookup
	//    and falls back to Secondary lookup from containing_dir.
	r_empty: Resolver
	resolver_init(&r_empty, &a, mem_fs_hooks(&fs), Resolve_Options{
		mode                       = .Bundler,
		base_dir                   = "/repo/apps/desktop",
		disable_default_type_roots = true,
	})
	defer resolver_destroy(&r_empty)

	tr_secondary := resolve_type_reference_directive(
		&r_empty,
		"node",
		"/repo/node_modules/.pnpm/electron@45.8.2/node_modules/electron/electron.d.ts",
	)
	testing.expect_value(t, tr_secondary.kind, Resolved_Module_Kind.Source_DTS)
	testing.expect_value(t, tr_secondary.resolved_path, "/repo/node_modules/.pnpm/electron@45.8.2/node_modules/@types/node/index.d.ts")
}

@(test)
test_arbitrary_extension_substitution_flag :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a, {reserve_size = 1024 * 1024, commit_size = 64 * 1024}), nil)
	defer arena.destroy(&a)

	fs: Mem_FS
	mem_fs_init(&fs)
	defer mem_fs_destroy(&fs)

	// Explicit `exports` `"types": "./index.d.css.ts"` (like `@fontsource/inter/400.css`).
	mem_fs_add_file(&fs, "/proj/node_modules/@fontsource/inter/package.json", `{
		"name": "@fontsource/inter",
		"exports": {
			"./400.css": {
				"types": "./index.d.css.ts",
				"default": "./400.css"
			}
		}
	}`)
	mem_fs_add_file(&fs, "/proj/node_modules/@fontsource/inter/index.d.css.ts")
	mem_fs_add_file(&fs, "/proj/node_modules/@fontsource/inter/400.css")

	// Direct synthesized arbitrary-extension substitutions.
	mem_fs_add_file(&fs, "/proj/src/styles.d.css.ts")
	mem_fs_add_file(&fs, "/proj/src/data.d.json.ts")
	mem_fs_add_file(&fs, "/proj/src/main.ts")

	r: Resolver
	resolver_init(&r, &a, mem_fs_hooks(&fs), Resolve_Options{
		mode     = .Bundler,
		base_dir = "/proj",
	})
	defer resolver_destroy(&r)

	r_exp := resolve_module(&r, "/proj/src/main.ts", "@fontsource/inter/400.css", .ESM_Import)
	testing.expect_value(t, r_exp.kind, Resolved_Module_Kind.Source_DTS)
	testing.expect_value(t, r_exp.resolved_path, "/proj/node_modules/@fontsource/inter/index.d.css.ts")
	testing.expect(t, !r_exp.is_arbitrary_extension_substitution, "explicit exports types target must not set is_arbitrary_extension_substitution")

	r_css := resolve_module(&r, "/proj/src/main.ts", "./styles.css", .ESM_Import)
	testing.expect_value(t, r_css.kind, Resolved_Module_Kind.Source_DTS)
	testing.expect_value(t, r_css.resolved_path, "/proj/src/styles.d.css.ts")
	testing.expect(t, r_css.is_arbitrary_extension_substitution, "synthesized ./styles.css -> ./styles.d.css.ts must set is_arbitrary_extension_substitution")

	r_json := resolve_module(&r, "/proj/src/main.ts", "./data.json", .ESM_Import)
	testing.expect_value(t, r_json.kind, Resolved_Module_Kind.Source_DTS)
	testing.expect_value(t, r_json.resolved_path, "/proj/src/data.d.json.ts")
	testing.expect(t, r_json.is_arbitrary_extension_substitution, "synthesized ./data.json -> ./data.d.json.ts must set is_arbitrary_extension_substitution")
}
