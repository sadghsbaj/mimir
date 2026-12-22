package mimir_perf

import "core:fmt"
import "core:math"
import "core:net"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"
import bproc "mimir_browser:proc"

// =============================================================================
// 1. Statistics Unit Tests (`stats.odin`)
// =============================================================================

@(test)
test_stats_quantiles_iqr_cv_and_immutability :: proc(t: ^testing.T) {
	alloc := context.allocator

	orig := [10]f64{500, 100, 900, 200, 800, 300, 700, 400, 600, 1000}
	copy_before := orig

	st := compute_stats(orig[:], alloc, 1e9)
	// Caller slice MUST NOT be mutated!
	for i in 0 ..< len(orig) {
		testing.expect_value(t, orig[i], copy_before[i])
	}

	testing.expect_value(t, st.count, 10)
	testing.expect_value(t, st.min, 100.0)
	testing.expect_value(t, st.max, 1000.0)
	testing.expect(t, math.abs(st.p50 - 550.0) < 1e-9)
	testing.expect(t, math.abs(st.mean - 550.0) < 1e-9)
	testing.expect(t, st.p95 > st.p50 && st.p99 >= st.p95 && st.p99 <= 1000.0)
	testing.expect(t, st.iqr > 0.0)
	testing.expect(t, st.cv_pct > 50.0 && st.cv_pct < 60.0)
	testing.expect(t, math.abs(st.ops_per_sec - (1e9 / 550.0)) < 1.0)

	// Empty slice returns zeros with zero NaN/Inf.
	empty := compute_stats(nil, alloc)
	testing.expect_value(t, empty.count, 0)
	testing.expect(t, !math.is_nan(empty.p50) && !math.is_nan(empty.cv_pct))
}

@(test)
test_ols_regression_linear_flat_noisy_constant :: proc(t: ^testing.T) {
	// Perfect linear leak: y = 1000 + 25000 * x
	linear := [8]f64{1000, 26000, 51000, 76000, 101000, 126000, 151000, 176000}
	r_lin := ols_regression(linear[:])
	testing.expect_value(t, r_lin.n, 8)
	testing.expect(t, math.abs(r_lin.slope - 25000.0) < 1e-6)
	testing.expect(t, math.abs(r_lin.intercept - 1000.0) < 1e-6)
	testing.expect(t, r_lin.r2 > 0.9999)
	testing.expect(t, r_lin.t_stat > 100.0)
	testing.expect(t, math.abs(r_lin.total_delta - 175000.0) < 1e-6)

	// Constant series: zero variance -> zero NaN/Inf, slope=0, r2=0, t_stat=0.
	constant := [8]f64{4096, 4096, 4096, 4096, 4096, 4096, 4096, 4096}
	r_const := ols_regression(constant[:])
	testing.expect(t, !math.is_nan(r_const.slope) && !math.is_inf(r_const.slope, 0))
	testing.expect(t, !math.is_nan(r_const.r2) && !math.is_nan(r_const.t_stat))
	testing.expect_value(t, r_const.slope, 0.0)
	testing.expect_value(t, r_const.r2, 0.0)
	testing.expect_value(t, r_const.t_stat, 0.0)
	testing.expect_value(t, r_const.total_delta, 0.0)

	// Noisy oscillating series -> low R2, not a linear trend.
	noisy := [8]f64{1000, 9000, 1200, 8800, 1100, 9100, 1300, 8900}
	r_noisy := ols_regression(noisy[:])
	testing.expect(t, r_noisy.r2 < 0.2)
	testing.expect(t, r_noisy.t_stat < 2.0)

	// Short edge cases (0 and 1 elements).
	r0 := ols_regression(nil)
	testing.expect_value(t, r0.n, 0)
	one := [1]f64{42.0}
	r1 := ols_regression(one[:])
	testing.expect_value(t, r1.n, 1)
	testing.expect_value(t, r1.intercept, 42.0)
}

