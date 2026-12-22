#+vet explicit-allocators
package fuzz

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:time"
import "mimir:diag"
import config "../../config"

DEFAULT_FUZZ_BATCH_SIZE :: 32

@(private = "file")
_Effective_Fuzz_Opts :: struct {
	project_root:  string,
	cache_dir:     string,
	tsconfig_path: string,
	lib_dir:       string,
	node_binary:   string,
	patterns:      []string,
	allow_throws:  string,
	time_ms:       int,
	runs:          int,
	timeout_ms:    int,
	seed:          u64,
	stub_assets:   bool,
	no_shrink:     bool,
	regression:    bool,
	repro_path:    string,
	loader:        config.Test_Fuzz_Loader,
}

@(private = "file", require_results)
_resolve_effective_opts :: proc(opts: Fuzz_Options, allocator: mem.Allocator) -> (_Effective_Fuzz_Opts, bool) {
	base_cfg := opts.cfg if opts.has_cfg else config.default_test_fuzz_config()
	if len(base_cfg.patterns) == 0 {
		base_cfg.patterns = config.DEFAULT_TEST_FUZZ_PATTERNS[:]
	}
	if base_cfg.default_time_ms <= 0 {
		base_cfg.default_time_ms = config.DEFAULT_TEST_FUZZ_TIME_MS
	}
	if base_cfg.timeout_ms <= 0 {
		base_cfg.timeout_ms = config.DEFAULT_TEST_FUZZ_TIMEOUT_MS
	}

	eff := _Effective_Fuzz_Opts{
		tsconfig_path = opts.tsconfig_path,
		lib_dir       = opts.lib_dir,
		node_binary   = opts.node_binary if len(opts.node_binary) > 0 else "node",
		patterns      = base_cfg.patterns,
		allow_throws  = opts.allow_throws if (opts.has_allow_throws || len(opts.allow_throws) > 0) else base_cfg.allow_throws,
		time_ms       = opts.time_ms if (opts.has_time_ms || opts.time_ms > 0) else base_cfg.default_time_ms,
		runs          = opts.runs if (opts.has_runs || opts.runs > 0) else base_cfg.default_runs,
		timeout_ms    = opts.timeout_ms if (opts.has_timeout_ms || opts.timeout_ms > 0) else base_cfg.timeout_ms,
		seed          = opts.seed if opts.has_seed else default_random_seed(),
		stub_assets   = opts.stub_assets if opts.has_stub_assets else base_cfg.stub_assets,
		no_shrink     = opts.no_shrink,
		regression    = opts.regression,
		repro_path    = opts.repro_path,
		loader        = opts.loader if opts.has_loader else base_cfg.loader,
	}

	if eff.time_ms < config.MIN_TEST_FUZZ_TIME_MS {
		eff.time_ms = config.MIN_TEST_FUZZ_TIME_MS
	}
	if eff.timeout_ms < config.MIN_TEST_FUZZ_TIMEOUT_MS {
		eff.timeout_ms = config.MIN_TEST_FUZZ_TIMEOUT_MS
	}

	if len(opts.project_root) > 0 {
		abs_r, err := os.get_absolute_path(opts.project_root, allocator)
		if err != nil {
			return {}, false
		}
		eff.project_root = abs_r
	} else {
		cwd, err := os.get_working_directory(allocator)
		if err != nil {
			return {}, false
		}
		eff.project_root = cwd
	}

	if len(opts.cache_dir) > 0 {
		abs_c, err := os.get_absolute_path(opts.cache_dir, allocator)
		if err != nil {
			delete(eff.project_root, allocator)
			return {}, false
		}
		eff.cache_dir = abs_c
	} else {
		cdir, jerr := os.join_path({eff.project_root, ".mimir", "cache", "fuzz"}, allocator)
		if jerr != .None {
			delete(eff.project_root, allocator)
			return {}, false
		}
		eff.cache_dir = cdir
	}

	return eff, true
}

@(private = "file")
_destroy_effective_opts :: proc(eff: ^_Effective_Fuzz_Opts, allocator: mem.Allocator) {
	if len(eff.project_root) > 0 {
		delete(eff.project_root, allocator)
	}
	if len(eff.cache_dir) > 0 {
		delete(eff.cache_dir, allocator)
	}
	eff^ = {}
}

