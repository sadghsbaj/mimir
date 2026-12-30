package program

import "core:fmt"
import "core:log"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import "mimir:str"
import binder "mimir_check:binder"
import libs "mimir_check:libs"
import resolver "mimir_check:resolver"
import tsconfig "mimir_check:tsconfig"

// =============================================================================
// Test Helpers
// =============================================================================

@(private = "file")
lookup_global :: proc(p: ^Program, name: string) -> (binder.Symbol_Id, bool) {
	atom, ok := str.interner_lookup(&p.pb.interner, name)
	if !ok {
		return binder.SYMBOL_ID_NONE, false
	}
	sym_id, found := binder.symbol_table_pool_get(&p.pb.tables, p.pb.globals, atom)
	if !found {
		return binder.SYMBOL_ID_NONE, false
	}
	return binder.get_canonical_symbol(&p.pb, sym_id), true
}

@(private = "file")
lookup_file_local :: proc(p: ^Program, fid: binder.File_Id, name: string) -> (binder.Symbol_Id, bool) {
	f := binder.get_file(&p.pb, fid)
	if f == nil || f.program == nil {
		return binder.SYMBOL_ID_NONE, false
	}
	atom, ok := str.interner_lookup(&p.pb.interner, name)
	if !ok {
		return binder.SYMBOL_ID_NONE, false
	}
	locals := f.node_locals[f.program.id]
	if locals == binder.SYMBOL_TABLE_ID_NONE {
		return binder.SYMBOL_ID_NONE, false
	}
	sym_id, found := binder.symbol_table_pool_get(&p.pb.tables, locals, atom)
	if !found {
		return binder.SYMBOL_ID_NONE, false
	}
	return binder.get_canonical_symbol(&p.pb, sym_id), true
}

@(private = "file")
lookup_module_export :: proc(p: ^Program, fid: binder.File_Id, name: string) -> (binder.Symbol_Id, bool) {
	atom, ok := str.interner_lookup(&p.pb.interner, name)
	if !ok {
		return binder.SYMBOL_ID_NONE, false
	}
	sym_id, amb := binder.resolve_module_export(&p.pb, fid, atom)
	if amb || sym_id == binder.SYMBOL_ID_NONE {
		return binder.SYMBOL_ID_NONE, false
	}
	return binder.get_canonical_symbol(&p.pb, sym_id), true
}

@(private = "file")
lookup_member :: proc(p: ^Program, sym_id: binder.Symbol_Id, member_name: string) -> (binder.Symbol_Id, bool) {
	sym := binder.get_symbol(&p.pb, binder.get_canonical_symbol(&p.pb, sym_id))
	if sym == nil || sym.members == binder.SYMBOL_TABLE_ID_NONE {
		return binder.SYMBOL_ID_NONE, false
	}
	atom, ok := str.interner_lookup(&p.pb.interner, member_name)
	if !ok {
		return binder.SYMBOL_ID_NONE, false
	}
	mid, found := binder.symbol_table_pool_get(&p.pb.tables, sym.members, atom)
	if !found {
		return binder.SYMBOL_ID_NONE, false
	}
	return binder.get_canonical_symbol(&p.pb, mid), true
}

@(private = "file")
find_ts_lib_dir :: proc() -> (dir: string, owned: bool, ok: bool) {
	candidates := [?]string{
		"references/typescript/src/lib",
		"../../../references/typescript/src/lib",
	}
	for c in candidates {
		if os.is_dir(c) {
			return c, false, true
		}
	}
	env_dir, env_found := os.lookup_env("MIMIR_TS_LIB_DIR", context.allocator)
	if env_found {
		if len(env_dir) > 0 && os.is_dir(env_dir) {
			return env_dir, true, true
		}
		delete(env_dir, context.allocator)
	}
	return "", false, false
}

// =============================================================================
// 1. Multi-File Transitive Loading, Alias Linking & Built-In Prelude Globals
// =============================================================================

@(test)
test_transitive_imports_linking_and_prelude_globals :: proc(t: ^testing.T) {
	files := [?]Memory_File{
		{
			path = "/proj/src/a.ts",
			content = `
import { compute } from "./b";
import lazyMod = require("./c");
const dyn = import("./d");
export const result = compute(1) + lazyMod.BASE + (dyn ? 1 : 0);
`,
		},
		{
			path = "/proj/src/b.ts",
			content = `
export { compute } from "./c";
`,
		},
		{
			path = "/proj/src/c.ts",
			content = `
export const BASE = 42;
export function compute(x: number): number {
	return x + BASE;
}
`,
		},
		{
			path = "/proj/src/d.ts",
			content = `
export const dynamicVal = true;
`,
		},
	}

	roots := [1]string{"/proj/src/a.ts"}
	cfg := default_load_config()
	cfg.base_dir = "/proj"

	p, ok := program_load_memory(files[:], roots[:], cfg, context.allocator)
	defer program_destroy(p)

	testing.expect(t, p != nil)
	testing.expect(t, ok)
	testing.expect_value(t, len(p.diags.items), 0)

	// 1 prelude lib + 4 user files (a, b, c, d).
	testing.expect_value(t, program_file_count(p), 5)

	// Deterministic ordering: lib file ALWAYS comes first at index 0.
	lib_meta, lib_ok := program_file_by_id(p, binder.File_Id(0))
	testing.expect(t, lib_ok && lib_meta != nil)
	testing.expect_value(t, lib_meta.kind, Program_File_Kind.Lib)
	testing.expect(t, lib_meta.is_external_lib)
	testing.expect(t, lib_meta.is_declaration_file)

	// Root file queries (normalized & unnormalized path lookup).
	a_meta, a_ok := program_file_by_path(p, "/proj/src/a.ts")
	testing.expect(t, a_ok && a_meta != nil)
	testing.expect_value(t, a_meta.kind, Program_File_Kind.Root)
	testing.expect(t, !a_meta.is_external_lib)

	a_unnorm, a_unnorm_ok := program_file_by_path(p, "/proj/src/../src/./a.ts")
	testing.expect(t, a_unnorm_ok && a_unnorm == a_meta)

	root_ids := program_root_files(p)
	testing.expect_value(t, len(root_ids), 1)
	testing.expect_value(t, root_ids[0], a_meta.file_id)

	b_meta, b_ok := program_file_by_path(p, "/proj/src/b.ts")
	c_meta, c_ok := program_file_by_path(p, "/proj/src/c.ts")
	d_meta, d_ok := program_file_by_path(p, "/proj/src/d.ts")
	testing.expect(t, b_ok && c_ok && d_ok)
	testing.expect_value(t, b_meta.kind, Program_File_Kind.Imported)
	testing.expect_value(t, c_meta.kind, Program_File_Kind.Imported)
	testing.expect_value(t, d_meta.kind, Program_File_Kind.Imported)

	// Deterministic BFS order: lib (0) < a (1) < b (2) < c (3) < d (4).
	testing.expect(t, lib_meta.file_id < a_meta.file_id)
	testing.expect(t, a_meta.file_id < b_meta.file_id)
	testing.expect(t, b_meta.file_id < c_meta.file_id)
	testing.expect(t, c_meta.file_id < d_meta.file_id)

	// Transitive alias resolution: `compute` imported in a.ts -> re-exported in b.ts -> declared in c.ts.
	a_compute, a_has_compute := lookup_file_local(p, a_meta.file_id, "compute")
	testing.expect(t, a_has_compute)
	resolved_compute, res_ok := binder.resolve_alias(&p.pb, a_compute)
	testing.expect(t, res_ok)

	c_compute, c_has_compute := lookup_module_export(p, c_meta.file_id, "compute")
	testing.expect(t, c_has_compute)
	testing.expect_value(t, resolved_compute, c_compute)

	// Built-in prelude globals must be linked into pb.globals.
	arr_sym, has_arr := lookup_global(p, "Array")
	prom_sym, has_prom := lookup_global(p, "Promise")
	map_sym, has_map := lookup_global(p, "Map")
	testing.expect(t, has_arr && arr_sym != binder.SYMBOL_ID_NONE)
	testing.expect(t, has_prom && prom_sym != binder.SYMBOL_ID_NONE)
	testing.expect(t, has_map && map_sym != binder.SYMBOL_ID_NONE)
}

// =============================================================================
// 2. Circular Imports (`a.ts` <-> `b.ts`)
// =============================================================================

@(test)
test_circular_imports_terminate_with_both_edges :: proc(t: ^testing.T) {
	files := [?]Memory_File{
		{
			path = "/cycle/a.ts",
			content = `
import { fromB } from "./b";
export const fromA = 1;
export const useB = fromB;
`,
		},
		{
			path = "/cycle/b.ts",
			content = `
import { fromA } from "./a";
export const fromB = 2;
export const useA = fromA;
`,
		},
	}

	roots := [1]string{"/cycle/a.ts"}
	cfg := default_load_config()
	cfg.options.no_lib = true

	p, ok := program_load_memory(files[:], roots[:], cfg, context.allocator)
	defer program_destroy(p)

	testing.expect(t, p != nil)
	testing.expect(t, ok)
	testing.expect_value(t, len(p.diags.items), 0)
	testing.expect_value(t, program_file_count(p), 2)

	a_meta, a_ok := program_file_by_path(p, "/cycle/a.ts")
	b_meta, b_ok := program_file_by_path(p, "/cycle/b.ts")
	testing.expect(t, a_ok && b_ok)

	// Both directed edges must be wired into Program_Binder.
	edge_ab, has_ab := binder.program_binder_get_module_edge(&p.pb, a_meta.file_id, "./b")
	edge_ba, has_ba := binder.program_binder_get_module_edge(&p.pb, b_meta.file_id, "./a")
	testing.expect(t, has_ab && edge_ab == b_meta.file_id)
	testing.expect(t, has_ba && edge_ba == a_meta.file_id)

	// Alias resolution across both directions of the cycle.
	a_fromB, _ := lookup_file_local(p, a_meta.file_id, "fromB")
	b_fromB, _ := lookup_module_export(p, b_meta.file_id, "fromB")
	res_b, ok_b := binder.resolve_alias(&p.pb, a_fromB)
	testing.expect(t, ok_b && res_b == b_fromB)

	b_fromA, _ := lookup_file_local(p, b_meta.file_id, "fromA")
	a_fromA, _ := lookup_module_export(p, a_meta.file_id, "fromA")
	res_a, ok_a := binder.resolve_alias(&p.pb, b_fromA)
	testing.expect(t, ok_a && res_a == a_fromA)
}

// =============================================================================
// 3. tsconfig `paths` + `package.json` `exports` Integration
// =============================================================================

@(test)
test_tsconfig_paths_and_package_exports :: proc(t: ^testing.T) {
	files := [?]Memory_File{
		{
			path = "/app/src/index.ts",
			content = `
import { add } from "@/utils/math";
import { formatDate } from "acme/date";
export const x = add(1, 2) + formatDate(0).length;
`,
		},
		{
			path = "/app/src/utils/math.ts",
			content = `
export function add(a: number, b: number): number {
	return a + b;
}
`,
		},
		{
			path = "/app/node_modules/acme/package.json",
			content = `{
	"name": "acme",
	"exports": {
		"./date": {
			"types": "./dist/date.d.ts",
			"import": "./dist/date.js"
		}
	}
}`,
		},
		{
			path = "/app/node_modules/acme/dist/date.d.ts",
			content = `
export declare function formatDate(ms: number): string;
`,
		},
	}

	path_targets := [1]string{"./src/*"}
	path_entries := [1]tsconfig.Path_Entry{
		{pattern = "@/*", targets = path_targets[:]},
	}

	cfg := default_load_config()
	cfg.base_dir = "/app"
	cfg.options.paths = path_entries[:]
	cfg.options.present += {.Paths}
	cfg.options.module_resolution = .Bundler

	roots := [1]string{"/app/src/index.ts"}
	p, ok := program_load_memory(files[:], roots[:], cfg, context.allocator)
	defer program_destroy(p)

	testing.expect(t, p != nil)
	testing.expect(t, ok)
	testing.expect_value(t, len(p.diags.items), 0)

	entry_meta, entry_ok := program_file_by_path(p, "/app/src/index.ts")
	math_meta, math_ok := program_file_by_path(p, "/app/src/utils/math.ts")
	acme_meta, acme_ok := program_file_by_path(p, "/app/node_modules/acme/dist/date.d.ts")
	testing.expect(t, entry_ok && math_ok && acme_ok)
	testing.expect(t, !math_meta.is_external_lib)
	testing.expect(t, acme_meta.is_external_lib)
	testing.expect(t, acme_meta.is_declaration_file)

	// Verify edges & alias resolution for both `@/utils/math` and `acme/date`.
	add_imp, _ := lookup_file_local(p, entry_meta.file_id, "add")
	add_decl, _ := lookup_module_export(p, math_meta.file_id, "add")
	res_add, ok_add := binder.resolve_alias(&p.pb, add_imp)
	testing.expect(t, ok_add && res_add == add_decl)

	fmt_imp, _ := lookup_file_local(p, entry_meta.file_id, "formatDate")
	fmt_decl, _ := lookup_module_export(p, acme_meta.file_id, "formatDate")
	res_fmt, ok_fmt := binder.resolve_alias(&p.pb, fmt_imp)
	testing.expect(t, ok_fmt && res_fmt == fmt_decl)
}

// =============================================================================
// 4. Ambient Modules & Exact Unresolved Module Diagnostics
// =============================================================================

@(test)
test_ambient_modules_and_missing_module_diag :: proc(t: ^testing.T) {
	files := [?]Memory_File{
		{
			path = "/web/src/app.ts",
			content = `
import styles from "./app.css";
import { apiUrl } from "virtual:config";
import { broken } from "./missing-mod";
export const out = [styles, apiUrl, broken];
`,
		},
		{
			path = "/web/src/env.d.ts",
			content = `
declare module "*.css" {
	const classes: { [k: string]: string };
	export default classes;
}

declare module "virtual:config" {
	export const apiUrl: string;
}
`,
		},
	}

	roots := [2]string{"/web/src/app.ts", "/web/src/env.d.ts"}
	cfg := default_load_config()
	cfg.base_dir = "/web"

	p, ok := program_load_memory(files[:], roots[:], cfg, context.allocator)
	defer program_destroy(p)

	testing.expect(t, p != nil)
	testing.expect(t, !ok)

	// Exactly 1 diagnostic: `./missing-mod` (NO bogus errors for `./app.css` or `virtual:config`).
	testing.expect_value(t, len(p.diags.items), 1)
	d := p.diags.items[0]
	testing.expect_value(t, d.code, diag.DIAG_T_CANNOT_FIND_MODULE)
	testing.expect_value(t, d.found, "./missing-mod")

	app_meta, app_ok := program_file_by_path(p, "/web/src/app.ts")
	testing.expect(t, app_ok && app_meta != nil)
	testing.expect_value(t, d.source_id, app_meta.sf.id)

	// Verify exact specifier span slices directly to `"./missing-mod"`.
	span_text, span_ok := source.slice(app_meta.sf, d.span)
	testing.expect(t, span_ok)
	testing.expect_value(t, span_text, `"./missing-mod"`)

	// Wildcard ambient module lookup helper works for `./app.css` -> `*.css`.
	matched_pat, css_sym, css_ok := program_match_ambient_module(p, "./app.css")
	testing.expect(t, css_ok)
	testing.expect_value(t, matched_pat, "*.css")
	testing.expect(t, css_sym != binder.SYMBOL_ID_NONE)

	// Exact ambient module alias resolution (`apiUrl` in `app.ts` -> `virtual:config`).
	api_imp, has_api := lookup_file_local(p, app_meta.file_id, "apiUrl")
	testing.expect(t, has_api)
	api_resolved, api_res_ok := binder.resolve_alias(&p.pb, api_imp)
	testing.expect(t, api_res_ok && api_resolved != binder.SYMBOL_ID_NONE)
}

// =============================================================================
// 5. Triple-Slash Directives (`path`, `types`, `lib`, `no-default-lib`)
// =============================================================================

