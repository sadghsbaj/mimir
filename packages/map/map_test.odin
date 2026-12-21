package mimir_map

import "core:io"
import "core:log"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import "core:thread"
import "core:time"
import "mimir:arena"
import "mimir:source"
import sp "mimir:span"
import sqlite "mimir_sqlite:."
import json "../json"

// =============================================================================
// Test Fixture Helpers
// =============================================================================

@(private = "file")
_make_temp_project :: proc(t: ^testing.T, prefix: string) -> string {
	dir, err := os.make_directory_temp("", prefix, context.allocator)
	testing.expect_value(t, err, nil)
	return dir
}

@(private = "file")
_write_project_file :: proc(t: ^testing.T, root: string, rel: string, content: string, backdate_secs: i64 = 10) {
	full, ok := _join_path_alloc(root, rel, context.allocator)
	testing.expect(t, ok)
	defer delete(full, context.allocator)

	// Ensure parent directories exist.
	for i := len(full) - 1; i > 0; i -= 1 {
		if full[i] == '/' {
			parent := full[:i]
			if !os.exists(parent) {
				_ = os.make_directory_all(parent)
			}
			break
		}
	}

	werr := os.write_entire_file(full, content)
	testing.expect_value(t, werr, nil)

	if backdate_secs > 0 {
		past := time.Time{_nsec = time.now()._nsec - backdate_secs * 1_000_000_000}
		_ = os.change_times(full, past, past)
	}
}

@(private = "file")
_remove_project_file :: proc(t: ^testing.T, root: string, rel: string) {
	full, ok := _join_path_alloc(root, rel, context.allocator)
	testing.expect(t, ok)
	defer delete(full, context.allocator)
	_ = os.remove(full)
}

@(private = "file")
_open_test_db_ro :: proc(t: ^testing.T, root: string) -> sqlite.DB {
	db_p, ok := _join_path_alloc(root, ".mimir/cache/index.v1.sqlite", context.allocator)
	testing.expect(t, ok)
	defer delete(db_p, context.allocator)
	db, rc := sqlite.open(db_p, sqlite.Open_Flags{.Read_Only, .No_Follow, .Ex_Res_Code}, context.allocator)
	testing.expect_value(t, rc, sqlite.Result_Code.OK)
	return db
}

@(private = "file")
_query_single_i64 :: proc(t: ^testing.T, db: ^sqlite.DB, sql: string) -> (i64, bool) {
	stmt, _, rc := sqlite.prepare(db, sql)
	testing.expect_value(t, rc, sqlite.Result_Code.OK)
	defer _ = sqlite.finalize(&stmt)
	if sqlite.step(&stmt) != .ROW {
		return 0, false
	}
	return sqlite.column_int64(&stmt, 0), true
}

@(private = "file")
_assert_valid_jsonl :: proc(t: ^testing.T, output: string) {
	a: arena.Arena
	err := arena.init(&a, {mode = .Growing_VM, reserve_size = 256 * mem.Kilobyte})
	testing.expect_value(t, err, nil)
	defer arena.destroy(&a)

	lines := 0
	pos := 0
	for pos < len(output) {
		end := pos
		for end < len(output) && output[end] != '\n' {
			end += 1
		}
		line := strings.trim_space(output[pos:end])
		pos = end + 1
		if len(line) == 0 {
			continue
		}
		lines += 1
		arena.reset(&a)
		sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "out.jsonl", line, {})
		testing.expect_value(t, sf_err, nil)
		jres := json.parse(&a, &sf, nil, json.JSON_OPTIONS_STRICT)
		testing.expect(t, !jres.has_errors, "JSONL line must parse strictly per RFC 8259")
		testing.expect(t, jres.doc != nil && jres.doc.has_root, "JSONL line must have JSON root")
	}
	testing.expect(t, lines > 0, "expected at least one JSONL line")
}

// =============================================================================
// Test 1: Lifecycle, Zero-Write Fast Path, B1 Symbol-ID Preservation, B6 & B8!
// =============================================================================