// Public entrypoint: executes coverage-guided fuzzing, `--repro`, or `--regression`.
// Caller MUST release the returned `Fuzz_Report` via `fuzz_report_destroy`.
@(require_results)
run_fuzz :: proc(
	opts: Fuzz_Options,
	allocator: mem.Allocator = context.allocator,
) -> (
	report: Fuzz_Report,
	ok: bool,
) {
	start_tick := time.tick_now()

	report = Fuzz_Report{
		allocator = allocator,
		passed    = true,
	}
	if derr := diag.bag_init(&report.diags, diag.Bag_Options{unlimited = true}, allocator); derr != .None {
		report.passed = false
		return report, false
	}
	report.targets, _ = make([dynamic]Fuzz_Target_Result, 0, 8, allocator)
	report.findings, _ = make([dynamic]Fuzz_Finding, 0, 4, allocator)

	eff, eff_ok := _resolve_effective_opts(opts, allocator)
	if !eff_ok {
		push_fuzz_diag(&report.diags, DIAG_X_FUZZ_IO_ERROR, .Error, "failed to resolve fuzz project root or cache directory")
		report.passed = false
		return report, false
	}
	defer _destroy_effective_opts(&eff, allocator)

	report.seed = eff.seed
	ensure_mimir_gitignore(eff.project_root, eff.cache_dir, allocator)

	// Materialize embedded Node/V8 worker script once for the entire run and always clean it up.
	worker_script_path, ws_ok := write_temp_worker_file(eff.cache_dir, allocator)
	if !ws_ok {
		push_fuzz_diag(&report.diags, DIAG_X_FUZZ_IO_ERROR, .Error, "failed to materialize temporary Node fuzz worker")
		report.passed = false
		return report, false
	}
	defer {
		remove_temp_worker_file(worker_script_path)
		delete(worker_script_path, allocator)
	}

	// Mode 1: Deterministic single-crash `--repro <crash-file>`.
	if len(eff.repro_path) > 0 {
		_run_repro_mode(&report, &eff, worker_script_path, allocator)
		report.elapsed_ms = u64(time.tick_since(start_tick) / time.Millisecond)
		return report, report.passed
	}

	// Discover / parse targets (Mode A `file#export` and/or Mode B `*.fuzz.ts`).
	raw_targets, _ := make([dynamic]Raw_Target, 0, 8, allocator)
	defer {
		for rt in raw_targets {
			delete(rt.file_path, allocator)
			delete(rt.export_name, allocator)
		}
		delete(raw_targets)
	}

	if len(opts.targets) > 0 {
		for raw_arg in opts.targets {
			rt, rtok := parse_target_arg(raw_arg, eff.project_root, allocator)
			if !rtok {
				msg := fmt.aprintf("invalid fuzz target specifier: '%s'", raw_arg, allocator = allocator)
				push_fuzz_diag(&report.diags, DIAG_X_FUZZ_INVALID_TARGET, .Error, msg)
				delete(msg, allocator)
				report.passed = false
				report.elapsed_ms = u64(time.tick_since(start_tick) / time.Millisecond)
				return report, false
			}
			// If argument is a directory, discover matching fuzz files inside it.
			if rt.mode == .Property_File && os.is_directory(rt.file_path) {
				discovered, _ := discover_fuzz_files(rt.file_path, eff.patterns, allocator)
				delete(rt.file_path, allocator)
				delete(rt.export_name, allocator)
				for df in discovered {
					_, _ = append(&raw_targets, Raw_Target{file_path = df, mode = .Property_File})
				}
				delete(discovered)
			} else {
				_, _ = append(&raw_targets, rt)
			}
		}
	} else {
		discovered, _ := discover_fuzz_files(eff.project_root, eff.patterns, allocator)
		for df in discovered {
			_, _ = append(&raw_targets, Raw_Target{file_path = df, mode = .Property_File})
		}
		delete(discovered)
	}

	if len(raw_targets) == 0 {
		push_fuzz_diag(&report.diags, DIAG_X_FUZZ_TARGET_NOT_FOUND, .Error, "no fuzz targets specified or discovered")
		report.passed = false
		report.elapsed_ms = u64(time.tick_since(start_tick) / time.Millisecond)
		return report, false
	}

	// Lower every raw target into concrete Fuzz_Target_Specs.
	all_specs, _ := make([dynamic]Fuzz_Target_Spec, 0, len(raw_targets), allocator)
	defer {
		for &sp in all_specs {
			fuzz_target_spec_destroy(&sp)
		}
		delete(all_specs)
	}

	for rt in raw_targets {
		loaded, lok := load_target_specs(rt, eff.project_root, eff.tsconfig_path, eff.lib_dir, &report.diags, allocator)
		if !lok {
			for &sp in loaded {
				fuzz_target_spec_destroy(&sp)
			}
			delete(loaded)
			report.passed = false
			continue
		}
		for sp in loaded {
			_, _ = append(&all_specs, sp)
		}
		delete(loaded)
	}

	if len(all_specs) == 0 {
		report.passed = false
		report.elapsed_ms = u64(time.tick_since(start_tick) / time.Millisecond)
		return report, false
	}

	// Mode 2: `--regression` replays persisted crash files for all discovered targets.
	if eff.regression {
		for &sp in all_specs {
			_run_regression_for_target(&report, &eff, &sp, worker_script_path, allocator)
		}
		report.elapsed_ms = u64(time.tick_since(start_tick) / time.Millisecond)
		return report, report.passed
	}

	// Mode 3: Coverage-guided fuzzing loop per target.
	for &sp, idx in all_specs {
		target_seed := eff.seed ~ (u64(idx) * 0x9E3779B97F4A7C15)
		_fuzz_single_target(&report, &eff, &sp, worker_script_path, target_seed, allocator)
	}

	report.elapsed_ms = u64(time.tick_since(start_tick) / time.Millisecond)
	return report, report.passed
}

// =============================================================================
// Worker Session Management (Init JSON + Respawn)
// =============================================================================

@(private = "file")
_Worker_Init_Edge :: struct {
	from:   string `json:"from"`,
	spec:   string `json:"spec"`,
	target: string `json:"target"`,
}

@(private = "file")
_Worker_Init_Format :: struct {
	file:   string `json:"file"`,
	format: string `json:"format"`,
}

