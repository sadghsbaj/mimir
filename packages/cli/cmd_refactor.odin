#+vet explicit-allocators
package mimir_cli

import "core:fmt"
import "core:io"
import "core:mem"
import "core:strconv"
import "mimir:diag"
import config "../config"
import refactor "../refactor"

@(private = "file")
_REFACTOR_MOVE_HELP :: "usage: mimir refactor move <src> <dst> [--dry-run] [--no-verify] [--config <path>] [--threads <N>] [--json]\n" +
	"Move a workspace file and atomically rewrite all outgoing & incoming imports across JS/TS/JSX/TSX/Svelte/Astro/CSS.\n" +
	"flags:\n" +
	"  --dry-run        Preview move summary and unified diffs without modifying disk\n" +
	"  --no-verify      Skip in-memory pre-write re-parse verification\n" +
	"  --config <path>  Explicit path to mimir.toml\n" +
	"  --threads <N>    Worker threads (0..256; 0 = auto)\n" +
	"  --json           Output strict RFC 8259 JSONL\n" +
	"  -h, --help       Show help\n"

// Handle `mimir refactor <subcommand> [args] [flags]`.
@(private = "package", require_results)
_cmd_refactor :: proc(
	args: []string,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	want_json := _refactor_args_want_json(args)
	for arg in args {
		if _refactor_str_has_nul(arg) {
			_emit_refactor_error(io_ctx.stderr, want_json, "invalid_options", "argument must not contain NUL bytes")
			return .Usage_Or_Config
		}
	}

	if len(args) == 0 {
		_emit_refactor_error(io_ctx.stderr, want_json, "usage_error", "missing subcommand for 'refactor'; usage: mimir refactor <move|rename> [args] [flags]")
		return .Usage_Or_Config
	}

	if args[0] == "-h" || args[0] == "--help" {
		if len(args) > 1 {
			msg := fmt.aprintf("unexpected argument '%s' after '%s'", args[1], args[0], allocator = allocator)
			_emit_refactor_error(io_ctx.stderr, want_json, "usage_error", msg)
			delete(msg, allocator)
			return .Usage_Or_Config
		}
		_, err := write_command_help(io_ctx.stdout, "refactor")
		return .IO_Error if err != .None else .Ok
	}

	switch args[0] {
	case "move":
		return _cmd_refactor_move(args[1:], io_ctx, allocator)
	case "rename":
		return _cmd_refactor_rename(args[1:], io_ctx, allocator)
	}

	msg := fmt.aprintf("unknown subcommand '%s' for 'refactor'; run 'mimir help refactor'", args[0], allocator = allocator)
	_emit_refactor_error(io_ctx.stderr, want_json, "usage_error", msg)
	delete(msg, allocator)
	return .Usage_Or_Config
}