@(test)
test_incremental_lifecycle_b1_b6_b8 :: proc(t: ^testing.T) {
	root := _make_temp_project(t, "mimir-map-life-*")
	defer {
		_ = os.remove_all(root)
		delete(root, context.allocator)
	}

	_write_project_file(t, root, "src/math.ts", `
/** Adds two numbers cleanly. */
export function add(a: number, b: number): number {
	return a + b;
}
export function sub(a: number, b: number): number {
	return a - b;
}
`)
	_write_project_file(t, root, "src/app.ts", `
import { add as sumNums } from "./math";
import { bonus } from "./extra";

export function run(): number {
	return sumNums(1, 2) + bonus();
}
`)

	opts := Map_Options{project_root = root}

	// 1. Cold build: `extra.ts` does not exist yet -> 1 unresolved edge.
	res1, err1 := sync_workspace(opts, context.allocator)
	testing.expect_value(t, err1, Map_Error.None)
	testing.expect(t, res1.rebuilt)
	testing.expect_value(t, res1.total_files, i64(2))
	testing.expect_value(t, res1.caveats.unresolved_edges, i64(1))

	// Capture `symbols.id` of `add` AND `refs.dst_symbol_id` from `app.ts`!
	add_id_before := i64(0)
	ref_dst_before := i64(0)
	{
		db := _open_test_db_ro(t, root)
		defer _ = sqlite.close(&db)
		id_val, ok1 := _query_single_i64(t, &db, "SELECT id FROM symbols WHERE name = 'add';")
		testing.expect(t, ok1)
		add_id_before = id_val

		dst_val, ok2 := _query_single_i64(t, &db, "SELECT dst_symbol_id FROM refs WHERE target_name = 'add' AND confidence = 'exact';")
		testing.expect(t, ok2)
		ref_dst_before = dst_val
		// Red-Team B6: aliased import `add as sumNums` stored target_name='add' and resolved to `add`!
		testing.expect_value(t, ref_dst_before, add_id_before)
	}

	// 2. Warm no-op read-only fast path (backdated mtimes -> zero writes, generation unchanged!).
	res2, err2 := sync_workspace(opts, context.allocator)
	testing.expect_value(t, err2, Map_Error.None)
	testing.expect(t, res2.fast_path)
	testing.expect(t, !res2.rebuilt)
	testing.expect_value(t, res2.generation, res1.generation)

	// 3. Body-only edit in `src/math.ts` (different size & mtime, SAME export surface!).
	// Red-Team B1: `symbols.id` for `add` AND cross-file `refs.dst_symbol_id` MUST survive intact!
	_write_project_file(t, root, "src/math.ts", `
/** Adds two numbers cleanly (updated body). */
export function add(a: number, b: number): number {
	const total = a + b;
	return total;
}
export function sub(a: number, b: number): number {
	return a - b;
}
`, 5)

	res3, err3 := sync_workspace(opts, context.allocator)
	testing.expect_value(t, err3, Map_Error.None)
	testing.expect(t, !res3.rebuilt)
	testing.expect_value(t, res3.updated_files, i64(1))
	testing.expect(t, res3.generation > res2.generation)

	{
		db := _open_test_db_ro(t, root)
		defer _ = sqlite.close(&db)
		add_id_after, ok1 := _query_single_i64(t, &db, "SELECT id FROM symbols WHERE name = 'add';")
		testing.expect(t, ok1)
		testing.expect_value(t, add_id_after, add_id_before)

		ref_dst_after, ok2 := _query_single_i64(t, &db, "SELECT dst_symbol_id FROM refs WHERE target_name = 'add' AND confidence = 'exact';")
		testing.expect(t, ok2)
		testing.expect_value(t, ref_dst_after, add_id_before)
	}

	// 4. Add previously missing `src/extra.ts` -> Red-Team B6: previously unresolved edge MUST resolve!
	_write_project_file(t, root, "src/extra.ts", `
export function bonus(): number {
	return 42;
}
`, 5)

	res4, err4 := sync_workspace(opts, context.allocator)
	testing.expect_value(t, err4, Map_Error.None)
	testing.expect_value(t, res4.added_files, i64(1))
	testing.expect_value(t, res4.caveats.unresolved_edges, i64(0))

	{
		db := _open_test_db_ro(t, root)
		defer _ = sqlite.close(&db)
		bonus_id, ok1 := _query_single_i64(t, &db, "SELECT id FROM symbols WHERE name = 'bonus';")
		testing.expect(t, ok1)
		bonus_ref_dst, ok2 := _query_single_i64(t, &db, "SELECT dst_symbol_id FROM refs WHERE target_name = 'bonus' AND confidence = 'exact';")
		testing.expect(t, ok2)
		testing.expect_value(t, bonus_ref_dst, bonus_id)
	}

	// 5. Export edit in `src/extra.ts`: remove `bonus`, export `newBonus` -> importer re-links cleanly without re-parsing!
	_write_project_file(t, root, "src/extra.ts", `
export function newBonus(): number {
	return 99;
}
`, 3)
	res5, err5 := sync_workspace(opts, context.allocator)
	testing.expect_value(t, err5, Map_Error.None)
	testing.expect_value(t, res5.updated_files, i64(1))

	{
		db := _open_test_db_ro(t, root)
		defer _ = sqlite.close(&db)
		linked_bonus, _ := _query_single_i64(t, &db, "SELECT COUNT(*) FROM refs WHERE target_name = 'bonus' AND dst_symbol_id IS NOT NULL;")
		testing.expect_value(t, linked_bonus, i64(0))
	}

	// 6. Delete `src/extra.ts` -> Red-Team B8: cleans up files/symbols/edges/refs/fts_symbols with 0 FTS5 orphans!
	_remove_project_file(t, root, "src/extra.ts")
	res6, err6 := sync_workspace(opts, context.allocator)
	testing.expect_value(t, err6, Map_Error.None)
	testing.expect_value(t, res6.deleted_files, i64(1))
	testing.expect_value(t, res6.caveats.unresolved_edges, i64(1))

	{
		db_p, _ := _join_path_alloc(root, ".mimir/cache/index.v1.sqlite", context.allocator)
		defer delete(db_p, context.allocator)
		db, rc := sqlite.open(db_p, sqlite.Open_Flags{.Read_Write, .No_Follow, .Ex_Res_Code}, context.allocator)
		testing.expect_value(t, rc, sqlite.Result_Code.OK)
		defer _ = sqlite.close(&db)

		// Verify FTS5 integrity-check passes with ZERO orphaned rows (B8!).
		ic_rc := sqlite.exec(&db, "INSERT INTO fts_symbols(fts_symbols) VALUES('integrity-check');", context.allocator)
		testing.expect_value(t, ic_rc, sqlite.Result_Code.OK)

		extra_syms, _ := _query_single_i64(t, &db, "SELECT COUNT(*) FROM symbols WHERE name = 'newBonus';")
		testing.expect_value(t, extra_syms, i64(0))
	}
}