@(private = "file")
_Worker_Init_Payload :: struct {
	project_root:  string               `json:"projectRoot"`,
	target_path:   string               `json:"targetPath"`,
	export_name:   string               `json:"exportName"`,
	allow_throws:  string               `json:"allowThrows"`,
	stub_assets:   bool                 `json:"stubAssets"`,
	timeout_ms:    int                  `json:"timeoutMs"`,
	resolve_edges: []_Worker_Init_Edge  `json:"resolveEdges"`,
	file_formats:  []_Worker_Init_Format `json:"fileFormats"`,
}

@(private = "file", require_results)
_spawn_and_init_worker :: proc(
	w: ^Worker_Process,
	eff: ^_Effective_Fuzz_Opts,
	spec: ^Fuzz_Target_Spec,
	worker_script_path: string,
	diags: ^diag.Diag_Bag,
	allocator: mem.Allocator,
) -> bool {
	if !worker_spawn(w, eff.node_binary, worker_script_path, allocator) {
		push_fuzz_diag(diags, DIAG_X_FUZZ_NODE_UNSUPPORTED, .Error, "failed to spawn Node.js fuzz worker process")
		return false
	}

	edges, _ := make([]_Worker_Init_Edge, len(spec.resolve_edges), allocator)
	defer delete(edges, allocator)
	for e, i in spec.resolve_edges {
		edges[i] = _Worker_Init_Edge{from = e.from_file, spec = e.specifier, target = e.target_file}
	}

	fmts, _ := make([]_Worker_Init_Format, len(spec.file_formats), allocator)
	defer delete(fmts, allocator)
	for ff, i in spec.file_formats {
		fmts[i] = _Worker_Init_Format{file = ff.file_path, format = ff.format}
	}

	allow_str := spec.allow_throws_override if len(spec.allow_throws_override) > 0 else eff.allow_throws
	init_obj := _Worker_Init_Payload{
		project_root  = eff.project_root,
		target_path   = spec.file_path,
		export_name   = spec.export_name,
		allow_throws  = allow_str,
		stub_assets   = eff.stub_assets,
		timeout_ms    = eff.timeout_ms,
		resolve_edges = edges,
		file_formats  = fmts,
	}

	payload, merr := json.marshal(init_obj, {}, allocator)
	if merr != nil {
		worker_destroy(w)
		push_fuzz_diag(diags, DIAG_X_FUZZ_WORKER_ERROR, .Error, "failed to marshal worker init config")
		return false
	}
	defer delete(payload, allocator)

	init_timeout := max(eff.timeout_ms * 10, 5000)
	if send_st := worker_send_frame(w, .Init, payload, init_timeout); send_st != .Ok {
		worker_destroy(w)
		push_fuzz_diag(diags, DIAG_X_FUZZ_WORKER_ERROR, .Error, "failed to send init frame to Node fuzz worker")
		return false
	}

	mtype, reply_raw, recv_st := worker_recv_frame(w, init_timeout, allocator)
	if recv_st != .Ok {
		err_tail := string(w.stderr_tail[:])
		msg := fmt.aprintf("Node fuzz worker failed during startup (%v): %s", recv_st, strings.trim_space(err_tail), allocator = allocator)
		worker_destroy(w)
		push_fuzz_diag(diags, DIAG_X_FUZZ_NODE_UNSUPPORTED, .Error, msg)
		delete(msg, allocator)
		return false
	}
	defer if len(reply_raw) > 0 {
		delete(reply_raw, allocator)
	}

	if mtype == .Init_Err {
		err_msg := string(reply_raw)
		parsed, perr := json.parse(reply_raw, allocator = allocator)
		if perr == .None {
			defer json.destroy_value(parsed, allocator)
			if obj, is_o := parsed.(json.Object); is_o {
				if mv, ok := obj["message"]; ok {
					if ms, is_s := mv.(json.String); is_s {
						err_msg = string(ms)
					}
				}
			}
		}
		worker_destroy(w)
		push_fuzz_diag(diags, DIAG_X_FUZZ_WORKER_ERROR, .Error, err_msg)
		return false
	}

	if mtype != .Init_Ok {
		worker_destroy(w)
		push_fuzz_diag(diags, DIAG_X_FUZZ_WORKER_ERROR, .Error, "unexpected IPC response during worker init")
		return false
	}

	// Hydrate dynamic Mode B descriptor params if needed.
	if spec.needs_runtime_schema && len(reply_raw) > 0 {
		parsed, perr := json.parse(reply_raw, allocator = allocator)
		if perr == .None {
			defer json.destroy_value(parsed, allocator)
			if obj, is_o := parsed.(json.Object); is_o {
				if dp, has_dp := obj["dynamicParams"]; has_dp {
					if schemas, sok := parse_json_param_schemas(&spec.arena, dp); sok {
						spec.params = schemas
						spec.needs_runtime_schema = false
					}
				}
			}
		}
	}

	return true
}

// =============================================================================
// Shrinker Live-Worker Context
// =============================================================================

