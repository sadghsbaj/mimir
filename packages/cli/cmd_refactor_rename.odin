#+vet explicit-allocators
package mimir_cli

import "core:fmt"
import "core:io"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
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
	parsed, help_req, parse_code := _parse_rename_cli_args(args, io_ctx)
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
		fmt_err := diag.format_bag_jsonl(io_ctx.stdout, &cfg.diags, &cfg.sf) if parsed.json_mode else diag.format_bag_compact(io_ctx.stdout, &cfg.diags, &cfg.sf)
		if fmt_err != .None {
			return .IO_Error
		}
		return .Diag_Error
	case .Ok:
	}

	// 2. Normalize target file path relative to `cfg.project_root` (symlink/escape safe).
	norm_target, norm_owned, norm_escaped, norm_ok := _rename_normalize_cli_target(
		parsed.target,
		start_dir,
		cfg.project_root,
		allocator,
	)
	if !norm_ok {
		_write_err_line(io_ctx.stderr, "error: failed to resolve target '", parsed.target, "'")
		return .IO_Error
	}
	defer if norm_owned {
		delete(norm_target, allocator)
	}
	if norm_escaped {
		_write_err_line(io_ctx.stderr, "error: target path '", parsed.target, "' escapes project root")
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
		return _report_rename_error(r_err, &res, parsed.target, parsed.new_name, parsed.json_mode, io_ctx)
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
	io_ctx: Run_IO,
) -> (
	out: _Rename_CLI_Args,
	help_requested: bool,
	code: Exit_Code,
) {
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
					_write_err_line(io_ctx.stderr, "error: unexpected argument '", args[i + 1], "' after '", arg, "'")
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
					_write_err_line(io_ctx.stderr, "error: '--config' requires a non-empty file path")
					return {}, false, .Usage_Or_Config
				}
				out.explicit_cfg = val
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--threads"); matched {
				if !ok {
					_write_err_line(io_ctx.stderr, "error: '--threads' requires an integer in 0..256")
					return {}, false, .Usage_Or_Config
				}
				parsed_n, p_ok := strconv.parse_int(val, 10)
				if !p_ok || parsed_n < 0 || parsed_n > config.MAX_THREADS {
					_write_err_line(io_ctx.stderr, "error: invalid '--threads' value '", val, "' (expected integer 0..256)")
					return {}, false, .Usage_Or_Config
				}
				out.threads_override = parsed_n
				out.has_threads_override = true
				continue
			}

			// Allow CSS custom property arguments like `--brand` / `--accent` as positionals
			// when a positional slot is still open (and reject unknown flags once 2 positionals exist
			// or for single-dash unknown flags).
			if len(arg) > 0 && arg[0] == '-' {
				is_css_var_positional := len(arg) >= 3 && arg[1] == '-' && pos_count < 2 &&
					(pos_count == 1 || (i + 1 < len(args)))
				if !is_css_var_positional {
					_write_err_line(io_ctx.stderr, "error: unknown flag '", arg, "'; run 'mimir refactor rename --help'")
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
			_write_err_line(io_ctx.stderr, "error: unexpected positional argument '", arg, "'; usage: mimir refactor rename <target> <newName> [flags]")
			return {}, false, .Usage_Or_Config
		}
	}

	if pos_count < 2 {
		_write_err_line(io_ctx.stderr, "error: 'mimir refactor rename' requires <target> and <newName>; run 'mimir refactor rename --help'")
		return {}, false, .Usage_Or_Config
	}

	return out, false, .Ok
}

// =============================================================================
// Target Path Normalization (Self-Contained, Project-Root Scoped)
// =============================================================================