@(test)
test_triple_slash_directives :: proc(t: ^testing.T) {
	// Subtest A: `/// <reference path="..." />` and `/// <reference types="..." />`.
	{
		files := [?]Memory_File{
			{
				path = "/tsref/src/main.ts",
				content = `/// <reference path="./extra.d.ts" />
/// <reference types="my-pkg" />
export const v: ExtraGlobal = MY_PKG_CONST;
`,
			},
			{
				path = "/tsref/src/extra.d.ts",
				content = `
interface ExtraGlobal {
	tag: string;
}
`,
			},
			{
				path = "/tsref/node_modules/@types/my-pkg/index.d.ts",
				content = `
declare const MY_PKG_CONST: ExtraGlobal;
`,
			},
		}

		roots := [1]string{"/tsref/src/main.ts"}
		cfg := default_load_config()
		cfg.base_dir = "/tsref"

		p, ok := program_load_memory(files[:], roots[:], cfg, context.allocator)
		defer program_destroy(p)

		testing.expect(t, p != nil)
		testing.expect(t, ok)
		testing.expect_value(t, len(p.diags.items), 0)

		extra_meta, extra_ok := program_file_by_path(p, "/tsref/src/extra.d.ts")
		types_meta, types_ok := program_file_by_path(p, "/tsref/node_modules/@types/my-pkg/index.d.ts")
		testing.expect(t, extra_ok && extra_meta.kind == .Imported)
		testing.expect(t, types_ok && types_meta.kind == .Type_Def && types_meta.is_external_lib)

		extra_sym, has_extra := lookup_global(p, "ExtraGlobal")
		pkg_sym, has_pkg := lookup_global(p, "MY_PKG_CONST")
		testing.expect(t, has_extra && extra_sym != binder.SYMBOL_ID_NONE)
		testing.expect(t, has_pkg && pkg_sym != binder.SYMBOL_ID_NONE)
	}

	// Subtest B: `/// <reference no-default-lib="true" />` + `/// <reference lib="es2015.promise" />` with VFS lib_dir.
	{
		files := [?]Memory_File{
			{
				path = "/libtest/app.ts",
				content = `/// <reference no-default-lib="true" />
/// <reference lib="es2015.promise" />
export type P = CustomPromise<number>;
`,
			},
			{
				path = "/libs/lib.es5.d.ts",
				content = `
interface CustomBaseObject {
	toString(): string;
}
`,
			},
			{
				path = "/libs/lib.es2015.promise.d.ts",
				content = `/// <reference lib="es5" />
interface CustomPromise<T> {
	then(cb: (v: T) => void): void;
}
`,
			},
			{
				path = "/libs/lib.es2022.full.d.ts",
				content = `
interface ShouldNotBeLoaded {
	nope: boolean;
}
`,
			},
		}

		roots := [1]string{"/libtest/app.ts"}
		cfg := default_load_config()
		cfg.base_dir = "/libtest"
		cfg.lib_dir = "/libs"

		p, ok := program_load_memory(files[:], roots[:], cfg, context.allocator)
		defer program_destroy(p)

		testing.expect(t, p != nil)
		testing.expect(t, ok)
		testing.expect_value(t, len(p.diags.items), 0)

		// Topological lib order: es5 (0) -> es2015.promise (1) -> app.ts (2).
		testing.expect_value(t, program_file_count(p), 3)
		m0, _ := program_file_by_id(p, binder.File_Id(0))
		m1, _ := program_file_by_id(p, binder.File_Id(1))
		m2, _ := program_file_by_id(p, binder.File_Id(2))
		testing.expect_value(t, m0.path, "/libs/lib.es5.d.ts")
		testing.expect_value(t, m1.path, "/libs/lib.es2015.promise.d.ts")
		testing.expect_value(t, m2.path, "/libtest/app.ts")

		_, has_base := lookup_global(p, "CustomBaseObject")
		_, has_prom := lookup_global(p, "CustomPromise")
		_, has_default := lookup_global(p, "ShouldNotBeLoaded")
		testing.expect(t, has_base)
		testing.expect(t, has_prom)
		testing.expect(t, !has_default)
	}
}

// =============================================================================
// 6. `declare global` & Cross-File Interface Merging (Lib + User `.d.ts` + Module)
// =============================================================================

@(test)
test_declare_global_and_interface_merging :: proc(t: ^testing.T) {
	files := [?]Memory_File{
		{
			path = "/merge/global.d.ts",
			content = `
interface Array<T> {
	firstOrUndefined(): T | undefined;
}
`,
		},
		{
			path = "/merge/mod.ts",
			content = `
export const version = 1;

declare global {
	interface Array<T> {
		lastOrUndefined(): T | undefined;
	}
	var APP_BUILD_ID: string;
}
`,
		},
	}

	roots := [2]string{"/merge/global.d.ts", "/merge/mod.ts"}
	cfg := default_load_config()
	cfg.base_dir = "/merge"

	p, ok := program_load_memory(files[:], roots[:], cfg, context.allocator)
	defer program_destroy(p)

	testing.expect(t, p != nil)
	testing.expect(t, ok)
	testing.expect_value(t, len(p.diags.items), 0)

	arr_sym_id, has_arr := lookup_global(p, "Array")
	testing.expect(t, has_arr)
	arr_sym := binder.get_symbol(&p.pb, arr_sym_id)
	testing.expect(t, arr_sym != nil)
	// Merged from prelude lib + global.d.ts + mod.ts `declare global`.
	testing.expect(t, binder.symbol_decl_count(&p.pb, arr_sym) >= 3)

	_, has_first := lookup_member(p, arr_sym_id, "firstOrUndefined")
	_, has_last := lookup_member(p, arr_sym_id, "lastOrUndefined")
	testing.expect(t, has_first)
	testing.expect(t, has_last)

	build_sym, has_build := lookup_global(p, "APP_BUILD_ID")
	testing.expect(t, has_build && build_sym != binder.SYMBOL_ID_NONE)
}

// =============================================================================
// 7. `program_load_from_tsconfig` & Borrowed `Lib_Cache` Reuse
// =============================================================================

@(test)
test_program_load_from_tsconfig_and_borrowed_lib_cache :: proc(t: ^testing.T) {
	// Test `program_load_from_tsconfig` over a real temporary project directory on disk
	// with `include`/`exclude` globs, `paths`, and borrowed `Lib_Cache`.
	tmp_dir, tmp_err := os.make_directory_temp("", "mimir-prog-test-*", context.allocator)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, context.allocator)
	}

	src_dir, _ := os.join_path([]string{tmp_dir, "src"}, context.allocator)
	defer delete(src_dir, context.allocator)
	testing.expect_value(t, os.make_directory(src_dir), nil)

	cfg_path, _ := os.join_path([]string{tmp_dir, "tsconfig.json"}, context.allocator)
	defer delete(cfg_path, context.allocator)
	main_path, _ := os.join_path([]string{src_dir, "main.ts"}, context.allocator)
	defer delete(main_path, context.allocator)
	helper_path, _ := os.join_path([]string{src_dir, "helper.ts"}, context.allocator)
	defer delete(helper_path, context.allocator)
	ignored_path, _ := os.join_path([]string{src_dir, "ignored.spec.ts"}, context.allocator)
	defer delete(ignored_path, context.allocator)

	testing.expect_value(t, os.write_entire_file(cfg_path, `{
	"compilerOptions": {
		"strict": true,
		"target": "ES2022",
		"moduleResolution": "Bundler",
		"paths": {
			"@/*": ["./src/*"]
		}
	},
	"include": ["src/**/*"],
	"exclude": ["**/*.spec.ts"]
}`), nil)

	testing.expect_value(t, os.write_entire_file(main_path, `
import { greet } from "@/helper";
export const msg = greet("mimir");
`), nil)

	testing.expect_value(t, os.write_entire_file(helper_path, `
export function greet(name: string): string {
	return name;
}
`), nil)

	testing.expect_value(t, os.write_entire_file(ignored_path, `
export const shouldNotBeIncluded = 1;
`), nil)

	shared_cache: libs.Lib_Cache
	testing.expect_value(t, libs.cache_init(&shared_cache, {}, context.allocator), nil)
	defer libs.cache_destroy(&shared_cache)

	cfg := default_load_config()
	cfg.lib_cache = &shared_cache

	p1, ok1 := program_load_from_tsconfig(cfg_path, cfg, context.allocator)
	defer program_destroy(p1)

	testing.expect(t, p1 != nil)
	testing.expect(t, ok1)
	testing.expect_value(t, len(p1.diags.items), 0)
	testing.expect(t, !p1.has_owned_lib_cache)
	testing.expect_value(t, libs.cache_count(&shared_cache), 1)

	// Prelude + src/helper.ts + src/main.ts (ignored.spec.ts must be excluded!).
	testing.expect_value(t, program_file_count(p1), 3)
	_, has_main := program_file_by_path(p1, main_path)
	_, has_helper := program_file_by_path(p1, helper_path)
	_, has_ignored := program_file_by_path(p1, ignored_path)
	testing.expect(t, has_main)
	testing.expect(t, has_helper)
	testing.expect(t, !has_ignored)

	// Second Program reuses the exact same borrowed Lib_Cache without re-parsing prelude.
	p2, ok2 := program_load_from_tsconfig(cfg_path, cfg, context.allocator)
	defer program_destroy(p2)
	testing.expect(t, p2 != nil && ok2)
	testing.expect_value(t, libs.cache_count(&shared_cache), 1)
}

// =============================================================================
// 8. Real-World Disk Test: Official TypeScript `es5.d.ts` + `es2015.d.ts`
// =============================================================================

@(test)
test_real_world_official_typescript_libs :: proc(t: ^testing.T) {
	lib_dir, owned, found := find_ts_lib_dir()
	if !found {
		log.info("Skipping test_real_world_official_typescript_libs: references/typescript/src/lib not present")
		return
	}
	defer if owned {
		delete(lib_dir, context.allocator)
	}

	// Create a real user `.ts` file on disk and load it alongside official TS es5+es2015 libs.
	tmp_dir, tmp_err := os.make_directory_temp("", "mimir-tslib-test-*", context.allocator)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, context.allocator)
	}

	user_path, _ := os.join_path([]string{tmp_dir, "user.ts"}, context.allocator)
	defer delete(user_path, context.allocator)
	testing.expect_value(t, os.write_entire_file(user_path, `
export async function doubleAll(xs: Array<number>): Promise<Array<number>> {
	const m = new Map<number, number>();
	for (const x of xs) {
		m.set(x, x * 2);
	}
	return xs;
}
`), nil)

	lib_names := [1]string{"es2015"}
	cfg := default_load_config()
	cfg.base_dir = tmp_dir
	cfg.lib_dir = lib_dir
	cfg.use_builtin_prelude = false
	cfg.options.lib = lib_names[:]
	cfg.options.present += {.Lib}

	roots := [1]string{user_path}
	p, ok := program_load_files(roots[:], cfg, context.allocator)
	defer program_destroy(p)

	testing.expect(t, p != nil)
	testing.expect(t, ok)
	testing.expect_value(t, len(p.diags.items), 0)

	// Official es2015 expands to >= 10 lib files, all bound BEFORE user.ts!
	user_meta, user_ok := program_file_by_path(p, user_path)
	testing.expect(t, user_ok && user_meta != nil)
	testing.expect_value(t, user_meta.kind, Program_File_Kind.Root)
	testing.expect(t, int(user_meta.file_id) >= 10)

	// Verify all lib files precede user_meta.file_id in deterministic topological order.
	for i in 0 ..< int(user_meta.file_id) {
		meta, meta_ok := program_file_by_id(p, binder.File_Id(i))
		testing.expect(t, meta_ok && meta.kind == .Lib)
	}

	// Verify core ES5 & ES2015 globals are linked into Program_Binder.
	arr_sym, has_arr := lookup_global(p, "Array")
	prom_sym, has_prom := lookup_global(p, "Promise")
	map_sym, has_map := lookup_global(p, "Map")
	testing.expect(t, has_arr && arr_sym != binder.SYMBOL_ID_NONE)
	testing.expect(t, has_prom && prom_sym != binder.SYMBOL_ID_NONE)
	testing.expect(t, has_map && map_sym != binder.SYMBOL_ID_NONE)
}

// =============================================================================
// 9. `resolve_options_from_tsconfig` Bridge Helper
// =============================================================================

@(test)
test_resolve_options_from_tsconfig_bridge :: proc(t: ^testing.T) {
	targets := [1]string{"./src/*"}
	paths := [1]tsconfig.Path_Entry{{pattern = "@/*", targets = targets[:]}}
	root_dirs := [2]string{"src", "generated"}
	type_roots := [1]string{"./custom-types"}
	conds := [1]string{"my-custom-cond"}
	ambient := [1]string{"*.svg"}

	opts := tsconfig.default_compiler_options()
	opts.module_resolution = .NodeNext
	opts.base_url = "./src"
	opts.paths = paths[:]
	opts.root_dirs = root_dirs[:]
	opts.type_roots = type_roots[:]
	opts.custom_conditions = conds[:]
	opts.resolve_json_module = true
	opts.allow_importing_ts_extensions = true

	ro := resolve_options_from_tsconfig(&opts, "/workspace", ambient[:], context.allocator)
	defer {
		delete(ro.paths_base_dir, context.allocator)
		delete(ro.paths, context.allocator)
		for d in ro.root_dirs {
			delete(d, context.allocator)
		}
		delete(ro.root_dirs, context.allocator)
		for tr in ro.type_roots {
			delete(tr, context.allocator)
		}
		delete(ro.type_roots, context.allocator)
	}

	testing.expect_value(t, ro.mode, resolver.Resolution_Mode.NodeNext)
	testing.expect_value(t, ro.base_dir, "/workspace")
	testing.expect_value(t, ro.paths_base_dir, "/workspace/src")
	testing.expect_value(t, len(ro.paths), 1)
	testing.expect_value(t, ro.paths[0].pattern, "@/*")
	testing.expect_value(t, len(ro.root_dirs), 2)
	testing.expect_value(t, ro.root_dirs[0], "/workspace/src")
	testing.expect_value(t, ro.root_dirs[1], "/workspace/generated")
	testing.expect_value(t, len(ro.type_roots), 1)
	testing.expect_value(t, ro.type_roots[0], "/workspace/custom-types")
	testing.expect_value(t, len(ro.custom_conditions), 1)
	testing.expect_value(t, len(ro.ambient_modules), 1)
	testing.expect(t, ro.resolve_json_module)
	testing.expect(t, ro.allow_importing_ts_extensions)
}

// =============================================================================
// 10. Source Descriptors, Module Augmentation & Error/Suppression Paths
// =============================================================================

@(test)
test_source_descriptors_module_augmentation_and_error_paths :: proc(t: ^testing.T) {
	// A. Source_Descriptor accuracy across .ts, .mts, .cts, .d.ts, .js, .mjs, .cjs.
	{
		files := [?]Memory_File{
			{path = "/exts/a.ts", content = "export const a = 1;"},
			{path = "/exts/b.mts", content = "export const b = 2;"},
			{path = "/exts/c.cts", content = "export const c = 3;"},
			{path = "/exts/d.d.ts", content = "export declare const d: number;"},
			{path = "/exts/e.js", content = "export const e = 5;"},
			{path = "/exts/f.mjs", content = "export const f = 6;"},
			{path = "/exts/g.cjs", content = "module.exports = { g: 7 };"},
		}
		roots := [?]string{
			"/exts/a.ts",
			"/exts/b.mts",
			"/exts/c.cts",
			"/exts/d.d.ts",
			"/exts/e.js",
			"/exts/f.mjs",
			"/exts/g.cjs",
		}
		cfg := default_load_config()
		cfg.options.no_lib = true

		p, ok := program_load_memory(files[:], roots[:], cfg, context.allocator)
		defer program_destroy(p)
		testing.expect(t, p != nil && ok)

		m_ts, _ := program_file_by_path(p, "/exts/a.ts")
		m_mts, _ := program_file_by_path(p, "/exts/b.mts")
		m_cts, _ := program_file_by_path(p, "/exts/c.cts")
		m_dts, _ := program_file_by_path(p, "/exts/d.d.ts")
		m_js, _ := program_file_by_path(p, "/exts/e.js")
		m_mjs, _ := program_file_by_path(p, "/exts/f.mjs")
		m_cjs, _ := program_file_by_path(p, "/exts/g.cjs")

		testing.expect_value(t, m_ts.sf.desc.language, source.Language.TypeScript)
		testing.expect_value(t, m_mts.sf.desc.module_kind, source.Module_Kind.Module)
		testing.expect_value(t, m_cts.sf.desc.module_kind, source.Module_Kind.CommonJS)
		testing.expect(t, m_dts.is_declaration_file)
		testing.expect_value(t, m_dts.sf.desc.language, source.Language.TypeScript_Definition)
		testing.expect_value(t, m_js.sf.desc.language, source.Language.JavaScript)
		testing.expect_value(t, m_mjs.sf.desc.module_kind, source.Module_Kind.Module)
		testing.expect_value(t, m_cjs.sf.desc.module_kind, source.Module_Kind.CommonJS)
	}

	// B. Physical module augmentation merges into target module interface.
	{
		files := [?]Memory_File{
			{
				path = "/aug/target.ts",
				content = `
export interface Widget {
	id: number;
}
`,
			},
			{
				path = "/aug/plugin.ts",
				content = `
export {};
declare module "./target" {
	interface Widget {
		pluginLabel: string;
	}
}
`,
			},
		}
		roots := [1]string{"/aug/plugin.ts"}
		cfg := default_load_config()
		cfg.options.no_lib = true

		p, ok := program_load_memory(files[:], roots[:], cfg, context.allocator)
		defer program_destroy(p)
		testing.expect(t, p != nil && ok)
		testing.expect_value(t, program_file_count(p), 2)

		target_meta, target_ok := program_file_by_path(p, "/aug/target.ts")
		testing.expect(t, target_ok && target_meta != nil)

		widget_sym, has_widget := lookup_module_export(p, target_meta.file_id, "Widget")
		testing.expect(t, has_widget)
		_, has_id := lookup_member(p, widget_sym, "id")
		_, has_label := lookup_member(p, widget_sym, "pluginLabel")
		testing.expect(t, has_id)
		testing.expect(t, has_label)
	}

	// C. Missing `/// <reference types="..." />` emits DIAG_T_CANNOT_FIND_TYPE_DEF,
	//    and `emit_unresolved_module_diags = false` suppresses unresolved diagnostics.
	{
		files := [?]Memory_File{
			{
				path = "/err/a.ts",
				content = `/// <reference types="ghost-types" />
import { x } from "./ghost";
export const y = x;
`,
			},
		}
		roots := [1]string{"/err/a.ts"}

		cfg_emit := default_load_config()
		cfg_emit.options.no_lib = true
		p1, ok1 := program_load_memory(files[:], roots[:], cfg_emit, context.allocator)
		defer program_destroy(p1)
		testing.expect(t, p1 != nil && !ok1)
		testing.expect_value(t, len(p1.diags.items), 2)
		testing.expect_value(t, p1.diags.items[0].code, diag.DIAG_T_CANNOT_FIND_TYPE_DEF)
		testing.expect_value(t, p1.diags.items[0].found, "ghost-types")
		testing.expect_value(t, p1.diags.items[1].code, diag.DIAG_T_CANNOT_FIND_MODULE)
		testing.expect_value(t, p1.diags.items[1].found, "./ghost")

		cfg_quiet := default_load_config()
		cfg_quiet.options.no_lib = true
		cfg_quiet.emit_unresolved_module_diags = false
		p2, ok2 := program_load_memory(files[:], roots[:], cfg_quiet, context.allocator)
		defer program_destroy(p2)
		testing.expect(t, p2 != nil && ok2)
		testing.expect_value(t, len(p2.diags.items), 0)
	}
}

