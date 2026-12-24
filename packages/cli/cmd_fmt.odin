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
import css_props "mimir_css:props"
import ir "mimir_fmt:ir"
import fmt_js "mimir_fmt:js"
import fmt_order "mimir_fmt:order"
import config "../config"
import mimir_fmt "../fmt"
import workspace "../workspace"

@(private = "package")
_Fmt_Mode :: enum u8 {
	Write = 0,
	Check = 1,
	Diff  = 2,
}

@(private = "package")
_Fmt_Run_Stats :: struct {
	files_checked:    int,
	changed_count:    int,
	unchanged_count:  int,
	syntax_err_count: int,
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

@(private = "package")
_Loaded_Css_Order :: struct {
	rel_path: string,
	cfg:      fmt_order.Css_Order_Config,
}

@(private = "package")
_Loaded_Import_Order :: struct {
	rel_path: string,
	cfg:      fmt_js.Import_Order_Config,
}

@(private = "package")
_Fmt_Order_Registry :: struct {
	css_orders:    [dynamic]_Loaded_Css_Order,
	import_orders: [dynamic]_Loaded_Import_Order,
}

@(private = "file")
_Fmt_Pool_Shared :: struct {
	targets:   []_Fmt_Target,
	results:   []_Fmt_File_Result,
	overrides: []config.Override_Rule,
	order_reg: ^_Fmt_Order_Registry,
	fmt_cfg:   config.Fmt_Config,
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

// Handle `mimir fmt [paths...] [--check] [--write] [--diff] [--stdin <filename>] [--config <path>] [--threads <N>] [--json]`
// and `mimir fmt order <diff|sync> [flags]`.
@(private = "package", require_results)
_cmd_fmt :: proc(
	args: []string,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	if len(args) > 0 && args[0] == "order" {
		return _cmd_fmt_order(args[1:], io_ctx, allocator)
	}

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

	return _run_fmt_with_config(
		&cfg,
		pos_paths[:],
		mode,
		json_mode,
		has_threads_override,
		threads_override,
		has_stdin,
		stdin_filename,
		emit_notices = true,
		suppress_output = false,
		collector = nil,
		stats_out = nil,
		io_ctx = io_ctx,
		allocator = allocator,
	)
}

@(private = "package", require_results)
_run_fmt_with_config :: proc(
	cfg: ^config.Config,
	pos_paths: []string,
	mode: _Fmt_Mode,
	json_mode: bool,
	has_threads_override: bool,
	threads_override: int,
	has_stdin: bool,
	stdin_filename: string,
	emit_notices: bool,
	suppress_output: bool,
	collector: ^_Verify_Diag_Collector,
	stats_out: ^_Fmt_Run_Stats,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	// Load & strictly validate all linked css_order / import_order files ONCE before formatting.
	order_reg, order_code := _load_and_validate_fmt_orders(cfg, io_ctx, json_mode, emit_notices = emit_notices, allocator = allocator)
	defer _fmt_order_registry_destroy(&order_reg)
	if order_code != .Ok {
		return order_code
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
			cfg.fmt,
			&order_reg,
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
		pos_paths,
		cfg,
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
		if suppress_output || collector != nil {
			return .Ok
		}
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
		order_reg = &order_reg,
		fmt_cfg   = cfg.fmt,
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
				if collector != nil {
					if !_verify_collector_push_diag(collector, .Fmt, &d, &sf, nil, allocator) {
						_write_err_line(io_ctx.stderr, "error: out of memory")
						return .IO_Error
					}
				} else if !suppress_output {
					emit_err := diag.format_jsonl(io_ctx.stdout, &d, &sf) if json_mode else diag.format_compact(io_ctx.stdout, &d, &sf)
					if emit_err != .None {
						return .IO_Error
					}
				}
			case .Diff:
				if !suppress_output {
					if diff_err := ir.write_unified_diff(io_ctx.stdout, target.rel_path, slot.old_src, slot.new_out, allocator); diff_err != .None {
						return .IO_Error
					}
				}
			}

		case .Syntax_Error:
			syntax_err_count += 1
			sf, _ := source.from_string(sid, target.rel_path, slot.old_src, {})
			if collector != nil {
				if !_verify_collector_push_bag(collector, .Fmt, &slot.diags, &sf, allocator) {
					_write_err_line(io_ctx.stderr, "error: out of memory")
					return .IO_Error
				}
			} else if !suppress_output {
				emit_err := diag.format_bag_jsonl(io_ctx.stdout, &slot.diags, &sf) if json_mode else diag.format_bag_compact(io_ctx.stdout, &slot.diags, &sf)
				if emit_err != .None {
					return .IO_Error
				}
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
				if collector != nil {
					_ = _verify_collector_push_bag(collector, .Fmt, &slot.diags, &sf, allocator)
				} else if !suppress_output {
					_ = diag.format_bag_jsonl(io_ctx.stdout, &slot.diags, &sf) if json_mode else diag.format_bag_compact(io_ctx.stdout, &slot.diags, &sf)
				}
			} else {
				_write_err_line(io_ctx.stderr, "error: internal formatter error on '", target.rel_path, "'")
			}
		}
	}

	if stats_out != nil {
		stats_out.files_checked = len(targets)
		stats_out.changed_count = changed_count
		stats_out.unchanged_count = unchanged_count
		stats_out.syntax_err_count = syntax_err_count
	}

	if io_err_count > 0 {
		return .IO_Error
	}

	switch mode {
	case .Write:
		if syntax_err_count > 0 {
			return .Diag_Error
		}
		if !json_mode && !suppress_output && collector == nil {
			if _write_fmt_write_summary(io_ctx.stdout, len(targets), changed_count, unchanged_count) != .None {
				return .IO_Error
			}
		}
		return .Ok

	case .Check:
		if changed_count > 0 || syntax_err_count > 0 {
			return .Diag_Error
		}
		if !json_mode && !suppress_output && collector == nil {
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

// Hard cap on input file / stdin size (32 MiB) for `mimir fmt` to prevent unbounded RAM allocation.
MAX_FMT_LINT_FILE_BYTES :: 32 * 1024 * 1024

// Bounded chunked read from an OS file handle (e.g. os.stdin) capped at `max_bytes`.
@(private = "package", require_results)
_read_bounded_handle :: proc(
	f: ^os.File,
	max_bytes: int,
	allocator: mem.Allocator,
) -> (data: []u8, too_large: bool, err: os.Error) {
	if f == nil || max_bytes <= 0 {
		return nil, false, .Invalid_File
	}
	buf, berr := make([dynamic]u8, 0, min(64 * 1024, max_bytes), allocator)
	if berr != .None {
		return nil, false, berr
	}
	chunk: [64 * 1024]u8 = ---
	for {
		n, rerr := os.read(f, chunk[:])
		if n > 0 {
			if len(buf) + n > max_bytes {
				delete(buf)
				return nil, true, nil
			}
			if _, aerr := append(&buf, ..chunk[:n]); aerr != .None {
				delete(buf)
				return nil, false, aerr
			}
		}
		if rerr != nil {
			if rerr == .EOF {
				break
			}
			delete(buf)
			return nil, false, rerr
		}
		if n == 0 {
			break
		}
	}
	return buf[:], false, nil
}

@(private = "file", require_results)
_run_fmt_stdin :: proc(
	stdin_filename: string,
	mode: _Fmt_Mode,
	json_mode: bool,
	base_opts: ir.Format_Options,
	fmt_cfg: config.Fmt_Config,
	order_reg: ^_Fmt_Order_Registry,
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
		if len(io_ctx.stdin_data) > MAX_FMT_LINT_FILE_BYTES {
			_write_err_line(io_ctx.stderr, "error: stdin exceeds maximum supported file size (32 MiB)")
			return .IO_Error
		}
		src = io_ctx.stdin_data
	} else {
		raw, too_large, read_err := _read_bounded_handle(os.stdin, MAX_FMT_LINT_FILE_BYTES, allocator)
		if too_large {
			_write_err_line(io_ctx.stderr, "error: stdin exceeds maximum supported file size (32 MiB)")
			return .IO_Error
		}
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
	css_ord_path, imp_ord_path := mimir_fmt.resolve_order_paths(fmt_cfg, rel_stdin, overrides)
	css_ord := _fmt_order_registry_find_css(order_reg, css_ord_path)
	imp_ord := _fmt_order_registry_find_import(order_reg, imp_ord_path)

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

	res := mimir_fmt.format_source(src, kind, opts, &out_arena, &diags, sp.SOURCE_ID_FIRST, allocator, nil, css_ord, imp_ord)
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

@(private = "file")
_FMT_MAX_WORKERS_CAP :: 32

@(private = "file", require_results)
_resolve_fmt_worker_count :: proc(effective_threads: int, file_count: int) -> int {
	if file_count <= 1 {
		return 1
	}
	cores := os.get_processor_core_count()
	if cores <= 0 {
		cores = _FMT_FALLBACK_CORES
	}
	if effective_threads <= 0 {
		return min(file_count, clamp(cores, 1, _FMT_AUTO_MAX_WORKERS))
	}
	hard_cap := min(max(cores * 2, 16), _FMT_MAX_WORKERS_CAP)
	return min(file_count, clamp(effective_threads, 1, hard_cap))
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

		raw_bytes, r_err := source.read_file_bounded(target.abs_path, MAX_FMT_LINT_FILE_BYTES, scratch_alloc)
		if r_err != .None {
			slot.status = .Read_Error
			if _worker_ensure_persist(w) {
				err_str := "file exceeds maximum supported size (32 MiB)" if r_err == .Too_Large else source.bounded_read_error_string(r_err)
				if msg, err := arena.alloc_string(&w.persist_arena, err_str); err == nil {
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
		css_ord_path, imp_ord_path := mimir_fmt.resolve_order_paths(shared.fmt_cfg, target.rel_path, shared.overrides)
		css_ord := _fmt_order_registry_find_css(shared.order_reg, css_ord_path)
		imp_ord := _fmt_order_registry_find_import(shared.order_reg, imp_ord_path)

		local_diags: diag.Diag_Bag
		_ = diag.bag_init(&local_diags, diag.Bag_Options{unlimited = true}, scratch_alloc)

		res := mimir_fmt.format_source(
			src,
			target.kind,
			file_opts,
			&scratch,
			&local_diags,
			sid,
			scratch_alloc,
			&fmt_scratch,
			css_ord,
			imp_ord,
		)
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
			if w_err := _atomic_write_file(target.abs_path, res.output, scratch_alloc); w_err != nil {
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

// =============================================================================
// Order File Preloading, Validation & X9201 Notice
// =============================================================================

@(private = "package")
_fmt_order_registry_destroy :: proc(reg: ^_Fmt_Order_Registry) {
	if reg == nil {
		return
	}
	for &entry in reg.css_orders {
		fmt_order.css_order_destroy(&entry.cfg)
	}
	delete(reg.css_orders)
	for &entry in reg.import_orders {
		fmt_js.import_order_destroy(&entry.cfg)
	}
	delete(reg.import_orders)
	reg^ = {}
}

@(private = "file", require_results)
_fmt_order_registry_find_css :: proc "contextless" (
	reg: ^_Fmt_Order_Registry,
	rel_path: string,
) -> ^fmt_order.Css_Order_Config {
	if reg == nil || len(rel_path) == 0 {
		return nil
	}
	for i in 0 ..< len(reg.css_orders) {
		if reg.css_orders[i].rel_path == rel_path {
			return &reg.css_orders[i].cfg
		}
	}
	return nil
}

@(private = "file", require_results)
_fmt_order_registry_find_import :: proc "contextless" (
	reg: ^_Fmt_Order_Registry,
	rel_path: string,
) -> ^fmt_js.Import_Order_Config {
	if reg == nil || len(rel_path) == 0 {
		return nil
	}
	for i in 0 ..< len(reg.import_orders) {
		if reg.import_orders[i].rel_path == rel_path {
			return &reg.import_orders[i].cfg
		}
	}
	return nil
}

@(private = "file", require_results)
_str_list_contains :: proc "contextless" (items: []string, target: string) -> bool {
	for s in items {
		if s == target {
			return true
		}
	}
	return false
}

// Emit ONE compact AI-first notice[X9201] to stderr when css_order omits standard CSS properties.
@(private = "file")
_emit_css_order_outdated_notice :: proc(
	w: io.Writer,
	rel_path: string,
	diff: ^fmt_order.Css_Order_Diff,
) {
	if diff == nil || len(diff.missing) == 0 {
		return
	}
	n_buf: [24]u8 = ---
	_ = _write_str(w, "notice[X9201] ")
	_ = _write_str(w, rel_path)
	_ = _write_str(w, ": ")
	_ = _write_str(w, strconv.write_int(n_buf[:], i64(len(diff.missing)), 10))
	_ = _write_str(w, " new CSS properties missing (")
	sample_n := min(len(diff.missing), 3)
	for i in 0 ..< sample_n {
		if i > 0 {
			_ = _write_str(w, ", ")
		}
		_ = _write_str(w, diff.missing[i].prop_name)
	}
	if len(diff.missing) > 3 {
		_ = _write_str(w, ", ...")
	}
	_ = _write_str(w, ") -> run 'mimir fmt order diff' or 'mimir fmt order sync'\n")
}

// Best-effort non-fatal notice[X9201] emitted by `mimir lint` when `[fmt].css_order` exists and is outdated.
@(private = "package")
_maybe_emit_css_order_notice :: proc(
	cfg: ^config.Config,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) {
	if cfg == nil || !cfg.has_fmt || len(cfg.fmt.css_order) == 0 {
		return
	}
	abs_path, j_err := os.join_path({cfg.project_root, cfg.fmt.css_order}, allocator)
	if j_err != .None {
		return
	}
	defer delete(abs_path, allocator)
	if !os.is_file(abs_path) {
		return
	}
	raw, r_err := source.read_file_bounded(abs_path, source.DEFAULT_MAX_MANIFEST_FILE_BYTES, allocator)
	if r_err != .None {
		return
	}
	defer delete(raw, allocator)
	order_cfg, bag, sf, ok := fmt_order.parse_css_order(cfg.fmt.css_order, string(raw), allocator)
	defer fmt_order.css_order_destroy(&order_cfg)
	defer diag.bag_destroy(&bag)
	defer source.destroy(&sf)
	if !ok {
		return
	}
	diff := fmt_order.compute_css_order_diff(&order_cfg, allocator)
	defer fmt_order.css_order_diff_destroy(&diff)
	if len(diff.missing) > 0 {
		_emit_css_order_outdated_notice(io_ctx.stderr, cfg.fmt.css_order, &diff)
	}
}

// Load and strictly validate all configured `[fmt]` and `[overrides.fmt]` css_order & import_order files.
// Fails fast with Exit_Code.Usage_Or_Config (2) if any linked order file is missing or invalid.
@(private = "package", require_results)
_load_and_validate_fmt_orders :: proc(
	cfg: ^config.Config,
	io_ctx: Run_IO,
	json_mode: bool,
	emit_notices: bool,
	allocator: mem.Allocator,
) -> (
	reg: _Fmt_Order_Registry,
	code: Exit_Code,
) {
	if cfg == nil || !cfg.has_fmt {
		return reg, .Ok
	}

	css_paths, cp_err := make([dynamic]string, 0, 2, allocator)
	if cp_err != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return reg, .IO_Error
	}
	defer delete(css_paths)

	imp_paths, ip_err := make([dynamic]string, 0, 2, allocator)
	if ip_err != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return reg, .IO_Error
	}
	defer delete(imp_paths)

	if len(cfg.fmt.css_order) > 0 {
		if _, err := append(&css_paths, cfg.fmt.css_order); err != .None {
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return reg, .IO_Error
		}
	}
	if len(cfg.fmt.import_order) > 0 {
		if _, err := append(&imp_paths, cfg.fmt.import_order); err != .None {
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return reg, .IO_Error
		}
	}

	for rule in cfg.overrides {
		if !rule.has_fmt {
			continue
		}
		if rule.fmt.has_css_order && len(rule.fmt.css_order) > 0 && !_str_list_contains(css_paths[:], rule.fmt.css_order) {
			if _, err := append(&css_paths, rule.fmt.css_order); err != .None {
				_write_err_line(io_ctx.stderr, "error: out of memory")
				return reg, .IO_Error
			}
		}
		if rule.fmt.has_import_order && len(rule.fmt.import_order) > 0 && !_str_list_contains(imp_paths[:], rule.fmt.import_order) {
			if _, err := append(&imp_paths, rule.fmt.import_order); err != .None {
				_write_err_line(io_ctx.stderr, "error: out of memory")
				return reg, .IO_Error
			}
		}
	}

	if len(css_paths) == 0 && len(imp_paths) == 0 {
		return reg, .Ok
	}

	if len(css_paths) > 0 {
		c_list, err := make([dynamic]_Loaded_Css_Order, 0, len(css_paths), allocator)
		if err != .None {
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return reg, .IO_Error
		}
		reg.css_orders = c_list
	}
	if len(imp_paths) > 0 {
		i_list, err := make([dynamic]_Loaded_Import_Order, 0, len(imp_paths), allocator)
		if err != .None {
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return reg, .IO_Error
		}
		reg.import_orders = i_list
	}

	// Reusable scratch arena across all order-file TOML parses.
	order_scratch: arena.Arena
	if a_err := arena.init(&order_scratch, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 512 * mem.Kilobyte,
		commit_size  = 64 * mem.Kilobyte,
	}); a_err != nil {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return reg, .IO_Error
	}
	defer arena.destroy(&order_scratch)

	for rel in css_paths {
		abs_path, abs_owned, abs_ok := _resolve_path_from_dir(cfg.project_root, rel, allocator)
		if !abs_ok {
			_write_err_line(io_ctx.stderr, "error: failed to resolve css_order path '", rel, "'")
			return reg, .IO_Error
		}
		defer if abs_owned {
			delete(abs_path, allocator)
		}

		if !os.exists(abs_path) || os.is_directory(abs_path) {
			_write_err_line(
				io_ctx.stderr,
				"error: css_order file not found: '",
				rel,
				"'; run 'mimir init' or 'mimir fmt order sync --reset'",
			)
			return reg, .Usage_Or_Config
		}

		raw, r_err := source.read_file_bounded(abs_path, source.DEFAULT_MAX_MANIFEST_FILE_BYTES, allocator)
		if r_err != .None {
			_write_err_line(io_ctx.stderr, "error: failed to read css_order file '", rel, "': ", source.bounded_read_error_string(r_err))
			return reg, .IO_Error
		}
		defer delete(raw, allocator)

		arena.reset(&order_scratch)
		css_cfg, bag, sf, ok := fmt_order.parse_css_order(rel, string(raw), allocator, &order_scratch)
		defer diag.bag_destroy(&bag)
		defer source.destroy(&sf)
		if !ok {
			fmt_order.css_order_destroy(&css_cfg)
			if len(bag.items) > 0 {
				if json_mode {
					_ = diag.format_bag_jsonl(io_ctx.stdout, &bag, &sf)
				} else {
					_ = diag.format_bag_compact(io_ctx.stderr, &bag, &sf)
				}
			} else {
				_write_err_line(io_ctx.stderr, "error: invalid css_order file '", rel, "'")
			}
			return reg, .Usage_Or_Config
		}

		if emit_notices {
			diff := fmt_order.compute_css_order_diff(&css_cfg, allocator)
			if len(diff.missing) > 0 {
				_emit_css_order_outdated_notice(io_ctx.stderr, rel, &diff)
			}
			fmt_order.css_order_diff_destroy(&diff)
		}

		if _, a_err := append(&reg.css_orders, _Loaded_Css_Order{
			rel_path = rel,
			cfg      = css_cfg,
		}); a_err != .None {
			fmt_order.css_order_destroy(&css_cfg)
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return reg, .IO_Error
		}
	}

	for rel in imp_paths {
		abs_path, abs_owned, abs_ok := _resolve_path_from_dir(cfg.project_root, rel, allocator)
		if !abs_ok {
			_write_err_line(io_ctx.stderr, "error: failed to resolve import_order path '", rel, "'")
			return reg, .IO_Error
		}
		defer if abs_owned {
			delete(abs_path, allocator)
		}

		if !os.exists(abs_path) || os.is_directory(abs_path) {
			_write_err_line(
				io_ctx.stderr,
				"error: import_order file not found: '",
				rel,
				"'; run 'mimir init' or 'mimir fmt order sync --reset'",
			)
			return reg, .Usage_Or_Config
		}

		raw, r_err := source.read_file_bounded(abs_path, source.DEFAULT_MAX_MANIFEST_FILE_BYTES, allocator)
		if r_err != .None {
			_write_err_line(io_ctx.stderr, "error: failed to read import_order file '", rel, "': ", source.bounded_read_error_string(r_err))
			return reg, .IO_Error
		}
		defer delete(raw, allocator)

		imp_cfg, bag, sf, ok := fmt_js.parse_import_order(rel, string(raw), allocator)
		defer diag.bag_destroy(&bag)
		defer source.destroy(&sf)
		if !ok {
			fmt_js.import_order_destroy(&imp_cfg)
			if len(bag.items) > 0 {
				if json_mode {
					_ = diag.format_bag_jsonl(io_ctx.stdout, &bag, &sf)
				} else {
					_ = diag.format_bag_compact(io_ctx.stderr, &bag, &sf)
				}
			} else {
				_write_err_line(io_ctx.stderr, "error: invalid import_order file '", rel, "'")
			}
			return reg, .Usage_Or_Config
		}

		if _, a_err := append(&reg.import_orders, _Loaded_Import_Order{
			rel_path = rel,
			cfg      = imp_cfg,
		}); a_err != .None {
			fmt_js.import_order_destroy(&imp_cfg)
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return reg, .IO_Error
		}
	}

	return reg, .Ok
}

// =============================================================================
// Subcommands: `mimir fmt order diff` & `mimir fmt order sync`
// =============================================================================

@(private = "file", require_results)
_managed_status_str :: proc "contextless" (s: config.Managed_Template_Status) -> string {
	switch s {
	case .Up_To_Date:
		return "up-to-date"
	case .Clean_Outdated:
		return "clean-outdated"
	case .Modified_By_User:
		return "modified"
	case .Unmanaged:
		return "unmanaged"
	}
	return "unmanaged"
}

@(private = "file", require_results)
_write_fmt_order_help :: proc(w: io.Writer) -> io.Error {
	_write_str(w, "usage: mimir fmt order <diff|sync> [flags]\n") or_return
	_write_str(w, "Inspect or synchronize managed CSS/import order templates.\n") or_return
	_write_str(w, "subcommands:\n") or_return
	_write_str(w, "  diff [--json] [--config <path>]\n") or_return
	_write_str(w, "       List missing standard CSS properties and template status\n") or_return
	_write_str(w, "  sync [--dry-run] [--merge] [--reset] [--yes] [--config <path>]\n") or_return
	_write_str(w, "       Upgrade unmodified templates 1:1, semantically --merge missing CSS props, or --reset\n") or_return
	return .None
}

@(private = "file", require_results)
_cmd_fmt_order :: proc(
	args: []string,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	if len(args) == 0 {
		_write_err_line(io_ctx.stderr, "error: expected 'diff' or 'sync' after 'mimir fmt order'; usage: mimir fmt order <diff|sync> [flags]")
		return .Usage_Or_Config
	}
	sub := args[0]
	if sub == "-h" || sub == "--help" {
		return .IO_Error if _write_fmt_order_help(io_ctx.stdout) != .None else .Ok
	}
	if sub == "diff" {
		return _cmd_fmt_order_diff(args[1:], io_ctx, allocator)
	}
	if sub == "sync" {
		return _cmd_fmt_order_sync(args[1:], io_ctx, allocator)
	}
	_write_err_line(io_ctx.stderr, "error: unknown subcommand '", sub, "' for 'mimir fmt order'; expected 'diff' or 'sync'")
	return .Usage_Or_Config
}

@(private = "file", require_results)
_load_fmt_order_project_config :: proc(
	explicit_cfg: string,
	json_mode: bool,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> (
	cfg: config.Config,
	code: Exit_Code,
) {
	resolved_cfg, cfg_owned, cfg_res_ok := _resolve_path_from_dir(io_ctx.cwd, explicit_cfg, allocator)
	if !cfg_res_ok {
		_write_err_line(io_ctx.stderr, "error: failed to resolve config path")
		return cfg, .IO_Error
	}
	defer if cfg_owned {
		delete(resolved_cfg, allocator)
	}

	start_dir := io_ctx.cwd if len(io_ctx.cwd) > 0 else "."
	loaded, cfg_status := config.load_config_discover(start_dir, resolved_cfg, allocator)
	cfg = loaded

	switch cfg_status {
	case .Not_Found:
		_write_err_line(io_ctx.stderr, "error: mimir.toml not found; run 'mimir init' or pass '--config <path>'")
		return cfg, .Usage_Or_Config
	case .IO_Error:
		_write_err_line(io_ctx.stderr, "error: failed to read configuration file")
		if len(cfg.diags.items) > 0 {
			_ = diag.format_bag_compact(io_ctx.stderr, &cfg.diags, &cfg.sf)
		}
		return cfg, .IO_Error
	case .Too_Large, .Invalid:
		fmt_err := diag.format_bag_jsonl(io_ctx.stdout, &cfg.diags, &cfg.sf) if json_mode else diag.format_bag_compact(io_ctx.stdout, &cfg.diags, &cfg.sf)
		if fmt_err != .None {
			return cfg, .IO_Error
		}
		return cfg, .Diag_Error
	case .Ok:
	}

	if !cfg.has_fmt {
		_write_err_line(io_ctx.stderr, "error: [fmt] section not configured in mimir.toml")
		return cfg, .Usage_Or_Config
	}

	return cfg, .Ok
}

// Handle `mimir fmt order diff [--json] [--config <path>]`.
@(private = "file", require_results)
_cmd_fmt_order_diff :: proc(
	args: []string,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	json_mode := false
	explicit_cfg := ""

	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "-h" || arg == "--help" {
			return .IO_Error if _write_fmt_order_help(io_ctx.stdout) != .None else .Ok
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
		if len(arg) > 0 && arg[0] == '-' {
			_write_err_line(io_ctx.stderr, "error: unknown flag '", arg, "' for 'mimir fmt order diff'")
		} else {
			_write_err_line(io_ctx.stderr, "error: unexpected argument '", arg, "' for 'mimir fmt order diff'")
		}
		return .Usage_Or_Config
	}

	cfg, cfg_code := _load_fmt_order_project_config(explicit_cfg, json_mode, io_ctx, allocator)
	defer config.config_destroy(&cfg)
	if cfg_code != .Ok {
		return cfg_code
	}

	rel_path := cfg.fmt.css_order
	if len(rel_path) == 0 {
		_write_err_line(io_ctx.stderr, `error: [fmt].css_order is disabled ("") in mimir.toml`)
		return .Usage_Or_Config
	}

	abs_path, abs_owned, abs_ok := _resolve_path_from_dir(cfg.project_root, rel_path, allocator)
	if !abs_ok {
		_write_err_line(io_ctx.stderr, "error: failed to resolve css_order path '", rel_path, "'")
		return .IO_Error
	}
	defer if abs_owned {
		delete(abs_path, allocator)
	}

	if !os.exists(abs_path) || os.is_directory(abs_path) {
		_write_err_line(io_ctx.stderr, "error: css_order file not found: '", rel_path, "'")
		return .Usage_Or_Config
	}

	raw, r_err := source.read_file_bounded(abs_path, source.DEFAULT_MAX_MANIFEST_FILE_BYTES, allocator)
	if r_err != .None {
		_write_err_line(io_ctx.stderr, "error: failed to read css_order file '", rel_path, "': ", source.bounded_read_error_string(r_err))
		return .IO_Error
	}
	defer delete(raw, allocator)
	raw_str := string(raw)

	css_cfg, bag, sf, ok := fmt_order.parse_css_order(rel_path, raw_str, allocator)
	defer fmt_order.css_order_destroy(&css_cfg)
	defer diag.bag_destroy(&bag)
	defer source.destroy(&sf)
	if !ok {
		if len(bag.items) > 0 {
			if json_mode {
				_ = diag.format_bag_jsonl(io_ctx.stdout, &bag, &sf)
			} else {
				_ = diag.format_bag_compact(io_ctx.stderr, &bag, &sf)
			}
		} else {
			_write_err_line(io_ctx.stderr, "error: invalid css_order file '", rel_path, "'")
		}
		return .Usage_Or_Config
	}

	diff := fmt_order.compute_css_order_diff(&css_cfg, allocator)
	defer fmt_order.css_order_diff_destroy(&diff)

	latest_tpl, latest_owned := config.load_central_template(
		"fmt/css-order.toml",
		config.default_css_order_template(),
		allocator,
	)
	defer if latest_owned {
		delete(latest_tpl, allocator)
	}
	tpl_status := config.inspect_managed_template(raw_str, latest_tpl)
	status_str := _managed_status_str(tpl_status)

	if json_mode {
		if _write_order_diff_json(io_ctx.stdout, rel_path, status_str, &diff) != .None {
			return .IO_Error
		}
		return .Ok
	}

	if _write_order_diff_compact(io_ctx.stdout, rel_path, tpl_status, status_str, &diff) != .None {
		return .IO_Error
	}
	return .Ok
}

@(private = "file", require_results)
_write_order_diff_compact :: proc(
	w: io.Writer,
	rel_path: string,
	tpl_status: config.Managed_Template_Status,
	status_str: string,
	diff: ^fmt_order.Css_Order_Diff,
) -> io.Error {
	m_buf: [24]u8 = ---
	t_buf: [24]u8 = ---
	_write_str(w, "css_order: ") or_return
	_write_str(w, rel_path) or_return
	_write_str(w, " (status=") or_return
	_write_str(w, status_str) or_return
	_write_str(w, ", missing=") or_return
	_write_str(w, strconv.write_int(m_buf[:], i64(len(diff.missing)), 10)) or_return
	_write_str(w, ", total=") or_return
	_write_str(w, strconv.write_int(t_buf[:], i64(css_props.CSS_PROP_COUNT), 10)) or_return
	_write_str(w, ")\n") or_return

	if len(diff.missing) == 0 {
		_write_str(w, "ok: all standard CSS properties are present\n") or_return
		return .None
	}

	for m in diff.missing {
		_write_str(w, "  + ") or_return
		_write_str(w, m.prop_name) or_return
		_write_str(w, " (") or_return
		_write_str(w, css_props.group_name(m.group)) or_return
		_write_str(w, "/") or_return
		_write_str(w, css_props.subgroup_name(m.subgroup)) or_return
		_write_str(w, " -> ") or_return
		if m.target_group_idx >= 0 {
			_write_str(w, m.target_group_name) or_return
			if len(m.insert_after_prop) > 0 {
				_write_str(w, " after ") or_return
				_write_str(w, m.insert_after_prop) or_return
			} else {
				_write_str(w, " at start") or_return
			}
		} else {
			_write_str(w, "new group ") or_return
			_write_str(w, m.target_group_name) or_return
		}
		_write_str(w, ")\n") or_return
	}

	if tpl_status == .Clean_Outdated {
		_write_str(w, "hint: run 'mimir fmt order sync' for a clean 1:1 template upgrade\n") or_return
	} else {
		_write_str(w, "hint: run 'mimir fmt order sync --merge' to insert missing properties or 'mimir fmt order sync --reset' to reset\n") or_return
	}
	return .None
}

@(private = "file", require_results)
_write_order_diff_json :: proc(
	w: io.Writer,
	rel_path: string,
	status_str: string,
	diff: ^fmt_order.Css_Order_Diff,
) -> io.Error {
	n_buf: [24]u8 = ---
	t_buf: [24]u8 = ---
	_write_str(w, `{"file":`) or_return
	_write_json_string(w, rel_path) or_return
	_write_str(w, `,"status":`) or_return
	_write_json_string(w, status_str) or_return
	_write_str(w, `,"total":`) or_return
	_write_str(w, strconv.write_int(t_buf[:], i64(css_props.CSS_PROP_COUNT), 10)) or_return
	_write_str(w, `,"missing_count":`) or_return
	_write_str(w, strconv.write_int(n_buf[:], i64(len(diff.missing)), 10)) or_return
	_write_str(w, `,"missing":[`) or_return

	for m, i in diff.missing {
		if i > 0 {
			_write_str(w, ",") or_return
		}
		_write_str(w, `{"property":`) or_return
		_write_json_string(w, m.prop_name) or_return
		_write_str(w, `,"group":`) or_return
		_write_json_string(w, css_props.group_name(m.group)) or_return
		_write_str(w, `,"subgroup":`) or_return
		_write_json_string(w, css_props.subgroup_name(m.subgroup)) or_return
		_write_str(w, `,"target_group":`) or_return
		_write_json_string(w, m.target_group_name) or_return
		_write_str(w, `,"insert_after":`) or_return
		_write_json_string(w, m.insert_after_prop) or_return
		_write_str(w, `,"reason":`) or_return
		_write_json_string(w, m.reason) or_return
		_write_str(w, "}") or_return
	}

	_write_str(w, "]}\n") or_return
	return .None
}

// Handle `mimir fmt order sync [--dry-run] [--merge] [--reset] [--yes] [--config <path>]`.
@(private = "file", require_results)
_cmd_fmt_order_sync :: proc(
	args: []string,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	dry_run := false
	do_merge := false
	do_reset := false
	explicit_cfg := ""

	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "-h" || arg == "--help" {
			return .IO_Error if _write_fmt_order_help(io_ctx.stdout) != .None else .Ok
		}
		if arg == "--dry-run" {
			dry_run = true
			continue
		}
		if arg == "--merge" {
			do_merge = true
			continue
		}
		if arg == "--reset" {
			do_reset = true
			continue
		}
		if arg == "--yes" {
			// Accepted for non-interactive scripting/agent ergonomics.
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
			_write_err_line(io_ctx.stderr, "error: unknown flag '", arg, "' for 'mimir fmt order sync'")
		} else {
			_write_err_line(io_ctx.stderr, "error: unexpected argument '", arg, "' for 'mimir fmt order sync'")
		}
		return .Usage_Or_Config
	}

	if do_merge && do_reset {
		_write_err_line(io_ctx.stderr, "error: '--merge' and '--reset' cannot be combined")
		return .Usage_Or_Config
	}

	cfg, cfg_code := _load_fmt_order_project_config(explicit_cfg, false, io_ctx, allocator)
	defer config.config_destroy(&cfg)
	if cfg_code != .Ok {
		return cfg_code
	}

	has_css := len(cfg.fmt.css_order) > 0
	has_imp := len(cfg.fmt.import_order) > 0
	if !has_css && !has_imp {
		_write_err_line(io_ctx.stderr, `error: neither [fmt].css_order nor [fmt].import_order is configured in mimir.toml`)
		return .Usage_Or_Config
	}

	// Case 1: --reset -> unconditionally write stamped latest template(s).
	if do_reset {
		if has_css {
			code := _reset_single_order_template(
				cfg.project_root,
				cfg.fmt.css_order,
				"fmt/css-order.toml",
				config.default_css_order_template(),
				dry_run,
				io_ctx,
				allocator,
			)
			if code != .Ok {
				return code
			}
		}
		if has_imp {
			code := _reset_single_order_template(
				cfg.project_root,
				cfg.fmt.import_order,
				"fmt/import-order.toml",
				config.default_import_order_template(),
				dry_run,
				io_ctx,
				allocator,
			)
			if code != .Ok {
				return code
			}
		}
		return .Ok
	}

	// Case 2: --merge -> semantic insertion of missing CSS properties only.
	if do_merge {
		if !has_css {
			_write_err_line(io_ctx.stderr, `error: [fmt].css_order is disabled ("") in mimir.toml; nothing to merge`)
			return .Usage_Or_Config
		}
		return _merge_css_order_file(cfg.project_root, cfg.fmt.css_order, dry_run, io_ctx, allocator)
	}

	// Case 3: Default sync -> inspect configured order files via SHA-256 managed template header.
	// Inspect all configured files before writing so customized files are never partially overwritten.
	_Sync_Item :: struct {
		rel_path:   string,
		abs_path:   string,
		abs_owned:  bool,
		latest_tpl: string,
		tpl_owned:  bool,
		proj_raw:   []u8,
		status:     config.Managed_Template_Status,
		is_css:     bool,
	}

	items: [2]_Sync_Item
	item_count := 0
	defer for i in 0 ..< item_count {
		if items[i].abs_owned {
			delete(items[i].abs_path, allocator)
		}
		if items[i].tpl_owned {
			delete(items[i].latest_tpl, allocator)
		}
		if items[i].proj_raw != nil {
			delete(items[i].proj_raw, allocator)
		}
	}

	Target_Spec :: struct {
		rel_path:    string,
		rel_subpath: string,
		embedded:    string,
		is_css:      bool,
	}
	specs: [2]Target_Spec
	spec_count := 0
	if has_css {
		specs[spec_count] = Target_Spec{
			rel_path    = cfg.fmt.css_order,
			rel_subpath = "fmt/css-order.toml",
			embedded    = config.default_css_order_template(),
			is_css      = true,
		}
		spec_count += 1
	}
	if has_imp {
		specs[spec_count] = Target_Spec{
			rel_path    = cfg.fmt.import_order,
			rel_subpath = "fmt/import-order.toml",
			embedded    = config.default_import_order_template(),
			is_css      = false,
		}
		spec_count += 1
	}

	refused := false
	for si in 0 ..< spec_count {
		spec := specs[si]
		abs_path, abs_owned, abs_ok := _resolve_path_from_dir(cfg.project_root, spec.rel_path, allocator)
		if !abs_ok {
			_write_err_line(io_ctx.stderr, "error: failed to resolve path '", spec.rel_path, "'")
			return .IO_Error
		}

		if !os.exists(abs_path) || os.is_directory(abs_path) {
			if abs_owned {
				delete(abs_path, allocator)
			}
			_write_err_line(
				io_ctx.stderr,
				"error: order file not found: '",
				spec.rel_path,
				"'; run 'mimir init' or 'mimir fmt order sync --reset'",
			)
			return .Usage_Or_Config
		}

		proj_raw, r_err := source.read_file_bounded(abs_path, source.DEFAULT_MAX_MANIFEST_FILE_BYTES, allocator)
		if r_err != .None {
			if abs_owned {
				delete(abs_path, allocator)
			}
			_write_err_line(io_ctx.stderr, "error: failed to read '", spec.rel_path, "': ", source.bounded_read_error_string(r_err))
			return .IO_Error
		}

		latest_tpl, tpl_owned := config.load_central_template(spec.rel_subpath, spec.embedded, allocator)
		status := config.inspect_managed_template(string(proj_raw), latest_tpl)

		items[item_count] = _Sync_Item{
			rel_path   = spec.rel_path,
			abs_path   = abs_path,
			abs_owned  = abs_owned,
			latest_tpl = latest_tpl,
			tpl_owned  = tpl_owned,
			proj_raw   = proj_raw,
			status     = status,
			is_css     = spec.is_css,
		}
		item_count += 1

		if status == .Modified_By_User || status == .Unmanaged {
			refused = true
		}
	}

	if refused {
		for i in 0 ..< item_count {
			it := &items[i]
			if it.status != .Modified_By_User && it.status != .Unmanaged {
				continue
			}
			status_str := _managed_status_str(it.status)
			if it.is_css {
				css_cfg, bag, sf, ok := fmt_order.parse_css_order(it.rel_path, string(it.proj_raw), allocator)
				defer fmt_order.css_order_destroy(&css_cfg)
				defer diag.bag_destroy(&bag)
				defer source.destroy(&sf)
				if ok {
					diff := fmt_order.compute_css_order_diff(&css_cfg, allocator)
					defer fmt_order.css_order_diff_destroy(&diff)
					n_buf: [24]u8 = ---
					n_str := strconv.write_int(n_buf[:], i64(len(diff.missing)), 10)
					_write_err_line(
						io_ctx.stderr,
						"error: ",
						it.rel_path,
						" was customized (",
						status_str,
						", ",
						n_str,
						" missing CSS properties); refusing to overwrite",
					)
				} else {
					_write_err_line(
						io_ctx.stderr,
						"error: ",
						it.rel_path,
						" was customized (",
						status_str,
						"); refusing to overwrite",
					)
				}
				_write_err_line(
					io_ctx.stderr,
					"hint: run 'mimir fmt order diff', 'mimir fmt order sync --merge', or 'mimir fmt order sync --reset'",
				)
			} else {
				_write_err_line(
					io_ctx.stderr,
					"error: ",
					it.rel_path,
					" was customized (",
					status_str,
					"); refusing to overwrite",
				)
				_write_err_line(
					io_ctx.stderr,
					"hint: run 'mimir fmt order sync --reset' to reset to the canonical template",
				)
			}
		}
		return .Usage_Or_Config
	}

	// All configured files are either Up_To_Date or Clean_Outdated -> perform safe 1:1 upgrades.
	for i in 0 ..< item_count {
		it := &items[i]
		switch it.status {
		case .Up_To_Date:
			if _write_str(io_ctx.stdout, "ok: ") != .None ||
				_write_str(io_ctx.stdout, it.rel_path) != .None ||
				_write_str(io_ctx.stdout, " is up to date\n") != .None {
				return .IO_Error
			}

		case .Clean_Outdated:
			stamped, s_err := config.stamp_managed_template(it.latest_tpl, allocator)
			if s_err != .None {
				_write_err_line(io_ctx.stderr, "error: out of memory")
				return .IO_Error
			}
			defer delete(stamped, allocator)

			if dry_run {
				if _write_str(io_ctx.stdout, "dry-run: would update ") != .None ||
					_write_str(io_ctx.stdout, it.rel_path) != .None ||
					_write_str(io_ctx.stdout, " (1:1 template upgrade)\n") != .None {
					return .IO_Error
				}
			} else {
				if w_err := _atomic_write_file(it.abs_path, stamped, allocator); w_err != nil {
					_write_err_line(io_ctx.stderr, "error: failed to write '", it.rel_path, "': ", os.error_string(w_err))
					return .IO_Error
				}
				if _write_str(io_ctx.stdout, "updated ") != .None ||
					_write_str(io_ctx.stdout, it.rel_path) != .None ||
					_write_str(io_ctx.stdout, " (1:1 template upgrade)\n") != .None {
					return .IO_Error
				}
			}

		case .Modified_By_User, .Unmanaged:
			// Already handled above.
		}
	}

	return .Ok
}

@(private = "file", require_results)
_reset_single_order_template :: proc(
	project_root: string,
	rel_path: string,
	rel_subpath: string,
	embedded_fallback: string,
	dry_run: bool,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	abs_path, abs_owned, abs_ok := _resolve_path_from_dir(project_root, rel_path, allocator)
	if !abs_ok {
		_write_err_line(io_ctx.stderr, "error: failed to resolve path '", rel_path, "'")
		return .IO_Error
	}
	defer if abs_owned {
		delete(abs_path, allocator)
	}

	latest_tpl, tpl_owned := config.load_central_template(rel_subpath, embedded_fallback, allocator)
	defer if tpl_owned {
		delete(latest_tpl, allocator)
	}

	stamped, s_err := config.stamp_managed_template(latest_tpl, allocator)
	if s_err != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	defer delete(stamped, allocator)

	if dry_run {
		if _write_str(io_ctx.stdout, "dry-run: would reset ") != .None ||
			_write_str(io_ctx.stdout, rel_path) != .None ||
			_write_str(io_ctx.stdout, "\n") != .None {
			return .IO_Error
		}
		return .Ok
	}

	parent := os.dir(abs_path)
	if len(parent) > 0 && !os.is_directory(parent) {
		if mk_err := os.make_directory_all(parent); mk_err != nil {
			_write_err_line(io_ctx.stderr, "error: failed to create directory for '", rel_path, "': ", os.error_string(mk_err))
			return .IO_Error
		}
	}

	if w_err := _atomic_write_file(abs_path, stamped, allocator); w_err != nil {
		_write_err_line(io_ctx.stderr, "error: failed to write '", rel_path, "': ", os.error_string(w_err))
		return .IO_Error
	}

	if _write_str(io_ctx.stdout, "reset ") != .None ||
		_write_str(io_ctx.stdout, rel_path) != .None ||
		_write_str(io_ctx.stdout, "\n") != .None {
		return .IO_Error
	}
	return .Ok
}

@(private = "file", require_results)
_merge_css_order_file :: proc(
	project_root: string,
	rel_path: string,
	dry_run: bool,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	abs_path, abs_owned, abs_ok := _resolve_path_from_dir(project_root, rel_path, allocator)
	if !abs_ok {
		_write_err_line(io_ctx.stderr, "error: failed to resolve path '", rel_path, "'")
		return .IO_Error
	}
	defer if abs_owned {
		delete(abs_path, allocator)
	}

	if !os.exists(abs_path) || os.is_directory(abs_path) {
		_write_err_line(io_ctx.stderr, "error: css_order file not found: '", rel_path, "'; run 'mimir fmt order sync --reset'")
		return .Usage_Or_Config
	}

	raw, r_err := source.read_file_bounded(abs_path, source.DEFAULT_MAX_MANIFEST_FILE_BYTES, allocator)
	if r_err != .None {
		_write_err_line(io_ctx.stderr, "error: failed to read '", rel_path, "': ", source.bounded_read_error_string(r_err))
		return .IO_Error
	}
	defer delete(raw, allocator)
	raw_str := string(raw)

	css_cfg, bag, sf, ok := fmt_order.parse_css_order(rel_path, raw_str, allocator)
	defer fmt_order.css_order_destroy(&css_cfg)
	defer diag.bag_destroy(&bag)
	defer source.destroy(&sf)
	if !ok {
		if len(bag.items) > 0 {
			_ = diag.format_bag_compact(io_ctx.stderr, &bag, &sf)
		} else {
			_write_err_line(io_ctx.stderr, "error: invalid css_order file '", rel_path, "'")
		}
		return .Usage_Or_Config
	}

	diff := fmt_order.compute_css_order_diff(&css_cfg, allocator)
	defer fmt_order.css_order_diff_destroy(&diff)

	if len(diff.missing) == 0 {
		if _write_str(io_ctx.stdout, "ok: ") != .None ||
			_write_str(io_ctx.stdout, rel_path) != .None ||
			_write_str(io_ctx.stdout, " is already complete (0 missing CSS properties)\n") != .None {
			return .IO_Error
		}
		return .Ok
	}

	merged, added, m_ok := fmt_order.merge_missing_css_props(raw_str, &css_cfg, &diff, allocator)
	if !m_ok {
		_write_err_line(io_ctx.stderr, "error: failed to semantically merge missing CSS properties into '", rel_path, "'")
		return .IO_Error
	}
	defer delete(merged, allocator)

	// Verify merged output parses strictly cleanly before touching disk.
	v_cfg, v_bag, v_sf, v_ok := fmt_order.parse_css_order(rel_path, merged, allocator)
	fmt_order.css_order_destroy(&v_cfg)
	diag.bag_destroy(&v_bag)
	source.destroy(&v_sf)
	if !v_ok {
		_write_err_line(io_ctx.stderr, "error: merged css_order failed validation; file left untouched")
		return .IO_Error
	}

	if !dry_run {
		if w_err := _atomic_write_file(abs_path, merged, allocator); w_err != nil {
			_write_err_line(io_ctx.stderr, "error: failed to write '", rel_path, "': ", os.error_string(w_err))
			return .IO_Error
		}
	}

	n_buf: [24]u8 = ---
	prefix := "dry-run: would merge " if dry_run else "merged "
	if _write_str(io_ctx.stdout, prefix) != .None ||
		_write_str(io_ctx.stdout, strconv.write_int(n_buf[:], i64(added), 10)) != .None ||
		_write_str(io_ctx.stdout, " missing CSS properties into ") != .None ||
		_write_str(io_ctx.stdout, rel_path) != .None ||
		_write_str(io_ctx.stdout, "\n") != .None {
		return .IO_Error
	}

	show_n := min(len(diff.missing), 20)
	for i in 0 ..< show_n {
		m := diff.missing[i]
		if _write_str(io_ctx.stdout, "  + ") != .None ||
			_write_str(io_ctx.stdout, m.prop_name) != .None ||
			_write_str(io_ctx.stdout, " -> ") != .None ||
			_write_str(io_ctx.stdout, m.target_group_name) != .None ||
			_write_str(io_ctx.stdout, "\n") != .None {
			return .IO_Error
		}
	}
	if len(diff.missing) > show_n {
		rem_buf: [24]u8 = ---
		if _write_str(io_ctx.stdout, "  ... (+") != .None ||
			_write_str(io_ctx.stdout, strconv.write_int(rem_buf[:], i64(len(diff.missing) - show_n), 10)) != .None ||
			_write_str(io_ctx.stdout, " more)\n") != .None {
			return .IO_Error
		}
	}

	return .Ok
}
