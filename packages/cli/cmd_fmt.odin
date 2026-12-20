#+vet explicit-allocators
package mimir_cli

import "core:io"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:sync"
import "core:thread"
import "core:unicode/utf8"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import ir "mimir_fmt:ir"
import config "../config"
import mimir_fmt "../fmt"
import workspace "../workspace"

@(private = "file")
_Fmt_Mode :: enum u8 {
	Write = 0,
	Check = 1,
	Diff  = 2,
}

@(private = "file")
_Fmt_Target :: struct {
	abs_path: string,
	rel_path: string,
	kind:     workspace.File_Kind,
}

@(private = "file")
_Fmt_File_Status :: enum u8 {
	Ok_Unchanged = 0,
	Ok_Changed   = 1,
	Syntax_Error = 2,
	Read_Error   = 3,
	Write_Error  = 4,
	Internal_Err = 5,
}

@(private = "file")
_Fmt_File_Result :: struct {
	diags:   diag.Diag_Bag,
	old_src: string,
	new_out: string,
	err_msg: string,
	status:  _Fmt_File_Status,
}

@(private = "file")
_Fmt_Pool_Shared :: struct {
	targets:   []_Fmt_Target,
	results:   []_Fmt_File_Result,
	overrides: []config.Override_Rule,
	base_opts: ir.Format_Options,
	mode:      _Fmt_Mode,
	next_idx:  int, // atomic cursor across all workers
}

@(private = "file")
_Fmt_Worker :: struct #align(64) {
	shared:         ^_Fmt_Pool_Shared,
	persist_arena:  arena.Arena,
	has_persist:    bool,
	is_main_thread: bool,
}

#assert(align_of(_Fmt_Worker) == 64)

@(private = "file")
_FMT_AUTO_MAX_WORKERS :: 8

@(private = "file")
_FMT_FALLBACK_CORES :: 4