@(test)
test_mann_whitney_u_verdicts_ties_and_insufficient :: proc(t: ^testing.T) {
	alloc := context.allocator

	// 1. Insufficient samples (< 5).
	small_a := [4]f64{100, 101, 102, 103}
	small_b := [4]f64{50, 51, 52, 53}
	r_ins := mann_whitney_u(small_a[:], small_b[:], 5.0, alloc)
	testing.expect_value(t, r_ins.verdict, MWU_Verdict.Insufficient_Data)

	// 2. Clear FASTER (base ~100ms, curr ~50ms).
	base_fast := [10]f64{100, 102, 99, 101, 103, 98, 100, 104, 99, 101}
	curr_fast := [10]f64{50, 51, 49, 52, 48, 50, 51, 49, 50, 52}
	r_fast := mann_whitney_u(base_fast[:], curr_fast[:], 5.0, alloc)
	testing.expect_value(t, r_fast.verdict, MWU_Verdict.Faster)
	testing.expect(t, r_fast.p_value < 0.01)
	testing.expect(t, r_fast.delta_pct < -45.0)

	// 3. Clear SLOWER (base ~50ms, curr ~100ms).
	r_slow := mann_whitney_u(curr_fast[:], base_fast[:], 5.0, alloc)
	testing.expect_value(t, r_slow.verdict, MWU_Verdict.Slower)
	testing.expect(t, r_slow.p_value < 0.01)
	testing.expect(t, r_slow.delta_pct > 90.0)

	// 4. NOISE (overlapping distributions).
	base_eq := [10]f64{100, 105, 95, 102, 98, 101, 99, 104, 96, 100}
	curr_eq := [10]f64{101, 99, 104, 96, 100, 102, 98, 105, 95, 100}
	r_noise := mann_whitney_u(base_eq[:], curr_eq[:], 5.0, alloc)
	testing.expect_value(t, r_noise.verdict, MWU_Verdict.Noise)
	testing.expect(t, r_noise.p_value >= 0.05)

	// 5. Heavy ties (all identical -> zero variance, p = 1.0, NOISE, zero NaN/Inf).
	all_ties := [8]f64{42, 42, 42, 42, 42, 42, 42, 42}
	r_ties := mann_whitney_u(all_ties[:], all_ties[:], 5.0, alloc)
	testing.expect_value(t, r_ties.verdict, MWU_Verdict.Noise)
	testing.expect(t, !math.is_nan(r_ties.z_score) && !math.is_nan(r_ties.p_value))
	testing.expect_value(t, r_ties.p_value, 1.0)

	// 6. Ties with significant shift (tie-corrected variance).
	tie_base := [10]f64{100, 100, 100, 100, 100, 100, 100, 100, 100, 100}
	tie_curr := [10]f64{200, 200, 200, 200, 200, 200, 200, 200, 200, 200}
	r_tie_shift := mann_whitney_u(tie_base[:], tie_curr[:], 5.0, alloc)
	testing.expect_value(t, r_tie_shift.verdict, MWU_Verdict.Slower)
	testing.expect(t, r_tie_shift.p_value < 0.01)
}

// =============================================================================
// 2. V8 CPU & Sampling Heap Profile + SourceMap Tests (`v8_profile.odin`)
// =============================================================================

@(test)
test_v8_cpu_profile_recursion_dedup_special_frames_and_sourcemap :: proc(t: ^testing.T) {
	alloc := context.allocator

	// Recursive chain: root(1) -> rec(2) -> rec(3) -> rec(4), plus GC(5), idle(6), program(7), worker(8).
	// Each sample on node 4 must count `rec` ONCE for total_us (NEVER 300%!).
	cpu_json := `{
		"nodes": [
			{"id": 1, "callFrame": {"functionName": "(root)", "url": "", "lineNumber": -1, "columnNumber": -1}, "children": [2, 5, 6, 7, 8]},
			{"id": 2, "callFrame": {"functionName": "fib", "url": "file:///app/dist/math.js", "lineNumber": 0, "columnNumber": 0}, "children": [3]},
			{"id": 3, "callFrame": {"functionName": "fib", "url": "file:///app/dist/math.js", "lineNumber": 0, "columnNumber": 0}, "children": [4]},
			{"id": 4, "callFrame": {"functionName": "fib", "url": "file:///app/dist/math.js", "lineNumber": 0, "columnNumber": 0}, "children": []},
			{"id": 5, "callFrame": {"functionName": "(garbage collector)", "url": "", "lineNumber": -1, "columnNumber": -1}, "children": []},
			{"id": 6, "callFrame": {"functionName": "(idle)", "url": "", "lineNumber": -1, "columnNumber": -1}, "children": []},
			{"id": 7, "callFrame": {"functionName": "(program)", "url": "", "lineNumber": -1, "columnNumber": -1}, "children": []},
			{"id": 8, "callFrame": {"functionName": "internalLoop", "url": "file:///tmp/.mimir-perf-worker.mjs", "lineNumber": 10, "columnNumber": 0}, "children": []}
		],
		"samples": [4, 4, 5, 6, 7, 8],
		"timeDeltas": [250, 250, 200, 100, 100, 100]
	}`

	// SourceMap v3 mapping generated line 1 col 0 -> original `../src/math.ts` line 15 (0-based 14, VLQ `c` = 14) col 0.
	// Segment: gen_col=0(A), src_idx=0(A), orig_line=14(c), orig_col=0(A) => "AAcA".
	sm_json := `{"version":3,"sources":["../src/math.ts"],"names":[],"mappings":"AAcA"}`
	sm_map := make(map[string]string, 4, alloc)
	defer delete(sm_map)
	sm_map["file:///app/dist/math.js"] = sm_json

	summary, ok := parse_cpu_profile_json(cpu_json, 5, "file:///tmp/.mimir-perf-worker.mjs", sm_map, alloc)
	defer cpu_profile_summary_destroy(&summary)
	testing.expect(t, ok)

	// Total time = 250+250+200+100+100+100 = 1000us
	testing.expect(t, math.abs(summary.total_us - 1000.0) < 1e-6)
	testing.expect(t, math.abs(summary.gc_pct - 20.0) < 1e-6)
	testing.expect(t, math.abs(summary.idle_pct - 10.0) < 1e-6)
	testing.expect(t, math.abs(summary.program_pct - 10.0) < 1e-6)

	// Worker URL excluded -> only `fib` hotspot remains.
	testing.expect_value(t, len(summary.hotspots), 1)
	if len(summary.hotspots) == 1 {
		h := summary.hotspots[0]
		testing.expect_value(t, h.function_name, "fib")
		// Self = 500/1000 = 50%, Total MUST be 50% (NOT 150%!) due to per-sample dedup!
		testing.expect(t, math.abs(h.self_pct - 50.0) < 1e-6)
		testing.expect(t, math.abs(h.total_pct - 50.0) < 1e-6)
		testing.expect(t, h.total_pct <= 100.0)
		// SourceMap remapped to `/app/src/math.ts` line 15!
		testing.expect(t, h.remapped)
		testing.expect_value(t, h.file, "/app/src/math.ts")
		testing.expect_value(t, h.line, 15)
	}
}

