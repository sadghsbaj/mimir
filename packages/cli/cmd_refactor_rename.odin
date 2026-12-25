#+vet explicit-allocators
package mimir_cli

import "core:fmt"
import "core:io"
import "core:mem"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"
import "mimir:diag"
import fmt_ir "mimir_fmt:ir"
import config "../config"
import refactor "../refactor"

// =============================================================================
// Self-Contained Help & Parsed Arguments for `mimir refactor rename`
// =============================================================================

@(private = "file")
_REFACTOR_RENAME_HELP :: "usage: mimir refactor rename <target> <newName> [--dry-run] [--no-verify] [--config <path>] [--threads <N>] [--json]\n" +
	"AST-exact, scope-aware multi-file symbol rename with collision detection and pre-write parse verification.\n" +
	"targets: file:line[:col], file#qualname, or bare symbol\n" +
	"flags:\n" +
	"  --dry-run        Preview unified diff and planned edits without modifying disk\n" +
	"  --no-verify      Skip in-memory post-edit parse verification\n" +
	"  --config <path>  Explicit path to mimir.toml\n" +
	"  --threads <N>    Worker threads (0..256; 0 = auto)\n" +
	"  --json           Output strict RFC 8259 JSONL\n" +
	"  -h, --help       Show help\n"

@(private = "file")
_Rename_CLI_Args :: struct {
	target:               string,
	new_name:             string,
	explicit_cfg:         string,
	dry_run:              bool,
	no_verify:            bool,
	json_mode:            bool,
	threads_override:     int,
	has_threads_override: bool,
}

// Handle `mimir refactor rename <target> <newName> [flags]`.
// Wired in 1 line from `cmd_refactor.odin`.
@(private = "package", require_results)
_cmd_refactor_rename :: proc(
	args: []string,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	want_json := _refactor_args_want_json(args)

	// B2: Reject NUL bytes in any CLI argument upfront!
	for arg in args {
		if _str_has_nul(arg) {
			_emit_refactor_error(io_ctx.stderr, want_json, "invalid_options", "argument contains invalid NUL byte")
			return .Usage_Or_Config
		}
	}

	parsed, help_req, parse_code := _parse_rename_cli_args(args, want_json, io_ctx, allocator)
	if parse_code != .Ok {
		return parse_code
	}
	if help_req {
		if _write_str(io_ctx.stdout, _REFACTOR_RENAME_HELP) != .None {
			return .IO_Error
		}
		return .Ok
	}

	// 1. Discover & load `mimir.toml` (or explicit `--config`).
	resolved_cfg, cfg_owned, cfg_res_ok := _resolve_path_from_dir(io_ctx.cwd, parsed.explicit_cfg, allocator)
	if !cfg_res_ok {
		_emit_refactor_error(io_ctx.stderr, parsed.json_mode, "io_error", "failed to resolve config path")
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
		_emit_refactor_error(io_ctx.stderr, parsed.json_mode, "config_not_found", "mimir.toml not found; run 'mimir init' or pass '--config <path>'")
		return .Usage_Or_Config
	case .IO_Error:
		_emit_refactor_error(io_ctx.stderr, parsed.json_mode, "io_error", "failed to read configuration file")
		if !parsed.json_mode && len(cfg.diags.items) > 0 {
			_ = diag.format_bag_compact(io_ctx.stderr, &cfg.diags, &cfg.sf)
		}
		return .IO_Error
	case .Too_Large, .Invalid:
		fmt_err := diag.format_bag_jsonl(io_ctx.stdout, &cfg.diags, &cfg.sf) if parsed.json_mode else diag.format_bag_compact(io_ctx.stdout, &cfg.diags, &cfg.sf)
		if fmt_err != .None {
			return .IO_Error
		}
		return .Diag_Error
	case .Ok:
	}

	// 2. Normalize target file path relative to `cfg.project_root` (symlink/escape safe via `_normalize_path_within_root`!).
	norm_target, norm_owned, norm_status, norm_ok := _rename_normalize_cli_target(
		parsed.target,
		start_dir,
		cfg.project_root,
		allocator,
	)
	if !norm_ok {
		msg := fmt.aprintf("failed to resolve target '%s'", parsed.target, allocator = allocator)
		_emit_refactor_error(io_ctx.stderr, parsed.json_mode, "io_error", msg)
		delete(msg, allocator)
		return .IO_Error
	}
	defer if norm_owned {
		delete(norm_target, allocator)
	}
	if norm_status == .Escaped {
		msg := fmt.aprintf("target path '%s' escapes project root", parsed.target, allocator = allocator)
		_emit_refactor_error(io_ctx.stderr, parsed.json_mode, "path_escape", msg)
		delete(msg, allocator)
		return .Usage_Or_Config
	}
	if norm_status == .Invalid_Root_File {
		msg := fmt.aprintf("invalid target '%s': file part must refer to a file, not the project root", parsed.target, allocator = allocator)
		_emit_refactor_error(io_ctx.stderr, parsed.json_mode, "invalid_options", msg)
		delete(msg, allocator)
		return .Usage_Or_Config
	}

	// 3. Execute compiler-grade multi-file rename engine.
	res, r_err := refactor.run_rename(refactor.Rename_Options{
		project_root = cfg.project_root,
		cfg          = &cfg,
		target       = norm_target,
		new_name     = parsed.new_name,
		dry_run      = parsed.dry_run,
		no_verify    = parsed.no_verify,
		threads      = parsed.threads_override if parsed.has_threads_override else cfg.workspace.threads,
	}, allocator)
	defer refactor.rename_result_destroy(&res)

	if r_err != .None {
		return _report_rename_error(r_err, &res, parsed.target, parsed.new_name, parsed.json_mode, io_ctx, allocator)
	}

	// 4. Emit compact or strict RFC 8259 JSONL output.
	if parsed.json_mode {
		if _write_rename_jsonl(io_ctx.stdout, &res) != .None {
			return .IO_Error
		}
		return .Ok
	}

	if _write_rename_compact(io_ctx.stdout, &res, allocator) != .None {
		return .IO_Error
	}
	return .Ok
}

