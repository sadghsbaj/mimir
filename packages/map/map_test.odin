package mimir_map

import "core:fmt"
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
import workspace "../workspace"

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
	db_p, ok := _join_path_alloc(root, ".mimir/cache/map/index.v1.sqlite", context.allocator)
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
		db_p, _ := _join_path_alloc(root, ".mimir/cache/map/index.v1.sqlite", context.allocator)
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
		db_p, _ := _join_path_alloc(root, ".mimir/cache/map/index.v1.sqlite", context.allocator)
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

// =============================================================================
// Test 9: B4 Indirect Barrel Re-exports & B5 Default + Multi-Export Resolution
// =============================================================================

@(test)
test_b4_b5_indirect_barrels_default_and_multi_export :: proc(t: ^testing.T) {
	root := _make_temp_project(t, "mimir-map-b4b5-*")
	defer {
		_ = os.remove_all(root)
		delete(root, context.allocator)
	}

	// B4: Indirect barrel `import { targetFn as localFn } from "./a"; export { localFn as bar };`
	_write_project_file(t, root, "src/a.ts", `
export function targetFn(x: number): number {
	return x + 1;
}
`)
	_write_project_file(t, root, "src/indirect_barrel.ts", `
import { targetFn as localFn } from "./a";
export { localFn as bar };
`)
	_write_project_file(t, root, "src/use_indirect.ts", `
import { bar } from "./indirect_barrel";
export function callViaIndirect(): number {
	return bar(10);
}
`)

	// B5-1: `function defaultOnly() {} export default defaultOnly;`
	_write_project_file(t, root, "src/default_local.ts", `
function defaultOnly(): number {
	return 7;
}
export default defaultOnly;
`)
	_write_project_file(t, root, "src/call_default_local.ts", `
import myDefaultOnly from "./default_local";
export function invokeDefaultLocal(): number {
	return myDefaultOnly();
}
`)

	// B5-2: `import { X } from "./x"; export default X;` barrel chain
	_write_project_file(t, root, "src/x.ts", `
export function origX(): number {
	return 9;
}
`)
	_write_project_file(t, root, "src/x_default_barrel.ts", `
import { origX } from "./x";
export default origX;
`)
	_write_project_file(t, root, "src/call_x_default.ts", `
import importedX from "./x_default_barrel";
export function invokeReexportedDefault(): number {
	return importedX();
}
`)

	// B5-3: Multi-export local symbol: named + aliased + default!
	_write_project_file(t, root, "src/multi.ts", `
export function multiFn(): number {
	return 42;
}
export { multiFn as multiAlias, multiFn as default };
`)
	_write_project_file(t, root, "src/call_multi_named.ts", `
import { multiFn } from "./multi";
export function callerNamed(): number { return multiFn(); }
`)
	_write_project_file(t, root, "src/call_multi_alias.ts", `
import { multiAlias } from "./multi";
export function callerAlias(): number { return multiAlias(); }
`)
	_write_project_file(t, root, "src/call_multi_default.ts", `
import defMulti from "./multi";
export function callerDefault(): number { return defMulti(); }
`)

	opts := Map_Options{project_root = root}
	_, serr := sync_workspace(opts, context.allocator)
	testing.expect_value(t, serr, Map_Error.None)

	// B4: `refs`, `callers`, and `impact` on `targetFn` reach `use_indirect.ts#callViaIndirect`!
	{
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		err := run_refs(strings.to_writer(&b), opts, Refs_Options{target = "targetFn", format = .Compact}, context.allocator)
		testing.expect_value(t, err, Map_Error.None)
		testing.expect(t, strings.contains(strings.to_string(b), "src/use_indirect.ts"), "indirect barrel ref must resolve to targetFn")
	}
	{
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		err := run_callers(strings.to_writer(&b), opts, Callers_Options{target = "targetFn", direction = .In, depth = 2, format = .Compact}, context.allocator)
		testing.expect_value(t, err, Map_Error.None)
		testing.expect(t, strings.contains(strings.to_string(b), "callViaIndirect"), "indirect barrel caller must resolve to targetFn")
	}
	{
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		err := run_impact(strings.to_writer(&b), opts, Impact_Options{target = "targetFn", depth = 4, format = .Compact}, context.allocator)
		testing.expect_value(t, err, Map_Error.None)
		testing.expect(t, strings.contains(strings.to_string(b), "src/use_indirect.ts"), "impact must transitively reach use_indirect.ts")
	}

	// B5-1: `refs defaultOnly` & `callers defaultOnly` resolve UNAMBIGUOUSLY (not Ambiguous_Target!)
	// and include `call_default_local.ts#invokeDefaultLocal`!
	{
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		err := run_refs(strings.to_writer(&b), opts, Refs_Options{target = "defaultOnly", format = .Compact}, context.allocator)
		testing.expect_value(t, err, Map_Error.None)
		testing.expect(t, strings.contains(strings.to_string(b), "src/call_default_local.ts"), "default-export local ident must capture cross-file default ref")
	}
	{
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		err := run_callers(strings.to_writer(&b), opts, Callers_Options{target = "defaultOnly", direction = .In, depth = 2, format = .Compact}, context.allocator)
		testing.expect_value(t, err, Map_Error.None)
		testing.expect(t, strings.contains(strings.to_string(b), "invokeDefaultLocal"), "default-export local ident must capture cross-file default caller")
	}

	// B5-2: `import { origX } from "./x"; export default origX;` resolves callers to `origX` cleanly!
	{
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		err := run_callers(strings.to_writer(&b), opts, Callers_Options{target = "origX", direction = .In, depth = 2, format = .Compact}, context.allocator)
		testing.expect_value(t, err, Map_Error.None)
		testing.expect(t, strings.contains(strings.to_string(b), "invokeReexportedDefault"), "default barrel re-export must reach origX")
	}

	// B5-3: `refs multiFn` & `callers multiFn` resolve unambiguously and capture ALL 3 callers (named, aliased, default)!
	{
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		err := run_refs(strings.to_writer(&b), opts, Refs_Options{target = "multiFn", format = .Compact}, context.allocator)
		testing.expect_value(t, err, Map_Error.None)
		out := strings.to_string(b)
		testing.expect(t, strings.contains(out, "src/call_multi_named.ts"), "multiFn refs must include named importer")
		testing.expect(t, strings.contains(out, "src/call_multi_alias.ts"), "multiFn refs must include aliased importer")
		testing.expect(t, strings.contains(out, "src/call_multi_default.ts"), "multiFn refs must include default importer")
	}
	{
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		err := run_callers(strings.to_writer(&b), opts, Callers_Options{target = "multiFn", direction = .In, depth = 2, format = .Compact}, context.allocator)
		testing.expect_value(t, err, Map_Error.None)
		out := strings.to_string(b)
		testing.expect(t, strings.contains(out, "callerNamed"), "multiFn callers must include callerNamed")
		testing.expect(t, strings.contains(out, "callerAlias"), "multiFn callers must include callerAlias")
		testing.expect(t, strings.contains(out, "callerDefault"), "multiFn callers must include callerDefault")
	}
}

// =============================================================================
// Test 10: M8 Anonymous `export default` Enclosing Attribution
// =============================================================================

@(test)
test_m8_anonymous_export_default_enclosing :: proc(t: ^testing.T) {
	root := _make_temp_project(t, "mimir-map-m8-*")
	defer {
		_ = os.remove_all(root)
		delete(root, context.allocator)
	}

	_write_project_file(t, root, "src/helper.ts", `
export function helperA(): number { return 1; }
export function helperB(): number { return 2; }
export function helperC(): number { return 3; }
`)
	_write_project_file(t, root, "src/def_arrow.ts", `
import { helperA } from "./helper";
export default () => helperA();
`)
	_write_project_file(t, root, "src/def_fn.ts", `
import { helperB } from "./helper";
export default function() { return helperB(); }
`)
	_write_project_file(t, root, "src/def_class.ts", `
import { helperC } from "./helper";
export default class {
	m() { return helperC(); }
}
`)

	opts := Map_Options{project_root = root}
	_, serr := sync_workspace(opts, context.allocator)
	testing.expect_value(t, serr, Map_Error.None)

	// None of these calls should be attributed to `<module>`!
	for tc in ([?]struct{ target, expected: string }{
		{"helperA", "default"},
		{"helperB", "default"},
		{"helperC", "default.m"},
	}) {
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		err := run_refs(strings.to_writer(&b), opts, Refs_Options{target = tc.target, format = .Compact}, context.allocator)
		testing.expect_value(t, err, Map_Error.None)
		out := strings.to_string(b)
		testing.expect(t, !strings.contains(out, "in <module>"), "anonymous default export call must NOT be attributed to <module>")
		testing.expect(t, strings.contains(out, tc.expected), "anonymous default export call must be attributed to default export symbol")
	}
}

// =============================================================================
// Test 11: B2 Incremental `import.meta.glob` Add/Delete & B3 Stem-Shadowing
// =============================================================================

@(test)
test_b2_glob_import_and_b3_stem_shadowing_incremental :: proc(t: ^testing.T) {
	root := _make_temp_project(t, "mimir-map-b2b3-*")
	defer {
		_ = os.remove_all(root)
		delete(root, context.allocator)
	}

	// B2 setup: glob with positive + negative pattern!
	_write_project_file(t, root, "src/loader.ts", `
export const plugins = import.meta.glob(["./plugins/*.ts", "!./plugins/skip.ts"]);
`)
	_write_project_file(t, root, "src/plugins/one.ts", `export const p = 1;`)
	_write_project_file(t, root, "src/plugins/skip.ts", `export const p = 0;`)

	// B3 setup: `src/app.ts` imports `./utils/foo` -> initially resolves to `src/utils/foo/index.ts`.
	_write_project_file(t, root, "src/utils/foo/index.ts", `export function fromIndex(): number { return 1; }`)
	_write_project_file(t, root, "src/app.ts", `
import { fromIndex } from "./utils/foo";
export function run(): number { return fromIndex(); }
`)

	opts := Map_Options{project_root = root}
	res1, err1 := sync_workspace(opts, context.allocator)
	testing.expect_value(t, err1, Map_Error.None)
	testing.expect_value(t, res1.caveats.unresolved_edges, i64(0))

	{
		db := _open_test_db_ro(t, root)
		defer _ = sqlite.close(&db)
		// Initially only `one.ts` matches glob (`skip.ts` excluded).
		glob_cnt, _ := _query_single_i64(t, &db, "SELECT COUNT(*) FROM edges WHERE kind = 'glob_import' AND dst_file_id IS NOT NULL;")
		testing.expect_value(t, glob_cnt, i64(1))

		// Initially `./utils/foo` points to `src/utils/foo/index.ts`.
		idx_edge, _ := _query_single_i64(
			t, &db,
			"SELECT COUNT(*) FROM edges e JOIN files d ON d.id = e.dst_file_id WHERE e.specifier = './utils/foo' AND d.rel_path = 'src/utils/foo/index.ts';",
		)
		testing.expect_value(t, idx_edge, i64(1))
	}

	// Incremental ADD: add `src/plugins/two.ts` AND add shadowing file `src/utils/foo.ts`!
	_write_project_file(t, root, "src/plugins/two.ts", `export const p = 2;`, 5)
	_write_project_file(t, root, "src/utils/foo.ts", `export function fromFile(): number { return 2; }`, 5)

	res2, err2 := sync_workspace(opts, context.allocator)
	testing.expect_value(t, err2, Map_Error.None)
	testing.expect(t, !res2.rebuilt)
	testing.expect_value(t, res2.caveats.unresolved_edges, i64(0))

	{
		db := _open_test_db_ro(t, root)
		defer _ = sqlite.close(&db)
		// B2: `glob_import` now matches BOTH `one.ts` and `two.ts` (still excluding `skip.ts`)!
		glob_cnt, _ := _query_single_i64(t, &db, "SELECT COUNT(*) FROM edges WHERE kind = 'glob_import' AND target_kind = 'workspace_file' AND dst_file_id IS NOT NULL;")
		testing.expect_value(t, glob_cnt, i64(2))

		// B3: `./utils/foo` from `src/app.ts` re-resolved to `src/utils/foo.ts` (stem shadowed `src/utils/foo/index.ts`)!
		shadow_edge, _ := _query_single_i64(
			t, &db,
			"SELECT COUNT(*) FROM edges e JOIN files d ON d.id = e.dst_file_id WHERE e.specifier = './utils/foo' AND d.rel_path = 'src/utils/foo.ts';",
		)
		testing.expect_value(t, shadow_edge, i64(1))
	}

	// Incremental DELETE: delete `src/plugins/two.ts` -> edge removed cleanly WITHOUT becoming `unresolved`!
	_remove_project_file(t, root, "src/plugins/two.ts")
	res3, err3 := sync_workspace(opts, context.allocator)
	testing.expect_value(t, err3, Map_Error.None)
	testing.expect_value(t, res3.caveats.unresolved_edges, i64(0))

	{
		db := _open_test_db_ro(t, root)
		defer _ = sqlite.close(&db)
		glob_cnt, _ := _query_single_i64(t, &db, "SELECT COUNT(*) FROM edges WHERE kind = 'glob_import' AND dst_file_id IS NOT NULL;")
		testing.expect_value(t, glob_cnt, i64(1))
		unres_glob, _ := _query_single_i64(t, &db, "SELECT COUNT(*) FROM edges WHERE kind = 'glob_import' AND target_kind = 'unresolved';")
		testing.expect_value(t, unres_glob, i64(0))
	}
}

// =============================================================================
// Test 12: M9 Catch-All `tsconfig.paths`, M10 LIKE Escaping, M11 `file:line:col`, M13 Manifests
// =============================================================================

@(test)
test_m9_m10_m11_m13_paths_like_col_and_manifests :: proc(t: ^testing.T) {
	root := _make_temp_project(t, "mimir-map-m9m13-*")
	defer {
		_ = os.remove_all(root)
		delete(root, context.allocator)
	}

	// M9: Catch-all `"*": ["types/*"]` in tsconfig.json
	_write_project_file(t, root, "tsconfig.base.json", `{
  "compilerOptions": {
    "baseUrl": ".",
    "paths": {
      "*": ["types/*"]
    }
  }
}`)
	_write_project_file(t, root, "tsconfig.json", `{"extends": "./tsconfig.base.json"}`)
	_write_project_file(t, root, "package.json", `{"name": "root-ws", "workspaces": ["packages/*"]}`)
	_write_project_file(t, root, "packages/sub/package.json", `{"name": "@ws/sub"}`)
	_write_project_file(t, root, "packages/sub/tsconfig.json", `{"extends": "../../tsconfig.base.json"}`)
	_write_project_file(t, root, "types/localmod.d.ts", `export declare function localTyped(): void;`)
	_write_project_file(t, root, "src/my_pkg/a.ts", `
import { localTyped } from "localmod";
import React from "react";
export const firstDecl = 1; export const secondDecl = 2;
export function _under_helper() { void localTyped; void React; return firstDecl + secondDecl; }
`)
	_write_project_file(t, root, "src/myXpkg/b.ts", `
export function shouldNotMatchMyPkg() { return 0; }
export function XunderXhelper() { return 1; }
`)

	opts := Map_Options{project_root = root}
	res, err := sync_workspace(opts, context.allocator)
	testing.expect_value(t, err, Map_Error.None)
	testing.expect_value(t, res.caveats.unresolved_edges, i64(0))

	{
		db := _open_test_db_ro(t, root)
		defer _ = sqlite.close(&db)

		// M9: `localmod` resolves internally to `types/localmod.d.ts`, while `react` is `.External_Pkg`!
		loc_cnt, _ := _query_single_i64(
			t, &db,
			"SELECT COUNT(*) FROM edges e JOIN files d ON d.id = e.dst_file_id WHERE e.specifier = 'localmod' AND d.rel_path = 'types/localmod.d.ts' AND e.target_kind = 'workspace_file';",
		)
		react_cnt, _ := _query_single_i64(t, &db, "SELECT COUNT(*) FROM edges WHERE specifier = 'react' AND target_kind = 'external_pkg';")
		testing.expect_value(t, loc_cnt, i64(1))
		testing.expect_value(t, react_cnt, i64(1))

		// M13: No duplicate manifests with absolute paths!
		abs_man, _ := _query_single_i64(t, &db, "SELECT COUNT(*) FROM manifests WHERE rel_path LIKE '/%';")
		testing.expect_value(t, abs_man, i64(0))
		sub_pj, _ := _query_single_i64(t, &db, "SELECT COUNT(*) FROM manifests WHERE rel_path = 'packages/sub/package.json';")
		testing.expect_value(t, sub_pj, i64(1))
	}

	// M10: `outline src/my_pkg` MUST NOT match `src/myXpkg/b.ts` (`_` escaped literally)!
	{
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		oerr := run_outline(strings.to_writer(&b), opts, Outline_Options{target = "src/my_pkg", format = .Compact}, context.allocator)
		testing.expect_value(t, oerr, Map_Error.None)
		out := strings.to_string(b)
		testing.expect(t, strings.contains(out, "src/my_pkg/a.ts"))
		testing.expect(t, !strings.contains(out, "src/myXpkg/b.ts"), "LIKE must escape '_' so src/my_pkg does not match src/myXpkg")
	}

	// M10: `find _under` prefix MUST NOT match `XunderXhelper`!
	{
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		ferr := run_find(strings.to_writer(&b), opts, Find_Options{query = "_under", format = .Compact}, context.allocator)
		testing.expect_value(t, ferr, Map_Error.None)
		out := strings.to_string(b)
		testing.expect(t, strings.contains(out, "_under_helper"))
		testing.expect(t, !strings.contains(out, "XunderXhelper"), "LIKE prefix must escape '_'")
	}

	// M11: Single-line multi-declaration `file:line:col` picks the exact declaration at that column!
	// Line 4: `export const firstDecl = 1; export const secondDecl = 2;`
	// `firstDecl` is around col 14..26; `secondDecl` is around col 42..55.
	{
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		rerr := run_refs(strings.to_writer(&b), opts, Refs_Options{target = "src/my_pkg/a.ts:4:45", format = .Compact}, context.allocator)
		testing.expect_value(t, rerr, Map_Error.None)
		out := strings.to_string(b)
		testing.expect(t, strings.contains(out, "secondDecl"), "file:line:col must resolve secondDecl at col 45, not firstDecl")
		testing.expect(t, !strings.contains(out, "target: src/my_pkg/a.ts:4 [const] firstDecl"))
	}
}

// =============================================================================
// Test 13: B6 JSON Escaping (BLOB, Invalid UTF-8, Ambiguous Candidates) & M7 Token Leak
// =============================================================================

@(test)
test_b6_json_blob_utf8_ambiguous_and_m7_zero_tokens :: proc(t: ^testing.T) {
	// M7: 0-token `build_search_tokens` must NOT leak under `ODIN_TEST_FAIL_ON_BAD_MEMORY=true`!
	toks := build_search_tokens("!!!", "---", "...", "///", context.allocator)
	testing.expect_value(t, toks, "")

	// B6: `_write_json_string` replaces invalid UTF-8 with `\uFFFD` and parses strictly as RFC 8259 JSON!
	{
		raw_bad := [?]u8{'o', 'k', 0xff, 0xfe, '"', '\\', '\n', 'z'}
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		_ = _write_json_string(strings.to_writer(&b), string(raw_bad[:]))
		out := strings.to_string(b)
		testing.expect(t, strings.contains(out, `\uFFFD`))
		_assert_valid_jsonl(t, out)
	}

	// B6: `_write_ambiguous_candidates` properly escapes quotes & backslashes in paths/qualnames!
	{
		cands := [?] _Resolved_Symbol{
			{rel_path = `src/a"b\c.ts`, qualname = `foo"bar`, kind = "fn", start_line = 3},
			{rel_path = `src/other.ts`, qualname = `foo"bar`, kind = "fn", start_line = 9},
		}
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		_write_ambiguous_candidates(strings.to_writer(&b), cands[:], .Json)
		_assert_valid_jsonl(t, strings.to_string(b))
	}

	// B6: `run_sql` with `SELECT X'fffe'` produces valid JSON (no raw invalid UTF-8 bytes)!
	root := _make_temp_project(t, "mimir-map-b6sql-*")
	defer {
		_ = os.remove_all(root)
		delete(root, context.allocator)
	}
	_write_project_file(t, root, "src/a.ts", `export const x = 1;`)
	opts := Map_Options{project_root = root}

	{
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		err := run_sql(strings.to_writer(&b), opts, Sql_Options{
			query  = "SELECT X'fffe' AS bin_val",
			format = .Json,
		}, context.allocator)
		testing.expect_value(t, err, Map_Error.None)
		out := strings.to_string(b)
		testing.expect(t, strings.contains(out, "X'fffe'"))
		_assert_valid_jsonl(t, out)
	}
}

// =============================================================================
// Test 14: B1 `meta.generation` Conflict Retry, M12 `ambiguous_reexports` Clear,
//          M14 Computed Keys / Generic Constraints / Vanished File Cleanup
// =============================================================================

