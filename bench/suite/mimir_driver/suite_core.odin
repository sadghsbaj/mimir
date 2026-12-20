#+vet explicit-allocators
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"
import "mimir:arena"
import "mimir:batch"
import "mimir:diag"
import "mimir:parser"
import "mimir:semantic"
import "mimir:source"
import sp "mimir:span"

@(private = "file")
Core_Mode :: enum u8 {
	Parse,
	E2E_Compiler,
	E2E_Linter,
	Batch_E2E,
}

@(private = "file", require_results)
_classify_core_case :: proc(case_name: string) -> (Core_Mode, bool) {
	switch case_name {
	case "parse_js_500k",
	     "parse_minified_js_500k",
	     "parse_ts_500k",
	     "parse_tsx_500k",
	     "parse_jsx_500k",
	     "parse_large_ts_2mb":
		return .Parse, true
	case "e2e_compiler_js_500k",
	     "e2e_compiler_minified_js_500k",
	     "e2e_compiler_ts_500k",
	     "e2e_compiler_tsx_500k",
	     "e2e_compiler_jsx_500k",
	     "e2e_compiler_large_ts_2mb":
		return .E2E_Compiler, true
	case "e2e_linter_js_500k",
	     "e2e_linter_ts_500k",
	     "e2e_linter_tsx_500k",
	     "e2e_linter_large_ts_2mb":
		return .E2E_Linter, true
	case "batch_e2e_1000":
		return .Batch_E2E, true
	}

	if strings.has_prefix(case_name, "batch_") {
		return .Batch_E2E, true
	}
	if strings.has_prefix(case_name, "e2e_linter_") {
		return .E2E_Linter, true
	}
	if strings.has_prefix(case_name, "e2e_compiler_") {
		return .E2E_Compiler, true
	}
	if strings.has_prefix(case_name, "parse_") {
		return .Parse, true
	}
	return .Parse, false
}

@(private = "file", require_results)
_resolve_core_descriptor :: proc(
	case_name: string,
	fixture_path: string,
) -> source.Source_Descriptor {
	if desc, ok := source.descriptor_from_path(fixture_path); ok {
		return desc
	}
	if strings.contains(case_name, "_tsx_") || strings.has_suffix(case_name, "_tsx") {
		return source.descriptor_tsx(.Unambiguous)
	}
	if strings.contains(case_name, "_jsx_") || strings.has_suffix(case_name, "_jsx") {
		return source.descriptor_jsx(.Unambiguous)
	}
	if strings.contains(case_name, "_ts_") || strings.has_suffix(case_name, "_ts") {
		return source.descriptor_ts(.Unambiguous)
	}
	return source.descriptor_js(.Unambiguous)
}

@(private = "file")
_collect_batch_files :: proc(
	dir: string,
	out: ^[dynamic]batch.File_Input,
	owned_paths: ^[dynamic]string,
	owned_texts: ^[dynamic]string,
	alloc: mem.Allocator,
) {
	entries, err := os.read_all_directory_by_path(dir, alloc)
	if err != nil {
		fail("failed to read batch directory %q: %v", dir, err)
	}
	defer os.file_info_slice_delete(entries, alloc)

	slice.sort_by(entries, proc(a, b: os.File_Info) -> bool {
		return a.name < b.name
	})

	for entry in entries {
		if entry.type == .Directory {
			_collect_batch_files(entry.fullpath, out, owned_paths, owned_texts, alloc)
			continue
		}
		if entry.type != .Regular {
			continue
		}
		desc, ok := source.descriptor_from_path(entry.fullpath)
		if !ok {
			continue
		}
		// Only include JS/TS/JSX/TSX source files.
		if desc.host != .None && desc.host != .JSX {
			continue
		}

		raw, rerr := os.read_entire_file(entry.fullpath, alloc)
		if rerr != nil {
			fail("failed to read batch file %q: %v", entry.fullpath, rerr)
		}
		path_copy := strings.clone(entry.fullpath, alloc)
		text := string(raw)
		_, _ = append(owned_paths, path_copy)
		_, _ = append(owned_texts, text)
		_, _ = append(
			out,
			batch.File_Input{
				path      = path_copy,
				text      = text,
				desc      = desc,
				source_id = sp.Source_Id(len(out^)),
			},
		)
	}
}