// =============================================================================
// Test 2: Barrels, Cycles, TS Declaration Merging, tsconfig.paths & NS Destructure
// =============================================================================

@(test)
test_barrels_cycles_merging_paths_and_ns_destructure :: proc(t: ^testing.T) {
	root := _make_temp_project(t, "mimir-map-barrel-*")
	defer {
		_ = os.remove_all(root)
		delete(root, context.allocator)
	}

	_write_project_file(t, root, "tsconfig.base.json", `{
  "compilerOptions": {
    "baseUrl": ".",
    "paths": {
      "@core/*": ["./src/*"]
    }
  }
}`)
	_write_project_file(t, root, "tsconfig.json", `{
  "extends": "./tsconfig.base.json"
}`)
	_write_project_file(t, root, "src/leaf.ts", `
export function alpha(): number { return 1; }
export function beta(): number { return 2; }
export default function defaultLeaf(): number { return 0; }
`)
	_write_project_file(t, root, "src/merged.ts", `
export interface User { id: string; }
export const User = { create(id: string): User { return { id }; } };
`)
	// Circular barrels `cycle_a <-> cycle_b`.
	_write_project_file(t, root, "src/cycle_a.ts", `
export * from "./cycle_b";
export const fromA = 1;
`)
	_write_project_file(t, root, "src/cycle_b.ts", `
export * from "./cycle_a";
export const fromB = 2;
`)
	// Ambiguous multi-star collision (`dup1` + `dup2` both export `clash`).
	_write_project_file(t, root, "src/dup1.ts", `export const clash = 1;`)
	_write_project_file(t, root, "src/dup2.ts", `export const clash = 2;`)
	_write_project_file(t, root, "src/ambig_barrel.ts", `
export * from "./dup1";
export * from "./dup2";
`)
	// Main barrel with named re-export, star re-export (skips default!), and ns re-export.
	_write_project_file(t, root, "src/barrel.ts", `
export { alpha as renamedAlpha } from "./leaf";
export * from "./leaf";
export * as mergedNs from "./merged";
`)
	// Consumer exercising tsconfig.paths, barrel re-export, NS destructuring, TS merging, and ambiguous star.
	_write_project_file(t, root, "src/consumer.ts", `
import { renamedAlpha } from "@core/barrel";
import * as leafNs from "@core/leaf";
import { User } from "@core/merged";
import { fromB } from "@core/cycle_a";
import { clash } from "@core/ambig_barrel";

const { alpha, beta: b } = leafNs;

export function main(): User {
	const v = renamedAlpha() + alpha() + b() + fromB + clash;
	void v;
	const u: User = User.create("u1");
	return u;
}
`)

	opts := Map_Options{project_root = root}
	res, err := sync_workspace(opts, context.allocator)
	testing.expect_value(t, err, Map_Error.None)
	testing.expect(t, res.caveats.ambiguous_reexports > 0, "ambiguous multi-star collision should report caveat")

	db := _open_test_db_ro(t, root)
	defer _ = sqlite.close(&db)

	alpha_id, ok_a := _query_single_i64(t, &db, "SELECT id FROM symbols WHERE name = 'alpha' AND kind = 'fn';")
	testing.expect(t, ok_a)
	beta_id, ok_b := _query_single_i64(t, &db, "SELECT id FROM symbols WHERE name = 'beta' AND kind = 'fn';")
	testing.expect(t, ok_b)

	// `renamedAlpha()` via `@core/barrel` + destructured `alpha()` via `leafNs` -> BOTH resolve to canonical `alpha`!
	alpha_refs, _ := _query_single_i64(
		t, &db,
		"SELECT COUNT(*) FROM refs WHERE dst_symbol_id = (SELECT id FROM symbols WHERE name = 'alpha' AND kind = 'fn') AND confidence = 'exact';",
	)
	testing.expect(t, alpha_refs >= 2, "expected both barrel re-export and NS destructured alpha() refs to link to leaf.ts#alpha")

	// Destructured `beta: b; b()` resolves to `leaf.ts#beta` (B7)!
	beta_dst, ok_bd := _query_single_i64(t, &db, "SELECT dst_symbol_id FROM refs WHERE target_name = 'beta' AND confidence = 'exact';")
	testing.expect(t, ok_bd)
	testing.expect_value(t, beta_dst, beta_id)
	_ = alpha_id

	// Circular barrel `fromB` via `cycle_a -> cycle_b` resolved cleanly!
	fromb_id, ok_fb := _query_single_i64(t, &db, "SELECT id FROM symbols WHERE name = 'fromB';")
	testing.expect(t, ok_fb)
	fromb_dst, ok_fbd := _query_single_i64(t, &db, "SELECT dst_symbol_id FROM refs WHERE target_name = 'fromB' AND confidence = 'exact';")
	testing.expect(t, ok_fbd)
	testing.expect_value(t, fromb_dst, fromb_id)

	// Ambiguous `clash` stays unresolved (`dst_symbol_id IS NULL`)!
	clash_linked, _ := _query_single_i64(t, &db, "SELECT COUNT(*) FROM refs WHERE target_name = 'clash' AND dst_symbol_id IS NOT NULL;")
	testing.expect_value(t, clash_linked, i64(0))

	// Dual namespace TS declaration merge: `interface User` (type) + `const User` (value) BOTH exist with distinct IDs!
	user_iface_id, ok_ui := _query_single_i64(t, &db, "SELECT id FROM symbols WHERE name = 'User' AND kind = 'iface';")
	user_const_id, ok_uc := _query_single_i64(t, &db, "SELECT id FROM symbols WHERE name = 'User' AND kind = 'const';")
	testing.expect(t, ok_ui && ok_uc)
	testing.expect(t, user_iface_id != user_const_id)

	// Type ref `u: User` links to `interface User`, value ref `User.create` links to `const User`!
	type_ref_dst, ok_tr := _query_single_i64(t, &db, "SELECT dst_symbol_id FROM refs WHERE target_name = 'User' AND target_ns = 'type' AND confidence = 'exact';")
	val_ref_dst, ok_vr := _query_single_i64(t, &db, "SELECT dst_symbol_id FROM refs WHERE target_name = 'User' AND target_ns = 'value' AND confidence = 'exact';")
	testing.expect(t, ok_tr && ok_vr)
	testing.expect_value(t, type_ref_dst, user_iface_id)
	testing.expect_value(t, val_ref_dst, user_const_id)
}

