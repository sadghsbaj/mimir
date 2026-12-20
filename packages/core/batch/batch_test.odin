package batch

import "core:fmt"
import "core:sync"
import "core:testing"
import "mimir:arena"
import "mimir:diag"
import "mimir:parser"
import "mimir:semantic"
import "mimir:source"
import sp "mimir:span"

@(private = "file")
SAMPLE_JS_MODULE :: `import { helper } from "./helper.js";
export class Counter {
	#count = 0;
	constructor(initial = 0) { this.#count = initial; }
	inc(step = 1) { this.#count += step; return this.#count; }
}
export function compute(items) {
	let sum = 0;
	for (const x of items) {
		sum += helper(x ?? 0);
	}
	return sum;
}
`

@(private = "file")
SAMPLE_TS_MODULE :: `import type { Config } from "./types.ts";
export interface Result<T> { readonly ok: boolean; readonly value: T; }
export enum Mode { Fast = 0, Safe = 1 }
export function runTask<T>(cfg: Config, value: T): Result<T> {
	const active = cfg.enabled ?? true;
	return { ok: active && Mode.Fast === 0, value };
}
`

@(test)
test_batch_empty_and_single_worker :: proc(t: ^testing.T) {
	// Empty input returns zeroed Batch_Result cleanly.
	empty_res := run(nil)
	defer result_destroy(&empty_res)
	testing.expect_value(t, empty_res.stats.files_processed, u64(0))
	testing.expect_value(t, empty_res.has_errors, false)

	inputs := [2]File_Input{
		{
			path      = "a.js",
			text      = SAMPLE_JS_MODULE,
			desc      = source.descriptor_js(.Module),
			source_id = sp.Source_Id(0),
		},
		{
			path      = "b.ts",
			text      = SAMPLE_TS_MODULE,
			desc      = source.descriptor_ts(.Module),
			source_id = sp.Source_Id(1),
		},
	}

	// Parse-only single worker.
	parse_res := run(inputs[:], Batch_Options{num_workers = 1, run_semantic = false})
	defer result_destroy(&parse_res)
	testing.expect_value(t, parse_res.stats.files_processed, u64(2))
	testing.expect_value(t, parse_res.stats.bytes_processed, u64(len(SAMPLE_JS_MODULE) + len(SAMPLE_TS_MODULE)))
	testing.expect(t, parse_res.stats.total_nodes > 10, "expected parsed AST nodes")
	testing.expect_value(t, parse_res.stats.total_scopes, u64(0))
	testing.expect_value(t, parse_res.stats.total_symbols, u64(0))
	testing.expect_value(t, parse_res.stats.error_files, u64(0))
	testing.expect_value(t, parse_res.has_errors, false)

	// Parse + semantic single worker.
	sem_res := run(inputs[:], Batch_Options{num_workers = 1, run_semantic = true})
	defer result_destroy(&sem_res)
	testing.expect_value(t, sem_res.stats.files_processed, u64(2))
	testing.expect_value(t, sem_res.stats.total_nodes, parse_res.stats.total_nodes)
	testing.expect(t, sem_res.stats.total_scopes >= 4, "expected semantic scopes")
	testing.expect(t, sem_res.stats.total_symbols >= 6, "expected semantic symbols")
	testing.expect_value(t, sem_res.has_errors, false)
}

@(test)
test_batch_parallel_4_workers_matches_single_worker :: proc(t: ^testing.T) {
	NUM_FILES :: 64
	inputs := make([]File_Input, NUM_FILES, context.allocator)
	defer delete(inputs, context.allocator)

	for i in 0 ..< NUM_FILES {
		if i % 2 == 0 {
			inputs[i] = File_Input{
				path      = "mod.js",
				text      = SAMPLE_JS_MODULE,
				desc      = source.descriptor_js(.Module),
				source_id = sp.Source_Id(i),
			}
		} else {
			inputs[i] = File_Input{
				path      = "mod.ts",
				text      = SAMPLE_TS_MODULE,
				desc      = source.descriptor_ts(.Module),
				source_id = sp.Source_Id(i),
			}
		}
	}

	res_1 := run(inputs, Batch_Options{num_workers = 1, run_semantic = true})
	defer result_destroy(&res_1)

	res_4 := run(inputs, Batch_Options{
		num_workers  = 4,
		run_semantic = true,
		arena_opts   = arena.Arena_Options{mode = .Growing_VM},
	})
	defer result_destroy(&res_4)

	testing.expect_value(t, res_4.stats.files_processed, u64(NUM_FILES))
	testing.expect_value(t, res_4.stats, res_1.stats)
	testing.expect_value(t, res_4.has_errors, false)
}