@(private = "file")
_Live_Shrink_Ctx :: struct {
	w:                  ^Worker_Process,
	eff:                ^_Effective_Fuzz_Opts,
	spec:               ^Fuzz_Target_Spec,
	worker_script_path: string,
	target_oracle:      Fuzz_Oracle_Kind,
	last_reply:         Worker_Batch_Reply,
	has_last_reply:     bool,
	allocator:          mem.Allocator,
}

@(private = "file")
_live_shrink_eval :: proc(user_data: rawptr, batch_wires: [][]u8) -> (hit_index: int, matched: bool) {
	ctx := (^_Live_Shrink_Ctx)(user_data)
	if ctx == nil || len(batch_wires) == 0 {
		return -1, false
	}

	if !ctx.w.alive {
		if !_spawn_and_init_worker(ctx.w, ctx.eff, ctx.spec, ctx.worker_script_path, nil, ctx.allocator) {
			return -1, false
		}
	}

	timeout := ctx.eff.timeout_ms
	if ctx.target_oracle != .Hang_Timeout {
		timeout = max(ctx.eff.timeout_ms * 2, ctx.eff.timeout_ms + len(batch_wires) * 10)
	}

	reply, st := worker_run_batch(ctx.w, batch_wires, false, timeout, ctx.allocator)

	if st == .Timeout {
		worker_kill_and_reap(ctx.w)
		if ctx.target_oracle == .Hang_Timeout {
			return 0, true
		}
		return -1, false
	}

	if st != .Ok {
		worker_kill_and_reap(ctx.w)
		if ctx.target_oracle == .Worker_Crash {
			return 0, true
		}
		return -1, false
	}

	if reply.crashed {
		if reply.oracle == .Prototype_Pollution {
			// Immediately recycle worker so polluted intrinsics never taint subsequent shrink steps.
			worker_kill_and_reap(ctx.w)
		}
		if reply.oracle == ctx.target_oracle {
			if ctx.has_last_reply {
				worker_batch_reply_destroy(&ctx.last_reply, ctx.allocator)
			}
			ctx.last_reply = reply
			ctx.has_last_reply = true
			return int(reply.executed_count), true
		}
		worker_batch_reply_destroy(&reply, ctx.allocator)
		return -1, false
	}

	worker_batch_reply_destroy(&reply, ctx.allocator)
	return -1, false
}

// =============================================================================
// Coverage-Guided Single-Target Fuzz Loop
// =============================================================================