// =============================================================================
// Flag & Positional Argument Parsing
// =============================================================================

@(private = "file", require_results)
_parse_rename_cli_args :: proc(
	args: []string,
	want_json: bool,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> (
	out: _Rename_CLI_Args,
	help_requested: bool,
	code: Exit_Code,
) {
	out.json_mode = want_json
	end_of_flags := false
	pos_count := 0

	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if !end_of_flags {
			if arg == "--" {
				end_of_flags = true
				continue
			}
			if arg == "-h" || arg == "--help" {
				if i + 1 < len(args) {
					msg := fmt.aprintf("unexpected argument '%s' after '%s'", args[i + 1], arg, allocator = allocator)
					_emit_refactor_error(io_ctx.stderr, out.json_mode, "usage_error", msg)
					delete(msg, allocator)
					return {}, false, .Usage_Or_Config
				}
				return out, true, .Ok
			}
			if arg == "--dry-run" {
				out.dry_run = true
				continue
			}
			if arg == "--no-verify" {
				out.no_verify = true
				continue
			}
			if arg == "--json" {
				out.json_mode = true
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--config"); matched {
				if !ok {
					_emit_refactor_error(io_ctx.stderr, out.json_mode, "usage_error", "'--config' requires a non-empty file path")
					return {}, false, .Usage_Or_Config
				}
				out.explicit_cfg = val
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--threads"); matched {
				if !ok {
					_emit_refactor_error(io_ctx.stderr, out.json_mode, "usage_error", "'--threads' requires an integer in 0..256")
					return {}, false, .Usage_Or_Config
				}
				parsed_n, p_ok := strconv.parse_int(val, 10)
				if !p_ok || parsed_n < 0 || parsed_n > config.MAX_THREADS {
					msg := fmt.aprintf("invalid '--threads' value '%s' (expected integer 0..256)", val, allocator = allocator)
					_emit_refactor_error(io_ctx.stderr, out.json_mode, "usage_error", msg)
					delete(msg, allocator)
					return {}, false, .Usage_Or_Config
				}
				out.threads_override = parsed_n
				out.has_threads_override = true
				continue
			}

			// B3 + BUG-4A-9: Strictly reject unknown flags (including typos like `--dryrun` / `--bogus`)!
			// Never accept leading `-` at `pos_count == 0` before `--`.
			// At `pos_count == 1`, allow CSS `--custom-prop` `<newName>` for ANY target form
			// (`file#--var`, `file:line[:col]`, or bare symbol) as long as it is NOT a known/typo CLI flag.
			if len(arg) > 0 && arg[0] == '-' {
				is_css_var_new_name := pos_count == 1 &&
					len(arg) >= 3 && arg[0] == '-' && arg[1] == '-' &&
					!strings.has_prefix(arg, "--dry") &&
					!strings.has_prefix(arg, "--no-") &&
					!strings.has_prefix(arg, "--json") &&
					!strings.has_prefix(arg, "--config") &&
					!strings.has_prefix(arg, "--thread") &&
					!strings.has_prefix(arg, "--help") &&
					!strings.has_prefix(arg, "--include-heuristic") &&
					!strings.has_prefix(arg, "--force")
				if !is_css_var_new_name {
					msg := fmt.aprintf("unknown flag '%s'; run 'mimir refactor rename --help'", arg, allocator = allocator)
					_emit_refactor_error(io_ctx.stderr, out.json_mode, "usage_error", msg)
					delete(msg, allocator)
					return {}, false, .Usage_Or_Config
				}
			}
		}

		if pos_count == 0 {
			out.target = arg
			pos_count = 1
		} else if pos_count == 1 {
			out.new_name = arg
			pos_count = 2
		} else {
			msg := fmt.aprintf("unexpected positional argument '%s'; usage: mimir refactor rename <target> <newName> [flags]", arg, allocator = allocator)
			_emit_refactor_error(io_ctx.stderr, out.json_mode, "usage_error", msg)
			delete(msg, allocator)
			return {}, false, .Usage_Or_Config
		}
	}

	if pos_count < 2 {
		_emit_refactor_error(io_ctx.stderr, out.json_mode, "usage_error", "'mimir refactor rename' requires <target> and <newName>; run 'mimir refactor rename --help'")
		return {}, false, .Usage_Or_Config
	}

	return out, false, .Ok
}