@(test)
test_program_disk_walk_getdents_symlinks_and_snapshot_cache :: proc(t: ^testing.T) {
	base := "/tmp/mimir-program-diksh-test"
	_ = os.remove_all(base)
	defer _ = os.remove_all(base)

	proj := fmt.tprintf("%s/proj", base)
	src := fmt.tprintf("%s/src", proj)
	nested := fmt.tprintf("%s/nested", src)
	nm := fmt.tprintf("%s/node_modules/pkg", proj)
	git_dir := fmt.tprintf("%s/.git", proj)

	testing.expect_value(t, os.make_directory_all(nested), nil)
	testing.expect_value(t, os.make_directory_all(nm), nil)
	testing.expect_value(t, os.make_directory_all(git_dir), nil)

	// External symlink target outside project dir.
	ext_target := fmt.tprintf("%s/external_target.ts", base)
	testing.expect_value(t, os.write_entire_file(ext_target, "export const fromSymlink: number = 77;\n"), nil)

	// Ignored files that MUST NOT be discovered.
	testing.expect_value(t, os.write_entire_file(fmt.tprintf("%s/ignored.ts", nm), "export const bad = 1;\n"), nil)
	testing.expect_value(t, os.write_entire_file(fmt.tprintf("%s/ignored.ts", git_dir), "export const bad = 2;\n"), nil)
	testing.expect_value(t, os.write_entire_file(fmt.tprintf("%s/README.md", proj), "# ignored\n"), nil)

	// 18 small modules in src/ (triggers wave-parallel parse >= 16 + snapshot path cache).
	for i in 0 ..< 18 {
		path := fmt.tprintf("%s/m%02d.ts", src, i)
		content: string
		if i == 0 {
			content = "export const v0: number = 1;\n"
		} else {
			content = fmt.tprintf("import {{ v%d }} from \"./m%02d\";\nexport const v%d: number = v%d + 1;\n", i - 1, i - 1, i, i - 1)
		}
		testing.expect_value(t, os.write_entire_file(path, content), nil)
	}

	// Large >8 KiB nested file crossing stack-read fast path.
	sb: strings.Builder
	strings.builder_init(&sb, context.allocator)
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, "import { v17 } from \"../m17\";\nimport { fromSymlink } from \"../linked\";\n")
	for i in 0 ..< 400 {
		fmt.sbprintf(&sb, "// padding comment line %03d to force file size well beyond 8192 bytes\n", i)
	}
	strings.write_string(&sb, "export const bigResult: number = v17 + fromSymlink;\n")
	testing.expect(t, len(strings.to_string(sb)) > 16384, "large file fixture must exceed 8 KiB")
	testing.expect_value(t, os.write_entire_file(fmt.tprintf("%s/big.ts", nested), strings.to_string(sb)), nil)

	// Symlink to a regular .ts file (must be discovered) + cyclic symlink to parent dir (must NOT loop).
	testing.expect_value(t, os.symlink(ext_target, fmt.tprintf("%s/linked.ts", src)), nil)
	testing.expect_value(t, os.symlink(proj, fmt.tprintf("%s/loop_dir", src)), nil)

	tc_path := fmt.tprintf("%s/tsconfig.json", proj)
	testing.expect_value(t, os.write_entire_file(tc_path, `{
  "compilerOptions": {
    "strict": true,
    "noLib": true,
    "moduleResolution": "bundler"
  },
  "include": ["src/**/*"]
}`), nil)

	p, ok := program_load_from_tsconfig(tc_path, default_load_config(), context.allocator)
	defer program_destroy(p)
	testing.expect(t, p != nil && ok, "disk walk + symlink + snapshot cache load should succeed cleanly")
	// 18 mXX.ts + 1 nested/big.ts + 1 linked.ts = 20 files (no node_modules/.git/loop_dir).
	testing.expect_value(t, program_file_count(p), 20)

	big_meta, has_big := program_file_by_path(p, fmt.tprintf("%s/big.ts", nested))
	testing.expect(t, has_big && big_meta != nil)
	_, has_big_res := lookup_module_export(p, big_meta.file_id, "bigResult")
	testing.expect(t, has_big_res)

	_, has_nm := program_file_by_path(p, fmt.tprintf("%s/ignored.ts", nm))
	testing.expect(t, !has_nm, "node_modules file must not be discovered")

	// Missing explicit root file must still report error (no false positive from snapshot cache).
	missing_roots := [2]string{
		fmt.tprintf("%s/m00.ts", src),
		fmt.tprintf("%s/does_not_exist.ts", src),
	}
	cfg_missing := default_load_config()
	cfg_missing.options.no_lib = true
	p_miss, ok_miss := program_load_files(missing_roots[:], cfg_missing, context.allocator)
	defer program_destroy(p_miss)
	testing.expect(t, p_miss != nil && !ok_miss, "missing root file must fail cleanly")
	testing.expect(t, diag.bag_has_errors(&p_miss.diags))
}

// =============================================================================
// 11. Language-Agnostic Preprocessor, Extra Source Extensions & Ambient Sources
// =============================================================================

@(private = "file")
_Mock_Preprocess_Ctx :: struct {
	calls:        int,
	handled_cnt:  int,
	banner_label: string,
}

@(private = "file")
_Mock_File_Meta :: struct {
	orig_path: string,
	raw_len:   int,
	source_id: sp.Source_Id,
	tag:       string,
}

// Thread-safe mock preprocessor lowering `.mock` files (format: `<ts-block>...</ts-block>`)
// into virtual TypeScript modules allocated strictly inside `worker_arena`.
@(private = "file")
_mock_preprocess_file :: proc(
	user_data: rawptr,
	path: string,
	raw_text: string,
	source_id: sp.Source_Id,
	worker_arena: ^arena.Arena,
	diags: ^diag.Diag_Bag,
) -> Preprocess_File_Result {
	ctx := (^_Mock_Preprocess_Ctx)(user_data)
	if ctx != nil {
		sync.atomic_add(&ctx.calls, 1)
	}
	if !strings.has_suffix(path, ".mock") {
		return Preprocess_File_Result{handled = false}
	}
	if ctx != nil {
		sync.atomic_add(&ctx.handled_cnt, 1)
	}

	if strings.contains(raw_text, "FAIL_PREPROCESS") {
		if diags != nil {
			diag.bag_push(diags, diag.Diagnostic{
				span      = sp.SPAN_EMPTY,
				source_id = source_id,
				code      = diag.DIAG_T_CANNOT_FIND_MODULE,
				severity  = .Error,
				tag       = "mock.preprocess_failed",
				expected  = "valid mock block",
				found     = "FAIL_PREPROCESS",
			})
		}
		return Preprocess_File_Result{
			handled = true,
			failed  = true,
		}
	}

	OPEN_TAG :: "<ts>"
	CLOSE_TAG :: "</ts>"
	start_idx := strings.index(raw_text, OPEN_TAG)
	end_idx := strings.index(raw_text, CLOSE_TAG)
	inner := raw_text
	if start_idx >= 0 && end_idx > start_idx + len(OPEN_TAG) {
		inner = raw_text[start_idx + len(OPEN_TAG):end_idx]
	}

	vtext, v_err := arena.alloc_string(worker_arena, inner)
	if v_err != nil {
		return Preprocess_File_Result{handled = true, failed = true}
	}

	meta_ptr, m_err := arena.alloc(worker_arena, _Mock_File_Meta)
	if m_err == nil && meta_ptr != nil {
		cloned_path, _ := arena.alloc_string(worker_arena, path)
		label := ctx.banner_label if ctx != nil else "mock"
		cloned_tag, _ := arena.alloc_string(worker_arena, label)
		meta_ptr^ = _Mock_File_Meta{
			orig_path = cloned_path,
			raw_len   = len(raw_text),
			source_id = source_id,
			tag       = cloned_tag,
		}
	}

	return Preprocess_File_Result{
		virtual_text = vtext,
		desc         = source.descriptor_ts(.Module),
		user_data    = meta_ptr,
		handled      = true,
		failed       = false,
	}
}

@(test)
test_preprocessor_extra_extensions_and_ambient_sources_memory :: proc(t: ^testing.T) {
	extra_exts := [?]string{".mock"}
	ambients := [?]Memory_File{
		{
			path    = "/virtual/mock-runtime.d.ts",
			content = `
declare function __mockHelper(label: string): number;
declare interface MockGlobalRegistry {
	version: number;
}
`,
		},
	}

	// A. Small serial wave: cross-file imports `.ts <-> .mock`, `user_data`, `extra_ambient_sources`.
	{
		files := [?]Memory_File{
			{
				path    = "/app/src/util.ts",
				content = `export const baseValue: number = 42;`,
			},
			{
				path    = "/app/src/Widget.mock",
				content = `<ts>
import { baseValue } from "./util";
export const widgetScore: number = baseValue + __mockHelper("widget");
export default function Widget(): number { return widgetScore; }
</ts>`,
			},
			{
				path    = "/app/src/entry.ts",
				content = `
import Widget, { widgetScore } from "./Widget.mock";
export const total: number = Widget() + widgetScore + __mockHelper("entry");
`,
			},
		}
		roots := [1]string{"/app/src/entry.ts"}

		pp_ctx := _Mock_Preprocess_Ctx{banner_label = "serial-v1"}
		cfg := default_load_config()
		cfg.options.no_lib = true
		cfg.extra_source_extensions = extra_exts[:]
		cfg.extra_ambient_sources = ambients[:]
		cfg.preprocess_file = _mock_preprocess_file
		cfg.preprocess_user_data = &pp_ctx

		p, ok := program_load_memory(files[:], roots[:], cfg, context.allocator)
		defer program_destroy(p)
		testing.expect(t, p != nil && ok, "serial preprocess + ambient + cross-file import should succeed")
		testing.expect_value(t, len(p.diags.items), 0)
		// 1 extra ambient + 3 user/imported files = 4 files total.
		testing.expect_value(t, program_file_count(p), 4)
		testing.expect_value(t, sync.atomic_load_explicit(&pp_ctx.calls, .Relaxed), 3)
		testing.expect_value(t, sync.atomic_load_explicit(&pp_ctx.handled_cnt, .Relaxed), 1)

		// Extra ambient file is bound as .Lib before user files and exposes global declarations.
		amb_meta, has_amb := program_file_by_path(p, "/virtual/mock-runtime.d.ts")
		testing.expect(t, has_amb && amb_meta != nil)
		testing.expect_value(t, amb_meta.kind, Program_File_Kind.Lib)
		testing.expect(t, amb_meta.is_external_lib)
		testing.expect(t, amb_meta.is_declaration_file)
		testing.expect(t, amb_meta.user_data == nil)

		helper_sym, has_helper := lookup_global(p, "__mockHelper")
		testing.expect(t, has_helper && helper_sym != binder.SYMBOL_ID_NONE)
		reg_sym, has_reg := lookup_global(p, "MockGlobalRegistry")
		testing.expect(t, has_reg && reg_sym != binder.SYMBOL_ID_NONE)

		// `.mock` file metadata preserves arena-owned `user_data` and exact final `Source_Id`.
		widget_meta, has_widget := program_file_by_path(p, "/app/src/Widget.mock")
		testing.expect(t, has_widget && widget_meta != nil)
		testing.expect(t, amb_meta.file_id < widget_meta.file_id, "ambient must bind before user files")
		testing.expect(t, widget_meta.user_data != nil)
		md := (^_Mock_File_Meta)(widget_meta.user_data)
		testing.expect_value(t, md.orig_path, "/app/src/Widget.mock")
		testing.expect_value(t, md.source_id, widget_meta.sf.id)
		testing.expect_value(t, md.tag, "serial-v1")
		_, has_wscore := lookup_module_export(p, widget_meta.file_id, "widgetScore")
		testing.expect(t, has_wscore)

		// Plain `.ts` files have nil `user_data` and resolve exports from `.mock`.
		entry_meta, has_entry := program_file_by_path(p, "/app/src/entry.ts")
		testing.expect(t, has_entry && entry_meta != nil)
		testing.expect(t, entry_meta.user_data == nil)
		_, has_total := lookup_module_export(p, entry_meta.file_id, "total")
		testing.expect(t, has_total)

		// Verify module edges wired in both directions: entry.ts -> Widget.mock -> util.ts.
		util_meta, has_util := program_file_by_path(p, "/app/src/util.ts")
		testing.expect(t, has_util && util_meta != nil)
		entry_edge, has_entry_edge := binder.program_binder_get_module_edge(&p.pb, entry_meta.file_id, "./Widget.mock")
		testing.expect(t, has_entry_edge)
		testing.expect_value(t, entry_edge, widget_meta.file_id)
		widget_edge, has_widget_edge := binder.program_binder_get_module_edge(&p.pb, widget_meta.file_id, "./util")
		testing.expect(t, has_widget_edge)
		testing.expect_value(t, widget_edge, util_meta.file_id)
	}

	// B. Fatal preprocess failure (serial + parallel wave): must emit ONLY preprocessor diagnostic
	//    and NEVER emit a bogus `program.file_not_found`.
	{
		// Serial failure (1 file).
		files_s := [?]Memory_File{
			{path = "/fail/bad.mock", content = "FAIL_PREPROCESS"},
		}
		roots_s := [1]string{"/fail/bad.mock"}
		cfg := default_load_config()
		cfg.options.no_lib = true
		cfg.extra_source_extensions = extra_exts[:]
		cfg.preprocess_file = _mock_preprocess_file

		ps, oks := program_load_memory(files_s[:], roots_s[:], cfg, context.allocator)
		defer program_destroy(ps)
		testing.expect(t, ps != nil && !oks)
		testing.expect_value(t, len(ps.diags.items), 1)
		testing.expect_value(t, ps.diags.items[0].tag, "mock.preprocess_failed")

		// Parallel wave failure (18 files, one failing).
		N :: 18
		files_p: [N]Memory_File
		roots_p: [N]string
		path_bufs: [N]string
		content_bufs: [N]string
		defer {
			for i in 0 ..< N {
				delete(path_bufs[i], context.allocator)
				delete(content_bufs[i], context.allocator)
			}
		}
		for i in 0 ..< N {
			path_bufs[i] = fmt.aprintf("/pfail/c%02d.mock", i)
			if i == 7 {
				content_bufs[i] = strings.clone("FAIL_PREPROCESS", context.allocator)
			} else {
				content_bufs[i] = fmt.aprintf("<ts>export const v%d: number = %d;</ts>", i, i)
			}
			files_p[i] = Memory_File{path = path_bufs[i], content = content_bufs[i]}
			roots_p[i] = path_bufs[i]
		}

		pp, okp := program_load_memory(files_p[:], roots_p[:], cfg, context.allocator)
		defer program_destroy(pp)
		testing.expect(t, pp != nil && !okp)
		testing.expect_value(t, len(pp.diags.items), 1)
		testing.expect_value(t, pp.diags.items[0].tag, "mock.preprocess_failed")
		// 17 healthy files bound; the 1 failed file was skipped cleanly.
		testing.expect_value(t, program_file_count(pp), N - 1)
	}
}

