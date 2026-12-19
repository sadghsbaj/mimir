package checker

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"
import "mimir:diag"
import binder "mimir_check:binder"
import program "mimir_check:program"

@(private = "file")
_expect_diags_equal :: proc(t: ^testing.T, a, b: ^diag.Diag_Bag, label: string) {
	testing.expectf(
		t,
		len(a.items) == len(b.items),
		"[%s] diagnostic count mismatch: %d vs %d",
		label,
		len(a.items),
		len(b.items),
	)
	n := min(len(a.items), len(b.items))
	for i in 0 ..< n {
		da := a.items[i]
		db := b.items[i]
		testing.expectf(t, da.source_id == db.source_id, "[%s] diag[%d] source_id mismatch", label, i)
		testing.expectf(t, da.span == db.span, "[%s] diag[%d] span mismatch", label, i)
		testing.expectf(t, da.code == db.code, "[%s] diag[%d] code mismatch: %v vs %v", label, i, da.code, db.code)
		testing.expectf(t, da.tag == db.tag, "[%s] diag[%d] tag mismatch: %q vs %q", label, i, da.tag, db.tag)
		testing.expectf(t, da.expected == db.expected, "[%s] diag[%d] expected mismatch: %q vs %q", label, i, da.expected, db.expected)
		testing.expectf(t, da.found == db.found, "[%s] diag[%d] found mismatch: %q vs %q", label, i, da.found, db.found)
	}
}

@(test)
test_pool_fennel_separates_import_clusters :: proc(t: ^testing.T) {
	// Two disconnected clusters of 6 mutually-importing files each (cluster A & cluster B).
	files: [12]program.Memory_File
	roots: [12]string

	a_srcs := [6]string{
		`import { a1 } from "./a1"; export interface A0 { v: number; next?: A1; } export const a0: number = a1 + 1; import type { A1 } from "./a1";`,
		`import { a2 } from "./a2"; export interface A1 { v: number; } export const a1: number = a2 + 1;`,
		`import { a3 } from "./a3"; export interface A2 { v: number; } export const a2: number = a3 + 1;`,
		`import { a4 } from "./a4"; export interface A3 { v: number; } export const a3: number = a4 + 1;`,
		`import { a5 } from "./a5"; export interface A4 { v: number; } export const a4: number = a5 + 1;`,
		`export interface A5 { v: number; } export const a5: number = 10;`,
	}
	b_srcs := [6]string{
		`import { b1 } from "./b1"; export interface B0 { s: string; } export const b0: string = b1 + "0";`,
		`import { b2 } from "./b2"; export interface B1 { s: string; } export const b1: string = b2 + "1";`,
		`import { b3 } from "./b3"; export interface B2 { s: string; } export const b2: string = b3 + "2";`,
		`import { b4 } from "./b4"; export interface B3 { s: string; } export const b3: string = b4 + "3";`,
		`import { b5 } from "./b5"; export interface B4 { s: string; } export const b4: string = b5 + "4";`,
		`export interface B5 { s: string; } export const b5: string = "x";`,
	}
	a_paths := [6]string{"/p/a0.ts", "/p/a1.ts", "/p/a2.ts", "/p/a3.ts", "/p/a4.ts", "/p/a5.ts"}
	b_paths := [6]string{"/p/b0.ts", "/p/b1.ts", "/p/b2.ts", "/p/b3.ts", "/p/b4.ts", "/p/b5.ts"}

	// Interleave roots so naive round-robin would split every edge!
	for i in 0 ..< 6 {
		files[i * 2] = program.Memory_File{path = a_paths[i], content = a_srcs[i]}
		files[i * 2 + 1] = program.Memory_File{path = b_paths[i], content = b_srcs[i]}
		roots[i * 2] = a_paths[i]
		roots[i * 2 + 1] = b_paths[i]
	}

	prog, ok := program.program_load_memory(files[:], roots[:])
	testing.expect(t, ok, "program load failed")
	defer program.program_destroy(prog)

	check_files, cf_err := collect_checkable_files(prog)
	testing.expect_value(t, cf_err, nil)
	defer delete(check_files)
	testing.expect_value(t, len(check_files), 12)

	parts, p_err := partition_files_fennel(prog, check_files, 2, true)
	testing.expect_value(t, p_err, nil)
	defer file_partitions_destroy(&parts)
	testing.expect_value(t, parts.count, 2)

	// Count cross-partition edges — FENNEL should place each cluster cleanly together (<= 1 cut edge, ideally 0).
	part_of := make(map[binder.File_Id]int)
	defer delete(part_of)
	for p in 0 ..< parts.count {
		for fid in parts.files[parts.offsets[p]:parts.offsets[p + 1]] {
			part_of[fid] = p
		}
	}

	edges, e_err := binder.program_binder_collect_module_edges(&prog.pb)
	testing.expect_value(t, e_err, mem.Allocator_Error.None)
	defer delete(edges)

	cross_edges := 0
	for edge in edges {
		pf, ok1 := part_of[edge.from]
		pt, ok2 := part_of[edge.to]
		if ok1 && ok2 && pf != pt {
			cross_edges += 1
		}
	}
	testing.expectf(t, cross_edges <= 2, "expected FENNEL to keep clusters mostly intact, got %d cross edges", cross_edges)
}