@(test)
test_b1_retry_m12_ambig_clear_and_m14_refs_vanish :: proc(t: ^testing.T) {
	root := _make_temp_project(t, "mimir-map-b1m12m14-*")
	defer {
		_ = os.remove_all(root)
		delete(root, context.allocator)
	}

	// M14: Computed object key + generic constraint/default refs!
	_write_project_file(t, root, "src/defs.ts", `
export const MY_KEY = "k";
export interface BaseItem { id: string; }
export interface DefaultItem extends BaseItem { tag: string; }
`)
	_write_project_file(t, root, "src/usage.ts", `
import { MY_KEY, BaseItem, DefaultItem } from "./defs";
export function makeBox<T extends BaseItem = DefaultItem>(val: T) {
	return { [MY_KEY]: val };
}
`)

	// M12: Ambiguous multi-star re-export that we will later resolve via edit!
	_write_project_file(t, root, "src/d1.ts", `export const dupSym = 1;`)
	_write_project_file(t, root, "src/d2.ts", `export const dupSym = 2;`)
	_write_project_file(t, root, "src/bar.ts", `export * from "./d1"; export * from "./d2";`)
	_write_project_file(t, root, "src/use_bar.ts", `import { dupSym } from "./bar"; export const v = dupSym;`)

	// Extra file for B1 retry & M14 vanished file tests.
	_write_project_file(t, root, "src/keep.ts", `export const keepVal = 10;`)
	_write_project_file(t, root, "src/vanish.ts", `export const vanishVal = 20;`)

	opts := Map_Options{project_root = root}
	res1, err1 := sync_workspace(opts, context.allocator)
	testing.expect_value(t, err1, Map_Error.None)
	testing.expect(t, res1.caveats.ambiguous_reexports > 0, "initial ambiguous collision must be > 0")

	// Verify M14: refs exist for `MY_KEY`, `BaseItem`, and `DefaultItem`!
	for target_name in ([?]string{"MY_KEY", "BaseItem", "DefaultItem"}) {
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		rerr := run_refs(strings.to_writer(&b), opts, Refs_Options{target = target_name, format = .Compact}, context.allocator)
		testing.expect_value(t, rerr, Map_Error.None)
		testing.expect(t, strings.contains(strings.to_string(b), "src/usage.ts"), "computed key & generic constraint/default must emit refs")
	}

	// M12: Resolve ambiguity by editing `src/d2.ts` (update, NOT delete!) -> `ambiguous_reexports` MUST clear to 0!
	_write_project_file(t, root, "src/d2.ts", `export const uniqueSym = 2;`, 5)
	res2, err2 := sync_workspace(opts, context.allocator)
	testing.expect_value(t, err2, Map_Error.None)
	testing.expect_value(t, res2.caveats.ambiguous_reexports, i64(0))

	// B1 + M14: Simulate `meta.generation` conflict retry directly (with stale `initial_gen`,
	// a `stat_only` job whose DB hash was altered by a competing writer, a deleted file in DB,
	// AND a previously-indexed file that vanished between walk and read)!
	{
		eo, eo_err := _resolve_effective_opts(opts, context.allocator)
		testing.expect_value(t, eo_err, Map_Error.None)
		defer _effective_opts_destroy(&eo, context.allocator)

		// Touch `src/keep.ts` (same content, newer mtime -> initially `stat_only = true`!),
		// and walk BEFORE removing `src/vanish.ts` so `vanish.ts` hits `job.skipped_vanish`!
		_write_project_file(t, root, "src/keep.ts", `export const keepVal = 10;`, 1)
		_write_project_file(t, root, "src/vanish.ts", `export const vanishVal = 21;`, 1)

		skip_dirs := [1]string{eo.cache_dir_rel}
		walk_res, werr := workspace.walk_workspace(workspace.Walk_Options{
			root_dir          = eo.project_root,
			project_root      = eo.project_root,
			skip_rel_dirs     = skip_dirs[:],
			respect_gitignore = true,
			collect_stat      = true,
		}, context.allocator)
		testing.expect_value(t, werr, workspace.Walk_Error.None)
		defer workspace.walk_result_destroy(&walk_res)

		// Now delete `src/vanish.ts` AFTER walk so `_extract_one_job` sees `.Not_Found` -> `skipped_vanish = true`!
		_remove_project_file(t, root, "src/vanish.ts")

		work_a: arena.Arena
		testing.expect_value(t, arena.init(&work_a, {mode = .Growing_VM, reserve_size = 2 * mem.Megabyte}), nil)
		defer arena.destroy(&work_a)
		scr_a: arena.Arena
		testing.expect_value(t, arena.init(&scr_a, {mode = .Growing_VM, reserve_size = 2 * mem.Megabyte}), nil)
		defer arena.destroy(&scr_a)

		env := _discover_workspace_env(&work_a, &scr_a, eo.project_root, walk_res.entries, context.allocator)

		// Load initial DB snapshot before competing writer mutates DB!
		ro_db := _open_test_db_ro(t, root)
		initial_db_files := _load_db_file_stats(&ro_db, &work_a)
		initial_gen, ok_g := _read_meta_i64(&ro_db, "generation")
		testing.expect(t, ok_g)
		_ = sqlite.close(&ro_db)

		initial_diff := _compute_file_diff(&work_a, walk_res.entries, initial_db_files, time.now()._nsec)

		// Simulate competing writer: bump `meta.generation`, delete `src/keep.ts` from DB
		// (so initial `stat_only` job MUST be re-extracted on retry!), and insert a ghost file
		// row that must be deleted via `live_diff.deleted` (testing UAF fix on `deleted_ids`)!
		{
			rw_db, rwc := sqlite.open(eo.db_path, sqlite.Open_Flags{.Read_Write, .No_Follow, .Ex_Res_Code}, context.allocator)
			testing.expect_value(t, rwc, sqlite.Result_Code.OK)
			testing.expect_value(t, _configure_rw_connection(&rw_db, context.allocator), sqlite.Result_Code.OK)
			testing.expect_value(t, sqlite.exec(&rw_db, "DELETE FROM files WHERE rel_path = 'src/keep.ts';", context.allocator), sqlite.Result_Code.OK)
			testing.expect_value(t, sqlite.exec(&rw_db, `INSERT INTO files (rel_path, dir_path, language, size_bytes, mtime_ns, ctime_ns, dev, ino, content_hash) VALUES ('src/ghost.ts', 'src', 'ts', 1, 1, 1, 0, 0, 123);`, context.allocator), sqlite.Result_Code.OK)
			testing.expect(t, _write_meta_i64(&rw_db, "generation", initial_gen + 1))
			testing.expect_value(t, sqlite.close(&rw_db), sqlite.Result_Code.OK)
		}

		// Execute `_incremental_sync_tx` with stale `initial_gen` -> triggers retry loop!
		inc_res, inc_err := _incremental_sync_tx(
			&eo,
			&env,
			walk_res.entries,
			initial_db_files,
			&initial_diff,
			false,
			initial_gen,
			context.allocator,
		)
		testing.expect_value(t, inc_err, Map_Error.None)
		testing.expect_value(t, inc_res.generation, initial_gen + 2)

		// Verify:
		// 1. `src/keep.ts` was re-extracted and restored (not skipped as `stat_only`!)
		// 2. `src/ghost.ts` was deleted cleanly via `live_diff.deleted` (zero UAF!)
		// 3. `src/vanish.ts` was removed from DB via `job.skipped_vanish` (M14!)
		db := _open_test_db_ro(t, root)
		defer _ = sqlite.close(&db)
		keep_sym, _ := _query_single_i64(t, &db, "SELECT COUNT(*) FROM symbols WHERE name = 'keepVal';")
		testing.expect_value(t, keep_sym, i64(1))
		ghost_cnt, _ := _query_single_i64(t, &db, "SELECT COUNT(*) FROM files WHERE rel_path = 'src/ghost.ts';")
		testing.expect_value(t, ghost_cnt, i64(0))
		vanish_cnt, _ := _query_single_i64(t, &db, "SELECT COUNT(*) FROM files WHERE rel_path = 'src/vanish.ts';")
		testing.expect_value(t, vanish_cnt, i64(0))
	}
}

// =============================================================================
// Test 15: True Non-Mutating `Map_Options.no_sync`
// =============================================================================

@(test)
test_no_sync_strict_non_mutating :: proc(t: ^testing.T) {
	root := _make_temp_project(t, "mimir-map-nosync-*")
	defer {
		_ = os.remove_all(root)
		delete(root, context.allocator)
	}

	_write_project_file(t, root, "src/a.ts", `export function beforeEdit(): number { return 1; }`)

	cache_dir, _ := _join_path_alloc(root, ".mimir/cache", context.allocator)
	defer delete(cache_dir, context.allocator)
	db_path, _ := _join_path_alloc(root, ".mimir/cache/map/index.v1.sqlite", context.allocator)
	defer delete(db_path, context.allocator)
	lock_path, _ := _join_path_alloc(root, ".mimir/cache/map/index.v1.lock", context.allocator)
	defer delete(lock_path, context.allocator)

	// 1. When DB is missing: `no_sync = true` MUST return `.Index_Missing` and NEVER create cache dir/DB/lockfile!
	{
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		err := run_overview(
			strings.to_writer(&b),
			Map_Options{project_root = root, no_sync = true},
			Overview_Options{format = .Compact},
			context.allocator,
		)
		testing.expect_value(t, err, Map_Error.Index_Missing)
		testing.expect(t, !os.exists(cache_dir), "no_sync must not create cache dir")
		testing.expect(t, !os.exists(db_path), "no_sync must not create DB")
		testing.expect(t, !os.exists(lock_path), "no_sync must not create lockfile")
	}

	// 2. Build index normally, then edit file on disk + change config (`include_locals = true`).
	res1, serr1 := sync_workspace(Map_Options{project_root = root}, context.allocator)
	testing.expect_value(t, serr1, Map_Error.None)
	gen_before := res1.generation

	_write_project_file(t, root, "src/a.ts", `export function afterEdit(): number { return 2; }`, 1)

	// 3. `no_sync = true` must succeed without bumping `meta.generation` or indexing `afterEdit`!
	{
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		err := run_outline(
			strings.to_writer(&b),
			Map_Options{project_root = root, no_sync = true, include_locals = true, has_include_locals = true},
			Outline_Options{target = "src/a.ts", format = .Compact},
			context.allocator,
		)
		testing.expect_value(t, err, Map_Error.None)
		out := strings.to_string(b)
		testing.expect(t, strings.contains(out, "beforeEdit"), "no_sync must read existing DB snapshot")
		testing.expect(t, !strings.contains(out, "afterEdit"), "no_sync must not sync modified disk file")
	}

	{
		db := _open_test_db_ro(t, root)
		defer _ = sqlite.close(&db)
		gen_after, ok_g := _read_meta_i64(&db, "generation")
		testing.expect(t, ok_g)
		testing.expect_value(t, gen_after, gen_before)
	}
}

// =============================================================================
// Test 16: Native SQL Filters BEFORE `LIMIT ?` (overview, outline, refs)
// =============================================================================

@(test)
test_native_sql_filters_before_limit :: proc(t: ^testing.T) {
	root := _make_temp_project(t, "mimir-map-sqlfilt-*")
	defer {
		_ = os.remove_all(root)
		delete(root, context.allocator)
	}

	_write_project_file(t, root, "src/top.ts", `
export class BigClass {
	m1() { return 1; }
	m2() { return 2; }
	m3() { return 3; }
	m4() { return 4; }
}
export function nextTopFn(): number { return 9; }
`)
	_write_project_file(t, root, "src/deep/nested/sub.ts", `export const deepVal = 1;`)
	_write_project_file(t, root, "src/styles/app.css", `
.hero {
	color: red;
}
`)
	// Refs target & callers: alphabetically earlier file has a `.Read` ref; later file in `src/z_dir` has a `.Call` ref!
	_write_project_file(t, root, "src/a_first.ts", `
import { nextTopFn } from "./top";
export const refOnly = nextTopFn;
`)
	_write_project_file(t, root, "src/z_dir/caller.ts", `
import { nextTopFn } from "../top";
export function runCall(): number {
	return nextTopFn();
}
`)

	opts := Map_Options{project_root = root}
	_, serr := sync_workspace(opts, context.allocator)
	testing.expect_value(t, serr, Map_Error.None)

	// 1. `overview --lang css`: summary + dirs reflect ONLY CSS files!
	{
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		err := run_overview(strings.to_writer(&b), opts, Overview_Options{lang = "css", format = .Json}, context.allocator)
		testing.expect_value(t, err, Map_Error.None)
		out := strings.to_string(b)
		testing.expect(t, strings.contains(out, `"files":1`), "overview --lang css must count only 1 css file")
		testing.expect(t, strings.contains(out, "src/styles"))
		testing.expect(t, !strings.contains(out, "src/deep/nested"))
		_assert_valid_jsonl(t, out)
	}

	// 2. `overview --depth 1`: `dirs` includes `"src"` (depth 1), excludes `"src/deep/nested"` (depth 3) and `"src/styles"` (depth 2)!
	{
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		err := run_overview(strings.to_writer(&b), opts, Overview_Options{depth = 1, format = .Json}, context.allocator)
		testing.expect_value(t, err, Map_Error.None)
		out := strings.to_string(b)
		testing.expect(t, strings.contains(out, `{"type":"dir","path":"src"`))
		testing.expect(t, !strings.contains(out, `{"type":"dir","path":"src/styles"`), "depth=1 must exclude depth-2 dir")
		testing.expect(t, !strings.contains(out, `{"type":"dir","path":"src/deep/nested"`), "depth=1 must exclude depth-3 dir")
		_assert_valid_jsonl(t, out)
	}

	// 3. `outline --depth 1 --limit 2` on `src/top.ts`: `BigClass` has 4 methods (depth 2),
	//    yet depth=1 MUST filter BEFORE LIMIT 2 so BOTH `BigClass` and `nextTopFn` appear!
	{
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		err := run_outline(strings.to_writer(&b), opts, Outline_Options{
			target = "src/top.ts",
			depth  = 1,
			limit  = 2,
			format = .Compact,
		}, context.allocator)
		testing.expect_value(t, err, Map_Error.None)
		out := strings.to_string(b)
		testing.expect(t, strings.contains(out, "BigClass"))
		testing.expect(t, strings.contains(out, "nextTopFn"), "depth=1 must filter before LIMIT 2 so nextTopFn is not crowded out by BigClass methods")
		testing.expect(t, !strings.contains(out, "BigClass.m1"), "depth=1 must exclude depth-2 class methods")
	}

	// 4. `outline --depth 1` on CSS: `.hero` selector is depth 1 and MUST be included!
	{
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		err := run_outline(strings.to_writer(&b), opts, Outline_Options{
			target = "src/styles/app.css",
			depth  = 1,
			format = .Compact,
		}, context.allocator)
		testing.expect_value(t, err, Map_Error.None)
		testing.expect(t, strings.contains(strings.to_string(b), ".hero"), "CSS .hero must be depth 1")
	}

	// 5. `refs --kind call --in src/z_dir --limit 1` when `src/a_first.ts` (`read`) sorts earlier!
	{
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		err := run_refs(strings.to_writer(&b), opts, Refs_Options{
			target  = "nextTopFn",
			kind    = "call",
			in_path = "src/z_dir",
			limit   = 1,
			format  = .Compact,
		}, context.allocator)
		testing.expect_value(t, err, Map_Error.None)
		out := strings.to_string(b)
		testing.expect(t, strings.contains(out, "src/z_dir/caller.ts"), "kind/in_path filters must apply BEFORE LIMIT 1")
		testing.expect(t, !strings.contains(out, "src/a_first.ts"))
	}
}

// =============================================================================
// Test 17: `Impact_Options.runtime_only`, Shared Compact Limit, & Read-Only 0555 Cache Dir
// =============================================================================

@(test)
test_impact_runtime_only_shared_limit_and_readonly_0555 :: proc(t: ^testing.T) {
	root := _make_temp_project(t, "mimir-map-imprt-*")
	defer {
		// Ensure permissions are restored before cleanup.
		if cd, ok := _join_path_alloc(root, ".mimir/cache", context.allocator); ok {
			_ = os.change_mode(cd, os.perm(0o755))
			delete(cd, context.allocator)
		}
		_ = os.remove_all(root)
		delete(root, context.allocator)
	}

	// 4-file chain: A <-(runtime)- B <-(import type)- C <-(runtime)- D
	_write_project_file(t, root, "src/a.ts", `export function fnA(): number { return 1; }`)
	_write_project_file(t, root, "src/b.ts", `
import { fnA } from "./a";
export interface TypeB { val: number; }
export function fnB(): number { return fnA(); }
`)
	_write_project_file(t, root, "src/c.ts", `
import type { TypeB } from "./b";
export function fnC(x: TypeB): number { return x.val; }
`)
	_write_project_file(t, root, "src/d.ts", `
import { fnC } from "./c";
export function fnD(): number { return fnC({ val: 1 }); }
`)

	opts := Map_Options{project_root = root}
	_, serr := sync_workspace(opts, context.allocator)
	testing.expect_value(t, serr, Map_Error.None)

	// 1. Default impact (runtime + type-only): includes B, C, and D!
	//    AND with `limit = 1` in compact mode, total listed items across direct+transitive MUST be 1 (NOT 2)!
	{
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		err := run_impact(strings.to_writer(&b), opts, Impact_Options{
			target = "src/a.ts",
			limit  = 1,
			format = .Compact,
		}, context.allocator)
		testing.expect_value(t, err, Map_Error.None)
		out := strings.to_string(b)
		testing.expect(t, strings.contains(out, "direct=1 transitive=2"), "full graph reaches B (direct) + C,D (transitive)")
		testing.expect(t, strings.contains(out, "src/b.ts"))
		testing.expect(t, !strings.contains(out, "transitive:\n"), "shared limit=1 must not emit transitive section after 1 direct item")
	}

	// 2. Make `.mimir/cache` read-only (`chmod 0555`) and run `impact --runtime-only`!
	cache_dir, _ := _join_path_alloc(root, ".mimir/cache", context.allocator)
	defer delete(cache_dir, context.allocator)
	_ = os.change_mode(cache_dir, os.perm(0o555))
	defer _ = os.change_mode(cache_dir, os.perm(0o755))

	{
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		err := run_impact(strings.to_writer(&b), opts, Impact_Options{
			target       = "src/a.ts",
			runtime_only = true,
			format       = .Compact,
		}, context.allocator)
		testing.expect_value(t, err, Map_Error.None)
		out := strings.to_string(b)
		testing.expect(t, strings.contains(out, "src/b.ts"), "runtime-only impact must include B")
		testing.expect(t, !strings.contains(out, "src/c.ts"), "runtime-only impact must exclude type-only importer C")
		testing.expect(t, !strings.contains(out, "src/d.ts"), "runtime-only impact must transitively exclude D behind type-only edge")
	}
}

// =============================================================================
// Test 18: Non-Rebuilding `Outline_Options.include_locals = true`
// =============================================================================

@(test)
test_outline_include_locals_without_rebuild :: proc(t: ^testing.T) {
	root := _make_temp_project(t, "mimir-map-locals-*")
	defer {
		_ = os.remove_all(root)
		delete(root, context.allocator)
	}

	_write_project_file(t, root, "src/work.ts", `
export function compute(x: number): number {
	const localTemp = x * 2;
	let localAcc = localTemp + 1;
	return localAcc;
}
`)

	// Sync with `include_locals = false` (default).
	opts := Map_Options{project_root = root, include_locals = false, has_include_locals = true}
	res1, serr := sync_workspace(opts, context.allocator)
	testing.expect_value(t, serr, Map_Error.None)
	gen_before := res1.generation

	// Outline without `include_locals`: local variables are NOT included.
	{
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		err := run_outline(strings.to_writer(&b), opts, Outline_Options{
			target = "src/work.ts",
			format = .Compact,
		}, context.allocator)
		testing.expect_value(t, err, Map_Error.None)
		out := strings.to_string(b)
		testing.expect(t, strings.contains(out, "compute"))
		testing.expect(t, !strings.contains(out, "localTemp"))
	}

	// Outline WITH `Outline_Options.include_locals = true` (Compact + JSONL):
	// MUST include `localTemp` & `localAcc` AND MUST NOT bump `meta.generation` or rebuild DB!
	for fmt_mode in ([?]Output_Format{.Compact, .Json}) {
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		err := run_outline(strings.to_writer(&b), opts, Outline_Options{
			target         = "src/work.ts",
			include_locals = true,
			format         = fmt_mode,
		}, context.allocator)
		testing.expect_value(t, err, Map_Error.None)
		out := strings.to_string(b)
		testing.expect(t, strings.contains(out, "compute"))
		testing.expect(t, strings.contains(out, "localTemp"), "on-the-fly include_locals must include localTemp")
		testing.expect(t, strings.contains(out, "localAcc"), "on-the-fly include_locals must include localAcc")
		if fmt_mode == .Json {
			_assert_valid_jsonl(t, out)
		}
	}

	// Verify DB generation was NOT bumped and DB still has `include_locals = 0`!
	{
		db := _open_test_db_ro(t, root)
		defer _ = sqlite.close(&db)
		gen_after, ok_g := _read_meta_i64(&db, "generation")
		testing.expect(t, ok_g)
		testing.expect_value(t, gen_after, gen_before)
		inc_loc, ok_l := _read_meta_i64(&db, "include_locals")
		testing.expect(t, ok_l)
		testing.expect_value(t, inc_loc, i64(0))
	}
}

// =============================================================================
// Test 19: Monorepo Root `tsconfig.json` `paths` Discovery Past Subpackage `package.json`
// =============================================================================

@(test)
test_monorepo_root_tsconfig_past_subpackage_package_json :: proc(t: ^testing.T) {
	root := _make_temp_project(t, "mimir-map-mono-ts-*")
	defer {
		_ = os.remove_all(root)
		delete(root, context.allocator)
	}

	_write_project_file(t, root, "package.json", `{
  "name": "mono-root",
  "private": true,
  "workspaces": ["packages/*"]
}`)
	_write_project_file(t, root, "tsconfig.json", `{
  "compilerOptions": {
    "baseUrl": ".",
    "paths": {
      "@core/*": ["packages/core/src/*"]
    }
  }
}`)
	_write_project_file(t, root, "packages/core/package.json", `{"name": "@acme/core"}`)
	_write_project_file(t, root, "packages/core/src/math.ts", `export function addNums(a: number, b: number): number { return a + b; }`)
	// Subpackage has its own `package.json` WITHOUT a local `tsconfig.json`!
	_write_project_file(t, root, "packages/web/package.json", `{"name": "@acme/web"}`)
	_write_project_file(t, root, "packages/web/src/app.ts", `
import { addNums } from "@core/math";
export const sum = addNums(2, 3);
`)

	opts := Map_Options{project_root = root}
	res1, err1 := sync_workspace(opts, context.allocator)
	testing.expect_value(t, err1, Map_Error.None)
	testing.expect_value(t, res1.caveats.unresolved_edges, i64(0))

	{
		db := _open_test_db_ro(t, root)
		defer _ = sqlite.close(&db)

		ws_edge, _ := _query_single_i64(t, &db, `
			SELECT COUNT(*) FROM edges e
			JOIN files sf ON sf.id = e.src_file_id
			JOIN files df ON df.id = e.dst_file_id
			WHERE sf.rel_path = 'packages/web/src/app.ts'
			  AND df.rel_path = 'packages/core/src/math.ts'
			  AND e.specifier = '@core/math'
			  AND e.target_kind = 'workspace_file';
		`)
		testing.expect_value(t, ws_edge, i64(1))

		exact_ref, _ := _query_single_i64(t, &db, `
			SELECT COUNT(*) FROM refs r
			JOIN files sf ON sf.id = r.src_file_id
			JOIN symbols ds ON ds.id = r.dst_symbol_id
			WHERE sf.rel_path = 'packages/web/src/app.ts'
			  AND ds.name = 'addNums'
			  AND r.confidence = 'exact';
		`)
		testing.expect_value(t, exact_ref, i64(1))

		// Root `tsconfig.json` MUST be recorded once in `manifests` with no duplicates.
		tc_manifests, _ := _query_single_i64(t, &db, `SELECT COUNT(*) FROM manifests WHERE rel_path = 'tsconfig.json';`)
		testing.expect_value(t, tc_manifests, i64(1))
	}

	// Also verify `paths` WITHOUT `baseUrl` (TS 4.1+ relative-to-tsconfig paths rebasing)!
	_write_project_file(t, root, "tsconfig.json", `{
  "compilerOptions": {
    "paths": {
      "@core/*": ["./packages/core/src/*"]
    }
  }
}`, 2)
	res2, err2 := sync_workspace(opts, context.allocator)
	testing.expect_value(t, err2, Map_Error.None)
	testing.expect_value(t, res2.caveats.unresolved_edges, i64(0))

	{
		db := _open_test_db_ro(t, root)
		defer _ = sqlite.close(&db)
		ws_edge, _ := _query_single_i64(t, &db, `
			SELECT COUNT(*) FROM edges e
			JOIN files sf ON sf.id = e.src_file_id
			JOIN files df ON df.id = e.dst_file_id
			WHERE sf.rel_path = 'packages/web/src/app.ts'
			  AND df.rel_path = 'packages/core/src/math.ts'
			  AND e.target_kind = 'workspace_file';
		`)
		testing.expect_value(t, ws_edge, i64(1))
	}
}