@(private = "file", require_results)
_rename_normalize_cli_target :: proc(
	raw_target: string,
	cwd: string,
	project_root: string,
	alloc: mem.Allocator,
) -> (
	norm: string,
	owned: bool,
	escaped: bool,
	ok: bool,
) {
	// Form 1: `file#qualname` (skip JS private member syntax like `Class.#secret`!).
	if hash_idx := strings.index_byte(raw_target, '#'); hash_idx > 0 && hash_idx + 1 < len(raw_target) {
		file_part := raw_target[:hash_idx]
		if !_rename_looks_like_private_qual_prefix(file_part) {
			qual_part := raw_target[hash_idx:]
			rel, esc, r_ok := _rename_rel_within_root(file_part, cwd, project_root, alloc)
			if !r_ok {
				return "", false, false, false
			}
			if esc {
				return "", false, true, true
			}
			defer delete(rel, alloc)
			joined, j_err := strings.concatenate({rel, qual_part}, alloc)
			if j_err != .None {
				return "", false, false, false
			}
			return joined, true, false, true
		}
	}

	// Form 2: `file:line` or `file:line:col`.
	if file_part, loc_suffix, is_loc := _rename_split_file_loc(raw_target); is_loc {
		rel, esc, r_ok := _rename_rel_within_root(file_part, cwd, project_root, alloc)
		if !r_ok {
			return "", false, false, false
		}
		if esc {
			return "", false, true, true
		}
		defer delete(rel, alloc)
		joined, j_err := strings.concatenate({rel, loc_suffix}, alloc)
		if j_err != .None {
			return "", false, false, false
		}
		return joined, true, false, true
	}

	// Form 3: Bare symbol name.
	return raw_target, false, false, true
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

@(private = "file", require_results)
_rename_rel_within_root :: proc(
	raw_path: string,
	cwd: string,
	project_root: string,
	alloc: mem.Allocator,
) -> (
	rel: string,
	escaped: bool,
	ok: bool,
) {
	abs_root, r_err := os.get_absolute_path(project_root, alloc)
	if r_err != nil {
		return "", false, false
	}
	defer delete(abs_root, alloc)

	root_clean := strings.trim_right(abs_root, "/")
	if len(root_clean) == 0 {
		root_clean = "/"
	}

	cand: string
	cand_owned := false
	if os.is_absolute_path(raw_path) {
		cand = raw_path
	} else {
		joined, j_err := os.join_path({cwd, raw_path}, alloc)
		if j_err != nil {
			return "", false, false
		}
		cand = joined
		cand_owned = true
	}
	defer if cand_owned {
		delete(cand, alloc)
	}

	abs_cand, c_err := os.get_absolute_path(cand, alloc)
	if c_err != nil {
		return "", false, false
	}
	defer delete(abs_cand, alloc)

	cand_clean := strings.trim_right(abs_cand, "/")
	if len(cand_clean) == 0 {
		cand_clean = "/"
	}

	if cand_clean == root_clean {
		return "", true, true
	}
	if root_clean == "/" {
		cloned, cl_err := strings.clone(cand_clean[1:], alloc)
		return cloned, false, cl_err == .None
	}
	if !strings.has_prefix(cand_clean, root_clean) || len(cand_clean) <= len(root_clean) || cand_clean[len(root_clean)] != '/' {
		return "", true, true
	}
	cloned, cl_err := strings.clone(cand_clean[len(root_clean) + 1:], alloc)
	return cloned, false, cl_err == .None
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
) -> Exit_Code {
	#partial switch err {
	case .Invalid_Options:
		_write_err_line(io_ctx.stderr, "error: invalid rename options")
		return .Usage_Or_Config

	case .Invalid_New_Name:
		detail := res.error_detail if len(res.error_detail) > 0 else "invalid identifier"
		_write_err_line(io_ctx.stderr, "error: invalid new name '", new_name, "': ", detail)
		return .Usage_Or_Config

	case .Not_Found:
		_write_err_line(io_ctx.stderr, "error: target '", raw_target, "' not found in workspace map")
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
		_write_err_line(io_ctx.stderr, "error: ", detail)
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

	case .Verification_Failed, .Edit_Conflict, .Index_Error:
		detail := res.error_detail if len(res.error_detail) > 0 else "rename failed"
		_write_err_line(io_ctx.stderr, "error: ", detail)
		return .Diag_Error

	case .IO_Error, .Write_Error, .OOM:
		detail := res.error_detail if len(res.error_detail) > 0 else "I/O error during rename"
		_write_err_line(io_ctx.stderr, "error: ", detail)
		return .IO_Error
	}
	return .Diag_Error
}

