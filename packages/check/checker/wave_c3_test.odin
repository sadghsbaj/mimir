#+vet explicit-allocators
package checker

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "mimir:diag"
import program "mimir_check:program"

// =============================================================================
// 1. Lock-Free Packed 64-Bit Double-Ended Cursor Stress Tests (8 Threads)
// =============================================================================

@(private = "file")
_Cursor_Stress_Shared :: struct {
	cursor:       u64,
	weights:      []f64,
	thief_cap:    f64,
	claims:       []i32, // atomic per-item claim counter (must equal 1 for every index)
	owner_claims: i32,
	thief_claims: i32,
	heavy_stolen: i32,
	start_gate:   i32, // atomic spin barrier so owner + thieves contend maximally
}

@(private = "file")
_Cursor_Worker_Arg :: struct {
	shared:   ^_Cursor_Stress_Shared,
	is_owner: bool,
}

@(private = "file")
_cursor_stress_worker :: proc(data: rawptr) {
	arg := (^_Cursor_Worker_Arg)(data)
	s := arg.shared

	// Spin until all threads are spawned for maximal contention at head/tail convergence.
	for sync.atomic_load_explicit(&s.start_gate, .Acquire) == 0 {
		sync.cpu_relax()
	}

	if arg.is_owner {
		last_idx := -1
		for {
			idx, ok := partition_cursor_pop_front(&s.cursor)
			if !ok {
				break
			}
			// Owner must strictly advance forward from index 0.
			if idx <= last_idx {
				_ = sync.atomic_add(&s.heavy_stolen, 1000) // poison assertion signal
			}
			last_idx = idx
			_ = sync.atomic_add(&s.claims[idx], 1)
			_ = sync.atomic_add(&s.owner_claims, 1)
		}
	} else {
		for {
			idx, ok := partition_cursor_steal_back(&s.cursor, s.weights, s.thief_cap)
			if !ok {
				break
			}
			if s.weights[idx] > s.thief_cap {
				_ = sync.atomic_add(&s.heavy_stolen, 1)
			}
			_ = sync.atomic_add(&s.claims[idx], 1)
			_ = sync.atomic_add(&s.thief_claims, 1)
		}
	}
}

@(test)
test_wave_c3_lock_free_cursor_stress_8_threads :: proc(t: ^testing.T) {
	// Scenario A: 1 owner + 7 thieves hammering a single 1,200-item partition
	// containing 120 heavy items (> thief_cap) at indices [0..119] and 1,080 light items at [120..1199].
	N :: 1200
	HEAVY_COUNT :: 120
	THIEF_CAP :: 1000.0
	NUM_THREADS :: 8

	weights, w_err := make([]f64, N, context.allocator)
	testing.expect_value(t, w_err, mem.Allocator_Error.None)
	defer delete(weights, context.allocator)

	claims, c_err := make([]i32, N, context.allocator)
	testing.expect_value(t, c_err, mem.Allocator_Error.None)
	defer delete(claims, context.allocator)

	for i in 0 ..< N {
		if i < HEAVY_COUNT {
			// Descending heavy weights strictly > THIEF_CAP.
			weights[i] = 50_000.0 - f64(i) * 100.0
		} else {
			// Descending light weights strictly <= THIEF_CAP.
			weights[i] = 900.0 - f64(i - HEAVY_COUNT) * 0.5
		}
	}

	shared := _Cursor_Stress_Shared{
		weights   = weights,
		thief_cap = THIEF_CAP,
		claims    = claims,
	}
	sync.atomic_store_explicit(&shared.cursor, partition_cursor_pack(0, u32(N)), .Release)
	sync.atomic_store_explicit(&shared.start_gate, 0, .Release)

	args: [NUM_THREADS]_Cursor_Worker_Arg
	threads: [NUM_THREADS]^thread.Thread
	for i in 0 ..< NUM_THREADS {
		args[i] = _Cursor_Worker_Arg{
			shared   = &shared,
			is_owner = i == 0,
		}
		threads[i] = thread.create_and_start_with_data(&args[i], _cursor_stress_worker)
	}

	sync.atomic_store_explicit(&shared.start_gate, 1, .Release)

	for th in threads {
		if th != nil {
			thread.join(th)
			thread.destroy(th)
		}
	}

	testing.expect_value(t, sync.atomic_load_explicit(&shared.heavy_stolen, .Acquire), i32(0))

	skipped := 0
	duplicated := 0
	for i in 0 ..< N {
		cnt := sync.atomic_load_explicit(&claims[i], .Acquire)
		if cnt == 0 {
			skipped += 1
		} else if cnt > 1 {
			duplicated += 1
		}
	}
	testing.expect_value(t, skipped, 0)
	testing.expect_value(t, duplicated, 0)

	total_owner := sync.atomic_load_explicit(&shared.owner_claims, .Acquire)
	total_thief := sync.atomic_load_explicit(&shared.thief_claims, .Acquire)
	testing.expect_value(t, int(total_owner + total_thief), N)
	testing.expectf(
		t,
		int(total_owner) >= HEAVY_COUNT,
		"owner must claim at least all %d heavy items, got %d",
		HEAVY_COUNT,
		total_owner,
	)

	// Scenario B: High-contention 1-element boundary convergence repeated 200 times
	// (owner + 7 thieves racing simultaneously on head=0, tail=1).
	for iter in 0 ..< 200 {
		w1 := [1]f64{500.0}
		c1 := [1]i32{0}
		s1 := _Cursor_Stress_Shared{
			weights   = w1[:],
			thief_cap = THIEF_CAP,
			claims    = c1[:],
		}
		sync.atomic_store_explicit(&s1.cursor, partition_cursor_pack(0, 1), .Release)
		sync.atomic_store_explicit(&s1.start_gate, 0, .Release)

		b_args: [4]_Cursor_Worker_Arg
		b_threads: [4]^thread.Thread
		for i in 0 ..< 4 {
			b_args[i] = _Cursor_Worker_Arg{shared = &s1, is_owner = i == 0}
			b_threads[i] = thread.create_and_start_with_data(&b_args[i], _cursor_stress_worker)
		}
		sync.atomic_store_explicit(&s1.start_gate, 1, .Release)
		for th in b_threads {
			if th != nil {
				thread.join(th)
				thread.destroy(th)
			}
		}
		got := sync.atomic_load_explicit(&c1[0], .Acquire)
		testing.expectf(t, got == 1, "iter %d: single-item convergence claimed %d times (expected 1)", iter, got)
	}
}