// Handle `mimir fmt [paths...] [--check] [--write] [--diff] [--stdin <filename>] [--config <path>] [--threads <N>] [--json]`.
@(private = "package", require_results)
_cmd_fmt :: proc(
	args: []string,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	explicit_cfg := ""
	stdin_filename := ""
	has_stdin := false
	flag_write := false
	flag_check := false
	flag_diff := false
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
				_, err := write_command_help(io_ctx.stdout, "fmt")
				return .IO_Error if err != .None else .Ok
			}
			if arg == "--write" {
				flag_write = true
				continue
			}
			if arg == "--check" {
				flag_check = true
				continue
			}
			if arg == "--diff" {
				flag_diff = true
				continue
			}
			if arg == "--json" {
				json_mode = true
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--stdin"); matched {
				if !ok {
					_write_err_line(io_ctx.stderr, "error: '--stdin' requires a non-empty filename")
					return .Usage_Or_Config
				}
				has_stdin = true
				stdin_filename = val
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
				_write_err_line(io_ctx.stderr, "error: unknown flag '", arg, "' for 'fmt'; run 'mimir help fmt'")
				return .Usage_Or_Config
			}
		}

		if _, app_err := append(&pos_paths, arg); app_err != .None {
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return .IO_Error
		}
	}

	// Validate mutually exclusive flags before touching filesystem or config.
	if flag_write && flag_check {
		_write_err_line(io_ctx.stderr, "error: '--write' and '--check' cannot be combined")
		return .Usage_Or_Config
	}
	if flag_write && flag_diff {
		_write_err_line(io_ctx.stderr, "error: '--write' and '--diff' cannot be combined")
		return .Usage_Or_Config
	}
	if flag_check && flag_diff {
		_write_err_line(io_ctx.stderr, "error: '--check' and '--diff' cannot be combined")
		return .Usage_Or_Config
	}
	if has_stdin && len(pos_paths) > 0 {
		_write_err_line(io_ctx.stderr, "error: '--stdin' cannot be combined with positional paths")
		return .Usage_Or_Config
	}

	mode := _Fmt_Mode.Write
	if flag_check {
		mode = .Check
	} else if flag_diff {
		mode = .Diff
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

	if !cfg.has_fmt {
		_write_err_line(io_ctx.stderr, "error: [fmt] section not configured in mimir.toml")
		return .Usage_Or_Config
	}

	base_opts := mimir_fmt.options_from_config(cfg.fmt)
	effective_threads := threads_override if has_threads_override else cfg.workspace.threads

	norm_root, norm_root_owned := _fmt_normalize_dir_slashes(cfg.project_root, allocator)
	defer if norm_root_owned {
		delete(norm_root, allocator)
	}

	// 2. Handle `--stdin <filename>` mode (reads os.stdin lazily ONLY here).
	if has_stdin {
		return _run_fmt_stdin(
			stdin_filename,
			mode,
			json_mode,
			base_opts,
			norm_root,
			cfg.overrides,
			io_ctx,
			allocator,
		)
	}

	// 3. Collect deterministic, deduplicated target file list.
	targets_arena: arena.Arena
	if a_err := arena.init(&targets_arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 256 * mem.Kilobyte,
	}); a_err != nil {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	defer arena.destroy(&targets_arena)

	targets, collect_code := _collect_fmt_targets(
		pos_paths[:],
		&cfg,
		norm_root,
		io_ctx,
		&targets_arena,
		allocator,
	)
	if collect_code != .Ok {
		return collect_code
	}
	defer delete(targets)

	if len(targets) == 0 {
		return _emit_fmt_zero_ok(io_ctx.stdout, mode, json_mode)
	}

	// 4. Format all target files (single-threaded fast path or parallel core:thread pool).
	results, res_err := make([]_Fmt_File_Result, len(targets), allocator)
	if res_err != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	defer delete(results, allocator)

	worker_count := _resolve_fmt_worker_count(effective_threads, len(targets))
	workers, w_err := make([]_Fmt_Worker, worker_count, allocator)
	if w_err != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	defer {
		for i in 0 ..< len(workers) {
			if workers[i].has_persist {
				arena.destroy(&workers[i].persist_arena)
			}
		}
		delete(workers, allocator)
	}

	shared := _Fmt_Pool_Shared{
		targets   = targets[:],
		results   = results,
		overrides = cfg.overrides,
		base_opts = base_opts,
		mode      = mode,
	}

	for i in 0 ..< worker_count {
		workers[i].shared = &shared
	}
	workers[0].is_main_thread = true

	if worker_count == 1 {
		_fmt_worker_entry(&workers[0])
	} else {
		spawn_count := worker_count - 1
		threads, t_err := make([]^thread.Thread, spawn_count, allocator)
		if t_err != nil {
			// Graceful fallback: execute serially on calling thread.
			_fmt_worker_entry(&workers[0])
		} else {
			defer delete(threads, allocator)

			for i in 0 ..< spawn_count {
				threads[i] = thread.create_and_start_with_data(&workers[i + 1], _fmt_worker_entry)
			}

			// Worker 0 executes on the calling thread to save 1 OS thread spawn/join.
			_fmt_worker_entry(&workers[0])

			for t in threads {
				if t != nil {
					thread.join(t)
					thread.destroy(t)
				}
			}
		}
	}

	// 5. Emit deterministic ordered diagnostics / diffs / summary and compute exit code.
	changed_count := 0
	unchanged_count := 0
	syntax_err_count := 0
	io_err_count := 0

	for target, idx in targets {
		slot := &results[idx]
		sid := sp.Source_Id(idx + 1)

		switch slot.status {
		case .Ok_Unchanged:
			unchanged_count += 1

		case .Ok_Changed:
			changed_count += 1
			switch mode {
			case .Write:
				// Already written cleanly in worker.
			case .Check:
				sf, _ := source.from_string(sid, target.rel_path, "", {})
				d := _make_not_formatted_diag(sid)
				emit_err := diag.format_jsonl(io_ctx.stdout, &d, &sf) if json_mode else diag.format_compact(io_ctx.stdout, &d, &sf)
				if emit_err != .None {
					return .IO_Error
				}
			case .Diff:
				if diff_err := ir.write_unified_diff(io_ctx.stdout, target.rel_path, slot.old_src, slot.new_out, allocator); diff_err != .None {
					return .IO_Error
				}
			}

		case .Syntax_Error:
			syntax_err_count += 1
			sf, _ := source.from_string(sid, target.rel_path, slot.old_src, {})
			emit_err := diag.format_bag_jsonl(io_ctx.stdout, &slot.diags, &sf) if json_mode else diag.format_bag_compact(io_ctx.stdout, &slot.diags, &sf)
			if emit_err != .None {
				return .IO_Error
			}

		case .Read_Error:
			io_err_count += 1
			_write_err_line(io_ctx.stderr, "error: failed to read '", target.rel_path, "': ", slot.err_msg)

		case .Write_Error:
			io_err_count += 1
			_write_err_line(io_ctx.stderr, "error: failed to write '", target.rel_path, "': ", slot.err_msg)

		case .Internal_Err:
			io_err_count += 1
			if len(slot.diags.items) > 0 {
				sf, _ := source.from_string(sid, target.rel_path, slot.old_src, {})
				_ = diag.format_bag_jsonl(io_ctx.stdout, &slot.diags, &sf) if json_mode else diag.format_bag_compact(io_ctx.stdout, &slot.diags, &sf)
			} else {
				_write_err_line(io_ctx.stderr, "error: internal formatter error on '", target.rel_path, "'")
			}
		}
	}

	if io_err_count > 0 {
		return .IO_Error
	}

	switch mode {
	case .Write:
		if syntax_err_count > 0 {
			return .Diag_Error
		}
		if !json_mode {
			if _write_fmt_write_summary(io_ctx.stdout, len(targets), changed_count, unchanged_count) != .None {
				return .IO_Error
			}
		}
		return .Ok

	case .Check:
		if changed_count > 0 || syntax_err_count > 0 {
			return .Diag_Error
		}
		if !json_mode {
			if _write_fmt_check_ok_summary(io_ctx.stdout, len(targets)) != .None {
				return .IO_Error
			}
		}
		return .Ok

	case .Diff:
		if changed_count > 0 || syntax_err_count > 0 {
			return .Diag_Error
		}
		return .Ok
	}

	return .Ok
}