@(private = "file", require_results)
_write_rename_compact :: proc(
	w: io.Writer,
	res: ^refactor.Rename_Result,
	allocator: mem.Allocator,
) -> io.Error {
	if res.no_op {
		_ = fmt.wprintf(
			w,
			"no-op: %s#%s already has name '%s'\n",
			res.target_path,
			res.target_qualname,
			res.new_name,
		)
		return .None
	}

	total_edits := 0
	for f in res.files {
		total_edits += len(f.edits)
	}

	tag := " [dry-run]" if res.dry_run else ""
	_ = fmt.wprintf(
		w,
		"rename: %s:%d [%s] %s -> %s (%d files, %d edits)%s\n",
		res.target_path,
		res.target_line,
		res.target_kind,
		res.old_name,
		res.new_name,
		len(res.files),
		total_edits,
		tag,
	)

	for f in res.files {
		_ = fmt.wprintf(w, "  %s (%d edits)\n", f.rel_path, len(f.edits))
	}

	if len(res.skipped_heuristic) > 0 {
		_ = fmt.wprintf(w, "skipped_heuristic: (%d unverified, not modified)\n", len(res.skipped_heuristic))
		for h in res.skipped_heuristic {
			_ = fmt.wprintf(w, "  %s:%d:%d [%s] in %s\n", h.rel_path, h.line, h.col, h.kind, h.from)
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
	_ = fmt.wprintf(w, `,"line":%d,"old_name":`, res.target_line)
	_write_json_string(w, res.old_name) or_return
	_write_str(w, `,"new_name":`) or_return
	_write_json_string(w, res.new_name) or_return
	_ = fmt.wprintf(
		w,
		`,"dry_run":%s,"no_op":%s`,
		"true" if res.dry_run else "false",
		"true" if res.no_op else "false",
	)
	_write_str(w, "}\n") or_return

	// 2. Per-edit records.
	for f in res.files {
		for e in f.edits {
			_write_str(w, `{"type":"edit","path":`) or_return
			_write_json_string(w, f.rel_path) or_return
			_ = fmt.wprintf(w, `,"line":%d,"col":%d,"old":`, e.line, e.col)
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
		_ = fmt.wprintf(w, `,"line":%d,"col":%d,"kind":`, h.line, h.col)
		_write_json_string(w, h.kind) or_return
		_write_str(w, `,"from":`) or_return
		_write_json_string(w, h.from) or_return
		_write_str(w, "}\n") or_return
	}

	// 4. Summary record.
	_write_str(w, `{"type":"refactor_summary","command":"rename",`) or_return
	_ = fmt.wprintf(
		w,
		`"files_modified":%d,"edits":%d,"skipped_heuristic":%d,"verified":%s,"dry_run":%s,"no_op":%s`,
		len(res.files),
		total_edits,
		len(res.skipped_heuristic),
		"true" if res.verified else "false",
		"true" if res.dry_run else "false",
		"true" if res.no_op else "false",
	)
	return _write_str(w, "}\n")
}

@(private = "file", require_results)
_write_json_target_pair :: proc(w: io.Writer, rel_path: string, qualname: string) -> io.Error {
	// Combine `rel_path` + `#` + `qualname` inside one RFC 8259 JSON string without allocating.
	// Use a small stack buffer when possible, else fall back cleanly.
	if len(rel_path) + 1 + len(qualname) <= 512 {
		buf: [512]u8 = ---
		copy(buf[:len(rel_path)], rel_path)
		buf[len(rel_path)] = '#'
		copy(buf[len(rel_path) + 1:len(rel_path) + 1 + len(qualname)], qualname)
		return _write_json_string(w, string(buf[:len(rel_path) + 1 + len(qualname)]))
	}
	// Fallback: quote separately by writing raw escaped characters.
	_write_str(w, `"`) or_return
	_write_json_string_inner(w, rel_path) or_return
	_write_str(w, `#`) or_return
	_write_json_string_inner(w, qualname) or_return
	return _write_str(w, `"`)
}

@(private = "file", require_results)
_write_json_string_inner :: proc(w: io.Writer, s: string) -> io.Error {
	hex := "0123456789abcdef"
	for i in 0 ..< len(s) {
		b := s[i]
		switch b {
		case '"':
			_write_str(w, `\"`) or_return
		case '\\':
			_write_str(w, `\\`) or_return
		case '\n':
			_write_str(w, `\n`) or_return
		case '\r':
			_write_str(w, `\r`) or_return
		case '\t':
			_write_str(w, `\t`) or_return
		case:
			if b < 0x20 {
				esc := [6]u8{'\\', 'u', '0', '0', hex[(b >> 4) & 0xF], hex[b & 0xF]}
				_write_str(w, string(esc[:])) or_return
			} else {
				buf := [1]u8{b}
				_write_str(w, string(buf[:])) or_return
			}
		}
	}
	return .None
}