// Handle `mimir refactor move <src> <dst> [--dry-run] [--no-verify] [--config <path>] [--threads <N>] [--json]`.
@(private = "file", require_results)
_cmd_refactor_move :: proc(
	args: []string,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	dry_run := false
	no_verify := false
	json_mode := _refactor_args_want_json(args)
	explicit_cfg := ""
	threads_override := 0
	has_threads_override := false
	stop_flags := false

	pos: [2]string
	pos_count := 0

	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if !stop_flags {
			if arg == "--" {
				stop_flags = true
				continue
			}
			if arg == "-h" || arg == "--help" {
				if _write_str(io_ctx.stdout, _REFACTOR_MOVE_HELP) != .None {
					return .IO_Error
				}
				return .Ok
			}
			if arg == "--dry-run" {
				dry_run = true
				continue
			}
			if arg == "--no-verify" {
				no_verify = true
				continue
			}
			if arg == "--json" {
				json_mode = true
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--config"); matched {
				if !ok {
					_emit_refactor_error(io_ctx.stderr, json_mode, "usage_error", "'--config' requires a non-empty file path")
					return .Usage_Or_Config
				}
				explicit_cfg = val
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--threads"); matched {
				if !ok {
					_emit_refactor_error(io_ctx.stderr, json_mode, "usage_error", "'--threads' requires an integer in 0..256")
					return .Usage_Or_Config
				}
				n, n_ok := _parse_non_neg_int_refactor(val)
				if !n_ok || n < 0 || n > config.MAX_THREADS {
					_emit_refactor_error(io_ctx.stderr, json_mode, "usage_error", "'--threads' must be an integer in 0..256")
					return .Usage_Or_Config
				}
				threads_override = n
				has_threads_override = true
				continue
			}
			if len(arg) > 0 && arg[0] == '-' {
				msg := fmt.aprintf("unknown flag '%s' for 'refactor move'; run 'mimir refactor move --help'", arg, allocator = allocator)
				_emit_refactor_error(io_ctx.stderr, json_mode, "usage_error", msg)
				delete(msg, allocator)
				return .Usage_Or_Config
			}
		}

		if pos_count >= 2 {
			msg := fmt.aprintf("unexpected positional argument '%s'; usage: mimir refactor move <src> <dst> [flags]", arg, allocator = allocator)
			_emit_refactor_error(io_ctx.stderr, json_mode, "usage_error", msg)
			delete(msg, allocator)
			return .Usage_Or_Config
		}
		pos[pos_count] = arg
		pos_count += 1
	}

	if pos_count < 2 {
		_emit_refactor_error(io_ctx.stderr, json_mode, "usage_error", "'refactor move' requires <src> and <dst>; usage: mimir refactor move <src> <dst> [flags]")
		return .Usage_Or_Config
	}

	// 1. Discover and strictly validate `mimir.toml` (works with `[workspace]` alone).
	resolved_cfg, cfg_owned, cfg_res_ok := _resolve_path_from_dir(io_ctx.cwd, explicit_cfg, allocator)
	if !cfg_res_ok {
		_emit_refactor_error(io_ctx.stderr, json_mode, "io_error", "failed to resolve config path")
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
		_emit_refactor_error(io_ctx.stderr, json_mode, "config_not_found", "mimir.toml not found; run 'mimir init' or pass '--config <path>'")
		return .Usage_Or_Config
	case .IO_Error:
		_emit_refactor_error(io_ctx.stderr, json_mode, "io_error", "failed to read configuration file")
		if !json_mode && len(cfg.diags.items) > 0 {
			_ = diag.format_bag_compact(io_ctx.stderr, &cfg.diags, &cfg.sf)
		}
		return .IO_Error
	case .Invalid, .Too_Large:
		if json_mode {
			_ = diag.format_bag_jsonl(io_ctx.stdout, &cfg.diags, &cfg.sf)
		} else {
			_ = diag.format_bag_compact(io_ctx.stderr, &cfg.diags, &cfg.sf)
		}
		return .Diag_Error
	case .Ok:
	}

	eff_threads := threads_override if has_threads_override else cfg.workspace.threads

	// 2. Execute `refactor_move`.
	move_opts := refactor.Move_Options{
		project_root = cfg.project_root,
		cwd          = start_dir,
		src          = pos[0],
		dst          = pos[1],
		cfg          = &cfg,
		threads      = eff_threads,
		dry_run      = dry_run,
		no_verify    = no_verify,
	}

	res, r_err := refactor.refactor_move(move_opts, allocator)
	defer refactor.move_result_destroy(&res)

	if r_err != .None {
		detail := res.error_detail if len(res.error_detail) > 0 else _refactor_err_fallback_msg(r_err)
		_emit_refactor_error(io_ctx.stderr, json_mode, _refactor_err_code(r_err), detail)
		return _refactor_err_to_exit_code(r_err)
	}

	// 3. Emit deterministic compact or strict RFC 8259 JSONL output on `stdout`.
	if json_mode {
		if _write_refactor_move_jsonl(io_ctx.stdout, &res) != .None {
			return .IO_Error
		}
		return .Ok
	}

	if _write_refactor_move_compact(io_ctx.stdout, &res, allocator) != .None {
		return .IO_Error
	}
	return .Ok
}

// =============================================================================
// Output Formatters (Compact & Strict RFC 8259 JSONL)
// =============================================================================

