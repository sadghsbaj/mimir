#+vet explicit-allocators
package mimir_cli

import "core:fmt"
import "core:math"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "mimir:arena"
import mimir_map "mimir_map:."
import test_mutate "mimir_test:mutate"
import config "../config"
import workspace "../workspace"

// =============================================================================
// Command Entry: `mimir test mutate [paths...] [flags]`
// =============================================================================

@(private = "package", require_results)
_cmd_test_mutate :: proc(
	args: []string,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	explicit_cfg := ""
	flag_changed := false
	has_base := false
	base_ref := ""
	has_budget := false
	cli_budget := 0
	has_workers := false
	cli_workers := 0
	has_timeout_ms := false
	cli_timeout_ms := 0
	has_timeout_factor := false
	cli_timeout_factor := 0
	flag_type_check := false
	flag_no_type_check := false
	flag_cache := false
	flag_no_cache := false
	flag_dry_run := false
	has_min_score := false
	cli_min_score := 0.0
	json_mode := false
	end_of_flags := false

	pos_paths, pp_err := make([dynamic]string, 0, 8, allocator)
	if pp_err != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	defer delete(pos_paths)

	mutators_list, ml_err := make([dynamic]string, 0, 8, allocator)
	if ml_err != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	defer delete(mutators_list)

	include_globs, ig_err := make([dynamic]string, 0, 4, allocator)
	if ig_err != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	defer delete(include_globs)

	exclude_globs, eg_err := make([dynamic]string, 0, 4, allocator)
	if eg_err != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	defer delete(exclude_globs)

	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if !end_of_flags {
			if arg == "--" {
				end_of_flags = true
				continue
			}
			if arg == "-h" || arg == "--help" {
				return _write_test_mutate_help(io_ctx)
			}
			if arg == "--changed" {
				flag_changed = true
				continue
			}
			if arg == "--type-check" {
				flag_type_check = true
				continue
			}
			if arg == "--no-type-check" {
				flag_no_type_check = true
				continue
			}
			if arg == "--cache" {
				flag_cache = true
				continue
			}
			if arg == "--no-cache" {
				flag_no_cache = true
				continue
			}
			if arg == "--dry-run" {
				flag_dry_run = true
				continue
			}
			if arg == "--json" {
				json_mode = true
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--base"); matched {
				if !ok {
					_write_err_line(io_ctx.stderr, "error: '--base' requires a non-empty git ref")
					return .Usage_Or_Config
				}
				if val[0] == '-' {
					_write_err_line(io_ctx.stderr, "error: invalid '--base' ref '", val, "' (must not start with '-')")
					return .Usage_Or_Config
				}
				has_base = true
				base_ref = val
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--budget"); matched {
				if !ok {
					_write_err_line(io_ctx.stderr, "error: '--budget' requires an integer in 0..100000")
					return .Usage_Or_Config
				}
				v, pok := strconv.parse_int(val, 10)
				if !pok || v < config.MIN_TEST_MUTATE_BUDGET || v > config.MAX_TEST_MUTATE_BUDGET {
					_write_err_line(io_ctx.stderr, "error: invalid '--budget' value '", val, "' (expected 0..100000)")
					return .Usage_Or_Config
				}
				has_budget = true
				cli_budget = v
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--mutators"); matched {
				if !ok {
					_write_err_line(io_ctx.stderr, "error: '--mutators' requires a comma-separated list of mutator families or 'all'")
					return .Usage_Or_Config
				}
				rest := val
				added_any := false
				for len(rest) > 0 {
					comma := strings.index_byte(rest, ',')
					part := rest if comma < 0 else rest[:comma]
					rest = "" if comma < 0 else rest[comma + 1:]
					trimmed := strings.trim_space(part)
					if len(trimmed) == 0 {
						continue
					}
					if _, a_err := append(&mutators_list, trimmed); a_err != .None {
						_write_err_line(io_ctx.stderr, "error: out of memory")
						return .IO_Error
					}
					added_any = true
				}
				if !added_any {
					_write_err_line(io_ctx.stderr, "error: '--mutators' requires at least one mutator family name")
					return .Usage_Or_Config
				}
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--workers"); matched {
				if !ok {
					_write_err_line(io_ctx.stderr, "error: '--workers' requires an integer in 0..64")
					return .Usage_Or_Config
				}
				v, pok := strconv.parse_int(val, 10)
				if !pok || v < config.MIN_TEST_MUTATE_WORKERS || v > config.MAX_TEST_MUTATE_WORKERS {
					_write_err_line(io_ctx.stderr, "error: invalid '--workers' value '", val, "' (expected 0..64)")
					return .Usage_Or_Config
				}
				has_workers = true
				cli_workers = v
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--timeout-ms"); matched {
				if !ok {
					_write_err_line(io_ctx.stderr, "error: '--timeout-ms' requires an integer in 500..600000")
					return .Usage_Or_Config
				}
				v, pok := strconv.parse_int(val, 10)
				if !pok || v < config.MIN_TEST_MUTATE_TIMEOUT_MS || v > config.MAX_TEST_MUTATE_TIMEOUT_MS {
					_write_err_line(io_ctx.stderr, "error: invalid '--timeout-ms' value '", val, "' (expected 500..600000)")
					return .Usage_Or_Config
				}
				has_timeout_ms = true
				cli_timeout_ms = v
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--timeout-factor"); matched {
				if !ok {
					_write_err_line(io_ctx.stderr, "error: '--timeout-factor' requires an integer in 1..20")
					return .Usage_Or_Config
				}
				v, pok := strconv.parse_int(val, 10)
				if !pok || v < config.MIN_TEST_MUTATE_TIMEOUT_FACTOR || v > config.MAX_TEST_MUTATE_TIMEOUT_FACTOR {
					_write_err_line(io_ctx.stderr, "error: invalid '--timeout-factor' value '", val, "' (expected 1..20)")
					return .Usage_Or_Config
				}
				has_timeout_factor = true
				cli_timeout_factor = v
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--include"); matched {
				if !ok {
					_write_err_line(io_ctx.stderr, "error: '--include' requires a non-empty glob pattern")
					return .Usage_Or_Config
				}
				if _, a_err := append(&include_globs, val); a_err != .None {
					_write_err_line(io_ctx.stderr, "error: out of memory")
					return .IO_Error
				}
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--exclude"); matched {
				if !ok {
					_write_err_line(io_ctx.stderr, "error: '--exclude' requires a non-empty glob pattern")
					return .Usage_Or_Config
				}
				if _, a_err := append(&exclude_globs, val); a_err != .None {
					_write_err_line(io_ctx.stderr, "error: out of memory")
					return .IO_Error
				}
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--min-score"); matched {
				if !ok {
					_write_err_line(io_ctx.stderr, "error: '--min-score' requires a percentage in 0..100")
					return .Usage_Or_Config
				}
				v, pok := strconv.parse_f64(val)
				if !pok || math.is_nan(v) || math.is_inf(v, 0) || v < 0.0 || v > 100.0 {
					_write_err_line(io_ctx.stderr, "error: invalid '--min-score' value '", val, "' (expected 0..100)")
					return .Usage_Or_Config
				}
				has_min_score = true
				cli_min_score = v
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--config"); matched {
				if !ok {
					_write_err_line(io_ctx.stderr, "error: '--config' requires a non-empty file path")
					return .Usage_Or_Config
				}
				explicit_cfg = val
				continue
			}
			if len(arg) > 0 && arg[0] == '-' {
				_write_err_line(io_ctx.stderr, "error: unknown flag '", arg, "' for 'test mutate'; run 'mimir test mutate --help'")
				return .Usage_Or_Config
			}
		}

		if _, a_err := append(&pos_paths, arg); a_err != .None {
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return .IO_Error
		}
	}

	if has_base && !flag_changed {
		_write_err_line(io_ctx.stderr, "error: '--base' requires '--changed'")
		return .Usage_Or_Config
	}
	if flag_changed && len(pos_paths) > 0 {
		_write_err_line(io_ctx.stderr, "error: '--changed' cannot be combined with positional paths")
		return .Usage_Or_Config
	}
	if flag_type_check && flag_no_type_check {
		_write_err_line(io_ctx.stderr, "error: '--type-check' and '--no-type-check' cannot be combined")
		return .Usage_Or_Config
	}
	if flag_cache && flag_no_cache {
		_write_err_line(io_ctx.stderr, "error: '--cache' and '--no-cache' cannot be combined")
		return .Usage_Or_Config
	}
	if flag_dry_run && has_min_score {
		_write_err_line(io_ctx.stderr, "error: '--dry-run' and '--min-score' cannot be combined")
		return .Usage_Or_Config
	}

	// Validate mutators & globs fail-fast before config/sandbox work.
	if len(mutators_list) > 0 {
		if _, bad, mok := test_mutate.resolve_mutator_set(mutators_list[:]); !mok {
			if len(bad) == 0 {
				_write_err_line(io_ctx.stderr, "error: '--mutators' resolved to an empty mutator set")
			} else {
				_write_err_line(
					io_ctx.stderr,
					"error: unknown mutator family '",
					bad,
					"' (valid: all, arithmetic, equality, logical, conditional, boolean, block, string, array, object, optional_chain, method_expr, assignment, update, regex, arrow, unary, bitwise)",
				)
			}
			return .Usage_Or_Config
		}
	}
	if len(include_globs) > 0 {
		gs, gok := workspace.glob_set_init(include_globs[:], allocator)
		if !gok {
			_write_err_line(io_ctx.stderr, "error: invalid '--include' glob pattern")
			return .Usage_Or_Config
		}
		workspace.glob_set_destroy(&gs)
	}
	if len(exclude_globs) > 0 {
		gs, gok := workspace.glob_set_init(exclude_globs[:], allocator)
		if !gok {
			_write_err_line(io_ctx.stderr, "error: invalid '--exclude' glob pattern")
			return .Usage_Or_Config
		}
		workspace.glob_set_destroy(&gs)
	}

	start_dir := io_ctx.cwd if len(io_ctx.cwd) > 0 else "."
	cfg, has_disk_cfg, cfg_code := _load_test_cli_config(explicit_cfg, start_dir, json_mode, io_ctx, allocator)
	if cfg_code != .Ok {
		return cfg_code
	}
	defer config.config_destroy(&cfg)

	scope_arena: arena.Arena
	if a_err := arena.init(&scope_arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 128 * mem.Kilobyte,
	}); a_err != nil {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	defer arena.destroy(&scope_arena)

	target_rels, tr_err := make([dynamic]string, 0, len(pos_paths), allocator)
	if tr_err != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	defer delete(target_rels)

	changed_rels, cr_err := make([dynamic]string, 0, 16, allocator)
	if cr_err != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	defer delete(changed_rels)

	if flag_changed {
		_, git_code := _collect_git_changed_files(
			&cfg,
			_Git_Changed_Options{
				has_base                       = has_base,
				base_ref                       = base_ref,
				escalate_on_test_configs       = false,
				skip_workspace_include         = true,
				preserve_changed_on_escalation = true,
			},
			&scope_arena,
			&changed_rels,
			io_ctx,
			allocator,
		)
		if git_code != .Ok {
			return git_code
		}
	} else if len(pos_paths) > 0 {
		for raw_arg in pos_paths {
			rel, escaped, norm_ok := _normalize_path_within_root(raw_arg, start_dir, cfg.project_root, allocator)
			if !norm_ok {
				_write_err_line(io_ctx.stderr, "error: failed to resolve path '", raw_arg, "'")
				return .IO_Error
			}
			defer if len(rel) > 0 {
				delete(rel, allocator)
			}
			if escaped {
				_write_err_line(io_ctx.stderr, "error: path '", raw_arg, "' escapes project root")
				return .Usage_Or_Config
			}

			abs_check := cfg.project_root
			abs_owned := false
			if len(rel) > 0 {
				joined, j_err := os.join_path({cfg.project_root, rel}, allocator)
				if j_err != .None {
					_write_err_line(io_ctx.stderr, "error: out of memory")
					return .IO_Error
				}
				abs_check = joined
				abs_owned = true
			}
			defer if abs_owned {
				delete(abs_check, allocator)
			}
			if !os.exists(abs_check) {
				_write_err_line(io_ctx.stderr, "error: target path not found: '", raw_arg, "'")
				return .Usage_Or_Config
			}

			// T7 P1-11: When `.` normalizes to `rel == ""`, pass `"."` explicitly so
			// `discover_target_files` walks `norm_root` directly instead of falling back to `src/**`.
			eff_rel := rel if len(rel) > 0 else "."
			owned_rel, o_err := arena.alloc_string(&scope_arena, eff_rel)
			if o_err != nil {
				_write_err_line(io_ctx.stderr, "error: out of memory")
				return .IO_Error
			}
			if _, a_err := append(&target_rels, owned_rel); a_err != .None {
				_write_err_line(io_ctx.stderr, "error: out of memory")
				return .IO_Error
			}
		}
	}

	cache_rel := cfg.workspace.cache_dir if len(cfg.workspace.cache_dir) > 0 else config.DEFAULT_WORKSPACE_CACHE_DIR
	cache_dir, cd_owned, cd_ok := _resolve_path_from_dir(cfg.project_root, cache_rel, allocator)
	if !cd_ok {
		_write_err_line(io_ctx.stderr, "error: failed to resolve cache directory")
		return .IO_Error
	}
	defer if cd_owned {
		delete(cache_dir, allocator)
	}

	// Copy config sub-table locally so explicit CLI `--budget 0` / `--workers 0` cleanly override mimir.toml.
	local_mc := cfg.test.mutate
	if has_budget {
		local_mc.budget = cli_budget
	}
	if has_workers {
		local_mc.workers = cli_workers
	}

	// Auto-sync the workspace map incrementally before mutation caching computes
	// `test_closure_hash`, so transitive dependency edits invalidate stale cached
	// mutants even when the user never manually ran `mimir map`.
	eff_use_cache := flag_cache if (flag_cache || flag_no_cache) else local_mc.cache
	map_synced := false
	if eff_use_cache && !flag_dry_run {
		map_opts := mimir_map.Map_Options{
			project_root = cfg.project_root,
			cfg          = &cfg if has_disk_cfg else nil,
			threads      = cfg.workspace.threads,
		}
		_, _ = mimir_map.sync_workspace(map_opts, allocator)
		map_synced = true
	}

	opts := test_mutate.Mutate_Options{
		project_root                = cfg.project_root,
		cache_dir                   = cache_dir,
		test_cfg                    = cfg.test,
		has_test_cfg                = true,
		mutate_cfg                  = local_mc,
		has_mutate_cfg              = true,
		workspace_include           = cfg.workspace.include,
		workspace_ignore            = cfg.workspace.ignore,
		workspace_respect_gitignore = cfg.workspace.respect_gitignore,
		has_workspace_gitignore     = true,
		target_files                = target_rels[:],
		include                     = include_globs[:],
		exclude                     = exclude_globs[:],
		changed_only                = flag_changed,
		changed_files               = changed_rels[:],
		budget                      = cli_budget if has_budget else local_mc.budget,
		mutators                    = mutators_list[:],
		workers                     = cli_workers if has_workers else local_mc.workers,
		timeout_ms                  = cli_timeout_ms if has_timeout_ms else 0,
		timeout_factor              = cli_timeout_factor if has_timeout_factor else 0,
		type_check                  = flag_type_check,
		has_type_check              = flag_type_check || flag_no_type_check,
		use_cache                   = flag_cache,
		has_use_cache               = flag_cache || flag_no_cache,
		dry_run_only                = flag_dry_run,
		json                        = json_mode,
		mimir_config_path           = cfg.config_path,
		map_synced                  = map_synced,
	}

	res := test_mutate.run_mutate(opts, allocator)
	defer test_mutate.mutate_result_destroy(&res)

	// Never treat mutant execution crashes (`runtime_error > 0`) as ok.
	if res.summary.runtime_error > 0 {
		res.ok = false
	}

	// T7 P1-6: Evaluate `--min-score` BEFORE formatting so JSONL `mutate_summary` emits
	// `"ok":false` consistently with exit 1!
	min_score_breached := res.ok && has_min_score && res.summary.has_score && res.summary.score < cli_min_score
	if min_score_breached {
		res.ok = false
	}

	if fmt_err := test_mutate.format_mutate_result(io_ctx.stdout, &res, json_mode); fmt_err != .None {
		_write_err_line(io_ctx.stderr, "error: failed to write mutation testing output")
		return .IO_Error
	}

	if min_score_breached {
		msg := fmt.aprintf(
			"error: mutation score %.2f%% is below --min-score %.2f%%",
			res.summary.score,
			cli_min_score,
			allocator = allocator,
		)
		_write_err_line(io_ctx.stderr, msg)
		delete(msg, allocator)
		return .Diag_Error
	}

	if !res.ok {
		return _exit_code_for_mutate_result(&res)
	}

	return .Ok
}