// =============================================================================
// Target Path Normalization (Symlink-Safe, Project-Root Confined via `cmd_map`)
// =============================================================================

@(private = "file")
_Rename_Target_Norm_Status :: enum u8 {
	Ok = 0,
	Escaped,
	Invalid_Root_File,
}

@(private = "file", require_results)
_rename_normalize_cli_target :: proc(
	raw_target: string,
	cwd: string,
	project_root: string,
	alloc: mem.Allocator,
) -> (
	norm: string,
	owned: bool,
	status: _Rename_Target_Norm_Status,
	ok: bool,
) {
	// Form 1: `file#qualname` (skip JS private member syntax like `Class.#secret`!).
	if hash_idx := strings.index_byte(raw_target, '#'); hash_idx > 0 && hash_idx + 1 < len(raw_target) {
		file_part := raw_target[:hash_idx]
		if !_rename_looks_like_private_qual_prefix(file_part) {
			qual_part := raw_target[hash_idx:]
			rel, esc, r_ok := _normalize_path_within_root(file_part, cwd, project_root, alloc)
			if !r_ok {
				return "", false, .Ok, false
			}
			if esc {
				return "", false, .Escaped, true
			}
			if len(rel) == 0 {
				return "", false, .Invalid_Root_File, true
			}
			defer delete(rel, alloc)
			joined, j_err := strings.concatenate({rel, qual_part}, alloc)
			if j_err != .None {
				return "", false, .Ok, false
			}
			return joined, true, .Ok, true
		}
	}

	// Form 2: `file:line` or `file:line:col`.
	if file_part, loc_suffix, is_loc := _rename_split_file_loc(raw_target); is_loc {
		rel, esc, r_ok := _normalize_path_within_root(file_part, cwd, project_root, alloc)
		if !r_ok {
			return "", false, .Ok, false
		}
		if esc {
			return "", false, .Escaped, true
		}
		if len(rel) == 0 {
			return "", false, .Invalid_Root_File, true
		}
		defer delete(rel, alloc)
		joined, j_err := strings.concatenate({rel, loc_suffix}, alloc)
		if j_err != .None {
			return "", false, .Ok, false
		}
		return joined, true, .Ok, true
	}

	// Form 3: Bare symbol name.
	return raw_target, false, .Ok, true
}