@(test)
test_preprocessor_extra_extensions_and_ambient_sources_tsconfig_parallel :: proc(t: ^testing.T) {
	tmp_dir, tmp_err := os.make_directory_temp("", "mimir-prog-ext-*", context.allocator)
	testing.expect_value(t, tmp_err, nil)
	defer delete(tmp_dir, context.allocator)
	defer _ = os.remove_all(tmp_dir)

	src := fmt.tprintf("%s/src", tmp_dir)
	nm := fmt.tprintf("%s/node_modules/extpkg", tmp_dir)
	testing.expect_value(t, os.make_directory_all(src), nil)
	testing.expect_value(t, os.make_directory_all(nm), nil)

	// Shared TypeScript utility imported by `.mock` files.
	testing.expect_value(t, os.write_entire_file(
		fmt.tprintf("%s/shared.ts", src),
		"export const sharedFactor: number = 10;\n",
	), nil)

	// 18 `.mock` files + 2 `.ts` files = 20 discovered files -> triggers parallel wave parsing (>= 16).
	MOCK_COUNT :: 18
	for i in 0 ..< MOCK_COUNT {
		p := fmt.tprintf("%s/comp%02d.mock", src, i)
		content: string
		if i == 0 {
			content = `<ts>
import { sharedFactor } from "./shared";
export const c0: number = sharedFactor + __mockGlobal(0);
</ts>`
		} else {
			content = fmt.tprintf(
				"<ts>\nimport {{ c%d }} from \"./comp%02d.mock\";\nexport const c%d: number = c%d + __mockGlobal(%d);\n</ts>",
				i - 1, i - 1, i, i - 1, i,
			)
		}
		testing.expect_value(t, os.write_entire_file(p, content), nil)
	}

	// TS entry importing the final `.mock` component.
	testing.expect_value(t, os.write_entire_file(
		fmt.tprintf("%s/app.ts", src),
		"import { c17 } from \"./comp17.mock\";\nexport const finalAnswer: number = c17;\n",
	), nil)

	// Non-matching files and node_modules `.mock` file MUST NOT be discovered.
	testing.expect_value(t, os.write_entire_file(fmt.tprintf("%s/style.css", src), "body {}\n"), nil)
	testing.expect_value(t, os.write_entire_file(fmt.tprintf("%s/README.md", tmp_dir), "# docs\n"), nil)
	testing.expect_value(t, os.write_entire_file(
		fmt.tprintf("%s/Ignored.mock", nm),
		"<ts>export const bad = 1;</ts>\n",
	), nil)

	tc_path := fmt.tprintf("%s/tsconfig.json", tmp_dir)
	testing.expect_value(t, os.write_entire_file(tc_path, `{
  "compilerOptions": {
    "strict": true,
    "noLib": true,
    "moduleResolution": "bundler"
  },
  "include": ["src/**/*"]
}`), nil)

	extra_exts := [?]string{".mock"}
	ambients := [?]Memory_File{
		{
			path    = "/virtual/mock-globals.d.ts",
			content = "declare function __mockGlobal(n: number): number;\n",
		},
	}

	pp_ctx := _Mock_Preprocess_Ctx{banner_label = "wave-v1"}
	cfg := default_load_config()
	cfg.extra_source_extensions = extra_exts[:]
	cfg.extra_ambient_sources = ambients[:]
	cfg.preprocess_file = _mock_preprocess_file
	cfg.preprocess_user_data = &pp_ctx

	p, ok := program_load_from_tsconfig(tc_path, cfg, context.allocator)
	defer program_destroy(p)
	testing.expect(t, p != nil && ok, "tsconfig discovery + parallel wave preprocess + ambient should succeed")
	testing.expect_value(t, len(p.diags.items), 0)
	// 1 extra ambient + 18 .mock + 2 .ts = 21 files.
	testing.expect_value(t, program_file_count(p), 1 + MOCK_COUNT + 2)
	testing.expect_value(t, sync.atomic_load_explicit(&pp_ctx.handled_cnt, .Relaxed), MOCK_COUNT)

	// Global declared in extra_ambient_sources is bound before user files.
	glob_sym, has_glob := lookup_global(p, "__mockGlobal")
	testing.expect(t, has_glob && glob_sym != binder.SYMBOL_ID_NONE)
	amb_meta, has_amb := program_file_by_path(p, "/virtual/mock-globals.d.ts")
	testing.expect(t, has_amb && amb_meta != nil)
	testing.expect_value(t, amb_meta.kind, Program_File_Kind.Lib)

	// Verify every `.mock` file got its arena-owned `user_data` with matching `Source_Id`.
	for i in 0 ..< MOCK_COUNT {
		mp := fmt.tprintf("%s/comp%02d.mock", src, i)
		meta, found := program_file_by_path(p, mp)
		testing.expect(t, found && meta != nil)
		testing.expect(t, amb_meta.file_id < meta.file_id)
		testing.expect(t, meta.user_data != nil)
		md := (^_Mock_File_Meta)(meta.user_data)
		testing.expect_value(t, md.orig_path, mp)
		testing.expect_value(t, md.source_id, meta.sf.id)
		testing.expect_value(t, md.tag, "wave-v1")
	}

	// Verify `.ts` entry resolved `./comp17.mock` and has `user_data == nil`.
	app_meta, has_app := program_file_by_path(p, fmt.tprintf("%s/app.ts", src))
	testing.expect(t, has_app && app_meta != nil)
	testing.expect(t, app_meta.user_data == nil)
	_, has_final := lookup_module_export(p, app_meta.file_id, "finalAnswer")
	testing.expect(t, has_final)

	// Verify ignored files were NOT loaded.
	_, has_ignored_nm := program_file_by_path(p, fmt.tprintf("%s/Ignored.mock", nm))
	testing.expect(t, !has_ignored_nm)
	_, has_css := program_file_by_path(p, fmt.tprintf("%s/style.css", src))
	testing.expect(t, !has_css)
}

@(test)
test_walk_tsconfig_dir_symlink_parity_and_depth_cap :: proc(t: ^testing.T) {
	tmp_dir, tmp_err := os.make_directory_temp("", "mimir-prog-walk-*", context.allocator)
	testing.expect_value(t, tmp_err, nil)
	defer delete(tmp_dir, context.allocator)
	defer _ = os.remove_all(tmp_dir)

	src := fmt.tprintf("%s/src", tmp_dir)
	sub := fmt.tprintf("%s/src/sub", tmp_dir)
	testing.expect_value(t, os.make_directory_all(sub), nil)

	real_ts := fmt.tprintf("%s/real.ts", src)
	testing.expect_value(t, os.write_entire_file(real_ts, "export const ok = 1;\n"), nil)
	sub_ts := fmt.tprintf("%s/nested.ts", sub)
	testing.expect_value(t, os.write_entire_file(sub_ts, "export const nested = 2;\n"), nil)

	// Valid symlink to regular file -> MUST be discovered by both walkers.
	testing.expect_value(t, os.symlink(real_ts, fmt.tprintf("%s/link_file.ts", src)), nil)
	// Broken symlink with .ts extension -> MUST be skipped by both walkers.
	testing.expect_value(t, os.symlink(fmt.tprintf("%s/does_not_exist.ts", src), fmt.tprintf("%s/broken.ts", src)), nil)
	// Symlink to directory with .ts extension -> MUST be skipped by both walkers.
	testing.expect_value(t, os.symlink(sub, fmt.tprintf("%s/dir_link.ts", src)), nil)

	ts_arena: arena.Arena
	testing.expect_value(t, arena.init(&ts_arena), nil)
	defer arena.destroy(&ts_arena)

	tc_path := fmt.tprintf("%s/tsconfig.json", tmp_dir)
	testing.expect_value(t, os.write_entire_file(tc_path, `{"include":["src/**/*"]}`), nil)
	ts_res := tsconfig.load_tsconfig(&ts_arena, tc_path, nil)
	testing.expect(t, !ts_res.has_errors)

	hits_native, err_n := make([dynamic]string, 0, 8, context.allocator)
	testing.expect_value(t, err_n, nil)
	defer delete(hits_native)
	_walk_tsconfig_dir(&ts_arena, &ts_res.config, tmp_dir, "", nil, &hits_native, context.allocator)

	hits_portable, err_p := make([dynamic]string, 0, 8, context.allocator)
	testing.expect_value(t, err_p, nil)
	defer delete(hits_portable)
	_walk_tsconfig_dir_portable(&ts_arena, &ts_res.config, tmp_dir, "", nil, &hits_portable, context.allocator)

	// Both native Linux and portable/macOS walkers must discover the exact same 3 files:
	// real.ts, link_file.ts, sub/nested.ts (and NEVER broken.ts or dir_link.ts).
	testing.expect_value(t, len(hits_native), 3)
	testing.expect_value(t, len(hits_portable), 3)
	for h in hits_native {
		testing.expect(t, !strings.has_suffix(h, "broken.ts"), "native walker skips broken symlink")
		testing.expect(t, !strings.has_suffix(h, "dir_link.ts"), "native walker skips dir symlink")
	}
	for h in hits_portable {
		testing.expect(t, !strings.has_suffix(h, "broken.ts"), "portable walker skips broken symlink")
		testing.expect(t, !strings.has_suffix(h, "dir_link.ts"), "portable walker skips dir symlink")
	}

	// Depth cap enforcement in portable walker.
	hits_capped, err_c := make([dynamic]string, 0, 4, context.allocator)
	testing.expect_value(t, err_c, nil)
	defer delete(hits_capped)
	_walk_tsconfig_dir_portable(&ts_arena, &ts_res.config, tmp_dir, "", nil, &hits_capped, context.allocator, MAX_WALK_DEPTH)
	testing.expect_value(t, len(hits_capped), 0)
}

@(test)
test_solution_tsconfig_multi_project_discovery_and_load :: proc(t: ^testing.T) {
	tmp_dir, tmp_err := os.make_directory_temp("", "mimir-prog-sol-*", context.allocator)
	testing.expect_value(t, tmp_err, nil)
	defer delete(tmp_dir, context.allocator)
	defer _ = os.remove_all(tmp_dir)

	src_dir := fmt.tprintf("%s/src", tmp_dir)
	testing.expect_value(t, os.make_directory_all(src_dir), nil)

	root_tc := fmt.tprintf("%s/tsconfig.json", tmp_dir)
	app_tc := fmt.tprintf("%s/tsconfig.app.json", tmp_dir)
	node_tc := fmt.tprintf("%s/tsconfig.node.json", tmp_dir)

	testing.expect_value(t, os.write_entire_file(root_tc, `{
  "files": [],
  "references": [
    { "path": "./tsconfig.app.json" },
    { "path": "./tsconfig.node.json" }
  ]
}`), nil)
	testing.expect_value(t, os.write_entire_file(app_tc, `{
  "compilerOptions": { "strict": true },
  "include": ["src/**/*"]
}`), nil)
	testing.expect_value(t, os.write_entire_file(node_tc, `{
  "compilerOptions": { "strict": true },
  "include": ["vite.config.ts"]
}`), nil)
	testing.expect_value(t, os.write_entire_file(fmt.tprintf("%s/main.ts", src_dir), "export const appVal: number = 42;\n"), nil)
	testing.expect_value(t, os.write_entire_file(fmt.tprintf("%s/util.ts", src_dir), "export const utilVal: string = 'ok';\n"), nil)
	testing.expect_value(t, os.write_entire_file(fmt.tprintf("%s/vite.config.ts", tmp_dir), "export default { port: 5173 };\n"), nil)

	disc_arena: arena.Arena
	testing.expect_value(t, arena.init(&disc_arena), nil)
	defer arena.destroy(&disc_arena)

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, allocator = context.allocator), .None)
	defer diag.bag_destroy(&bag)

	projects, has_err := program_discover_tsconfig_projects(&disc_arena, root_tc, {}, &bag, context.allocator)
	testing.expect(t, !has_err)
	testing.expect_value(t, len(bag.items), 0)
	testing.expect_value(t, len(projects), 2)
	testing.expect(t, strings.has_suffix(projects[0], "tsconfig.app.json"))
	testing.expect(t, strings.has_suffix(projects[1], "tsconfig.node.json"))

	// Each referenced project loads cleanly with its own root files (total 3 user files, never 0!).
	total_roots := 0
	for sub_tc in projects {
		prog, ok := program_load_from_tsconfig(sub_tc, default_load_config(), context.allocator)
		defer program_destroy(prog)
		testing.expect(t, prog != nil && ok)
		total_roots += len(program_root_files(prog))
	}
	testing.expect_value(t, total_roots, 3)
}

@(test)
test_sveltekit_inherited_extends_and_config_dir_walk_discovery :: proc(t: ^testing.T) {
	tmp_dir, tmp_err := os.make_directory_temp("", "mimir-prog-sk-*", context.allocator)
	testing.expect_value(t, tmp_err, nil)
	defer delete(tmp_dir, context.allocator)
	defer _ = os.remove_all(tmp_dir)

	sk_dir := fmt.tprintf("%s/.svelte-kit", tmp_dir)
	src_dir := fmt.tprintf("%s/src", tmp_dir)
	nm_dir := fmt.tprintf("%s/node_modules/some-pkg", tmp_dir)
	testing.expect_value(t, os.make_directory_all(sk_dir), nil)
	testing.expect_value(t, os.make_directory_all(src_dir), nil)
	testing.expect_value(t, os.make_directory_all(nm_dir), nil)

	root_tc := fmt.tprintf("%s/tsconfig.json", tmp_dir)
	sk_tc := fmt.tprintf("%s/tsconfig.json", sk_dir)
	testing.expect_value(t, os.write_entire_file(root_tc, `{ "extends": "./.svelte-kit/tsconfig.json" }`), nil)
	testing.expect_value(t, os.write_entire_file(sk_tc, `{
  "compilerOptions": { "strict": true },
  "include": ["ambient.d.ts", "../src/**/*.ts", "../src/**/*.svelte"],
  "exclude": ["../node_modules/**", "../src/service-worker.ts"]
}`), nil)
	testing.expect_value(t, os.write_entire_file(fmt.tprintf("%s/ambient.d.ts", sk_dir), "declare const __SK__: boolean;\n"), nil)
	testing.expect_value(t, os.write_entire_file(fmt.tprintf("%s/App.svelte", src_dir), "<script lang=\"ts\">export const n = 1;</script>\n"), nil)
	testing.expect_value(t, os.write_entire_file(fmt.tprintf("%s/main.ts", src_dir), "export const x = 1;\n"), nil)
	testing.expect_value(t, os.write_entire_file(fmt.tprintf("%s/service-worker.ts", src_dir), "export const sw = 1;\n"), nil)
	testing.expect_value(t, os.write_entire_file(fmt.tprintf("%s/index.ts", nm_dir), "export const nm = 1;\n"), nil)

	ts_arena: arena.Arena
	testing.expect_value(t, arena.init(&ts_arena), nil)
	defer arena.destroy(&ts_arena)

	ts_res := tsconfig.load_tsconfig(&ts_arena, root_tc, nil)
	testing.expect(t, !ts_res.has_errors)

	extra_exts := [1]string{".svelte"}

	hits_native, err_n := make([dynamic]string, 0, 8, context.allocator)
	testing.expect_value(t, err_n, nil)
	defer delete(hits_native)
	_walk_tsconfig_dir(&ts_arena, &ts_res.config, tmp_dir, "", extra_exts[:], &hits_native, context.allocator)

	hits_portable, err_p := make([dynamic]string, 0, 8, context.allocator)
	testing.expect_value(t, err_p, nil)
	defer delete(hits_portable)
	_walk_tsconfig_dir_portable(&ts_arena, &ts_res.config, tmp_dir, "", extra_exts[:], &hits_portable, context.allocator)

	// Must discover ambient.d.ts, App.svelte, main.ts (exact 3) and exclude node_modules + service-worker.ts!
	testing.expect_value(t, len(hits_native), 3)
	testing.expect_value(t, len(hits_portable), 3)
	for h in hits_native {
		testing.expect(t, !strings.contains(h, "node_modules"))
		testing.expect(t, !strings.has_suffix(h, "service-worker.ts"))
	}
	for h in hits_portable {
		testing.expect(t, !strings.contains(h, "node_modules"))
		testing.expect(t, !strings.has_suffix(h, "service-worker.ts"))
	}

	// Also verify `${configDir}/src/**/*` + `${configDir}/dist` end-to-end via `program_load_from_tsconfig`.
	cd_dir, cd_err := os.make_directory_temp("", "mimir-prog-cfgdir-*", context.allocator)
	testing.expect_value(t, cd_err, nil)
	defer delete(cd_dir, context.allocator)
	defer _ = os.remove_all(cd_dir)

	testing.expect_value(t, os.make_directory_all(fmt.tprintf("%s/src", cd_dir)), nil)
	testing.expect_value(t, os.make_directory_all(fmt.tprintf("%s/dist", cd_dir)), nil)
	cd_tc := fmt.tprintf("%s/tsconfig.json", cd_dir)
	testing.expect_value(t, os.write_entire_file(cd_tc, `{
  "include": ["${configDir}/src/**/*"],
  "exclude": ["${configDir}/dist"]
}`), nil)
	testing.expect_value(t, os.write_entire_file(fmt.tprintf("%s/src/app.ts", cd_dir), "export const ok = 1;\n"), nil)
	testing.expect_value(t, os.write_entire_file(fmt.tprintf("%s/dist/app.ts", cd_dir), "export const ignored = 2;\n"), nil)

	prog, ok := program_load_from_tsconfig(cd_tc, default_load_config(), context.allocator)
	defer program_destroy(prog)
	testing.expect(t, prog != nil && ok)
	testing.expect_value(t, len(program_root_files(prog)), 1)
}

@(test)
test_ts_import_type_discovery_and_missing_module :: proc(t: ^testing.T) {
	// 1. Discovers module referenced ONLY via `import("./user").User` and wires module edge.
	{
		files := []Memory_File{
			{
				path    = "/proj/main.ts",
				content = `
					type U = import("./user").User;
					type V = typeof import("./user").VERSION;
					export const x: U | null = null;
					export const v: V | null = null;
				`,
			},
			{
				path    = "/proj/user.ts",
				content = `
					export interface User { id: number; name: string; }
					export const VERSION = "1.2.3";
				`,
			},
		}
		prog, ok := program_load_memory(files, []string{"/proj/main.ts"}, default_load_config(), context.allocator)
		defer program_destroy(prog)
		testing.expect(t, prog != nil && ok)
		main_meta, has_main := program_file_by_path(prog, "/proj/main.ts")
		user_meta, has_user := program_file_by_path(prog, "/proj/user.ts")
		testing.expect(t, has_main && has_user)
		edge_fid, has_edge := binder.program_binder_get_module_edge(&prog.pb, main_meta.file_id, "./user")
		testing.expect(t, has_edge)
		testing.expect_value(t, edge_fid, user_meta.file_id)
	}

	// 2. Missing `import("./missing").Foo` emits unresolved module diagnostic.
	{
		files := []Memory_File{
			{
				path    = "/proj/main.ts",
				content = `type M = import("./missing").Foo; export const m: M | null = null;`,
			},
		}
		prog, ok := program_load_memory(files, []string{"/proj/main.ts"}, default_load_config(), context.allocator)
		defer program_destroy(prog)
		testing.expect(t, prog != nil && !ok)
		found_unres := false
		for d in prog.diags.items {
			if d.code == diag.DIAG_T_CANNOT_FIND_MODULE {
				found_unres = true
				break
			}
		}
		testing.expect(t, found_unres, "missing import() type target must emit module-not-found diagnostic")
	}
}