// =============================================================================
// Stdin Mode
// =============================================================================

@(private = "file", require_results)
_run_fmt_stdin :: proc(
	stdin_filename: string,
	mode: _Fmt_Mode,
	json_mode: bool,
	base_opts: ir.Format_Options,
	norm_root: string,
	overrides: []config.Override_Rule,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	kind := workspace.classify_path(stdin_filename)
	if !mimir_fmt.is_formattable_kind(kind) {
		_write_err_line(io_ctx.stderr, "error: unsupported file dialect for '--stdin': '", stdin_filename, "'")
		return .Usage_Or_Config
	}

	src: string
	stdin_buf: []u8
	stdin_owned := false
	if io_ctx.has_stdin_data {
		src = io_ctx.stdin_data
	} else {
		raw, read_err := os.read_entire_file(os.stdin, allocator)
		if read_err != nil {
			_write_err_line(io_ctx.stderr, "error: failed to read stdin: ", os.error_string(read_err))
			return .IO_Error
		}
		stdin_buf = raw
		stdin_owned = true
		src = string(raw)
	}
	defer if stdin_owned {
		delete(stdin_buf, allocator)
	}

	resolved_stdin, res_stdin_owned, res_stdin_ok := _resolve_path_from_dir(io_ctx.cwd, stdin_filename, allocator)
	defer if res_stdin_owned {
		delete(resolved_stdin, allocator)
	}
	match_path := resolved_stdin if res_stdin_ok else stdin_filename
	norm_name, norm_name_owned := _fmt_normalize_path_slashes(match_path, allocator)
	defer if norm_name_owned {
		delete(norm_name, allocator)
	}
	rel_stdin := _fmt_strip_dot_slash(_fmt_rel_or_orig_path(norm_root, norm_name))
	opts := mimir_fmt.apply_config_overrides(base_opts, rel_stdin, overrides)

	if !utf8.valid_string(src) {
		sf_bad, _ := source.from_string(sp.SOURCE_ID_FIRST, stdin_filename, "", {})
		d := _make_invalid_utf8_diag(sp.SOURCE_ID_FIRST)
		emit_err := diag.format_jsonl(io_ctx.stdout, &d, &sf_bad) if json_mode else diag.format_compact(io_ctx.stdout, &d, &sf_bad)
		if emit_err != .None {
			return .IO_Error
		}
		return .Diag_Error
	}

	out_arena: arena.Arena
	if a_err := arena.init(&out_arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = max(uint(len(src)) * 2, uint(256 * mem.Kilobyte)),
	}); a_err != nil {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	defer arena.destroy(&out_arena)

	diags: diag.Diag_Bag
	if b_err := diag.bag_init(&diags, diag.Bag_Options{unlimited = true}, allocator); b_err != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	defer diag.bag_destroy(&diags)

	res := mimir_fmt.format_source(src, kind, opts, &out_arena, &diags, sp.SOURCE_ID_FIRST, allocator)
	sf, _ := source.from_string(sp.SOURCE_ID_FIRST, stdin_filename, src, {})

	if !res.ok {
		if len(diags.items) == 0 {
			diag.bag_push(&diags, diag.Diagnostic{
				span      = sp.SPAN_EMPTY,
				source_id = sp.SOURCE_ID_FIRST,
				code      = ir.DIAG_F_PARSE_ERROR,
				severity  = .Error,
				tag       = "fmt.parse_error",
				hint      = "formatting skipped due to syntax error",
			})
		}
		emit_err := diag.format_bag_jsonl(io_ctx.stdout, &diags, &sf) if json_mode else diag.format_bag_compact(io_ctx.stdout, &diags, &sf)
		if emit_err != .None {
			return .IO_Error
		}
		return .Diag_Error if (res.skipped_syntax_error || diag.bag_has_errors(&diags)) else .IO_Error
	}

	switch mode {
	case .Check:
		if !res.changed {
			return .Ok
		}
		d := _make_not_formatted_diag(sp.SOURCE_ID_FIRST)
		emit_err := diag.format_jsonl(io_ctx.stdout, &d, &sf) if json_mode else diag.format_compact(io_ctx.stdout, &d, &sf)
		if emit_err != .None {
			return .IO_Error
		}
		return .Diag_Error

	case .Diff:
		if !res.changed {
			return .Ok
		}
		if diff_err := ir.write_unified_diff(io_ctx.stdout, stdin_filename, src, res.output, allocator); diff_err != .None {
			return .IO_Error
		}
		return .Diag_Error

	case .Write:
		if _write_str(io_ctx.stdout, res.output) != .None {
			return .IO_Error
		}
		return .Ok
	}

	return .Ok
}