// =============================================================================
// 2. Heavy-First (LPT) Partition Ordering, Giant Balancing & Tarjan SCC Pinning
// =============================================================================

@(test)
test_wave_c3_lpt_heavy_first_and_tarjan_scc_pinning :: proc(t: ^testing.T) {
	// Build a 12-file program with:
	// - A 3-file cyclic SCC (cyc0 -> cyc1 -> cyc2 -> cyc0) with moderate type algebra
	// - 2 independent heavy files (giant_a.ts, giant_b.ts) with rich conditional/mapped/infer types
	// - 7 small light leaf files
	giant_body :: `export type DeepWrap<T> = T extends object ? { [K in keyof T]: T[K] extends infer U ? ` + "`wrap_${string & K}`" + ` | U : never } : T;
export interface GiantRecord {
  a0: string; a1: number; a2: boolean; a3: string[]; a4: number[]; a5: Record<string, number>;
  b0: string; b1: number; b2: boolean; b3: string[]; b4: number[]; b5: Record<string, string>;
  c0: string; c1: number; c2: boolean; c3: string[]; c4: number[]; c5: Record<string, boolean>;
  d0: string; d1: number; d2: boolean; d3: string[]; d4: number[]; d5: Record<string, unknown>;
}
export function processGiant<T extends GiantRecord>(x: T): DeepWrap<T> { return x as unknown as DeepWrap<T>; }
export function helper1(x: GiantRecord): number { return x.a1 + x.b1 + x.c1 + x.d1; }
export function helper2(x: GiantRecord): string { return x.a0 + x.b0 + x.c0 + x.d0; }
export function helper3(x: GiantRecord): boolean { return x.a2 && x.b2 && x.c2 && x.d2; }
`
	giant_b_body :: `import type { GiantRecord as GiantRecordA } from "./giant_a";
export type ConnectedGiant = GiantRecordA;
` + giant_body
	files := [12]program.Memory_File{
		// 3-file strongly connected cycle: cyc0 -> cyc1 -> cyc2 -> cyc0
		{path = "/p/cyc0.ts", content = `import type { Cyc1 } from "./cyc1"; export interface Cyc0 { next?: Cyc1; id: number; } export type C0<T> = T extends string ? Cyc0 : never;`},
		{path = "/p/cyc1.ts", content = `import type { Cyc2 } from "./cyc2"; export interface Cyc1 { next?: Cyc2; tag: string; } export type C1<T> = T extends number ? Cyc1 : never;`},
		{path = "/p/cyc2.ts", content = `import type { Cyc0 } from "./cyc0"; export interface Cyc2 { next?: Cyc0; ok: boolean; } export type C2<T> = T extends boolean ? Cyc2 : never;`},
		// 2 connected heavy giants (giant_b imports giant_a; LPT giant balancing must STILL place them on different workers!)
		{path = "/p/giant_a.ts", content = giant_body},
		{path = "/p/giant_b.ts", content = giant_b_body},
		// 7 light leaf modules
		{path = "/p/light0.ts", content = `export const l0 = 0;`},
		{path = "/p/light1.ts", content = `export const l1 = 1;`},
		{path = "/p/light2.ts", content = `export const l2 = 2;`},
		{path = "/p/light3.ts", content = `export const l3 = 3;`},
		{path = "/p/light4.ts", content = `export const l4 = 4;`},
		{path = "/p/light5.ts", content = `export const l5 = 5;`},
		{path = "/p/light6.ts", content = `export const l6 = 6;`},
	}
	roots := [12]string{
		"/p/cyc0.ts", "/p/cyc1.ts", "/p/cyc2.ts",
		"/p/giant_a.ts", "/p/giant_b.ts",
		"/p/light0.ts", "/p/light1.ts", "/p/light2.ts", "/p/light3.ts", "/p/light4.ts", "/p/light5.ts", "/p/light6.ts",
	}

	prog, ok := program.program_load_memory(files[:], roots[:], allocator = context.allocator)
	testing.expect(t, ok, "program load failed")
	defer program.program_destroy(prog)

	check_files, cf_err := collect_checkable_files(prog, context.allocator)
	testing.expect_value(t, cf_err, mem.Allocator_Error.None)
	defer delete(check_files, context.allocator)
	testing.expect_value(t, len(check_files), 12)

	parts, p_err := partition_files_fennel(prog, check_files, 3, true, context.allocator)
	testing.expect_value(t, p_err, mem.Allocator_Error.None)
	defer file_partitions_destroy(&parts, context.allocator)
	testing.expect_value(t, parts.count, 3)
	testing.expect(t, parts.thief_cap > 0.0, "thief_cap should be positive")
	testing.expect_value(t, len(parts.weights), len(parts.files))

	// Map each path -> partition index & verify strictly descending weights (LPT) inside every partition!
	path_part := make(map[string]int, 16, context.allocator)
	defer delete(path_part)
	path_weight := make(map[string]f64, 16, context.allocator)
	defer delete(path_weight)

	for p in 0 ..< parts.count {
		start := parts.offsets[p]
		end := parts.offsets[p + 1]
		testing.expect(t, end > start, "partition must be non-empty")
		for idx in start ..< end {
			fid := parts.files[idx]
			w := parts.weights[idx]
			path_part[prog.files[fid].path] = p
			path_weight[prog.files[fid].path] = w
			if idx > start {
				testing.expectf(
					t,
					parts.weights[idx - 1] >= w,
					"partition %d not sorted heaviest-first (LPT) at [%d]: %.1f < %.1f",
					p, idx, parts.weights[idx - 1], w,
				)
			}
		}
	}

	// Verify Tarjan SCC pinning: cyc0, cyc1, cyc2 MUST all be in the SAME partition!
	p_c0 := path_part["/p/cyc0.ts"]
	p_c1 := path_part["/p/cyc1.ts"]
	p_c2 := path_part["/p/cyc2.ts"]
	testing.expectf(
		t,
		p_c0 == p_c1 && p_c1 == p_c2,
		"expected Tarjan SCC (cyc0, cyc1, cyc2) to be pinned to the same partition, got (%d, %d, %d)",
		p_c0, p_c1, p_c2,
	)

	// Verify giant balancing: giant_a and giant_b must NOT pile onto the same partition!
	p_ga := path_part["/p/giant_a.ts"]
	p_gb := path_part["/p/giant_b.ts"]
	testing.expectf(
		t,
		p_ga != p_gb,
		"expected independent giants giant_a and giant_b to balance across different partitions, both landed in %d",
		p_ga,
	)

	// Verify giants exceed thief_cap (cannot be stolen cold) while light leaves are <= thief_cap (stealable)!
	testing.expectf(
		t,
		path_weight["/p/giant_a.ts"] > parts.thief_cap,
		"giant_a weight (%.1f) should exceed thief_cap (%.1f)",
		path_weight["/p/giant_a.ts"], parts.thief_cap,
	)
	testing.expectf(
		t,
		path_weight["/p/light0.ts"] <= parts.thief_cap,
		"light0 weight (%.1f) should be <= thief_cap (%.1f)",
		path_weight["/p/light0.ts"], parts.thief_cap,
	)
}