@(private = "file")
_fuzz_single_target :: proc(
	report: ^Fuzz_Report,
	eff: ^_Effective_Fuzz_Opts,
	spec: ^Fuzz_Target_Spec,
	worker_script_path: string,
	seed: u64,
	allocator: mem.Allocator,
) {
	t_start := time.tick_now()
	rng := rng_seed(seed)

	eff_time_ms := spec.time_ms_override if spec.time_ms_override > 0 else eff.time_ms
	eff_runs := spec.runs_override if spec.runs_override > 0 else eff.runs
	deadline := time.tick_add(t_start, time.Duration(eff_time_ms) * time.Millisecond)

	target_key := target_cache_key(spec.target_id, allocator)
	defer delete(target_key, allocator)

	corpus: Corpus
	if corpus_init(&corpus, allocator) != .None {
		report.passed = false
		return
	}
	defer corpus_destroy(&corpus)

	w: Worker_Process
	if !_spawn_and_init_worker(&w, eff, spec, worker_script_path, &report.diags, allocator) {
		report.passed = false
		_append_target_result(report, spec, seed, 0, t_start, 0, 0, -1, false, allocator)
		return
	}
	defer worker_destroy(&w)

	// Load persisted corpus + synthesize deterministic high-signal seed bank (ReDoS pumps, proto keys, dict, boundaries).
	persisted := load_persisted_corpus(eff.cache_dir, target_key, allocator)
	defer {
		for s in persisted {
			delete(s, allocator)
		}
		delete(persisted)
	}
	init_seeds := build_initial_seeds(&rng, spec.params, &spec.dict, allocator)
	defer {
		for s in init_seeds {
			delete(s, allocator)
		}
		delete(init_seeds)
	}

	seed_queue, _ := make([dynamic][]u8, 0, len(persisted) + len(init_seeds), allocator)
	defer delete(seed_queue)
	for s in persisted {
		_, _ = append(&seed_queue, s)
	}
	for s in init_seeds {
		_, _ = append(&seed_queue, s)
	}

	total_runs: u64 = 0
	found_failure := false
	finding_index := -1
	seed_cursor := 0

	batch_wires, _ := make([dynamic][]u8, 0, DEFAULT_FUZZ_BATCH_SIZE, allocator)
	defer delete(batch_wires)
	owned_batch_wires, _ := make([dynamic][]u8, 0, DEFAULT_FUZZ_BATCH_SIZE, allocator)
	defer delete(owned_batch_wires)

	for !found_failure {
		if eff_runs > 0 && int(total_runs) >= eff_runs {
			break
		}
		if time.tick_diff(time.tick_now(), deadline) <= 0 && total_runs > 0 {
			break
		}

		clear(&batch_wires)
		for ow in owned_batch_wires {
			delete(ow, allocator)
		}
		clear(&owned_batch_wires)

		rem_runs := DEFAULT_FUZZ_BATCH_SIZE
		if eff_runs > 0 {
			rem_runs = min(rem_runs, eff_runs - int(total_runs))
		}
		if rem_runs <= 0 {
			break
		}

		// Phase 1: Drain deterministic seed bank in smaller batches (ReDoS pumps & boundaries first).
		if seed_cursor < len(seed_queue) {
			take := min(min(rem_runs, 8), len(seed_queue) - seed_cursor)
			for i in 0 ..< take {
				_, _ = append(&batch_wires, seed_queue[seed_cursor + i])
			}
			seed_cursor += take
		} else {
			// Phase 2: Coverage-guided Entropic mutation + crossover + fresh generation.
			for _ in 0 ..< rem_runs {
				args: []Wire_Value
				if len(corpus.entries) > 0 && rng_chance(&rng, 9, 10) {
					p1_idx, _ := corpus_pick_entropic(&corpus, &rng)
					p1_args, p1_ok := wire_decode_args(corpus.entries[p1_idx].wire, allocator)
					if p1_ok {
						if len(corpus.entries) >= 2 && rng_chance(&rng, 1, 5) {
							p2_idx, _ := corpus_pick_entropic(&corpus, &rng)
							if p2_args, p2_ok := wire_decode_args(corpus.entries[p2_idx].wire, allocator); p2_ok {
								crossed := crossover_args(&rng, p1_args, p2_args, spec.params, allocator)
								args = mutate_args(&rng, crossed, spec.params, &spec.dict, allocator)
								wire_destroy_args(crossed, allocator)
								wire_destroy_args(p2_args, allocator)
							} else {
								args = mutate_args(&rng, p1_args, spec.params, &spec.dict, allocator)
							}
						} else {
							args = mutate_args(&rng, p1_args, spec.params, &spec.dict, allocator)
						}
						wire_destroy_args(p1_args, allocator)
					} else {
						args = gen_args(&rng, spec.params, &spec.dict, allocator)
					}
				} else {
					args = gen_args(&rng, spec.params, &spec.dict, allocator)
				}

				wbuf, _ := make([dynamic]u8, 0, 64, allocator)
				_ = wire_encode_args(args, &wbuf)
				wire_destroy_args(args, allocator)
				_, _ = append(&owned_batch_wires, wbuf[:])
				_, _ = append(&batch_wires, wbuf[:])
			}
		}

		if len(batch_wires) == 0 {
			break
		}

		if !w.alive {
			if !_spawn_and_init_worker(&w, eff, spec, worker_script_path, &report.diags, allocator) {
				report.passed = false
				break
			}
		}

		batch_timeout := eff.timeout_ms + min(len(batch_wires) * 5, 250)
		reply, st := worker_run_batch(&w, batch_wires[:], true, batch_timeout, allocator)

		// Case A: Hang / ReDoS timeout detected by OS-level poll() watchdog!
		if st == .Timeout {
			worker_kill_and_reap(&w)
			hang_idx := _bisect_hanging_batch(&w, eff, spec, worker_script_path, batch_wires[:], allocator)
			total_runs += u64(hang_idx + 1)
			hang_wire := batch_wires[hang_idx]

			empty_reply := Worker_Batch_Reply{
				crashed       = true,
				oracle        = .Hang_Timeout,
				error_name    = "TimeoutError",
				error_message = "Execution exceeded fuzz hang watchdog timeout",
			}
			finding_index = _finalize_finding(
				report,
				&w,
				eff,
				spec,
				target_key,
				worker_script_path,
				hang_wire,
				.Hang_Timeout,
				&empty_reply,
				seed,
				total_runs,
				allocator,
			)
			found_failure = true
			break
		}

		// Case B: Worker process crashed unexpectedly (OOM, native abort, process.exit).
		if st != .Ok {
			worker_kill_and_reap(&w)
			total_runs += u64(len(batch_wires))
			crash_reply := Worker_Batch_Reply{
				crashed       = true,
				oracle        = .Worker_Crash,
				error_name    = "WorkerCrashError",
				error_message = "Node worker terminated unexpectedly during batch execution",
			}
			finding_index = _finalize_finding(
				report,
				&w,
				eff,
				spec,
				target_key,
				worker_script_path,
				batch_wires[0],
				.Worker_Crash,
				&crash_reply,
				seed,
				total_runs,
				allocator,
			)
			found_failure = true
			break
		}

		// Case C: Built-in oracle triggered (Threw_Error, Async_Rejection, or Prototype_Pollution).
		if reply.crashed {
			crash_idx := min(int(reply.executed_count), len(batch_wires) - 1)
			total_runs += u64(crash_idx + 1)
			crash_wire := batch_wires[crash_idx]
			if reply.oracle == .Prototype_Pollution {
				worker_kill_and_reap(&w)
			}
			finding_index = _finalize_finding(
				report,
				&w,
				eff,
				spec,
				target_key,
				worker_script_path,
				crash_wire,
				reply.oracle,
				&reply,
				seed,
				total_runs,
				allocator,
			)
			worker_batch_reply_destroy(&reply, allocator)
			found_failure = true
			break
		}

		// Case D: Batch succeeded cleanly — process coverage guidance!
		total_runs += u64(len(batch_wires))
		if corpus_has_novel_coverage(&corpus, reply.edges) {
			if len(batch_wires) == 1 {
				_ = corpus_record_coverage(&corpus, reply.edges)
				if corpus_add_seed(&corpus, batch_wires[0], reply.edges, total_runs) {
					persist_corpus_seed(eff.cache_dir, target_key, batch_wires[0], allocator)
				}
			} else {
				// Isolate the exact input(s) in the batch that discovered new edges!
				_isolate_and_record_novel_seeds(
					&w,
					&corpus,
					eff,
					target_key,
					batch_wires[:],
					reply.edges,
					total_runs,
					allocator,
				)
			}
		} else if len(corpus.entries) == 0 && len(batch_wires) > 0 {
			// Seed initial corpus entry so mutation has a starting base even on trivial targets.
			_ = corpus_add_seed(&corpus, batch_wires[0], reply.edges, total_runs)
		}

		worker_batch_reply_destroy(&reply, allocator)
	}

	for ow in owned_batch_wires {
		delete(ow, allocator)
	}

	passed := !found_failure
	if !passed {
		report.passed = false
	}
	report.total_runs += total_runs
	report.total_edges += corpus.total_edges
	_append_target_result(
		report,
		spec,
		seed,
		total_runs,
		t_start,
		corpus.total_edges,
		u32(len(corpus.entries)),
		finding_index,
		passed,
		allocator,
	)
}