// =============================================================================
// Target Collection
// =============================================================================

@(private = "file", require_results)
_collect_fmt_targets :: proc(
	pos_paths: []string,
	cfg: ^config.Config,
	norm_root: string,
	io_ctx: Run_IO,
	targets_arena: ^arena.Arena,
	allocator: mem.Allocator,
) -> (
	targets: [dynamic]_Fmt_Target,
	code: Exit_Code,
) {
	if len(pos_paths) > 0 {
		out, o_err := make([dynamic]_Fmt_Target, 0, max(16, len(pos_paths)), allocator)
		if o_err != .None {
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return {}, .IO_Error
		}
		ok_out := false
		defer if !ok_out {
			delete(out)
		}

		seen, s_err := make(map[string]struct{}, max(16, len(pos_paths) * 2), allocator)
		if s_err != .None {
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return {}, .IO_Error
		}
		defer delete(seen)

		for raw_arg in pos_paths {
			resolved, res_owned, res_ok := _resolve_path_from_dir(io_ctx.cwd, raw_arg, allocator)
			if !res_ok {
				_write_err_line(io_ctx.stderr, "error: failed to resolve path '", raw_arg, "'")
				return {}, .IO_Error
			}
			defer if res_owned {
				delete(resolved, allocator)
			}

			if !os.exists(resolved) {
				_write_err_line(io_ctx.stderr, "error: path not found: '", raw_arg, "'")
				return {}, .Usage_Or_Config
			}

			if os.is_directory(resolved) {
				wres, werr := workspace.walk_workspace(workspace.Walk_Options{
					root_dir          = resolved,
					ignore            = cfg.workspace.ignore,
					respect_gitignore = cfg.workspace.respect_gitignore,
				}, allocator)
				if werr != .None {
					_write_err_line(io_ctx.stderr, "error: failed to walk directory '", raw_arg, "'")
					return {}, .Usage_Or_Config if werr == .Invalid_Glob else .IO_Error
				}
				defer workspace.walk_result_destroy(&wres)

				for entry in wres.entries {
					if !mimir_fmt.is_formattable_kind(entry.kind) {
						continue
					}
					if _, dup := seen[entry.abs_path]; dup {
						continue
					}
					owned_abs, abs_err := arena.alloc_string(targets_arena, entry.abs_path)
					if abs_err != nil {
						_write_err_line(io_ctx.stderr, "error: out of memory")
						return {}, .IO_Error
					}
					rel := _fmt_rel_or_orig_path(norm_root, owned_abs)
					seen[owned_abs] = {}
					if _, a_err := append(&out, _Fmt_Target{
						abs_path = owned_abs,
						rel_path = rel,
						kind     = entry.kind,
					}); a_err != .None {
						_write_err_line(io_ctx.stderr, "error: out of memory")
						return {}, .IO_Error
					}
				}
			} else {
				abs_raw, abs_err := os.get_absolute_path(resolved, allocator)
				if abs_err != nil {
					_write_err_line(io_ctx.stderr, "error: failed to resolve absolute path for '", raw_arg, "'")
					return {}, .IO_Error
				}
				defer delete(abs_raw, allocator)

				owned_abs, norm_ok := _fmt_alloc_norm_slashes_arena(targets_arena, abs_raw)
				if !norm_ok {
					_write_err_line(io_ctx.stderr, "error: out of memory")
					return {}, .IO_Error
				}
				kind := workspace.classify_path(owned_abs)
				if !mimir_fmt.is_formattable_kind(kind) {
					continue
				}
				if _, dup := seen[owned_abs]; dup {
					continue
				}
				rel := _fmt_rel_or_orig_path(norm_root, owned_abs)
				seen[owned_abs] = {}
				if _, a_err := append(&out, _Fmt_Target{
					abs_path = owned_abs,
					rel_path = rel,
					kind     = kind,
				}); a_err != .None {
					_write_err_line(io_ctx.stderr, "error: out of memory")
					return {}, .IO_Error
				}
			}
		}

		if len(out) > 1 {
			slice.sort_by(out[:], proc(a, b: _Fmt_Target) -> bool {
				if a.rel_path != b.rel_path {
					return a.rel_path < b.rel_path
				}
				return a.abs_path < b.abs_path
			})
		}

		ok_out = true
		return out, .Ok
	}

	// Full workspace walk using [workspace] config.
	wres, werr := workspace.walk_workspace(workspace.Walk_Options{
		root_dir          = cfg.project_root,
		include           = cfg.workspace.include,
		ignore            = cfg.workspace.ignore,
		respect_gitignore = cfg.workspace.respect_gitignore,
	}, allocator)
	if werr != .None {
		_write_err_line(io_ctx.stderr, "error: failed to walk workspace root '", cfg.project_root, "'")
		return {}, .Usage_Or_Config if werr == .Invalid_Glob else .IO_Error
	}
	defer workspace.walk_result_destroy(&wres)

	out, o_err := make([dynamic]_Fmt_Target, 0, len(wres.entries), allocator)
	if o_err != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return {}, .IO_Error
	}
	ok_out := false
	defer if !ok_out {
		delete(out)
	}

	for entry in wres.entries {
		if !mimir_fmt.is_formattable_kind(entry.kind) {
			continue
		}
		owned_abs, abs_err := arena.alloc_string(targets_arena, entry.abs_path)
		if abs_err != nil {
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return {}, .IO_Error
		}
		owned_rel, rel_err := arena.alloc_string(targets_arena, entry.rel_path)
		if rel_err != nil {
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return {}, .IO_Error
		}
		if _, a_err := append(&out, _Fmt_Target{
			abs_path = owned_abs,
			rel_path = owned_rel,
			kind     = entry.kind,
		}); a_err != .None {
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return {}, .IO_Error
		}
	}

	ok_out = true
	return out, .Ok
}