// =============================================================================
// Helpers
// =============================================================================

@(private = "file", require_results)
_exit_code_for_mutate_result :: proc "contextless" (res: ^test_mutate.Mutate_Result) -> Exit_Code {
	if res == nil {
		return .IO_Error
	}
	if res.ok {
		return .Ok
	}
	if res.summary.runtime_error > 0 {
		return .Diag_Error
	}
	if len(res.diagnostics) == 0 {
		return .IO_Error
	}
	for d in res.diagnostics {
		switch d.code {
		case test_mutate.DIAG_X_MUTATE_NO_TARGETS,
		     test_mutate.DIAG_X_MUTATE_RUNNER_UNAVAIL,
		     test_mutate.DIAG_X_MUTATE_INVALID_OPTS:
			return .Usage_Or_Config
		case test_mutate.DIAG_X_MUTATE_CACHE_ERROR:
			return .IO_Error
		case test_mutate.DIAG_X_MUTATE_BASELINE_FAILED,
		     test_mutate.DIAG_X_MUTATE_SCHEMATA_ERROR,
		     test_mutate.DIAG_X_MUTATE_WORKER_ERROR:
			return .Diag_Error
		}
	}
	return .Diag_Error
}

@(private = "file", require_results)
_write_test_mutate_help :: proc(io_ctx: Run_IO) -> Exit_Code {
	err := _write_str(
		io_ctx.stdout,
		"usage: mimir test mutate [paths...] [flags]\n" +
		"Run native AST mutation testing (zero disk pollution schemata + warm Vitest workers).\n" +
		"flags:\n" +
		"  --changed              Mutate only git-changed workspace source files\n" +
		"  --base <ref>           Include commits in <ref>...HEAD (requires --changed)\n" +
		"  --budget <N>           Maximum mutants to execute (0 = unlimited)\n" +
		"  --mutators <csv>       Mutator families (all, arithmetic, equality, logical, conditional,\n" +
		"                         boolean, block, string, array, object, optional_chain, method_expr,\n" +
		"                         assignment, update, regex, arrow, unary, bitwise; prefix '!' to exclude)\n" +
		"  --workers <N>          Parallel worker processes (0..64; 0 = auto)\n" +
		"  --timeout-ms <N>       Base per-mutant timeout in ms (500..600000)\n" +
		"  --timeout-factor <N>   Adaptive timeout multiplier on covering test duration (1..20)\n" +
		"  --include <glob>       Target source glob (repeatable)\n" +
		"  --exclude <glob>       Exclude source glob (repeatable)\n" +
		"  --type-check           Enable TypeScript type-check mutant pre-filter\n" +
		"  --no-type-check        Disable TypeScript type-check mutant pre-filter\n" +
		"  --cache                Enable incremental SQLite mutant cache\n" +
		"  --no-cache             Disable incremental SQLite mutant cache\n" +
		"  --dry-run              Discover mutants and dry-run coverage only (no mutation execution)\n" +
		"  --min-score <0..100>   Fail with exit 1 if mutation score falls below percentage (opt-in)\n" +
		"  --config <path>        Explicit path to mimir.toml\n" +
		"  --json                 Output strict RFC 8259 JSONL\n" +
		"  -h, --help             Show help\n",
	)
	return .IO_Error if err != .None else .Ok
}