@(private = "file", require_results)
_write_refactor_move_compact :: proc(
	w: io.Writer,
	res: ^refactor.Move_Result,
	allocator: mem.Allocator,
) -> io.Error {
	if res.dry_run {
		_write_str(w, "dry-run move: ") or_return
	} else {
		_write_str(w, "move: ") or_return
	}
	_write_str(w, res.src_rel) or_return
	_write_str(w, " -> ") or_return
	_write_str(w, res.dst_rel) or_return
	_write_str(w, "\n") or_return

	e_buf: [24]u8 = ---
	f_buf: [24]u8 = ---
	_write_str(w, "ok: rewrote ") or_return
	_write_str(w, strconv.write_int(e_buf[:], i64(res.total_edits), 10)) or_return
	_write_str(w, " import(s) across ") or_return
	_write_str(w, strconv.write_int(f_buf[:], i64(len(res.files_edited)), 10)) or_return
	if res.verified {
		_write_str(w, " file(s) (verified)\n") or_return
	} else {
		_write_str(w, " file(s) (unverified)\n") or_return
	}

	if res.dry_run {
		// Emit unified diff for moved file (if outgoing imports changed) and all modified importers.
		if res.moved_old_text != res.moved_new_text {
			refactor.write_refactor_moved_diff(
				w,
				res.src_rel,
				res.dst_rel,
				res.moved_old_text,
				res.moved_new_text,
				allocator,
			) or_return
		}
		for &plan in res.files_edited {
			if plan.is_moved {
				continue
			}
			refactor.write_refactor_unified_diff(
				w,
				plan.rel_path,
				plan.old_text,
				plan.new_text,
				allocator,
			) or_return
		}
	} else {
		l_buf: [24]u8 = ---
		for &plan in res.files_edited {
			for &e in plan.edits {
				_write_str(w, "  ") or_return
				_write_str(w, plan.rel_path) or_return
				_write_str(w, ":") or_return
				_write_str(w, strconv.write_int(l_buf[:], i64(e.line), 10)) or_return
				_write_str(w, "  ") or_return
				_write_str(w, e.old_text) or_return
				_write_str(w, " -> ") or_return
				_write_str(w, e.new_text) or_return
				_write_str(w, "\n") or_return
			}
		}
	}

	// Always emit caveats/warnings explicitly.
	wl_buf: [24]u8 = ---
	for &warn in res.warnings {
		_write_str(w, "warning [") or_return
		_write_str(w, warn.code) or_return
		_write_str(w, "]: ") or_return
		_write_str(w, warn.path) or_return
		if warn.line > 0 {
			_write_str(w, ":") or_return
			_write_str(w, strconv.write_int(wl_buf[:], i64(warn.line), 10)) or_return
		}
		_write_str(w, ": ") or_return
		_write_str(w, warn.message) or_return
		_write_str(w, "\n") or_return
	}

	return .None
}

@(private = "file", require_results)
_write_refactor_move_jsonl :: proc(w: io.Writer, res: ^refactor.Move_Result) -> io.Error {
	// 1. Move event line.
	_write_str(w, `{"type":"move","from":`) or_return
	_write_json_string(w, res.src_rel) or_return
	_write_str(w, `,"to":`) or_return
	_write_json_string(w, res.dst_rel) or_return
	_write_str(w, `,"dry_run":`) or_return
	_write_str(w, "true" if res.dry_run else "false") or_return
	_write_str(w, "}\n") or_return

	// 2. Per-edit lines.
	n_buf: [24]u8 = ---
	for &plan in res.files_edited {
		for &e in plan.edits {
			_write_str(w, `{"type":"edit","path":`) or_return
			_write_json_string(w, plan.rel_path) or_return
			_write_str(w, `,"line":`) or_return
			_write_str(w, strconv.write_int(n_buf[:], i64(e.line), 10)) or_return
			_write_str(w, `,"old":`) or_return
			_write_json_string(w, e.old_text) or_return
			_write_str(w, `,"new":`) or_return
			_write_json_string(w, e.new_text) or_return
			_write_str(w, "}\n") or_return
		}
	}

	// 3. Optional warning lines.
	for &warn in res.warnings {
		_write_str(w, `{"type":"warning","code":`) or_return
		_write_json_string(w, warn.code) or_return
		_write_str(w, `,"path":`) or_return
		_write_json_string(w, warn.path) or_return
		_write_str(w, `,"line":`) or_return
		_write_str(w, strconv.write_int(n_buf[:], i64(warn.line), 10)) or_return
		_write_str(w, `,"message":`) or_return
		_write_json_string(w, warn.message) or_return
		_write_str(w, "}\n") or_return
	}

	// 4. Summary line.
	_write_str(w, `{"type":"refactor_summary","command":"move","from":`) or_return
	_write_json_string(w, res.src_rel) or_return
	_write_str(w, `,"to":`) or_return
	_write_json_string(w, res.dst_rel) or_return
	_write_str(w, `,"dry_run":`) or_return
	_write_str(w, "true" if res.dry_run else "false") or_return
	_write_str(w, `,"verified":`) or_return
	_write_str(w, "true" if res.verified else "false") or_return
	_write_str(w, `,"files_modified":`) or_return
	_write_str(w, strconv.write_int(n_buf[:], i64(len(res.files_edited)), 10)) or_return
	_write_str(w, `,"edits":`) or_return
	_write_str(w, strconv.write_int(n_buf[:], i64(res.total_edits), 10)) or_return
	_write_str(w, `,"warnings":`) or_return
	_write_str(w, strconv.write_int(n_buf[:], i64(len(res.warnings)), 10)) or_return
	_write_str(w, "}\n") or_return

	return .None
}