@(test)
test_scoped_program_discovers_project_ambient_dts :: proc(t: ^testing.T) {
	// 1. On-disk tsconfig workspace: checking ONLY `src/foo.ts` with ambient `.d.ts` discovery
	//    resolves `declare global`, exact `declare module`, and wildcard `declare module "*.svg"`
	//    with zero T3102 errors while keeping `root_file_ids` scoped to `src/foo.ts`.
	tmp_dir, mk_err := os.make_directory_temp("", "mimir-prog-ambient-*", context.allocator)
	testing.expect_value(t, mk_err, nil)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, context.allocator)
	}

	src_dir := fmt.tprintf("%s/src", tmp_dir)
	nm_dir := fmt.tprintf("%s/node_modules/fake-pkg", tmp_dir)
	testing.expect_value(t, os.make_directory_all(src_dir), nil)
	testing.expect_value(t, os.make_directory_all(nm_dir), nil)

	tc_path := fmt.tprintf("%s/tsconfig.json", tmp_dir)
	env_dts := fmt.tprintf("%s/env.d.ts", src_dir)
	global_dts := fmt.tprintf("%s/global.d.ts", src_dir)
	extra_dmts := fmt.tprintf("%s/extra.d.mts", src_dir)
	nm_dts := fmt.tprintf("%s/index.d.ts", nm_dir)
	foo_ts := fmt.tprintf("%s/foo.ts", src_dir)

	testing.expect_value(t, os.write_entire_file(tc_path, `{
  "compilerOptions": { "strict": true },
  "include": ["src"]
}`), nil)
	testing.expect_value(t, os.write_entire_file(env_dts, `
export {};
declare global {
	interface GlobalAppConfig {
		readonly env: "dev" | "prod";
	}
}
declare module "virtual:routes" {
	export const routes: readonly string[];
}
declare module "*.svg" {
	const src: string;
	export default src;
}
`), nil)
	testing.expect_value(t, os.write_entire_file(global_dts, `
declare const __SCRIPT_GLOBAL__: string;
`), nil)
	testing.expect_value(t, os.write_entire_file(extra_dmts, `
export {};
declare global {
	const __EXTRA_FLAG__: boolean;
}
`), nil)
	testing.expect_value(t, os.write_entire_file(nm_dts, `
declare const __SHOULD_NOT_BE_AUTO_INCLUDED__: string;
`), nil)
	testing.expect_value(t, os.write_entire_file(foo_ts, `
import { routes } from "virtual:routes";
import logo from "./logo.svg";
export function init(cfg: GlobalAppConfig): string {
	return cfg.env + routes[0] + logo + __SCRIPT_GLOBAL__ + String(__EXTRA_FLAG__);
}
`), nil)

	// Verify `program_discover_ambient_dts_from_tsconfig` finds `src/env.d.ts`, `src/global.d.ts`,
	// and `src/extra.d.mts` while excluding `node_modules/fake-pkg/index.d.ts`.
	ts_arena: arena.Arena
	testing.expect_value(t, arena.init(&ts_arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 128 * 1024,
	}), nil)
	defer arena.destroy(&ts_arena)

	ambients := program_discover_ambient_dts_from_tsconfig(&ts_arena, tc_path, {}, context.allocator)
	testing.expect_value(t, len(ambients), 3)

	cfg := default_load_config()
	cfg.base_dir = tmp_dir
	cfg.extra_ambient_paths = ambients

	prog, ok := program_load_files([]string{foo_ts}, cfg, context.allocator)
	defer program_destroy(prog)
	testing.expect(t, prog != nil && ok, "scoped single-file load with discovered ambient .d.ts must succeed with 0 errors")
	testing.expect_value(t, len(prog.diags.items), 0)
	testing.expect_value(t, len(program_root_files(prog)), 1)

	_, has_global := lookup_global(prog, "GlobalAppConfig")
	testing.expect(t, has_global, "declare global type from env.d.ts must be linked into globals")
	_, has_script_global := lookup_global(prog, "__SCRIPT_GLOBAL__")
	testing.expect(t, has_script_global, "script-mode ambient global from global.d.ts must be linked into globals")
	_, has_extra := lookup_global(prog, "__EXTRA_FLAG__")
	testing.expect(t, has_extra, "declare global from .d.mts must be linked into globals")
	_, has_nm := lookup_global(prog, "__SHOULD_NOT_BE_AUTO_INCLUDED__")
	testing.expect(t, !has_nm, "node_modules .d.ts must NOT be auto-discovered as project ambient")

	// Also verify `discover_ambient_dts = true` works without a tsconfig on disk.
	cfg_auto := default_load_config()
	cfg_auto.base_dir = tmp_dir
	cfg_auto.discover_ambient_dts = true

	prog2, ok2 := program_load_files([]string{foo_ts}, cfg_auto, context.allocator)
	defer program_destroy(prog2)
	testing.expect(t, prog2 != nil && ok2, "discover_ambient_dts=true on disk must resolve env.d.ts with 0 errors")
	testing.expect_value(t, len(prog2.diags.items), 0)

	// 2. In-memory VFS: `discover_ambient_dts = true` loads `src/env.d.ts` when only `src/foo.ts` is root.
	{
		mem_files := []Memory_File{
			{
				path    = "/ws/src/env.d.ts",
				content = `
					export {};
					declare global { type WorkspaceId = string; }
					declare module "virtual:meta" { export const version: string; }
				`,
			},
			{
				path    = "/ws/src/foo.ts",
				content = `
					import { version } from "virtual:meta";
					export const id: WorkspaceId = version;
				`,
			},
		}
		mcfg := default_load_config()
		mcfg.base_dir = "/ws"
		mcfg.discover_ambient_dts = true
		mp, mok := program_load_memory(mem_files, []string{"/ws/src/foo.ts"}, mcfg, context.allocator)
		defer program_destroy(mp)
		testing.expect(t, mp != nil && mok, "in-memory scoped load with discover_ambient_dts must resolve env.d.ts cleanly")
		testing.expect_value(t, len(mp.diags.items), 0)
		testing.expect_value(t, len(program_root_files(mp)), 1)
	}
}

@(test)
test_ambient_declare_module_reexport_loads_physical_targets :: proc(t: ^testing.T) {
	// 1. `declare module "facade-pkg" { export * from "./impl"; }` and
	//    `declare module "astro:middleware" { export * from "./virtual"; }`
	//    both enqueue their physical targets in Phase A and materialize exports during linking.
	mem_files := []Memory_File{
		{
			path    = "/ws/impl.d.ts",
			content = `
				export interface ImplConfig { retries: number; }
				export function runFacade(cfg: ImplConfig): number;
			`,
		},
		{
			path    = "/ws/virtual.d.ts",
			content = `
				export function defineMiddleware(fn: (ctx: unknown, next: () => Promise<Response>) => unknown): unknown;
				export function sequence(...handlers: unknown[]): unknown;
			`,
		},
		{
			path    = "/ws/env.d.ts",
			content = `
				declare module "facade-pkg" {
					export * from "./impl";
				}
				declare module "astro:middleware" {
					export * from "./virtual";
				}
			`,
		},
		{
			path    = "/ws/index.ts",
			content = `
				import { runFacade, type ImplConfig } from "facade-pkg";
				import { defineMiddleware, sequence } from "astro:middleware";
				export const cfg: ImplConfig = { retries: 2 };
				export const out = runFacade(cfg);
				export const mw = sequence(defineMiddleware((c, n) => n()));
			`,
		},
	}

	cfg := default_load_config()
	cfg.options.no_lib = true
	p, ok := program_load_memory(mem_files, []string{"/ws/env.d.ts", "/ws/index.ts"}, cfg, context.allocator)
	defer program_destroy(p)
	testing.expect(t, p != nil && ok, "program load with ambient export* to physical targets must succeed")
	testing.expect_value(t, len(p.diags.items), 0)

	// Both physical targets were discovered & loaded even though neither was listed in roots.
	_, has_impl := program_file_by_path(p, "/ws/impl.d.ts")
	_, has_virtual := program_file_by_path(p, "/ws/virtual.d.ts")
	testing.expect(t, has_impl, "./impl.d.ts must be enqueued from declare module facade-pkg")
	testing.expect(t, has_virtual, "./virtual.d.ts must be enqueued from declare module astro:middleware")

	// Exports are materialized directly onto both ambient module symbols.
	facade_sym := binder.get_ambient_module(&p.pb, "facade-pkg")
	astro_sym := binder.get_ambient_module(&p.pb, "astro:middleware")
	testing.expect(t, facade_sym != binder.SYMBOL_ID_NONE)
	testing.expect(t, astro_sym != binder.SYMBOL_ID_NONE)

	rf_atom, has_rf_atom := str.interner_lookup(&p.pb.interner, "runFacade")
	dm_atom, has_dm_atom := str.interner_lookup(&p.pb.interner, "defineMiddleware")
	testing.expect(t, has_rf_atom && has_dm_atom)

	fmod := binder.get_symbol(&p.pb, facade_sym)
	amod := binder.get_symbol(&p.pb, astro_sym)
	_, got_rf := binder.symbol_table_pool_get(&p.pb.tables, fmod.exports, rf_atom)
	_, got_dm := binder.symbol_table_pool_get(&p.pb.tables, amod.exports, dm_atom)
	testing.expect(t, got_rf, "facade-pkg.exports contains runFacade")
	testing.expect(t, got_dm, "astro:middleware.exports contains defineMiddleware")
}

@(test)
test_program_preserves_check_js_option :: proc(t: ^testing.T) {
	// 1. Direct `Load_Config` with only `check_js = true` must NOT be treated as zero options.
	{
		mem_files := []Memory_File{
			{path = "/jsapp/math.js", content = "export function add(a, b) { return a + b; }\n"},
		}
		cfg := Load_Config{
			use_builtin_prelude          = false,
			emit_unresolved_module_diags = true,
		}
		cfg.options.check_js = true
		p, ok := program_load_memory(mem_files, []string{"/jsapp/math.js"}, cfg, context.allocator)
		defer program_destroy(p)
		testing.expect(t, p != nil && ok)
		testing.expect(t, p.options.check_js, "check_js must survive _options_is_zero check")
	}

	// 2. Loading from tsconfig with `"checkJs": true` discovers `.js` files and preserves `check_js` + `allow_js`.
	{
		tmp_dir, mk_err := os.make_directory_temp("", "mimir-prog-checkjs-*", context.allocator)
		testing.expect_value(t, mk_err, nil)
		defer {
			_ = os.remove_all(tmp_dir)
			delete(tmp_dir, context.allocator)
		}

		tc_path := fmt.tprintf("%s/tsconfig.json", tmp_dir)
		js_path := fmt.tprintf("%s/math.js", tmp_dir)
		testing.expect_value(t, os.write_entire_file(tc_path, `{
  "compilerOptions": { "checkJs": true, "noLib": true }
}`), nil)
		testing.expect_value(t, os.write_entire_file(js_path, "export const x = 1;\n"), nil)

		cfg := default_load_config()
		p, ok := program_load_from_tsconfig(tc_path, cfg, context.allocator)
		defer program_destroy(p)
		testing.expect(t, p != nil && ok)
		testing.expect(t, p.options.check_js, "tsconfig checkJs:true propagates to program.options.check_js")
		testing.expect(t, p.options.allow_js, "tsconfig checkJs:true implies allow_js")
		_, has_js := program_file_by_path(p, js_path)
		testing.expect(t, has_js, "tsconfig checkJs:true discovers .js files")
	}
}

@(test)
test_jsx_import_source_resolves_relative_to_tsconfig_dir :: proc(t: ^testing.T) {
	// 1. Relative `jsxImportSource` in tsconfig.json (`"./src/jsx"`) resolves relative to
	//    tsconfig.json directory even when the TSX file is nested deep in `src/sub/deep/page.tsx`.
	{
		tmp_dir, mk_err := os.make_directory_temp("", "mimir-prog-jsx-src-*", context.allocator)
		testing.expect_value(t, mk_err, nil)
		defer {
			_ = os.remove_all(tmp_dir)
			delete(tmp_dir, context.allocator)
		}

		jsx_dir := fmt.tprintf("%s/src/jsx", tmp_dir)
		deep_dir := fmt.tprintf("%s/src/sub/deep", tmp_dir)
		testing.expect_value(t, os.make_directory_all(jsx_dir), nil)
		testing.expect_value(t, os.make_directory_all(deep_dir), nil)

		rt_path := fmt.tprintf("%s/jsx-runtime.ts", jsx_dir)
		page_path := fmt.tprintf("%s/page.tsx", deep_dir)
		pragma_path := fmt.tprintf("%s/local.tsx", jsx_dir)
		tc_path := fmt.tprintf("%s/tsconfig.json", tmp_dir)

		testing.expect_value(t, os.write_entire_file(rt_path, `
export namespace JSX {
	export interface Element { __tag: string }
	export interface IntrinsicElements { card: { title: string } }
}
`), nil)
		testing.expect_value(t, os.write_entire_file(page_path, `export const view = <card title="hi" />;`), nil)
		testing.expect_value(t, os.write_entire_file(pragma_path, `/** @jsxImportSource ./ */
export const local = <card title="ok" />;`), nil)
		testing.expect_value(t, os.write_entire_file(tc_path, `{
  "compilerOptions": {
    "strict": true,
    "noLib": true,
    "moduleResolution": "bundler",
    "jsx": "react-jsx",
    "jsxImportSource": "./src/jsx"
  },
  "include": ["src/**/*"]
}`), nil)

		p, ok := program_load_from_tsconfig(tc_path, default_load_config(), context.allocator)
		defer program_destroy(p)
		testing.expect(t, p != nil && ok, "relative jsxImportSource from tsconfig dir should load cleanly")

		rt_meta, has_rt := program_file_by_path(p, rt_path)
		page_meta, has_page := program_file_by_path(p, page_path)
		pragma_meta, has_pragma := program_file_by_path(p, pragma_path)
		testing.expect(t, has_rt && rt_meta != nil, "src/jsx/jsx-runtime.ts must be loaded")
		testing.expect(t, has_page && page_meta != nil, "nested page.tsx must be loaded")
		testing.expect(t, has_pragma && pragma_meta != nil, "local.tsx with @jsxImportSource ./ must be loaded")
		if has_rt && has_page {
			testing.expect_value(t, page_meta.jsx_runtime_file_id, rt_meta.file_id)
		}
		if has_rt && has_pragma {
			testing.expect_value(t, pragma_meta.jsx_runtime_file_id, rt_meta.file_id)
			testing.expect_value(t, pragma_meta.jsx_runtime_spec, "./jsx-runtime")
		}
	}

	// 2. Package `jsxImportSource` (`"hono/jsx"`) resolved relative to tsconfig dir via package.json self-reference
	//    even when TSX file lives outside `tsconfig.json`'s subtree (or in nested subdir).
	{
		mem_files := [?]Memory_File{
			{
				path    = "/repo/package.json",
				content = `{
  "name": "hono",
  "exports": {
    "./jsx/jsx-runtime": {
      "types": "./src/jsx/jsx-runtime.ts"
    }
  }
}`,
			},
			{
				path    = "/repo/src/jsx/jsx-runtime.ts",
				content = `export namespace JSX { export interface Element {} export interface IntrinsicElements { box: { label: string } } }`,
			},
			{
				path    = "/repo/src/features/nav/App.tsx",
				content = `export const el = <box label="nav" />;`,
			},
		}
		cfg := default_load_config()
		cfg.base_dir = "/repo"
		cfg.options.no_lib = true
		cfg.options.jsx = .React_JSX
		cfg.options.jsx_import_source = "hono/jsx"
		cfg.options.present += {.Jsx, .Jsx_Import_Source}

		p, ok := program_load_memory(mem_files[:], []string{"/repo/src/features/nav/App.tsx"}, cfg, context.allocator)
		defer program_destroy(p)
		testing.expect(t, p != nil && ok, "hono/jsx package self-reference jsxImportSource should resolve cleanly")
		rt_meta, has_rt := program_file_by_path(p, "/repo/src/jsx/jsx-runtime.ts")
		app_meta, has_app := program_file_by_path(p, "/repo/src/features/nav/App.tsx")
		testing.expect(t, has_rt && has_app)
		if has_rt && has_app {
			testing.expect_value(t, app_meta.jsx_runtime_file_id, rt_meta.file_id)
		}
	}
}

@(test)
test_program_parse_arenas_trimmed_after_parallel_wave :: proc(t: ^testing.T) {
	// 36 small files triggers use_huge_pages (>= 32) and parallel wave parsing (>= 16).
	files: [36]Memory_File
	roots: [36]string
	path_bufs: [36]string
	for i in 0 ..< 36 {
		path_bufs[i] = fmt.aprintf("/wave/f%02d.ts", i, allocator = context.allocator)
		files[i] = Memory_File{
			path    = path_bufs[i],
			content = "export const v: number = 1;\n",
		}
		roots[i] = path_bufs[i]
	}
	defer for s in path_bufs {
		delete(s, context.allocator)
	}

	cfg := default_load_config()
	cfg.options.no_lib = true
	p, ok := program_load_memory(files[:], roots[:], cfg, context.allocator)
	defer program_destroy(p)
	testing.expect(t, p != nil && ok)
	testing.expect(t, len(p.parse_arenas) >= 2, "36 files should spawn parallel parse workers")
	for &pa in p.parse_arenas {
		if blk := pa.curr_block; blk != nil {
			// After arena.trim(&pa), committed tail must be tightly bounded near live_used (well under 256 KiB).
			live := uint(pa.cur - uintptr(blk.base))
			testing.expectf(
				t,
				blk.committed <= live + 2 * uint(mem.PAGE_SIZE),
				"parse_arena should be trimmed near live_used: committed=%d live=%d",
				blk.committed,
				live,
			)
		}
	}
}

