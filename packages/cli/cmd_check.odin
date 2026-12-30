#+vet explicit-allocators
package mimir_cli

import "core:io"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import astro_check "mimir_check:astro"
import checker "mimir_check:checker"
import libs "mimir_check:libs"
import program "mimir_check:program"
import svelte_check "mimir_check:svelte"
import tsconfig "mimir_check:tsconfig"
import config "../config"
import workspace "../workspace"

@(private = "package")
_Check_Run_Stats :: struct {
	files_checked: int,
	error_count:   int,
	warning_count: int,
}

// Handle `mimir check [paths...] [--config <path>] [--threads <N>] [--json]`.
@(private = "package", require_results)
_cmd_check :: proc(
	args: []string,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	explicit_cfg := ""
	json_mode := false
	has_threads_override := false
	threads_override := 0
	end_of_flags := false

	pos_paths, pp_err := make([dynamic]string, 0, 8, allocator)
	if pp_err != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	defer delete(pos_paths)

	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if !end_of_flags {
			if arg == "--" {
				end_of_flags = true
				continue
			}
			if arg == "-h" || arg == "--help" {
				_, err := write_command_help(io_ctx.stdout, "check")
				return .IO_Error if err != .None else .Ok
			}
			if arg == "--json" {
				json_mode = true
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
			if val, matched, ok := _parse_flag_value(args, &i, "--threads"); matched {
				if !ok {
					_write_err_line(io_ctx.stderr, "error: '--threads' requires an integer in 0..256")
					return .Usage_Or_Config
				}
				parsed_n, parse_ok := strconv.parse_int(val, 10)
				if !parse_ok || parsed_n < 0 || parsed_n > config.MAX_THREADS {
					_write_err_line(io_ctx.stderr, "error: invalid '--threads' value '", val, "' (expected integer 0..256)")
					return .Usage_Or_Config
				}
				has_threads_override = true
				threads_override = parsed_n
				continue
			}
			if len(arg) > 0 && arg[0] == '-' {
				_write_err_line(io_ctx.stderr, "error: unknown flag '", arg, "' for 'check'; run 'mimir help check'")
				return .Usage_Or_Config
			}
		}

		if _, app_err := append(&pos_paths, arg); app_err != .None {
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return .IO_Error
		}
	}

	// 1. Discover and strictly validate mimir.toml (fail-fast if missing or invalid).
	resolved_cfg, cfg_owned, cfg_res_ok := _resolve_path_from_dir(io_ctx.cwd, explicit_cfg, allocator)
	if !cfg_res_ok {
		_write_err_line(io_ctx.stderr, "error: failed to resolve config path")
		return .IO_Error
	}
	defer if cfg_owned {
		delete(resolved_cfg, allocator)
	}

	start_dir := io_ctx.cwd if len(io_ctx.cwd) > 0 else "."
	cfg, cfg_status := config.load_config_discover(start_dir, resolved_cfg, allocator)
	defer config.config_destroy(&cfg)

	switch cfg_status {
	case .Not_Found:
		_write_err_line(io_ctx.stderr, "error: mimir.toml not found; run 'mimir init' or pass '--config <path>'")
		return .Usage_Or_Config
	case .IO_Error:
		_write_err_line(io_ctx.stderr, "error: failed to read configuration file")
		if len(cfg.diags.items) > 0 {
			_ = diag.format_bag_compact(io_ctx.stderr, &cfg.diags, &cfg.sf)
		}
		return .IO_Error
	case .Too_Large, .Invalid:
		fmt_err := diag.format_bag_jsonl(io_ctx.stdout, &cfg.diags, &cfg.sf) if json_mode else diag.format_bag_compact(io_ctx.stdout, &cfg.diags, &cfg.sf)
		if fmt_err != .None {
			return .IO_Error
		}
		return .Diag_Error
	case .Ok:
	}

	if !cfg.has_check {
		_write_err_line(io_ctx.stderr, "error: [check] section not configured in mimir.toml")
		return .Usage_Or_Config
	}

	return _run_check_with_config(
		&cfg,
		pos_paths[:],
		json_mode,
		has_threads_override,
		threads_override,
		nil,
		nil,
		io_ctx,
		allocator,
	)
}