// =============================================================================
// Test 3: Multi-Host Svelte 5 + Astro + CSS + MD + JSON/TOML + B4 Callers + Impact
// =============================================================================

@(test)
test_multihost_svelte_astro_css_callers_impact :: proc(t: ^testing.T) {
	root := _make_temp_project(t, "mimir-map-web-*")
	defer {
		_ = os.remove_all(root)
		delete(root, context.allocator)
	}

	_write_project_file(t, root, "package.json", `{
  "name": "demo-web",
  "dependencies": { "svelte": "^5.0.0", "astro": "^5.0.0" }
}`)
	_write_project_file(t, root, "mimir.toml", `[workspace]
include = ["**/*"]
`)
	_write_project_file(t, root, "README.md", `# Web Demo

## Architecture

See [core](./src/core.ts).
`)
	_write_project_file(t, root, "src/styles/theme.css", `
@layer base {
	:root {
		--brand-color: #3b82f6;
	}
	.btn-primary {
		color: var(--brand-color);
	}
}
@keyframes fadeIn {
	from { opacity: 0; }
	to { opacity: 1; }
}
`)
	// Core TS module with depth-2 local helper (B4!), external/builtin imports (I5!), and dynamic import.
	_write_project_file(t, root, "src/core.ts", `
import { readFileSync } from "node:fs";
import { onMount } from "svelte";

export function parseUserConfig(raw: string): string {
	void readFileSync;
	void onMount;
	return raw.trim();
}

export function outerEntry(x: string): string {
	const localHelper = (s: string) => parseUserConfig(s);
	return localHelper(x);
}

export async function loadPlugin(name: string) {
	return import(name);
}
`)
	_write_project_file(t, root, "src/broken.ts", `
import { missing } from "./does-not-exist";
export function broken( {
	return missing;
`)
	_write_project_file(t, root, "src/core.test.ts", `
import { outerEntry } from "./core";
outerEntry("hello");
`)
	_write_project_file(t, root, "src/components/HelperChip.svelte", `
<script lang="ts">
	let { label = "ok" } = $props();
</script>
<span>{label}</span>
`)
	_write_project_file(t, root, "src/components/CounterIsland.svelte", `
<script module lang="ts">
	export function resetCounter(): number {
		return 0;
	}
</script>
<script lang="ts">
	import HelperChip from "./HelperChip.svelte";
	import { outerEntry } from "../core";
	let { initial = 0 } = $props();
	export let title = "Counter";
	const display = outerEntry(title);
</script>
{#snippet badge(n: number)}
	<strong>{n}</strong>
{/snippet}
<HelperChip label={display} />
<div>{initial}</div>
<style>
	:root { --island-bg: #fff; }
	div { background: var(--island-bg); }
</style>
`)
	_write_project_file(t, root, "src/pages/index.astro", `---
import CounterIsland from "../components/CounterIsland.svelte";
export interface Props {
	heading: string;
}
---
<main>
	<CounterIsland />
</main>
`)

	opts := Map_Options{
		project_root       = root,
		include_locals     = false,
		has_include_locals = true,
	}
	res, err := sync_workspace(opts, context.allocator)
	testing.expect_value(t, err, Map_Error.None)

	// Caveats check (Red-Team I5!):
	// - `node:fs` and `svelte` are `node_builtin`/`external_pkg`, NOT `unresolved_edges`!
	// - Only `./does-not-exist` in `broken.ts` is an `unresolved_edges`!
	testing.expect_value(t, res.caveats.unresolved_edges, i64(1))
	testing.expect_value(t, res.caveats.dynamic_imports, i64(1))
	testing.expect(t, res.caveats.parse_errors >= 1)

	{
		db := _open_test_db_ro(t, root)
		defer _ = sqlite.close(&db)

		// Verify `node:fs` is `node_builtin` and `svelte` is `external_pkg`.
		node_cnt, _ := _query_single_i64(t, &db, "SELECT COUNT(*) FROM edges WHERE specifier = 'node:fs' AND target_kind = 'node_builtin';")
		ext_cnt, _ := _query_single_i64(t, &db, "SELECT COUNT(*) FROM edges WHERE specifier = 'svelte' AND target_kind = 'external_pkg';")
		testing.expect_value(t, node_cnt, i64(1))
		testing.expect_value(t, ext_cnt, i64(1))

		// Svelte 5 `<script module>` real ES export vs `<script>` `$props()` / `export let` NOT ES exports!
		mod_exp, _ := _query_single_i64(t, &db, "SELECT COUNT(*) FROM symbols WHERE name = 'resetCounter' AND export_name = 'resetCounter';")
		testing.expect_value(t, mod_exp, i64(1))

		prop_not_exp, _ := _query_single_i64(t, &db, "SELECT COUNT(*) FROM symbols WHERE name IN ('initial','title') AND kind = 'prop' AND export_name IS NULL;")
		testing.expect_value(t, prop_not_exp, i64(2))

		snippet_cnt, _ := _query_single_i64(t, &db, "SELECT COUNT(*) FROM symbols WHERE name = 'badge' AND kind = 'snippet';")
		testing.expect_value(t, snippet_cnt, i64(1))

		// `<HelperChip />` and `<CounterIsland />` component_tag refs resolved!
		comp_refs, _ := _query_single_i64(t, &db, "SELECT COUNT(*) FROM refs WHERE kind = 'component_tag' AND dst_symbol_id IS NOT NULL;")
		testing.expect_value(t, comp_refs, i64(2))

		// Astro `export interface Props` is exported with `ns = 'type'`!
		astro_props, _ := _query_single_i64(
			t, &db,
			"SELECT COUNT(*) FROM symbols s JOIN files f ON f.id = s.file_id WHERE f.rel_path = 'src/pages/index.astro' AND s.export_name = 'Props' AND s.ns = 'type';",
		)
		testing.expect_value(t, astro_props, i64(1))

		// CSS `--brand-color` + `var(--brand-color)` exact local ref + `@keyframes fadeIn` + `@layer base`!
		css_var_ref, _ := _query_single_i64(t, &db, "SELECT COUNT(*) FROM refs WHERE kind = 'css_var_ref' AND target_name = '--brand-color' AND dst_symbol_id IS NOT NULL;")
		testing.expect_value(t, css_var_ref, i64(1))
		kf_cnt, _ := _query_single_i64(t, &db, "SELECT COUNT(*) FROM symbols WHERE name = 'fadeIn' AND kind = 'keyframe';")
		testing.expect_value(t, kf_cnt, i64(1))

		// Markdown headings hierarchy (`Architecture` parented under `Web Demo`).
		md_h, _ := _query_single_i64(t, &db, "SELECT COUNT(*) FROM symbols WHERE name = 'Architecture' AND kind = 'heading' AND parent_id IS NOT NULL;")
		testing.expect_value(t, md_h, i64(1))
	}

	// Red-Team B4: `callers` depth-2 on `parseUserConfig` MUST reach `outerEntry` through `localHelper` even with `include_locals = false`!
	{
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		cerr := run_callers(strings.to_writer(&b), opts, Callers_Options{
			target    = "parseUserConfig",
			direction = .In,
			depth     = 2,
			format    = .Compact,
		}, context.allocator)
		testing.expect_value(t, cerr, Map_Error.None)
		out := strings.to_string(b)
		testing.expect(t, strings.contains(out, "localHelper"), "depth-1 caller localHelper must be indexed")
		testing.expect(t, strings.contains(out, "outerEntry"), "depth-2 caller outerEntry must be reached via localHelper")
	}

	// `impact` on `src/core.ts` MUST find affected entry `src/pages/index.astro` AND affected test `src/core.test.ts`!
	{
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		ierr := run_impact(strings.to_writer(&b), opts, Impact_Options{
			target = "src/core.ts",
			depth  = 5,
			format = .Compact,
		}, context.allocator)
		testing.expect_value(t, ierr, Map_Error.None)
		out := strings.to_string(b)
		testing.expect(t, strings.contains(out, "src/pages/index.astro"), "impact must include Astro entry page")
		testing.expect(t, strings.contains(out, "src/core.test.ts"), "impact must include test file")
		testing.expect(t, strings.contains(out, "caveats:"), "impact must include caveats summary")
	}
}

