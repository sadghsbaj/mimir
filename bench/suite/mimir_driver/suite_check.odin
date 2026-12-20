#+vet explicit-allocators
package main

import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:time"
import "mimir:arena"
import "mimir:diag"
import astro_check "mimir_check:astro"
import checker "mimir_check:checker"
import program "mimir_check:program"
import svelte_check "mimir_check:svelte"

// Resolve tsconfig.json path whether fixture_path points to tsconfig.json or the project directory.
@(private = "file", require_results)
_resolve_tsconfig_path :: proc(fixture_path: string, alloc: mem.Allocator) -> (string, bool) {
	if os.is_dir(fixture_path) {
		joined, err := filepath.join({fixture_path, "tsconfig.json"}, alloc)
		if err != nil {
			fail("failed to join tsconfig path under %q: %v", fixture_path, err)
		}
		return joined, true
	}
	return fixture_path, false
}

// Resolve TypeScript lib directory from extra_arg, MIMIR_TS_LIB_DIR, or local references fallback.
@(private = "file", require_results)
_resolve_ts_lib_dir :: proc(extra_arg: string, alloc: mem.Allocator) -> (string, bool) {
	if len(extra_arg) > 0 {
		return extra_arg, false
	}
	env_dir, _ := os.lookup_env("MIMIR_TS_LIB_DIR", alloc)
	if len(env_dir) > 0 {
		return env_dir, true
	}
	delete(env_dir, alloc)
	if os.exists("references/typescript/src/lib/es5.d.ts") {
		return strings.clone("references/typescript/src/lib", alloc), true
	}
	return "", false
}

// Compute total source bytes across all user project files (excluding built-in/external libs).
@(private = "file", require_results)
_program_user_bytes :: proc "contextless" (prog: ^program.Program) -> u64 {
	if prog == nil {
		return 0
	}
	total: u64
	for meta in prog.files {
		if meta.kind == .Lib || meta.is_external_lib {
			continue
		}
		if meta.user_data != nil {
			if meta.user_data_host == .Svelte {
				sfd := (^svelte_check.Svelte_File_Data)(meta.user_data)
				total += u64(len(sfd.raw_text))
				continue
			}
			if meta.user_data_host == .Astro {
				afd := (^astro_check.Astro_File_Data)(meta.user_data)
				total += u64(len(afd.raw_text))
				continue
			}
		}
		if meta.sf != nil {
			total += u64(len(meta.sf.text))
		}
	}
	return total
}

// Compute total arena bytes consumed by a loaded Program (primary + worker parse arenas).
@(private = "file", require_results)
_program_arena_bytes :: proc "contextless" (prog: ^program.Program) -> uint {
	if prog == nil {
		return 0
	}
	total := arena.total_used(&prog.arena)
	for &pa in prog.parse_arenas {
		total += arena.total_used(&pa)
	}
	return total
}