// =============================================================================
// Test 20: CSS Nested At-Rules (`@layer`, `@media`, `@container`, `@supports`, `@scope`)
//          & Quoted Attribute Selector No-Leak (`a[href="https://example.com"]`)
// =============================================================================

@(test)
test_css_nested_at_rules_and_attr_selector_no_leak :: proc(t: ^testing.T) {
	root := _make_temp_project(t, "mimir-map-css-ast-*")
	defer {
		_ = os.remove_all(root)
		delete(root, context.allocator)
	}

	_write_project_file(t, root, "src/styles.css", `
@layer base {
	:root {
		--brand: #112233;
	}
	.layered-hero {
		color: var(--brand);
	}
}
@media (min-width: 600px) {
	.resp {
		display: flex;
	}
}
@container (min-width: 400px) {
	.card-box {
		padding: 1rem;
	}
}
@supports (display: grid) {
	.grid-wrap {
		display: grid;
	}
}
@scope (.scope-root) {
	.scoped-item {
		opacity: 1;
	}
}
a[href="https://example.com"] {
	text-decoration: underline;
}
a.ext-link[href='https://foo.bar#frag'] {
	font-weight: bold;
}
`)

	opts := Map_Options{project_root = root}
	res, err := sync_workspace(opts, context.allocator)
	testing.expect_value(t, err, Map_Error.None)
	testing.expect_value(t, res.caveats.parse_errors, i64(0))

	{
		db := _open_test_db_ro(t, root)
		defer _ = sqlite.close(&db)

		stmt, _, rc := sqlite.prepare(&db, "SELECT COUNT(*) FROM symbols WHERE kind = 'selector' AND name = ?;")
		testing.expect_value(t, rc, sqlite.Result_Code.OK)
		defer _ = sqlite.finalize(&stmt)

		for want in ([?]string{".layered-hero", ".resp", ".card-box", ".grid-wrap", ".scoped-item", ".ext-link"}) {
			_ = sqlite.reset(&stmt)
			_ = sqlite.bind_text(&stmt, 1, want)
			testing.expect_value(t, sqlite.step(&stmt), sqlite.Result_Code.ROW)
			testing.expectf(t, sqlite.column_int64(&stmt, 0) == 1, "expected CSS selector %s to be extracted", want)
		}

		for bogus in ([?]string{".com", ".bar", "#frag"}) {
			_ = sqlite.reset(&stmt)
			_ = sqlite.bind_text(&stmt, 1, bogus)
			testing.expect_value(t, sqlite.step(&stmt), sqlite.Result_Code.ROW)
			testing.expectf(t, sqlite.column_int64(&stmt, 0) == 0, "bogus selector %s leaked from attribute string!", bogus)
		}

		brand_var, _ := _query_single_i64(t, &db, "SELECT COUNT(*) FROM symbols WHERE kind = 'cssvar' AND name = '--brand';")
		testing.expect_value(t, brand_var, i64(1))
	}

	b: strings.Builder
	strings.builder_init(&b, context.allocator)
	defer strings.builder_destroy(&b)
	oerr := run_outline(strings.to_writer(&b), opts, Outline_Options{
		target = "src/styles.css",
		format = .Compact,
	}, context.allocator)
	testing.expect_value(t, oerr, Map_Error.None)
	out := strings.to_string(b)
	testing.expect(t, strings.contains(out, ".layered-hero"))
	testing.expect(t, strings.contains(out, ".resp"))
	testing.expect(t, !strings.contains(out, ".com"))
}

// =============================================================================
// Test 21: Zero Spurious `stale: true` & Zero `meta.generation` Churn in 2s Racy Window / Touch
// =============================================================================

@(test)
test_racy_stat_window_and_noop_touch_no_churn :: proc(t: ^testing.T) {
	root := _make_temp_project(t, "mimir-map-racy-*")
	defer {
		_ = os.remove_all(root)
		delete(root, context.allocator)
	}

	// Write files with `backdate_secs = 0` so mtimes are RIGHT NOW (inside the 2s racy window!).
	_write_project_file(t, root, "src/fresh.ts", `export function freshFn(): number { const x = 1; return x; }`, 0)
	_write_project_file(t, root, "src/other.ts", `import { freshFn } from "./fresh"; export const v = freshFn();`, 0)

	opts := Map_Options{project_root = root}
	res1, err1 := sync_workspace(opts, context.allocator)
	testing.expect_value(t, err1, Map_Error.None)
	testing.expect_value(t, res1.generation, i64(1))

	// 1. Immediately (<100ms, inside 2s racy window): `status_workspace` MUST report clean!
	st1, serr1 := status_workspace(opts, context.allocator)
	testing.expect_value(t, serr1, Map_Error.None)
	testing.expect(t, st1.exists)
	testing.expect(t, st1.schema_ok)
	testing.expect(t, !st1.stale, "freshly synced files in 2s racy window must NOT report stale=true")
	testing.expect_value(t, st1.modified_count, i64(0))
	testing.expect_value(t, st1.added_count, i64(0))
	testing.expect_value(t, st1.deleted_count, i64(0))

	// 2. Immediately running `find`, `outline --locals`, and `sync_workspace` MUST NOT bump generation!
	{
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		testing.expect_value(t, run_find(strings.to_writer(&b), opts, Find_Options{query = "freshFn"}, context.allocator), Map_Error.None)
		testing.expect(t, strings.contains(strings.to_string(b), "freshFn"))
	}
	{
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		testing.expect_value(t, run_outline(strings.to_writer(&b), opts, Outline_Options{target = "src/fresh.ts", include_locals = true}, context.allocator), Map_Error.None)
		testing.expect(t, strings.contains(strings.to_string(b), "freshFn"))
	}
	res2, err2 := sync_workspace(opts, context.allocator)
	testing.expect_value(t, err2, Map_Error.None)
	testing.expect(t, res2.fast_path, "racy-window unchanged sync must take zero-write fast path")
	testing.expect_value(t, res2.generation, i64(1))

	// 3. No-op `touch` (bump mtime WITHOUT changing content): status stays clean AND sync does NOT bump generation!
	fresh_abs, ok_j := _join_path_alloc(root, "src/fresh.ts", context.allocator)
	testing.expect(t, ok_j)
	defer delete(fresh_abs, context.allocator)
	touched := time.Time{_nsec = time.now()._nsec - 5_000_000_000}
	testing.expect_value(t, os.change_times(fresh_abs, touched, touched), nil)

	st2, serr2 := status_workspace(opts, context.allocator)
	testing.expect_value(t, serr2, Map_Error.None)
	testing.expect(t, !st2.stale, "no-op touch with identical content must NOT report stale=true")
	testing.expect_value(t, st2.modified_count, i64(0))

	res3, err3 := sync_workspace(opts, context.allocator)
	testing.expect_value(t, err3, Map_Error.None)
	testing.expect_value(t, res3.generation, i64(1))

	// 4. Genuine content edit (same byte length, still inside 2s racy window) MUST be detected!
	_write_project_file(t, root, "src/fresh.ts", `export function freshFn(): number { const x = 2; return x; }`, 0)
	st3, serr3 := status_workspace(opts, context.allocator)
	testing.expect_value(t, serr3, Map_Error.None)
	testing.expect(t, st3.stale, "real content change inside racy window MUST report stale=true")
	testing.expect_value(t, st3.modified_count, i64(1))

	res4, err4 := sync_workspace(opts, context.allocator)
	testing.expect_value(t, err4, Map_Error.None)
	testing.expect_value(t, res4.generation, i64(2))
	testing.expect_value(t, res4.updated_files, i64(1))
}

// =============================================================================
// Test 22: O(1) Cached Caveats in `meta` & Targeted 1-File Delete Exactness
// =============================================================================

@(test)
test_cached_caveats_accuracy_and_targeted_delete :: proc(t: ^testing.T) {
	root := _make_temp_project(t, "mimir-map-caveats-del-*")
	defer {
		_ = os.remove_all(root)
		delete(root, context.allocator)
	}

	_write_project_file(t, root, "src/lib.ts", `export function helper(): number { return 1; }`)
	_write_project_file(t, root, "src/importer.ts", `import { helper } from "./lib"; export const r = helper();`)
	_write_project_file(t, root, "src/leaf.ts", `export const leafVal = 42;`)
	_write_project_file(t, root, "src/glob_owner.ts", `export const mods = import.meta.glob("./plugins/*.ts");`)
	_write_project_file(t, root, "src/plugins/p1.ts", `export const p1 = true;`)

	opts := Map_Options{project_root = root}
	res1, err1 := sync_workspace(opts, context.allocator)
	testing.expect_value(t, err1, Map_Error.None)
	testing.expect_value(t, res1.caveats.parse_errors, i64(0))
	testing.expect_value(t, res1.caveats.unresolved_edges, i64(0))
	testing.expect_value(t, res1.caveats.dynamic_imports, i64(0))

	// Verify cached caveat meta keys exist right after cold build.
	{
		db := _open_test_db_ro(t, root)
		defer _ = sqlite.close(&db)
		for k in ([?]string{"caveat_parse_errors", "caveat_unresolved_edges", "caveat_dynamic_imports", "caveat_skipped_large", "caveat_skipped_binary"}) {
			v, ok := _read_meta_i64(&db, k)
			testing.expectf(t, ok && v == 0, "expected meta key %s == 0", k)
		}
	}

	// 1. Add syntax error + unresolved import + dynamic import in one new file.
	_write_project_file(t, root, "src/broken.ts", `
import { missing } from "./does-not-exist";
export async function loadDyn(p: string) { return import(p); }
export const bad = (;
`, 5)
	res2, err2 := sync_workspace(opts, context.allocator)
	testing.expect_value(t, err2, Map_Error.None)
	testing.expect(t, res2.caveats.parse_errors > 0, "parse_errors caveat must increment")
	testing.expect_value(t, res2.caveats.unresolved_edges, i64(1))
	testing.expect_value(t, res2.caveats.dynamic_imports, i64(1))

	// Verify `--no-sync` query reads exact cached caveats from `meta`.
	{
		no_sync_opts := opts
		no_sync_opts.no_sync = true
		sess, serr := _open_synced_session(no_sync_opts, false, context.allocator)
		testing.expect_value(t, serr, Map_Error.None)
		defer _session_close(&sess)
		testing.expect(t, sess.sync_res.caveats.parse_errors > 0)
		testing.expect_value(t, sess.sync_res.caveats.unresolved_edges, i64(1))
		testing.expect_value(t, sess.sync_res.caveats.dynamic_imports, i64(1))
	}

	// 2. Fix syntax error, remove dynamic import, and point import to `./lib`.
	_write_project_file(t, root, "src/broken.ts", `
import { helper } from "./lib";
export const fixed = helper();
`, 4)
	res3, err3 := sync_workspace(opts, context.allocator)
	testing.expect_value(t, err3, Map_Error.None)
	testing.expect_value(t, res3.caveats.parse_errors, i64(0))
	testing.expect_value(t, res3.caveats.unresolved_edges, i64(0))
	testing.expect_value(t, res3.caveats.dynamic_imports, i64(0))

	// 3. 1-file LEAF delete (`src/leaf.ts` has zero importers): fast targeted delete keeps everything exact!
	_remove_project_file(t, root, "src/leaf.ts")
	res4, err4 := sync_workspace(opts, context.allocator)
	testing.expect_value(t, err4, Map_Error.None)
	testing.expect_value(t, res4.deleted_files, i64(1))
	testing.expect_value(t, res4.caveats.unresolved_edges, i64(0))

	// 4. 1-file IMPORTED-FILE delete (`src/lib.ts` imported by both `src/importer.ts` and `src/broken.ts`):
	//    Both importers' edges MUST transition to `unresolved` AND `caveat_unresolved_edges` MUST become 2!
	_remove_project_file(t, root, "src/lib.ts")
	res5, err5 := sync_workspace(opts, context.allocator)
	testing.expect_value(t, err5, Map_Error.None)
	testing.expect_value(t, res5.deleted_files, i64(1))
	testing.expect_value(t, res5.caveats.unresolved_edges, i64(2))
	{
		db := _open_test_db_ro(t, root)
		defer _ = sqlite.close(&db)
		meta_unres, ok_u := _read_meta_i64(&db, "caveat_unresolved_edges")
		testing.expect(t, ok_u)
		testing.expect_value(t, meta_unres, i64(2))
		sql_unres, _ := _query_single_i64(t, &db, "SELECT COUNT(*) FROM edges WHERE target_kind = 'unresolved';")
		testing.expect_value(t, sql_unres, i64(2))
	}

	// 5. 1-file GLOB-TARGET delete (`src/plugins/p1.ts`): `glob_owner.ts` re-expands cleanly without unresolved!
	_remove_project_file(t, root, "src/plugins/p1.ts")
	res6, err6 := sync_workspace(opts, context.allocator)
	testing.expect_value(t, err6, Map_Error.None)
	testing.expect_value(t, res6.deleted_files, i64(1))
	testing.expect_value(t, res6.caveats.unresolved_edges, i64(2))
	{
		db := _open_test_db_ro(t, root)
		defer _ = sqlite.close(&db)
		glob_virt, _ := _query_single_i64(t, &db, "SELECT COUNT(*) FROM edges WHERE kind = 'glob_import' AND target_kind = 'virtual' AND dst_file_id IS NULL;")
		testing.expect_value(t, glob_virt, i64(1))
	}

	// 6. Legacy DB fallback: deleting cached `caveat_unresolved_edges` from `meta` falls back cleanly!
	{
		db_p, _ := _join_path_alloc(root, ".mimir/cache/map/index.v1.sqlite", context.allocator)
		defer delete(db_p, context.allocator)
		rw_db, rwc := sqlite.open(db_p, sqlite.Open_Flags{.Read_Write, .No_Follow, .Ex_Res_Code}, context.allocator)
		testing.expect_value(t, rwc, sqlite.Result_Code.OK)
		testing.expect_value(t, sqlite.exec(&rw_db, "DELETE FROM meta WHERE key = 'caveat_unresolved_edges';", context.allocator), sqlite.Result_Code.OK)
		cav := _read_caveats(&rw_db, false)
		testing.expect_value(t, cav.unresolved_edges, i64(2))
		_ = sqlite.close(&rw_db)
	}
}

// =============================================================================
// Test 23: `callers --direction out` Reports Callee Definition Line (Not Call-Site Line)
// =============================================================================

@(test)
test_callers_out_reports_callee_definition_line :: proc(t: ^testing.T) {
	root := _make_temp_project(t, "mimir-map-callers-out-line-*")
	defer {
		_ = os.remove_all(root)
		delete(root, context.allocator)
	}

	// 5-line callee file: `Task` is on line 2, `formatTask` is on line 3.
	_write_project_file(t, root, "src/types.ts",
		"// tiny 5-line file\n" +
		"export interface Task { id: string; }\n" +
		"export function formatTask(t: Task): string {\n" +
		"  return t.id;\n" +
		"}\n",
	)

	// Caller file where the calls happen at lines 41-42 (well beyond the 5-line callee file!).
	cb: strings.Builder
	strings.builder_init(&cb, context.allocator)
	defer strings.builder_destroy(&cb)
	strings.write_string(&cb, "import { formatTask, type Task } from \"./types\";\n")
	for _ in 0 ..< 37 {
		strings.write_string(&cb, "// padding line\n")
	}
	// Line 39: function declaration
	// Line 40: type annotation usage of Task
	// Line 41: call to formatTask
	strings.write_string(&cb, "export function processTask(input: unknown): string {\n")
	strings.write_string(&cb, "  const item: Task = input as Task;\n")
	strings.write_string(&cb, "  return formatTask(item);\n")
	strings.write_string(&cb, "}\n")
	_write_project_file(t, root, "src/caller.ts", strings.to_string(cb))

	opts := Map_Options{project_root = root}

	// 1. `callers processTask --direction out` (Compact): MUST report `src/types.ts:2` & `src/types.ts:3`, NOT `:40`/`:41`!
	{
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		err := run_callers(strings.to_writer(&b), opts, Callers_Options{
			target    = "processTask",
			direction = .Out,
			depth     = 1,
			format    = .Compact,
		}, context.allocator)
		testing.expect_value(t, err, Map_Error.None)
		out := strings.to_string(b)
		testing.expectf(t, strings.contains(out, "src/types.ts:2 Task (iface)"), "expected callee line 2, got:\n%s", out)
		testing.expectf(t, strings.contains(out, "src/types.ts:3 formatTask (fn)"), "expected callee line 3, got:\n%s", out)
		testing.expectf(t, !strings.contains(out, "src/types.ts:40"), "must NOT mix caller line 40 into types.ts, got:\n%s", out)
		testing.expectf(t, !strings.contains(out, "src/types.ts:41"), "must NOT mix caller line 41 into types.ts, got:\n%s", out)
	}

	// 2. `callers processTask --direction out --json`: verify JSON `line` matches callee `start_line`.
	{
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		err := run_callers(strings.to_writer(&b), opts, Callers_Options{
			target    = "processTask",
			direction = .Out,
			depth     = 1,
			format    = .Json,
		}, context.allocator)
		testing.expect_value(t, err, Map_Error.None)
		out := strings.to_string(b)
		testing.expectf(t, strings.contains(out, `"path":"src/types.ts","qualname":"Task","kind":"iface","ref_kind":"type","confidence":"exact","line":2,"depth":1`), "got:\n%s", out)
		testing.expectf(t, strings.contains(out, `"path":"src/types.ts","qualname":"formatTask","kind":"fn","ref_kind":"call","confidence":"exact","line":3,"depth":1`), "got:\n%s", out)
	}

	// 3. `callers formatTask --direction in`: MUST STILL report caller's exact call-site line (line 41 in `src/caller.ts`)!
	{
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		err := run_callers(strings.to_writer(&b), opts, Callers_Options{
			target    = "formatTask",
			direction = .In,
			depth     = 1,
			format    = .Compact,
		}, context.allocator)
		testing.expect_value(t, err, Map_Error.None)
		out := strings.to_string(b)
		testing.expectf(t, strings.contains(out, "src/caller.ts:41 processTask (fn)"), "direction=in must preserve caller call-site line 41, got:\n%s", out)
	}
}

// =============================================================================
// Test 24: `this.<member>` & `this.#private` Exact Resolution Inside Enclosing Class
// =============================================================================