@(test)
test_v8_sampling_heap_profile_aggregation :: proc(t: ^testing.T) {
	alloc := context.allocator

	heap_json := `{
		"head": {
			"callFrame": {"functionName": "(root)", "url": "", "lineNumber": -1, "columnNumber": -1},
			"selfSize": 0,
			"children": [
				{
					"callFrame": {"functionName": "makeBuffers", "url": "file:///app/alloc.ts", "lineNumber": 9, "columnNumber": 2},
					"selfSize": 1048576,
					"children": [
						{
							"callFrame": {"functionName": "smallHelper", "url": "file:///app/alloc.ts", "lineNumber": 20, "columnNumber": 4},
							"selfSize": 262144,
							"children": []
						}
					]
				}
			]
		}
	}`

	// 1000 ops over 0.5 seconds.
	summary, ok := parse_heap_profile_json(heap_json, 1000.0, 0.5, 5, "", nil, alloc)
	defer heap_profile_summary_destroy(&summary)
	testing.expect(t, ok)

	expected_total := 1048576.0 + 262144.0 // 1.25 MiB
	testing.expect(t, math.abs(summary.total_bytes - expected_total) < 1e-3)
	testing.expect(t, math.abs(summary.bytes_per_op - (expected_total / 1000.0)) < 1e-3)
	testing.expect(t, math.abs(summary.mb_per_sec - 2.5) < 1e-3)
	testing.expect_value(t, len(summary.hotspots), 2)
	if len(summary.hotspots) == 2 {
		testing.expect_value(t, summary.hotspots[0].function_name, "makeBuffers")
		testing.expect_value(t, summary.hotspots[0].line, 10)
		testing.expect(t, math.abs(summary.hotspots[0].pct - 80.0) < 1e-3)
		testing.expect_value(t, summary.hotspots[1].function_name, "smallHelper")
		testing.expect(t, math.abs(summary.hotspots[1].pct - 20.0) < 1e-3)
	}
}

// =============================================================================
// 3. SQLite Store Tests (`store.odin`): CRUD, LE BLOB, Symlink, Concurrency
// =============================================================================

@(private = "file")
_Concurrent_Save_Task :: struct {
	root:  string,
	name:  string,
	err:   Store_Error,
}

@(private = "file")
_concurrent_save_worker :: proc(th: ^thread.Thread) {
	task := (^_Concurrent_Save_Task)(th.data)
	samples := [5]f64{100.5, 101.25, 99.75, 100.0, 102.5}
	rec := Baseline_Record{
		target  = "bench.ts#fn",
		kind    = "node",
		p50_ns  = 100.5,
		samples = samples[:],
	}
	recs := [1]Baseline_Record{rec}
	task.err = store_save_baseline(task.root, ".mimir/cache", task.name, "node", "abc123", "v22", recs[:], context.allocator)
}