@(private = "file", require_results)
_run_ts_check :: proc(
	case_name: string,
	tc_path: string,
	lib_dir: string,
	rounds: int,
	alloc: mem.Allocator,
) -> Bench_Result {
	cfg := program.Load_Config{
		use_builtin_prelude          = len(lib_dir) == 0,
		lib_dir                      = lib_dir,
		emit_unresolved_module_diags = true,
	}

	if rounds <= 1 {
		t0 := time.tick_now()
		prog, _ := program.program_load_from_tsconfig(tc_path, cfg, alloc)
		if prog == nil {
			fail("check/%s: failed to load tsconfig %q", case_name, tc_path)
		}
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, diag.Bag_Options{unlimited = true}, alloc)
		_, stats := checker.check_program_parallel(prog, &bag, checker.DEFAULT_CHECK_POOL_OPTIONS, alloc)
		dt_ms := time.duration_milliseconds(time.tick_since(t0))

		user_bytes := _program_user_bytes(prog)
		arena_bytes := _program_arena_bytes(prog)
		diag_count := u64(len(prog.diags.items) + len(bag.items))
		mb_s := (f64(user_bytes) / 1e6) / (dt_ms / 1000.0) if dt_ms > 0.0 else 0.0

		res := Bench_Result{
			suite        = "check",
			case_name    = case_name,
			bytes        = user_bytes,
			rounds       = 1,
			median_ms    = dt_ms,
			min_ms       = dt_ms,
			max_ms       = dt_ms,
			mb_s         = mb_s,
			peak_rss_mib = read_peak_rss_mib(alloc),
			arena_mib    = f64(arena_bytes) / (1024.0 * 1024.0),
			diags        = diag_count,
			sink         = u64(stats.files_checked),
		}
		emit_json_result(res, alloc)
		// Cold-CLI fast exit: let OS reclaim process memory instead of manual teardown.
		os.exit(0)
	}

	warmup := warmup_rounds_for(rounds)
	total_runs := warmup + rounds
	durations, _ := make([]f64, rounds, alloc)
	defer delete(durations, alloc)

	user_bytes: u64
	arena_bytes: uint
	diag_count: u64
	sink: u64

	for i in 0 ..< total_runs {
		t0 := time.tick_now()
		prog, _ := program.program_load_from_tsconfig(tc_path, cfg, alloc)
		if prog == nil {
			fail("check/%s: failed to load tsconfig %q", case_name, tc_path)
		}
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, diag.Bag_Options{unlimited = true}, alloc)
		_, stats := checker.check_program_parallel(prog, &bag, checker.DEFAULT_CHECK_POOL_OPTIONS, alloc)
		dt_ms := time.duration_milliseconds(time.tick_since(t0))

		if i >= warmup {
			durations[i - warmup] = dt_ms
		}
		if i == total_runs - 1 {
			user_bytes = _program_user_bytes(prog)
			arena_bytes = _program_arena_bytes(prog)
			diag_count = u64(len(prog.diags.items) + len(bag.items))
			sink = u64(stats.files_checked)
		}
		diag.bag_destroy(&bag)
		program.program_destroy(prog)
	}

	med_ms, min_ms, max_ms, mb_s := summarize_timings(durations, user_bytes)
	return Bench_Result{
		suite     = "check",
		case_name = case_name,
		bytes     = user_bytes,
		rounds    = rounds,
		median_ms = med_ms,
		min_ms    = min_ms,
		max_ms    = max_ms,
		mb_s      = mb_s,
		arena_mib = f64(arena_bytes) / (1024.0 * 1024.0),
		diags     = diag_count,
		sink      = sink,
	}
}

@(private = "file", require_results)
_run_svelte_check :: proc(
	case_name: string,
	tc_path: string,
	lib_dir: string,
	rounds: int,
	alloc: mem.Allocator,
) -> Bench_Result {
	opts := svelte_check.default_svelte_check_options()
	if len(lib_dir) > 0 {
		opts.load.lib_dir = lib_dir
		opts.load.use_builtin_prelude = false
	}

	if rounds <= 1 {
		t0 := time.tick_now()
		chk := svelte_check.check_svelte_tsconfig(tc_path, opts, alloc)
		dt_ms := time.duration_milliseconds(time.tick_since(t0))

		if chk.prog == nil {
			fail("svelte-check/%s: failed to load tsconfig %q", case_name, tc_path)
		}
		user_bytes := _program_user_bytes(chk.prog)
		arena_bytes := _program_arena_bytes(chk.prog)
		diag_count := u64(len(chk.diags.items))
		mb_s := (f64(user_bytes) / 1e6) / (dt_ms / 1000.0) if dt_ms > 0.0 else 0.0

		res := Bench_Result{
			suite        = "svelte-check",
			case_name    = case_name,
			bytes        = user_bytes,
			rounds       = 1,
			median_ms    = dt_ms,
			min_ms       = dt_ms,
			max_ms       = dt_ms,
			mb_s         = mb_s,
			peak_rss_mib = read_peak_rss_mib(alloc),
			arena_mib    = f64(arena_bytes) / (1024.0 * 1024.0),
			diags        = diag_count,
			sink         = u64(chk.stats.files_checked),
		}
		emit_json_result(res, alloc)
		os.exit(0)
	}

	warmup := warmup_rounds_for(rounds)
	total_runs := warmup + rounds
	durations, _ := make([]f64, rounds, alloc)
	defer delete(durations, alloc)

	user_bytes: u64
	arena_bytes: uint
	diag_count: u64
	sink: u64

	for i in 0 ..< total_runs {
		t0 := time.tick_now()
		chk := svelte_check.check_svelte_tsconfig(tc_path, opts, alloc)
		dt_ms := time.duration_milliseconds(time.tick_since(t0))

		if chk.prog == nil {
			fail("svelte-check/%s: failed to load tsconfig %q", case_name, tc_path)
		}
		if i >= warmup {
			durations[i - warmup] = dt_ms
		}
		if i == total_runs - 1 {
			user_bytes = _program_user_bytes(chk.prog)
			arena_bytes = _program_arena_bytes(chk.prog)
			diag_count = u64(len(chk.diags.items))
			sink = u64(chk.stats.files_checked)
		}
		svelte_check.svelte_check_result_destroy(&chk)
	}

	med_ms, min_ms, max_ms, mb_s := summarize_timings(durations, user_bytes)
	return Bench_Result{
		suite     = "svelte-check",
		case_name = case_name,
		bytes     = user_bytes,
		rounds    = rounds,
		median_ms = med_ms,
		min_ms    = min_ms,
		max_ms    = max_ms,
		mb_s      = mb_s,
		arena_mib = f64(arena_bytes) / (1024.0 * 1024.0),
		diags     = diag_count,
		sink      = sink,
	}
}