@(test)
test_class_this_member_and_private_exact_resolution :: proc(t: ^testing.T) {
	root := _make_temp_project(t, "mimir-map-this-exact-*")
	defer {
		_ = os.remove_all(root)
		delete(root, context.allocator)
	}

	_write_project_file(t, root, "src/store.ts", `
export class BaseStore {
	inherited(): void {}
}

export class TaskStore extends BaseStore {
	tasks: string[] = [];
	#secret = 0;

	constructor() {
		super();
		this.tasks = [];
		this.persist();
		this.#bumpSecret();
	}

	get count(): number {
		return this.tasks.length + this.#secret;
	}

	#bumpSecret(): void {
		this.#secret = this.#secret + 1;
	}

	persist(): void {
		this.#bumpSecret();
	}

	add(item: string): void {
		const runArrow = () => {
			this.tasks.push(item);
			this.persist();
			this.#bumpSecret();
		};
		runArrow();
	}

	save = () => {
		this.persist();
	};

	withReboundThis(): void {
		function detached() {
			(this as any).persist();
			(this as any).#bumpSecret();
		}
		const detachedExpr = function () {
			(this as any).persist();
		};
		const obj = {
			method() {
				(this as any).persist();
			},
		};
		detached();
		detachedExpr();
		obj.method();
	}

	callsUnknownAndInherited(): void {
		this.inherited();
		(this as any).unknownMethod();
	}
}
`)

	opts := Map_Options{project_root = root}
	_, serr := sync_workspace(opts, context.allocator)
	testing.expect_value(t, serr, Map_Error.None)

	// 1. `callers TaskStore.persist --direction in` (exact-only default) MUST find constructor, arrow fn, and arrow property!
	//    And MUST NOT include rebound `function detached()` / `detachedExpr` / `withReboundThis`!
	{
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		err := run_callers(strings.to_writer(&b), opts, Callers_Options{
			target            = "TaskStore.persist",
			direction         = .In,
			depth             = 2,
			include_heuristic = false,
			format            = .Compact,
		}, context.allocator)
		testing.expect_value(t, err, Map_Error.None)
		out := strings.to_string(b)
		testing.expectf(t, strings.contains(out, "TaskStore.constructor"), "expected constructor caller, got:\n%s", out)
		testing.expectf(t, strings.contains(out, "TaskStore.add.runArrow"), "expected arrow caller, got:\n%s", out)
		testing.expectf(t, strings.contains(out, "TaskStore.add (method)"), "expected depth-2 add caller, got:\n%s", out)
		testing.expectf(t, strings.contains(out, "TaskStore.save"), "expected arrow property caller, got:\n%s", out)
		testing.expectf(t, !strings.contains(out, "detached"), "rebound function() must NOT be exact caller, got:\n%s", out)
		testing.expectf(t, !strings.contains(out, "withReboundThis"), "object method must NOT be exact caller, got:\n%s", out)
	}

	// 2. `callers TaskStore.#bumpSecret --direction in` (exact-only) resolves bare private member target AND finds exact callers!
	{
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		err := run_callers(strings.to_writer(&b), opts, Callers_Options{
			target            = "TaskStore.#bumpSecret",
			direction         = .In,
			depth             = 1,
			include_heuristic = false,
			format            = .Compact,
		}, context.allocator)
		testing.expect_value(t, err, Map_Error.None)
		out := strings.to_string(b)
		testing.expectf(t, strings.contains(out, "TaskStore.constructor"), "expected constructor caller of #bumpSecret, got:\n%s", out)
		testing.expectf(t, strings.contains(out, "TaskStore.persist"), "expected persist caller of #bumpSecret, got:\n%s", out)
		testing.expectf(t, strings.contains(out, "TaskStore.add.runArrow"), "expected arrow caller of #bumpSecret, got:\n%s", out)
		testing.expectf(t, !strings.contains(out, "detached"), "rebound function() must NOT resolve #bumpSecret as exact, got:\n%s", out)
	}

	// 3. `refs TaskStore.tasks` & `refs TaskStore.#secret` (exact-only) find reads & writes!
	{
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		err := run_refs(strings.to_writer(&b), opts, Refs_Options{
			target            = "TaskStore.tasks",
			include_heuristic = false,
			format            = .Compact,
		}, context.allocator)
		testing.expect_value(t, err, Map_Error.None)
		out := strings.to_string(b)
		testing.expectf(t, strings.contains(out, "[write] in TaskStore.constructor"), "expected write in constructor, got:\n%s", out)
		testing.expectf(t, strings.contains(out, "[read] in TaskStore.count"), "expected read in getter, got:\n%s", out)
		testing.expectf(t, strings.contains(out, "[read] in TaskStore.add.runArrow"), "expected read in arrow, got:\n%s", out)
	}
	{
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		err := run_refs(strings.to_writer(&b), opts, Refs_Options{
			target            = "TaskStore.#secret",
			include_heuristic = false,
			format            = .Compact,
		}, context.allocator)
		testing.expect_value(t, err, Map_Error.None)
		out := strings.to_string(b)
		testing.expectf(t, strings.contains(out, "[read] in TaskStore.count"), "expected private read in getter, got:\n%s", out)
		testing.expectf(t, strings.contains(out, "[write] in TaskStore.#bumpSecret"), "expected private write in #bumpSecret, got:\n%s", out)
	}

	// 4. Verify in DB: rebound `this`, inherited `this.inherited()`, and `this.unknownMethod()` remain `heuristic`!
	{
		db := _open_test_db_ro(t, root)
		defer _ = sqlite.close(&db)

		heur_persist, _ := _query_single_i64(t, &db, `
			SELECT COUNT(*) FROM refs
			WHERE target_name = 'persist' AND confidence = 'heuristic' AND dst_symbol_id IS NULL;
		`)
		testing.expect_value(t, heur_persist, i64(3))

		heur_priv, _ := _query_single_i64(t, &db, `
			SELECT COUNT(*) FROM refs
			WHERE target_name = '#bumpSecret' AND confidence = 'heuristic' AND dst_symbol_id IS NULL;
		`)
		testing.expect_value(t, heur_priv, i64(1))

		heur_inherited, _ := _query_single_i64(t, &db, `
			SELECT COUNT(*) FROM refs
			WHERE target_name = 'inherited' AND confidence = 'heuristic' AND dst_symbol_id IS NULL;
		`)
		testing.expect_value(t, heur_inherited, i64(1))

		heur_unknown, _ := _query_single_i64(t, &db, `
			SELECT COUNT(*) FROM refs
			WHERE target_name = 'unknownMethod' AND confidence = 'heuristic' AND dst_symbol_id IS NULL;
		`)
		testing.expect_value(t, heur_unknown, i64(1))
	}
}

// =============================================================================
// Test 25: `status_workspace` Symbol Count Aligns With `run_overview` (Excludes `module`)
// =============================================================================

@(test)
test_status_symbols_matches_overview_excluding_modules :: proc(t: ^testing.T) {
	root := _make_temp_project(t, "mimir-map-status-sym-parity-*")
	defer {
		_ = os.remove_all(root)
		delete(root, context.allocator)
	}

	_write_project_file(t, root, "src/a.ts", `export function alpha() { return 1; }`)
	_write_project_file(t, root, "src/b.ts", `import { alpha } from "./a"; export const beta = alpha();`)
	_write_project_file(t, root, "src/s.css", `:root { --accent: red; } .btn { color: var(--accent); }`)

	opts := Map_Options{project_root = root}
	_, serr := sync_workspace(opts, context.allocator)
	testing.expect_value(t, serr, Map_Error.None)

	st, st_err := status_workspace(opts, context.allocator)
	testing.expect_value(t, st_err, Map_Error.None)

	{
		db := _open_test_db_ro(t, root)
		defer _ = sqlite.close(&db)
		non_mod, _ := _query_single_i64(t, &db, "SELECT COUNT(*) FROM symbols WHERE kind != 'module';")
		all_syms, _ := _query_single_i64(t, &db, "SELECT COUNT(*) FROM symbols;")
		testing.expect(t, all_syms > non_mod, "test project must contain synthetic module rows")
		testing.expect_value(t, st.indexed_symbols, non_mod)
	}

	b: strings.Builder
	strings.builder_init(&b, context.allocator)
	defer strings.builder_destroy(&b)
	oerr := run_overview(strings.to_writer(&b), opts, Overview_Options{format = .Json}, context.allocator)
	testing.expect_value(t, oerr, Map_Error.None)
	frag_buf: [64]u8 = ---
	expected_frag := fmt.bprintf(frag_buf[:], `"symbols":%d`, st.indexed_symbols)
	testing.expectf(t, strings.contains(strings.to_string(b), expected_frag), "overview summary must match status symbols (%s), got:\n%s", expected_frag, strings.to_string(b))
}

// =============================================================================
// Test 26: Explicit `truncated` Indicator Across All 6 Query Commands (Compact & JSONL)
// =============================================================================

@(test)
test_query_limit_truncation_indicators :: proc(t: ^testing.T) {
	root := _make_temp_project(t, "mimir-map-truncated-*")
	defer {
		_ = os.remove_all(root)
		delete(root, context.allocator)
	}

	_write_project_file(t, root, "src/base.ts", `
export function itemOne(): number { const loc1 = 1; return loc1; }
export function itemTwo(): number { const loc2 = 2; return loc2; }
export function itemThree(): number { const loc3 = 3; return loc3; }
export function itemFour(): number { return 4; }
`)
	_write_project_file(t, root, "src/u1.ts", `import { itemOne } from "./base"; export function c1() { return itemOne(); }`)
	_write_project_file(t, root, "src/u2.ts", `import { itemOne } from "./base"; export function c2() { return itemOne(); }`)
	_write_project_file(t, root, "src/u3.ts", `import { itemOne } from "./base"; export function c3() { return itemOne(); }`)
	_write_project_file(t, root, "src/u4.ts", `import { c1 } from "./u1"; export function c4() { return c1(); }`)

	opts := Map_Options{project_root = root}
	_, serr := sync_workspace(opts, context.allocator)
	testing.expect_value(t, serr, Map_Error.None)

	// 1. `outline` (standard SQL, depth SQL, AND `--locals` in-memory):
	for use_depth in ([?]int{0, 1}) {
		for use_locals in ([?]bool{false, true}) {
			b_c: strings.Builder
			strings.builder_init(&b_c, context.allocator)
			defer strings.builder_destroy(&b_c)
			testing.expect_value(t, run_outline(strings.to_writer(&b_c), opts, Outline_Options{
				target = "src/base.ts", depth = use_depth, include_locals = use_locals, limit = 2, format = .Compact,
			}, context.allocator), Map_Error.None)
			testing.expectf(t, strings.contains(strings.to_string(b_c), "truncated: limit=2 (narrow path or pass --exported / --depth / --kind / --limit)"),
				"outline compact (depth=%d, locals=%v) missing truncated:\n%s", use_depth, use_locals, strings.to_string(b_c))

			b_j: strings.Builder
			strings.builder_init(&b_j, context.allocator)
			defer strings.builder_destroy(&b_j)
			testing.expect_value(t, run_outline(strings.to_writer(&b_j), opts, Outline_Options{
				target = "src/base.ts", depth = use_depth, include_locals = use_locals, limit = 2, format = .Json,
			}, context.allocator), Map_Error.None)
			testing.expectf(t, strings.contains(strings.to_string(b_j), `{"type":"truncated","limit":2}`),
				"outline json (depth=%d, locals=%v) missing truncated:\n%s", use_depth, use_locals, strings.to_string(b_j))

			// Non-truncated boundary (limit=20 covers all symbols) -> MUST NOT emit `truncated`!
			b_ok: strings.Builder
			strings.builder_init(&b_ok, context.allocator)
			defer strings.builder_destroy(&b_ok)
			testing.expect_value(t, run_outline(strings.to_writer(&b_ok), opts, Outline_Options{
				target = "src/base.ts", depth = use_depth, include_locals = use_locals, limit = 20, format = .Compact,
			}, context.allocator), Map_Error.None)
			testing.expectf(t, !strings.contains(strings.to_string(b_ok), "truncated"),
				"outline non-truncated (depth=%d, locals=%v) must NOT emit truncated:\n%s", use_depth, use_locals, strings.to_string(b_ok))
		}
	}

	// 2. `find`:
	{
		b_c: strings.Builder
		strings.builder_init(&b_c, context.allocator)
		defer strings.builder_destroy(&b_c)
		testing.expect_value(t, run_find(strings.to_writer(&b_c), opts, Find_Options{query = "item", limit = 2, format = .Compact}, context.allocator), Map_Error.None)
		testing.expect(t, strings.contains(strings.to_string(b_c), "truncated: limit=2 (pass --limit or narrow query)"))

		b_j: strings.Builder
		strings.builder_init(&b_j, context.allocator)
		defer strings.builder_destroy(&b_j)
		testing.expect_value(t, run_find(strings.to_writer(&b_j), opts, Find_Options{query = "item", limit = 2, format = .Json}, context.allocator), Map_Error.None)
		testing.expect(t, strings.contains(strings.to_string(b_j), `{"type":"truncated","limit":2}`))

		b_ok: strings.Builder
		strings.builder_init(&b_ok, context.allocator)
		defer strings.builder_destroy(&b_ok)
		testing.expect_value(t, run_find(strings.to_writer(&b_ok), opts, Find_Options{query = "item", limit = 4, format = .Compact}, context.allocator), Map_Error.None)
		testing.expect(t, !strings.contains(strings.to_string(b_ok), "truncated"), "exact count == limit must NOT emit truncated")
	}

	// 3. `refs`:
	{
		b_c: strings.Builder
		strings.builder_init(&b_c, context.allocator)
		defer strings.builder_destroy(&b_c)
		testing.expect_value(t, run_refs(strings.to_writer(&b_c), opts, Refs_Options{target = "itemOne", limit = 2, format = .Compact}, context.allocator), Map_Error.None)
		testing.expect(t, strings.contains(strings.to_string(b_c), "truncated: limit=2 (pass --limit or narrow query)"))

		b_j: strings.Builder
		strings.builder_init(&b_j, context.allocator)
		defer strings.builder_destroy(&b_j)
		testing.expect_value(t, run_refs(strings.to_writer(&b_j), opts, Refs_Options{target = "itemOne", limit = 2, format = .Json}, context.allocator), Map_Error.None)
		testing.expect(t, strings.contains(strings.to_string(b_j), `{"type":"truncated","limit":2}`))

		b_ok: strings.Builder
		strings.builder_init(&b_ok, context.allocator)
		defer strings.builder_destroy(&b_ok)
		testing.expect_value(t, run_refs(strings.to_writer(&b_ok), opts, Refs_Options{target = "itemOne", limit = 3, format = .Compact}, context.allocator), Map_Error.None)
		testing.expect(t, !strings.contains(strings.to_string(b_ok), "truncated"))
	}

	// 4. `callers`:
	{
		b_c: strings.Builder
		strings.builder_init(&b_c, context.allocator)
		defer strings.builder_destroy(&b_c)
		testing.expect_value(t, run_callers(strings.to_writer(&b_c), opts, Callers_Options{target = "itemOne", direction = .In, depth = 2, limit = 2, format = .Compact}, context.allocator), Map_Error.None)
		testing.expect(t, strings.contains(strings.to_string(b_c), "truncated: limit=2 (pass --limit or narrow query)"))

		b_j: strings.Builder
		strings.builder_init(&b_j, context.allocator)
		defer strings.builder_destroy(&b_j)
		testing.expect_value(t, run_callers(strings.to_writer(&b_j), opts, Callers_Options{target = "itemOne", direction = .In, depth = 2, limit = 2, format = .Json}, context.allocator), Map_Error.None)
		testing.expect(t, strings.contains(strings.to_string(b_j), `{"type":"truncated","limit":2}`))

		// Depth 1 has 3 callers (`c1`, `c2`, `c3`); with `depth = 2, limit = 3`, `c4` at depth 2 MUST trigger `truncated`!
		b_d2: strings.Builder
		strings.builder_init(&b_d2, context.allocator)
		defer strings.builder_destroy(&b_d2)
		testing.expect_value(t, run_callers(strings.to_writer(&b_d2), opts, Callers_Options{target = "itemOne", direction = .In, depth = 2, limit = 3, format = .Compact}, context.allocator), Map_Error.None)
		testing.expect(t, strings.contains(strings.to_string(b_d2), "truncated: limit=3"))

		b_ok: strings.Builder
		strings.builder_init(&b_ok, context.allocator)
		defer strings.builder_destroy(&b_ok)
		testing.expect_value(t, run_callers(strings.to_writer(&b_ok), opts, Callers_Options{target = "itemOne", direction = .In, depth = 2, limit = 4, format = .Compact}, context.allocator), Map_Error.None)
		testing.expect(t, !strings.contains(strings.to_string(b_ok), "truncated"))
	}

	// 5. `impact`:
	{
		b_c: strings.Builder
		strings.builder_init(&b_c, context.allocator)
		defer strings.builder_destroy(&b_c)
		testing.expect_value(t, run_impact(strings.to_writer(&b_c), opts, Impact_Options{target = "src/base.ts", limit = 2, format = .Compact}, context.allocator), Map_Error.None)
		testing.expect(t, strings.contains(strings.to_string(b_c), "truncated: limit=2 (pass --limit or narrow query)"))

		b_j: strings.Builder
		strings.builder_init(&b_j, context.allocator)
		defer strings.builder_destroy(&b_j)
		testing.expect_value(t, run_impact(strings.to_writer(&b_j), opts, Impact_Options{target = "src/base.ts", limit = 2, format = .Json}, context.allocator), Map_Error.None)
		testing.expect(t, strings.contains(strings.to_string(b_j), `{"type":"truncated","limit":2}`))

		b_ok: strings.Builder
		strings.builder_init(&b_ok, context.allocator)
		defer strings.builder_destroy(&b_ok)
		testing.expect_value(t, run_impact(strings.to_writer(&b_ok), opts, Impact_Options{target = "src/base.ts", limit = 4, format = .Compact}, context.allocator), Map_Error.None)
		testing.expect(t, !strings.contains(strings.to_string(b_ok), "truncated"))
	}

	// 6. `sql`:
	{
		b_c: strings.Builder
		strings.builder_init(&b_c, context.allocator)
		defer strings.builder_destroy(&b_c)
		testing.expect_value(t, run_sql(strings.to_writer(&b_c), opts, Sql_Options{
			query = "SELECT rel_path FROM files ORDER BY rel_path", limit = 2, format = .Compact,
		}, context.allocator), Map_Error.None)
		testing.expect(t, strings.contains(strings.to_string(b_c), "truncated: limit=2 (pass --limit or narrow query)"))

		b_j: strings.Builder
		strings.builder_init(&b_j, context.allocator)
		defer strings.builder_destroy(&b_j)
		testing.expect_value(t, run_sql(strings.to_writer(&b_j), opts, Sql_Options{
			query = "SELECT rel_path FROM files ORDER BY rel_path", limit = 2, format = .Json,
		}, context.allocator), Map_Error.None)
		testing.expect(t, strings.contains(strings.to_string(b_j), `{"type":"truncated","limit":2}`))

		b_ok: strings.Builder
		strings.builder_init(&b_ok, context.allocator)
		defer strings.builder_destroy(&b_ok)
		testing.expect_value(t, run_sql(strings.to_writer(&b_ok), opts, Sql_Options{
			query = "SELECT rel_path FROM files ORDER BY rel_path LIMIT 2", limit = 2, format = .Compact,
		}, context.allocator), Map_Error.None)
		testing.expect(t, !strings.contains(strings.to_string(b_ok), "truncated"))
	}
}

// =============================================================================
// Test 27: CSS Selector Deduplication Per Stylesheet (`.filter-btn`, `#toolbar`)
// =============================================================================

@(test)
test_css_selector_deduplication_per_stylesheet :: proc(t: ^testing.T) {
	root := _make_temp_project(t, "mimir-map-css-dedup-*")
	defer {
		_ = os.remove_all(root)
		delete(root, context.allocator)
	}

	_write_project_file(t, root, "src/buttons.css",
		".filter-btn { color: black; }\n" +
		".filter-btn:hover { color: blue; }\n" +
		".filter-btn.selected { font-weight: bold; }\n" +
		"#toolbar { display: flex; }\n" +
		"@media (min-width: 600px) {\n" +
		"  #toolbar .filter-btn { gap: 8px; }\n" +
		"  .selected:focus { outline: 2px solid; }\n" +
		"}\n" +
		"a[href=\"https://example.com\"] { color: green; }\n",
	)

	_write_project_file(t, root, "src/Filter.svelte", `<script lang="ts">
export const label = "ok";
</script>
<button class="filter-btn">{label}</button>
<style>
.filter-btn { color: black; }
.filter-btn:hover { color: blue; }
.filter-btn.selected { font-weight: bold; }
</style>
`)

	opts := Map_Options{project_root = root}
	res, err := sync_workspace(opts, context.allocator)
	testing.expect_value(t, err, Map_Error.None)
	testing.expect_value(t, res.caveats.parse_errors, i64(0))

	{
		db := _open_test_db_ro(t, root)
		defer _ = sqlite.close(&db)

		// Per-file deduplication in `src/buttons.css`: each unique selector emitted ONCE at its first occurrence!
		btn_cnt, _ := _query_single_i64(t, &db, `SELECT COUNT(*) FROM symbols s JOIN files f ON f.id = s.file_id WHERE f.rel_path = 'src/buttons.css' AND s.kind = 'selector' AND s.name = '.filter-btn';`)
		testing.expect_value(t, btn_cnt, i64(1))
		btn_line, _ := _query_single_i64(t, &db, `SELECT s.start_line FROM symbols s JOIN files f ON f.id = s.file_id WHERE f.rel_path = 'src/buttons.css' AND s.kind = 'selector' AND s.name = '.filter-btn';`)
		testing.expect_value(t, btn_line, i64(1))

		sel_cnt, _ := _query_single_i64(t, &db, `SELECT COUNT(*) FROM symbols s JOIN files f ON f.id = s.file_id WHERE f.rel_path = 'src/buttons.css' AND s.kind = 'selector' AND s.name = '.selected';`)
		testing.expect_value(t, sel_cnt, i64(1))
		sel_line, _ := _query_single_i64(t, &db, `SELECT s.start_line FROM symbols s JOIN files f ON f.id = s.file_id WHERE f.rel_path = 'src/buttons.css' AND s.kind = 'selector' AND s.name = '.selected';`)
		testing.expect_value(t, sel_line, i64(3))

		tb_cnt, _ := _query_single_i64(t, &db, `SELECT COUNT(*) FROM symbols s JOIN files f ON f.id = s.file_id WHERE f.rel_path = 'src/buttons.css' AND s.kind = 'selector' AND s.name = '#toolbar';`)
		testing.expect_value(t, tb_cnt, i64(1))

		com_cnt, _ := _query_single_i64(t, &db, `SELECT COUNT(*) FROM symbols WHERE kind = 'selector' AND name = '.com';`)
		testing.expect_value(t, com_cnt, i64(0))

		// Embedded `<style>` in `src/Filter.svelte` ALSO deduplicates `.filter-btn` & `.selected` independently!
		sv_btn, _ := _query_single_i64(t, &db, `SELECT COUNT(*) FROM symbols s JOIN files f ON f.id = s.file_id WHERE f.rel_path = 'src/Filter.svelte' AND s.kind = 'selector' AND s.name = '.filter-btn';`)
		testing.expect_value(t, sv_btn, i64(1))
		sv_sel, _ := _query_single_i64(t, &db, `SELECT COUNT(*) FROM symbols s JOIN files f ON f.id = s.file_id WHERE f.rel_path = 'src/Filter.svelte' AND s.kind = 'selector' AND s.name = '.selected';`)
		testing.expect_value(t, sv_sel, i64(1))
	}
}

// =============================================================================
// Test 28: `run_show` Target Extraction (TS Function, Method, Svelte, CSS Var, Shrunk/Missing File)
// =============================================================================