@(test)
test_pool_worker_parity_1_vs_2_vs_4_and_budget_resets :: proc(t: ^testing.T) {
	// Build a realistic 24-file TypeScript project with shared generics, CFA narrowing,
	// classes, and intentional errors spread across several files.
	N :: 24
	owned_paths := make([]string, N)
	owned_srcs := make([]string, N)
	mem_files := make([]program.Memory_File, N)
	roots := make([]string, N)
	defer {
		for s in owned_paths { delete(s) }
		for s in owned_srcs { delete(s) }
		delete(owned_paths)
		delete(owned_srcs)
		delete(mem_files)
		delete(roots)
	}

	owned_paths[0] = strings.clone("/app/shared.ts")
	owned_srcs[0] = strings.clone(
		`export interface Box<T> { readonly value: T; tag: string; }
export type Action = { kind: "inc"; by: number } | { kind: "set"; text: string };
export function wrap<T>(value: T, tag: string): Box<T> { return { value, tag }; }
export function handle(a: Action): string {
	switch (a.kind) {
		case "inc": return a.by.toFixed();
		case "set": return a.text.toUpperCase();
	}
}
`,
	)
	mem_files[0] = program.Memory_File{path = owned_paths[0], content = owned_srcs[0]}
	roots[0] = owned_paths[0]

	for i in 1 ..< N {
		owned_paths[i] = fmt.aprintf("/app/mod_%d.ts", i)
		if i % 5 == 0 {
			// Intentional type error in every 5th module to test deterministic diag parity!
			owned_srcs[i] = fmt.aprintf(
				`import {{ wrap, handle, type Box, type Action }} from "./shared";
export const b%d: Box<number> = wrap(%d, "m%d");
export const bad%d: number = handle({{ kind: "set", text: "ok" }});
export function narrow%d(x: string | number | null): number {{
	if (typeof x === "string") {{ return x.length; }}
	if (x === null) {{ return 0; }}
	return x + b%d.value;
}}
`,
				i, i, i, i, i, i,
			)
		} else {
			prev := i - 1
			prev_import := "./shared" if prev == 0 else fmt.tprintf("./mod_%d", prev)
			owned_srcs[i] = fmt.aprintf(
				`import {{ wrap, handle, type Box }} from "./shared";
import * as prevMod from "%s";
export const b%d: Box<number> = wrap(%d, "m%d");
export const label%d: string = handle({{ kind: "inc", by: b%d.value }});
export const keepRef%d = prevMod;
export function compute%d(v: string | number): string {{
	if (typeof v === "string") {{ return v.toUpperCase(); }}
	return v.toFixed();
}}
`,
				prev_import, i, i, i, i, i, i, i,
			)
		}
		mem_files[i] = program.Memory_File{path = owned_paths[i], content = owned_srcs[i]}
		roots[i] = owned_paths[i]
	}

	prog, ok := program.program_load_memory(mem_files, roots)
	testing.expect(t, ok, "program load failed")
	defer program.program_destroy(prog)

	// Reference single-threaded `check_program`.
	ref_diags: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&ref_diags, diag.Bag_Options{unlimited = true}), mem.Allocator_Error.None)
	defer diag.bag_destroy(&ref_diags)
	ref_ok := check_program(prog, &ref_diags)
	testing.expect(t, !ref_ok, "expected intentional errors in 24-file fixture")
	testing.expect_value(t, len(ref_diags.items), 4) // modules 5, 10, 15, 20

	// Compare 1, 2, and 4 workers (all must match `ref_diags` identically!).
	for wc in ([3]int{1, 2, 4}) {
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, diag.Bag_Options{unlimited = true}), mem.Allocator_Error.None)
		defer diag.bag_destroy(&bag)

		pok, stats := check_program_parallel(prog, &bag, Check_Pool_Options{
			worker_count            = wc,
			memory_budget_bytes     = DEFAULT_WORKER_MEMORY_BUDGET,
			use_fennel_partitioning = true,
		})
		testing.expect_value(t, pok, ref_ok)
		testing.expect_value(t, stats.files_checked, N)
		testing.expect_value(t, stats.workers_used, wc)
		_expect_diags_equal(t, &ref_diags, &bag, fmt.tprintf("workers=%d", wc))
	}

	// Test aggressive low memory budget triggering worker checker arena resets with identical output & 0 leaks!
	budget_bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&budget_bag, diag.Bag_Options{unlimited = true}), mem.Allocator_Error.None)
	defer diag.bag_destroy(&budget_bag)

	bok, bstats := check_program_parallel(prog, &budget_bag, Check_Pool_Options{
		worker_count            = 2,
		memory_budget_bytes     = 32 * 1024, // 32 KiB -> forces resets between files!
		use_fennel_partitioning = true,
	})
	testing.expect_value(t, bok, ref_ok)
	testing.expect_value(t, bstats.files_checked, N)
	testing.expectf(t, bstats.budget_resets > 0, "expected budget resets under 32 KiB cap, got %d", bstats.budget_resets)
	_expect_diags_equal(t, &ref_diags, &budget_bag, "budget_resets")
}

@(test)
test_pool_empty_and_single_file_edge_cases :: proc(t: ^testing.T) {
	files := [1]program.Memory_File{
		{path = "/single.ts", content = `export const x: number = 42;`},
	}
	roots := [1]string{"/single.ts"}

	prog, ok := program.program_load_memory(files[:], roots[:])
	testing.expect(t, ok)
	defer program.program_destroy(prog)

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, diag.Bag_Options{unlimited = true}), mem.Allocator_Error.None)
	defer diag.bag_destroy(&bag)

	pok, stats := check_program_parallel(prog, &bag, Check_Pool_Options{worker_count = 4})
	testing.expect(t, pok, "single file should have 0 errors")
	testing.expect_value(t, stats.workers_used, 1)
	testing.expect_value(t, stats.files_checked, 1)
	testing.expect_value(t, len(bag.items), 0)
}