// Binary-search a timed-out batch in O(log B) using fresh respawned workers to pinpoint the exact hanging input.
@(private = "file", require_results)
_bisect_hanging_batch :: proc(
	w: ^Worker_Process,
	eff: ^_Effective_Fuzz_Opts,
	spec: ^Fuzz_Target_Spec,
	worker_script_path: string,
	batch_wires: [][]u8,
	allocator: mem.Allocator,
) -> int {
	lo := 0
	hi := len(batch_wires) - 1
	for lo < hi {
		mid := lo + (hi - lo) / 2
		if !w.alive {
			if !_spawn_and_init_worker(w, eff, spec, worker_script_path, nil, allocator) {
				return lo
			}
		}
		left_slice := batch_wires[lo:mid + 1]
		timeout := eff.timeout_ms + min(len(left_slice) * 5, 100)
		reply, st := worker_run_batch(w, left_slice, false, timeout, allocator)
		if st == .Timeout {
			worker_kill_and_reap(w)
			hi = mid
		} else {
			worker_batch_reply_destroy(&reply, allocator)
			if st != .Ok {
				worker_kill_and_reap(w)
			}
			lo = mid + 1
		}
	}
	return lo
}

// Isolate the exact input in a batch that triggered brand-new edge coverage so corpus seeds stay surgical.
@(private = "file")
_isolate_and_record_novel_seeds :: proc(
	w: ^Worker_Process,
	corpus: ^Corpus,
	eff: ^_Effective_Fuzz_Opts,
	target_key: string,
	batch_wires: [][]u8,
	batch_edges: []Edge_Hit,
	run_index: u64,
	allocator: mem.Allocator,
) {
	// Binary search for the first element whose prefix introduces novel coverage.
	lo := 0
	hi := len(batch_wires) - 1
	for lo < hi {
		mid := lo + (hi - lo) / 2
		if !w.alive {
			break
		}
		reply, st := worker_run_batch(w, batch_wires[lo:mid + 1], true, eff.timeout_ms + 250, allocator)
		if st != .Ok || reply.crashed {
			worker_batch_reply_destroy(&reply, allocator)
			break
		}
		has_new := corpus_has_novel_coverage(corpus, reply.edges)
		worker_batch_reply_destroy(&reply, allocator)
		if has_new {
			hi = mid
		} else {
			lo = mid + 1
		}
	}

	// Measure the isolated single seed's exact edges and record it into corpus + disk cache.
	if w.alive {
		single := [1][]u8{batch_wires[lo]}
		reply, st := worker_run_batch(w, single[:], true, eff.timeout_ms + 150, allocator)
		if st == .Ok && !reply.crashed {
			_ = corpus_record_coverage(corpus, reply.edges)
			if corpus_add_seed(corpus, batch_wires[lo], reply.edges, run_index) {
				persist_corpus_seed(eff.cache_dir, target_key, batch_wires[lo], allocator)
			}
		}
		worker_batch_reply_destroy(&reply, allocator)
	}
	// Ensure all batch edges are also marked covered in the global bitmap so we don't re-bisect them.
	_ = corpus_record_coverage(corpus, batch_edges)
}