// =============================================================================
// Parallel Worker Pool
// =============================================================================

@(private = "file", require_results)
_resolve_fmt_worker_count :: proc(effective_threads: int, file_count: int) -> int {
	if file_count <= 1 {
		return 1
	}
	if effective_threads == 0 {
		cores := os.get_processor_core_count()
		if cores <= 0 {
			cores = _FMT_FALLBACK_CORES
		}
		return min(file_count, clamp(cores, 1, _FMT_AUTO_MAX_WORKERS))
	}
	return min(file_count, max(effective_threads, 1))
}

@(private = "file")
_fmt_worker_entry :: proc(data: rawptr) {
	w := (^_Fmt_Worker)(data)
	shared := w.shared

	scratch: arena.Arena
	if a_err := arena.init(&scratch, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 4 * mem.Megabyte,
		commit_size  = 64 * mem.Kilobyte,
	}); a_err != nil {
		// Mark any remaining unclaimed files as internal OOM errors.
		for {
			idx := sync.atomic_add(&shared.next_idx, 1)
			if idx >= len(shared.targets) {
				break
			}
			shared.results[idx].status = .Internal_Err
		}
		return
	}
	defer arena.destroy(&scratch)

	fmt_scratch: arena.Arena
	if a_err := arena.init(&fmt_scratch, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 8 * mem.Megabyte,
		commit_size  = 64 * mem.Kilobyte,
	}); a_err != nil {
		// Mark any remaining unclaimed files as internal OOM errors.
		for {
			idx := sync.atomic_add(&shared.next_idx, 1)
			if idx >= len(shared.targets) {
				break
			}
			shared.results[idx].status = .Internal_Err
		}
		return
	}
	defer arena.destroy(&fmt_scratch)
	defer if !w.is_main_thread {
		free_all(context.temp_allocator)
	}

	scratch_alloc := arena.allocator(&scratch)

	for {
		idx := sync.atomic_add(&shared.next_idx, 1)
		if idx >= len(shared.targets) {
			break
		}

		arena.reset(&scratch)
		arena.reset(&fmt_scratch)
		if !w.is_main_thread {
			free_all(context.temp_allocator)
		}

		target := shared.targets[idx]
		slot := &shared.results[idx]

		raw_bytes, r_err := os.read_entire_file(target.abs_path, scratch_alloc)
		if r_err != nil {
			slot.status = .Read_Error
			if _worker_ensure_persist(w) {
				if msg, err := arena.alloc_string(&w.persist_arena, os.error_string(r_err)); err == nil {
					slot.err_msg = msg
				}
			}
			continue
		}

		src := string(raw_bytes)
		sid := sp.Source_Id(idx + 1)

		if !utf8.valid_string(src) {
			if _worker_ensure_persist(w) {
				p_alloc := arena.allocator(&w.persist_arena)
				if diag.bag_init(&slot.diags, diag.Bag_Options{unlimited = true}, p_alloc) == .None {
					diag.bag_push(&slot.diags, _make_invalid_utf8_diag(sid))
				}
			}
			slot.status = .Syntax_Error
			continue
		}

		file_opts := mimir_fmt.apply_config_overrides(shared.base_opts, target.rel_path, shared.overrides)

		local_diags: diag.Diag_Bag
		_ = diag.bag_init(&local_diags, diag.Bag_Options{unlimited = true}, scratch_alloc)

		res := mimir_fmt.format_source(src, target.kind, file_opts, &scratch, &local_diags, sid, scratch_alloc, &fmt_scratch)
		if !res.ok {
			if _worker_ensure_persist(w) {
				p_alloc := arena.allocator(&w.persist_arena)
				if s_copy, s_err := arena.alloc_string(&w.persist_arena, src); s_err == nil {
					slot.old_src = s_copy
				}
				if diag.bag_init(&slot.diags, diag.Bag_Options{unlimited = true}, p_alloc) == .None {
					_ = diag.bag_merge_cloned(&slot.diags, &local_diags)
					if len(slot.diags.items) == 0 && res.skipped_syntax_error {
						diag.bag_push(&slot.diags, diag.Diagnostic{
							span      = sp.SPAN_EMPTY,
							source_id = sid,
							code      = ir.DIAG_F_PARSE_ERROR,
							severity  = .Error,
							tag       = "fmt.parse_error",
							hint      = "formatting skipped due to syntax error",
						})
					}
				}
			}
			slot.status = .Syntax_Error if (res.skipped_syntax_error || diag.bag_has_errors(&local_diags)) else .Internal_Err
			continue
		}

		if !res.changed {
			slot.status = .Ok_Unchanged
			continue
		}

		switch shared.mode {
		case .Write:
			if w_err := os.write_entire_file(target.abs_path, res.output); w_err != nil {
				slot.status = .Write_Error
				if _worker_ensure_persist(w) {
					if msg, err := arena.alloc_string(&w.persist_arena, os.error_string(w_err)); err == nil {
						slot.err_msg = msg
					}
				}
			} else {
				slot.status = .Ok_Changed
			}

		case .Check:
			slot.status = .Ok_Changed

		case .Diff:
			if !_worker_ensure_persist(w) {
				slot.status = .Internal_Err
				continue
			}
			old_copy, o_err := arena.alloc_string(&w.persist_arena, src)
			new_copy, n_err := arena.alloc_string(&w.persist_arena, res.output)
			if o_err != nil || n_err != nil {
				slot.status = .Internal_Err
				continue
			}
			slot.old_src = old_copy
			slot.new_out = new_copy
			slot.status = .Ok_Changed
		}
	}
}