@(test)
test_json_import_attributes_and_esm_format_metadata :: proc(t: ^testing.T) {
	// 1. `with { type: "json" }` and `typeof import("./a.json", { with: { type: "json" } })`
	//    resolve `.json` even when `resolveJsonModule` is false.
	{
		mem_files := [?]Memory_File{
			{path = "/j/package.json", content = `{"name": "j", "type": "module"}`},
			{path = "/j/a.json", content = `{"key": "value"}`},
			{path = "/j/b.mts", content = `
import a from "./a.json" with { type: "json" };
export type T = typeof import("./a.json", { with: { type: "json" } });
export const x = a;
`},
			{path = "/j/c.cts", content = `export const y = 1;`},
			{path = "/j/d.ts", content = `export const z = 2;`},
		}
		cfg := default_load_config()
		cfg.base_dir = "/j"
		cfg.options.no_lib = true
		cfg.options.module = .NodeNext
		cfg.options.module_resolution = .NodeNext
		cfg.options.resolve_json_module = false
		cfg.options.present += {.No_Lib, .Module, .Module_Resolution, .Resolve_Json_Module}

		p, ok := program_load_memory(
			mem_files[:],
			[]string{"/j/b.mts", "/j/c.cts", "/j/d.ts"},
			cfg,
			context.allocator,
		)
		defer program_destroy(p)
		testing.expect(t, p != nil && ok, "JSON import with `with { type: \"json\" }` must load without errors")

		_, has_json := program_file_by_path(p, "/j/a.json")
		testing.expect(t, has_json, "a.json must be resolved and loaded")

		b_meta, has_b := program_file_by_path(p, "/j/b.mts")
		c_meta, has_c := program_file_by_path(p, "/j/c.cts")
		d_meta, has_d := program_file_by_path(p, "/j/d.ts")
		testing.expect(t, has_b && has_c && has_d)
		if has_b {
			testing.expect(t, program_file_is_esm_format(p, b_meta.file_id))
		}
		if has_c {
			testing.expect(t, !program_file_is_esm_format(p, c_meta.file_id))
		}
		if has_d {
			testing.expect(t, program_file_is_esm_format(p, d_meta.file_id))
		}
	}

	// 2. Without `with { type: "json" }` and with `resolveJsonModule = false`, `.json` stays unresolved.
	{
		mem_files := [?]Memory_File{
			{path = "/j2/a.json", content = `{"key": "value"}`},
			{path = "/j2/b.mts", content = `import a from "./a.json"; export const x = a;`},
		}
		cfg := default_load_config()
		cfg.base_dir = "/j2"
		cfg.options.no_lib = true
		cfg.options.module = .NodeNext
		cfg.options.module_resolution = .NodeNext
		cfg.options.resolve_json_module = false
		cfg.options.present += {.No_Lib, .Module, .Module_Resolution, .Resolve_Json_Module}

		p, ok := program_load_memory(mem_files[:], []string{"/j2/b.mts"}, cfg, context.allocator)
		defer program_destroy(p)
		testing.expect(t, p != nil && !ok, "plain JSON import without resolveJsonModule or attributes must fail")
	}

	// 3. CommonJS module option marks `.ts` files as CJS while keeping `.mts` as ESM.
	{
		mem_files := [?]Memory_File{
			{path = "/cjs/index.ts", content = `export const x = 1;`},
			{path = "/cjs/esm.mts", content = `export const y = 2;`},
		}
		cfg := default_load_config()
		cfg.base_dir = "/cjs"
		cfg.options.no_lib = true
		cfg.options.module = .CommonJS
		cfg.options.present += {.No_Lib, .Module}

		p, ok := program_load_memory(mem_files[:], []string{"/cjs/index.ts", "/cjs/esm.mts"}, cfg, context.allocator)
		defer program_destroy(p)
		testing.expect(t, p != nil && ok)
		ts_meta, has_ts := program_file_by_path(p, "/cjs/index.ts")
		mts_meta, has_mts := program_file_by_path(p, "/cjs/esm.mts")
		testing.expect(t, has_ts && has_mts)
		if has_ts {
			testing.expect(t, !program_file_is_esm_format(p, ts_meta.file_id))
		}
		if has_mts {
			testing.expect(t, program_file_is_esm_format(p, mts_meta.file_id))
		}
	}
}

@(private = "file")
_has_prog_diag_code :: proc(bag: ^diag.Diag_Bag, code: diag.Diag_Code) -> bool {
	for d in bag.items {
		if d.code == code {
			return true
		}
	}
	return false
}

@(test)
test_wave2_always_strict_wiring :: proc(t: ^testing.T) {
	// always_strict = true rejects `var arguments;` in a script file.
	{
		files := [?]Memory_File{{path = "/strict/a.ts", content = `var arguments;`}}
		cfg := default_load_config()
		cfg.base_dir = "/strict"
		cfg.options.no_lib = true
		cfg.options.always_strict = true
		cfg.options.present += {.No_Lib, .Always_Strict}

		p, ok := program_load_memory(files[:], []string{"/strict/a.ts"}, cfg, context.allocator)
		defer program_destroy(p)
		testing.expect(t, p != nil && !ok, "always_strict must report strict mode binding error in script")
		testing.expect(t, _has_prog_diag_code(&p.diags, diag.DIAG_S_STRICT_MODE_ASSIGN))
	}

	// always_strict = false allows `var arguments;` in a non-module script file.
	{
		files := [?]Memory_File{{path = "/sloppy/a.ts", content = `var arguments;`}}
		cfg := default_load_config()
		cfg.base_dir = "/sloppy"
		cfg.options.no_lib = true
		cfg.options.strict = false
		cfg.options.always_strict = false
		cfg.options.present += {.No_Lib, .Strict, .Always_Strict}

		p, ok := program_load_memory(files[:], []string{"/sloppy/a.ts"}, cfg, context.allocator)
		defer program_destroy(p)
		testing.expect(t, p != nil && ok, "non-strict script must allow var arguments")
	}
}

@(test)
test_wave2_import_conflict_and_export_star_assignment :: proc(t: ^testing.T) {
	// TS2440: Import of const enum conflicts with local namespace declaration.
	{
		files := [?]Memory_File{
			{path = "/m/enum.ts", content = `export const enum Enum { One = 1 }`},
			{path = "/m/merge.ts", content = `import { Enum } from "./enum"; namespace Enum { export type Foo = number; } export { Enum };`},
		}
		cfg := default_load_config()
		cfg.base_dir = "/m"
		cfg.options.no_lib = true
		cfg.options.present += {.No_Lib}

		p, ok := program_load_memory(files[:], []string{"/m/merge.ts"}, cfg, context.allocator)
		defer program_destroy(p)
		testing.expect(t, p != nil && !ok, "import of const enum merging with local namespace must emit TS2440")
		testing.expect(t, _has_prog_diag_code(&p.diags, diag.DIAG_T_DUPLICATE_IDENTIFIER))
	}

	// TS2498: `export * as ns` targeting a module using `export =`.
	{
		files := [?]Memory_File{
			{path = "/ea/a.ts", content = `export = {};`},
			{path = "/ea/b.ts", content = `export * as ns from "./a";`},
		}
		cfg := default_load_config()
		cfg.base_dir = "/ea"
		cfg.options.no_lib = true
		cfg.options.present += {.No_Lib}

		p, ok := program_load_memory(files[:], []string{"/ea/b.ts"}, cfg, context.allocator)
		defer program_destroy(p)
		testing.expect(t, p != nil && !ok, "export * as ns from export= module must emit TS2498")
		testing.expect(t, _has_prog_diag_code(&p.diags, diag.DIAG_T_INVALID_IMPORT_EXPORT))
	}
}

@(test)
test_wave2_type_only_merge_local_value_fixup :: proc(t: ^testing.T) {
	files := [?]Memory_File{
		{path = "/tm/a.ts", content = `interface A {} export type { A };`},
		{path = "/tm/b.ts", content = `import { A } from "./a"; const A = 0; export { A };`},
		{path = "/tm/c.ts", content = `import { A } from "./b"; void A;`},
	}
	cfg := default_load_config()
	cfg.base_dir = "/tm"
	cfg.options.no_lib = true
	cfg.options.present += {.No_Lib}

	p, ok := program_load_memory(files[:], []string{"/tm/c.ts"}, cfg, context.allocator)
	defer program_destroy(p)
	testing.expect(t, p != nil && ok, "typeOnlyMerge1 files must load cleanly")

	c_meta, has_c := program_file_by_path(p, "/tm/c.ts")
	testing.expect(t, has_c)
	a_atom, has_atom := str.interner_lookup(&p.pb.interner, "A")
	testing.expect(t, has_atom)
	c_sym_id := binder.resolve_name(&p.pb, c_meta.file_id, c_meta.prog.id, a_atom, binder.SYMBOL_ALL_MASK)
	c_sym := binder.get_symbol(&p.pb, c_sym_id)
	testing.expect(t, c_sym != nil && !binder.symbol_is_type_only_alias(c_sym), "c.ts import of merged value A must NOT be type-only")
	target_id, res_ok := binder.resolve_alias(&p.pb, c_sym_id, false)
	target := binder.get_symbol(&p.pb, target_id)
	testing.expect(t, res_ok && target != nil && (target.flags & binder.SYMBOL_VALUE_MASK) != {}, "resolved target must have value meaning")
	testing.expect(t, target != nil && (.Interface in target.flags), "resolved target must retain imported interface meaning")
}

@(test)
test_wave2_missing_global_types :: proc(t: ^testing.T) {
	// 1. noLib + lib_dir with missing core globals -> TS2318.
	{
		files := [?]Memory_File{
			{path = "/nl/app.ts", content = `declare function foo(): void;`},
			{path = "/libs/lib.es5.d.ts", content = `interface Array<T> {}`},
		}
		cfg := default_load_config()
		cfg.base_dir = "/nl"
		cfg.lib_dir = "/libs"
		cfg.options.no_lib = true
		cfg.options.present += {.No_Lib}

		p, ok := program_load_memory(files[:], []string{"/nl/app.ts"}, cfg, context.allocator)
		defer program_destroy(p)
		testing.expect(t, p != nil && !ok, "noLib with lib_dir missing Array must emit TS2318")
		testing.expect(t, _has_prog_diag_code(&p.diags, diag.DIAG_T_CANNOT_FIND_NAME))
	}

	// 2. Untyped generator missing IterableIterator when lib_dir only provides es5.
	{
		files := [?]Memory_File{
			{path = "/fg/app.ts", content = `function* g() { yield 1; }`},
			{path = "/libs/lib.es5.d.ts", content = `interface Array<T> {} interface Object {}`},
		}
		cfg := default_load_config()
		cfg.base_dir = "/fg"
		cfg.lib_dir = "/libs"
		cfg.options.lib = []string{"es5"}
		cfg.options.present += {.Lib}

		p, ok := program_load_memory(files[:], []string{"/fg/app.ts"}, cfg, context.allocator)
		defer program_destroy(p)
		testing.expect(t, p != nil && !ok, "generator on es5 lib must report missing IterableIterator")
		found_iter := false
		for d in p.diags.items {
			if d.tag == "cannot_find_global_type" && d.found == "IterableIterator" {
				found_iter = true
			}
		}
		testing.expect(t, found_iter, "expected missing IterableIterator global type")
	}

	// 3. `using` declaration missing Disposable when lib_dir only provides es5.
	{
		files := [?]Memory_File{
			{path = "/ud/app.ts", content = `{ using x = null; void x; }`},
			{path = "/libs/lib.es5.d.ts", content = `interface Array<T> {} interface Object {}`},
		}
		cfg := default_load_config()
		cfg.base_dir = "/ud"
		cfg.lib_dir = "/libs"
		cfg.options.lib = []string{"es5"}
		cfg.options.present += {.Lib}

		p, ok := program_load_memory(files[:], []string{"/ud/app.ts"}, cfg, context.allocator)
		defer program_destroy(p)
		testing.expect(t, p != nil && !ok, "using on es5 lib must report missing Disposable")
		found_disp := false
		for d in p.diags.items {
			if d.tag == "cannot_find_global_type" && d.found == "Disposable" {
				found_disp = true
			}
		}
		testing.expect(t, found_disp, "expected missing Disposable global type")
	}
}

@(test)
test_allow_arbitrary_extensions_ts6263 :: proc(t: ^testing.T) {
	// 1. resolve_options_from_tsconfig propagates allow_arbitrary_extensions.
	{
		opts := tsconfig.default_compiler_options()
		opts.allow_arbitrary_extensions = true
		opts.present += {.Allow_Arbitrary_Extensions}
		ro := resolve_options_from_tsconfig(&opts, "/arb", nil, context.allocator)
		defer {
			for tr in ro.type_roots {
				delete(tr, context.allocator)
			}
			delete(ro.type_roots, context.allocator)
		}
		testing.expect(t, ro.allow_arbitrary_extensions)
	}

	// 2. Importing `./component.html` resolved to `component.d.html.ts` fails when allowArbitraryExtensions=false.
	html_files := [?]Memory_File{
		{path = "/arb/component.d.html.ts", content = `export const title: string;`},
		{path = "/arb/file.ts", content = `import { title } from "./component.html"; void title;`},
		{path = "/arb/ambient.d.ts", content = `import { title } from "./component.html"; export type T = typeof title;`},
	}
	{
		cfg := default_load_config()
		cfg.base_dir = "/arb"
		cfg.options.no_lib = true
		cfg.options.present += {.No_Lib}

		p, ok := program_load_memory(html_files[:], []string{"/arb/file.ts"}, cfg, context.allocator)
		defer program_destroy(p)
		testing.expect(t, p != nil && !ok, "arbitrary extension import without flag must emit TS6263")
		found := false
		for d in p.diags.items {
			if d.tag == "program.allow_arbitrary_extensions_required" {
				found = true
			}
		}
		testing.expect(t, found, "expected program.allow_arbitrary_extensions_required diagnostic")
	}

	// 3. Succeeds when allowArbitraryExtensions=true.
	{
		cfg := default_load_config()
		cfg.base_dir = "/arb"
		cfg.options.no_lib = true
		cfg.options.allow_arbitrary_extensions = true
		cfg.options.present += {.No_Lib, .Allow_Arbitrary_Extensions}

		p, ok := program_load_memory(html_files[:], []string{"/arb/file.ts"}, cfg, context.allocator)
		defer program_destroy(p)
		testing.expect(t, p != nil && ok, "arbitrary extension import with allowArbitraryExtensions=true must pass")
	}

	// 4. Declaration files (`.d.ts`) may import `*.d.<ext>.ts` without `--allowArbitraryExtensions`.
	{
		cfg := default_load_config()
		cfg.base_dir = "/arb"
		cfg.options.no_lib = true
		cfg.options.present += {.No_Lib}

		p, ok := program_load_memory(html_files[:], []string{"/arb/ambient.d.ts"}, cfg, context.allocator)
		defer program_destroy(p)
		testing.expect(t, p != nil && ok, "declaration files importing *.d.<ext>.ts must not emit TS6263")
	}

	// 5. Importing `./data.json` resolved to `data.d.json.ts` fails when allowArbitraryExtensions=false.
	json_files := [?]Memory_File{
		{path = "/arb/data.json", content = `{}`},
		{path = "/arb/data.d.json.ts", content = `declare var val: string; export default val;`},
		{path = "/arb/main.ts", content = `import data from "./data.json"; void data;`},
	}
	{
		cfg := default_load_config()
		cfg.base_dir = "/arb"
		cfg.options.no_lib = true
		cfg.options.present += {.No_Lib}

		p, ok := program_load_memory(json_files[:], []string{"/arb/main.ts"}, cfg, context.allocator)
		defer program_destroy(p)
		testing.expect(t, p != nil && !ok, "data.d.json.ts import without allowArbitraryExtensions must emit TS6263")
		found := false
		for d in p.diags.items {
			if d.tag == "program.allow_arbitrary_extensions_required" {
				found = true
			}
		}
		testing.expect(t, found, "expected program.allow_arbitrary_extensions_required for .d.json.ts")
	}
}