// Shrink a discovered failing input, persist the crash JSON artifact, and record the finding on `report`.
@(private = "file", require_results)
_finalize_finding :: proc(
	report: ^Fuzz_Report,
	w: ^Worker_Process,
	eff: ^_Effective_Fuzz_Opts,
	spec: ^Fuzz_Target_Spec,
	target_key: string,
	worker_script_path: string,
	failing_wire: []u8,
	oracle: Fuzz_Oracle_Kind,
	initial_reply: ^Worker_Batch_Reply,
	seed: u64,
	run_index: u64,
	allocator: mem.Allocator,
) -> int {
	orig_args, dec_ok := wire_decode_args(failing_wire, allocator)
	defer if dec_ok {
		wire_destroy_args(orig_args, allocator)
	}

	orig_js := wire_format_args_js(orig_args, allocator) if dec_ok else strings.clone("(<raw>)", allocator)

	final_wire: []u8
	final_js: string
	shrink_steps: u32 = 0

	final_err_name := initial_reply.error_name
	final_err_msg := initial_reply.error_message
	final_stack := initial_reply.stack
	final_pol_target := initial_reply.polluted_target
	final_pol_key := initial_reply.polluted_key

	shrink_ctx := _Live_Shrink_Ctx{
		w                  = w,
		eff                = eff,
		spec               = spec,
		worker_script_path = worker_script_path,
		target_oracle      = oracle,
		allocator          = allocator,
	}
	defer if shrink_ctx.has_last_reply {
		worker_batch_reply_destroy(&shrink_ctx.last_reply, allocator)
	}

	if dec_ok && !eff.no_shrink && oracle != .Worker_Crash {
		sh := shrink_args_with_oracle(orig_args, spec.params, oracle, _live_shrink_eval, &shrink_ctx, allocator)
		final_js = wire_format_args_js(sh.args, allocator)
		final_wire = sh.wire
		shrink_steps = sh.steps
		wire_destroy_args(sh.args, allocator)

		if shrink_ctx.has_last_reply {
			final_err_name = shrink_ctx.last_reply.error_name
			final_err_msg = shrink_ctx.last_reply.error_message
			final_stack = shrink_ctx.last_reply.stack
			final_pol_target = shrink_ctx.last_reply.polluted_target
			final_pol_key = shrink_ctx.last_reply.polluted_key
		}
	} else {
		final_js, _ = strings.clone(orig_js, allocator)
		final_wire, _ = make([]u8, len(failing_wire), allocator)
		copy(final_wire, failing_wire)
	}

	dcode := oracle_to_diag_code(oracle)
	finding := Fuzz_Finding{
		target_id        = strings.clone(spec.target_id, allocator) or_else "",
		file_path        = strings.clone(spec.file_path, allocator) or_else "",
		export_name      = strings.clone(spec.export_name, allocator) or_else "",
		oracle           = oracle,
		diag_code        = dcode,
		error_name       = strings.clone(final_err_name, allocator) or_else "",
		error_message    = strings.clone(final_err_msg, allocator) or_else "",
		stack            = strings.clone(final_stack, allocator) or_else "",
		polluted_target  = strings.clone(final_pol_target, allocator) or_else "",
		polluted_key     = strings.clone(final_pol_key, allocator) or_else "",
		seed             = seed,
		run_index        = run_index,
		args_js          = final_js,
		original_args_js = orig_js,
		wire_payload     = final_wire,
		shrink_steps     = shrink_steps,
	}

	finding.crash_file = persist_crash_finding(eff.cache_dir, target_key, &finding, allocator)

	diag_msg := fmt.aprintf("%s triggered %s on %s", spec.target_id, oracle_name(oracle), finding.args_js, allocator = allocator)
	push_fuzz_diag(&report.diags, dcode, .Error, diag_msg)
	delete(diag_msg, allocator)

	idx := len(report.findings)
	_, _ = append(&report.findings, finding)
	return idx
}

@(private = "file")
_append_target_result :: proc(
	report: ^Fuzz_Report,
	spec: ^Fuzz_Target_Spec,
	seed: u64,
	runs: u64,
	t_start: time.Tick,
	edges: u32,
	corpus_size: u32,
	finding_index: int,
	passed: bool,
	allocator: mem.Allocator,
) {
	tr := Fuzz_Target_Result{
		target_id     = strings.clone(spec.target_id, allocator) or_else "",
		file_path     = strings.clone(spec.file_path, allocator) or_else "",
		export_name   = strings.clone(spec.export_name, allocator) or_else "",
		mode          = spec.mode,
		seed          = seed,
		runs          = runs,
		elapsed_ms    = u64(time.tick_since(t_start) / time.Millisecond),
		edges_covered = edges,
		corpus_size   = corpus_size,
		finding_index = finding_index,
		passed        = passed,
	}
	_, _ = append(&report.targets, tr)
}

// =============================================================================
// Deterministic `--repro <crash-file>` & `--regression` Replay
// =============================================================================

@(private = "file")
_run_repro_mode :: proc(
	report: ^Fuzz_Report,
	eff: ^_Effective_Fuzz_Opts,
	worker_script_path: string,
	allocator: mem.Allocator,
) {
	rec, wire, ok := load_crash_file(eff.repro_path, allocator)
	if !ok {
		msg := fmt.aprintf("failed to load fuzz crash file: '%s'", eff.repro_path, allocator = allocator)
		push_fuzz_diag(&report.diags, DIAG_X_FUZZ_REPRO_FAILED, .Error, msg)
		delete(msg, allocator)
		report.passed = false
		return
	}
	defer {
		crash_record_destroy(&rec, allocator)
		delete(wire, allocator)
	}

	rt := Raw_Target{
		file_path   = rec.file,
		export_name = rec.export_name,
		mode        = .Export_Fn,
	}
	specs, sok := load_target_specs(rt, eff.project_root, eff.tsconfig_path, eff.lib_dir, &report.diags, allocator)
	defer {
		for &sp in specs {
			fuzz_target_spec_destroy(&sp)
		}
		delete(specs)
	}
	if !sok || len(specs) == 0 {
		report.passed = false
		return
	}

	_replay_single_crash(report, eff, &specs[0], &rec, wire, eff.repro_path, worker_script_path, allocator)
}