@(private = "package", require_results)
_run_check_with_config :: proc(
	cfg: ^config.Config,
	pos_paths: []string,
	json_mode: bool,
	has_threads_override: bool,
	threads_override: int,
	collector: ^_Verify_Diag_Collector,
	stats_out: ^_Check_Run_Stats,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	effective_threads := threads_override if has_threads_override else cfg.workspace.threads

	// 2. Resolve TypeScript standard lib directory (explicit check.lib_dir > node_modules/typescript/lib > embedded official TS libs).
	lib_dir := ""
	lib_dir_owned := false
	defer if lib_dir_owned {
		delete(lib_dir, allocator)
	}
	if len(cfg.check.lib_dir) > 0 {
		resolved_lib, owned, ok := _resolve_path_from_dir(cfg.project_root, cfg.check.lib_dir, allocator)
		if !ok {
			_write_err_line(io_ctx.stderr, "error: failed to resolve check.lib_dir")
			return .IO_Error
		}
		lib_dir = resolved_lib
		lib_dir_owned = owned
		if !os.is_directory(lib_dir) {
			_write_err_line(io_ctx.stderr, "error: check.lib_dir does not exist or is not a directory: '", lib_dir, "'")
			return .Usage_Or_Config
		}
	} else if len(cfg.project_root) > 0 {
		if nm_lib, ok := libs.detect_node_modules_lib_dir(cfg.project_root, allocator); ok {
			lib_dir = nm_lib
			lib_dir_owned = true
		}
	}

	// 3. Wire multi-host preprocessors, extensions, and embedded ambient preludes.
	svelte_ctx := svelte_check.Svelte_Preprocess_Context{
		check_svelte_runes = true,
		check_unused_css   = true,
		scratch_alloc      = allocator,
	}
	astro_ctx := astro_check.Astro_Preprocess_Context{
		check_astro_directives = true,
		check_unused_css       = true,
		scratch_alloc          = allocator,
	}

	extra_exts_buf: [4]string
	extra_exts_len := 0
	ambient_buf: [4]program.Memory_File
	ambient_len := 0
	hooks_buf: [4]program.Preprocess_Hook
	hooks_len := 0

	if cfg.check.svelte {
		extra_exts_buf[extra_exts_len] = ".svelte"
		extra_exts_len += 1
		hooks_buf[hooks_len] = svelte_check.svelte_preprocess_hook(&svelte_ctx)
		hooks_len += 1
		ambient_buf[ambient_len] = program.Memory_File{
			path    = svelte_check.SVELTE5_PRELUDE_PATH,
			content = svelte_check.SVELTE5_PRELUDE_DTS,
		}
		ambient_len += 1
	}
	if cfg.check.astro {
		extra_exts_buf[extra_exts_len] = ".astro"
		extra_exts_len += 1
		hooks_buf[hooks_len] = astro_check.astro_preprocess_hook(&astro_ctx)
		hooks_len += 1
	}

	load_cfg := program.Load_Config{
		base_dir                     = cfg.project_root,
		lib_dir                      = lib_dir,
		use_builtin_prelude          = false,
		// Disk `lib_dir` remains primary when configured; keeping `use_embedded_libs = true`
		// enables per-file embedded fallback for newer ES libs missing from older TS 5.x lib_dirs.
		use_embedded_libs            = true,
		emit_unresolved_module_diags = true,
		extra_source_extensions      = extra_exts_buf[:extra_exts_len],
		extra_ambient_sources        = ambient_buf[:ambient_len],
		preprocessors                = hooks_buf[:hooks_len],
	}

	// Normalize project_root once for relative-path override matching and compact display paths.
	norm_root, norm_root_owned := _normalize_dir_slashes(cfg.project_root, allocator)
	defer if norm_root_owned {
		delete(norm_root, allocator)
	}

	// 4. Load Program via positional paths, tsconfig.json, or workspace walk.
	prog: ^program.Program
	defer if prog != nil {
		program.program_destroy(prog)
	}

	if len(pos_paths) > 0 {
		root_files, rf_err := make([dynamic]string, 0, len(pos_paths), allocator)
		if rf_err != .None {
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return .IO_Error
		}
		defer {
			for p in root_files {
				delete(p, allocator)
			}
			delete(root_files)
		}

		seen, seen_err := make(map[string]struct{}, max(16, len(pos_paths) * 2), allocator)
		if seen_err != .None {
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return .IO_Error
		}
		defer delete(seen)

		for raw_arg in pos_paths {
			resolved, owned, ok := _resolve_path_from_dir(io_ctx.cwd, raw_arg, allocator)
			if !ok {
				_write_err_line(io_ctx.stderr, "error: failed to resolve path '", raw_arg, "'")
				return .IO_Error
			}
			defer if owned {
				delete(resolved, allocator)
			}

			if !os.exists(resolved) {
				_write_err_line(io_ctx.stderr, "error: path not found: '", raw_arg, "'")
				return .Usage_Or_Config
			}

			if os.is_directory(resolved) {
				cache_rel := cfg.workspace.cache_dir if len(cfg.workspace.cache_dir) > 0 else config.DEFAULT_WORKSPACE_CACHE_DIR
				skip_dirs := [1]string{cache_rel}
				wres, werr := workspace.walk_workspace(workspace.Walk_Options{
					root_dir          = resolved,
					project_root      = cfg.project_root,
					ignore            = cfg.workspace.ignore,
					skip_rel_dirs     = skip_dirs[:],
					respect_gitignore = cfg.workspace.respect_gitignore,
				}, allocator)
				if werr != .None {
					_write_err_line(io_ctx.stderr, "error: failed to walk directory '", raw_arg, "'")
					return .Usage_Or_Config if werr == .Invalid_Glob else .IO_Error
				}
				defer workspace.walk_result_destroy(&wres)

				for entry in wres.entries {
					rel_to_proj := _rel_or_orig_path(norm_root, entry.abs_path)
					if !_is_checkable_kind(cfg, rel_to_proj, entry.kind) {
						continue
					}
					if _, dup := seen[entry.abs_path]; dup {
						continue
					}
					cloned, c_err := strings.clone(entry.abs_path, allocator)
					if c_err != .None {
						_write_err_line(io_ctx.stderr, "error: out of memory")
						return .IO_Error
					}
					seen[cloned] = {}
					if _, a_err := append(&root_files, cloned); a_err != .None {
						delete(cloned, allocator)
						_write_err_line(io_ctx.stderr, "error: out of memory")
						return .IO_Error
					}
				}
			} else {
				abs_p, abs_err := os.get_absolute_path(resolved, allocator)
				if abs_err != nil {
					_write_err_line(io_ctx.stderr, "error: failed to resolve absolute path for '", raw_arg, "'")
					return .IO_Error
				}
				if _, dup := seen[abs_p]; dup {
					delete(abs_p, allocator)
					continue
				}
				seen[abs_p] = {}
				if _, a_err := append(&root_files, abs_p); a_err != .None {
					delete(abs_p, allocator)
					_write_err_line(io_ctx.stderr, "error: out of memory")
					return .IO_Error
				}
			}
		}

		if len(root_files) == 0 {
			if collector != nil {
				return .Ok
			}
			return _emit_zero_files_ok(io_ctx.stdout, json_mode)
		}

		// Discover per-package or explicit tsconfig.json so scoped checks (`mimir check <path>`)
		// inherit the exact Compiler_Options (`lib`, `types`, `paths`, `strict`, etc.) and ambient
		// `.d.ts` files (`env.d.ts`, `global.d.ts`, etc.) of the owning TypeScript project.
		ts_arena: arena.Arena
		ts_arena_inited := false
		defer if ts_arena_inited {
			arena.destroy(&ts_arena)
		}

		disc_cache: tsconfig.Tsconfig_Discovery_Cache
		defer tsconfig.tsconfig_discovery_cache_destroy(&disc_cache)

		ws_ambient_files, wa_err := make([dynamic]string, 0, 8, allocator)
		if wa_err != .None {
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return .IO_Error
		}
		defer {
			for p in ws_ambient_files {
				delete(p, allocator)
			}
			delete(ws_ambient_files)
		}

		loaded_tsconfig_opts := false
		if len(cfg.check.tsconfig) > 0 {
			ts_path, ts_owned, ts_ok := _resolve_path_from_dir(cfg.project_root, cfg.check.tsconfig, allocator)
			if !ts_ok {
				_write_err_line(io_ctx.stderr, "error: failed to resolve check.tsconfig path")
				return .IO_Error
			}
			defer if ts_owned {
				delete(ts_path, allocator)
			}
			if !os.is_file(ts_path) {
				_write_err_line(io_ctx.stderr, "error: tsconfig not found: '", ts_path, "'")
				_maybe_emit_subpackage_tsconfig_hint(io_ctx.stderr, cfg, root_files[:], extra_exts_buf[:extra_exts_len], allocator)
				return .Usage_Or_Config
			}
			abs_ts_path, abs_err := os.get_absolute_path(ts_path, allocator)
			if abs_err != nil {
				_write_err_line(io_ctx.stderr, "error: failed to resolve absolute tsconfig path")
				return .IO_Error
			}
			defer delete(abs_ts_path, allocator)

			if arena.init(&ts_arena, arena.Arena_Options{
				mode         = .Growing_VM,
				reserve_size = 256 * mem.Kilobyte,
			}) == nil {
				ts_arena_inited = true
				// Resolve solution-style referenced projects if present so scoped checks match
				// each positional file to its owning referenced project's Compiler_Options and
				// ambient `.d.ts` files instead of unconditionally picking `proj_cfgs[0]`.
				effective_ts_path := abs_ts_path
				ambient_ts_path := abs_ts_path
				if proj_cfgs, _ := tsconfig.collect_project_tsconfigs(&ts_arena, abs_ts_path, nil, {}, allocator); len(proj_cfgs) > 1 {
					if tsconfig.tsconfig_discovery_cache_init(&disc_cache, cfg.project_root, allocator, extra_exts_buf[:extra_exts_len]) {
						if sol_groups, sg_ok := _partition_files_by_solution_projects(
							&disc_cache,
							proj_cfgs,
							root_files[:],
							extra_exts_buf[:extra_exts_len],
							allocator,
						); sg_ok && len(sol_groups) > 0 {
							defer tsconfig.tsconfig_file_groups_destroy(sol_groups, allocator)
							if len(sol_groups) > 1 {
								return _run_multi_group_check(
									sol_groups,
									&disc_cache,
									true,
									cfg,
									load_cfg,
									norm_root,
									effective_threads,
									json_mode,
									collector,
									stats_out,
									io_ctx,
									allocator,
								)
							}
							if ts_cfg := tsconfig.tsconfig_discovery_cache_get(&disc_cache, sol_groups[0].tsconfig_path); ts_cfg != nil {
								load_cfg.options = ts_cfg.options
								if len(ts_cfg.config_dir) > 0 {
									load_cfg.base_dir = ts_cfg.config_dir
								}
								load_cfg.extra_ambient_paths = program.program_discover_ambient_dts_from_tsconfig(
									&disc_cache.ts_arena,
									sol_groups[0].tsconfig_path,
									{},
									allocator,
								)
								loaded_tsconfig_opts = true
							}
						}
					}
					if !loaded_tsconfig_opts {
						effective_ts_path = proj_cfgs[0]
					}
				} else if len(proj_cfgs) == 1 {
					effective_ts_path = proj_cfgs[0]
					ambient_ts_path = proj_cfgs[0]
				}
				if !loaded_tsconfig_opts {
					ts_res := tsconfig.load_tsconfig(&ts_arena, effective_ts_path)
					load_cfg.options = ts_res.config.options
					if len(ts_res.config.config_dir) > 0 {
						load_cfg.base_dir = ts_res.config.config_dir
					}
					loaded_tsconfig_opts = true

					load_cfg.extra_ambient_paths = program.program_discover_ambient_dts_from_tsconfig(
						&ts_arena,
						ambient_ts_path,
						{},
						allocator,
					)
				}
			}
		} else {
			// Auto-discover owning ancestor `tsconfig.json` per target file within `project_root`
			// (supporting monorepos with no root `tsconfig.json` and per-package `apps/*/tsconfig.json`).
			if tsconfig.tsconfig_discovery_cache_init(&disc_cache, cfg.project_root, allocator, extra_exts_buf[:extra_exts_len]) {
				groups, grp_ok := tsconfig.partition_files_by_tsconfig_cached(&disc_cache, root_files[:], allocator)
				if grp_ok {
					defer tsconfig.tsconfig_file_groups_destroy(groups, allocator)
					if len(groups) > 1 {
						return _run_multi_group_check(
							groups,
							&disc_cache,
							true,
							cfg,
							load_cfg,
							norm_root,
							effective_threads,
							json_mode,
							collector,
							stats_out,
							io_ctx,
							allocator,
						)
					}
					if len(groups) == 1 && len(groups[0].tsconfig_path) > 0 {
						if ts_cfg := tsconfig.tsconfig_discovery_cache_get(&disc_cache, groups[0].tsconfig_path); ts_cfg != nil {
							load_cfg.options = ts_cfg.options
							if len(ts_cfg.config_dir) > 0 {
								load_cfg.base_dir = ts_cfg.config_dir
							}
							load_cfg.extra_ambient_paths = program.program_discover_ambient_dts_from_tsconfig(
								&disc_cache.ts_arena,
								groups[0].tsconfig_path,
								{},
								allocator,
							)
							loaded_tsconfig_opts = true
						}
					}
				}
			}

			if !loaded_tsconfig_opts {
				// No ancestor `tsconfig.json` matched: include workspace `.d.ts`/`.d.mts`/`.d.cts` files as ambient type defs.
				cache_rel := cfg.workspace.cache_dir if len(cfg.workspace.cache_dir) > 0 else config.DEFAULT_WORKSPACE_CACHE_DIR
				skip_dirs := [1]string{cache_rel}
				wres, werr := workspace.walk_workspace(workspace.Walk_Options{
					root_dir          = cfg.project_root,
					include           = cfg.workspace.include,
					ignore            = cfg.workspace.ignore,
					skip_rel_dirs     = skip_dirs[:],
					respect_gitignore = cfg.workspace.respect_gitignore,
				}, allocator)
				if werr == .None {
					defer workspace.walk_result_destroy(&wres)
					for entry in wres.entries {
						if entry.kind != .D_TS && !program.is_declaration_file_path(entry.abs_path) {
							continue
						}
						if _, dup := seen[entry.abs_path]; dup {
							continue
						}
						if cloned, c_err := strings.clone(entry.abs_path, allocator); c_err == .None {
							if _, a_err := append(&ws_ambient_files, cloned); a_err != .None {
								delete(cloned, allocator)
							}
						}
					}
					load_cfg.extra_ambient_paths = ws_ambient_files[:]
				}
			}
		}
		if !loaded_tsconfig_opts {
			load_cfg.options = tsconfig.default_compiler_options()
			if cfg.check.jsx {
				load_cfg.options.jsx = .Preserve
				load_cfg.options.present += {.Jsx}
			}
		}
		load_cfg.options.skip_lib_check = cfg.check.skip_lib_check
		load_cfg.options.present += {.Skip_Lib_Check}

		group_lib_dir, group_lib_owned := _resolve_group_lib_dir(cfg, load_cfg.base_dir, norm_root, load_cfg.lib_dir, allocator)
		defer if group_lib_owned {
			delete(group_lib_dir, allocator)
		}
		load_cfg.lib_dir = group_lib_dir

		if cfg.check.astro {
			astro_root := load_cfg.base_dir if len(load_cfg.base_dir) > 0 else cfg.project_root
			uses_astro := astro_check.workspace_uses_astro(astro_root, root_files[:], allocator)
			if !uses_astro && len(cfg.project_root) > 0 && cfg.project_root != astro_root {
				uses_astro = astro_check.workspace_uses_astro(cfg.project_root, root_files[:], allocator)
			}
			if uses_astro {
				ambient_buf[ambient_len] = program.Memory_File{
					path    = astro_check.ASTRO_PRELUDE_PATH,
					content = astro_check.ASTRO_PRELUDE_DTS,
				}
				ambient_len += 1
				load_cfg.extra_ambient_sources = ambient_buf[:ambient_len]
			}
		}

		prog, _ = program.program_load_files(root_files[:], load_cfg, allocator)
	} else if len(cfg.check.tsconfig) > 0 {
		ts_path, ts_owned, ts_ok := _resolve_path_from_dir(cfg.project_root, cfg.check.tsconfig, allocator)
		if !ts_ok {
			_write_err_line(io_ctx.stderr, "error: failed to resolve check.tsconfig path")
			return .IO_Error
		}
		defer if ts_owned {
			delete(ts_path, allocator)
		}

		if !os.is_file(ts_path) {
			_write_err_line(io_ctx.stderr, "error: tsconfig not found: '", ts_path, "'")
			_maybe_emit_subpackage_tsconfig_hint(io_ctx.stderr, cfg, nil, extra_exts_buf[:extra_exts_len], allocator)
			return .Usage_Or_Config
		}

		abs_ts_path, abs_err := os.get_absolute_path(ts_path, allocator)
		if abs_err != nil {
			_write_err_line(io_ctx.stderr, "error: failed to resolve absolute tsconfig path")
			return .IO_Error
		}
		defer delete(abs_ts_path, allocator)

		// Discover referenced project tsconfigs (handles solution-style `"files": []` + `"references"`).
		ts_arena: arena.Arena
		if a_err := arena.init(&ts_arena, arena.Arena_Options{
			mode         = .Growing_VM,
			reserve_size = 256 * mem.Kilobyte,
		}); a_err != nil {
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return .IO_Error
		}
		defer arena.destroy(&ts_arena)

		ts_diag_bag: diag.Diag_Bag
		if d_err := diag.bag_init(&ts_diag_bag, diag.Bag_Options{unlimited = true}, allocator); d_err != .None {
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return .IO_Error
		}
		defer diag.bag_destroy(&ts_diag_bag)

		project_configs, ts_has_errors := tsconfig.collect_project_tsconfigs(
			&ts_arena,
			abs_ts_path,
			&ts_diag_bag,
			{},
			allocator,
		)

		// Merge only `skip_lib_check` onto tsconfig's Compiler_Options without clobbering other fields.
		load_cfg.options.skip_lib_check = cfg.check.skip_lib_check
		load_cfg.options.present = {.Skip_Lib_Check}

		if cfg.check.astro {
			ts_dir := _dir_of_path(abs_ts_path)
			uses_astro := astro_check.workspace_uses_astro(cfg.project_root, nil, allocator)
			if !uses_astro && len(ts_dir) > 0 && ts_dir != cfg.project_root {
				uses_astro = astro_check.workspace_uses_astro(ts_dir, nil, allocator)
			}
			if uses_astro {
				ambient_buf[ambient_len] = program.Memory_File{
					path    = astro_check.ASTRO_PRELUDE_PATH,
					content = astro_check.ASTRO_PRELUDE_DTS,
				}
				ambient_len += 1
				load_cfg.extra_ambient_sources = ambient_buf[:ambient_len]
			}
		}

		if len(project_configs) == 1 && !ts_has_errors {
			// Fast single-project path (including a solution tsconfig with a single concrete reference).
			single_cfg := load_cfg
			single_cfg.base_dir = ""
			sub_dir := _dir_of_path(project_configs[0])
			single_lib_dir, single_lib_owned := _resolve_group_lib_dir(cfg, sub_dir, norm_root, single_cfg.lib_dir, allocator)
			defer if single_lib_owned {
				delete(single_lib_dir, allocator)
			}
			single_cfg.lib_dir = single_lib_dir
			single_ambient_buf: [4]program.Memory_File
			if cfg.check.astro && !_has_astro_prelude(single_cfg.extra_ambient_sources) {
				if len(sub_dir) > 0 && astro_check.workspace_uses_astro(sub_dir, nil, allocator) {
					n_amb := copy(single_ambient_buf[:], single_cfg.extra_ambient_sources)
					if n_amb < len(single_ambient_buf) {
						single_ambient_buf[n_amb] = program.Memory_File{
							path    = astro_check.ASTRO_PRELUDE_PATH,
							content = astro_check.ASTRO_PRELUDE_DTS,
						}
						single_cfg.extra_ambient_sources = single_ambient_buf[:n_amb + 1]
					}
				}
			}
			prog, _ = program.program_load_from_tsconfig(project_configs[0], single_cfg, allocator)
		} else {
			return _run_multi_project_check(
				project_configs,
				abs_ts_path,
				&ts_diag_bag,
				cfg,
				load_cfg,
				norm_root,
				effective_threads,
				json_mode,
				collector,
				stats_out,
				io_ctx,
				allocator,
			)
		}
	} else {
		// Workspace-walk mode (`check.tsconfig == ""`).
		cache_rel := cfg.workspace.cache_dir if len(cfg.workspace.cache_dir) > 0 else config.DEFAULT_WORKSPACE_CACHE_DIR
		skip_dirs := [1]string{cache_rel}
		wres, werr := workspace.walk_workspace(workspace.Walk_Options{
			root_dir          = cfg.project_root,
			include           = cfg.workspace.include,
			ignore            = cfg.workspace.ignore,
			skip_rel_dirs     = skip_dirs[:],
			respect_gitignore = cfg.workspace.respect_gitignore,
		}, allocator)
		if werr != .None {
			_write_err_line(io_ctx.stderr, "error: failed to walk workspace root '", cfg.project_root, "'")
			return .Usage_Or_Config if werr == .Invalid_Glob else .IO_Error
		}
		defer workspace.walk_result_destroy(&wres)

		root_files, rf_err := make([dynamic]string, 0, len(wres.entries), allocator)
		if rf_err != .None {
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return .IO_Error
		}
		defer delete(root_files)

		for entry in wres.entries {
			if !_is_checkable_kind(cfg, entry.rel_path, entry.kind) {
				continue
			}
			if _, a_err := append(&root_files, entry.abs_path); a_err != .None {
				_write_err_line(io_ctx.stderr, "error: out of memory")
				return .IO_Error
			}
		}

		if len(root_files) == 0 {
			if collector != nil {
				return .Ok
			}
			return _emit_zero_files_ok(io_ctx.stdout, json_mode)
		}

		disc_cache: tsconfig.Tsconfig_Discovery_Cache
		defer tsconfig.tsconfig_discovery_cache_destroy(&disc_cache)

		loaded_tsconfig_opts := false
		if tsconfig.tsconfig_discovery_cache_init(&disc_cache, cfg.project_root, allocator, extra_exts_buf[:extra_exts_len]) {
			groups, grp_ok := tsconfig.partition_files_by_tsconfig_cached(&disc_cache, root_files[:], allocator)
			if grp_ok {
				defer tsconfig.tsconfig_file_groups_destroy(groups, allocator)
				if len(groups) > 1 {
					return _run_multi_group_check(
						groups,
						&disc_cache,
						false,
						cfg,
						load_cfg,
						norm_root,
						effective_threads,
						json_mode,
						collector,
						stats_out,
						io_ctx,
						allocator,
					)
				}
				if len(groups) == 1 && len(groups[0].tsconfig_path) > 0 {
					if ts_cfg := tsconfig.tsconfig_discovery_cache_get(&disc_cache, groups[0].tsconfig_path); ts_cfg != nil {
						load_cfg.options = ts_cfg.options
						if len(ts_cfg.config_dir) > 0 {
							load_cfg.base_dir = ts_cfg.config_dir
						}
						load_cfg.extra_ambient_paths = program.program_discover_ambient_dts_from_tsconfig(
							&disc_cache.ts_arena,
							groups[0].tsconfig_path,
							{},
							allocator,
						)
						loaded_tsconfig_opts = true
					}
				}
			}
		}

		if !loaded_tsconfig_opts {
			load_cfg.options = tsconfig.default_compiler_options()
			if cfg.check.jsx {
				load_cfg.options.jsx = .Preserve
				load_cfg.options.present += {.Jsx}
			}
		}
		load_cfg.options.skip_lib_check = cfg.check.skip_lib_check
		load_cfg.options.present += {.Skip_Lib_Check}

		group_lib_dir, group_lib_owned := _resolve_group_lib_dir(cfg, load_cfg.base_dir, norm_root, load_cfg.lib_dir, allocator)
		defer if group_lib_owned {
			delete(group_lib_dir, allocator)
		}
		load_cfg.lib_dir = group_lib_dir

		if cfg.check.astro {
			astro_root := load_cfg.base_dir if len(load_cfg.base_dir) > 0 else cfg.project_root
			uses_astro := astro_check.workspace_uses_astro(astro_root, root_files[:], allocator)
			if !uses_astro && len(cfg.project_root) > 0 && cfg.project_root != astro_root {
				uses_astro = astro_check.workspace_uses_astro(cfg.project_root, root_files[:], allocator)
			}
			if uses_astro {
				ambient_buf[ambient_len] = program.Memory_File{
					path    = astro_check.ASTRO_PRELUDE_PATH,
					content = astro_check.ASTRO_PRELUDE_DTS,
				}
				ambient_len += 1
				load_cfg.extra_ambient_sources = ambient_buf[:ambient_len]
			}
		}

		prog, _ = program.program_load_files(root_files[:], load_cfg, allocator)
	}

	if prog == nil {
		_write_err_line(io_ctx.stderr, "error: failed to load program")
		return .IO_Error
	}

	// 5. Run parallel typechecker (merges prog.diags + all worker diagnostics into raw_diags).
	raw_diags: diag.Diag_Bag
	if diag.bag_init(&raw_diags, diag.Bag_Options{unlimited = true}, allocator) != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	defer diag.bag_destroy(&raw_diags)

	pool_opts := checker.DEFAULT_CHECK_POOL_OPTIONS
	pool_opts.worker_count = effective_threads
	_, stats := checker.check_program_parallel(prog, &raw_diags, pool_opts, allocator)

	// Fast path: zero diagnostics across program load and typecheck.
	if len(raw_diags.items) == 0 {
		if stats_out != nil {
			stats_out.files_checked = stats.files_checked
		}
		if collector != nil {
			return .Ok
		}
		return _emit_ok_summary(io_ctx.stdout, stats.files_checked, json_mode)
	}

	// 6. Remap `.svelte` / `.astro` spans, evaluate per-file [[overrides]] (`warnings_as_errors`), and dedup.
	sid_to_meta, sm_err := make(map[sp.Source_Id]int, max(16, len(prog.files)), allocator)
	if sm_err != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	defer delete(sid_to_meta)

	for meta, idx in prog.files {
		if meta.sf != nil && meta.sf.id != sp.SOURCE_ID_NONE {
			sid_to_meta[meta.sf.id] = idx
		}
	}

	final_diags: diag.Diag_Bag
	if diag.bag_init(&final_diags, diag.Bag_Options{unlimited = true}, allocator) != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	defer diag.bag_destroy(&final_diags)
	final_diags.owns_cloned_strings = true

	for d in raw_diags.items {
		cur := d
		// In scoped mode (`len(pos_paths) > 0`), suppress diagnostics originating from
		// auto-discovered ambient `.d.ts` files (loaded as `.Type_Def`) unless explicitly requested.
		if len(pos_paths) > 0 {
			if meta_idx, ok := sid_to_meta[cur.source_id]; ok {
				meta := prog.files[meta_idx]
				if meta.kind == .Type_Def && meta.is_declaration_file {
					continue
				}
			}
		}
		keep := true
		if cfg.check.svelte {
			cur, keep = svelte_check.svelte_remap_diag(prog, cur)
			if !keep {
				continue
			}
		}
		if cfg.check.astro {
			cur, keep = astro_check.astro_remap_diag(prog, cur)
			if !keep {
				continue
			}
		}

		// Evaluate global [check].warnings_as_errors + matching [[overrides]] rules.
		if cur.severity == .Warning {
			rel_path := ""
			if meta_idx, ok := sid_to_meta[cur.source_id]; ok {
				rel_path = _rel_or_orig_path(norm_root, prog.files[meta_idx].path)
			}
			if _effective_warnings_as_errors(cfg, rel_path) {
				cur.severity = .Error
			}
		}

		prev_len := len(final_diags.items)
		diag.bag_push(&final_diags, cur)
		if len(final_diags.items) > prev_len {
			stored := &final_diags.items[len(final_diags.items) - 1]
			for &lbl in stored.labels {
				if lbl_idx, ok := sid_to_meta[lbl.source_id]; ok {
					lbl_meta := prog.files[lbl_idx]
					if cfg.check.svelte && lbl_meta.user_data_host == .Svelte {
						if sfd, sfd_ok := svelte_check.svelte_file_data(prog, lbl_meta.file_id); sfd_ok {
							if orig_lbl, mapped := svelte_check.span_map_to_original(&sfd.span_map, lbl.span); mapped {
								lbl.span = orig_lbl
							}
						}
					} else if cfg.check.astro && lbl_meta.user_data_host == .Astro {
						if afd, afd_ok := astro_check.astro_file_data(prog, lbl_meta.file_id); afd_ok {
							if orig_lbl, mapped := astro_check.span_map_to_original(&afd.span_map, lbl.span); mapped {
								lbl.span = orig_lbl
							}
						}
					}
				}
			}
		}
	}

	diag.bag_sort_and_dedup(&final_diags)

	if stats_out != nil {
		stats_out.files_checked = stats.files_checked
		stats_out.error_count = int(final_diags.error_count)
		stats_out.warning_count = int(final_diags.warning_count)
	}

	if len(final_diags.items) == 0 {
		if collector != nil {
			return .Ok
		}
		return _emit_ok_summary(io_ctx.stdout, stats.files_checked, json_mode)
	}

	// 7. Build borrowed `[]source.Source_File` lookup slice with original host sources for exact file:line:col.
	sources, src_ok := _build_diag_sources(prog, &final_diags, sid_to_meta, norm_root, cfg.check.svelte, cfg.check.astro, allocator)
	if !src_ok {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	defer delete(sources, allocator)

	if collector != nil {
		if !_verify_collector_push_bag_multi(collector, .Check, &final_diags, sources, allocator) {
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return .IO_Error
		}
		return .Diag_Error if final_diags.error_count > 0 else .Ok
	}

	fmt_err := diag.format_bag_jsonl_multi(io_ctx.stdout, &final_diags, sources) if json_mode else diag.format_bag_compact_multi(io_ctx.stdout, &final_diags, sources)
	if fmt_err != .None {
		return .IO_Error
	}

	return .Diag_Error if final_diags.error_count > 0 else .Ok
}

// --- Internal Helpers ---

@(private = "file", require_results)
_emit_zero_files_ok :: proc(w: io.Writer, json_mode: bool) -> Exit_Code {
	return _emit_ok_summary(w, 0, json_mode)
}

@(private = "file", require_results)
_emit_ok_summary :: proc(w: io.Writer, files_checked: int, json_mode: bool) -> Exit_Code {
	if json_mode {
		return .Ok
	}
	num_buf: [24]u8 = ---
	num_str := strconv.write_int(num_buf[:], i64(files_checked), 10)
	if _write_str(w, "ok: checked ") != .None ||
		_write_str(w, num_str) != .None ||
		_write_str(w, " files (0 errors, 0 warnings)\n") != .None {
		return .IO_Error
	}
	return .Ok
}

@(private = "package", require_results)
_is_checkable_kind :: proc "contextless" (
	cfg: ^config.Config,
	rel_path: string,
	kind: workspace.File_Kind,
) -> bool {
	#partial switch kind {
	case .JS, .MJS, .CJS, .TS, .MTS, .CTS, .D_TS:
		return true
	case .JSX, .TSX:
		eff := _effective_check_flags(cfg, rel_path)
		return eff.jsx
	case .Svelte:
		eff := _effective_check_flags(cfg, rel_path)
		return eff.svelte
	case .Astro:
		eff := _effective_check_flags(cfg, rel_path)
		return eff.astro
	}
	return false
}