@(test)
test_show_target_extraction_multi_dialect :: proc(t: ^testing.T) {
	root := _make_temp_project(t, "mimir-map-show-dialects-*")
	defer {
		_ = os.remove_all(root)
		delete(root, context.allocator)
	}

	_write_project_file(t, root, "src/tasks.ts",
		"export type Priority = \"low\" | \"high\";\n" +
		"\n" +
		"// Line 3 comment\n" +
		"export function formatPriority(p: Priority): string {\n" +
		"  if (p === \"high\") {\n" +
		"    return \"HIGH\";\n" +
		"  }\n" +
		"  return \"low\";\n" +
		"}\n" +
		"\n" +
		"export class TaskBox {\n" +
		"  label(p: Priority): string {\n" +
		"    return formatPriority(p);\n" +
		"  }\n" +
		"}\n",
	)

	_write_project_file(t, root, "src/Card.svelte",
		"<script lang=\"ts\">\n" +
		"export let title = \"demo\";\n" +
		"</script>\n" +
		"{#snippet badge(text: string)}\n" +
		"  <span class=\"badge\">{text}</span>\n" +
		"{/snippet}\n" +
		"<section>{@render badge(title)}</section>\n",
	)

	_write_project_file(t, root, "src/theme.css",
		":root {\n" +
		"  --brand-accent: #3b82f6;\n" +
		"  --brand-muted: #64748b;\n" +
		"}\n",
	)

	opts := Map_Options{project_root = root}

	// 1. TS exported function (lines 4-9) in compact & strict JSONL.
	{
		b_c: strings.Builder
		strings.builder_init(&b_c, context.allocator)
		defer strings.builder_destroy(&b_c)
		testing.expect_value(t, run_show(strings.to_writer(&b_c), opts, Show_Options{
			target = "src/tasks.ts#formatPriority",
			format = .Compact,
		}, context.allocator), Map_Error.None)
		out := strings.to_string(b_c)
		testing.expect(t, strings.contains(out, "=== src/tasks.ts:4-9 [exported fn] formatPriority ==="), "expected exact header with lines 4-9")
		testing.expect(t, strings.contains(out, "4 | export function formatPriority(p: Priority): string {"), "expected line 4")
		testing.expect(t, strings.contains(out, "9 | }"), "expected closing brace on line 9")
		testing.expect(t, !strings.contains(out, "TaskBox"), "must not leak unrelated class below target")

		b_j: strings.Builder
		strings.builder_init(&b_j, context.allocator)
		defer strings.builder_destroy(&b_j)
		testing.expect_value(t, run_show(strings.to_writer(&b_j), opts, Show_Options{
			target = "src/tasks.ts:5",
			format = .Json,
		}, context.allocator), Map_Error.None)
		jout := strings.to_string(b_j)
		_assert_valid_jsonl(t, jout)
		testing.expect(t, strings.contains(jout, `"type":"target"`))
		testing.expect(t, strings.contains(jout, `"qualname":"formatPriority"`))
		testing.expect(t, strings.contains(jout, `"start_line":4,"end_line":9`))
		testing.expect(t, strings.contains(jout, `"est_tokens":`))
		testing.expect(t, strings.contains(jout, `"type":"caveats"`))
	}

	// 2. Class method via `file#Class.method` (lines 12-14).
	{
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		testing.expect_value(t, run_show(strings.to_writer(&b), opts, Show_Options{
			target = "src/tasks.ts#TaskBox.label",
			format = .Compact,
		}, context.allocator), Map_Error.None)
		out := strings.to_string(b)
		testing.expect(t, strings.contains(out, "=== src/tasks.ts:12-14 [internal method] TaskBox.label ==="))
		testing.expect(t, strings.contains(out, "12 |   label(p: Priority): string {"))
		testing.expect(t, strings.contains(out, "14 |   }"))
	}

	// 3. Svelte component AND Svelte `{#snippet}` symbol.
	{
		b_comp: strings.Builder
		strings.builder_init(&b_comp, context.allocator)
		defer strings.builder_destroy(&b_comp)
		testing.expect_value(t, run_show(strings.to_writer(&b_comp), opts, Show_Options{
			target = "src/Card.svelte#Card",
			format = .Compact,
		}, context.allocator), Map_Error.None)
		out_comp := strings.to_string(b_comp)
		testing.expect(t, strings.contains(out_comp, "=== src/Card.svelte:1-7 [default component] Card ==="))
		testing.expect(t, strings.contains(out_comp, "1 | <script lang=\"ts\">"))
		testing.expect(t, strings.contains(out_comp, "7 | <section>{@render badge(title)}</section>"))

		b_snip: strings.Builder
		strings.builder_init(&b_snip, context.allocator)
		defer strings.builder_destroy(&b_snip)
		testing.expect_value(t, run_show(strings.to_writer(&b_snip), opts, Show_Options{
			target = "src/Card.svelte#badge",
			format = .Compact,
		}, context.allocator), Map_Error.None)
		out_snip := strings.to_string(b_snip)
		testing.expect(t, strings.contains(out_snip, "=== src/Card.svelte:4-6 [internal snippet] badge ==="))
		testing.expect(t, strings.contains(out_snip, "4 | {#snippet badge(text: string)}"))
		testing.expect(t, strings.contains(out_snip, "6 | {/snippet}"))
	}

	// 4. CSS custom property (`--brand-accent`).
	{
		b_css: strings.Builder
		strings.builder_init(&b_css, context.allocator)
		defer strings.builder_destroy(&b_css)
		testing.expect_value(t, run_show(strings.to_writer(&b_css), opts, Show_Options{
			target = "src/theme.css#--brand-accent",
			format = .Compact,
		}, context.allocator), Map_Error.None)
		out_css := strings.to_string(b_css)
		testing.expect(t, strings.contains(out_css, "=== src/theme.css:2-2 [exported cssvar] --brand-accent ==="))
		testing.expect(t, strings.contains(out_css, "2 |   --brand-accent: #3b82f6;"))
	}

	// 5. Shrunk & deleted files under `--no-sync` must NEVER panic (graceful clamp / `.Not_Found`).
	{
		no_sync_opts := Map_Options{project_root = root, no_sync = true}

		// Shrink `src/tasks.ts` below `TaskBox.label`'s indexed byte offsets.
		_write_project_file(t, root, "src/tasks.ts", "export const tiny = 1;\n")
		b_shrunk: strings.Builder
		strings.builder_init(&b_shrunk, context.allocator)
		defer strings.builder_destroy(&b_shrunk)
		testing.expect_value(t, run_show(strings.to_writer(&b_shrunk), no_sync_opts, Show_Options{
			target = "src/tasks.ts#TaskBox.label",
			format = .Compact,
		}, context.allocator), Map_Error.None)

		// Delete `src/theme.css` on disk while querying with `--no-sync` -> `.Not_Found`.
		css_abs, _ := _join_path_alloc(root, "src/theme.css", context.allocator)
		defer delete(css_abs, context.allocator)
		_ = os.remove(css_abs)
		b_gone: strings.Builder
		strings.builder_init(&b_gone, context.allocator)
		defer strings.builder_destroy(&b_gone)
		testing.expect_value(t, run_show(strings.to_writer(&b_gone), no_sync_opts, Show_Options{
			target = "src/theme.css#--brand-accent",
			format = .Compact,
		}, context.allocator), Map_Error.Not_Found)
	}
}

// =============================================================================
// Test 29: `run_show` `--with-types` (Barrel Re-Exports + Callees + Large Class Outline) & `--with-callers` (`this.<member>`)
// =============================================================================

@(test)
test_show_with_types_barrels_callees_and_callers :: proc(t: ^testing.T) {
	root := _make_temp_project(t, "mimir-map-show-ctx-*")
	defer {
		_ = os.remove_all(root)
		delete(root, context.allocator)
	}

	_write_project_file(t, root, "src/lib/types.ts",
		"export type TaskPriority = \"low\" | \"medium\" | \"high\";\n" +
		"\n" +
		"export interface TaskItem {\n" +
		"  id: string;\n" +
		"  priority: TaskPriority;\n" +
		"}\n" +
		"\n" +
		"export enum TaskState {\n" +
		"  Open = \"open\",\n" +
		"  Done = \"done\",\n" +
		"}\n",
	)

	// Barrel re-exporting all types from `./types`.
	_write_project_file(t, root, "src/lib/index.ts",
		"export { TaskPriority, TaskItem, TaskState } from \"./types\";\n",
	)

	_write_project_file(t, root, "src/lib/fmt.ts",
		"export function capitalize(s: string): string {\n" +
		"  return s.slice(0, 1).toUpperCase() + s.slice(1);\n" +
		"}\n",
	)

	_write_project_file(t, root, "src/lib/tasks.ts",
		"import { TaskPriority, TaskItem, TaskState } from \"./index\";\n" +
		"import { capitalize } from \"./fmt\";\n" +
		"\n" +
		"export function formatTask(item: TaskItem, state: TaskState): string {\n" +
		"  const p: TaskPriority = item.priority;\n" +
		"  return capitalize(p) + \":\" + state;\n" +
		"}\n",
	)

	_write_project_file(t, root, "src/lib/store.ts",
		"import { TaskItem, TaskState } from \"./index\";\n" +
		"import { formatTask } from \"./tasks\";\n" +
		"\n" +
		"export class TaskStore {\n" +
		"  render(item: TaskItem): string {\n" +
		"    return this.formatEntry(item);\n" +
		"  }\n" +
		"  formatEntry(item: TaskItem): string {\n" +
		"    return formatTask(item, TaskState.Open);\n" +
		"  }\n" +
		"}\n",
	)

	// Build a large class (> 85 lines) to verify automatic member outline degradation.
	big_sb: strings.Builder
	strings.builder_init(&big_sb, context.allocator)
	defer strings.builder_destroy(&big_sb)
	strings.write_string(&big_sb, "export class BigClient {\n")
	strings.write_string(&big_sb, "  connect(): void {\n    return;\n  }\n")
	for i in 0 ..< 85 {
		_ = fmt.sbprintf(&big_sb, "  // padding line %d\n", i)
	}
	strings.write_string(&big_sb, "  disconnect(): void {\n    return;\n  }\n}\n")
	_write_project_file(t, root, "src/lib/big_client.ts", strings.to_string(big_sb))

	_write_project_file(t, root, "src/lib/use_big.ts",
		"import { BigClient } from \"./big_client\";\n" +
		"export function runClient(c: BigClient): void {\n" +
		"  c.connect();\n" +
		"}\n",
	)

	opts := Map_Options{project_root = root}

	// 1. `--with-types` + `--with-callers` on `formatTask` (compact + strict JSONL).
	{
		b_c: strings.Builder
		strings.builder_init(&b_c, context.allocator)
		defer strings.builder_destroy(&b_c)
		testing.expect_value(t, run_show(strings.to_writer(&b_c), opts, Show_Options{
			target       = "src/lib/tasks.ts#formatTask",
			with_types   = true,
			with_callers = true,
			format       = .Compact,
		}, context.allocator), Map_Error.None)
		out := strings.to_string(b_c)
		testing.expect(t, strings.contains(out, "=== src/lib/tasks.ts:4-7 [exported fn] formatTask ==="))
		testing.expect(t, strings.contains(out, "--- types (3) ---"), "expected all 3 barrel-resolved types")
		testing.expect(t, strings.contains(out, "=== src/lib/types.ts:1-1 [exported type] TaskPriority ==="))
		testing.expect(t, strings.contains(out, "=== src/lib/types.ts:3-6 [exported iface] TaskItem ==="))
		testing.expect(t, strings.contains(out, "=== src/lib/types.ts:8-11 [exported enum] TaskState ==="))
		testing.expect(t, strings.contains(out, "--- callees (1) ---"))
		testing.expect(t, strings.contains(out, "src/lib/fmt.ts:1 [fn] capitalize ::"))
		testing.expect(t, strings.contains(out, "--- callers (1) ---"))
		testing.expect(t, strings.contains(out, "src/lib/store.ts:9 TaskStore.formatEntry (method)"))

		b_j: strings.Builder
		strings.builder_init(&b_j, context.allocator)
		defer strings.builder_destroy(&b_j)
		testing.expect_value(t, run_show(strings.to_writer(&b_j), opts, Show_Options{
			target       = "src/lib/tasks.ts#formatTask",
			with_types   = true,
			with_callers = true,
			format       = .Json,
		}, context.allocator), Map_Error.None)
		jout := strings.to_string(b_j)
		_assert_valid_jsonl(t, jout)
		testing.expect(t, strings.contains(jout, `"type":"target"`))
		testing.expect(t, strings.contains(jout, `"type":"context_type","path":"src/lib/types.ts","qualname":"TaskPriority"`))
		testing.expect(t, strings.contains(jout, `"type":"context_type","path":"src/lib/types.ts","qualname":"TaskItem"`))
		testing.expect(t, strings.contains(jout, `"type":"context_type","path":"src/lib/types.ts","qualname":"TaskState"`))
		testing.expect(t, strings.contains(jout, `"type":"context_callee","path":"src/lib/fmt.ts","qualname":"capitalize"`))
		testing.expect(t, strings.contains(jout, `"type":"context_caller","path":"src/lib/store.ts","qualname":"TaskStore.formatEntry"`))
		testing.expect(t, strings.contains(jout, `"type":"caveats"`))
	}

	// 2. Direct exact caller via `this.<member>` (`TaskStore.render` -> `this.formatEntry`).
	{
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		testing.expect_value(t, run_show(strings.to_writer(&b), opts, Show_Options{
			target       = "src/lib/store.ts#TaskStore.formatEntry",
			with_callers = true,
			format       = .Compact,
		}, context.allocator), Map_Error.None)
		out := strings.to_string(b)
		testing.expect(t, strings.contains(out, "--- callers (1) ---"))
		testing.expect(t, strings.contains(out, "src/lib/store.ts:6 TaskStore.render (method)"))
	}

	// 3. Large referenced class degrades cleanly to member outline instead of dumping 90+ lines.
	{
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		testing.expect_value(t, run_show(strings.to_writer(&b), opts, Show_Options{
			target     = "src/lib/use_big.ts#runClient",
			with_types = true,
			format     = .Compact,
		}, context.allocator), Map_Error.None)
		out := strings.to_string(b)
		testing.expect(t, strings.contains(out, "=== src/lib/big_client.ts:"))
		testing.expect(t, strings.contains(out, "member outline"))
		testing.expect(t, strings.contains(out, "connect"))
		testing.expect(t, strings.contains(out, "disconnect"))
		testing.expect(t, !strings.contains(out, "padding line 42"), "huge class body should be summarized as outline")
	}
}

// =============================================================================
// Test 30: `run_show` `--budget` Priority, Target Line Truncation, Ambiguous Target, `--no-sync` & 0555
// =============================================================================

@(test)
test_show_budget_ambiguous_and_readonly_0555 :: proc(t: ^testing.T) {
	root := _make_temp_project(t, "mimir-map-show-budget-*")
	defer {
		_ = os.remove_all(root)
		delete(root, context.allocator)
	}

	_write_project_file(t, root, "src/types.ts",
		"export interface AlphaCfg {\n" +
		"  endpoint: string;\n" +
		"  timeoutMs: number;\n" +
		"  retries: number;\n" +
		"}\n" +
		"export interface BetaCfg {\n" +
		"  region: string;\n" +
		"  bucket: string;\n" +
		"  prefix: string;\n" +
		"}\n",
	)
	_write_project_file(t, root, "src/helper.ts",
		"export function logMetric(name: string, value: number): void {\n" +
		"  void name;\n" +
		"  void value;\n" +
		"}\n",
	)
	_write_project_file(t, root, "src/main.ts",
		"import { AlphaCfg, BetaCfg } from \"./types\";\n" +
		"import { logMetric } from \"./helper\";\n" +
		"\n" +
		"export function syncAll(a: AlphaCfg, b: BetaCfg): string {\n" +
		"  logMetric(\"sync\", a.retries);\n" +
		"  const url = a.endpoint + \"/\" + b.bucket;\n" +
		"  const tag = b.region + \":\" + b.prefix;\n" +
		"  return url + \"#\" + tag;\n" +
		"}\n",
	)
	_write_project_file(t, root, "src/caller.ts",
		"import { syncAll } from \"./main\";\n" +
		"export function boot(): string {\n" +
		"  return syncAll({ endpoint: \"a\", timeoutMs: 1, retries: 2 }, { region: \"eu\", bucket: \"b\", prefix: \"p\" });\n" +
		"}\n",
	)
	_write_project_file(t, root, "src/dup1.ts", "export function handle(): number { return 1; }\n")
	_write_project_file(t, root, "src/dup2.ts", "export function handle(): number { return 2; }\n")

	// 1. `--no-sync` on missing index -> `.Index_Missing`.
	{
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		testing.expect_value(t, run_show(strings.to_writer(&b), Map_Options{
			project_root = root,
			no_sync      = true,
		}, Show_Options{target = "syncAll", format = .Compact}, context.allocator), Map_Error.Index_Missing)
	}

	opts := Map_Options{project_root = root}

	// 2. Medium budget: keeps full target + first type (`AlphaCfg`), omits later context items deterministically.
	//    `syncAll` code is ~218 bytes (~55 tokens); `AlphaCfg` is ~92 bytes (~23 tokens) -> total ~78 tokens.
	//    Budget = 85 fits target + AlphaCfg, omits BetaCfg + callee + caller!
	{
		b_c: strings.Builder
		strings.builder_init(&b_c, context.allocator)
		defer strings.builder_destroy(&b_c)
		testing.expect_value(t, run_show(strings.to_writer(&b_c), opts, Show_Options{
			target       = "src/main.ts#syncAll",
			with_types   = true,
			with_callers = true,
			budget       = 85,
			format       = .Compact,
		}, context.allocator), Map_Error.None)
		out := strings.to_string(b_c)
		testing.expect(t, strings.contains(out, "=== src/main.ts:4-9 [exported fn] syncAll ==="))
		testing.expect(t, strings.contains(out, "9 | }"), "target must remain complete under budget=85")
		testing.expect(t, strings.contains(out, "AlphaCfg"), "priority 2 first type must fit under budget=85")
		testing.expect(t, !strings.contains(out, "=== src/types.ts:6-10"), "second type must be omitted under budget=85")
		testing.expect(t, strings.contains(out, "truncated: budget=85 tokens (omitted "))

		b_j: strings.Builder
		strings.builder_init(&b_j, context.allocator)
		defer strings.builder_destroy(&b_j)
		testing.expect_value(t, run_show(strings.to_writer(&b_j), opts, Show_Options{
			target       = "src/main.ts#syncAll",
			with_types   = true,
			with_callers = true,
			budget       = 85,
			format       = .Json,
		}, context.allocator), Map_Error.None)
		jout := strings.to_string(b_j)
		_assert_valid_jsonl(t, jout)
		testing.expect(t, strings.contains(jout, `"type":"target"`))
		testing.expect(t, strings.contains(jout, `"type":"context_type","path":"src/types.ts","qualname":"AlphaCfg"`))
		testing.expect(t, strings.contains(jout, `"type":"truncated","budget":85,"est_tokens":`))
	}

	// 3. Tiny budget (budget=25 -> 100 bytes): truncates target cleanly on line boundary and omits all context items.
	{
		b_c: strings.Builder
		strings.builder_init(&b_c, context.allocator)
		defer strings.builder_destroy(&b_c)
		testing.expect_value(t, run_show(strings.to_writer(&b_c), opts, Show_Options{
			target       = "src/main.ts#syncAll",
			with_types   = true,
			with_callers = true,
			budget       = 25,
			format       = .Compact,
		}, context.allocator), Map_Error.None)
		out := strings.to_string(b_c)
		testing.expect(t, strings.contains(out, "4 | export function syncAll(a: AlphaCfg, b: BetaCfg): string {"))
		testing.expect(t, strings.contains(out, "5 |   logMetric(\"sync\", a.retries);"))
		testing.expect(t, !strings.contains(out, "9 | }"), "target must be truncated before final line")
		testing.expect(t, !strings.contains(out, "--- types"), "no context types emitted when target is truncated")
		testing.expect(t, strings.contains(out, "truncated: budget=25 tokens (target truncated at line 5; omitted 4 context items:"))

		b_j: strings.Builder
		strings.builder_init(&b_j, context.allocator)
		defer strings.builder_destroy(&b_j)
		testing.expect_value(t, run_show(strings.to_writer(&b_j), opts, Show_Options{
			target       = "src/main.ts#syncAll",
			with_types   = true,
			with_callers = true,
			budget       = 25,
			format       = .Json,
		}, context.allocator), Map_Error.None)
		jout := strings.to_string(b_j)
		_assert_valid_jsonl(t, jout)
		testing.expect(t, strings.contains(jout, `"type":"truncated","budget":25,`))
		testing.expect(t, strings.contains(jout, `"omitted":4,"target_truncated":true}`))
	}

	// 4. Ambiguous bare target -> `.Ambiguous_Target` + escaped JSONL disambiguation.
	{
		b_c: strings.Builder
		strings.builder_init(&b_c, context.allocator)
		defer strings.builder_destroy(&b_c)
		testing.expect_value(t, run_show(strings.to_writer(&b_c), opts, Show_Options{
			target = "handle",
			format = .Compact,
		}, context.allocator), Map_Error.Ambiguous_Target)
		testing.expect(t, strings.contains(strings.to_string(b_c), "src/dup1.ts#handle"))
		testing.expect(t, strings.contains(strings.to_string(b_c), "src/dup2.ts#handle"))

		b_j: strings.Builder
		strings.builder_init(&b_j, context.allocator)
		defer strings.builder_destroy(&b_j)
		testing.expect_value(t, run_show(strings.to_writer(&b_j), opts, Show_Options{
			target = "handle",
			format = .Json,
		}, context.allocator), Map_Error.Ambiguous_Target)
		jout := strings.to_string(b_j)
		_assert_valid_jsonl(t, jout)
		testing.expect(t, strings.contains(jout, `"type":"disambiguate","target":"src/dup1.ts#handle"`))
		testing.expect(t, strings.contains(jout, `"type":"disambiguate","target":"src/dup2.ts#handle"`))
	}

	// 5. Read-only `chmod 0555` cache directory compatibility (both auto-sync & `--no-sync`).
	{
		cache_dir, _ := _join_path_alloc(root, ".mimir/cache", context.allocator)
		defer delete(cache_dir, context.allocator)
		_ = os.change_mode(cache_dir, os.perm(0o555))
		defer _ = os.change_mode(cache_dir, os.perm(0o755))

		b_ro: strings.Builder
		strings.builder_init(&b_ro, context.allocator)
		defer strings.builder_destroy(&b_ro)
		testing.expect_value(t, run_show(strings.to_writer(&b_ro), opts, Show_Options{
			target     = "src/main.ts#syncAll",
			with_types = true,
			format     = .Compact,
		}, context.allocator), Map_Error.None)
		testing.expect(t, strings.contains(strings.to_string(b_ro), "=== src/main.ts:4-9 [exported fn] syncAll ==="))

		b_ns: strings.Builder
		strings.builder_init(&b_ns, context.allocator)
		defer strings.builder_destroy(&b_ns)
		testing.expect_value(t, run_show(strings.to_writer(&b_ns), Map_Options{
			project_root = root,
			no_sync      = true,
		}, Show_Options{
			target       = "src/main.ts#syncAll",
			with_callers = true,
			format       = .Json,
		}, context.allocator), Map_Error.None)
		_assert_valid_jsonl(t, strings.to_string(b_ns))
	}
}