// =============================================================================
// Test 4: FTS5 Adversarial Queries (Red-Team B8)
// =============================================================================

@(test)
test_fts5_adversarial_queries :: proc(t: ^testing.T) {
	root := _make_temp_project(t, "mimir-map-fts-*")
	defer {
		_ = os.remove_all(root)
		delete(root, context.allocator)
	}

	_write_project_file(t, root, "src/config.ts", `
export function parseUserConfig(input: string): string { return input; }
export function foo_bar_baz(): number { return 1; }
`)
	opts := Map_Options{project_root = root}
	_, serr := sync_workspace(opts, context.allocator)
	testing.expect_value(t, serr, Map_Error.None)

	// Adversarial strings must NEVER error or crash!
	adversarial := [?]string{
		"foo-bar",
		"std::vec",
		"NOT",
		"a*b",
		`"unclosed`,
		`(((`,
		`""`,
		`AND OR NEAR`,
		`!@#$%^&*()`,
	}
	for q in adversarial {
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		ferr := run_find(strings.to_writer(&b), opts, Find_Options{
			query  = q,
			format = .Compact,
		}, context.allocator)
		testing.expect_value(t, ferr, Map_Error.None)
	}

	// camelCase `parseUserConfig` MUST be matched by `"user config"` via FTS5!
	{
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		ferr := run_find(strings.to_writer(&b), opts, Find_Options{
			query  = "user config",
			format = .Compact,
		}, context.allocator)
		testing.expect_value(t, ferr, Map_Error.None)
		testing.expect(t, strings.contains(strings.to_string(b), "parseUserConfig"))
	}
}

