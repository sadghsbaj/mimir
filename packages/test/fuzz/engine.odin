#+vet explicit-allocators
package fuzz

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:time"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import config "../../config"
import workspace "../../workspace"

DEFAULT_FUZZ_BATCH_SIZE :: 32

@(private = "file")
_Effective_Fuzz_Opts :: struct {
	project_root:      string,
	cache_dir:         string,
	tsconfig_path:     string,
	lib_dir:           string,
	node_binary:       string,
	patterns:          []string,
	workspace_include: []string,
	workspace_ignore:  []string,
	respect_gitignore: bool,
	allow_throws:      string,
	has_allow_throws:  bool,
	time_ms:           int,
	has_time_ms:       bool,
	runs:              int,
	has_runs:          bool,
	timeout_ms:        int,
	seed:              u64,
	has_seed:          bool,
	stub_assets:       bool,
	no_shrink:         bool,
	regression:        bool,
	repro_path:        string,
	loader:            config.Test_Fuzz_Loader,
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

	eff_runs := opts.runs if (opts.has_runs || opts.runs > 0) else base_cfg.default_runs
	if opts.has_time_ms && !opts.has_runs && opts.runs == 0 {
		eff_runs = 0
	}

	eff := _Effective_Fuzz_Opts{
		tsconfig_path     = opts.tsconfig_path,
		lib_dir           = opts.lib_dir,
		node_binary       = opts.node_binary if len(opts.node_binary) > 0 else "node",
		patterns          = base_cfg.patterns,
		workspace_include = opts.workspace_include,
		workspace_ignore  = opts.workspace_ignore,
		respect_gitignore = opts.workspace_respect_gitignore if opts.has_workspace_gitignore else true,
		allow_throws      = opts.allow_throws if (opts.has_allow_throws || len(opts.allow_throws) > 0) else base_cfg.allow_throws,
		has_allow_throws = opts.has_allow_throws,
		time_ms          = opts.time_ms if (opts.has_time_ms || opts.time_ms > 0) else base_cfg.default_time_ms,
		has_time_ms      = opts.has_time_ms,
		runs             = eff_runs,
		has_runs         = opts.has_runs,
		timeout_ms       = opts.timeout_ms if (opts.has_timeout_ms || opts.timeout_ms > 0) else base_cfg.timeout_ms,
		seed             = opts.seed if opts.has_seed else default_random_seed(),
		has_seed         = opts.has_seed,
		stub_assets      = opts.stub_assets if opts.has_stub_assets else base_cfg.stub_assets,
		no_shrink        = opts.no_shrink,
		regression       = opts.regression,
		repro_path       = opts.repro_path,
		loader           = opts.loader if opts.has_loader else base_cfg.loader,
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
		// Check filepath.is_abs FIRST so relative cache_dir ALWAYS resolves against
		// eff.project_root instead of the host process CWD (T7 P1-7)!
		if filepath.is_abs(opts.cache_dir) {
			if abs_c, err := os.get_absolute_path(opts.cache_dir, allocator); err == nil {
				eff.cache_dir = abs_c
			} else {
				cl_c, cl_err := filepath.clean(opts.cache_dir, allocator)
				if cl_err != .None {
					delete(eff.project_root, allocator)
					return {}, false
				}
				eff.cache_dir = cl_c
			}
		} else {
			joined_c, jerr := os.join_path({eff.project_root, opts.cache_dir}, allocator)
			if jerr != .None {
				delete(eff.project_root, allocator)
				return {}, false
			}
			defer delete(joined_c, allocator)
			if abs_c, err := os.get_absolute_path(joined_c, allocator); err == nil {
				eff.cache_dir = abs_c
			} else {
				cl_c, cl_err := filepath.clean(joined_c, allocator)
				if cl_err != .None {
					delete(eff.project_root, allocator)
					return {}, false
				}
				eff.cache_dir = cl_c
			}
		}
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
	report.diag_sources, _ = make([dynamic]source.Source_File, 0, 4, allocator)

	eff, eff_ok := _resolve_effective_opts(opts, allocator)
	if !eff_ok {
		push_fuzz_diag(&report.diags, DIAG_X_FUZZ_IO_ERROR, .Error, "failed to resolve fuzz project root or cache directory")
		report.passed = false
		return report, false
	}
	defer _destroy_effective_opts(&eff, allocator)

	report.seed = eff.seed

	// Reject unsupported external loader policies explicitly instead of silently ignoring them (P1-9).
	if eff.loader != .Auto && eff.loader != .Native {
		push_fuzz_diag(
			&report.diags,
			DIAG_X_FUZZ_NODE_UNSUPPORTED,
			.Error,
			"external fuzz loaders ('tsx'/'esbuild') are not yet supported; use loader='auto' or 'native'",
		)
		report.passed = false
		report.elapsed_ms = u64(time.tick_since(start_tick) / time.Millisecond)
		return report, false
	}

	// Fast-path empty `--regression` (no targets + no saved crashes dir) AFTER loader validation
	// and seed init, without creating `.mimir/` or a temporary worker script on disk!
	if eff.regression && len(opts.targets) == 0 && len(eff.repro_path) == 0 {
		crashes_probe, cjerr := os.join_path({eff.cache_dir, "crashes"}, allocator)
		if cjerr == .None {
			has_crashes_dir := os.is_directory(crashes_probe)
			delete(crashes_probe, allocator)
			if !has_crashes_dir {
				report.elapsed_ms = u64(time.tick_since(start_tick) / time.Millisecond)
				return report, true
			}
		}
	}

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

	// Mode 2a: `--regression` with empty `opts.targets` discovers & replays all saved crash files
	// under `<cache_dir>/crashes/` with strict workspace confinement (AFTER loader validation & seed init).
	if eff.regression && len(opts.targets) == 0 {
		_run_regression_auto_discover(&report, &eff, worker_script_path, allocator)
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

	rel_cache_dir := ""
	if len(eff.cache_dir) > 0 && len(eff.project_root) > 0 {
		pr := eff.project_root
		for len(pr) > 1 && pr[len(pr) - 1] == '/' {
			pr = pr[:len(pr) - 1]
		}
		if len(eff.cache_dir) > len(pr) + 1 && strings.has_prefix(eff.cache_dir, pr) && eff.cache_dir[len(pr)] == '/' {
			rel_cache_dir = eff.cache_dir[len(pr) + 1:]
		}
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
			if rt.mode == .Property_File && os.is_directory(rt.file_path) {
				discovered, _ := discover_fuzz_files(
					rt.file_path,
					eff.patterns,
					allocator,
					rel_cache_dir,
					nil,
					eff.workspace_ignore,
					eff.respect_gitignore,
					eff.project_root,
				)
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
		discovered, _ := discover_fuzz_files(
			eff.project_root,
			eff.patterns,
			allocator,
			rel_cache_dir,
			eff.workspace_include,
			eff.workspace_ignore,
			eff.respect_gitignore,
		)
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

	all_specs, _ := make([dynamic]Fuzz_Target_Spec, 0, len(raw_targets), allocator)
	defer {
		for &sp in all_specs {
			fuzz_target_spec_destroy(&sp)
		}
		delete(all_specs)
	}

	for rt in raw_targets {
		prev_diags := len(report.diags.items)
		loaded, lok := load_target_specs(rt, eff.project_root, eff.tsconfig_path, eff.lib_dir, &report.diags, allocator)
		if len(report.diags.items) > prev_diags && len(rt.file_path) > 0 {
			sid := register_fuzz_diag_source(&report, rt.file_path)
			for i in prev_diags ..< len(report.diags.items) {
				if report.diags.items[i].source_id == sp.SOURCE_ID_NONE {
					report.diags.items[i].source_id = sid
				}
			}
		}
		if !lok {
			for &sp_item in loaded {
				fuzz_target_spec_destroy(&sp_item)
			}
			delete(loaded)
			report.passed = false
			continue
		}
		for sp_item in loaded {
			_, _ = append(&all_specs, sp_item)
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
	// Note: workers execute sequentially on the calling thread so Linux PR_SET_PDEATHSIG
	// stays bound to a long-lived thread (opts.workers is reserved for future multi-process sharding).
	for &sp, idx in all_specs {
		target_seed := eff.seed ~ ((u64(idx) * 0x9E3779B97F4A7C15) & MAX_SAFE_JSON_SEED)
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
	project_root:  string                `json:"projectRoot"`,
	target_path:   string                `json:"targetPath"`,
	export_name:   string                `json:"exportName"`,
	allow_throws:  string                `json:"allowThrows"`,
	stub_assets:   bool                  `json:"stubAssets"`,
	has_rest:      bool                  `json:"hasRest"`,
	timeout_ms:    int                   `json:"timeoutMs"`,
	resolve_edges: []_Worker_Init_Edge   `json:"resolveEdges"`,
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
	// Spawn the Node worker in the target's owning JS package root (fallback `project_root`).
	worker_cwd := eff.project_root
	owns_worker_cwd := false
	if len(spec.file_path) > 0 && len(eff.project_root) > 0 {
		if pkg_root, found := workspace.discover_owning_package_root(spec.file_path, eff.project_root, allocator); found {
			worker_cwd = pkg_root
			owns_worker_cwd = true
		}
	}
	defer if owns_worker_cwd {
		delete(worker_cwd, allocator)
	}

	if !worker_spawn(w, eff.node_binary, worker_script_path, allocator, worker_cwd) {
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

	allow_str := eff.allow_throws if eff.has_allow_throws else (spec.allow_throws_override if len(spec.allow_throws_override) > 0 else eff.allow_throws)
	init_obj := _Worker_Init_Payload{
		project_root  = eff.project_root,
		target_path   = spec.file_path,
		export_name   = spec.export_name,
		allow_throws  = allow_str,
		stub_assets   = eff.stub_assets,
		has_rest      = spec.has_rest_param,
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
		err_code := ""
		parsed, perr := json.parse(reply_raw, allocator = allocator)
		defer if perr == .None {
			json.destroy_value(parsed, allocator)
		}
		if perr == .None {
			if obj, is_o := parsed.(json.Object); is_o {
				if mv, ok := obj["message"]; ok {
					if ms, is_s := mv.(json.String); is_s {
						err_msg = string(ms)
					}
				}
				if cv, ok := obj["code"]; ok {
					if cs, is_s := cv.(json.String); is_s {
						err_code = string(cs)
					}
				}
			}
		}
		worker_destroy(w)
		dcode := DIAG_X_FUZZ_WORKER_ERROR
		if err_code == "node_unsupported" {
			dcode = DIAG_X_FUZZ_NODE_UNSUPPORTED
		} else if err_code == "unsupported_tsx" || err_code == "export_not_callable" {
			dcode = DIAG_X_FUZZ_UNSUPPORTED_SIG
		}
		push_fuzz_diag(diags, dcode, .Error, err_msg)
		return false
	}

	if mtype != .Init_Ok {
		worker_destroy(w)
		push_fuzz_diag(diags, DIAG_X_FUZZ_WORKER_ERROR, .Error, "unexpected IPC response during worker init")
		return false
	}

	if spec.needs_runtime_schema {
		resolved_runtime := false
		if len(reply_raw) > 0 {
			parsed, perr := json.parse(reply_raw, allocator = allocator)
			if perr == .None {
				defer json.destroy_value(parsed, allocator)
				if obj, is_o := parsed.(json.Object); is_o {
					if dp, has_dp := obj["dynamicParams"]; has_dp {
						if schemas, sok := parse_json_param_schemas(&spec.arena, dp); sok {
							spec.params = schemas
							spec.needs_runtime_schema = false
							resolved_runtime = true
						}
					}
				}
			}
		}
		if !resolved_runtime {
			worker_destroy(w)
			push_fuzz_diag(
				diags,
				DIAG_X_FUZZ_UNSUPPORTED_SIG,
				.Error,
				"failed to resolve valid dynamic parameter schemas from Mode B fuzz descriptor",
			)
			return false
		}
	}

	return true
}

// =============================================================================
// Shrinker Live-Worker Context (Continues Past Different-Oracle Candidates — P1-5)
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

	offset := 0
	for offset < len(batch_wires) {
		sub := batch_wires[offset:]
		if !ctx.w.alive {
			if !_spawn_and_init_worker(ctx.w, ctx.eff, ctx.spec, ctx.worker_script_path, nil, ctx.allocator) {
				return -1, false
			}
		}

		timeout := ctx.eff.timeout_ms
		if ctx.target_oracle != .Hang_Timeout {
			timeout = max(ctx.eff.timeout_ms * 2, ctx.eff.timeout_ms + len(sub) * 10)
		}

		reply, st := worker_run_batch(ctx.w, sub, false, timeout, ctx.allocator)

		if st == .Timeout {
			worker_kill_and_reap(ctx.w)
			if ctx.target_oracle == .Hang_Timeout {
				return offset, true
			}
			// A candidate in `sub` hung when we're shrinking a non-hang oracle: skip this slice safely.
			return -1, false
		}

		if st != .Ok {
			worker_kill_and_reap(ctx.w)
			if ctx.target_oracle == .Worker_Crash {
				return offset, true
			}
			return -1, false
		}

		if reply.dirty_proto {
			worker_kill_and_reap(ctx.w)
		}

		if reply.crashed {
			local_idx := min(int(reply.executed_count), len(sub) - 1)
			if reply.oracle == ctx.target_oracle {
				if ctx.has_last_reply {
					worker_batch_reply_destroy(&ctx.last_reply, ctx.allocator)
				}
				ctx.last_reply = reply
				ctx.has_last_reply = true
				return offset + local_idx, true
			}
			// Candidate crashed with a DIFFERENT oracle: discard it and continue evaluating the rest of the batch!
			worker_batch_reply_destroy(&reply, ctx.allocator)
			offset += local_idx + 1
			continue
		}

		worker_batch_reply_destroy(&reply, ctx.allocator)
		return -1, false
	}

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

	eff_time_ms := eff.time_ms if eff.has_time_ms else (spec.time_ms_override if spec.time_ms_override > 0 else eff.time_ms)
	eff_runs := eff.runs if eff.has_runs else (spec.runs_override if spec.has_runs_override else eff.runs)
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

	// Skip persisted corpus warm-start when `--seed` is explicitly set so repeated
	// seeded runs are 100% deterministic and reproducible across cache states.
	persisted: [dynamic][]u8
	if !eff.has_seed {
		persisted = load_persisted_corpus(eff.cache_dir, target_key, allocator)
	}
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
	cur_batch_size := DEFAULT_FUZZ_BATCH_SIZE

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

		rem_runs := cur_batch_size
		if eff_runs > 0 {
			rem_runs = min(rem_runs, eff_runs - int(total_runs))
		}
		if rem_runs <= 0 {
			break
		}

		if seed_cursor < len(seed_queue) {
			take := min(min(rem_runs, min(8, cur_batch_size)), len(seed_queue) - seed_cursor)
			for i in 0 ..< take {
				_, _ = append(&batch_wires, seed_queue[seed_cursor + i])
			}
			seed_cursor += take
		} else {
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
				shrink(&wbuf)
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
			hang_idx, confirmed := _bisect_and_verify_hanging_batch(&w, eff, spec, worker_script_path, batch_wires[:], allocator)
			if !confirmed {
				// Cumulative batch latency without any single input exceeding timeout_ms (P0-11):
				// halve batch size and keep fuzzing instead of reporting a false-positive hang!
				total_runs += u64(len(batch_wires))
				cur_batch_size = max(1, cur_batch_size / 2)
				continue
			}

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
		// Bisect to identify the exact crashing input instead of blindly blaming batch_wires[0] (P0-10)!
		if st != .Ok {
			worker_kill_and_reap(&w)
			crash_idx := _bisect_crashing_batch(&w, eff, spec, worker_script_path, batch_wires[:], allocator)
			total_runs += u64(crash_idx + 1)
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
				batch_wires[crash_idx],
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
			if reply.dirty_proto || reply.oracle == .Prototype_Pollution {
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
		// Multi-input batches trigger bisection ONLY on brand-new unseen edge_ids (P1-3),
		// recording AFL hit-count buckets 2..8 only on isolated single inputs (len == 1).
		total_runs += u64(len(batch_wires))
		if len(batch_wires) == 1 {
			if corpus_has_novel_coverage(&corpus, reply.edges) {
				_ = corpus_record_coverage(&corpus, reply.edges, true)
				if corpus_add_seed(&corpus, batch_wires[0], reply.edges, total_runs) {
					persist_corpus_seed(eff.cache_dir, target_key, batch_wires[0], allocator)
				}
			} else if len(corpus.entries) == 0 {
				_ = corpus_add_seed(&corpus, batch_wires[0], reply.edges, total_runs)
			}
		} else if corpus_has_unseen_edge_id(&corpus, reply.edges) {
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
		} else if len(corpus.entries) == 0 && len(batch_wires) > 0 {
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

// Binary-search a timed-out batch in O(log B) using fresh respawned workers, then verify
// the isolated single input ALONE against `eff.timeout_ms` to eliminate cumulative batch false positives (P0-11)!
@(private = "file", require_results)
_bisect_and_verify_hanging_batch :: proc(
	w: ^Worker_Process,
	eff: ^_Effective_Fuzz_Opts,
	spec: ^Fuzz_Target_Spec,
	worker_script_path: string,
	batch_wires: [][]u8,
	allocator: mem.Allocator,
) -> (idx: int, confirmed: bool) {
	lo := 0
	hi := len(batch_wires) - 1
	for lo < hi {
		mid := lo + (hi - lo) / 2
		if !w.alive {
			if !_spawn_and_init_worker(w, eff, spec, worker_script_path, nil, allocator) {
				return lo, false
			}
		}
		left_slice := batch_wires[lo:mid + 1]
		timeout := eff.timeout_ms + min(len(left_slice) * 5, 100)
		reply, st := worker_run_batch(w, left_slice, false, timeout, allocator)
		if st == .Timeout {
			worker_kill_and_reap(w)
			hi = mid
		} else {
			dirty := reply.dirty_proto
			worker_batch_reply_destroy(&reply, allocator)
			if st != .Ok || dirty {
				worker_kill_and_reap(w)
			}
			lo = mid + 1
		}
	}

	// Single-input confirmation on a fresh worker against exact eff.timeout_ms!
	if w.alive {
		worker_kill_and_reap(w)
	}
	if !_spawn_and_init_worker(w, eff, spec, worker_script_path, nil, allocator) {
		return lo, false
	}
	single := [1][]u8{batch_wires[lo]}
	reply, st := worker_run_batch(w, single[:], false, eff.timeout_ms, allocator)
	if st == .Timeout {
		worker_kill_and_reap(w)
		return lo, true
	}
	dirty := reply.dirty_proto
	worker_batch_reply_destroy(&reply, allocator)
	if st != .Ok || dirty {
		worker_kill_and_reap(w)
	}
	return lo, false
}

// Binary-search a Worker_Crash batch in O(log B) on fresh respawned workers to isolate the crashing input (P0-10).
@(private = "file", require_results)
_bisect_crashing_batch :: proc(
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
		reply, st := worker_run_batch(w, left_slice, false, eff.timeout_ms + 250, allocator)
		if st != .Ok && st != .Timeout {
			worker_kill_and_reap(w)
			hi = mid
		} else {
			dirty := reply.dirty_proto
			worker_batch_reply_destroy(&reply, allocator)
			if st == .Timeout || dirty {
				worker_kill_and_reap(w)
			}
			lo = mid + 1
		}
	}
	return lo
}

// Isolate the exact input in a batch that triggered brand-new unseen edge_ids so corpus seeds stay surgical.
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
	lo := 0
	hi := len(batch_wires) - 1
	for lo < hi {
		mid := lo + (hi - lo) / 2
		if !w.alive {
			break
		}
		reply, st := worker_run_batch(w, batch_wires[lo:mid + 1], true, eff.timeout_ms + 250, allocator)
		// Immediately reap broken/dirty worker so the next iteration never reads desynced pipe bytes (P0-9)!
		if st != .Ok {
			worker_batch_reply_destroy(&reply, allocator)
			worker_kill_and_reap(w)
			break
		}
		if reply.dirty_proto || reply.crashed {
			dirty := reply.dirty_proto || reply.oracle == .Prototype_Pollution
			worker_batch_reply_destroy(&reply, allocator)
			if dirty {
				worker_kill_and_reap(w)
			}
			break
		}
		has_new := corpus_has_unseen_edge_id(corpus, reply.edges)
		worker_batch_reply_destroy(&reply, allocator)
		if has_new {
			hi = mid
		} else {
			lo = mid + 1
		}
	}

	if w.alive {
		single := [1][]u8{batch_wires[lo]}
		reply, st := worker_run_batch(w, single[:], true, eff.timeout_ms + 150, allocator)
		if st != .Ok {
			worker_batch_reply_destroy(&reply, allocator)
			worker_kill_and_reap(w)
		} else {
			if reply.dirty_proto {
				worker_kill_and_reap(w)
			}
			if !reply.crashed {
				// Record exact single-input AFL hit buckets (2..8) only on isolated single execution!
				_ = corpus_record_coverage(corpus, reply.edges, true)
				if corpus_add_seed(corpus, batch_wires[lo], reply.edges, run_index) {
					persist_corpus_seed(eff.cache_dir, target_key, batch_wires[lo], allocator)
				}
			}
			worker_batch_reply_destroy(&reply, allocator)
		}
	}
	// Mark remaining batch edge_ids as seen without polluting single-input hit-count buckets (P1-3).
	_ = corpus_record_coverage(corpus, batch_edges, false)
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

	orig_js := wire_format_args_js_ex(orig_args, spec.has_rest_param, allocator) if dec_ok else strings.clone("(<raw>)", allocator)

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
		final_js = wire_format_args_js_ex(sh.args, spec.has_rest_param, allocator)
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
		line             = spec.export_line,
		col              = spec.export_col,
		span             = spec.export_span,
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

	diag_file := spec.decl_file_path if len(spec.decl_file_path) > 0 else spec.file_path
	diag_msg := fmt.aprintf("%s triggered %s on %s", spec.target_id, oracle_name(oracle), finding.args_js, allocator = allocator)
	sid := register_fuzz_diag_source(report, diag_file)
	push_fuzz_diag(&report.diags, dcode, .Error, diag_msg, source_id = sid, span = spec.export_span)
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

@(private = "file", require_results)
_resolve_confined_crash_file :: proc(
	project_root: string,
	rec_file: string,
	allocator: mem.Allocator,
) -> (
	resolved: string,
	in_bounds: bool,
	ok: bool,
) {
	if len(rec_file) == 0 {
		return "", false, false
	}
	res, rok := _resolve_abs_or_clean_path(project_root, rec_file, allocator)
	if !rok {
		return "", false, false
	}
	if !_path_is_within(project_root, res) {
		return res, false, true
	}
	return res, true, true
}

@(private = "file")
_run_repro_mode :: proc(
	report: ^Fuzz_Report,
	eff: ^_Effective_Fuzz_Opts,
	worker_script_path: string,
	allocator: mem.Allocator,
) {
	repro_sid := register_fuzz_diag_source(report, eff.repro_path)
	rec, wire, lerr := load_crash_file_ex(eff.repro_path, allocator)
	if lerr != .None {
		switch lerr {
		case .Not_Found:
			msg := fmt.aprintf("fuzz crash file not found: '%s'", eff.repro_path, allocator = allocator)
			push_fuzz_diag(&report.diags, DIAG_X_FUZZ_TARGET_NOT_FOUND, .Error, msg, source_id = repro_sid)
			delete(msg, allocator)
		case .IO_Error:
			msg := fmt.aprintf("failed to read fuzz crash file: '%s'", eff.repro_path, allocator = allocator)
			push_fuzz_diag(&report.diags, DIAG_X_FUZZ_IO_ERROR, .Error, msg, source_id = repro_sid)
			delete(msg, allocator)
		case .Invalid_Format, .None:
			msg := fmt.aprintf("failed to load or validate fuzz crash file: '%s'", eff.repro_path, allocator = allocator)
			push_fuzz_diag(&report.diags, DIAG_X_FUZZ_REPRO_FAILED, .Error, msg, source_id = repro_sid)
			delete(msg, allocator)
		}
		report.passed = false
		return
	}
	defer {
		crash_record_destroy(&rec, allocator)
		delete(wire, allocator)
	}

	// Rebase relative rec.file against project_root and enforce strict workspace confinement (P1-8)!
	resolved_file, in_bounds, res_ok := _resolve_confined_crash_file(eff.project_root, rec.file, allocator)
	if !res_ok {
		push_fuzz_diag(&report.diags, DIAG_X_FUZZ_REPRO_FAILED, .Error, "invalid crash record target path", source_id = repro_sid)
		report.passed = false
		return
	}
	defer delete(resolved_file, allocator)

	if !in_bounds {
		msg := fmt.aprintf("crash record target '%s' escapes project root '%s'", resolved_file, eff.project_root, allocator = allocator)
		push_fuzz_diag(&report.diags, DIAG_X_FUZZ_REPRO_FAILED, .Error, msg, source_id = repro_sid)
		delete(msg, allocator)
		report.passed = false
		return
	}

	rt := Raw_Target{
		file_path   = resolved_file,
		export_name = rec.export_name,
		mode        = .Export_Fn,
	}
	prev_diags := len(report.diags.items)
	specs, sok := load_target_specs(rt, eff.project_root, eff.tsconfig_path, eff.lib_dir, &report.diags, allocator)
	if len(report.diags.items) > prev_diags {
		tsid := register_fuzz_diag_source(report, resolved_file)
		for i in prev_diags ..< len(report.diags.items) {
			if report.diags.items[i].source_id == sp.SOURCE_ID_NONE {
				report.diags.items[i].source_id = tsid
			}
		}
	}
	defer {
		for &sp_item in specs {
			fuzz_target_spec_destroy(&sp_item)
		}
		delete(specs)
	}
	if !sok || len(specs) == 0 {
		report.passed = false
		return
	}

	t_start := time.tick_now()
	w: Worker_Process
	if !_spawn_and_init_worker(&w, eff, &specs[0], worker_script_path, &report.diags, allocator) {
		report.passed = false
		_append_target_result(report, &specs[0], rec.seed, 0, t_start, 0, 0, -1, false, allocator)
		return
	}
	defer worker_destroy(&w)

	f_idx, failed := _replay_crash_on_worker(report, &w, eff, &specs[0], &rec, wire, eff.repro_path, allocator)
	_append_target_result(report, &specs[0], rec.seed, 1, t_start, 0, 0, f_idx, !failed, allocator)
}

@(private = "file")
_Regression_Crash_Item :: struct {
	crash_path: string,
	rec:        Crash_Record,
	wire:       []u8,
}

@(private = "file")
_Regression_Target_Group :: struct {
	file_path:   string,
	export_name: string,
	items:       [dynamic]_Regression_Crash_Item,
}

// Auto-discover and replay all saved crash JSON files under `<cache_dir>/crashes/<target-key>/*.json`.
// Enforces strict workspace confinement on EVERY crash record and fails closed with X19107 on corrupt
// or escaping records while continuing to replay all remaining valid crashes (T7 P0-1 & P0-4).
@(private = "file")
_run_regression_auto_discover :: proc(
	report: ^Fuzz_Report,
	eff: ^_Effective_Fuzz_Opts,
	worker_script_path: string,
	allocator: mem.Allocator,
) {
	crashes_root, jerr := os.join_path({eff.cache_dir, "crashes"}, allocator)
	if jerr != .None {
		push_fuzz_diag(&report.diags, DIAG_X_FUZZ_IO_ERROR, .Error, "out of memory building crashes path")
		report.passed = false
		return
	}
	defer delete(crashes_root, allocator)

	if !os.is_directory(crashes_root) {
		return
	}

	subdirs, derr := os.read_all_directory_by_path(crashes_root, allocator)
	if derr != nil {
		msg := fmt.aprintf("failed to read regression crashes directory '%s'", crashes_root, allocator = allocator)
		push_fuzz_diag(&report.diags, DIAG_X_FUZZ_IO_ERROR, .Error, msg)
		delete(msg, allocator)
		report.passed = false
		return
	}
	defer os.file_info_slice_delete(subdirs, allocator)

	slice.sort_by(subdirs, proc(a, b: os.File_Info) -> bool {
		return a.name < b.name
	})

	groups, gerr := make([dynamic]_Regression_Target_Group, 0, 8, allocator)
	if gerr != .None {
		push_fuzz_diag(&report.diags, DIAG_X_FUZZ_IO_ERROR, .Error, "out of memory allocating regression groups")
		report.passed = false
		return
	}
	defer {
		for &grp in groups {
			delete(grp.file_path, allocator)
			delete(grp.export_name, allocator)
			for &it in grp.items {
				delete(it.crash_path, allocator)
				crash_record_destroy(&it.rec, allocator)
				delete(it.wire, allocator)
			}
			delete(grp.items)
		}
		delete(groups)
	}

	group_map, merr := make(map[string]int, 16, allocator)
	if merr != .None {
		push_fuzz_diag(&report.diags, DIAG_X_FUZZ_IO_ERROR, .Error, "out of memory allocating regression map")
		report.passed = false
		return
	}
	defer {
		for k in group_map {
			delete(k, allocator)
		}
		delete(group_map)
	}

	for sd in subdirs {
		if sd.type != .Directory {
			continue
		}
		files, ferr := os.read_all_directory_by_path(sd.fullpath, allocator)
		if ferr != nil {
			msg := fmt.aprintf("failed to read regression crash directory '%s'", sd.fullpath, allocator = allocator)
			push_fuzz_diag(&report.diags, DIAG_X_FUZZ_IO_ERROR, .Error, msg)
			delete(msg, allocator)
			report.passed = false
			continue
		}
		slice.sort_by(files, proc(a, b: os.File_Info) -> bool {
			return a.name < b.name
		})

		for fi in files {
			if fi.type != .Regular || !strings.has_suffix(fi.name, ".json") {
				continue
			}
			rec, wire, lerr := load_crash_file_ex(fi.fullpath, allocator)
			if lerr != .None {
				csid := register_fuzz_diag_source(report, fi.fullpath)
				msg := fmt.aprintf("corrupt or invalid regression crash file: '%s'", fi.fullpath, allocator = allocator)
				push_fuzz_diag(&report.diags, DIAG_X_FUZZ_REPRO_FAILED, .Error, msg, source_id = csid)
				delete(msg, allocator)
				report.passed = false
				continue
			}

			resolved_file, in_bounds, res_ok := _resolve_confined_crash_file(eff.project_root, rec.file, allocator)
			if !res_ok || !in_bounds {
				csid := register_fuzz_diag_source(report, fi.fullpath)
				msg: string
				if res_ok {
					msg = fmt.aprintf("crash record target '%s' escapes project root '%s'", resolved_file, eff.project_root, allocator = allocator)
				} else {
					msg = fmt.aprintf("invalid crash record target path in '%s'", fi.fullpath, allocator = allocator)
				}
				push_fuzz_diag(&report.diags, DIAG_X_FUZZ_REPRO_FAILED, .Error, msg, source_id = csid)
				delete(msg, allocator)
				if len(resolved_file) > 0 {
					delete(resolved_file, allocator)
				}
				crash_record_destroy(&rec, allocator)
				delete(wire, allocator)
				report.passed = false
				continue
			}

			gkey := fmt.aprintf("%s\x00%s", resolved_file, rec.export_name, allocator = allocator)
			gidx, exists := group_map[gkey]
			if !exists {
				fp_copy, fperr := strings.clone(resolved_file, allocator)
				ex_copy, exerr := strings.clone(rec.export_name, allocator)
				items_dyn, ierr := make([dynamic]_Regression_Crash_Item, 0, 4, allocator)
				if fperr != .None || exerr != .None || ierr != .None {
					delete(fp_copy, allocator)
					delete(ex_copy, allocator)
					delete(items_dyn)
					delete(gkey, allocator)
					delete(resolved_file, allocator)
					crash_record_destroy(&rec, allocator)
					delete(wire, allocator)
					push_fuzz_diag(&report.diags, DIAG_X_FUZZ_IO_ERROR, .Error, "out of memory grouping regression crashes")
					report.passed = false
					continue
				}
				new_idx := len(groups)
				if _, aerr := append(&groups, _Regression_Target_Group{
					file_path   = fp_copy,
					export_name = ex_copy,
					items       = items_dyn,
				}); aerr != .None {
					delete(fp_copy, allocator)
					delete(ex_copy, allocator)
					delete(items_dyn)
					delete(gkey, allocator)
					delete(resolved_file, allocator)
					crash_record_destroy(&rec, allocator)
					delete(wire, allocator)
					push_fuzz_diag(&report.diags, DIAG_X_FUZZ_IO_ERROR, .Error, "out of memory appending regression group")
					report.passed = false
					continue
				}
				group_map[gkey] = new_idx
				gidx = new_idx
			} else {
				delete(gkey, allocator)
			}
			delete(resolved_file, allocator)

			cp_copy, cperr := strings.clone(fi.fullpath, allocator)
			if cperr != .None {
				crash_record_destroy(&rec, allocator)
				delete(wire, allocator)
				push_fuzz_diag(&report.diags, DIAG_X_FUZZ_IO_ERROR, .Error, "out of memory cloning crash path")
				report.passed = false
				continue
			}
			if _, aerr := append(&groups[gidx].items, _Regression_Crash_Item{
				crash_path = cp_copy,
				rec        = rec,
				wire       = wire,
			}); aerr != .None {
				delete(cp_copy, allocator)
				crash_record_destroy(&rec, allocator)
				delete(wire, allocator)
				push_fuzz_diag(&report.diags, DIAG_X_FUZZ_IO_ERROR, .Error, "out of memory appending regression crash")
				report.passed = false
				continue
			}
		}

		os.file_info_slice_delete(files, allocator)
	}

	if len(groups) == 0 {
		return
	}

	slice.sort_by(groups[:], proc(a, b: _Regression_Target_Group) -> bool {
		if a.file_path != b.file_path {
			return a.file_path < b.file_path
		}
		return a.export_name < b.export_name
	})

	for &grp in groups {
		t_start := time.tick_now()
		rt := Raw_Target{
			file_path   = grp.file_path,
			export_name = grp.export_name,
			mode        = .Export_Fn,
		}
		prev_diags := len(report.diags.items)
		specs, sok := load_target_specs(rt, eff.project_root, eff.tsconfig_path, eff.lib_dir, &report.diags, allocator)
		if len(report.diags.items) > prev_diags {
			tsid := register_fuzz_diag_source(report, grp.file_path)
			for i in prev_diags ..< len(report.diags.items) {
				if report.diags.items[i].source_id == sp.SOURCE_ID_NONE {
					report.diags.items[i].source_id = tsid
				}
			}
		}
		if !sok || len(specs) == 0 {
			for &sp_item in specs {
				fuzz_target_spec_destroy(&sp_item)
			}
			delete(specs)
			report.passed = false
			continue
		}

		w: Worker_Process
		runs: u64 = 0
		any_failed := false
		first_finding_idx := -1

		for &it in grp.items {
			if !w.alive {
				if !_spawn_and_init_worker(&w, eff, &specs[0], worker_script_path, &report.diags, allocator) {
					report.passed = false
					any_failed = true
					break
				}
			}
			f_idx, failed := _replay_crash_on_worker(report, &w, eff, &specs[0], &it.rec, it.wire, it.crash_path, allocator)
			runs += 1
			if failed {
				any_failed = true
				if first_finding_idx < 0 {
					first_finding_idx = f_idx
				}
			}
		}

		worker_destroy(&w)
		_append_target_result(report, &specs[0], eff.seed, runs, t_start, 0, 0, first_finding_idx, !any_failed, allocator)

		for &sp_item in specs {
			fuzz_target_spec_destroy(&sp_item)
		}
		delete(specs)
	}
}

@(private = "file")
_run_regression_for_target :: proc(
	report: ^Fuzz_Report,
	eff: ^_Effective_Fuzz_Opts,
	spec: ^Fuzz_Target_Spec,
	worker_script_path: string,
	allocator: mem.Allocator,
) {
	t_start := time.tick_now()
	target_key := target_cache_key(spec.target_id, allocator)
	defer delete(target_key, allocator)

	cdir, jerr := os.join_path({eff.cache_dir, "crashes", target_key}, allocator)
	if jerr != .None {
		return
	}
	defer delete(cdir, allocator)

	if !os.is_directory(cdir) {
		_append_target_result(report, spec, eff.seed, 0, t_start, 0, 0, -1, true, allocator)
		return
	}

	infos, rerr := os.read_all_directory_by_path(cdir, allocator)
	if rerr != nil {
		msg := fmt.aprintf("failed to read regression crash directory '%s'", cdir, allocator = allocator)
		push_fuzz_diag(&report.diags, DIAG_X_FUZZ_IO_ERROR, .Error, msg)
		delete(msg, allocator)
		report.passed = false
		_append_target_result(report, spec, eff.seed, 0, t_start, 0, 0, -1, false, allocator)
		return
	}
	defer os.file_info_slice_delete(infos, allocator)

	slice.sort_by(infos, proc(a, b: os.File_Info) -> bool {
		return a.name < b.name
	})

	// Reuse ONE worker per target across all persisted crash files, and aggregate into ONE Fuzz_Target_Result (P1-9).
	w: Worker_Process
	defer worker_destroy(&w)

	runs: u64 = 0
	any_failed := false
	first_finding_idx := -1

	for fi in infos {
		if fi.type != .Regular || !strings.has_suffix(fi.name, ".json") {
			continue
		}
		rec, wire, lerr := load_crash_file_ex(fi.fullpath, allocator)
		if lerr != .None {
			// NEVER silently skip corrupt crash JSON files in --regression mode (P1-9)!
			csid := register_fuzz_diag_source(report, fi.fullpath)
			msg := fmt.aprintf("corrupt or invalid regression crash file: '%s'", fi.fullpath, allocator = allocator)
			push_fuzz_diag(&report.diags, DIAG_X_FUZZ_REPRO_FAILED, .Error, msg, source_id = csid)
			delete(msg, allocator)
			report.passed = false
			any_failed = true
			continue
		}

		// Enforce strict workspace confinement on EVERY crash record even in explicit-target --regression!
		resolved_file, in_bounds, res_ok := _resolve_confined_crash_file(eff.project_root, rec.file, allocator)
		if !res_ok || !in_bounds {
			csid := register_fuzz_diag_source(report, fi.fullpath)
			msg: string
			if res_ok {
				msg = fmt.aprintf("crash record target '%s' escapes project root '%s'", resolved_file, eff.project_root, allocator = allocator)
			} else {
				msg = fmt.aprintf("invalid crash record target path in '%s'", fi.fullpath, allocator = allocator)
			}
			push_fuzz_diag(&report.diags, DIAG_X_FUZZ_REPRO_FAILED, .Error, msg, source_id = csid)
			delete(msg, allocator)
			if len(resolved_file) > 0 {
				delete(resolved_file, allocator)
			}
			crash_record_destroy(&rec, allocator)
			delete(wire, allocator)
			report.passed = false
			any_failed = true
			continue
		}
		delete(resolved_file, allocator)

		if !w.alive {
			if !_spawn_and_init_worker(&w, eff, spec, worker_script_path, &report.diags, allocator) {
				crash_record_destroy(&rec, allocator)
				delete(wire, allocator)
				report.passed = false
				any_failed = true
				break
			}
		}

		f_idx, failed := _replay_crash_on_worker(report, &w, eff, spec, &rec, wire, fi.fullpath, allocator)
		runs += 1
		if failed {
			any_failed = true
			if first_finding_idx < 0 {
				first_finding_idx = f_idx
			}
		}
		crash_record_destroy(&rec, allocator)
		delete(wire, allocator)
	}

	_append_target_result(report, spec, eff.seed, runs, t_start, 0, 0, first_finding_idx, !any_failed, allocator)
}

@(private = "file", require_results)
_replay_crash_on_worker :: proc(
	report: ^Fuzz_Report,
	w: ^Worker_Process,
	eff: ^_Effective_Fuzz_Opts,
	spec: ^Fuzz_Target_Spec,
	rec: ^Crash_Record,
	wire: []u8,
	crash_path: string,
	allocator: mem.Allocator,
) -> (
	finding_index: int,
	reproduced: bool,
) {
	single := [1][]u8{wire}
	reply, st := worker_run_batch(w, single[:], false, eff.timeout_ms, allocator)
	defer worker_batch_reply_destroy(&reply, allocator)

	report.total_runs += 1

	oracle := Fuzz_Oracle_Kind.None
	err_name := ""
	err_msg := ""
	stack := ""
	pol_target := ""
	pol_key := ""

	if st == .Timeout {
		worker_kill_and_reap(w)
		reproduced = true
		oracle = .Hang_Timeout
		err_name = "TimeoutError"
		err_msg = "Repro execution exceeded hang timeout"
	} else if st != .Ok {
		worker_kill_and_reap(w)
		reproduced = true
		oracle = .Worker_Crash
		err_name = "WorkerCrashError"
		err_msg = "Worker crashed during repro"
	} else {
		if reply.dirty_proto {
			worker_kill_and_reap(w)
		}
		if reply.crashed {
			reproduced = true
			oracle = reply.oracle
			err_name = reply.error_name
			err_msg = reply.error_message
			stack = reply.stack
			pol_target = reply.polluted_target
			pol_key = reply.polluted_key
		}
	}

	if !reproduced {
		return -1, false
	}

	args, dec_ok := wire_decode_args(wire, allocator)
	args_js := wire_format_args_js_ex(args, spec.has_rest_param, allocator) if dec_ok else strings.clone(rec.args_js, allocator)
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
		line            = spec.export_line,
		col             = spec.export_col,
		span            = spec.export_span,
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

	diag_file := spec.decl_file_path if len(spec.decl_file_path) > 0 else spec.file_path
	msg := fmt.aprintf("repro still fails (%s) for %s on %s", oracle_name(oracle), spec.target_id, finding.args_js, allocator = allocator)
	sid := register_fuzz_diag_source(report, diag_file)
	push_fuzz_diag(&report.diags, dcode, .Error, msg, source_id = sid, span = spec.export_span)
	delete(msg, allocator)

	report.passed = false
	return f_idx, true
}