// =============================================================================
// Test 31: `run_show` Red-Team Edge Cases (B1/B2/M1-M5 & All 7 Test Gaps)
// =============================================================================

@(test)
test_show_redteam_utf8_crlf_callers_barrels_outline_and_symlink_nosync :: proc(t: ^testing.T) {
	root := _make_temp_project(t, "mimir-map-show-rt-*")
	defer {
		_ = os.remove_all(root)
		delete(root, context.allocator)
	}

	// Outside file used for symlink-swap attack under `--no-sync`.
	outside_root := _make_temp_project(t, "mimir-map-show-outside-*")
	defer {
		_ = os.remove_all(outside_root)
		delete(outside_root, context.allocator)
	}
	_write_project_file(t, outside_root, "secret.txt", "TOP_SECRET_OUTSIDE_CONTENT\n")
	outside_secret, _ := _join_path_alloc(outside_root, "secret.txt", context.allocator)
	defer delete(outside_secret, context.allocator)

	// Gap 1: Multi-byte UTF-8 (emoji, CJK, German umlauts) single-line & multi-line targets
	//        (including a target whose byte 4 falls directly inside a 4-byte emoji / 3-byte CJK rune!).
	_write_project_file(t, root, "src/utf8.ts",
		"export const gruss = \"🚀日本語über\";\n" +
		"export function greetUtf8(): string {\n" +
		"  return \"🚀日本語über\";\n" +
		"}\n" +
		"const x = \"🚀日本語\";\n",
	)

	// Gap 2: CRLF file without trailing newline (targets on line 1 and last line).
	_write_project_file(t, root, "src/crlf.ts",
		"export function firstCrlf(): number {\r\n" +
		"  return 1;\r\n" +
		"}\r\n" +
		"export const lastCrlf = 42;",
	)

	// Gap 3 & 4: Class target (nested methods' types/callees, self-type param NOT caller,
	//            `export default fn` & `export { fn }` NOT `<module>` callers, barrel alias!).
	_write_project_file(t, root, "src/model.ts",
		"export type UserRole = \"admin\" | \"user\";\n" +
		"export function auditLog(msg: string): void {\n" +
		"  void msg;\n" +
		"}\n",
	)
	_write_project_file(t, root, "src/service.ts",
		"import { UserRole, auditLog } from \"./model\";\n" +
		"\n" +
		"export class AuthService {\n" +
		"  check(role: UserRole, other: AuthService): boolean {\n" +
		"    auditLog(role);\n" +
		"    return other === this;\n" +
		"  }\n" +
		"}\n" +
		"\n" +
		"function baseAction(): number {\n" +
		"  return 99;\n" +
		"}\n" +
		"export { baseAction as aliasedAction };\n" +
		"export default function defaultAction(): number {\n" +
		"  return baseAction();\n" +
		"}\n",
	)
	_write_project_file(t, root, "src/barrel.ts",
		"export { AuthService, aliasedAction as barrelAction } from \"./service\";\n",
	)
	_write_project_file(t, root, "src/consumer.ts",
		"import { AuthService, barrelAction } from \"./barrel\";\n" +
		"import defaultAction from \"./service\";\n" +
		"\n" +
		"export function runConsumer(): number {\n" +
		"  const svc = new AuthService();\n" +
		"  void svc;\n" +
		"  return barrelAction() + defaultAction();\n" +
		"}\n",
	)

	// Gap 6: Mid-line declaration (`export const a = 1, b = 2;`) + file later emptied / symlink-swapped.
	_write_project_file(t, root, "src/midline.ts",
		"export const alphaVal = 1, betaVal = 2;\n",
	)
	_write_project_file(t, root, "src/swapme.ts",
		"export function swapTarget(): string {\n" +
		"  return \"inside\";\n" +
		"}\n",
	)

	// Gap 7: Huge class (> 48 members + > 80 lines) + `new MegaBox()` + duplicate caller lines.
	mega_sb: strings.Builder
	strings.builder_init(&mega_sb, context.allocator)
	defer strings.builder_destroy(&mega_sb)
	strings.write_string(&mega_sb, "export class MegaBox {\n")
	for i in 0 ..< 52 {
		_ = fmt.sbprintf(&mega_sb, "  m%d(): number {{ return %d; }}\n", i, i)
	}
	strings.write_string(&mega_sb, "  // extra padding\n")
	for i in 0 ..< 35 {
		_ = fmt.sbprintf(&mega_sb, "  // pad %d\n", i)
	}
	strings.write_string(&mega_sb, "}\n")
	_write_project_file(t, root, "src/mega.ts", strings.to_string(mega_sb))

	// Huge non-class interface (> 120 lines) to verify unlimited-budget truncation marker (M2).
	huge_if_sb: strings.Builder
	strings.builder_init(&huge_if_sb, context.allocator)
	defer strings.builder_destroy(&huge_if_sb)
	strings.write_string(&huge_if_sb, "export interface HugeSchema {\n")
	for i in 0 ..< 130 {
		_ = fmt.sbprintf(&huge_if_sb, "  field%d: string;\n", i)
	}
	strings.write_string(&huge_if_sb, "}\n")
	_write_project_file(t, root, "src/huge_schema.ts", strings.to_string(huge_if_sb))

	// Moderate class whose full body exceeds `--budget 65` while its member outline fits cleanly,
	// and whose outline exceeds `--budget 25` (testing Priority 2 -> Priority 3 consistency on `new`).
	_write_project_file(t, root, "src/med.ts",
		"export class MedBox {\n" +
		"  a(): number {\n" +
		"    const step1 = 100 + 200;\n" +
		"    const step2 = step1 * 2;\n" +
		"    return step2;\n" +
		"  }\n" +
		"  b(): number {\n" +
		"    const step1 = 300 + 400;\n" +
		"    const step2 = step1 * 3;\n" +
		"    return step2;\n" +
		"  }\n" +
		"  c(): number {\n" +
		"    const step1 = 500 + 600;\n" +
		"    const step2 = step1 * 4;\n" +
		"    return step2;\n" +
		"  }\n" +
		"}\n",
	)
	_write_project_file(t, root, "src/use_boxes.ts",
		"import { MegaBox } from \"./mega\";\n" +
		"import { MedBox } from \"./med\";\n" +
		"import { HugeSchema } from \"./huge_schema\";\n" +
		"export function makeMega(): MegaBox {\n" +
		"  return new MegaBox();\n" +
		"}\n" +
		"export function makeMed(): MedBox {\n" +
		"  return new MedBox();\n" +
		"}\n" +
		"export function readHuge(s: HugeSchema): string {\n" +
		"  return s.field0;\n" +
		"}\n" +
		"export function multiCaller(): void {\n" +
		"  makeMed();\n" +
		"  makeMed();\n" +
		"}\n",
	)

	opts := Map_Options{project_root = root}

	// --- Verify Gap 1: `--budget 1` & mid-rune `--budget 3` on single-line AND multi-line UTF-8 targets ---
	{
		for tgt in ([?]string{"src/utf8.ts#gruss", "src/utf8.ts#greetUtf8"}) {
			b_c: strings.Builder
			strings.builder_init(&b_c, context.allocator)
			defer strings.builder_destroy(&b_c)
			testing.expect_value(t, run_show(strings.to_writer(&b_c), opts, Show_Options{
				target = tgt,
				budget = 1,
				format = .Compact,
			}, context.allocator), Map_Error.None)
			out := strings.to_string(b_c)
			testing.expect(t, strings.contains(out, "truncated: budget=1 tokens (target truncated at line"))

			b_j: strings.Builder
			strings.builder_init(&b_j, context.allocator)
			defer strings.builder_destroy(&b_j)
			testing.expect_value(t, run_show(strings.to_writer(&b_j), opts, Show_Options{
				target = tgt,
				budget = 1,
				format = .Json,
			}, context.allocator), Map_Error.None)
			jout := strings.to_string(b_j)
			_assert_valid_jsonl(t, jout)
			testing.expect(t, strings.contains(jout, `"type":"truncated","budget":1,`))
			testing.expect(t, strings.contains(jout, `"target_truncated":true}`))
			testing.expect(t, strings.contains(jout, `"est_tokens":1}`), "budget=1 single/multi-line target must cap est_tokens <= 1")
		}

		// `const x = "🚀日本語";` -> byte 12 falls mid-emoji (`🚀` is bytes 11..14) -> budget=3 (12 bytes) MUST roll back to valid UTF-8!
		b_mid_utf8: strings.Builder
		strings.builder_init(&b_mid_utf8, context.allocator)
		defer strings.builder_destroy(&b_mid_utf8)
		testing.expect_value(t, run_show(strings.to_writer(&b_mid_utf8), opts, Show_Options{
			target = "src/utf8.ts#x",
			budget = 3,
			format = .Json,
		}, context.allocator), Map_Error.None)
		j_utf8 := strings.to_string(b_mid_utf8)
		_assert_valid_jsonl(t, j_utf8)
		testing.expect(t, !strings.contains(j_utf8, `\uFFFD`), "UTF-8 rollback must not produce invalid bytes / U+FFFD")
		testing.expect(t, strings.contains(j_utf8, `"target_truncated":true}`))
	}

	// --- Verify Gap 2: CRLF file without trailing newline (line 1 and last line) ---
	{
		b1: strings.Builder
		strings.builder_init(&b1, context.allocator)
		defer strings.builder_destroy(&b1)
		testing.expect_value(t, run_show(strings.to_writer(&b1), opts, Show_Options{
			target = "src/crlf.ts#firstCrlf",
			format = .Compact,
		}, context.allocator), Map_Error.None)
		out1 := strings.to_string(b1)
		testing.expect(t, strings.contains(out1, "=== src/crlf.ts:1-3 [exported fn] firstCrlf ==="))
		testing.expect(t, strings.contains(out1, "1 | export function firstCrlf(): number {"))
		testing.expect(t, strings.contains(out1, "3 | }"))
		testing.expect(t, !strings.contains(out1, "\r"), "compact CRLF output must strip raw CR")

		b2: strings.Builder
		strings.builder_init(&b2, context.allocator)
		defer strings.builder_destroy(&b2)
		testing.expect_value(t, run_show(strings.to_writer(&b2), opts, Show_Options{
			target = "src/crlf.ts#lastCrlf",
			format = .Compact,
		}, context.allocator), Map_Error.None)
		out2 := strings.to_string(b2)
		testing.expect(t, strings.contains(out2, "=== src/crlf.ts:4-4 [exported const] lastCrlf ==="))
		testing.expect(t, strings.contains(out2, "4 | export const lastCrlf = 42;"))
		testing.expect(t, !strings.contains(out2, "\r"))
	}

	// --- Verify Gap 3 & B1: Class target nested types/callees + non-call refs excluded from callers ---
	{
		b_cls: strings.Builder
		strings.builder_init(&b_cls, context.allocator)
		defer strings.builder_destroy(&b_cls)
		testing.expect_value(t, run_show(strings.to_writer(&b_cls), opts, Show_Options{
			target       = "src/service.ts#AuthService",
			with_types   = true,
			with_callers = true,
			format       = .Compact,
		}, context.allocator), Map_Error.None)
		out_cls := strings.to_string(b_cls)
		testing.expect(t, strings.contains(out_cls, "--- types (1) ---"))
		testing.expect(t, strings.contains(out_cls, "=== src/model.ts:1-1 [exported type] UserRole ==="))
		testing.expect(t, strings.contains(out_cls, "--- callees (1) ---"))
		testing.expect(t, strings.contains(out_cls, "src/model.ts:2 [fn] auditLog ::"))
		testing.expect(t, strings.contains(out_cls, "--- callers (1) ---"))
		testing.expect(t, strings.contains(out_cls, "src/consumer.ts:5 runConsumer (fn)"))
		testing.expect(t, !strings.contains(out_cls, "AuthService.check (method)"), "type ref `other: AuthService` must NOT be reported as caller")

		// `export default function defaultAction` must NOT report `<module>` as caller!
		b_def: strings.Builder
		strings.builder_init(&b_def, context.allocator)
		defer strings.builder_destroy(&b_def)
		testing.expect_value(t, run_show(strings.to_writer(&b_def), opts, Show_Options{
			target       = "src/service.ts#defaultAction",
			with_callers = true,
			format       = .Compact,
		}, context.allocator), Map_Error.None)
		out_def := strings.to_string(b_def)
		testing.expect(t, strings.contains(out_def, "--- callers (1) ---"))
		testing.expect(t, strings.contains(out_def, "src/consumer.ts:7 runConsumer (fn)"))
		testing.expect(t, !strings.contains(out_def, "<module>"), "export default must NOT report <module> as caller")
	}

	// --- Verify Gap 4: Canonical resolution on barrel re-export & export_alias ---
	{
		b_bar: strings.Builder
		strings.builder_init(&b_bar, context.allocator)
		defer strings.builder_destroy(&b_bar)
		testing.expect_value(t, run_show(strings.to_writer(&b_bar), opts, Show_Options{
			target       = "src/barrel.ts#barrelAction",
			with_callers = true,
			format       = .Compact,
		}, context.allocator), Map_Error.None)
		out_bar := strings.to_string(b_bar)
		testing.expect(t, strings.contains(out_bar, "=== src/service.ts:10-12 [exported fn] baseAction ==="), "barrel alias must follow canonical target")
		testing.expect(t, strings.contains(out_bar, "src/service.ts:15 defaultAction (fn)"))
		testing.expect(t, strings.contains(out_bar, "src/consumer.ts:7 runConsumer (fn)"))
		testing.expect(t, !strings.contains(out_bar, "<module>"), "export { baseAction as aliasedAction } must NOT report <module> as caller")
	}

	// --- Verify Gap 6: Mid-line decl (`export const alphaVal = 1, betaVal = 2;`) ---
	{
		b_mid: strings.Builder
		strings.builder_init(&b_mid, context.allocator)
		defer strings.builder_destroy(&b_mid)
		testing.expect_value(t, run_show(strings.to_writer(&b_mid), opts, Show_Options{
			target = "src/midline.ts#betaVal",
			format = .Compact,
		}, context.allocator), Map_Error.None)
		out_mid := strings.to_string(b_mid)
		testing.expect(t, strings.contains(out_mid, "1 | export const alphaVal = 1, betaVal = 2;"))
	}

	// --- Verify Gap 7, M2, M3, M4: Large class outline (>48 members), `is_outline:true`, `new` omit consistency, duplicate caller dedup ---
	{
		// MegaBox (> 48 members & > 80 lines) degrades to outline with `// ... (more members omitted)` and `"is_outline":true`.
		b_mc: strings.Builder
		strings.builder_init(&b_mc, context.allocator)
		defer strings.builder_destroy(&b_mc)
		testing.expect_value(t, run_show(strings.to_writer(&b_mc), opts, Show_Options{
			target     = "src/use_boxes.ts#makeMega",
			with_types = true,
			format     = .Compact,
		}, context.allocator), Map_Error.None)
		out_mc := strings.to_string(b_mc)
		testing.expectf(t, strings.contains(out_mc, "member outline"), "expected member outline in:\n%s", out_mc)
		testing.expectf(t, strings.contains(out_mc, "// ... (more members omitted)"), "expected more members omitted in:\n%s", out_mc)

		b_mj: strings.Builder
		strings.builder_init(&b_mj, context.allocator)
		defer strings.builder_destroy(&b_mj)
		testing.expect_value(t, run_show(strings.to_writer(&b_mj), opts, Show_Options{
			target     = "src/use_boxes.ts#makeMega",
			with_types = true,
			format     = .Json,
		}, context.allocator), Map_Error.None)
		jout_mc := strings.to_string(b_mj)
		_assert_valid_jsonl(t, jout_mc)
		testing.expect(t, strings.contains(jout_mc, `"type":"context_type","path":"src/mega.ts","qualname":"MegaBox"`))
		testing.expectf(t, strings.contains(jout_mc, `"is_outline":true}`), "expected is_outline in:\n%s", jout_mc)

		// Huge non-class interface (> 120 lines) under unlimited budget emits explicit truncation marker (M2).
		b_huge: strings.Builder
		strings.builder_init(&b_huge, context.allocator)
		defer strings.builder_destroy(&b_huge)
		testing.expect_value(t, run_show(strings.to_writer(&b_huge), opts, Show_Options{
			target     = "src/use_boxes.ts#readHuge",
			with_types = true,
			format     = .Compact,
		}, context.allocator), Map_Error.None)
		out_huge := strings.to_string(b_huge)
		testing.expect(t, strings.contains(out_huge, "// ... truncated (132 lines total)"))

		// MedBox: full body exceeds `budget = 65` while its member outline fits cleanly (`is_outline: true`)!
		b_deg: strings.Builder
		strings.builder_init(&b_deg, context.allocator)
		defer strings.builder_destroy(&b_deg)
		testing.expect_value(t, run_show(strings.to_writer(&b_deg), opts, Show_Options{
			target     = "src/use_boxes.ts#makeMed",
			with_types = true,
			budget     = 65,
			format     = .Json,
		}, context.allocator), Map_Error.None)
		j_deg := strings.to_string(b_deg)
		_assert_valid_jsonl(t, j_deg)
		testing.expectf(t, strings.contains(j_deg, `"type":"context_type","path":"src/med.ts","qualname":"MedBox"`), "expected MedBox outline in:\n%s", j_deg)
		testing.expectf(t, strings.contains(j_deg, `"is_outline":true}`), "expected is_outline in:\n%s", j_deg)

		// 2) Under `budget = 25`: target fits (15 tokens), MedBox exceeds budget AND outline exceeds budget -> omitted in Priority 2,
		// MUST NOT be emitted in Priority 3 (`new MedBox()`), and duplicate `multiCaller` (2 call lines) is deduplicated in `omitted_names`!
		b_omit: strings.Builder
		strings.builder_init(&b_omit, context.allocator)
		defer strings.builder_destroy(&b_omit)
		testing.expect_value(t, run_show(strings.to_writer(&b_omit), opts, Show_Options{
			target       = "src/use_boxes.ts#makeMed",
			with_types   = true,
			with_callers = true,
			budget       = 25,
			format       = .Compact,
		}, context.allocator), Map_Error.None)
		out_omit := strings.to_string(b_omit)
		testing.expect(t, !strings.contains(out_omit, "--- types"), "MedBox should be omitted under budget=25")
		testing.expect(t, !strings.contains(out_omit, "--- callees"), "MedBox omitted in Priority 2 must NOT be emitted in Priority 3")
		testing.expect(t, strings.contains(out_omit, "truncated: budget=25 tokens (omitted 3 context items: MedBox, multiCaller)\n"),
			"omitted_names must deduplicate repeated multiCaller without spurious +N more")
	}

	// --- Verify Gap 6 & M1: 0-byte emptied file & symlink-swap escape under `--no-sync` ---
	{
		no_sync_opts := Map_Options{project_root = root, no_sync = true}

		// Empty `src/midline.ts` to 0 bytes -> graceful empty code, zero panic.
		_write_project_file(t, root, "src/midline.ts", "")
		b_empty: strings.Builder
		strings.builder_init(&b_empty, context.allocator)
		defer strings.builder_destroy(&b_empty)
		testing.expect_value(t, run_show(strings.to_writer(&b_empty), no_sync_opts, Show_Options{
			target = "src/midline.ts#alphaVal",
			format = .Compact,
		}, context.allocator), Map_Error.None)

		// Replace `src/swapme.ts` with a symlink pointing outside `project_root` -> bare symbol lookup MUST refuse!
		swap_abs, _ := _join_path_alloc(root, "src/swapme.ts", context.allocator)
		defer delete(swap_abs, context.allocator)
		_ = os.remove(swap_abs)
		testing.expect_value(t, os.symlink(outside_secret, swap_abs), nil)

		b_sym: strings.Builder
		strings.builder_init(&b_sym, context.allocator)
		defer strings.builder_destroy(&b_sym)
		sym_err := run_show(strings.to_writer(&b_sym), no_sync_opts, Show_Options{
			target = "swapTarget",
			format = .Compact,
		}, context.allocator)
		testing.expect_value(t, sym_err, Map_Error.IO_Error)
		testing.expect(t, !strings.contains(strings.to_string(b_sym), "TOP_SECRET_OUTSIDE_CONTENT"))
	}
}

// =============================================================================
// Test 32: `0555` Cache Dir with 0-Byte `-wal` (No `-shm`) & `readonly_immutable` Caveat
// =============================================================================