@(private = "file")
_run_regression_for_target :: proc(
	report: ^Fuzz_Report,
	eff: ^_Effective_Fuzz_Opts,
	spec: ^Fuzz_Target_Spec,
	worker_script_path: string,
	allocator: mem.Allocator,
) {
	target_key := target_cache_key(spec.target_id, allocator)
	defer delete(target_key, allocator)

	cdir, jerr := os.join_path({eff.cache_dir, "crashes", target_key}, allocator)
	if jerr != .None {
		return
	}
	defer delete(cdir, allocator)

	if !os.is_directory(cdir) {
		_append_target_result(report, spec, eff.seed, 0, time.tick_now(), 0, 0, -1, true, allocator)
		return
	}

	infos, rerr := os.read_all_directory_by_path(cdir, allocator)
	if rerr != nil {
		return
	}
	defer os.file_info_slice_delete(infos, allocator)

	replayed := 0
	for fi in infos {
		if fi.type != .Regular || !strings.has_suffix(fi.name, ".json") {
			continue
		}
		rec, wire, ok := load_crash_file(fi.fullpath, allocator)
		if !ok {
			continue
		}
		_replay_single_crash(report, eff, spec, &rec, wire, fi.fullpath, worker_script_path, allocator)
		crash_record_destroy(&rec, allocator)
		delete(wire, allocator)
		replayed += 1
	}

	if replayed == 0 {
		_append_target_result(report, spec, eff.seed, 0, time.tick_now(), 0, 0, -1, true, allocator)
	}
}

@(private = "file")
_replay_single_crash :: proc(
	report: ^Fuzz_Report,
	eff: ^_Effective_Fuzz_Opts,
	spec: ^Fuzz_Target_Spec,
	rec: ^Crash_Record,
	wire: []u8,
	crash_path: string,
	worker_script_path: string,
	allocator: mem.Allocator,
) {
	t_start := time.tick_now()
	w: Worker_Process
	if !_spawn_and_init_worker(&w, eff, spec, worker_script_path, &report.diags, allocator) {
		report.passed = false
		_append_target_result(report, spec, rec.seed, 0, t_start, 0, 0, -1, false, allocator)
		return
	}
	defer worker_destroy(&w)

	single := [1][]u8{wire}
	reply, st := worker_run_batch(&w, single[:], false, eff.timeout_ms, allocator)
	defer worker_batch_reply_destroy(&reply, allocator)

	report.total_runs += 1

	reproduced := false
	oracle := Fuzz_Oracle_Kind.None
	err_name := ""
	err_msg := ""
	stack := ""
	pol_target := ""
	pol_key := ""

	if st == .Timeout {
		worker_kill_and_reap(&w)
		reproduced = true
		oracle = .Hang_Timeout
		err_name = "TimeoutError"
		err_msg = "Repro execution exceeded hang timeout"
	} else if st != .Ok {
		worker_kill_and_reap(&w)
		reproduced = true
		oracle = .Worker_Crash
		err_name = "WorkerCrashError"
		err_msg = "Worker crashed during repro"
	} else if reply.crashed {
		reproduced = true
		oracle = reply.oracle
		err_name = reply.error_name
		err_msg = reply.error_message
		stack = reply.stack
		pol_target = reply.polluted_target
		pol_key = reply.polluted_key
	}

	if !reproduced {
		// Bug is fixed! Replay exits clean with passed = true.
		_append_target_result(report, spec, rec.seed, 1, t_start, 0, 0, -1, true, allocator)
		return
	}

	args, dec_ok := wire_decode_args(wire, allocator)
	args_js := wire_format_args_js(args, allocator) if dec_ok else strings.clone(rec.args_js, allocator)
	if dec_ok {
		wire_destroy_args(args, allocator)
	}

	wire_copy, _ := make([]u8, len(wire), allocator)
	copy(wire_copy, wire)

	dcode := oracle_to_diag_code(oracle)
	finding := Fuzz_Finding{
		target_id       = strings.clone(spec.target_id, allocator) or_else "",
		file_path       = strings.clone(spec.file_path, allocator) or_else "",
		export_name     = strings.clone(spec.export_name, allocator) or_else "",
		oracle          = oracle,
		diag_code       = dcode,
		error_name      = strings.clone(err_name, allocator) or_else "",
		error_message   = strings.clone(err_msg, allocator) or_else "",
		stack           = strings.clone(stack, allocator) or_else "",
		polluted_target = strings.clone(pol_target, allocator) or_else "",
		polluted_key    = strings.clone(pol_key, allocator) or_else "",
		seed            = rec.seed,
		run_index       = 1,
		args_js         = args_js,
		wire_payload    = wire_copy,
		crash_file      = strings.clone(crash_path, allocator) or_else "",
	}
	f_idx := len(report.findings)
	_, _ = append(&report.findings, finding)

	msg := fmt.aprintf("repro still fails (%s) for %s on %s", oracle_name(oracle), spec.target_id, finding.args_js, allocator = allocator)
	push_fuzz_diag(&report.diags, dcode, .Error, msg)
	delete(msg, allocator)

	report.passed = false
	_append_target_result(report, spec, rec.seed, 1, t_start, 0, 0, f_idx, false, allocator)
}