// =============================================================================
// Test 5: `mimir map sql` Security Red-Team Tests
// =============================================================================

@(test)
test_sql_security_redteam :: proc(t: ^testing.T) {
	root := _make_temp_project(t, "mimir-map-sql-*")
	defer {
		_ = os.remove_all(root)
		delete(root, context.allocator)
	}

	_write_project_file(t, root, "src/util.ts", `export function parseAlpha(): number { return 1; }`)
	opts := Map_Options{project_root = root}
	_, serr := sync_workspace(opts, context.allocator)
	testing.expect_value(t, serr, Map_Error.None)

	// 1. Memory exhaustion probes (`zeroblob`, `printf`, exponential CTE `s||s`) MUST fail cleanly!
	mem_probes := [?]string{
		"SELECT zeroblob(1000000000)",
		"SELECT printf('%999999999s', '')",
		"WITH RECURSIVE r(s) AS (SELECT 'aaaaaaaaaa' UNION ALL SELECT s||s FROM r) SELECT MAX(length(s)) FROM r",
	}
	for q in mem_probes {
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		err := run_sql(strings.to_writer(&b), opts, Sql_Options{
			query      = q,
			timeout_ms = 500,
			limit      = 10,
			format     = .Compact,
		}, context.allocator)
		testing.expect(t, err == .SQL_Error || err == .SQL_Timeout || err == .SQL_Denied, "DoS SQL probe must be blocked")
	}

	// 2. Mutation / ATTACH / PRAGMA / Multi-statement injection MUST return `.SQL_Denied`!
	denied_probes := [?]string{
		"INSERT INTO meta(key, value) VALUES('x','y')",
		"DELETE FROM files",
		"ATTACH DATABASE '/tmp/mimir_pwn.db' AS pwn",
		"PRAGMA writable_schema = ON",
		"SELECT 1; DROP TABLE files",
	}
	for q in denied_probes {
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		err := run_sql(strings.to_writer(&b), opts, Sql_Options{
			query      = q,
			timeout_ms = 500,
			format     = .Compact,
		}, context.allocator)
		testing.expect_value(t, err, Map_Error.SQL_Denied)
	}

	// 3. Valid `SELECT` + `fts_symbols MATCH` MUST succeed (proves `PRAGMA data_version` works internally)!
	{
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		err := run_sql(strings.to_writer(&b), opts, Sql_Options{
			query  = `SELECT s.name, f.rel_path FROM fts_symbols fts JOIN symbols s ON s.id = fts.rowid JOIN files f ON f.id = s.file_id WHERE fts.search_tokens MATCH '"parse"*'`,
			format = .Json,
		}, context.allocator)
		testing.expect_value(t, err, Map_Error.None)
		out := strings.to_string(b)
		testing.expect(t, strings.contains(out, "parseAlpha"))
		_assert_valid_jsonl(t, out)
	}
}