@(test)
test_readonly_0555_zero_byte_wal_immutable_and_caveat :: proc(t: ^testing.T) {
	root := _make_temp_project(t, "mimir-map-0555-wal-*")
	cache_dir, _ := _join_path_alloc(root, ".mimir/cache", context.allocator)
	map_dir, _ := _join_path_alloc(root, ".mimir/cache/map", context.allocator)
	defer {
		_ = os.change_mode(map_dir, os.perm(0o755))
		_ = os.change_mode(cache_dir, os.perm(0o755))
		delete(map_dir, context.allocator)
		delete(cache_dir, context.allocator)
		_ = os.remove_all(root)
		delete(root, context.allocator)
	}

	_write_project_file(t, root, "src/app.ts", "export function greet(name: string) {\n\treturn `hi ${name}`;\n}\n")

	// 1. Initial writable sync populates `.mimir/cache/map/index.v1.sqlite`.
	opts := Map_Options{project_root = root}
	s1, e1 := sync_workspace(opts, context.allocator)
	testing.expect_value(t, e1, Map_Error.None)
	testing.expect(t, !s1.readonly_immutable)
	testing.expect(t, !s1.caveats.readonly_immutable)

	// 2. Remove `-shm` (if any), ensure a 0-byte `-wal` exists, and make map_dir + cache_dir `0555`
	//    (keeping `index.v1.sqlite` and `index.v1.lock` at `0644`).
	wal_path, _ := _join_path_alloc(map_dir, "index.v1.sqlite-wal", context.allocator)
	defer delete(wal_path, context.allocator)
	shm_path, _ := _join_path_alloc(map_dir, "index.v1.sqlite-shm", context.allocator)
	defer delete(shm_path, context.allocator)
	_ = os.remove(shm_path)
	testing.expect_value(t, os.write_entire_file(wal_path, ""), nil)
	testing.expect_value(t, os.change_mode(map_dir, os.perm(0o555)), nil)
	testing.expect_value(t, os.change_mode(cache_dir, os.perm(0o555)), nil)

	// 3. Auto-sync (`no_sync = false`) falls back cleanly via `immutable=1` with `caveats.readonly_immutable == true`!
	s2, e2 := sync_workspace(opts, context.allocator)
	testing.expect_value(t, e2, Map_Error.None)
	testing.expect(t, s2.readonly_immutable, "0555 cache dir fallback must set Sync_Result.readonly_immutable = true")
	testing.expect(t, s2.caveats.readonly_immutable, "0555 cache dir fallback must set caveats.readonly_immutable = true")

	// 4. `--no-sync` also opens cleanly via `immutable=1` with 0-byte `-wal` and no `-shm`!
	s3, e3 := sync_workspace(Map_Options{project_root = root, no_sync = true}, context.allocator)
	testing.expect_value(t, e3, Map_Error.None)
	testing.expect(t, s3.readonly_immutable, "0-byte -wal with 0555 dir must open via immutable=1")
	testing.expect(t, s3.caveats.readonly_immutable, "immutable=1 open must report caveats.readonly_immutable = true")

	// 5. `run_show` works cleanly against the `0555` + 0-byte `-wal` cache!
	b: strings.Builder
	strings.builder_init(&b, context.allocator)
	defer strings.builder_destroy(&b)
	testing.expect_value(t, run_show(strings.to_writer(&b), opts, Show_Options{
		target = "src/app.ts#greet",
		format = .Compact,
	}, context.allocator), Map_Error.None)
	testing.expect(t, strings.contains(strings.to_string(b), "=== src/app.ts:1-3 [exported fn] greet ==="))
}

@(test)
test_schema_v2_auto_rebuild_complexity_hotspots_and_show :: proc(t: ^testing.T) {
	root := _make_temp_project(t, "mimir-map-hotspots-*")
	defer {
		_ = os.remove_all(root)
		delete(root, context.allocator)
	}

	_write_project_file(t, root, "src/core.ts",
		"export function complexHot(a: boolean, b: boolean, c: boolean) {\n" +
		"\tif (a) {\n" +
		"\t\tif (b) {\n" +
		"\t\t\tif (c) {\n" +
		"\t\t\t\treturn 1;\n" +
		"\t\t\t}\n" +
		"\t\t}\n" +
		"\t}\n" +
		"\treturn 0;\n" +
		"}\n" +
		"export const simpleFn = (x: number) => x + 1;\n" +
		"export class Worker {\n" +
		"\tprocess(xs: number[]) {\n" +
		"\t\tfor (const x of xs) {\n" +
		"\t\t\tif (x > 0) return x;\n" +
		"\t\t}\n" +
		"\t\treturn 0;\n" +
		"\t}\n" +
		"}\n" +
		"export type Item = { id: number };\n",
	)
	_write_project_file(t, root, "src/caller.ts",
		"import { complexHot } from './core';\n" +
		"export function runA() { return complexHot(true, true, true); }\n" +
		"export function runB() { return complexHot(false, true, false); }\n",
	)
	_write_project_file(t, root, "src/core.test.ts",
		"export function testHeavy(a: boolean, b: boolean, c: boolean, d: boolean) {\n" +
		"\tif (a) { if (b) { if (c) { if (d) { return 1; } } } }\n" +
		"\treturn 0;\n" +
		"}\n",
	)
	_write_project_file(t, root, "src/Page.astro",
		"---\n" +
		"const ok = true;\n" +
		"let title = 'hi';\n" +
		"if (ok) { if (title.length > 0) { title = 'hello'; } }\n" +
		"---\n" +
		"<h1>{title}</h1>\n",
	)

	// 1. Seed a legacy schema v1 DB at `.mimir/cache/map/index.v1.sqlite` to verify clean auto-rebuild to v2.
	map_dir, _ := _join_path_alloc(root, ".mimir/cache/map", context.allocator)
	defer delete(map_dir, context.allocator)
	testing.expect_value(t, os.make_directory_all(map_dir), nil)
	db_path, _ := _join_path_alloc(map_dir, MAP_DB_FILENAME, context.allocator)
	defer delete(db_path, context.allocator)
	{
		v1_db, v1_rc := sqlite.open(db_path, {.Read_Write, .Create, .No_Follow, .Ex_Res_Code}, context.allocator)
		testing.expect_value(t, v1_rc, sqlite.Result_Code.OK)
		testing.expect_value(t, sqlite.exec(&v1_db, "PRAGMA user_version = 1; CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT NOT NULL);", context.allocator), sqlite.Result_Code.OK)
		_ = sqlite.close(&v1_db)
	}

	opts := Map_Options{project_root = root}
	sync_res, sync_err := sync_workspace(opts, context.allocator)
	testing.expect_value(t, sync_err, Map_Error.None)
	testing.expect(t, sync_res.rebuilt, "v1 DB must auto-rebuild to v2 in-place")

	// 2. Default hotspots (sort=risk, excludes tests, min-cognitive=1): complexHot (cog=6, refs=2 -> risk=18) ranks #1!
	{
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		testing.expect_value(t, run_hotspots(strings.to_writer(&b), opts, Hotspots_Options{
			sort   = .Risk,
			format = .Compact,
		}, context.allocator), Map_Error.None)
		out := strings.to_string(b)
		testing.expect(t, strings.contains(out, "hotspots: 3 shown (sort=risk)"), "should include complexHot, Worker.process, Page (Astro); exclude simpleFn & testHeavy")
		testing.expect(t, strings.contains(out, "risk=18  cog=6 cyc=4 nest=3 params=3 refs=2 lines=10  src/core.ts:1-10  complexHot (fn)"))
		testing.expect(t, strings.contains(out, "Worker.process (method)"))
		testing.expect(t, strings.contains(out, "Page (component)"))
		testing.expect(t, !strings.contains(out, "testHeavy"), "test files must be excluded by default")
		testing.expect(t, !strings.contains(out, "simpleFn"), "cog=0 must be excluded by default min-cognitive=1 for sort=risk")
	}

	// 3. --include-tests + --sort nesting + JSONL format.
	{
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		testing.expect_value(t, run_hotspots(strings.to_writer(&b), opts, Hotspots_Options{
			sort          = .Nesting,
			include_tests = true,
			limit         = 2,
			format        = .Json,
		}, context.allocator), Map_Error.None)
		jout := strings.to_string(b)
		_assert_valid_jsonl(t, jout)
		testing.expect(t, strings.contains(jout, `"type":"hotspot","file":"src/core.test.ts","qualname":"testHeavy","kind":"fn"`))
		testing.expect(t, strings.contains(jout, `"max_nesting":4`))
		testing.expect(t, strings.contains(jout, `"type":"truncated","limit":2`))
	}

	// 4. sort=cyclomatic defaults min-cognitive=0 so simpleFn (cog=0, cyc=1) is included!
	{
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		testing.expect_value(t, run_hotspots(strings.to_writer(&b), opts, Hotspots_Options{
			path   = "src/core.ts",
			sort   = .Cyclomatic,
			format = .Compact,
		}, context.allocator), Map_Error.None)
		out := strings.to_string(b)
		testing.expect(t, strings.contains(out, "simpleFn (fn)"), "sort=cyclomatic must default min-cognitive=0")
	}

	// 5. Explicit nonexistent [path] returns .Not_Found; valid path with high --min-cognitive returns 0 shown (.None).
	{
		b1: strings.Builder
		strings.builder_init(&b1, context.allocator)
		defer strings.builder_destroy(&b1)
		testing.expect_value(t, run_hotspots(strings.to_writer(&b1), opts, Hotspots_Options{
			path = "src/does-not-exist.ts",
		}, context.allocator), Map_Error.Not_Found)

		b2: strings.Builder
		strings.builder_init(&b2, context.allocator)
		defer strings.builder_destroy(&b2)
		testing.expect_value(t, run_hotspots(strings.to_writer(&b2), opts, Hotspots_Options{
			path              = "src/core.ts",
			min_cognitive     = 999,
			has_min_cognitive = true,
		}, context.allocator), Map_Error.None)
		testing.expect(t, strings.contains(strings.to_string(b2), "hotspots: 0 shown (sort=risk)"))
	}

	// 6. `run_show` includes complexity metrics for callable symbols (both compact & JSONL) and omits for types.
	{
		bc: strings.Builder
		strings.builder_init(&bc, context.allocator)
		defer strings.builder_destroy(&bc)
		testing.expect_value(t, run_show(strings.to_writer(&bc), opts, Show_Options{
			target = "src/core.ts#complexHot",
			format = .Compact,
		}, context.allocator), Map_Error.None)
		testing.expect(t, strings.contains(strings.to_string(bc), "=== src/core.ts:1-10 [exported fn] complexHot ===  cog=6 cyc=4 nest=3 params=3"))

		bj: strings.Builder
		strings.builder_init(&bj, context.allocator)
		defer strings.builder_destroy(&bj)
		testing.expect_value(t, run_show(strings.to_writer(&bj), opts, Show_Options{
			target = "src/core.ts#complexHot",
			format = .Json,
		}, context.allocator), Map_Error.None)
		jout := strings.to_string(bj)
		_assert_valid_jsonl(t, jout)
		testing.expect(t, strings.contains(jout, `"cognitive":6,"cyclomatic":4,"max_nesting":3,"params":3`))

		bt: strings.Builder
		strings.builder_init(&bt, context.allocator)
		defer strings.builder_destroy(&bt)
		testing.expect_value(t, run_show(strings.to_writer(&bt), opts, Show_Options{
			target = "src/core.ts#Item",
			format = .Compact,
		}, context.allocator), Map_Error.None)
		testing.expect(t, !strings.contains(strings.to_string(bt), "cog="), "non-callable type should omit cog= in show header")
	}
}

@(test)
test_complexity_hardening_parity_readonly_and_exact_refs :: proc(t: ^testing.T) {
	// 1. P1-1, P1-3, P1-7, P2-4: recursion parity, Svelte <script> + class static {} hotspots,
	// export { fn } + self-recursion exact_refs exclusion, and Ts_Instantiation_Expr unwrapping.
	{
		root := _make_temp_project(t, "mimir-map-cx-harden-*")
		defer {
			_ = os.remove_all(root)
			delete(root, context.allocator)
		}

		_write_project_file(t, root, "src/rec.ts",
			"declare function format(d: Date): string;\n" +
			"declare function run(): void;\n" +
			"export class DateWrap {\n" +
			"\td = new Date();\n" +
			"\tformat() { return format(this.d); }\n" +
			"}\n" +
			"export class Repo {\n" +
			"\t#load() { return 1; }\n" +
			"\tload() { return this.#load(); }\n" +
			"}\n" +
			"export class C {\n" +
			"\trun() {}\n" +
			"\t#run() { this.run(); run(); this.#run(); }\n" +
			"}\n" +
			"export class Tree {\n" +
			"\twalk = (n: number): number => n > 0 ? this.walk(n - 1) : 0;\n" +
			"}\n",
		)

		_write_project_file(t, root, "src/Panel.svelte",
			"<script lang=\"ts\">\n" +
			"\tlet mode = 'init';\n" +
			"\tconst a = true;\n" +
			"\tconst b = true;\n" +
			"\tif (a) {\n" +
			"\t\tif (b) {\n" +
			"\t\t\tmode = 'ready';\n" +
			"\t\t}\n" +
			"\t}\n" +
			"</script>\n" +
			"<div>{mode}</div>\n",
		)

		_write_project_file(t, root, "src/Registry.ts",
			"export class Registry {\n" +
			"\tstatic ready = false;\n" +
			"\tstatic {\n" +
			"\t\tconst a = true;\n" +
			"\t\tconst b = true;\n" +
			"\t\tif (a) {\n" +
			"\t\t\tif (b) {\n" +
			"\t\t\t\tRegistry.ready = true;\n" +
			"\t\t\t}\n" +
			"\t\t}\n" +
			"\t}\n" +
			"}\n",
		)

		_write_project_file(t, root, "src/refs.ts",
			"function deferredExport(a: boolean, b: boolean) {\n" +
			"\tif (a) { if (b) return 1; }\n" +
			"\treturn 0;\n" +
			"}\n" +
			"export { deferredExport };\n" +
			"export function directExport(a: boolean, b: boolean) {\n" +
			"\tif (a) { if (b) return 1; }\n" +
			"\treturn 0;\n" +
			"}\n" +
			"export function selfRec(n: number): number {\n" +
			"\tif (n <= 1) return 1;\n" +
			"\treturn n * selfRec(n - 1);\n" +
			"}\n" +
			"export const instFn = (<T>(a: T, b: boolean) => {\n" +
			"\tif (a) { if (b) return 1; }\n" +
			"\treturn 0;\n" +
			"})<string>;\n",
		)

		opts := Map_Options{project_root = root}

		// P1-1: Verify exact metrics via `run_show` and `run_hotspots`.
		{
			b: strings.Builder
			strings.builder_init(&b, context.allocator)
			defer strings.builder_destroy(&b)
			testing.expect_value(t, run_hotspots(strings.to_writer(&b), opts, Hotspots_Options{
				path   = "src/rec.ts",
				sort   = .Cognitive,
				format = .Compact,
			}, context.allocator), Map_Error.None)
			out := strings.to_string(b)
			testing.expect(t, !strings.contains(out, "DateWrap.format"), "DateWrap.format must have cog=0")
			testing.expect(t, !strings.contains(out, "Repo.load"), "Repo.load must have cog=0")
			testing.expect(t, strings.contains(out, "cog=1 cyc=1 nest=0 params=0 refs=0"), "C.#run must have cog=1")
			testing.expect(t, strings.contains(out, "C.#run (method)"), "C.#run must appear in hotspots")
			testing.expect(t, strings.contains(out, "cog=2 cyc=2 nest=0 params=1 refs=0"), "Tree.walk must have cog=2 (ternary + this.walk)")
			testing.expect(t, strings.contains(out, "Tree.walk (method)"), "Tree.walk must appear in hotspots")
		}

		// P1-3: Svelte <script> top-level logic and class `static {}` block appear in hotspots!
		{
			b_sv: strings.Builder
			strings.builder_init(&b_sv, context.allocator)
			defer strings.builder_destroy(&b_sv)
			testing.expect_value(t, run_hotspots(strings.to_writer(&b_sv), opts, Hotspots_Options{
				path   = "src/Panel.svelte",
				sort   = .Risk,
				format = .Compact,
			}, context.allocator), Map_Error.None)
			out_sv := strings.to_string(b_sv)
			testing.expect(t, strings.contains(out_sv, "Panel (component)"), "Svelte <script> top-level complexity must appear in hotspots")
			testing.expect(t, strings.contains(out_sv, "cog=3 cyc=3 nest=2"), "Svelte <script> top-level metrics must match")

			b_sb: strings.Builder
			strings.builder_init(&b_sb, context.allocator)
			defer strings.builder_destroy(&b_sb)
			testing.expect_value(t, run_hotspots(strings.to_writer(&b_sb), opts, Hotspots_Options{
				path   = "src/Registry.ts",
				sort   = .Risk,
				format = .Compact,
			}, context.allocator), Map_Error.None)
			out_sb := strings.to_string(b_sb)
			testing.expect(t, strings.contains(out_sb, "Registry (class)"), "class static {} complexity must appear in hotspots")
			testing.expect(t, strings.contains(out_sb, "cog=3 cyc=3 nest=2"), "class static {} metrics must match")
		}

		// P1-7: `export { deferredExport }` and `selfRec` must BOTH report `refs=0`!
		{
			b_refs: strings.Builder
			strings.builder_init(&b_refs, context.allocator)
			defer strings.builder_destroy(&b_refs)
			testing.expect_value(t, run_hotspots(strings.to_writer(&b_refs), opts, Hotspots_Options{
				path   = "src/refs.ts",
				sort   = .Risk,
				format = .Compact,
			}, context.allocator), Map_Error.None)
			out_refs := strings.to_string(b_refs)
			testing.expect(t, strings.contains(out_refs, "risk=3  cog=3 cyc=3 nest=2 params=2 refs=0"), "deferredExport and directExport must both have refs=0, risk=3")
			testing.expect(t, strings.contains(out_refs, "deferredExport (fn)"), "deferredExport must appear")
			testing.expect(t, strings.contains(out_refs, "directExport (fn)"), "directExport must appear")
			testing.expect(t, strings.contains(out_refs, "risk=2  cog=2 cyc=2 nest=1 params=1 refs=0"), "selfRec must have refs=0 (not inflated by self-recursion)")
			testing.expect(t, strings.contains(out_refs, "selfRec (fn)"), "selfRec must appear")
			testing.expect(t, strings.contains(out_refs, "instFn (fn)"), "Ts_Instantiation_Expr wrapping arrow must be indexed as fn with complexity")
		}
	}

	// 2. P1-4: Legacy v1 SQLite DB in a read-only (`chmod 0555`) cache dir returns `.Schema_Invalid` instead of `.DB_Error`!
	{
		root := _make_temp_project(t, "mimir-map-ro-v1-*")
		cache_dir, _ := _join_path_alloc(root, ".mimir/cache", context.allocator)
		map_dir, _ := _join_path_alloc(root, ".mimir/cache/map", context.allocator)
		db_path, _ := _join_path_alloc(map_dir, MAP_DB_FILENAME, context.allocator)
		defer {
			_ = os.change_mode(map_dir, os.perm(0o755))
			_ = os.change_mode(cache_dir, os.perm(0o755))
			_ = os.remove_all(root)
			delete(db_path, context.allocator)
			delete(map_dir, context.allocator)
			delete(cache_dir, context.allocator)
			delete(root, context.allocator)
		}

		_write_project_file(t, root, "src/a.ts", "export function f(a: boolean) { if (a) return 1; return 0; }\n")
		testing.expect_value(t, os.make_directory_all(map_dir), nil)
		{
			v1_db, v1_rc := sqlite.open(db_path, {.Read_Write, .Create, .No_Follow, .Ex_Res_Code}, context.allocator)
			testing.expect_value(t, v1_rc, sqlite.Result_Code.OK)
			testing.expect_value(t, sqlite.exec(&v1_db, "PRAGMA user_version = 1; CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT NOT NULL);", context.allocator), sqlite.Result_Code.OK)
			_ = sqlite.close(&v1_db)
		}

		_ = os.change_mode(map_dir, os.perm(0o555))
		_ = os.change_mode(cache_dir, os.perm(0o555))

		opts := Map_Options{project_root = root}
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		err := run_hotspots(strings.to_writer(&b), opts, Hotspots_Options{}, context.allocator)
		testing.expect_value(t, err, Map_Error.Schema_Invalid)
	}
}

@(test)
test_svelte5_derived_by_and_effect_hotspots :: proc(t: ^testing.T) {
	root := _make_temp_project(t, "mimir-map-svelte5-hotspots-*")
	defer {
		_ = os.remove_all(root)
		delete(root, context.allocator)
	}

	_write_project_file(t, root, "src/Urgency.svelte",
		"<script lang=\"ts\">\n" +
		"  let items = $state<number[]>([]);\n" +
		"  let count = $derived(items.length * 2);\n" +
		"  let urgencyScore = $derived.by(() => {\n" +
		"    let score = 0;\n" +
		"    for (const n of items) {\n" +
		"      if (n > 10) {\n" +
		"        if (n > 100) {\n" +
		"          score += 3;\n" +
		"        } else {\n" +
		"          score += 2;\n" +
		"        }\n" +
		"      }\n" +
		"    }\n" +
		"    return score;\n" +
		"  });\n" +
		"</script>\n" +
		"<p>{count}: {urgencyScore}</p>\n",
	)

	_write_project_file(t, root, "src/Watcher.svelte",
		"<script lang=\"ts\">\n" +
		"  let active = $state(false);\n" +
		"  let level = $state(0);\n" +
		"  $effect(() => {\n" +
		"    if (active) {\n" +
		"      if (level > 5) {\n" +
		"        console.log('high');\n" +
		"      }\n" +
		"    }\n" +
		"  });\n" +
		"</script>\n" +
		"<div>{level}</div>\n",
	)

	_write_project_file(t, root, "src/store.svelte.ts",
		"export class TaskStore {\n" +
		"  items: number[] = [];\n" +
		"  score = $derived.by(() => {\n" +
		"    let total = 0;\n" +
		"    for (const x of this.items) {\n" +
		"      if (x > 0) {\n" +
		"        if (x > 50) total += 2;\n" +
		"      }\n" +
		"    }\n" +
		"    return total;\n" +
		"  });\n" +
		"}\n",
	)

	opts := Map_Options{project_root = root, threads = 1}
	b: strings.Builder
	strings.builder_init(&b, context.allocator)
	defer strings.builder_destroy(&b)
	testing.expect_value(t, run_hotspots(strings.to_writer(&b), opts, Hotspots_Options{
		sort          = .Cognitive,
		min_cognitive = 1,
		has_min_cognitive = true,
	}, context.allocator), Map_Error.None)

	out := strings.to_string(b)
	testing.expectf(t, strings.contains(out, "urgencyScore (var)"), "expected $derived.by urgencyScore in hotspots, got:\n%s", out)
	testing.expectf(t, !strings.contains(out, "count (var)"), "simple $derived(expr) without control flow must not appear in hotspots, got:\n%s", out)
	testing.expectf(t, strings.contains(out, "Watcher (component)"), "expected $effect complexity on Watcher component in hotspots, got:\n%s", out)
	testing.expectf(t, strings.contains(out, "TaskStore.score (prop)"), "expected class field $derived.by TaskStore.score in hotspots, got:\n%s", out)
}