@(private = "file", require_results)
_rename_looks_like_private_qual_prefix :: proc "contextless" (file_part: string) -> bool {
	n := len(file_part)
	if n < 2 || file_part[n - 1] != '.' {
		return false
	}
	prev := file_part[n - 2]
	return prev != '.' && prev != '/' && prev != '\\'
}

@(private = "file", require_results)
_rename_split_file_loc :: proc "contextless" (raw: string) -> (file_part: string, loc_suffix: string, ok: bool) {
	last_colon := -1
	prev_colon := -1
	for i := len(raw) - 1; i >= 0; i -= 1 {
		if raw[i] == ':' {
			if last_colon < 0 {
				last_colon = i
			} else {
				prev_colon = i
				break
			}
		}
	}
	if last_colon <= 0 || last_colon + 1 >= len(raw) {
		return "", "", false
	}
	if !_rename_is_pos_digits(raw[last_colon + 1:]) {
		return "", "", false
	}
	if prev_colon > 0 && prev_colon + 1 < last_colon && _rename_is_pos_digits(raw[prev_colon + 1:last_colon]) {
		return raw[:prev_colon], raw[prev_colon:], true
	}
	return raw[:last_colon], raw[last_colon:], true
}

@(private = "file", require_results)
_rename_is_pos_digits :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 {
		return false
	}
	nonzero := false
	for i in 0 ..< len(s) {
		ch := s[i]
		if ch < '0' || ch > '9' {
			return false
		}
		if ch != '0' {
			nonzero = true
		}
	}
	return nonzero
}

// =============================================================================
// Error Reporting & Compact / Strict RFC 8259 JSONL Formatting
// =============================================================================