// =============================================================================
// 3. Multi-Thread Diagnostic Determinism (10 Repeated Runs == --threads 1)
// =============================================================================

@(private = "file")
_expect_diags_byte_identical :: proc(t: ^testing.T, ref, got: ^diag.Diag_Bag, run_idx: int) {
	testing.expectf(
		t,
		len(got.items) == len(ref.items),
		"run %d: diagnostic count mismatch: got %d vs ref %d",
		run_idx, len(got.items), len(ref.items),
	)
	n := min(len(got.items), len(ref.items))
	for i in 0 ..< n {
		a := ref.items[i]
		b := got.items[i]
		testing.expectf(t, a.source_id == b.source_id, "run %d diag[%d]: source_id mismatch", run_idx, i)
		testing.expectf(t, a.span == b.span, "run %d diag[%d]: span mismatch", run_idx, i)
		testing.expectf(t, a.code == b.code, "run %d diag[%d]: code mismatch", run_idx, i)
		testing.expectf(t, a.severity == b.severity, "run %d diag[%d]: severity mismatch", run_idx, i)
		testing.expectf(t, a.tag == b.tag, "run %d diag[%d]: tag mismatch", run_idx, i)
		testing.expectf(t, a.expected == b.expected, "run %d diag[%d]: expected mismatch", run_idx, i)
		testing.expectf(t, a.found == b.found, "run %d diag[%d]: found mismatch", run_idx, i)
	}
}