@(private = "file", require_results)
_run_core_batch :: proc(
	case_name: string,
	fixture_dir: string,
	rounds: int,
	extra_arg: string,
	alloc: mem.Allocator,
) -> Bench_Result {
	inputs, _ := make([dynamic]batch.File_Input, 0, 1024, alloc)
	owned_paths, _ := make([dynamic]string, 0, 1024, alloc)
	owned_texts, _ := make([dynamic]string, 0, 1024, alloc)
	defer {
		for p in owned_paths {
			delete(p, alloc)
		}
		for t in owned_texts {
			delete(t, alloc)
		}
		delete(owned_paths)
		delete(owned_texts)
		delete(inputs)
	}

	_collect_batch_files(fixture_dir, &inputs, &owned_paths, &owned_texts, alloc)
	if len(inputs) == 0 {
		fail("no JS/TS source files found in batch fixture directory %q", fixture_dir)
	}

	total_bytes: u64
	for inp in inputs {
		total_bytes += u64(len(inp.text))
	}

	workers := 0
	if len(extra_arg) > 0 {
		parsed, ok := parse_positive_int(extra_arg)
		if !ok {
			fail("invalid worker count extra_arg %q for %s", extra_arg, case_name)
		}
		workers = parsed
	}

	opts := batch.Batch_Options{
		num_workers  = workers,
		run_semantic = true,
	}

	warmup := warmup_rounds_for(rounds)
	total_runs := warmup + rounds
	durations, _ := make([]f64, rounds, alloc)
	defer delete(durations, alloc)

	sink: u64
	diags: u64
	anti_dce: u64

	for i in 0 ..< total_runs {
		t0 := time.tick_now()
		res := batch.run(inputs[:], opts, nil, nil, alloc)
		dt_ms := time.duration_milliseconds(time.tick_since(t0))

		if i >= warmup {
			durations[i - warmup] = dt_ms
		}
		anti_dce ~= res.stats.total_symbols ~ res.stats.total_scopes
		if i == total_runs - 1 {
			sink = res.stats.total_symbols + res.stats.total_scopes
			diags = res.stats.error_files
		}
		batch.result_destroy(&res)
	}

	if anti_dce == max(u64) {
		fmt.eprintln(anti_dce)
	}

	med_ms, min_ms, max_ms, mb_s := summarize_timings(durations, total_bytes)
	return Bench_Result{
		suite     = "core",
		case_name = case_name,
		bytes     = total_bytes,
		rounds    = rounds,
		median_ms = med_ms,
		min_ms    = min_ms,
		max_ms    = max_ms,
		mb_s      = mb_s,
		arena_mib = 0.0,
		diags     = diags,
		sink      = sink,
	}
}

@(require_results)
run_suite_core :: proc(
	case_name: string,
	fixture_path: string,
	rounds: int,
	extra_arg: string,
	alloc: mem.Allocator,
) -> Bench_Result {
	mode, ok := _classify_core_case(case_name)
	if !ok {
		fail("unknown core benchmark case %q", case_name)
	}

	if mode == .Batch_E2E {
		return _run_core_batch(case_name, fixture_path, rounds, extra_arg, alloc)
	}

	text := read_fixture_string(fixture_path, alloc)
	defer delete(text, alloc)

	desc := _resolve_core_descriptor(case_name, fixture_path)
	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, fixture_path, text, desc)
	if sf_err != nil {
		fail("source.from_string failed for %q: %v", fixture_path, sf_err)
	}
	defer source.destroy(&sf)

	reserve_sz := uint(256 * mem.Megabyte) if mode == .E2E_Linter else uint(128 * mem.Megabyte)
	commit_sz := uint(16 * mem.Megabyte) if mode == .E2E_Linter else uint(8 * mem.Megabyte)

	ar: arena.Arena
	if err := arena.init(
		&ar,
		arena.Arena_Options{
			mode         = .Static_VM,
			reserve_size = reserve_sz,
			commit_size  = commit_sz,
		},
	); err != nil {
		fail("arena.init failed for core/%s: %v", case_name, err)
	}
	defer arena.destroy(&ar)

	sem_opts := semantic.Semantic_Options{}
	if mode == .E2E_Linter {
		sem_opts = semantic.Semantic_Options{
			build_nodes = true,
			build_cfg   = true,
		}
	}

	warmup := warmup_rounds_for(rounds)
	total_runs := warmup + rounds
	durations, _ := make([]f64, rounds, alloc)
	defer delete(durations, alloc)

	sink: u64
	diags: u64
	arena_used: uint
	anti_dce: u64

	for i in 0 ..< total_runs {
		arena.reset(&ar)
		t0 := time.tick_now()

		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, arena.allocator(&ar))
		pres := parser.parse(&ar, &sf, &bag)

		cur_sink: u64
		if mode == .Parse {
			if pres.program != nil {
				cur_sink = u64(len(pres.program.body))
			}
		} else {
			sres := semantic.analyze(&ar, pres.program, &bag, sem_opts)
			body_len := len(pres.program.body) if pres.program != nil else 0
			cur_sink = u64(
				body_len +
				len(sres.semantic.scoping.symbols) +
				len(sres.semantic.scoping.scopes),
			)
		}

		dt_ms := time.duration_milliseconds(time.tick_since(t0))

		if i >= warmup {
			durations[i - warmup] = dt_ms
		}
		anti_dce ~= cur_sink
		if i == total_runs - 1 {
			sink = cur_sink
			diags = u64(len(bag.items))
			arena_used = arena.total_used(&ar)
		}
	}

	if anti_dce == max(u64) {
		fmt.eprintln(anti_dce)
	}

	total_bytes := u64(len(text))
	med_ms, min_ms, max_ms, mb_s := summarize_timings(durations, total_bytes)
	return Bench_Result{
		suite     = "core",
		case_name = case_name,
		bytes     = total_bytes,
		rounds    = rounds,
		median_ms = med_ms,
		min_ms    = min_ms,
		max_ms    = max_ms,
		mb_s      = mb_s,
		arena_mib = f64(arena_used) / (1024.0 * 1024.0),
		diags     = diags,
		sink      = sink,
	}
}