@(test)
test_batch_callback_invocation :: proc(t: ^testing.T) {
	Callback_State :: struct {
		seen:       []int,
		total_hits: int,
		bad_args:   int,
	}

	NUM_FILES :: 48
	inputs := make([]File_Input, NUM_FILES, context.allocator)
	defer delete(inputs, context.allocator)
	seen := make([]int, NUM_FILES, context.allocator)
	defer delete(seen, context.allocator)

	for i in 0 ..< NUM_FILES {
		inputs[i] = File_Input{
			path      = "cb.ts",
			text      = SAMPLE_TS_MODULE,
			desc      = source.descriptor_ts(.Module),
			source_id = sp.Source_Id(i),
		}
	}

	state := Callback_State{seen = seen}
	cb :: proc(
		worker_id: int,
		file_index: int,
		sf: ^source.Source_File,
		parse_res: ^parser.Parse_Result,
		sem_res: ^semantic.Semantic_Result,
		bag: ^diag.Diag_Bag,
		user_data: rawptr,
	) {
		st := (^Callback_State)(user_data)
		if worker_id < 0 || worker_id >= 4 || sf == nil || parse_res == nil || parse_res.program == nil || sem_res == nil || bag == nil {
			sync.atomic_add(&st.bad_args, 1)
			return
		}
		sync.atomic_add(&st.seen[file_index], 1)
		sync.atomic_add(&st.total_hits, 1)
	}

	res := run(inputs, Batch_Options{num_workers = 4, run_semantic = true}, cb, &state)
	defer result_destroy(&res)

	testing.expect_value(t, res.stats.files_processed, u64(NUM_FILES))
	testing.expect_value(t, sync.atomic_load(&state.bad_args), 0)
	testing.expect_value(t, sync.atomic_load(&state.total_hits), NUM_FILES)
	for i in 0 ..< NUM_FILES {
		testing.expect_value(t, sync.atomic_load(&state.seen[i]), 1)
	}
}

@(test)
test_batch_deterministic_sorted_diagnostics :: proc(t: ^testing.T) {
	NUM_FILES :: 24
	inputs := make([]File_Input, NUM_FILES, context.allocator)
	defer delete(inputs, context.allocator)

	for i in 0 ..< NUM_FILES {
		switch i % 3 {
		case 0:
			// Clean file.
			inputs[i] = File_Input{
				path      = "ok.js",
				text      = SAMPLE_JS_MODULE,
				desc      = source.descriptor_js(.Module),
				source_id = sp.Source_Id(i),
			}
		case 1:
			// Syntax error (fatal in default Fail_Fast mode).
			inputs[i] = File_Input{
				path      = "syntax_err.js",
				text      = "const x = ;",
				desc      = source.descriptor_js(.Module),
				source_id = sp.Source_Id(i),
			}
		case 2:
			// Semantic error (redeclaration).
			inputs[i] = File_Input{
				path      = "sem_err.ts",
				text      = "const dup = 1; const dup = 2;",
				desc      = source.descriptor_ts(.Module),
				source_id = sp.Source_Id(i),
			}
		}
	}

	opts_1 := Batch_Options{
		num_workers         = 1,
		run_semantic        = true,
		collect_diagnostics = true,
	}
	res_1 := run(inputs, opts_1)
	defer result_destroy(&res_1)

	opts_4 := Batch_Options{
		num_workers         = 4,
		run_semantic        = true,
		collect_diagnostics = true,
	}
	res_4 := run(inputs, opts_4)
	defer result_destroy(&res_4)

	testing.expect_value(t, res_4.stats.files_processed, u64(NUM_FILES))
	testing.expect_value(t, res_4.stats.error_files, u64(16))
	testing.expect_value(t, res_4.stats.fatal_files, u64(8))
	testing.expect_value(t, res_4.has_errors, true)
	testing.expect_value(t, len(res_4.diagnostics.items), len(res_1.diagnostics.items))
	testing.expect(t, len(res_4.diagnostics.items) >= 16, "expected collected diagnostics from all 16 failing files")

	// Verify exact deterministic order and cloned content match between 1-worker and 4-worker runs.
	for i in 0 ..< min(len(res_1.diagnostics.items), len(res_4.diagnostics.items)) {
		d1 := res_1.diagnostics.items[i]
		d4 := res_4.diagnostics.items[i]
		testing.expect_value(t, d4.source_id, d1.source_id)
		testing.expect_value(t, d4.span, d1.span)
		testing.expect_value(t, d4.code, d1.code)
		testing.expect_value(t, d4.tag, d1.tag)
		testing.expect_value(t, d4.found, d1.found)
		if i > 0 {
			prev := res_4.diagnostics.items[i - 1]
			testing.expect(t, prev.source_id <= d4.source_id, "diagnostics must be sorted by source_id")
		}
	}
}