@(private = "file", require_results)
_report_rename_error :: proc(
	err: refactor.Rename_Error,
	res: ^refactor.Rename_Result,
	raw_target: string,
	new_name: string,
	json_mode: bool,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	#partial switch err {
	case .Invalid_Options:
		_emit_refactor_error(io_ctx.stderr, json_mode, "invalid_options", "invalid rename options")
		return .Usage_Or_Config

	case .Invalid_New_Name:
		detail := res.error_detail if len(res.error_detail) > 0 else "invalid identifier"
		msg := fmt.aprintf("invalid new name '%s': %s", new_name, detail, allocator = allocator)
		_emit_refactor_error(io_ctx.stderr, json_mode, "invalid_new_name", msg)
		delete(msg, allocator)
		return .Usage_Or_Config

	case .Not_Found:
		msg := fmt.aprintf("target '%s' not found in workspace map", raw_target, allocator = allocator)
		_emit_refactor_error(io_ctx.stderr, json_mode, "not_found", msg)
		delete(msg, allocator)
		return .Diag_Error

	case .Ambiguous_Target:
		if json_mode {
			for c in res.candidates {
				_, _ = io.write_string(io_ctx.stderr, `{"type":"disambiguate","target":`)
				_ = _write_json_target_pair(io_ctx.stderr, c.rel_path, c.qualname)
				_, _ = io.write_string(io_ctx.stderr, `,"kind":`)
				_ = _write_json_string(io_ctx.stderr, c.kind)
				_ = fmt.wprintf(io_ctx.stderr, `,"line":%d`, c.line)
				_, _ = io.write_string(io_ctx.stderr, "}\n")
			}
		} else {
			_, _ = io.write_string(io_ctx.stderr, "ambiguous target; specify one of:\n")
			for c in res.candidates {
				_ = fmt.wprintf(io_ctx.stderr, "  %s#%s (%s L%d)\n", c.rel_path, c.qualname, c.kind, c.line)
			}
		}
		return .Diag_Error

	case .Unsupported_Kind:
		detail := res.error_detail if len(res.error_detail) > 0 else "unsupported symbol kind"
		_emit_refactor_error(io_ctx.stderr, json_mode, "unsupported_kind", detail)
		return .Diag_Error

	case .Scope_Collision:
		if json_mode {
			for col in res.collisions {
				_, _ = io.write_string(io_ctx.stderr, `{"type":"collision","path":`)
				_ = _write_json_string(io_ctx.stderr, col.rel_path)
				_ = fmt.wprintf(io_ctx.stderr, `,"line":%d,"col":%d,"reason":`, col.line, col.col)
				_ = _write_json_string(io_ctx.stderr, col.reason)
				_, _ = io.write_string(io_ctx.stderr, "}\n")
			}
		} else {
			detail := res.error_detail if len(res.error_detail) > 0 else "scope collision detected"
			_write_err_line(io_ctx.stderr, "error: ", detail)
		}
		return .Diag_Error

	case .Verification_Failed:
		detail := res.error_detail if len(res.error_detail) > 0 else "rename verification failed"
		_emit_refactor_error(io_ctx.stderr, json_mode, "verification_failed", detail)
		return .Diag_Error

	case .Edit_Conflict:
		detail := res.error_detail if len(res.error_detail) > 0 else "edit conflict during rename"
		_emit_refactor_error(io_ctx.stderr, json_mode, "edit_conflict", detail)
		return .Diag_Error

	case .Index_Error:
		detail := res.error_detail if len(res.error_detail) > 0 else "index error during rename"
		_emit_refactor_error(io_ctx.stderr, json_mode, "index_error", detail)
		return .Diag_Error

	case .IO_Error, .Write_Error, .OOM:
		detail := res.error_detail if len(res.error_detail) > 0 else "I/O error during rename"
		code := "io_error"
		if err == .Write_Error {
			code = "write_error"
		} else if err == .OOM {
			code = "oom"
		}
		_emit_refactor_error(io_ctx.stderr, json_mode, code, detail)
		return .IO_Error
	}
	return .Diag_Error
}

@(private = "file", require_results)
_write_i64 :: proc(w: io.Writer, v: i64) -> io.Error {
	buf: [32]u8 = ---
	return _write_str(w, strconv.write_int(buf[:], v, 10))
}