@(test)
test_always_strict_ts6_default_and_non_regression :: proc(t: ^testing.T) {
	// 1. Default TS 6/7 `alwaysStrict: true` (even when `strict: false` in tsconfig) catches
	//    strict-mode reserved words (`yield`, `let`, `interface`) and `arguments` bindings/assignments.
	{
		tc_arena: arena.Arena
		testing.expect_value(t, arena.init(&tc_arena), nil)
		defer arena.destroy(&tc_arena)

		tc_res := tsconfig.parse_tsconfig_source(&tc_arena, "/ts6/tsconfig.json", `{
			"compilerOptions": { "strict": false, "noLib": true }
		}`)
		testing.expect(t, !tc_res.has_errors)
		testing.expect(t, tc_res.config.options.always_strict, "TS 6/7 alwaysStrict must default to true even when strict=false")

		cases := [?]struct {
			name: string,
			src:  string,
			code: diag.Diag_Code,
		}{
			{"function_yield", `function yield() {}`, diag.DIAG_S_RESERVED_KEYWORD},
			{"generator_yield", `function* yield() {}`, diag.DIAG_S_RESERVED_KEYWORD},
			{"let_element_access", "var let: any = {};\n(let[0] = 100);", diag.DIAG_S_RESERVED_KEYWORD},
			{"asi_interface", "var interface: number, I: string;\ninterface\nI\n{}", diag.DIAG_S_RESERVED_KEYWORD},
			{"function_arguments", `function arguments() {}`, diag.DIAG_S_STRICT_MODE_ASSIGN},
			{"assign_arguments", `function f() { arguments = 1 as any; }`, diag.DIAG_S_STRICT_MODE_ASSIGN},
		}

		for tc in cases {
			files := [?]Memory_File{{path = "/ts6/a.ts", content = tc.src}}
			cfg := Load_Config{
				base_dir            = "/ts6",
				options             = tc_res.config.options,
				use_builtin_prelude = false,
			}
			p, ok := program_load_memory(files[:], []string{"/ts6/a.ts"}, cfg, context.allocator)
			testing.expectf(t, p != nil && !ok, "case %s must fail under default alwaysStrict=true", tc.name)
			if p != nil {
				testing.expectf(t, _has_prog_diag_code(&p.diags, tc.code), "case %s expected diagnostic code %v", tc.name, tc.code)
				program_destroy(p)
			}
		}
	}

	// 2. Explicit `"alwaysStrict": false` allows strict-reserved identifiers and `arguments` bindings cleanly.
	{
		tc_arena: arena.Arena
		testing.expect_value(t, arena.init(&tc_arena), nil)
		defer arena.destroy(&tc_arena)

		tc_res := tsconfig.parse_tsconfig_source(&tc_arena, "/sloppy/tsconfig.json", `{
			"compilerOptions": { "strict": false, "alwaysStrict": false, "noLib": true }
		}`)
		testing.expect(t, !tc_res.has_errors)
		testing.expect(t, !tc_res.config.options.always_strict)

		sloppy_sources := [?]string{
			`function yield() {}`,
			`function* yield() {}`,
			"var let: any = {};\n(let[0] = 100);",
			"var interface: number, I: string;\ninterface\nI\n{}",
			`function arguments() {}`,
			`function f() { arguments = 1 as any; }`,
		}

		for src, idx in sloppy_sources {
			files := [?]Memory_File{{path = "/sloppy/a.ts", content = src}}
			cfg := Load_Config{
				base_dir            = "/sloppy",
				options             = tc_res.config.options,
				use_builtin_prelude = false,
			}
			p, ok := program_load_memory(files[:], []string{"/sloppy/a.ts"}, cfg, context.allocator)
			testing.expectf(t, p != nil && ok, "sloppy case %d must pass when alwaysStrict=false", idx)
			if p != nil {
				program_destroy(p)
			}
		}
	}

	// 3. Non-regression under default `alwaysStrict: true`: ambient `.d.ts`, ambient `declare` statements,
	//    valid `interface`, `let`, generator `yield`, and `eval`/`arguments` reads must all pass cleanly.
	{
		files := [?]Memory_File{
			{
				path = "/ok/ambient.d.ts",
				content = `
					declare var let: number;
					declare var interface: string;
					declare function yield(): void;
					declare function arguments(): void;
				`,
			},
			{
				path = "/ok/app.ts",
				content = `
					declare var package: number;
					declare function yield(): void;
					interface Foo { a: number; }
					let x: Foo = { a: 1 };
					function* gen() { yield x.a; }
					function reader() {
						const a = arguments[0];
						const b = eval("1");
						return [a, b];
					}
					void [gen, reader];
				`,
			},
		}
		cfg := default_load_config()
		cfg.base_dir = "/ok"
		cfg.options.no_lib = true
		cfg.options.present += {.No_Lib}

		p, ok := program_load_memory(files[:], []string{"/ok/ambient.d.ts", "/ok/app.ts"}, cfg, context.allocator)
		defer program_destroy(p)
		testing.expect(t, p != nil && ok, "ambient declarations and valid strict-mode code must pass under alwaysStrict=true")
	}
}

@(test)
test_program_embedded_libs_dom_isolation_reference_lib_and_bg_preload :: proc(t: ^testing.T) {
	// 1. Embedded ES2022 + DOM + ES2023.Array binds full DOM & ES global types (including WebGL2, AudioContext, Array.toReversed).
	{
		files := [?]Memory_File{
			{path = "/emb/app.ts", content = "export const ok = true;\n"},
		}
		cfg := default_load_config()
		cfg.base_dir = "/emb"
		cfg.use_builtin_prelude = false
		cfg.use_embedded_libs = true
		lib_list := [3]string{"ES2022", "DOM", "ES2023.Array"}
		cfg.options.lib = lib_list[:]
		cfg.options.present += {.Lib}

		p, ok := program_load_memory(files[:], []string{"/emb/app.ts"}, cfg, context.allocator)
		defer program_destroy(p)
		testing.expect(t, p != nil && ok, "program with embedded ES2022+DOM+ES2023.Array must load cleanly")
		_, has_webgl2 := lookup_global(p, "WebGL2RenderingContext")
		_, has_audio := lookup_global(p, "AudioContext")
		_, has_window_iface := lookup_global(p, "Window")
		_, has_html_elem := lookup_global(p, "HTMLElement")
		_, has_window_val := lookup_global(p, "window")
		_, has_doc_val := lookup_global(p, "document")
		testing.expect(t, has_webgl2)
		testing.expect(t, has_audio)
		testing.expect(t, has_window_iface)
		testing.expect(t, has_html_elem)
		testing.expect(t, has_window_val)
		testing.expect(t, has_doc_val)
	}

	// 2. Embedded ES2022 without DOM must NOT expose `window` or `document`.
	{
		files := [?]Memory_File{
			{path = "/nodom/app.ts", content = "export const n = 1;\n"},
		}
		cfg := default_load_config()
		cfg.base_dir = "/nodom"
		cfg.use_builtin_prelude = false
		cfg.use_embedded_libs = true
		lib_list := [1]string{"ES2022"}
		cfg.options.lib = lib_list[:]
		cfg.options.present += {.Lib}

		p, ok := program_load_memory(files[:], []string{"/nodom/app.ts"}, cfg, context.allocator)
		defer program_destroy(p)
		testing.expect(t, p != nil && ok, "program with embedded ES2022-only must load cleanly")
		_, has_promise := lookup_global(p, "Promise")
		_, has_window := lookup_global(p, "window")
		_, has_document := lookup_global(p, "document")
		_, has_webgl2 := lookup_global(p, "WebGL2RenderingContext")
		testing.expect(t, has_promise)
		testing.expect(t, !has_window)
		testing.expect(t, !has_document)
		testing.expect(t, !has_webgl2)
	}

	// 3. `/// <reference lib="..." />` in project `.d.ts` pulls in extra embedded stdlib units
	//    even when tsconfig only specifies `["ES2022"]` (matching tsgo/@types/node behavior).
	{
		files := [?]Memory_File{
			{
				path = "/reflib/node_env.d.ts",
				content = "/// <reference lib=\"esnext.float16\" />\n/// <reference lib=\"es2023.array\" />\ndeclare const __NODE_FLAG__: boolean;\n",
			},
			{
				path = "/reflib/app.ts",
				content = "export const flag: boolean = __NODE_FLAG__;\n",
			},
		}
		cfg := default_load_config()
		cfg.base_dir = "/reflib"
		cfg.use_builtin_prelude = false
		cfg.use_embedded_libs = true
		cfg.extra_ambient_paths = []string{"/reflib/node_env.d.ts"}
		lib_list := [1]string{"ES2022"}
		cfg.options.lib = lib_list[:]
		cfg.options.present += {.Lib}

		p, ok := program_load_memory(files[:], []string{"/reflib/app.ts"}, cfg, context.allocator)
		defer program_destroy(p)
		testing.expect(t, p != nil && ok, "triple-slash reference lib in .d.ts must load extra embedded libs cleanly")
		_, has_f16 := lookup_global(p, "Float16Array")
		testing.expect(t, has_f16, "Float16Array must load via /// <reference lib=\"esnext.float16\" />")
		_, has_es2023_array := program_file_by_path(p, "<mimir:lib>/lib.es2023.array.d.ts")
		testing.expect(t, has_es2023_array, "lib.es2023.array.d.ts must be loaded via /// <reference lib=\"es2023.array\" />")
	}

	// 4. >= 4 root files triggers background lib pre-loader thread with `use_embedded_libs = true` (0 races, 0 leaks).
	{
		files := [?]Memory_File{
			{path = "/bg/a.ts", content = "export const a = 1;\n"},
			{path = "/bg/b.ts", content = "export const b = 2;\n"},
			{path = "/bg/c.ts", content = "export const c = 3;\n"},
			{path = "/bg/d.ts", content = "export const d = 4;\n"},
			{path = "/bg/e.ts", content = "export const e = 5;\n"},
		}
		cfg := default_load_config()
		cfg.base_dir = "/bg"
		cfg.use_builtin_prelude = false
		cfg.use_embedded_libs = true
		lib_list := [1]string{"ES2022"}
		cfg.options.lib = lib_list[:]
		cfg.options.present += {.Lib}

		p, ok := program_load_memory(
			files[:],
			[]string{"/bg/a.ts", "/bg/b.ts", "/bg/c.ts", "/bg/d.ts", "/bg/e.ts"},
			cfg,
			context.allocator,
		)
		defer program_destroy(p)
		testing.expect(t, p != nil && ok, "background embedded lib preload with >= 4 roots must succeed cleanly")
		_, has_promise := lookup_global(p, "Promise")
		testing.expect(t, has_promise)
		testing.expect_value(t, len(p.root_file_ids), 5)
	}
}

// Regression test for P0 #1 (Astro-Eco OOM): `"include": [".astro/types.d.ts", "**/*"], "exclude": ["dist"]`
// with a `node_modules/` tree AND symlink loops inside both `node_modules/` and `src/`.
// Both native Linux and portable walkers MUST prune `node_modules/` & `dist/`, avoid symlink loops,
// and discover ONLY `.astro/types.d.ts` and `src/index.ts`.
@(test)
test_walk_tsconfig_dir_excludes_node_modules_with_explicit_exclude_and_symlink_loop :: proc(t: ^testing.T) {
	tmp_dir, tmp_err := os.make_directory_temp("", "mimir-prog-astro-oom-*", context.allocator)
	testing.expect_value(t, tmp_err, nil)
	defer delete(tmp_dir, context.allocator)
	defer _ = os.remove_all(tmp_dir)

	src_dir := fmt.tprintf("%s/src", tmp_dir)
	astro_dir := fmt.tprintf("%s/.astro", tmp_dir)
	dist_dir := fmt.tprintf("%s/dist", tmp_dir)
	nm_pkg_dir := fmt.tprintf("%s/node_modules/pkg", tmp_dir)
	testing.expect_value(t, os.make_directory_all(src_dir), nil)
	testing.expect_value(t, os.make_directory_all(astro_dir), nil)
	testing.expect_value(t, os.make_directory_all(dist_dir), nil)
	testing.expect_value(t, os.make_directory_all(nm_pkg_dir), nil)

	testing.expect_value(t, os.write_entire_file(fmt.tprintf("%s/index.ts", src_dir), "export const x = 1;\n"), nil)
	testing.expect_value(t, os.write_entire_file(fmt.tprintf("%s/types.d.ts", astro_dir), "declare const __ASTRO__: boolean;\n"), nil)
	testing.expect_value(t, os.write_entire_file(fmt.tprintf("%s/out.ts", dist_dir), "export const d = 2;\n"), nil)
	testing.expect_value(t, os.write_entire_file(fmt.tprintf("%s/index.ts", nm_pkg_dir), "export const nm = 3;\n"), nil)
	// Symlink loops inside both `src/` and `node_modules/pkg/` (must never loop or enter).
	testing.expect_value(t, os.symlink(tmp_dir, fmt.tprintf("%s/self_loop", src_dir)), nil)
	testing.expect_value(t, os.symlink(tmp_dir, fmt.tprintf("%s/nm_loop", nm_pkg_dir)), nil)

	tc_path := fmt.tprintf("%s/tsconfig.json", tmp_dir)
	testing.expect_value(t, os.write_entire_file(tc_path, `{
		"include": [".astro/types.d.ts", "**/*"],
		"exclude": ["dist"]
	}`), nil)

	ts_arena: arena.Arena
	testing.expect_value(t, arena.init(&ts_arena), nil)
	defer arena.destroy(&ts_arena)

	ts_res := tsconfig.load_tsconfig(&ts_arena, tc_path, nil)
	testing.expect(t, !ts_res.has_errors)

	hits_native, err_n := make([dynamic]string, 0, 8, context.allocator)
	testing.expect_value(t, err_n, nil)
	defer delete(hits_native)
	_walk_tsconfig_dir(&ts_arena, &ts_res.config, tmp_dir, "", nil, &hits_native, context.allocator)

	hits_portable, err_p := make([dynamic]string, 0, 8, context.allocator)
	testing.expect_value(t, err_p, nil)
	defer delete(hits_portable)
	_walk_tsconfig_dir_portable(&ts_arena, &ts_res.config, tmp_dir, "", nil, &hits_portable, context.allocator)

	testing.expect_value(t, len(hits_native), 2)
	testing.expect_value(t, len(hits_portable), 2)
	for h in hits_native {
		testing.expect(t, !strings.contains(h, "node_modules"), "native walker must skip node_modules")
		testing.expect(t, !strings.contains(h, "/dist/"), "native walker must skip dist")
	}
	for h in hits_portable {
		testing.expect(t, !strings.contains(h, "node_modules"), "portable walker must skip node_modules")
		testing.expect(t, !strings.contains(h, "/dist/"), "portable walker must skip dist")
	}
}

@(test)
test_program_tsconfig_types_subpath_reference_and_augmentation_merge :: proc(t: ^testing.T) {
	files := [?]Memory_File{
		{
			path = "/proj/node_modules/@testing-library/jest-dom/package.json",
			content = `{"name":"@testing-library/jest-dom","exports":{"./vitest":{"types":"./types/vitest.d.ts"}}}`,
		},
		{
			path = "/proj/node_modules/@testing-library/jest-dom/vitest.d.ts",
			content = "/// <reference path=\"types/vitest.d.ts\" />\n",
		},
		{
			path = "/proj/node_modules/@testing-library/jest-dom/types/vitest.d.ts",
			content = `
import 'vitest';
declare module 'vitest' {
	interface Assertion<R, T> {
		toBeInTheDocument(): R;
	}
}
`,
		},
		{
			path = "/proj/node_modules/vitest/package.json",
			content = `{"name":"vitest","types":"./dist/index.d.ts"}`,
		},
		{
			path = "/proj/node_modules/vitest/dist/chunks/config.d.ts",
			content = `
interface Assertion<R, T> {
	toBe(expected: T): R;
}
export type { Assertion as a4 };
`,
		},
		{
			path = "/proj/node_modules/vitest/dist/index.d.ts",
			content = `export { a4 as Assertion } from './chunks/config.js';` + "\n",
		},
		{
			path = "/proj/src/app.test.ts",
			content = `
import type { Assertion } from 'vitest';
export type A = Assertion<void, string>;
`,
		},
	}

	cfg := default_load_config()
	cfg.base_dir = "/proj"
	types_list := [1]string{"@testing-library/jest-dom/vitest"}
	cfg.options.types = types_list[:]
	cfg.options.present += {.Types}

	p, ok := program_load_memory(files[:], []string{"/proj/src/app.test.ts"}, cfg, context.allocator)
	defer program_destroy(p)
	testing.expect(t, p != nil && ok, "tsconfig types subpath with /// <reference path> must load cleanly")

	_, has_jest_types := program_file_by_path(p, "/proj/node_modules/@testing-library/jest-dom/types/vitest.d.ts")
	testing.expect(t, has_jest_types, "/// <reference path=\"types/vitest.d.ts\" /> must be loaded into Program")

	cfg_meta, has_cfg := program_file_by_path(p, "/proj/node_modules/vitest/dist/chunks/config.d.ts")
	testing.expect(t, has_cfg && cfg_meta != nil)
	cfg_file := binder.get_file(&p.pb, cfg_meta.file_id)
	assert_atom, has_atom := str.interner_lookup(&p.pb.interner, "Assertion")
	testing.expect(t, has_atom)
	orig_id, found := binder.symbol_table_pool_get(&p.pb.tables, cfg_file.node_locals[cfg_file.program.id], assert_atom)
	testing.expect(t, found)
	orig_sym := binder.get_symbol(&p.pb, binder.get_canonical_symbol(&p.pb, orig_id))
	testing.expect_value(t, binder.symbol_decl_count(&p.pb, orig_sym), 2)
}

@(test)
test_program_export_equals_react_jsx_runtime_integration :: proc(t: ^testing.T) {
	files := [?]Memory_File{
		{
			path = "/rproj/node_modules/@types/react/package.json",
			content = `{"name":"@types/react","types":"index.d.ts"}`,
		},
		{
			path = "/rproj/node_modules/@types/react/index.d.ts",
			content = `
export = React;
declare namespace React {
	function useState<T>(init: T): [T, (v: T) => void];
	const Fragment: unique symbol;
	namespace JSX {
		interface IntrinsicElements {
			div: { id?: string };
		}
	}
}
`,
		},
		{
			path = "/rproj/node_modules/@types/react/jsx-runtime.d.ts",
			content = `
import * as React from "./";
export { Fragment, JSX } from "./";
export function jsx(type: string, props: unknown): unknown;
`,
		},
		{
			path = "/rproj/src/App.tsx",
			content = `
import { useState } from "react";
export function App() {
	const [n] = useState(0);
	return <div id={String(n)} />;
}
`,
		},
	}

	cfg := default_load_config()
	cfg.base_dir = "/rproj"
	cfg.options.jsx = .React_JSX
	cfg.options.present += {.Jsx}

	p, ok := program_load_memory(files[:], []string{"/rproj/src/App.tsx"}, cfg, context.allocator)
	defer program_destroy(p)
	testing.expect(t, p != nil && ok, "react-jsx Program with export = React must load cleanly")

	app_meta, has_app := program_file_by_path(p, "/rproj/src/App.tsx")
	testing.expect(t, has_app && app_meta != nil)
	testing.expect(t, app_meta.jsx_runtime_file_id != binder.FILE_ID_NONE, "jsx_runtime_file_id must resolve to react/jsx-runtime.d.ts")

	jsx_atom, has_jsx := str.interner_lookup(&p.pb.interner, "JSX")
	ie_atom, has_ie := str.interner_lookup(&p.pb.interner, "IntrinsicElements")
	testing.expect(t, has_jsx && has_ie)

	jsx_exp, jsx_amb := binder.resolve_module_export(&p.pb, app_meta.jsx_runtime_file_id, jsx_atom, emit_diag = false)
	testing.expect(t, !jsx_amb && jsx_exp != binder.SYMBOL_ID_NONE)
	jsx_resolved, res_ok := binder.resolve_alias(&p.pb, jsx_exp)
	testing.expect(t, res_ok && jsx_resolved != binder.SYMBOL_ID_NONE)
	jsx_sym := binder.get_symbol(&p.pb, jsx_resolved)
	testing.expect(t, jsx_sym != nil && jsx_sym.exports != binder.SYMBOL_TABLE_ID_NONE)
	_, has_ie_sym := binder.symbol_table_pool_get(&p.pb.tables, jsx_sym.exports, ie_atom)
	testing.expect(t, has_ie_sym, "resolved JSX namespace from react/jsx-runtime must expose IntrinsicElements")
}