@(private = "file")
_Effective_Check_Flags :: struct {
	svelte:             bool,
	astro:              bool,
	jsx:                bool,
	warnings_as_errors: bool,
}

@(private = "file", require_results)
_effective_check_flags :: proc "contextless" (
	cfg: ^config.Config,
	rel_path: string,
) -> _Effective_Check_Flags {
	eff := _Effective_Check_Flags{
		svelte             = cfg.check.svelte,
		astro              = cfg.check.astro,
		jsx                = cfg.check.jsx,
		warnings_as_errors = cfg.check.warnings_as_errors,
	}
	if len(cfg.overrides) == 0 || len(rel_path) == 0 {
		return eff
	}
	for rule in cfg.overrides {
		if !rule.has_check {
			continue
		}
		if !_override_matches_path(rule.files, rel_path) {
			continue
		}
		if rule.check.has_svelte {
			eff.svelte = rule.check.svelte
		}
		if rule.check.has_astro {
			eff.astro = rule.check.astro
		}
		if rule.check.has_jsx {
			eff.jsx = rule.check.jsx
		}
		if rule.check.has_warnings_as_errors {
			eff.warnings_as_errors = rule.check.warnings_as_errors
		}
	}
	return eff
}

@(private = "file", require_results)
_effective_warnings_as_errors :: proc "contextless" (
	cfg: ^config.Config,
	rel_path: string,
) -> bool {
	return _effective_check_flags(cfg, rel_path).warnings_as_errors
}