@(test)
test_batch_10000_files_zero_leak_stress :: proc(t: ^testing.T) {
	NUM_FILES :: 10_000
	inputs := make([]File_Input, NUM_FILES, context.allocator)
	defer delete(inputs, context.allocator)

	// Build 16 distinct JS/TS module variants so inputs exercise varied AST & scope shapes.
	variants := make([]string, 16, context.allocator)
	defer {
		for v in variants {
			delete(v, context.allocator)
		}
		delete(variants, context.allocator)
	}
	for i in 0 ..< 16 {
		if i % 2 == 0 {
			variants[i] = fmt.aprintf(
				"export class Svc_%d {{ #n = %d; run(a, b = 1) {{ let s = this.#n; for (let k = 0; k < a; k++) {{ s += b + k; }} return s; }} }}\nexport const fn_%d = (x) => x?.val ?? %d;\n",
				i,
				i,
				i,
				i,
				allocator = context.allocator,
			)
		} else {
			variants[i] = fmt.aprintf(
				"export interface Opts_%d<T> {{ readonly id: number; readonly payload: T; }}\nexport enum Kind_%d {{ A = 0, B = 1 }}\nexport function exec_%d<T>(o: Opts_%d<T>): T {{ const k = Kind_%d.A; return k === 0 ? o.payload : o.payload; }}\n",
				i,
				i,
				i,
				i,
				i,
				allocator = context.allocator,
			)
		}
	}

	for i in 0 ..< NUM_FILES {
		v := i & 15
		is_ts := (v & 1) == 1
		inputs[i] = File_Input{
			path      = "stress.ts" if is_ts else "stress.js",
			text      = variants[v],
			desc      = source.descriptor_ts(.Module) if is_ts else source.descriptor_js(.Module),
			source_id = sp.Source_Id(i),
		}
	}

	res := run(inputs, Batch_Options{
		num_workers         = 4,
		run_semantic        = true,
		collect_diagnostics = true,
	})
	defer result_destroy(&res)

	testing.expect_value(t, res.stats.files_processed, u64(NUM_FILES))
	testing.expect_value(t, res.stats.error_files, u64(0))
	testing.expect_value(t, res.stats.fatal_files, u64(0))
	testing.expect_value(t, res.has_errors, false)
	testing.expect_value(t, len(res.diagnostics.items), 0)
	testing.expect(t, res.stats.total_nodes > u64(NUM_FILES * 15), "expected substantial AST node count across 10k files")
	testing.expect(t, res.stats.total_scopes > u64(NUM_FILES * 2), "expected semantic scopes across 10k files")
	testing.expect(t, res.stats.total_symbols > u64(NUM_FILES * 4), "expected semantic symbols across 10k files")
}

@(test)
test_batch_tight_arena_oom_preserves_truncation :: proc(t: ^testing.T) {
	// Build a file that exhausts a tight 4 KiB Static_VM worker arena so `file_bag` fails
	// to push the fatal OOM diagnostic (len(file_bag.items) == 0 && file_bag.truncated == true).
	// Batch must NOT drop the truncation flag when collecting diagnostics.
	large_buf := make([]u8, 4096, context.allocator)
	defer delete(large_buf, context.allocator)
	// Fill with repeated `var x=1;\n` (9 bytes each -> ~455 statements, easily overflows 4 KiB arena).
	pattern := "var x=1;\n"
	pos := 0
	for pos + len(pattern) <= len(large_buf) {
		copy(large_buf[pos:], pattern)
		pos += len(pattern)
	}
	src := string(large_buf[:pos])

	inputs := [1]File_Input{
		{
			path      = "tight.js",
			text      = src,
			desc      = source.descriptor_js(.Script),
			source_id = sp.Source_Id(1),
		},
	}

	res := run(inputs[:], Batch_Options{
		num_workers         = 1,
		collect_diagnostics = true,
		arena_opts          = arena.Arena_Options{
			mode         = .Static_VM,
			reserve_size = 4096,
			commit_size  = 4096,
		},
	})
	defer result_destroy(&res)

	testing.expect_value(t, res.stats.files_processed, u64(1))
	testing.expect_value(t, res.stats.error_files, u64(1))
	testing.expect_value(t, res.stats.fatal_files, u64(1))
	testing.expect(t, res.has_errors, "OOM file must set res.has_errors")
	testing.expect(
		t,
		len(res.diagnostics.items) > 0 || res.diagnostics.truncated,
		"tight-arena OOM must surface either a diagnostic or res.diagnostics.truncated",
	)
}