@(test)
test_program_auto_discover_at_types_and_type_roots :: proc(t: ^testing.T) {
	// 1. Omitted `compilerOptions.types` auto-discovers visible `@types/*` in `node_modules/@types`
	//    and ancestor workspace `node_modules/@types` (stopping at `.git` repo boundary).
	{
		files := [?]Memory_File{
			{
				path = "/outer/node_modules/@types/leaked/index.d.ts",
				content = "declare const SHOULD_NOT_LEAK: number;\n",
			},
			{
				path = "/outer/repo/.git/HEAD",
				content = "ref: refs/heads/main\n",
			},
			{
				path = "/outer/repo/node_modules/@types/node/package.json",
				content = `{"name":"@types/node","types":"index.d.ts"}`,
			},
			{
				path = "/outer/repo/node_modules/@types/node/index.d.ts",
				content = "declare interface NodeAutoUrl { href: string; }\ndeclare var NodeAutoUrl: { new (url: string): NodeAutoUrl };\ndeclare var nodeAutoConsole: { error(...data: any[]): void };\n",
			},
			{
				path = "/outer/repo/packages/app/node_modules/@types/local-env/index.d.ts",
				content = "declare const LOCAL_ENV_FLAG: boolean;\n",
			},
			{
				path = "/outer/repo/packages/app/src/index.ts",
				content = "export const u = new NodeAutoUrl('https://example.com');\nexport const f = LOCAL_ENV_FLAG;\n",
			},
		}

		cfg := default_load_config()
		cfg.base_dir = "/outer/repo/packages/app"

		p, ok := program_load_memory(files[:], []string{"/outer/repo/packages/app/src/index.ts"}, cfg, context.allocator)
		defer program_destroy(p)
		testing.expect(t, p != nil && ok, "auto-discovered @types/* should load cleanly")

		_, has_node := program_file_by_path(p, "/outer/repo/node_modules/@types/node/index.d.ts")
		_, has_local := program_file_by_path(p, "/outer/repo/packages/app/node_modules/@types/local-env/index.d.ts")
		_, has_leaked := program_file_by_path(p, "/outer/node_modules/@types/leaked/index.d.ts")
		testing.expect(t, has_node, "monorepo root @types/node inside .git boundary must be auto-discovered")
		testing.expect(t, has_local, "package-local @types/local-env must be auto-discovered")
		testing.expect(t, !has_leaked, "@types outside .git repo boundary must NOT leak")

		_, has_url := lookup_global(p, "NodeAutoUrl")
		_, has_console := lookup_global(p, "nodeAutoConsole")
		_, has_flag := lookup_global(p, "LOCAL_ENV_FLAG")
		_, has_leaked_sym := lookup_global(p, "SHOULD_NOT_LEAK")
		testing.expect(t, has_url && has_console && has_flag)
		testing.expect(t, !has_leaked_sym)
	}

	// 2. Explicit `compilerOptions.types: []` disables automatic `@types/*` discovery.
	{
		files := [?]Memory_File{
			{
				path = "/emptytypes/node_modules/@types/node/index.d.ts",
				content = "declare const NODE_ONLY_GLOBAL: string;\n",
			},
			{
				path = "/emptytypes/src/index.ts",
				content = "export const x = 1;\n",
			},
		}

		cfg := default_load_config()
		cfg.base_dir = "/emptytypes"
		cfg.options.types = nil
		cfg.options.present += {.Types}

		p, ok := program_load_memory(files[:], []string{"/emptytypes/src/index.ts"}, cfg, context.allocator)
		defer program_destroy(p)
		testing.expect(t, p != nil && ok)

		_, has_node := program_file_by_path(p, "/emptytypes/node_modules/@types/node/index.d.ts")
		_, has_sym := lookup_global(p, "NODE_ONLY_GLOBAL")
		testing.expect(t, !has_node, "explicit types: [] must suppress @types/* auto-discovery")
		testing.expect(t, !has_sym)
	}

	// 3. Explicit `compilerOptions.typeRoots` discovers ONLY packages under configured typeRoots.
	{
		files := [?]Memory_File{
			{
				path = "/trproj/node_modules/@types/ignored/index.d.ts",
				content = "declare const IGNORED_DEFAULT_TYPE: number;\n",
			},
			{
				path = "/trproj/typings/custom-global/index.d.ts",
				content = "declare const CUSTOM_ROOT_GLOBAL: string;\n",
			},
			{
				path = "/trproj/src/index.ts",
				content = "export const s = CUSTOM_ROOT_GLOBAL;\n",
			},
		}

		cfg := default_load_config()
		cfg.base_dir = "/trproj"
		tr := [1]string{"./typings"}
		cfg.options.type_roots = tr[:]
		cfg.options.present += {.Type_Roots}

		p, ok := program_load_memory(files[:], []string{"/trproj/src/index.ts"}, cfg, context.allocator)
		defer program_destroy(p)
		testing.expect(t, p != nil && ok)

		_, has_custom := program_file_by_path(p, "/trproj/typings/custom-global/index.d.ts")
		_, has_ignored := program_file_by_path(p, "/trproj/node_modules/@types/ignored/index.d.ts")
		testing.expect(t, has_custom, "custom typeRoots package must be auto-discovered")
		testing.expect(t, !has_ignored, "default node_modules/@types must be ignored when typeRoots is explicitly set")
		_, has_sym := lookup_global(p, "CUSTOM_ROOT_GLOBAL")
		_, has_ign_sym := lookup_global(p, "IGNORED_DEFAULT_TYPE")
		testing.expect(t, has_sym && !has_ign_sym)
	}
}

@(test)
test_program_multi_file_relative_and_paths_module_augmentation_merge :: proc(t: ^testing.T) {
	// Models Zustand's multi-file `StoreMutators` augmentation across relative (`'../vanilla'`),
	// tsconfig `paths` (`'mylib/vanilla'`), computed string-literal keys, and `.d.mts` modules.
	files := [?]Memory_File{
		{
			path = "/zproj/src/vanilla.ts",
			content = `
export interface StoreMutators<S, A> {}
export type StoreMutatorIdentifier = keyof StoreMutators<unknown, unknown>;
`,
		},
		{
			path = "/zproj/src/middleware/devtools.ts",
			content = `
import type { StoreMutatorIdentifier } from '../vanilla.ts';
export type DevtoolsId = StoreMutatorIdentifier;
declare module '../vanilla' {
	interface StoreMutators<S, A> {
		'zustand/devtools': { devtools: true; s: S; a: A };
	}
}
`,
		},
		{
			path = "/zproj/src/middleware/immer.ts",
			content = `
import type { StoreMutatorIdentifier } from '../vanilla.ts';
export type ImmerId = StoreMutatorIdentifier;
declare module '../vanilla' {
	interface StoreMutators<S, A> {
		['zustand/immer']: { immer: true; s: S; a: A };
	}
}
`,
		},
		{
			path = "/zproj/src/middleware/persist.ts",
			content = `
import type { StoreMutatorIdentifier } from '../vanilla.ts';
export type PersistId = StoreMutatorIdentifier;
declare module '../vanilla' {
	interface StoreMutators<S, A> {
		'zustand/persist': { persist: true; s: S; a: A };
	}
}
`,
		},
		{
			path = "/zproj/src/middleware/extra.d.mts",
			content = `
declare module '../vanilla' {
	interface StoreMutators<S, A> {
		'zustand/extra': { extra: true; s: S; a: A };
	}
}
`,
		},
		{
			path = "/zproj/tests/custom.test.ts",
			content = `
import type { StoreMutators } from 'mylib/vanilla';
export type M = StoreMutators<object, unknown>;
declare module 'mylib/vanilla' {
	interface StoreMutators<S, A> {
		'org/example': { custom: true; s: S; a: A };
	}
}
`,
		},
	}

	cfg := default_load_config()
	cfg.base_dir = "/zproj"
	cfg.options.module_resolution = .Bundler
	cfg.options.allow_importing_ts_extensions = true
	cfg.options.present += {.Module_Resolution, .Allow_Importing_Ts_Extensions, .Paths}
	targets := [1]string{"./src/*.ts"}
	paths := [1]tsconfig.Path_Entry{{pattern = "mylib/*", targets = targets[:]}}
	cfg.options.paths = paths[:]

	roots := [?]string{
		"/zproj/src/vanilla.ts",
		"/zproj/src/middleware/devtools.ts",
		"/zproj/src/middleware/immer.ts",
		"/zproj/src/middleware/persist.ts",
		"/zproj/src/middleware/extra.d.mts",
		"/zproj/tests/custom.test.ts",
	}

	p, ok := program_load_memory(files[:], roots[:], cfg, context.allocator)
	defer program_destroy(p)
	testing.expect(t, p != nil && ok, "multi-file StoreMutators augmentations must load and link cleanly")

	vanilla_meta, has_vanilla := program_file_by_path(p, "/zproj/src/vanilla.ts")
	testing.expect(t, has_vanilla && vanilla_meta != nil)

	sm_atom, has_sm := str.interner_lookup(&p.pb.interner, "StoreMutators")
	testing.expect(t, has_sm)
	sm_exp, sm_amb := binder.resolve_module_export(&p.pb, vanilla_meta.file_id, sm_atom, emit_diag = false)
	testing.expect(t, !sm_amb && sm_exp != binder.SYMBOL_ID_NONE)
	sm_sym := binder.get_symbol(&p.pb, binder.get_canonical_symbol(&p.pb, sm_exp))
	testing.expect(t, sm_sym != nil)
	testing.expect_value(t, binder.symbol_decl_count(&p.pb, sm_sym), 6)
	testing.expect(t, sm_sym.members != binder.SYMBOL_TABLE_ID_NONE)

	expected_keys := [5]string{
		"zustand/devtools",
		"zustand/immer",
		"zustand/persist",
		"zustand/extra",
		"org/example",
	}
	for k in expected_keys {
		k_atom, ok_k := str.interner_lookup(&p.pb.interner, k)
		testing.expect(t, ok_k, "expected interned augmented member key")
		_, found_member := binder.symbol_table_pool_get(&p.pb.tables, sm_sym.members, k_atom)
		testing.expect(t, found_member, "augmented StoreMutators member must be merged onto vanilla.ts symbol")
	}
}

@(test)
test_report_0002_default_type_roots_pnpm_dedup :: proc(t: ^testing.T) {
	// Reproduces Report 0002: tsconfig omits `typeRoots`, specifies `"types": ["node"]`,
	// project has `apps/desktop/node_modules/@types/node` (@types/node@22), while
	// `.pnpm/electron@45.8.2/node_modules/electron/electron.d.ts` has `/// <reference types="node" />`
	// next to `.pnpm/electron@45.8.2/node_modules/@types/node` (@types/node@24).
	// Primary default `typeRoots` (`apps/desktop/node_modules/@types`) MUST win over containing_dir!
	files := [?]Memory_File{
		{
			path    = "/repo/apps/desktop/node_modules/@types/node/index.d.ts",
			content = `declare global { interface NodeVersionMarker { v22: true; } } export {};`,
		},
		{
			path    = "/repo/node_modules/.pnpm/electron@45.8.2/node_modules/@types/node/index.d.ts",
			content = `declare global { interface NodeVersionMarker { v24: true; } } export {};`,
		},
		{
			path    = "/repo/node_modules/.pnpm/electron@45.8.2/node_modules/electron/package.json",
			content = `{"name": "electron", "types": "electron.d.ts"}`,
		},
		{
			path    = "/repo/node_modules/.pnpm/electron@45.8.2/node_modules/electron/electron.d.ts",
			content = "/// <reference types=\"node\" />\nexport declare const app: { name: string };\n",
		},
		{
			path    = "/repo/apps/desktop/node_modules/electron/package.json",
			content = `{"name": "electron", "types": "../../../../node_modules/.pnpm/electron@45.8.2/node_modules/electron/electron.d.ts"}`,
		},
		{
			path    = "/repo/apps/desktop/src/main.ts",
			content = `import { app } from "electron"; export const n: string = app.name;`,
		},
	}

	cfg := default_load_config()
	cfg.base_dir = "/repo/apps/desktop"
	cfg.options.no_lib = true
	types_list := [1]string{"node"}
	cfg.options.types = types_list[:]
	cfg.options.present += {.No_Lib, .Types}

	p, ok := program_load_memory(files[:], []string{"/repo/apps/desktop/src/main.ts"}, cfg, context.allocator)
	defer program_destroy(p)
	testing.expect(t, p != nil && ok, "program with omitted typeRoots and pnpm electron must load cleanly")

	_, has_v22 := program_file_by_path(p, "/repo/apps/desktop/node_modules/@types/node/index.d.ts")
	_, has_v24 := program_file_by_path(p, "/repo/node_modules/.pnpm/electron@45.8.2/node_modules/@types/node/index.d.ts")
	testing.expect(t, has_v22, "project apps/desktop/node_modules/@types/node must be loaded")
	testing.expect(t, !has_v24, "transitive .pnpm electron peer @types/node@24 must NOT be loaded when default typeRoots resolves node")
}

@(test)
test_report_0006_exports_d_css_ts_and_ambient_css_no_ts6263 :: proc(t: ^testing.T) {
	// 1. Positive: explicit `package.json#exports` `"types": "./index.d.css.ts"` passes
	//    WITHOUT `--allowArbitraryExtensions` (even with no ambient `*.css`).
	exports_files := [?]Memory_File{
		{
			path    = "/proj/node_modules/@fontsource/inter/package.json",
			content = `{"name":"@fontsource/inter","exports":{"./400.css":{"types":"./index.d.css.ts","default":"./400.css"}}}`,
		},
		{
			path    = "/proj/node_modules/@fontsource/inter/index.d.css.ts",
			content = `export {};`,
		},
		{
			path    = "/proj/node_modules/@fontsource/inter/400.css",
			content = `body {}`,
		},
		{
			path    = "/proj/src/main.ts",
			content = `import "@fontsource/inter/400.css"; export const ok = 1;`,
		},
	}
	{
		cfg := default_load_config()
		cfg.base_dir = "/proj"
		cfg.options.no_lib = true
		cfg.options.module_resolution = .Bundler
		cfg.options.present += {.No_Lib, .Module_Resolution}

		p, ok := program_load_memory(exports_files[:], []string{"/proj/src/main.ts"}, cfg, context.allocator)
		defer program_destroy(p)
		testing.expect(t, p != nil && ok, "explicit exports types './index.d.css.ts' must pass without --allowArbitraryExtensions")
		testing.expect_value(t, len(p.diags.items), 0)
	}

	// 2. Positive: direct synthesized `./styles.css` -> `./styles.d.css.ts` passes WITHOUT
	//    `--allowArbitraryExtensions` when an ambient `declare module '*.css' {}` matches (e.g. `vite/client`).
	ambient_css_files := [?]Memory_File{
		{
			path    = "/proj/src/env.d.ts",
			content = `declare module '*.css' {}`,
		},
		{
			path    = "/proj/src/styles.d.css.ts",
			content = `export {};`,
		},
		{
			path    = "/proj/src/main.ts",
			content = `import "./styles.css"; export const ok = 1;`,
		},
	}
	{
		cfg := default_load_config()
		cfg.base_dir = "/proj"
		cfg.options.no_lib = true
		cfg.options.present += {.No_Lib}

		p, ok := program_load_memory(ambient_css_files[:], []string{"/proj/src/main.ts", "/proj/src/env.d.ts"}, cfg, context.allocator)
		defer program_destroy(p)
		testing.expect(t, p != nil && ok, "ambient declare module '*.css' must suppress TS6263 for ./styles.css")
		testing.expect_value(t, len(p.diags.items), 0)
	}

	// 3. Negative: direct synthesized `./styles.css` -> `./styles.d.css.ts` WITHOUT ambient `*.css`
	//    and WITHOUT `--allowArbitraryExtensions` STILL emits `program.allow_arbitrary_extensions_required`!
	no_ambient_files := [?]Memory_File{
		{
			path    = "/proj/src/styles.d.css.ts",
			content = `export {};`,
		},
		{
			path    = "/proj/src/main.ts",
			content = `import "./styles.css"; export const ok = 1;`,
		},
	}
	{
		cfg := default_load_config()
		cfg.base_dir = "/proj"
		cfg.options.no_lib = true
		cfg.options.present += {.No_Lib}

		p, ok := program_load_memory(no_ambient_files[:], []string{"/proj/src/main.ts"}, cfg, context.allocator)
		defer program_destroy(p)
		testing.expect(t, p != nil && !ok, "direct ./styles.css -> ./styles.d.css.ts without ambient module must require --allowArbitraryExtensions")
		found := false
		for d in p.diags.items {
			if d.tag == "program.allow_arbitrary_extensions_required" {
				found = true
			}
		}
		testing.expect(t, found, "expected program.allow_arbitrary_extensions_required diagnostic")
	}
}