@(test)
test_wave_c3_multithread_diag_determinism_10_runs :: proc(t: ^testing.T) {
	N :: 24
	owned_paths, p_err := make([]string, N, context.allocator)
	testing.expect_value(t, p_err, mem.Allocator_Error.None)
	owned_srcs, s_err := make([]string, N, context.allocator)
	testing.expect_value(t, s_err, mem.Allocator_Error.None)
	mem_files, m_err := make([]program.Memory_File, N, context.allocator)
	testing.expect_value(t, m_err, mem.Allocator_Error.None)
	roots, r_err := make([]string, N, context.allocator)
	testing.expect_value(t, r_err, mem.Allocator_Error.None)
	defer {
		for s in owned_paths { delete(s, context.allocator) }
		for s in owned_srcs { delete(s, context.allocator) }
		delete(owned_paths, context.allocator)
		delete(owned_srcs, context.allocator)
		delete(mem_files, context.allocator)
		delete(roots, context.allocator)
	}

	owned_paths[0] = strings.clone("/det/core.ts", context.allocator)
	owned_srcs[0] = strings.clone(
		`export type Unwrap<T> = T extends { value: infer V } ? V : T;
export interface Box<T> { readonly value: T; }
export function box<T>(value: T): Box<T> { return { value }; }
`,
		context.allocator,
	)
	mem_files[0] = program.Memory_File{path = owned_paths[0], content = owned_srcs[0]}
	roots[0] = owned_paths[0]

	for i in 1 ..< N {
		owned_paths[i] = fmt.aprintf("/det/f_%02d.ts", i, allocator = context.allocator)
		if i % 3 == 0 {
			owned_srcs[i] = fmt.aprintf(
				`import {{ box, type Unwrap, type Box }} from "./core";
export const ok%d: Unwrap<Box<number>> = %d;
export const bad%d: string = box(%d).value;
// @ts-expect-error intentional unused directive test
export const fine%d: number = 1;
`,
				i, i, i, i, i,
				allocator = context.allocator,
			)
		} else {
			owned_srcs[i] = fmt.aprintf(
				`import {{ box, type Unwrap, type Box }} from "./core";
export const v%d: Unwrap<Box<string>> = "s%d";
// @ts-expect-error expected mismatch
export const sup%d: number = box("x").value;
`,
				i, i, i,
				allocator = context.allocator,
			)
		}
		mem_files[i] = program.Memory_File{path = owned_paths[i], content = owned_srcs[i]}
		roots[i] = owned_paths[i]
	}

	prog, ok := program.program_load_memory(mem_files, roots, allocator = context.allocator)
	testing.expect(t, ok, "program load failed")
	defer program.program_destroy(prog)

	// Reference single-threaded run (`--threads 1`).
	ref_bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&ref_bag, diag.Bag_Options{unlimited = true}, context.allocator), mem.Allocator_Error.None)
	defer diag.bag_destroy(&ref_bag)

	ref_ok, ref_stats := check_program_parallel(prog, &ref_bag, Check_Pool_Options{
		worker_count            = 1,
		memory_budget_bytes     = DEFAULT_WORKER_MEMORY_BUDGET,
		use_fennel_partitioning = true,
	}, context.allocator)
	testing.expect(t, !ref_ok, "expected deterministic errors in fixture")
	testing.expect_value(t, ref_stats.files_checked, N)
	testing.expect(t, len(ref_bag.items) > 0, "expected non-empty diagnostics")

	// 10 repeated 8-worker runs must all be byte-identical to `--threads 1`!
	for run in 0 ..< 10 {
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, diag.Bag_Options{unlimited = true}, context.allocator), mem.Allocator_Error.None)
		defer diag.bag_destroy(&bag)

		pok, stats := check_program_parallel(prog, &bag, Check_Pool_Options{
			worker_count            = 8,
			memory_budget_bytes     = DEFAULT_WORKER_MEMORY_BUDGET,
			use_fennel_partitioning = true,
		}, context.allocator)
		testing.expect_value(t, pok, ref_ok)
		testing.expect_value(t, stats.files_checked, N)
		testing.expect_value(t, stats.workers_used, 8)
		_expect_diags_byte_identical(t, &ref_bag, &bag, run)
	}
}