// =============================================================================
// Test 6: `.mimir/cache/.gitignore` Auto-Creation & Self-Exclusion
// =============================================================================

@(test)
test_cache_gitignore_and_self_exclusion :: proc(t: ^testing.T) {
	root := _make_temp_project(t, "mimir-map-cache-*")
	defer {
		_ = os.remove_all(root)
		delete(root, context.allocator)
	}

	_write_project_file(t, root, "src/index.ts", `export const ok = true;`)

	opts := Map_Options{
		project_root          = root,
		respect_gitignore     = false,
		has_respect_gitignore = true,
	}
	res, err := sync_workspace(opts, context.allocator)
	testing.expect_value(t, err, Map_Error.None)
	testing.expect_value(t, res.total_files, i64(1))

	// `.mimir/cache/.gitignore` MUST exist with exact content `"*\n"`.
	gi_path, ok := _join_path_alloc(root, ".mimir/cache/.gitignore", context.allocator)
	testing.expect(t, ok)
	defer delete(gi_path, context.allocator)
	gi_bytes, rerr := os.read_entire_file(gi_path, context.allocator)
	testing.expect_value(t, rerr, nil)
	defer delete(gi_bytes, context.allocator)
	testing.expect_value(t, string(gi_bytes), "*\n")

	// Project root `.gitignore` MUST NOT be created!
	root_gi, ok2 := _join_path_alloc(root, ".gitignore", context.allocator)
	testing.expect(t, ok2)
	defer delete(root_gi, context.allocator)
	testing.expect(t, !os.exists(root_gi))

	// Even on a second sync with `respect_gitignore = false`, `.mimir/cache/` is NEVER indexed!
	_write_project_file(t, root, ".mimir/cache/stray.ts", `export const bad = 1;`)
	res2, err2 := sync_workspace(opts, context.allocator)
	testing.expect_value(t, err2, Map_Error.None)
	testing.expect_value(t, res2.total_files, i64(1))
}

// =============================================================================
// Test 7: Compact + Strict RFC 8259 JSONL Output Validation Across All Commands
// =============================================================================

@(test)
test_all_commands_compact_and_strict_jsonl :: proc(t: ^testing.T) {
	root := _make_temp_project(t, "mimir-map-fmt-*")
	defer {
		_ = os.remove_all(root)
		delete(root, context.allocator)
	}

	_write_project_file(t, root, "src/lib.ts", `
/** Escapes "quotes" and \slashes\ cleanly. */
export function greet(name: string): string {
	return "hi " + name;
}
`)
	_write_project_file(t, root, "src/index.ts", `
import { greet } from "./lib";
export function main(): string {
	return greet("world");
}
`)

	opts := Map_Options{project_root = root}

	// Status before index (non-mutating: must NOT create DB!).
	{
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		err := run_status(strings.to_writer(&b), opts, Status_Options{format = .Json}, context.allocator)
		testing.expect_value(t, err, Map_Error.None)
		_assert_valid_jsonl(t, strings.to_string(b))
		db_p, _ := _join_path_alloc(root, ".mimir/cache/index.v1.sqlite", context.allocator)
		defer delete(db_p, context.allocator)
		testing.expect(t, !os.exists(db_p), "status must be non-mutating")
	}

	// Overview (JSON + Compact)
	for fmt_mode in ([?]Output_Format{.Json, .Compact}) {
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		err := run_overview(strings.to_writer(&b), opts, Overview_Options{format = fmt_mode}, context.allocator)
		testing.expect_value(t, err, Map_Error.None)
		if fmt_mode == .Json {
			_assert_valid_jsonl(t, strings.to_string(b))
		}
	}

	// Outline (JSON + Compact)
	for fmt_mode in ([?]Output_Format{.Json, .Compact}) {
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		err := run_outline(strings.to_writer(&b), opts, Outline_Options{target = "src/lib.ts", format = fmt_mode}, context.allocator)
		testing.expect_value(t, err, Map_Error.None)
		if fmt_mode == .Json {
			_assert_valid_jsonl(t, strings.to_string(b))
		}
	}

	// Find (JSON + Compact)
	for fmt_mode in ([?]Output_Format{.Json, .Compact}) {
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		err := run_find(strings.to_writer(&b), opts, Find_Options{query = "greet", format = fmt_mode}, context.allocator)
		testing.expect_value(t, err, Map_Error.None)
		if fmt_mode == .Json {
			_assert_valid_jsonl(t, strings.to_string(b))
		}
	}

	// Refs (JSON + Compact, by `file#qualname` and `file:line`)
	for fmt_mode in ([?]Output_Format{.Json, .Compact}) {
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		err := run_refs(strings.to_writer(&b), opts, Refs_Options{target = "src/lib.ts#greet", include_heuristic = true, format = fmt_mode}, context.allocator)
		testing.expect_value(t, err, Map_Error.None)
		if fmt_mode == .Json {
			_assert_valid_jsonl(t, strings.to_string(b))
		}
	}

	// Callers (JSON)
	{
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		err := run_callers(strings.to_writer(&b), opts, Callers_Options{target = "src/lib.ts:3", direction = .In, depth = 2, format = .Json}, context.allocator)
		testing.expect_value(t, err, Map_Error.None)
		_assert_valid_jsonl(t, strings.to_string(b))
	}

	// Impact (JSON)
	{
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		err := run_impact(strings.to_writer(&b), opts, Impact_Options{target = "src/lib.ts", format = .Json}, context.allocator)
		testing.expect_value(t, err, Map_Error.None)
		_assert_valid_jsonl(t, strings.to_string(b))
	}

	// Rebuild (JSON)
	{
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		err := run_rebuild(strings.to_writer(&b), opts, Rebuild_Options{format = .Json}, context.allocator)
		testing.expect_value(t, err, Map_Error.None)
		_assert_valid_jsonl(t, strings.to_string(b))
	}

	// Status after index (clean)
	{
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		err := run_status(strings.to_writer(&b), opts, Status_Options{format = .Json}, context.allocator)
		testing.expect_value(t, err, Map_Error.None)
		out := strings.to_string(b)
		testing.expect(t, strings.contains(out, `"stale":false`))
		_assert_valid_jsonl(t, out)
	}
}