@(test)
test_outline_and_find_reexport_no_duplicate_tag :: proc(t: ^testing.T) {
	root := _make_temp_project(t, "mimir-map-reexport-tag-*")
	defer {
		_ = os.remove_all(root)
		delete(root, context.allocator)
	}

	_write_project_file(t, root, "src/helper.ts", "export function helper(): number { return 1; }\n")
	_write_project_file(t, root, "src/index.ts",
		"export { helper } from './helper';\n" +
		"export * as helpers from './helper';\n",
	)

	opts := Map_Options{project_root = root, threads = 1}

	{
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		testing.expect_value(t, run_outline(strings.to_writer(&b), opts, Outline_Options{
			target = "src/index.ts",
			format = .Compact,
		}, context.allocator), Map_Error.None)
		out := strings.to_string(b)
		testing.expectf(t, strings.contains(out, "[reexport] helper"), "expected single [reexport] tag, got:\n%s", out)
		testing.expectf(t, strings.contains(out, "[reexport] helpers"), "expected single [reexport] tag for ns reexport, got:\n%s", out)
		testing.expectf(t, !strings.contains(out, "[reexport reexport]"), "must never duplicate [reexport reexport], got:\n%s", out)
	}

	{
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		testing.expect_value(t, run_find(strings.to_writer(&b), opts, Find_Options{
			query   = "helpers",
			in_path = "src/index.ts",
			format  = .Compact,
		}, context.allocator), Map_Error.None)
		out := strings.to_string(b)
		testing.expectf(t, strings.contains(out, "[exact reexport] helpers"), "expected single reexport tag in find, got:\n%s", out)
		testing.expectf(t, !strings.contains(out, "reexport reexport"), "find must never duplicate reexport tag, got:\n%s", out)
	}
}

@(test)
test_map_runtime_mjs_cjs_not_shadowed_by_sibling_dts :: proc(t: ^testing.T) {
	root := _make_temp_project(t, "mimir-map-mjs-dts-shadow-*")
	defer {
		_ = os.remove_all(root)
		delete(root, context.allocator)
	}

	_write_project_file(t, root, "src/env.mjs", "export function readEnvDefaults() { return { port: 3000 }; }\n")
	_write_project_file(t, root, "src/env.d.mts", "export interface EnvDefaults { readonly port: number; }\nexport function readEnvDefaults(): EnvDefaults;\n")
	_write_project_file(t, root, "src/legacy-hash.cjs", "function hash(s) { return s.length; }\nmodule.exports = { hash };\n")
	_write_project_file(t, root, "src/legacy-hash.d.cts", "export function hash(s: string): number;\n")
	_write_project_file(t, root, "src/util.js", "export function helper() { return 42; }\n")
	_write_project_file(t, root, "src/util.d.ts", "export function helper(): number;\n")
	_write_project_file(
		t,
		root,
		"src/config.ts",
		"import { readEnvDefaults } from \"./env.mjs\";\n" +
		"import type { EnvDefaults } from \"./env.mjs\";\n" +
		"import { hash } from \"./legacy-hash.cjs\";\n" +
		"import { helper } from \"./util.js\";\n" +
		"export function load(): EnvDefaults { return { port: readEnvDefaults().port + hash(\"a\") + helper() }; }\n",
	)
	_write_project_file(
		t,
		root,
		"tests/config.test.ts",
		"import { load } from \"../src/config\";\nexport const x = load();\n",
	)

	opts := Map_Options{project_root = root, threads = 1}

	// Runtime `.mjs` must NOT be shadowed by sibling `.d.mts`!
	{
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		testing.expect_value(t, run_impact(strings.to_writer(&b), opts, Impact_Options{
			target = "src/env.mjs",
			format = .Compact,
		}, context.allocator), Map_Error.None)
		out := strings.to_string(b)
		testing.expectf(t, strings.contains(out, "src/config.ts"), "expected src/config.ts in env.mjs impact, got:\n%s", out)
		testing.expectf(t, strings.contains(out, "tests/config.test.ts"), "expected tests/config.test.ts in env.mjs impact, got:\n%s", out)
	}

	// Runtime `.cjs` must NOT be shadowed by sibling `.d.cts`!
	{
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		testing.expect_value(t, run_impact(strings.to_writer(&b), opts, Impact_Options{
			target = "src/legacy-hash.cjs",
			format = .Compact,
		}, context.allocator), Map_Error.None)
		out := strings.to_string(b)
		testing.expectf(t, strings.contains(out, "src/config.ts"), "expected src/config.ts in legacy-hash.cjs impact, got:\n%s", out)
		testing.expectf(t, strings.contains(out, "tests/config.test.ts"), "expected tests/config.test.ts in legacy-hash.cjs impact, got:\n%s", out)
	}

	// Runtime `.js` must NOT be shadowed by sibling `.d.ts`!
	{
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		testing.expect_value(t, run_impact(strings.to_writer(&b), opts, Impact_Options{
			target = "src/util.js",
			format = .Compact,
		}, context.allocator), Map_Error.None)
		out := strings.to_string(b)
		testing.expectf(t, strings.contains(out, "src/config.ts"), "expected src/config.ts in util.js impact, got:\n%s", out)
	}

	// `import type { EnvDefaults } from "./env.mjs"` still resolves to sibling `.d.mts`!
	{
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		testing.expect_value(t, run_impact(strings.to_writer(&b), opts, Impact_Options{
			target = "src/env.d.mts",
			format = .Compact,
		}, context.allocator), Map_Error.None)
		out := strings.to_string(b)
		testing.expectf(t, strings.contains(out, "src/config.ts"), "expected type-only import to link env.d.mts, got:\n%s", out)
	}
}

@(test)
test_map_astro_define_vars_refs :: proc(t: ^testing.T) {
	root := _make_temp_project(t, "mimir-map-astro-define-vars-*")
	defer {
		_ = os.remove_all(root)
		delete(root, context.allocator)
	}

	_write_project_file(t, root, "src/theme.ts", "export const sharedColor = \"#10b981\";\n")
	_write_project_file(
		t,
		root,
		"src/Card.astro",
		"---\n" +
		"import { sharedColor } from \"./theme\";\n" +
		"const accentColor = \"#2563eb\";\n" +
		"const scriptToken = \"abc\";\n" +
		"---\n" +
		"<div class=\"box\">hi</div>\n" +
		"<script define:vars={{ scriptToken }}>\n" +
		"  console.warn(scriptToken);\n" +
		"</script>\n" +
		"<style define:vars={{ accentColor, themeColor: sharedColor }}>\n" +
		"  .box { color: var(--accentColor); border-color: var(--themeColor); }\n" +
		"</style>\n",
	)

	opts := Map_Options{project_root = root, threads = 1}

	for tgt in ([?]string{"src/Card.astro#accentColor", "src/Card.astro#scriptToken", "src/theme.ts#sharedColor"}) {
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		testing.expect_value(t, run_refs(strings.to_writer(&b), opts, Refs_Options{
			target = tgt,
			format = .Compact,
		}, context.allocator), Map_Error.None)
		out := strings.to_string(b)
		testing.expectf(t, strings.contains(out, "src/Card.astro:"), "expected define:vars ref for %s in src/Card.astro, got:\n%s", tgt, out)
	}
}

@(test)
test_map_outline_signature_balanced_default_object_params :: proc(t: ^testing.T) {
	root := _make_temp_project(t, "mimir-map-outline-sig-balanced-*")
	defer {
		_ = os.remove_all(root)
		delete(root, context.allocator)
	}

	_write_project_file(
		t,
		root,
		"src/client.ts",
		"export interface EngineClientOptions { readonly concurrency?: number; }\n" +
		"export class EngineClient<T extends { id: string } = { id: string }> {\n" +
		"  constructor(options: EngineClientOptions = {}) {\n" +
		"    void options;\n" +
		"  }\n" +
		"  configure(opts: { a: number; nested?: { b: string } } = { a: 1 }): { ok: boolean } {\n" +
		"    return { ok: opts.a > 0 };\n" +
		"  }\n" +
		"}\n" +
		"export const handler = (opts: { cb: () => void } = { cb: () => {} }): { done: boolean } => {\n" +
		"  opts.cb();\n" +
		"  return { done: true };\n" +
		"};\n",
	)

	opts := Map_Options{project_root = root, threads = 1}
	b: strings.Builder
	strings.builder_init(&b, context.allocator)
	defer strings.builder_destroy(&b)
	testing.expect_value(t, run_outline(strings.to_writer(&b), opts, Outline_Options{
		target = "src/client.ts",
		format = .Compact,
	}, context.allocator), Map_Error.None)
	out := strings.to_string(b)
	testing.expectf(
		t,
		strings.contains(out, "constructor(options: EngineClientOptions = {})"),
		"expected complete constructor signature with `= {}`, got:\n%s",
		out,
	)
	testing.expectf(
		t,
		strings.contains(out, "configure(opts: { a: number; nested?: { b: string } } = { a: 1 }): { ok: boolean }"),
		"expected complete method signature with inline object types & default object, got:\n%s",
		out,
	)
	testing.expectf(
		t,
		strings.contains(out, "class EngineClient<T extends { id: string } = { id: string }>"),
		"expected complete class signature with generic object constraint/default, got:\n%s",
		out,
	)
	testing.expectf(
		t,
		strings.contains(out, "handler = (opts: { cb: () => void } = { cb: () => {} }): { done: boolean } =>"),
		"expected complete arrow signature with nested default object & return type, got:\n%s",
		out,
	)
}

@(test)
test_cold_build_chunked_batches_cross_batch_resolution :: proc(t: ^testing.T) {
	root := _make_temp_project(t, "mimir-map-chunked-cold-*")
	defer {
		_ = os.remove_all(root)
		delete(root, context.allocator)
	}

	// Create > MAP_EXTRACT_BATCH_SIZE (512) files so cold build executes across 2 chunks
	// reusing persistent worker output arenas, and verify cross-batch imports resolve cleanly.
	TOTAL :: MAP_EXTRACT_BATCH_SIZE + 40
	_write_project_file(
		t,
		root,
		"src/f0000.ts",
		"import { tailHelper } from \"./f0551\";\nexport function headHelper(): number { return tailHelper() + 1; }\n",
	)
	for i in 1 ..< TOTAL - 1 {
		rel := fmt.aprintf("src/f%04d.ts", i, allocator = context.allocator)
		body := fmt.aprintf("export const val_%04d = %d;\n", i, i, allocator = context.allocator)
		_write_project_file(t, root, rel, body)
		delete(rel, context.allocator)
		delete(body, context.allocator)
	}
	_write_project_file(
		t,
		root,
		"src/f0551.ts",
		"import { headHelper } from \"./f0000\";\nexport function tailHelper(): number { return 41; }\nexport function callHead(): number { return headHelper(); }\n",
	)

	opts := Map_Options{project_root = root, threads = 4}
	res, err := sync_workspace(opts, context.allocator)
	testing.expect_value(t, err, Map_Error.None)
	testing.expect_value(t, res.total_files, i64(TOTAL))
	testing.expect_value(t, res.added_files, i64(TOTAL))
	testing.expect_value(t, res.caveats.unresolved_edges, i64(0))
	testing.expect(t, res.rebuilt)

	// Verify batch 1 -> batch 2 edge & ref (`headHelper` calls `tailHelper`).
	{
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		cerr := run_callers(strings.to_writer(&b), opts, Callers_Options{
			target    = "tailHelper",
			direction = .In,
			depth     = 1,
			format    = .Compact,
		}, context.allocator)
		testing.expect_value(t, cerr, Map_Error.None)
		testing.expectf(t, strings.contains(strings.to_string(b), "headHelper"), "expected cross-batch caller headHelper, got:\n%s", strings.to_string(b))
	}
	// Verify batch 2 -> batch 1 edge & ref (`callHead` calls `headHelper`).
	{
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)
		cerr := run_callers(strings.to_writer(&b), opts, Callers_Options{
			target    = "headHelper",
			direction = .In,
			depth     = 1,
			format    = .Compact,
		}, context.allocator)
		testing.expect_value(t, cerr, Map_Error.None)
		testing.expectf(t, strings.contains(strings.to_string(b), "callHead"), "expected cross-batch caller callHead, got:\n%s", strings.to_string(b))
	}
}

@(test)
test_polyglot_ancestor_package_discovery_aliases_and_manifests :: proc(t: ^testing.T) {
	root := _make_temp_project(t, "mimir-map-poly-anc-*")
	defer {
		_ = os.remove_all(root)
		delete(root, context.allocator)
	}

	// Polyglot repo: no root package.json; frontend lives under `apps/desktop/frontend/`,
	// while `[workspace].include` only walks `apps/desktop/frontend/src/**`.
	_write_project_file(t, root, "mimir.toml", `[workspace]
include = ["apps/desktop/frontend/src/**"]
ignore = ["node_modules/**"]
respect_gitignore = false
threads = 0
`)
	_write_project_file(t, root, "apps/desktop/frontend/package.json", `{
  "name": "desktop-frontend",
  "private": true
}
`)
	_write_project_file(t, root, "apps/desktop/frontend/tsconfig.json", `{
  "compilerOptions": {
    "baseUrl": ".",
    "paths": {
      "@/*": ["./src/*"]
    }
  }
}
`)
	_write_project_file(t, root, "apps/desktop/frontend/src/utils.ts", `export function formatTitle(name: string): string {
	return name.toUpperCase();
}
`)
	_write_project_file(t, root, "apps/desktop/frontend/src/main.ts", `import { formatTitle } from "@/utils";

export function renderHeader(name: string): string {
	return formatTitle(name);
}
`)
	// Nested standalone subproject with its own `mimir.toml` MUST NOT be registered as a package/manifest.
	_write_project_file(t, root, "apps/nested/mimir.toml", "[workspace]\n")
	_write_project_file(t, root, "apps/nested/package.json", `{"name":"nested-sub"}`)
	_write_project_file(t, root, "apps/nested/src/x.ts", "export const x = 1;\n")

	opts := Map_Options{
		project_root      = root,
		include           = {"apps/desktop/frontend/src/**"},
		ignore            = {"node_modules/**"},
		respect_gitignore = false,
	}

	res, err := sync_workspace(opts, context.allocator)
	testing.expect_value(t, err, Map_Error.None)
	testing.expect_value(t, res.total_files, i64(2))
	testing.expect_value(t, res.caveats.unresolved_edges, i64(0))

	// Verify `@/utils` alias resolved to `apps/desktop/frontend/src/utils.ts` and manifests tracked both files!
	db := _open_test_db_ro(t, root)
	defer _ = sqlite.close(&db)

	abs_man, _ := _query_single_i64(t, &db, "SELECT COUNT(*) FROM manifests WHERE rel_path LIKE '/%';")
	testing.expect_value(t, abs_man, i64(0))

	fe_pj, _ := _query_single_i64(t, &db, "SELECT COUNT(*) FROM manifests WHERE rel_path = 'apps/desktop/frontend/package.json';")
	testing.expect_value(t, fe_pj, i64(1))

	fe_tc, _ := _query_single_i64(t, &db, "SELECT COUNT(*) FROM manifests WHERE rel_path = 'apps/desktop/frontend/tsconfig.json';")
	testing.expect_value(t, fe_tc, i64(1))

	nested_pj, _ := _query_single_i64(t, &db, "SELECT COUNT(*) FROM manifests WHERE rel_path = 'apps/nested/package.json';")
	testing.expect_value(t, nested_pj, i64(0))

	resolved_edges, _ := _query_single_i64(t, &db, "SELECT COUNT(*) FROM edges WHERE dst_file_id IS NOT NULL;")
	testing.expect_value(t, resolved_edges, i64(1))

	// Confirm callers query sees `renderHeader` -> `formatTitle` across the `@/utils` alias!
	b: strings.Builder
	strings.builder_init(&b, context.allocator)
	defer strings.builder_destroy(&b)
	cerr := run_callers(strings.to_writer(&b), opts, Callers_Options{
		target    = "formatTitle",
		direction = .In,
		depth     = 1,
		format    = .Compact,
	}, context.allocator)
	testing.expect_value(t, cerr, Map_Error.None)
	testing.expectf(
		t,
		strings.contains(strings.to_string(b), "renderHeader"),
		"expected renderHeader to resolve formatTitle via @/utils alias, got:\n%s",
		strings.to_string(b),
	)
}

// =============================================================================
// Compound React Component Sub-Members (`Object.assign` & PascalCase Object)
// =============================================================================

@(test)
test_map_outline_compound_react_components :: proc(t: ^testing.T) {
	root := _make_temp_project(t, "mimir-map-compound-react-*")
	defer {
		_ = os.remove_all(root)
		delete(root, context.allocator)
	}

	_write_project_file(
		t,
		root,
		"src/Tabs.tsx",
		"function TabsRoot({ children }: { children?: any }) { return <div>{children}</div>; }\n" +
		"function TabsTrigger() { return <button />; }\n" +
		"function TabsContent() { return <section />; }\n" +
		"export const Tabs = Object.assign(TabsRoot, { Trigger: TabsTrigger, Content: TabsContent });\n" +
		"function CardRoot() { return <article />; }\n" +
		"function CardHeader() { return <header />; }\n" +
		"export const Card = { Root: CardRoot, Header: CardHeader };\n" +
		"const config = { retries: 3, timeout: 100 };\n" +
		"const PlainData = { count: 1, label: \"x\" };\n" +
		"export const unused = config.retries + PlainData.count;\n",
	)

	opts := Map_Options{project_root = root}
	_, serr := sync_workspace(opts, context.allocator)
	testing.expect_value(t, serr, Map_Error.None)

	b: strings.Builder
	strings.builder_init(&b, context.allocator)
	defer strings.builder_destroy(&b)

	oerr := run_outline(strings.to_writer(&b), opts, Outline_Options{
		target = "src/Tabs.tsx",
		format = .Compact,
	}, context.allocator)
	testing.expect_value(t, oerr, Map_Error.None)
	out := strings.to_string(b)

	testing.expectf(t, strings.contains(out, "[internal prop] Tabs.Trigger"), "expected Tabs.Trigger in outline:\n%s", out)
	testing.expectf(t, strings.contains(out, "[internal prop] Tabs.Content"), "expected Tabs.Content in outline:\n%s", out)
	testing.expectf(t, strings.contains(out, "[internal prop] Card.Root"), "expected Card.Root in outline:\n%s", out)
	testing.expectf(t, strings.contains(out, "[internal prop] Card.Header"), "expected Card.Header in outline:\n%s", out)
	testing.expectf(t, !strings.contains(out, "[internal prop] config.retries"), "plain lowercase config object must not pollute outline:\n%s", out)
	testing.expectf(t, !strings.contains(out, "[internal prop] PlainData.count"), "primitive-only PascalCase data object must not pollute outline:\n%s", out)

	// Verify DB parent_id links `Tabs.Trigger` -> `Tabs` and `Card.Header` -> `Card`,
	// and plain data objects emit ZERO child property symbols.
	db := _open_test_db_ro(t, root)
	defer _ = sqlite.close(&db)

	plain_props, ok_pp := _query_single_i64(
		t,
		&db,
		`SELECT COUNT(*) FROM symbols WHERE qualname IN ('config.retries', 'config.timeout', 'PlainData.count', 'PlainData.label');`,
	)
	testing.expect(t, ok_pp)
	testing.expect_value(t, plain_props, i64(0))

	trig_parent, ok_tp := _query_single_i64(
		t,
		&db,
		`SELECT COUNT(*) FROM symbols c JOIN symbols p ON p.id = c.parent_id
		 WHERE c.qualname = 'Tabs.Trigger' AND c.kind = 'prop' AND p.name = 'Tabs' AND p.kind = 'const';`,
	)
	testing.expect(t, ok_tp)
	testing.expect_value(t, trig_parent, i64(1))

	hdr_parent, ok_hp := _query_single_i64(
		t,
		&db,
		`SELECT COUNT(*) FROM symbols c JOIN symbols p ON p.id = c.parent_id
		 WHERE c.qualname = 'Card.Header' AND c.kind = 'prop' AND p.name = 'Card' AND p.kind = 'const';`,
	)
	testing.expect(t, ok_hp)
	testing.expect_value(t, hdr_parent, i64(1))
}

@(test)
test_map_object_assign_ignores_lowercase_and_primitive_config_objects :: proc(t: ^testing.T) {
	root := _make_temp_project(t, "mimir-map-object-assign-guard-*")
	defer {
		_ = os.remove_all(root)
		delete(root, context.allocator)
	}

	_write_project_file(
		t,
		root,
		"src/config.tsx",
		"function TabsRoot() { return <div />; }\n" +
		"function TabsTrigger() { return <button />; }\n" +
		"export const Tabs = Object.assign(TabsRoot, { Trigger: TabsTrigger });\n" +
		"export const mergedCfg = Object.assign({}, { timeout: 1000, retries: 3 });\n" +
		"export const lowerComp = Object.assign(TabsRoot, { Trigger: TabsTrigger });\n" +
		"export const DefaultConfig = Object.assign({}, { timeout: 500, label: \"default\" });\n",
	)

	opts := Map_Options{project_root = root}
	_, serr := sync_workspace(opts, context.allocator)
	testing.expect_value(t, serr, Map_Error.None)

	b: strings.Builder
	strings.builder_init(&b, context.allocator)
	defer strings.builder_destroy(&b)

	oerr := run_outline(strings.to_writer(&b), opts, Outline_Options{
		target = "src/config.tsx",
		format = .Compact,
	}, context.allocator)
	testing.expect_value(t, oerr, Map_Error.None)
	out := strings.to_string(b)

	testing.expectf(t, strings.contains(out, "[internal prop] Tabs.Trigger"), "expected PascalCase compound Tabs.Trigger:\n%s", out)
	testing.expectf(t, !strings.contains(out, "mergedCfg.timeout"), "lowercase Object.assign config must not pollute outline:\n%s", out)
	testing.expectf(t, !strings.contains(out, "mergedCfg.retries"), "lowercase Object.assign config must not pollute outline:\n%s", out)
	testing.expectf(t, !strings.contains(out, "lowerComp.Trigger"), "lowercase Object.assign binding must not pollute outline:\n%s", out)
	testing.expectf(t, !strings.contains(out, "DefaultConfig.timeout"), "primitive-only PascalCase Object.assign config must not pollute outline:\n%s", out)

	db := _open_test_db_ro(t, root)
	defer _ = sqlite.close(&db)

	polluted, ok_p := _query_single_i64(
		t,
		&db,
		`SELECT COUNT(*) FROM symbols WHERE qualname IN ('mergedCfg.timeout', 'mergedCfg.retries', 'lowerComp.Trigger', 'DefaultConfig.timeout', 'DefaultConfig.label');`,
	)
	testing.expect(t, ok_p)
	testing.expect_value(t, polluted, i64(0))
}

// Keep `io` referenced cleanly.
@(private = "file")
_unused_io_check :: proc(w: io.Writer) {
	_ = w
}