@(private = "file", require_results)
_worker_ensure_persist :: proc(w: ^_Fmt_Worker) -> bool {
	if w.has_persist {
		return true
	}
	if err := arena.init(&w.persist_arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 1 * mem.Megabyte,
		commit_size  = 64 * mem.Kilobyte,
	}); err != nil {
		return false
	}
	w.has_persist = true
	return true
}

// =============================================================================
// Formatting, Diagnostics & Path Helpers
// =============================================================================

@(private = "file", require_results)
_make_not_formatted_diag :: proc "contextless" (sid: sp.Source_Id) -> diag.Diagnostic {
	return diag.Diagnostic{
		span      = sp.SPAN_EMPTY,
		source_id = sid,
		code      = ir.DIAG_F_NOT_FORMATTED,
		severity  = .Error,
		tag       = "fmt.not_formatted",
		hint      = "file is not formatted; run 'mimir fmt'",
	}
}

@(private = "file", require_results)
_make_invalid_utf8_diag :: proc "contextless" (sid: sp.Source_Id) -> diag.Diagnostic {
	return diag.Diagnostic{
		span      = sp.SPAN_EMPTY,
		source_id = sid,
		code      = ir.DIAG_F_PARSE_ERROR,
		severity  = .Error,
		tag       = "fmt.invalid_utf8",
		hint      = "file is not valid UTF-8; formatting skipped",
	}
}

