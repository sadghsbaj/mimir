#+vet explicit-allocators
package mimir_cli

import "core:mem"
import "mimir:diag"
import config "../config"

// Handle `mimir validate [--config <path>] [--json]`.
// Never walks the workspace or loads TypeScript libs.
@(private = "package", require_results)
_cmd_validate :: proc(
	args: []string,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	explicit_cfg := ""
	json_mode := false

	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "-h" || arg == "--help" {
			_, err := write_command_help(io_ctx.stdout, "validate")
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
		if len(arg) > 0 && arg[0] == '-' {
			_write_err_line(io_ctx.stderr, "error: unknown flag '", arg, "' for 'validate'; run 'mimir help validate'")
		} else {
			_write_err_line(io_ctx.stderr, "error: unexpected argument '", arg, "' for 'validate'; usage: mimir validate [--config <path>] [--json]")
		}
		return .Usage_Or_Config
	}

	resolved_cfg, cfg_owned, resolve_ok := _resolve_path_from_dir(io_ctx.cwd, explicit_cfg, allocator)
	if !resolve_ok {
		_write_err_line(io_ctx.stderr, "error: failed to resolve config path")
		return .IO_Error
	}
	defer if cfg_owned {
		delete(resolved_cfg, allocator)
	}

	start_dir := io_ctx.cwd if len(io_ctx.cwd) > 0 else "."
	cfg, status := config.load_config_discover(start_dir, resolved_cfg, allocator)
	defer config.config_destroy(&cfg)

	switch status {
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
		if json_mode {
			if _write_str(io_ctx.stdout, `{"ok":true,"config":`) != .None ||
				_write_json_string(io_ctx.stdout, cfg.config_path) != .None ||
				_write_str(io_ctx.stdout, "}\n") != .None {
				return .IO_Error
			}
		} else {
			if _write_str(io_ctx.stdout, "ok: ") != .None ||
				_write_str(io_ctx.stdout, cfg.config_path) != .None ||
				_write_str(io_ctx.stdout, "\n") != .None {
				return .IO_Error
			}
		}
		return .Ok
	}

	return .IO_Error
}