@(test)
test_store_crud_blob_roundtrip_symlink_and_concurrency :: proc(t: ^testing.T) {
	alloc := context.allocator

	tmp_root, terr := os.make_directory_temp("", "mimir-perf-store-*", alloc)
	testing.expect_value(t, terr, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	// 1. Baseline name validation.
	testing.expect(t, is_valid_baseline_name("main"))
	testing.expect(t, is_valid_baseline_name("v1.2.3_rc-1"))
	testing.expect(t, !is_valid_baseline_name(""))
	testing.expect(t, !is_valid_baseline_name(".."))
	testing.expect(t, !is_valid_baseline_name("bad/name"))
	testing.expect(t, !is_valid_baseline_name("bad name"))

	// 2. Concurrent fresh-cache creation (4 threads racing on nonexistent `.mimir/cache/perf`).
	tasks: [4]_Concurrent_Save_Task
	threads: [4]^thread.Thread
	names := [4]string{"race-0", "race-1", "race-2", "race-3"}
	for i in 0 ..< 4 {
		tasks[i] = _Concurrent_Save_Task{root = tmp_root, name = names[i]}
		threads[i] = thread.create(_concurrent_save_worker)
		threads[i].data = &tasks[i]
		thread.start(threads[i])
	}
	for i in 0 ..< 4 {
		thread.join(threads[i])
		thread.destroy(threads[i])
		testing.expect_value(t, tasks[i].err, Store_Error.None)
	}

	// Verify `.mimir/cache/.gitignore` exists and contains exact `"*\n"`.
	gi_path, _ := os.join_path({tmp_root, ".mimir", "cache", ".gitignore"}, alloc)
	defer delete(gi_path, alloc)
	gi_bytes, gi_err := os.read_entire_file(gi_path, alloc)
	testing.expect_value(t, gi_err, nil)
	testing.expect_value(t, string(gi_bytes), "*\n")
	delete(gi_bytes, alloc)

	// 3. Bit-exact LE f64 BLOB round-trip + list + delete.
	exact_samples := [6]f64{12.3456789012345, 0.00000125, 987654321.125, 1e-308, 42.0, 99999.99999}
	rec := Baseline_Record{
		target             = "src/sort.ts#quickSort",
		kind               = "node",
		p50_ns             = 12345.5,
		p95_ns             = 14000.0,
		p99_ns             = 15000.0,
		mean_ns            = 12500.0,
		cv_pct             = 3.2,
		ops_per_sec        = 81000.0,
		alloc_bytes_per_op = 256.0,
		gc_pct             = 1.5,
		leak_slope         = 0.0,
		leak_suspect       = false,
		samples            = exact_samples[:],
		hotspots_json      = `[{"fn":"quickSort","file":"src/sort.ts","line":10,"self_pct":90.0,"total_pct":95.0,"remapped":false}]`,
		metrics_json       = `{}`,
	}
	recs := [1]Baseline_Record{rec}
	testing.expect_value(t, store_save_baseline(tmp_root, ".mimir/cache", "exact-rt", "node", "deadbeef", "v22.23.4", recs[:], alloc), Store_Error.None)

	snap, lerr := store_load_baseline(tmp_root, ".mimir/cache", "exact-rt", alloc)
	defer baseline_snapshot_destroy(&snap)
	testing.expect_value(t, lerr, Store_Error.None)
	testing.expect_value(t, snap.info.name, "exact-rt")
	testing.expect_value(t, snap.info.git_sha, "deadbeef")
	testing.expect_value(t, len(snap.records), 1)
	if len(snap.records) == 1 {
		loaded_s := snap.records[0].samples
		testing.expect_value(t, len(loaded_s), len(exact_samples))
		for i in 0 ..< min(len(loaded_s), len(exact_samples)) {
			testing.expect_value(t, transmute(u64)loaded_s[i], transmute(u64)exact_samples[i])
		}
	}

	list, list_err := store_list_baselines(tmp_root, ".mimir/cache", alloc)
	defer baseline_info_slice_destroy(list, alloc)
	testing.expect_value(t, list_err, Store_Error.None)
	testing.expect_value(t, len(list), 5)

	testing.expect_value(t, store_delete_baseline(tmp_root, ".mimir/cache", "exact-rt", alloc), Store_Error.None)
	testing.expect_value(t, store_delete_baseline(tmp_root, ".mimir/cache", "exact-rt", alloc), Store_Error.Not_Found)

	// 4. Symlink escape rejection.
	outside_dir, oerr := os.make_directory_temp("", "mimir-perf-outside-*", alloc)
	testing.expect_value(t, oerr, nil)
	defer {
		_ = os.remove_all(outside_dir)
		delete(outside_dir, alloc)
	}
	link_path, _ := os.join_path({tmp_root, "escape-cache"}, alloc)
	defer delete(link_path, alloc)
	c_out, _ := strings.clone_to_cstring(outside_dir, alloc); defer delete(c_out, alloc)
	c_lnk, _ := strings.clone_to_cstring(link_path, alloc); defer delete(c_lnk, alloc)
	testing.expect_value(t, posix.symlink(c_out, c_lnk), posix.result.OK)

	_, esc_err := resolve_store_path(tmp_root, "escape-cache", true, alloc)
	testing.expect_value(t, esc_err, Store_Error.Path_Escape)
}

// =============================================================================
// 4. Live Node 22 Profiling, SourceMap, Leak & Save/Compare Tests
// =============================================================================

@(test)
test_live_node_mode_a_mode_b_sourcemap_leak_and_compare :: proc(t: ^testing.T) {
	alloc := context.allocator

	tmp_dir, terr := os.make_directory_temp("", "mimir-perf-node-*", alloc)
	testing.expect_value(t, terr, nil)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	// File 1: TS file using `enum` (triggers transform + inline base64 sourcemap!) + CPU & alloc work.
	ts_enum_src := `export enum Weight {
	Low = 1,
	High = 7,
}

export function computeHash(n: number = 400): number {
	let acc = Weight.High;
	const arr = new Array<number>(64);
	for (let i = 0; i < n; i++) {
		arr[i & 63] = (i * 31 + acc) | 0;
		acc = (acc * 33 + arr[i & 63]) | 0;
	}
	return acc;
}
`
	ts_enum_path, _ := os.join_path({tmp_dir, "enum_work.ts"}, alloc)
	defer delete(ts_enum_path, alloc)
	testing.expect_value(t, os.write_entire_file(ts_enum_path, transmute([]u8)ts_enum_src), nil)

	// Mode A run on enum_work.ts#computeHash with --args.
	mode_a_target := fmt.aprintf("%s#computeHash", ts_enum_path, allocator = alloc)
	defer delete(mode_a_target, alloc)
	t_arr_a := [1]string{mode_a_target}

	rep_a := run_node_perf(
		Node_Run_Options{
			project_root = tmp_dir,
			cache_dir    = ".mimir/cache",
			targets      = t_arr_a[:],
			args_json    = "[500]",
			warmup_ms    = 50,
			time_ms      = 120,
			cpu_ms       = 150,
			alloc_ms     = 120,
			top_n        = 5,
			no_leak      = true,
			stub_assets  = true,
		},
		alloc,
	)
	defer node_run_report_destroy(&rep_a)
	testing.expect(t, rep_a.ok)
	testing.expect_value(t, len(rep_a.results), 1)
	if len(rep_a.results) == 1 {
		r := rep_a.results[0]
		testing.expect(t, r.ok)
		testing.expect(t, len(r.samples_ns) >= 30)
		testing.expect(t, r.stats.p50 > 0.0)
		testing.expect(t, r.has_cpu)
		testing.expect(t, r.has_heap)
		// Verify CPU hotspot contains `computeHash` and sourcemap remapped back to enum_work.ts!
		found_fn := false
		for h in r.cpu.hotspots {
			if h.function_name == "computeHash" {
				found_fn = true
				testing.expect(t, strings.has_suffix(h.file, "enum_work.ts"))
				testing.expect(t, h.line >= 6 && h.line <= 14)
				testing.expect(t, h.total_pct <= 100.0)
			}
		}
		testing.expect(t, found_fn)
	}

	// File 2: Mode B `*.bench.ts` with clean vs intentional memory-leaking target + `_helper` skipped!
	bench_src := `const leakedPool: Uint8Array[] = [];

export function _privateHelper(): number {
	return 42;
}

export function cleanWork(): number {
	let sum = 0;
	for (let i = 0; i < 200; i++) {
		sum += (i * 17) ^ 3;
	}
	return sum;
}

export const leakingWork = {
	warmupMs: 20,
	iterations: 20,
	run() {
		// Retain ~256 KiB of JS strings/arrays per call so heapUsed grows linearly across GC cycles!
		const chunk = new Array(1024).fill("leak-payload-" + Math.random());
		leakedPool.push(chunk as unknown as Uint8Array);
		return leakedPool.length;
	},
};
`
	bench_path, _ := os.join_path({tmp_dir, "leak.bench.ts"}, alloc)
	defer delete(bench_path, alloc)
	testing.expect_value(t, os.write_entire_file(bench_path, transmute([]u8)bench_src), nil)

	t_arr_b := [1]string{bench_path}
	rep_b := run_node_perf(
		Node_Run_Options{
			project_root = tmp_dir,
			cache_dir    = ".mimir/cache",
			targets      = t_arr_b[:],
			warmup_ms    = 40,
			time_ms      = 100,
			no_profile   = true,
			no_leak      = false,
			leak_cycles  = 6,
			stub_assets  = true,
		},
		alloc,
	)
	defer node_run_report_destroy(&rep_b)
	testing.expect(t, rep_b.ok)
	// `_privateHelper` MUST be skipped -> exactly 2 exports: `cleanWork` and `leakingWork`.
	testing.expect_value(t, len(rep_b.results), 2)
	saw_clean := false
	saw_leak := false
	for r in rep_b.results {
		testing.expect(t, r.ok)
		testing.expect(t, r.leak.ran)
		if r.export_name == "cleanWork" {
			saw_clean = true
			testing.expect(t, !r.leak.leak_suspect)
		} else if r.export_name == "leakingWork" {
			saw_leak = true
			testing.expect(t, r.leak.leak_suspect)
		}
	}
	testing.expect(t, saw_clean && saw_leak)

	// File 3: Save & Compare detecting real FASTER and real SLOWER via Mann-Whitney U!
	speed_path, _ := os.join_path({tmp_dir, "speed.ts"}, alloc)
	defer delete(speed_path, alloc)

	slow_v1 := `export function work(): number {
	let s = 0;
	for (let i = 0; i < 80000; i++) s = (s + i * 3) | 0;
	return s;
}
`
	fast_v2 := `export function work(): number {
	let s = 0;
	for (let i = 0; i < 2000; i++) s = (s + i * 3) | 0;
	return s;
}
`
	testing.expect_value(t, os.write_entire_file(speed_path, transmute([]u8)slow_v1), nil)
	sp_target := fmt.aprintf("%s#work", speed_path, allocator = alloc)
	defer delete(sp_target, alloc)
	sp_arr := [1]string{sp_target}

	rep_slow := run_node_perf(
		Node_Run_Options{
			project_root = tmp_dir,
			cache_dir    = ".mimir/cache",
			targets      = sp_arr[:],
			warmup_ms    = 40,
			time_ms      = 100,
			no_profile   = true,
			no_leak      = true,
		},
		alloc,
	)
	defer node_run_report_destroy(&rep_slow)
	testing.expect(t, rep_slow.ok)

	recs_slow := node_report_to_baseline_records(&rep_slow, alloc)
	defer {
		for &r in recs_slow { baseline_record_destroy(&r, alloc) }
		delete(recs_slow, alloc)
	}
	testing.expect_value(t, store_save_baseline(tmp_dir, ".mimir/cache", "slow-base", "node", "", rep_slow.node_version, recs_slow, alloc), Store_Error.None)

	// Overwrite with fast version -> compare against `slow-base` => FASTER!
	testing.expect_value(t, os.write_entire_file(speed_path, transmute([]u8)fast_v2), nil)
	rep_fast := run_node_perf(
		Node_Run_Options{
			project_root = tmp_dir,
			cache_dir    = ".mimir/cache",
			targets      = sp_arr[:],
			warmup_ms    = 40,
			time_ms      = 100,
			no_profile   = true,
			no_leak      = true,
		},
		alloc,
	)
	defer node_run_report_destroy(&rep_fast)
	testing.expect(t, rep_fast.ok)

	recs_fast := node_report_to_baseline_records(&rep_fast, alloc)
	defer {
		for &r in recs_fast { baseline_record_destroy(&r, alloc) }
		delete(recs_fast, alloc)
	}
	testing.expect_value(t, store_save_baseline(tmp_dir, ".mimir/cache", "fast-base", "node", "", rep_fast.node_version, recs_fast, alloc), Store_Error.None)

	snap_slow, s1_err := store_load_baseline(tmp_dir, ".mimir/cache", "slow-base", alloc)
	defer baseline_snapshot_destroy(&snap_slow)
	testing.expect_value(t, s1_err, Store_Error.None)

	cmp_faster := compare_against_baseline(&snap_slow, recs_fast, 5.0, alloc)
	defer compare_report_destroy(&cmp_faster)
	testing.expect_value(t, len(cmp_faster.entries), 1)
	if len(cmp_faster.entries) == 1 {
		testing.expect_value(t, cmp_faster.entries[0].mwu.verdict, MWU_Verdict.Faster)
		testing.expect_value(t, cmp_faster.improvements, 1)
	}

	// Compare slow against `fast-base` => SLOWER!
	snap_fast, s2_err := store_load_baseline(tmp_dir, ".mimir/cache", "fast-base", alloc)
	defer baseline_snapshot_destroy(&snap_fast)
	testing.expect_value(t, s2_err, Store_Error.None)

	cmp_slower := compare_against_baseline(&snap_fast, recs_slow, 5.0, alloc)
	defer compare_report_destroy(&cmp_slower)
	testing.expect_value(t, len(cmp_slower.entries), 1)
	if len(cmp_slower.entries) == 1 {
		testing.expect_value(t, cmp_slower.entries[0].mwu.verdict, MWU_Verdict.Slower)
		testing.expect_value(t, cmp_slower.regressions, 1)
	}
}

// =============================================================================
// 5. Live Chrome Browser Perf Tests (`browser_runner.odin`)
// =============================================================================

@(private = "file")
_Perf_Test_Server :: struct {
	listener: net.TCP_Socket,
	port:     int,
	stop:     bool,
	th:       ^thread.Thread,
}

@(private = "file")
_CLEAN_HTML :: `<!doctype html>
<html>
<head><title>Clean Perf Page</title></head>
<body>
  <h1 style="font-size:48px;">Mimir Clean Page</h1>
  <button id="act">Click Clean</button>
  <div id="out">0</div>
  <script>
    let count = 0;
    document.getElementById("act").addEventListener("click", () => {
      count += 1;
      document.getElementById("out").textContent = String(count);
    });
  </script>
</body>
</html>`

@(private = "file")
_LEAK_HTML :: `<!doctype html>
<html>
<head><title>Leaky Page</title></head>
<body>
  <h1>Leaky Page</h1>
  <button id="leak-btn">Trigger Leak</button>
  <div id="container"></div>
  <script>
    window.__retained = [];
    document.getElementById("leak-btn").addEventListener("click", () => {
      const container = document.getElementById("container");
      for (let i = 0; i < 6; i++) {
        const el = document.createElement("div");
        el.textContent = "leaked-node-" + i;
        const handler = () => {};
        el.addEventListener("click", handler);
        window.addEventListener("resize", handler);
        container.appendChild(el);
        window.__retained.push(el);
      }
    });
  </script>
</body>
</html>`

@(private = "file")
_CPU_HOT_HTML :: `<!doctype html>
<html>
<head><title>CPU Hot Page</title></head>
<body>
  <h1>CPU Hot Page</h1>
  <button id="burn">Burn CPU</button>
  <div id="res"></div>
  <script>
    function heavyBrowserLoop() {
      let acc = 0;
      for (let i = 0; i < 12000000; i++) {
        acc = (acc + ((i * 7) ^ 13)) | 0;
      }
      return acc;
    }
    document.getElementById("burn").addEventListener("click", () => {
      document.getElementById("res").textContent = String(heavyBrowserLoop());
    });
  </script>
</body>
</html>`

@(private = "file")
_VITE_DEV_HTML :: `<!doctype html>
<html>
<head>
  <title>Vite Dev Page</title>
  <script type="module" src="/@vite/client"></script>
</head>
<body><h1>Vite Dev App</h1></body>
</html>`

@(private = "file")
_perf_test_server_loop :: proc(th: ^thread.Thread) {
	srv := (^_Perf_Test_Server)(th.data)
	for !sync.atomic_load_explicit(&srv.stop, .Acquire) {
		sock, _, err := net.accept_tcp(srv.listener)
		if err != nil {
			break
		}
		// Mandatory bounded socket timeouts so keep-alive / slow clients NEVER deadlock shutdown!
		_ = net.set_option(sock, .Receive_Timeout, 150 * time.Millisecond)
		_ = net.set_option(sock, .Send_Timeout, 1 * time.Second)
		buf: [1024]u8
		n, rerr := net.recv_tcp(sock, buf[:])
		if rerr == nil && n > 0 {
			req := string(buf[:n])
			body := _CLEAN_HTML
			ctype := "text/html"
			if strings.has_prefix(req, "GET /leak") {
				body = _LEAK_HTML
			} else if strings.has_prefix(req, "GET /cpu") {
				body = _CPU_HOT_HTML
			} else if strings.has_prefix(req, "GET /vite") {
				body = _VITE_DEV_HTML
			} else if strings.has_prefix(req, "GET /@vite/client") {
				body = "export const hot = true;"
				ctype = "application/javascript"
			}
			hdr := fmt.aprintf(
				"HTTP/1.1 200 OK\r\nContent-Type: %s\r\nContent-Length: %d\r\nConnection: close\r\n\r\n",
				ctype,
				len(body),
				allocator = context.allocator,
			)
			_, _ = net.send_tcp(sock, transmute([]u8)hdr)
			_, _ = net.send_tcp(sock, transmute([]u8)body)
			delete(hdr, context.allocator)
		}
		net.close(sock)
	}
}

@(private = "file", require_results)
_perf_test_server_start :: proc() -> (^_Perf_Test_Server, bool) {
	ep := net.Endpoint{address = net.IP4_Address{127, 0, 0, 1}, port = 0}
	sock, err := net.listen_tcp(ep)
	if err != nil {
		return nil, false
	}
	bound, berr := net.bound_endpoint(sock)
	if berr != nil {
		net.close(sock)
		return nil, false
	}
	srv, aerr := new(_Perf_Test_Server, context.allocator)
	if aerr != .None {
		net.close(sock)
		return nil, false
	}
	srv.listener = sock
	srv.port = bound.port
	srv.th = thread.create(_perf_test_server_loop)
	srv.th.data = srv
	thread.start(srv.th)
	return srv, true
}

@(private = "file")
_perf_test_server_stop :: proc(srv: ^_Perf_Test_Server) {
	if srv == nil {
		return
	}
	sync.atomic_store_explicit(&srv.stop, true, .Release)
	_ = net.shutdown(srv.listener, .Both)
	if ws, werr := net.dial_tcp_from_endpoint(
		net.Endpoint{address = net.IP4_Loopback, port = srv.port},
	); werr == nil {
		net.close(ws)
	}
	net.close(srv.listener)
	if srv.th != nil {
		thread.join(srv.th)
		thread.destroy(srv.th)
	}
	free(srv, context.allocator)
}

@(test)
test_live_chrome_browser_perf_vitals_leaks_cpu_and_dev_caveat :: proc(t: ^testing.T) {
	alloc := context.allocator

	disc, derr := bproc.discover_browser({}, alloc)
	defer bproc.discover_result_destroy(&disc)
	if derr != .None {
		// Skip cleanly if Chrome/Chromium is unavailable on a headless CI host.
		return
	}

	srv, sok := _perf_test_server_start()
	testing.expect(t, sok)
	if !sok {
		return
	}
	defer _perf_test_server_stop(srv)

	tmp_dir, terr := os.make_directory_temp("", "mimir-perf-e2e-*", alloc)
	testing.expect_value(t, terr, nil)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	base_url := fmt.aprintf("http://127.0.0.1:%d", srv.port, allocator = alloc)
	defer delete(base_url, alloc)

	chrome_opts := bproc.Chrome_Options{
		browser_path       = disc.path,
		sandbox            = .Auto,
		startup_timeout_ms = 15_000,
		viewport_width     = 1280,
		viewport_height    = 720,
		headed             = false,
	}

	// 1. Clean scenario: 0 leaks + real FCP/LCP/Layout metrics.
	clean_sc_path, _ := os.join_path({tmp_dir, "clean.e2e.toml"}, alloc)
	defer delete(clean_sc_path, alloc)
	clean_sc := fmt.aprintf(`
name = "clean-click"
base_url = "%s"
[[steps]]
action = "goto"
url = "/clean"
[[steps]]
action = "click"
selector = "#act"
`, base_url, allocator = alloc)
	defer delete(clean_sc, alloc)
	testing.expect_value(t, os.write_entire_file(clean_sc_path, transmute([]u8)clean_sc), nil)

	res_clean := run_browser_perf(
		Browser_Perf_Options{
			workspace_root = tmp_dir,
			cache_dir      = ".mimir/cache",
			scenario_path  = clean_sc_path,
			browser_opts   = chrome_opts,
			runs           = 1,
			leak           = true,
			leak_cycles    = 5,
			leak_mode      = .Auto,
		},
		alloc,
	)
	defer browser_perf_result_destroy(&res_clean)
	testing.expect(t, res_clean.ok)
	testing.expect(t, res_clean.stats.p50 > 0.0)
	testing.expect(t, res_clean.vitals.has_fcp || res_clean.vitals.has_dcl)
	testing.expect(t, res_clean.metrics.nodes > 0.0)
	testing.expect(t, res_clean.leak.ran)
	testing.expect(t, !res_clean.leak.dom_leak_suspect)
	testing.expect(t, !res_clean.leak.listener_leak_suspect)
	testing.expect(t, !res_clean.dev_server_hit)

	// 2. Intentional DOM + EventListener leak scenario!
	leak_sc_path, _ := os.join_path({tmp_dir, "leak.e2e.toml"}, alloc)
	defer delete(leak_sc_path, alloc)
	leak_sc := fmt.aprintf(`
name = "leaky-click"
base_url = "%s"
[[steps]]
action = "goto"
url = "/leak"
[[steps]]
action = "click"
selector = "#leak-btn"
`, base_url, allocator = alloc)
	defer delete(leak_sc, alloc)
	testing.expect_value(t, os.write_entire_file(leak_sc_path, transmute([]u8)leak_sc), nil)

	res_leak := run_browser_perf(
		Browser_Perf_Options{
			workspace_root = tmp_dir,
			cache_dir      = ".mimir/cache",
			scenario_path  = leak_sc_path,
			browser_opts   = chrome_opts,
			runs           = 1,
			leak           = true,
			leak_cycles    = 6,
			leak_mode      = .Auto,
		},
		alloc,
	)
	defer browser_perf_result_destroy(&res_leak)
	testing.expect(t, res_leak.ok)
	testing.expect(t, res_leak.leak.ran)
	testing.expect(t, res_leak.leak.dom_leak_suspect)
	testing.expect(t, res_leak.leak.listener_leak_suspect)
	testing.expect(t, res_leak.leak.leak_suspect)

	// 3. Browser JS CPU profiler (`--cpu`) catching `heavyBrowserLoop`!
	cpu_sc_path, _ := os.join_path({tmp_dir, "cpu.e2e.toml"}, alloc)
	defer delete(cpu_sc_path, alloc)
	cpu_sc := fmt.aprintf(`
name = "cpu-burn"
base_url = "%s"
[[steps]]
action = "goto"
url = "/cpu"
[[steps]]
action = "click"
selector = "#burn"
`, base_url, allocator = alloc)
	defer delete(cpu_sc, alloc)
	testing.expect_value(t, os.write_entire_file(cpu_sc_path, transmute([]u8)cpu_sc), nil)

	res_cpu := run_browser_perf(
		Browser_Perf_Options{
			workspace_root = tmp_dir,
			cache_dir      = ".mimir/cache",
			scenario_path  = cpu_sc_path,
			browser_opts   = chrome_opts,
			runs           = 1,
			cpu            = true,
			top_n          = 5,
		},
		alloc,
	)
	defer browser_perf_result_destroy(&res_cpu)
	testing.expect(t, res_cpu.ok)
	testing.expect(t, res_cpu.has_cpu)
	found_hot := false
	for h in res_cpu.cpu.hotspots {
		if h.function_name == "heavyBrowserLoop" {
			found_hot = true
		}
	}
	testing.expect(t, found_hot)

	// 4. Quick `--url` Vite dev-server `/@vite/client` detection -> non-fatal X19210 caveat!
	vite_url := fmt.aprintf("%s/vite", base_url, allocator = alloc)
	defer delete(vite_url, alloc)

	res_vite := run_browser_perf(
		Browser_Perf_Options{
			workspace_root = tmp_dir,
			cache_dir      = ".mimir/cache",
			url            = vite_url,
			browser_opts   = chrome_opts,
			runs           = 1,
		},
		alloc,
	)
	defer browser_perf_result_destroy(&res_vite)
	testing.expect(t, res_vite.ok)
	testing.expect(t, res_vite.dev_server_hit)
	saw_caveat := false
	for d in res_vite.diags {
		if d.code == DIAG_X_PERF_DEV_SERVER_CAVEAT {
			saw_caveat = true
		}
	}
	testing.expect(t, saw_caveat)

	// Avoid unused filepath import if trimmed.
	_ = filepath.base(tmp_dir)
}