@(private = "file", require_results)
_emit_fmt_zero_ok :: proc(w: io.Writer, mode: _Fmt_Mode, json_mode: bool) -> Exit_Code {
	if json_mode {
		return .Ok
	}
	switch mode {
	case .Write:
		return .IO_Error if _write_fmt_write_summary(w, 0, 0, 0) != .None else .Ok
	case .Check:
		return .IO_Error if _write_fmt_check_ok_summary(w, 0) != .None else .Ok
	case .Diff:
		return .Ok
	}
	return .Ok
}

@(private = "file", require_results)
_write_fmt_write_summary :: proc(w: io.Writer, total: int, changed: int, unchanged: int) -> io.Error {
	t_buf: [24]u8 = ---
	c_buf: [24]u8 = ---
	u_buf: [24]u8 = ---
	_write_str(w, "ok: formatted ") or_return
	_write_str(w, strconv.write_int(t_buf[:], i64(total), 10)) or_return
	_write_str(w, " files (") or_return
	_write_str(w, strconv.write_int(c_buf[:], i64(changed), 10)) or_return
	_write_str(w, " changed, ") or_return
	_write_str(w, strconv.write_int(u_buf[:], i64(unchanged), 10)) or_return
	_write_str(w, " unchanged)\n") or_return
	return .None
}