// =============================================================================
// Helpers
// =============================================================================

@(private = "package", require_results)
_refactor_args_want_json :: proc "contextless" (args: []string) -> bool {
	for arg in args {
		if arg == "--" {
			break
		}
		if arg == "--json" {
			return true
		}
	}
	return false
}

@(private = "package")
_emit_refactor_error :: proc(w: io.Writer, json_mode: bool, code: string, message: string) {
	if json_mode {
		_ = _write_str(w, `{"type":"error","code":`)
		_ = _write_json_string(w, code)
		_ = _write_str(w, `,"message":`)
		_ = _write_json_string(w, message)
		_ = _write_str(w, "}\n")
		return
	}
	_write_err_line(w, "error: ", message)
}

@(private = "file", require_results)
_refactor_err_code :: proc "contextless" (err: refactor.Refactor_Error) -> string {
	switch err {
	case .None:
		return "ok"
	case .Invalid_Options:
		return "invalid_options"
	case .Path_Escape:
		return "path_escape"
	case .Source_Not_Found:
		return "source_not_found"
	case .Source_Not_Regular:
		return "source_not_regular"
	case .Same_Path:
		return "same_path"
	case .Dest_Exists:
		return "dest_exists"
	case .Dialect_Mismatch:
		return "dialect_mismatch"
	case .Edit_Overlap:
		return "edit_overlap"
	case .Edit_Out_Of_Bounds:
		return "edit_out_of_bounds"
	case .Verify_Failed:
		return "verify_failed"
	case .Map_Sync_Failed:
		return "map_sync_failed"
	case .IO_Error:
		return "io_error"
	case .OOM:
		return "oom"
	}
	return "refactor_error"
}

@(private = "file", require_results)
_refactor_err_to_exit_code :: proc "contextless" (err: refactor.Refactor_Error) -> Exit_Code {
	switch err {
	case .None:
		return .Ok
	case .Invalid_Options, .Path_Escape:
		return .Usage_Or_Config
	case .Source_Not_Found, .Source_Not_Regular, .Same_Path, .Dest_Exists, .Dialect_Mismatch, .Verify_Failed:
		return .Diag_Error
	case .Edit_Overlap, .Edit_Out_Of_Bounds, .Map_Sync_Failed, .IO_Error, .OOM:
		return .IO_Error
	}
	return .IO_Error
}

@(private = "file", require_results)
_refactor_err_fallback_msg :: proc "contextless" (err: refactor.Refactor_Error) -> string {
	switch err {
	case .None:
		return ""
	case .Invalid_Options:
		return "invalid refactor options"
	case .Path_Escape:
		return "path escapes project root"
	case .Source_Not_Found:
		return "source file not found"
	case .Source_Not_Regular:
		return "source path is not a regular file"
	case .Same_Path:
		return "source and destination are identical"
	case .Dest_Exists:
		return "destination already exists"
	case .Dialect_Mismatch:
		return "incompatible cross-dialect move"
	case .Edit_Overlap:
		return "internal overlapping edit span"
	case .Edit_Out_Of_Bounds:
		return "internal out-of-bounds edit span"
	case .Verify_Failed:
		return "pre-write syntax verification failed"
	case .Map_Sync_Failed:
		return "failed to sync workspace map index"
	case .IO_Error:
		return "filesystem I/O error during refactor"
	case .OOM:
		return "out of memory"
	}
	return "refactor error"
}

@(private = "file", require_results)
_refactor_str_has_nul :: proc "contextless" (s: string) -> bool {
	for i in 0 ..< len(s) {
		if s[i] == 0 {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_parse_non_neg_int_refactor :: proc "contextless" (s: string) -> (int, bool) {
	if len(s) == 0 {
		return 0, false
	}
	val := 0
	for i in 0 ..< len(s) {
		ch := s[i]
		if ch < '0' || ch > '9' {
			return 0, false
		}
		if val > 100_000 {
			return 0, false
		}
		val = val * 10 + int(ch - '0')
	}
	return val, true
}