@(private = "file", require_results)
_write_rename_compact :: proc(
	w: io.Writer,
	res: ^refactor.Rename_Result,
	allocator: mem.Allocator,
) -> io.Error {
	if res.no_op {
		_write_str(w, "no-op: ") or_return
		_write_str(w, res.target_path) or_return
		_write_str(w, "#") or_return
		_write_str(w, res.target_qualname) or_return
		_write_str(w, " already has name '") or_return
		_write_str(w, res.new_name) or_return
		return _write_str(w, "'\n")
	}

	total_edits := 0
	for f in res.files {
		total_edits += len(f.edits)
	}

	_write_str(w, "rename: ") or_return
	_write_str(w, res.target_path) or_return
	_write_str(w, ":") or_return
	_write_i64(w, res.target_line) or_return
	_write_str(w, " [") or_return
	_write_str(w, res.target_kind) or_return
	_write_str(w, "] ") or_return
	_write_str(w, res.old_name) or_return
	_write_str(w, " -> ") or_return
	_write_str(w, res.new_name) or_return
	_write_str(w, " (") or_return
	_write_i64(w, i64(len(res.files))) or_return
	_write_str(w, " files, ") or_return
	_write_i64(w, i64(total_edits)) or_return
	_write_str(w, " edits)") or_return
	if res.dry_run {
		_write_str(w, " [dry-run]") or_return
	}
	_write_str(w, "\n") or_return

	for f in res.files {
		_write_str(w, "  ") or_return
		_write_str(w, f.rel_path) or_return
		_write_str(w, " (") or_return
		_write_i64(w, i64(len(f.edits))) or_return
		_write_str(w, " edits)\n") or_return
	}

	if len(res.skipped_heuristic) > 0 {
		_write_str(w, "skipped_heuristic: (") or_return
		_write_i64(w, i64(len(res.skipped_heuristic))) or_return
		_write_str(w, " unverified, not modified)\n") or_return
		for h in res.skipped_heuristic {
			_write_str(w, "  ") or_return
			_write_str(w, h.rel_path) or_return
			_write_str(w, ":") or_return
			_write_i64(w, h.line) or_return
			_write_str(w, ":") or_return
			_write_i64(w, h.col) or_return
			_write_str(w, " [") or_return
			_write_str(w, h.kind) or_return
			_write_str(w, "] in ") or_return
			_write_str(w, h.from) or_return
			_write_str(w, "\n") or_return
		}
	}

	if res.dry_run {
		for f in res.files {
			diff_err := fmt_ir.write_unified_diff(w, f.rel_path, f.old_source, f.new_source, allocator)
			if diff_err != .None {
				return diff_err
			}
		}
	}

	return .None
}

@(private = "file", require_results)
_write_rename_jsonl :: proc(w: io.Writer, res: ^refactor.Rename_Result) -> io.Error {
	total_edits := 0
	for f in res.files {
		total_edits += len(f.edits)
	}

	// 1. Header record.
	_write_str(w, `{"type":"rename","target":`) or_return
	_write_json_target_pair(w, res.target_path, res.target_qualname) or_return
	_write_str(w, `,"kind":`) or_return
	_write_json_string(w, res.target_kind) or_return
	_write_str(w, `,"line":`) or_return
	_write_i64(w, res.target_line) or_return
	_write_str(w, `,"old_name":`) or_return
	_write_json_string(w, res.old_name) or_return
	_write_str(w, `,"new_name":`) or_return
	_write_json_string(w, res.new_name) or_return
	_write_str(w, `,"dry_run":`) or_return
	_write_str(w, "true" if res.dry_run else "false") or_return
	_write_str(w, `,"no_op":`) or_return
	_write_str(w, "true" if res.no_op else "false") or_return
	_write_str(w, "}\n") or_return

	// 2. Per-edit records.
	for f in res.files {
		for e in f.edits {
			_write_str(w, `{"type":"edit","path":`) or_return
			_write_json_string(w, f.rel_path) or_return
			_write_str(w, `,"line":`) or_return
			_write_i64(w, i64(e.line)) or_return
			_write_str(w, `,"col":`) or_return
			_write_i64(w, i64(e.col)) or_return
			_write_str(w, `,"old":`) or_return
			_write_json_string(w, e.old_text) or_return
			_write_str(w, `,"new":`) or_return
			_write_json_string(w, e.new_text) or_return
			_write_str(w, "}\n") or_return
		}
	}

	// 3. Per-skipped heuristic records.
	for h in res.skipped_heuristic {
		_write_str(w, `{"type":"skipped_heuristic","path":`) or_return
		_write_json_string(w, h.rel_path) or_return
		_write_str(w, `,"line":`) or_return
		_write_i64(w, h.line) or_return
		_write_str(w, `,"col":`) or_return
		_write_i64(w, h.col) or_return
		_write_str(w, `,"kind":`) or_return
		_write_json_string(w, h.kind) or_return
		_write_str(w, `,"from":`) or_return
		_write_json_string(w, h.from) or_return
		_write_str(w, "}\n") or_return
	}

	// 4. Summary record.
	_write_str(w, `{"type":"refactor_summary","command":"rename","files_modified":`) or_return
	_write_i64(w, i64(len(res.files))) or_return
	_write_str(w, `,"edits":`) or_return
	_write_i64(w, i64(total_edits)) or_return
	_write_str(w, `,"skipped_heuristic":`) or_return
	_write_i64(w, i64(len(res.skipped_heuristic))) or_return
	_write_str(w, `,"verified":`) or_return
	_write_str(w, "true" if res.verified else "false") or_return
	_write_str(w, `,"dry_run":`) or_return
	_write_str(w, "true" if res.dry_run else "false") or_return
	_write_str(w, `,"no_op":`) or_return
	_write_str(w, "true" if res.no_op else "false") or_return
	return _write_str(w, "}\n")
}