@(private = "file", require_results)
_override_matches_path :: proc "contextless" (globs: []string, rel_path: string) -> bool {
	for pat in globs {
		if workspace.glob_match(pat, rel_path) {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_normalize_dir_slashes :: proc(dir: string, allocator: mem.Allocator) -> (norm: string, owned: bool) {
	if len(dir) == 0 {
		return "", false
	}
	has_backslash := false
	for i in 0 ..< len(dir) {
		if dir[i] == '\\' {
			has_backslash = true
			break
		}
	}
	if !has_backslash {
		end := len(dir)
		for end > 1 && dir[end - 1] == '/' {
			end -= 1
		}
		return dir[:end], false
	}
	buf, err := make([]u8, len(dir), allocator)
	if err != .None {
		return dir, false
	}
	for i in 0 ..< len(dir) {
		buf[i] = '/' if dir[i] == '\\' else dir[i]
	}
	end := len(buf)
	for end > 1 && buf[end - 1] == '/' {
		end -= 1
	}
	return string(buf[:end]), true
}

@(private = "file", require_results)
_dir_of_path :: proc "contextless" (path: string) -> string {
	for i := len(path) - 1; i >= 0; i -= 1 {
		if path[i] == '/' || path[i] == '\\' {
			return path[:i]
		}
	}
	return ""
}

@(private = "file", require_results)
_has_astro_prelude :: proc "contextless" (ambients: []program.Memory_File) -> bool {
	for a in ambients {
		if a.path == astro_check.ASTRO_PRELUDE_PATH {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_rel_to_dir :: proc "contextless" (base_dir, path: string) -> (rel: string, under: bool) {
	if len(base_dir) == 0 || len(path) == 0 {
		return "", false
	}
	if base_dir == "/" {
		if path[0] == '/' && len(path) > 1 {
			return path[1:], true
		}
		return "", false
	}
	if len(path) > len(base_dir) + 1 && path[:len(base_dir)] == base_dir && path[len(base_dir)] == '/' {
		return path[len(base_dir) + 1:], true
	}
	return "", false
}

// Partition scoped positional `files` across referenced projects of a solution-style
// `tsconfig.json` by matching each file against each referenced project's `files`/`include`/`exclude`.
// Any file matching none of the referenced projects falls back to `proj_cfgs[0]`.
@(private = "file", require_results)
_partition_files_by_solution_projects :: proc(
	disc_cache: ^tsconfig.Tsconfig_Discovery_Cache,
	proj_cfgs: []string,
	files: []string,
	extra_exts: []string,
	allocator: mem.Allocator,
) -> (
	groups: []tsconfig.Tsconfig_File_Group,
	ok: bool,
) {
	if disc_cache == nil || len(proj_cfgs) == 0 || len(files) == 0 {
		return nil, false
	}

	out, o_err := make([dynamic]tsconfig.Tsconfig_File_Group, 0, min(len(proj_cfgs), len(files)), allocator)
	if o_err != .None {
		return nil, false
	}
	ts_to_idx, m_err := make(map[string]int, len(proj_cfgs), allocator)
	if m_err != .None {
		delete(out)
		return nil, false
	}
	defer delete(ts_to_idx)

	for f in files {
		norm_f, nf_owned := _normalize_dir_slashes(f, allocator)
		defer if nf_owned {
			delete(norm_f, allocator)
		}

		matched_ts := ""
		for proj_ts in proj_cfgs {
			ts_cfg := tsconfig.tsconfig_discovery_cache_get(disc_cache, proj_ts)
			if ts_cfg == nil {
				continue
			}
			norm_dir, nd_owned := _normalize_dir_slashes(ts_cfg.config_dir, allocator)
			defer if nd_owned {
				delete(norm_dir, allocator)
			}
			rel_to_cfg, under_cfg := _rel_to_dir(norm_dir, norm_f)
			if !under_cfg && !ts_cfg.has_files && !ts_cfg.has_include {
				continue
			}
			match_target := rel_to_cfg if under_cfg else norm_f
			if tsconfig.tsconfig_matches_file_with_extensions(ts_cfg, match_target, extra_exts) {
				matched_ts = proj_ts
				break
			}
		}
		if len(matched_ts) == 0 {
			matched_ts = proj_cfgs[0]
		}

		gidx, found := ts_to_idx[matched_ts]
		if !found {
			g_files, gf_err := make([dynamic]string, 0, 4, allocator)
			if gf_err != .None {
				tsconfig.tsconfig_file_groups_destroy(out[:], allocator)
				return nil, false
			}
			cloned_ts, c_err := strings.clone(matched_ts, allocator)
			if c_err != .None {
				delete(g_files)
				tsconfig.tsconfig_file_groups_destroy(out[:], allocator)
				return nil, false
			}
			gidx = len(out)
			if _, a_err := append(&out, tsconfig.Tsconfig_File_Group{
				tsconfig_path = cloned_ts,
				files         = g_files,
			}); a_err != .None {
				delete(cloned_ts, allocator)
				delete(g_files)
				tsconfig.tsconfig_file_groups_destroy(out[:], allocator)
				return nil, false
			}
			ts_to_idx[cloned_ts] = gidx
		}
		if _, f_err := append(&out[gidx].files, f); f_err != .None {
			tsconfig.tsconfig_file_groups_destroy(out[:], allocator)
			return nil, false
		}
	}

	return out[:], true
}

@(private = "file", require_results)
_rel_or_orig_path :: proc "contextless" (norm_root: string, path: string) -> string {
	if len(norm_root) > 0 && norm_root != "/" && len(path) > len(norm_root) + 1 {
		if path[:len(norm_root)] == norm_root && path[len(norm_root)] == '/' {
			return path[len(norm_root) + 1:]
		}
	}
	return path
}

@(private = "file", require_results)
_build_diag_sources :: proc(
	prog: ^program.Program,
	bag: ^diag.Diag_Bag,
	sid_to_meta: map[sp.Source_Id]int,
	norm_root: string,
	use_svelte: bool,
	use_astro: bool,
	allocator: mem.Allocator,
) -> (
	[]source.Source_File,
	bool,
) {
	seen_sids, s_err := make(map[sp.Source_Id]struct{}, 16, allocator)
	if s_err != .None {
		return nil, false
	}
	defer delete(seen_sids)

	for d in bag.items {
		if d.source_id != sp.SOURCE_ID_NONE {
			seen_sids[d.source_id] = {}
		}
		for lbl in d.labels {
			if lbl.source_id != sp.SOURCE_ID_NONE {
				seen_sids[lbl.source_id] = {}
			}
		}
	}

	if len(seen_sids) == 0 {
		return nil, true
	}

	out, o_err := make([dynamic]source.Source_File, 0, len(seen_sids), allocator)
	if o_err != .None {
		return nil, false
	}

	for sid in seen_sids {
		meta_idx, found := sid_to_meta[sid]
		if !found {
			continue
		}
		meta := prog.files[meta_idx]
		if meta.sf == nil {
			continue
		}

		orig_path := meta.sf.path
		orig_text := meta.sf.text
		if use_svelte && meta.user_data_host == .Svelte && meta.user_data != nil {
			if spath, stext, ok := svelte_check.svelte_original_source(prog, sid); ok {
				orig_path = spath
				orig_text = stext
			}
		} else if use_astro && meta.user_data_host == .Astro && meta.user_data != nil {
			if apath, atext, ok := astro_check.astro_original_source(prog, sid); ok {
				orig_path = apath
				orig_text = atext
			}
		}

		disp_path := _rel_or_orig_path(norm_root, orig_path)
		sf_view, sf_err := source.from_string(sid, disp_path, orig_text, meta.sf.desc)
		if sf_err != nil {
			continue
		}
		if _, app_err := append(&out, sf_view); app_err != .None {
			delete(out)
			return nil, false
		}
	}

	return out[:], true
}

@(private = "file")
_Multi_Project_State :: struct {
	diag_arena:         arena.Arena,
	final_diags:        diag.Diag_Bag,
	path_to_global_sid: map[string]sp.Source_Id,
	global_sources:     [dynamic]source.Source_File,
	seen_checked_files: map[string]struct{},
	next_sid:           u32,
	norm_root:          string,
	use_svelte:         bool,
	use_astro:          bool,
}

@(private = "file", require_results)
_intern_global_source :: proc(
	st: ^_Multi_Project_State,
	orig_path: string,
	orig_text: string,
	desc: source.Source_Descriptor,
) -> (sp.Source_Id, bool) {
	if existing, ok := st.path_to_global_sid[orig_path]; ok {
		return existing, true
	}
	sid := sp.Source_Id(st.next_sid)
	st.next_sid += 1

	key_path, k_err := arena.alloc_string(&st.diag_arena, orig_path)
	if k_err != nil {
		return sp.SOURCE_ID_NONE, false
	}
	disp_path := _rel_or_orig_path(st.norm_root, key_path)
	cloned_text, t_err := arena.alloc_string(&st.diag_arena, orig_text)
	if t_err != nil {
		return sp.SOURCE_ID_NONE, false
	}

	sf_view, sf_err := source.from_string(sid, disp_path, cloned_text, desc)
	if sf_err != nil {
		return sp.SOURCE_ID_NONE, false
	}
	if _, app_err := append(&st.global_sources, sf_view); app_err != .None {
		return sp.SOURCE_ID_NONE, false
	}
	st.path_to_global_sid[key_path] = sid
	return sid, true
}

@(private = "file", require_results)
_resolve_subprog_global_sid :: proc(
	st: ^_Multi_Project_State,
	prog: ^program.Program,
	sid_to_meta: map[sp.Source_Id]int,
	local_sid: sp.Source_Id,
) -> (sp.Source_Id, bool) {
	if local_sid == sp.SOURCE_ID_NONE {
		return sp.SOURCE_ID_NONE, true
	}
	meta_idx, found := sid_to_meta[local_sid]
	if !found {
		return sp.SOURCE_ID_NONE, true
	}
	meta := prog.files[meta_idx]
	if meta.sf == nil {
		return sp.SOURCE_ID_NONE, true
	}

	orig_path := meta.sf.path
	orig_text := meta.sf.text
	if st.use_svelte && meta.user_data_host == .Svelte && meta.user_data != nil {
		if spath, stext, ok := svelte_check.svelte_original_source(prog, local_sid); ok {
			orig_path = spath
			orig_text = stext
		}
	} else if st.use_astro && meta.user_data_host == .Astro && meta.user_data != nil {
		if apath, atext, ok := astro_check.astro_original_source(prog, local_sid); ok {
			orig_path = apath
			orig_text = atext
		}
	}
	return _intern_global_source(st, orig_path, orig_text, meta.sf.desc)
}

@(private = "file", require_results)
_check_loaded_subprogram :: proc(
	st: ^_Multi_Project_State,
	sub_prog: ^program.Program,
	scoped_mode: bool,
	cfg: ^config.Config,
	pool_opts: checker.Check_Pool_Options,
	allocator: mem.Allocator,
) -> bool {
	// Record every unique checkable file in this subprogram for accurate summary count.
	for meta in sub_prog.files {
		if meta.kind == .Lib || meta.prog == nil {
			continue
		}
		if sub_prog.options.skip_lib_check && (meta.is_declaration_file || meta.is_external_lib) {
			continue
		}
		if _, seen := st.seen_checked_files[meta.path]; !seen {
			if key, k_err := arena.alloc_string(&st.diag_arena, meta.path); k_err == nil {
				st.seen_checked_files[key] = {}
			}
		}
	}

	sub_raw_diags: diag.Diag_Bag
	if diag.bag_init(&sub_raw_diags, diag.Bag_Options{unlimited = true}, allocator) != .None {
		return false
	}
	defer diag.bag_destroy(&sub_raw_diags)

	_, _ = checker.check_program_parallel(sub_prog, &sub_raw_diags, pool_opts, allocator)
	if len(sub_raw_diags.items) == 0 {
		return true
	}

	sid_to_meta, sm_err := make(map[sp.Source_Id]int, max(16, len(sub_prog.files)), allocator)
	if sm_err != .None {
		return false
	}
	defer delete(sid_to_meta)

	for meta, idx in sub_prog.files {
		if meta.sf != nil && meta.sf.id != sp.SOURCE_ID_NONE {
			sid_to_meta[meta.sf.id] = idx
		}
	}

	for d in sub_raw_diags.items {
		cur := d
		// In scoped mode (`len(pos_paths) > 0`), suppress diagnostics originating from
		// auto-discovered ambient `.d.ts` files (loaded as `.Type_Def`) unless explicitly requested.
		if scoped_mode {
			if meta_idx, ok := sid_to_meta[cur.source_id]; ok {
				meta := sub_prog.files[meta_idx]
				if meta.kind == .Type_Def && meta.is_declaration_file {
					continue
				}
			}
		}
		keep := true
		if cfg.check.svelte {
			cur, keep = svelte_check.svelte_remap_diag(sub_prog, cur)
			if !keep {
				continue
			}
		}
		if cfg.check.astro {
			cur, keep = astro_check.astro_remap_diag(sub_prog, cur)
			if !keep {
				continue
			}
		}

		if cur.severity == .Warning {
			rel_path := ""
			if meta_idx, ok := sid_to_meta[cur.source_id]; ok {
				rel_path = _rel_or_orig_path(st.norm_root, sub_prog.files[meta_idx].path)
			}
			if _effective_warnings_as_errors(cfg, rel_path) {
				cur.severity = .Error
			}
		}

		global_sid, gs_ok := _resolve_subprog_global_sid(st, sub_prog, sid_to_meta, cur.source_id)
		if !gs_ok {
			return false
		}
		cur.source_id = global_sid

		prev_len := len(st.final_diags.items)
		diag.bag_push(&st.final_diags, cur)
		if len(st.final_diags.items) > prev_len {
			stored := &st.final_diags.items[len(st.final_diags.items) - 1]
			for &lbl in stored.labels {
				orig_lbl_sid := lbl.source_id
				if lbl_idx, ok := sid_to_meta[orig_lbl_sid]; ok {
					lbl_meta := sub_prog.files[lbl_idx]
					if cfg.check.svelte && lbl_meta.user_data_host == .Svelte {
						if sfd, sfd_ok := svelte_check.svelte_file_data(sub_prog, lbl_meta.file_id); sfd_ok {
							if orig_lbl, mapped := svelte_check.span_map_to_original(&sfd.span_map, lbl.span); mapped {
								lbl.span = orig_lbl
							}
						}
					} else if cfg.check.astro && lbl_meta.user_data_host == .Astro {
						if afd, afd_ok := astro_check.astro_file_data(sub_prog, lbl_meta.file_id); afd_ok {
							if orig_lbl, mapped := astro_check.span_map_to_original(&afd.span_map, lbl.span); mapped {
								lbl.span = orig_lbl
							}
						}
					}
				}
				lbl_global_sid, lgs_ok := _resolve_subprog_global_sid(st, sub_prog, sid_to_meta, orig_lbl_sid)
				if !lgs_ok {
					return false
				}
				lbl.source_id = lbl_global_sid
			}
		}
	}

	return true
}

@(private = "file", require_results)
_resolve_group_lib_dir :: proc(
	cfg: ^config.Config,
	group_dir: string,
	norm_root: string,
	root_lib_dir: string,
	allocator: mem.Allocator,
) -> (
	lib_dir: string,
	owned: bool,
) {
	if len(cfg.check.lib_dir) == 0 && len(group_dir) > 0 && group_dir != norm_root && group_dir != cfg.project_root {
		if nm_lib, ok := libs.detect_node_modules_lib_dir(group_dir, allocator); ok {
			return nm_lib, true
		}
	}
	return root_lib_dir, false
}

@(private = "file")
_Lib_Cache_Pool :: struct {
	caches:      map[string]^libs.Lib_Cache,
	allocator:   mem.Allocator,
	initialized: bool,
}

@(private = "file", require_results)
_lib_cache_pool_init :: proc(pool: ^_Lib_Cache_Pool, allocator: mem.Allocator) -> bool {
	m, err := make(map[string]^libs.Lib_Cache, 4, allocator)
	if err != .None {
		return false
	}
	pool.caches = m
	pool.allocator = allocator
	pool.initialized = true
	return true
}

@(private = "file")
_lib_cache_pool_destroy :: proc(pool: ^_Lib_Cache_Pool) {
	if pool == nil || !pool.initialized {
		return
	}
	for k, c in pool.caches {
		if c != nil {
			libs.cache_destroy(c)
			free(c, pool.allocator)
		}
		if len(k) > 0 {
			delete(k, pool.allocator)
		}
	}
	delete(pool.caches)
	pool^ = {}
}

@(private = "file", require_results)
_lib_cache_pool_get :: proc(
	pool: ^_Lib_Cache_Pool,
	lib_dir: string,
	use_embedded_libs: bool,
	use_builtin_prelude: bool,
) -> ^libs.Lib_Cache {
	if pool == nil || !pool.initialized {
		return nil
	}
	if len(lib_dir) == 0 && !use_embedded_libs && !use_builtin_prelude {
		return nil
	}
	if existing, ok := pool.caches[lib_dir]; ok {
		return existing
	}
	c, n_err := new(libs.Lib_Cache, pool.allocator)
	if n_err != .None || c == nil {
		return nil
	}
	if libs.cache_init(c, libs.Lib_Cache_Options{
		lib_dir           = lib_dir,
		use_embedded_libs = use_embedded_libs,
		lazy_dts_bodies   = true,
	}, pool.allocator) != nil {
		free(c, pool.allocator)
		return nil
	}
	key := ""
	if len(lib_dir) > 0 {
		cloned, c_err := strings.clone(lib_dir, pool.allocator)
		if c_err != .None {
			libs.cache_destroy(c)
			free(c, pool.allocator)
			return nil
		}
		key = cloned
	}
	pool.caches[key] = c
	return c
}

@(private = "file")
_maybe_emit_subpackage_tsconfig_hint :: proc(
	stderr: io.Writer,
	cfg: ^config.Config,
	known_files: []string,
	extra_exts: []string,
	allocator: mem.Allocator,
) {
	if cfg.check.tsconfig != "tsconfig.json" {
		return
	}
	if len(known_files) > 0 {
		if sample, found := tsconfig.find_any_subpackage_tsconfig(cfg.project_root, known_files, allocator, extra_exts); found {
			defer delete(sample, allocator)
			_write_err_line(
				stderr,
				"hint: found sub-package tsconfig (e.g. ",
				sample,
				"); set [check].tsconfig = \"\" for automatic per-package tsconfig discovery",
			)
		}
		return
	}

	cache_rel := cfg.workspace.cache_dir if len(cfg.workspace.cache_dir) > 0 else config.DEFAULT_WORKSPACE_CACHE_DIR
	skip_dirs := [1]string{cache_rel}
	wres, werr := workspace.walk_workspace(workspace.Walk_Options{
		root_dir          = cfg.project_root,
		include           = cfg.workspace.include,
		ignore            = cfg.workspace.ignore,
		skip_rel_dirs     = skip_dirs[:],
		respect_gitignore = cfg.workspace.respect_gitignore,
	}, allocator)
	if werr != .None {
		return
	}
	defer workspace.walk_result_destroy(&wres)

	walk_files, wf_err := make([dynamic]string, 0, len(wres.entries), allocator)
	if wf_err != .None {
		return
	}
	defer delete(walk_files)

	for entry in wres.entries {
		if _, a_err := append(&walk_files, entry.abs_path); a_err != .None {
			return
		}
	}
	if len(walk_files) == 0 {
		return
	}
	if sample, found := tsconfig.find_any_subpackage_tsconfig(cfg.project_root, walk_files[:], allocator, extra_exts); found {
		defer delete(sample, allocator)
		_write_err_line(
			stderr,
			"hint: found sub-package tsconfig (e.g. ",
			sample,
			"); set [check].tsconfig = \"\" for automatic per-package tsconfig discovery",
		)
	}
}

@(private = "file", require_results)
_check_one_referenced_project :: proc(
	st: ^_Multi_Project_State,
	sub_ts_path: string,
	cfg: ^config.Config,
	base_load_cfg: program.Load_Config,
	lib_pool: ^_Lib_Cache_Pool,
	pool_opts: checker.Check_Pool_Options,
	allocator: mem.Allocator,
) -> bool {
	sub_load_cfg := base_load_cfg
	sub_load_cfg.base_dir = ""
	sub_load_cfg.options.skip_lib_check = cfg.check.skip_lib_check
	sub_load_cfg.options.present = {.Skip_Lib_Check}

	sub_dir := _dir_of_path(sub_ts_path)
	sub_lib_dir, sub_lib_owned := _resolve_group_lib_dir(cfg, sub_dir, st.norm_root, base_load_cfg.lib_dir, allocator)
	defer if sub_lib_owned {
		delete(sub_lib_dir, allocator)
	}
	sub_load_cfg.lib_dir = sub_lib_dir
	if cache_ptr := _lib_cache_pool_get(lib_pool, sub_lib_dir, sub_load_cfg.use_embedded_libs, sub_load_cfg.use_builtin_prelude); cache_ptr != nil {
		sub_load_cfg.lib_cache = cache_ptr
	}

	sub_ambient_buf: [4]program.Memory_File
	if cfg.check.astro && !_has_astro_prelude(sub_load_cfg.extra_ambient_sources) {
		if len(sub_dir) > 0 && astro_check.workspace_uses_astro(sub_dir, nil, allocator) {
			n_amb := copy(sub_ambient_buf[:], sub_load_cfg.extra_ambient_sources)
			if n_amb < len(sub_ambient_buf) {
				sub_ambient_buf[n_amb] = program.Memory_File{
					path    = astro_check.ASTRO_PRELUDE_PATH,
					content = astro_check.ASTRO_PRELUDE_DTS,
				}
				sub_load_cfg.extra_ambient_sources = sub_ambient_buf[:n_amb + 1]
			}
		}
	}

	sub_prog, _ := program.program_load_from_tsconfig(sub_ts_path, sub_load_cfg, allocator)
	if sub_prog == nil {
		return false
	}
	defer program.program_destroy(sub_prog)

	return _check_loaded_subprogram(st, sub_prog, false, cfg, pool_opts, allocator)
}

@(private = "file", require_results)
_finalize_multi_project_output :: proc(
	st: ^_Multi_Project_State,
	json_mode: bool,
	collector: ^_Verify_Diag_Collector,
	stats_out: ^_Check_Run_Stats,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	diag.bag_sort_and_dedup(&st.final_diags)

	if stats_out != nil {
		stats_out.files_checked = len(st.seen_checked_files)
		stats_out.error_count = int(st.final_diags.error_count)
		stats_out.warning_count = int(st.final_diags.warning_count)
	}

	if len(st.final_diags.items) == 0 {
		if collector != nil {
			return .Ok
		}
		return _emit_ok_summary(io_ctx.stdout, len(st.seen_checked_files), json_mode)
	}

	if collector != nil {
		if !_verify_collector_push_bag_multi(collector, .Check, &st.final_diags, st.global_sources[:], allocator) {
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return .IO_Error
		}
		return .Diag_Error if st.final_diags.error_count > 0 else .Ok
	}

	fmt_err := diag.format_bag_jsonl_multi(io_ctx.stdout, &st.final_diags, st.global_sources[:]) if json_mode else diag.format_bag_compact_multi(io_ctx.stdout, &st.final_diags, st.global_sources[:])
	if fmt_err != .None {
		return .IO_Error
	}

	return .Diag_Error if st.final_diags.error_count > 0 else .Ok
}

@(private = "file", require_results)
_check_one_file_group :: proc(
	st: ^_Multi_Project_State,
	group: ^tsconfig.Tsconfig_File_Group,
	disc_cache: ^tsconfig.Tsconfig_Discovery_Cache,
	scoped_mode: bool,
	cfg: ^config.Config,
	base_load_cfg: program.Load_Config,
	lib_pool: ^_Lib_Cache_Pool,
	pool_opts: checker.Check_Pool_Options,
	allocator: mem.Allocator,
) -> bool {
	group_load_cfg := base_load_cfg

	group_dir := cfg.project_root
	if len(group.tsconfig_path) > 0 {
		ts_cfg := tsconfig.tsconfig_discovery_cache_get(disc_cache, group.tsconfig_path)
		if ts_cfg == nil {
			return false
		}
		group_load_cfg.options = ts_cfg.options
		if len(ts_cfg.config_dir) > 0 {
			group_load_cfg.base_dir = ts_cfg.config_dir
			group_dir = ts_cfg.config_dir
		}
		group_load_cfg.extra_ambient_paths = program.program_discover_ambient_dts_from_tsconfig(
			&disc_cache.ts_arena,
			group.tsconfig_path,
			{},
			allocator,
		)
	} else {
		group_load_cfg.options = tsconfig.default_compiler_options()
		if cfg.check.jsx {
			group_load_cfg.options.jsx = .Preserve
			group_load_cfg.options.present += {.Jsx}
		}
	}
	group_load_cfg.options.skip_lib_check = cfg.check.skip_lib_check
	group_load_cfg.options.present += {.Skip_Lib_Check}

	group_lib_dir, group_lib_owned := _resolve_group_lib_dir(cfg, group_dir, st.norm_root, base_load_cfg.lib_dir, allocator)
	defer if group_lib_owned {
		delete(group_lib_dir, allocator)
	}
	group_load_cfg.lib_dir = group_lib_dir
	if cache_ptr := _lib_cache_pool_get(lib_pool, group_lib_dir, group_load_cfg.use_embedded_libs, group_load_cfg.use_builtin_prelude); cache_ptr != nil {
		group_load_cfg.lib_cache = cache_ptr
	}

	group_ambient_buf: [4]program.Memory_File
	if cfg.check.astro && !_has_astro_prelude(group_load_cfg.extra_ambient_sources) {
		uses_astro := astro_check.workspace_uses_astro(group_dir, group.files[:], allocator)
		if !uses_astro && len(cfg.project_root) > 0 && cfg.project_root != group_dir {
			uses_astro = astro_check.workspace_uses_astro(cfg.project_root, group.files[:], allocator)
		}
		if uses_astro {
			n_amb := copy(group_ambient_buf[:], group_load_cfg.extra_ambient_sources)
			if n_amb < len(group_ambient_buf) {
				group_ambient_buf[n_amb] = program.Memory_File{
					path    = astro_check.ASTRO_PRELUDE_PATH,
					content = astro_check.ASTRO_PRELUDE_DTS,
				}
				group_load_cfg.extra_ambient_sources = group_ambient_buf[:n_amb + 1]
			}
		}
	}

	sub_prog, _ := program.program_load_files(group.files[:], group_load_cfg, allocator)
	if sub_prog == nil {
		return false
	}
	defer program.program_destroy(sub_prog)

	return _check_loaded_subprogram(st, sub_prog, scoped_mode, cfg, pool_opts, allocator)
}

@(private = "file", require_results)
_run_multi_group_check :: proc(
	groups: []tsconfig.Tsconfig_File_Group,
	disc_cache: ^tsconfig.Tsconfig_Discovery_Cache,
	scoped_mode: bool,
	cfg: ^config.Config,
	base_load_cfg: program.Load_Config,
	norm_root: string,
	effective_threads: int,
	json_mode: bool,
	collector: ^_Verify_Diag_Collector,
	stats_out: ^_Check_Run_Stats,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	st := _Multi_Project_State{
		next_sid   = u32(sp.SOURCE_ID_FIRST),
		norm_root  = norm_root,
		use_svelte = cfg.check.svelte,
		use_astro  = cfg.check.astro,
	}
	if a_err := arena.init(&st.diag_arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 512 * mem.Kilobyte,
	}); a_err != nil {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	defer arena.destroy(&st.diag_arena)

	if diag.bag_init(&st.final_diags, diag.Bag_Options{unlimited = true}, allocator) != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	defer diag.bag_destroy(&st.final_diags)
	st.final_diags.owns_cloned_strings = true

	pm, pm_err := make(map[string]sp.Source_Id, 16, allocator)
	if pm_err != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	st.path_to_global_sid = pm
	defer delete(st.path_to_global_sid)

	gs, gs_err := make([dynamic]source.Source_File, 0, 16, allocator)
	if gs_err != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	st.global_sources = gs
	defer delete(st.global_sources)

	sc, sc_err := make(map[string]struct{}, 32, allocator)
	if sc_err != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	st.seen_checked_files = sc
	defer delete(st.seen_checked_files)

	// Share per-lib_dir Lib_Cache instances across groups to avoid re-parsing lib.*.d.ts
	// while keeping distinct per-package node_modules lib dirs isolated.
	lib_pool: _Lib_Cache_Pool
	lib_pool_ptr: ^_Lib_Cache_Pool = nil
	if len(groups) > 1 && _lib_cache_pool_init(&lib_pool, allocator) {
		lib_pool_ptr = &lib_pool
	}
	defer _lib_cache_pool_destroy(lib_pool_ptr)

	pool_opts := checker.DEFAULT_CHECK_POOL_OPTIONS
	pool_opts.worker_count = effective_threads

	for &group in groups {
		if len(group.files) == 0 {
			continue
		}
		if !_check_one_file_group(&st, &group, disc_cache, scoped_mode, cfg, base_load_cfg, lib_pool_ptr, pool_opts, allocator) {
			_write_err_line(io_ctx.stderr, "error: failed to load program")
			return .IO_Error
		}
	}

	return _finalize_multi_project_output(&st, json_mode, collector, stats_out, io_ctx, allocator)
}

@(private = "file", require_results)
_run_multi_project_check :: proc(
	project_configs: []string,
	root_ts_path: string,
	ts_diag_bag: ^diag.Diag_Bag,
	cfg: ^config.Config,
	base_load_cfg: program.Load_Config,
	norm_root: string,
	effective_threads: int,
	json_mode: bool,
	collector: ^_Verify_Diag_Collector,
	stats_out: ^_Check_Run_Stats,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	st := _Multi_Project_State{
		next_sid   = u32(sp.SOURCE_ID_FIRST),
		norm_root  = norm_root,
		use_svelte = cfg.check.svelte,
		use_astro  = cfg.check.astro,
	}
	if a_err := arena.init(&st.diag_arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 512 * mem.Kilobyte,
	}); a_err != nil {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	defer arena.destroy(&st.diag_arena)

	if diag.bag_init(&st.final_diags, diag.Bag_Options{unlimited = true}, allocator) != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	defer diag.bag_destroy(&st.final_diags)
	st.final_diags.owns_cloned_strings = true

	pm, pm_err := make(map[string]sp.Source_Id, 16, allocator)
	if pm_err != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	st.path_to_global_sid = pm
	defer delete(st.path_to_global_sid)

	gs, gs_err := make([dynamic]source.Source_File, 0, 16, allocator)
	if gs_err != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	st.global_sources = gs
	defer delete(st.global_sources)

	sc, sc_err := make(map[string]struct{}, 32, allocator)
	if sc_err != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	st.seen_checked_files = sc
	defer delete(st.seen_checked_files)

	// Record tsconfig discovery errors (e.g. missing project reference target or empty-project root error).
	// Concrete child tsconfig errors are reported with exact file/line/col by `program_load_from_tsconfig`.
	if ts_diag_bag != nil && len(ts_diag_bag.items) > 0 {
		root_text_bytes, _ := os.read_entire_file(root_ts_path, allocator)
		defer delete(root_text_bytes, allocator)
		root_sid := sp.SOURCE_ID_NONE
		for d in ts_diag_bag.items {
			is_discovery_err := len(project_configs) == 0 ||
				d.tag == "tsconfig.reference_not_found" ||
				d.tag == "tsconfig.references_depth_limit" ||
				d.tag == "tsconfig.file_not_found"
			if !is_discovery_err {
				continue
			}
			if root_sid == sp.SOURCE_ID_NONE {
				rs_ok: bool
				root_sid, rs_ok = _intern_global_source(&st, root_ts_path, string(root_text_bytes), {})
				if !rs_ok {
					_write_err_line(io_ctx.stderr, "error: out of memory")
					return .IO_Error
				}
			}
			cur := d
			cur.source_id = root_sid
			diag.bag_push(&st.final_diags, cur)
		}
	}

	// Share per-lib_dir Lib_Cache instances across referenced projects to avoid re-parsing lib.*.d.ts.
	lib_pool: _Lib_Cache_Pool
	lib_pool_ptr: ^_Lib_Cache_Pool = nil
	if len(project_configs) > 1 && _lib_cache_pool_init(&lib_pool, allocator) {
		lib_pool_ptr = &lib_pool
	}
	defer _lib_cache_pool_destroy(lib_pool_ptr)

	pool_opts := checker.DEFAULT_CHECK_POOL_OPTIONS
	pool_opts.worker_count = effective_threads

	for sub_ts_path in project_configs {
		if !_check_one_referenced_project(&st, sub_ts_path, cfg, base_load_cfg, lib_pool_ptr, pool_opts, allocator) {
			_write_err_line(io_ctx.stderr, "error: failed to load referenced tsconfig project: '", sub_ts_path, "'")
			return .IO_Error
		}
	}

	return _finalize_multi_project_output(&st, json_mode, collector, stats_out, io_ctx, allocator)
}