// =============================================================================
// 4. Gate-Safe `default_worker_count` & 512 MiB Budget Invariants
// =============================================================================

@(test)
test_wave_c3_default_worker_count_gate_safe :: proc(t: ^testing.T) {
	// Verify DEFAULT_WORKER_MEMORY_BUDGET was raised to 512 MiB.
	testing.expect_value(t, DEFAULT_WORKER_MEMORY_BUDGET, uint(512 * mem.Megabyte))

	// Red-Team P1-2: `modern_50` and `modern_200` (flat projects < 256 files) MUST stay <= 4 workers!
	testing.expect_value(t, default_worker_count(12, 50, 80_000.0, 1), 4)
	testing.expect_value(t, default_worker_count(12, 200, 380_000.0, 1), 4)
	testing.expect_value(t, default_worker_count(16, 255, 450_000.0, 5), 4)

	// Large/heavy repos (>= 256 files or dense type-level algebra) scale cleanly up to clamp(cores, 1, 8).
	testing.expect_value(t, default_worker_count(12, 588, 400_000.0, 40), 8) // valibot-src
	testing.expect_value(t, default_worker_count(12, 281, 450_000.0, 90), 8) // kysely-src
	testing.expect_value(t, default_worker_count(12, 340, 420_000.0, 280), 8) // type-fest
	testing.expect_value(t, default_worker_count(12, 500, 260_000.0, 0), 7) // ts_project_500

	// Generic-dense medium repos (< 256 files, >= 20 algebra files & >= 10% density) scale cleanly > 4, <= 8.
	zod_w := default_worker_count(12, 120, 350_000.0, 40)
	testing.expectf(t, zod_w > 4 && zod_w <= 8, "expected zod-like generic-dense repo to scale to 5..8 workers, got %d", zod_w)
	hono_w := default_worker_count(12, 157, 250_000.0, 25)
	testing.expectf(t, hono_w > 4 && hono_w <= 8, "expected hono-like generic-dense repo to scale to 5..8 workers, got %d", hono_w)

	// Core-count & file-count bounds.
	testing.expect_value(t, default_worker_count(4, 500, 900_000.0, 200), 4)
	testing.expect_value(t, default_worker_count(2, 500, 900_000.0, 200), 2)
	testing.expect_value(t, default_worker_count(12, 2, 100.0, 0), 2)
	testing.expect_value(t, default_worker_count(12, 0, 0.0, 0), 1)
}