// =============================================================================
// Test 8: Concurrent Multi-Thread Cold Sync & Binary/Large File Skipping
// =============================================================================

@(test)
test_concurrent_sync_and_skip_large_binary :: proc(t: ^testing.T) {
	root := _make_temp_project(t, "mimir-map-conc-*")
	defer {
		_ = os.remove_all(root)
		delete(root, context.allocator)
	}

	_write_project_file(t, root, "src/a.ts", `export function a() { return 1; }`)
	_write_project_file(t, root, "src/b.ts", `import { a } from "./a"; export function b() { return a(); }`)
	// Binary file with NUL bytes in header.
	_write_project_file(t, root, "src/bin.dat", "ABC\x00DEF\x00123")
	// Oversized file (> max_file_size = 2048).
	big_buf := make([]u8, 4096, context.allocator)
	defer delete(big_buf, context.allocator)
	for i in 0 ..< len(big_buf) {
		big_buf[i] = 'a'
	}
	_write_project_file(t, root, "src/big.ts", string(big_buf))

	Worker_Data :: struct {
		root: string,
		err:  Map_Error,
	}
	workers: [4]Worker_Data
	threads: [4]^thread.Thread
	for i in 0 ..< 4 {
		workers[i] = Worker_Data{root = root}
		threads[i] = thread.create_and_start_with_data(&workers[i], proc(data: rawptr) {
			wd := (^Worker_Data)(data)
			opts := Map_Options{
				project_root  = wd.root,
				max_file_size = 2048,
			}
			_, wd.err = sync_workspace(opts, context.allocator)
		})
	}
	for i in 0 ..< 4 {
		thread.join(threads[i])
		thread.destroy(threads[i])
		testing.expect_value(t, workers[i].err, Map_Error.None)
	}

	opts := Map_Options{project_root = root, max_file_size = 2048}
	res, err := sync_workspace(opts, context.allocator)
	testing.expect_value(t, err, Map_Error.None)
	testing.expect_value(t, res.caveats.skipped_binary, i64(1))
	testing.expect_value(t, res.caveats.skipped_large, i64(1))
}

@(test)
test_schema_smoke :: proc(t: ^testing.T) {
	db, rc := sqlite.open(":memory:", sqlite.Open_Flags{.Read_Write, .Create, .Memory, .Ex_Res_Code}, context.allocator)
	testing.expect_value(t, rc, sqlite.Result_Code.OK)
	defer _ = sqlite.close(&db)
	src := _init_schema(&db, context.allocator)
	if src != .OK {
		log.errorf("init_schema failed: rc=%v msg=%s", src, sqlite.errmsg(&db))
	}
	testing.expect_value(t, src, sqlite.Result_Code.OK)
}

// Keep `io` referenced cleanly.
@(private = "file")
_unused_io_check :: proc(w: io.Writer) {
	_ = w
}