@(private = "file", require_results)
_write_fmt_check_ok_summary :: proc(w: io.Writer, total: int) -> io.Error {
	t_buf: [24]u8 = ---
	_write_str(w, "ok: checked ") or_return
	_write_str(w, strconv.write_int(t_buf[:], i64(total), 10)) or_return
	_write_str(w, " files (all formatted)\n") or_return
	return .None
}

@(private = "file", require_results)
_fmt_normalize_dir_slashes :: proc(dir: string, allocator: mem.Allocator) -> (norm: string, owned: bool) {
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
_fmt_normalize_path_slashes :: proc(path: string, allocator: mem.Allocator) -> (norm: string, owned: bool) {
	has_backslash := false
	for i in 0 ..< len(path) {
		if path[i] == '\\' {
			has_backslash = true
			break
		}
	}
	if !has_backslash {
		return path, false
	}
	buf, err := make([]u8, len(path), allocator)
	if err != .None {
		return path, false
	}
	for i in 0 ..< len(path) {
		buf[i] = '/' if path[i] == '\\' else path[i]
	}
	return string(buf), true
}

@(private = "file", require_results)
_fmt_alloc_norm_slashes_arena :: proc(a: ^arena.Arena, path: string) -> (string, bool) {
	buf, err := arena.alloc_slice(a, u8, len(path))
	if err != nil {
		return "", false
	}
	for i in 0 ..< len(path) {
		buf[i] = '/' if path[i] == '\\' else path[i]
	}
	return string(buf), true
}

@(private = "file", require_results)
_fmt_rel_or_orig_path :: proc "contextless" (norm_root: string, path: string) -> string {
	if len(norm_root) > 0 && norm_root != "/" && len(path) > len(norm_root) + 1 {
		if path[:len(norm_root)] == norm_root && path[len(norm_root)] == '/' {
			return path[len(norm_root) + 1:]
		}
	}
	return path
}

@(private = "file", require_results)
_fmt_strip_dot_slash :: proc "contextless" (path: string) -> string {
	p := path
	for len(p) >= 2 && p[0] == '.' && p[1] == '/' {
		p = p[2:]
	}
	return p
}