@(private = "file", require_results)
_write_json_target_pair :: proc(w: io.Writer, rel_path: string, qualname: string) -> io.Error {
	// Combine `rel_path` + `#` + `qualname` inside one RFC 8259 JSON string without allocating.
	if len(rel_path) + 1 + len(qualname) <= 512 {
		buf: [512]u8 = ---
		copy(buf[:len(rel_path)], rel_path)
		buf[len(rel_path)] = '#'
		copy(buf[len(rel_path) + 1:len(rel_path) + 1 + len(qualname)], qualname)
		return _write_json_string(w, string(buf[:len(rel_path) + 1 + len(qualname)]))
	}
	_write_str(w, `"`) or_return
	_write_json_string_inner(w, rel_path) or_return
	_write_str(w, `#`) or_return
	_write_json_string_inner(w, qualname) or_return
	return _write_str(w, `"`)
}

// M1: Strict RFC 8259 inner string escaper matching `_write_json_string` (UTF-8 `\uFFFD` + `\b`/`\f`).
@(private = "file", require_results)
_write_json_string_inner :: proc(w: io.Writer, s: string) -> io.Error {
	hex := "0123456789abcdef"
	start := 0
	i := 0
	n := len(s)
	for i < n {
		b := s[i]
		if b >= 0x20 && b < 0x80 && b != '"' && b != '\\' {
			i += 1
			continue
		}
		if b >= 0x80 {
			r, size := utf8.decode_rune_in_string(s[i:])
			if r == utf8.RUNE_ERROR && size == 1 {
				if i > start {
					_write_str(w, s[start:i]) or_return
				}
				_write_str(w, `\uFFFD`) or_return
				i += 1
				start = i
			} else {
				i += size
			}
			continue
		}
		if i > start {
			_write_str(w, s[start:i]) or_return
		}
		switch b {
		case '"':
			_write_str(w, `\"`) or_return
		case '\\':
			_write_str(w, `\\`) or_return
		case '\b':
			_write_str(w, `\b`) or_return
		case '\f':
			_write_str(w, `\f`) or_return
		case '\n':
			_write_str(w, `\n`) or_return
		case '\r':
			_write_str(w, `\r`) or_return
		case '\t':
			_write_str(w, `\t`) or_return
		case:
			esc := [6]u8{'\\', 'u', '0', '0', hex[(b >> 4) & 0xF], hex[b & 0xF]}
			_write_str(w, string(esc[:])) or_return
		}
		i += 1
		start = i
	}
	if start < n {
		_write_str(w, s[start:]) or_return
	}
	return .None
}