@(private = "file", require_results)
_run_astro_check :: proc(
	case_name: string,
	tc_path: string,
	lib_dir: string,
	rounds: int,
	alloc: mem.Allocator,
) -> Bench_Result {
	opts := astro_check.default_astro_check_options()
	if len(lib_dir) > 0 {
		opts.load.lib_dir = lib_dir
		opts.load.use_builtin_prelude = false
	}

	if rounds <= 1 {
		t0 := time.tick_now()
		chk := astro_check.check_astro_tsconfig(tc_path, opts, alloc)
		dt_ms := time.duration_milliseconds(time.tick_since(t0))

		if chk.prog == nil {
			fail("astro-check/%s: failed to load tsconfig %q", case_name, tc_path)
		}
		user_bytes := _program_user_bytes(chk.prog)
		arena_bytes := _program_arena_bytes(chk.prog)
		diag_count := u64(len(chk.diags.items))
		mb_s := (f64(user_bytes) / 1e6) / (dt_ms / 1000.0) if dt_ms > 0.0 else 0.0

		res := Bench_Result{
			suite        = "astro-check",
			case_name    = case_name,
			bytes        = user_bytes,
			rounds       = 1,
			median_ms    = dt_ms,
			min_ms       = dt_ms,
			max_ms       = dt_ms,
			mb_s         = mb_s,
			peak_rss_mib = read_peak_rss_mib(alloc),
			arena_mib    = f64(arena_bytes) / (1024.0 * 1024.0),
			diags        = diag_count,
			sink         = u64(chk.stats.files_checked),
		}
		emit_json_result(res, alloc)
		os.exit(0)
	}

	warmup := warmup_rounds_for(rounds)
	total_runs := warmup + rounds
	durations, _ := make([]f64, rounds, alloc)
	defer delete(durations, alloc)

	user_bytes: u64
	arena_bytes: uint
	diag_count: u64
	sink: u64

	for i in 0 ..< total_runs {
		t0 := time.tick_now()
		chk := astro_check.check_astro_tsconfig(tc_path, opts, alloc)
		dt_ms := time.duration_milliseconds(time.tick_since(t0))

		if chk.prog == nil {
			fail("astro-check/%s: failed to load tsconfig %q", case_name, tc_path)
		}
		if i >= warmup {
			durations[i - warmup] = dt_ms
		}
		if i == total_runs - 1 {
			user_bytes = _program_user_bytes(chk.prog)
			arena_bytes = _program_arena_bytes(chk.prog)
			diag_count = u64(len(chk.diags.items))
			sink = u64(chk.stats.files_checked)
		}
		astro_check.astro_check_result_destroy(&chk)
	}

	med_ms, min_ms, max_ms, mb_s := summarize_timings(durations, user_bytes)
	return Bench_Result{
		suite     = "astro-check",
		case_name = case_name,
		bytes     = user_bytes,
		rounds    = rounds,
		median_ms = med_ms,
		min_ms    = min_ms,
		max_ms    = max_ms,
		mb_s      = mb_s,
		arena_mib = f64(arena_bytes) / (1024.0 * 1024.0),
		diags     = diag_count,
		sink      = sink,
	}
}

@(require_results)
run_suite_check :: proc(
	suite: string,
	case_name: string,
	fixture_path: string,
	rounds: int,
	extra_arg: string,
	alloc: mem.Allocator,
) -> Bench_Result {
	tc_path, own_tc := _resolve_tsconfig_path(fixture_path, alloc)
	defer if own_tc {
		delete(tc_path, alloc)
	}

	lib_dir, own_lib := _resolve_ts_lib_dir(extra_arg, alloc)
	defer if own_lib {
		delete(lib_dir, alloc)
	}

	res: Bench_Result
	switch suite {
	case "check":
		res = _run_ts_check(case_name, tc_path, lib_dir, rounds, alloc)
	case "svelte-check":
		res = _run_svelte_check(case_name, tc_path, lib_dir, rounds, alloc)
	case "astro-check":
		res = _run_astro_check(case_name, tc_path, lib_dir, rounds, alloc)
	case:
		fail("unknown check suite %q", suite)
	}
	return res
}
