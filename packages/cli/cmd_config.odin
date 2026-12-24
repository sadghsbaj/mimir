#+vet explicit-allocators
package mimir_cli

import "core:io"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "mimir:diag"
import lint_core "mimir_lint:core"
import config "../config"
import mimir_lint "../lint"

@(private = "file")
_Config_Subcmd :: enum u8 {
	Status = 0,
	Diff   = 1,
	Sync   = 2,
}

@(private = "file")
@(rodata)
_CONFIG_SUBCMD_HELP := [_Config_Subcmd]string{
	.Status = "usage: mimir config status [--config <path>] [--template <path>] [--json]\n" +
		"Report mimir.toml template sync status, strict validity, and diff counts without modifying disk.\n" +
		"flags:\n" +
		"  --config <path>    Explicit path to mimir.toml\n" +
		"  --template <path>  Explicit canonical template mimir.toml path\n" +
		"  --json             Output strict RFC 8259 JSONL\n" +
		"  -h, --help         Show help\n" +
		"exit codes: 0=valid & clean, 1=invalid/missing_required/unknown, 2=usage/missing file, 3=io\n",
	.Diff = "usage: mimir config diff [--config <path>] [--template <path>] [--json]\n" +
		"Show semantic 4-category structural diff between mimir.toml and canonical template/schema.\n" +
		"categories: missing_required, missing_optional, unknown_or_deprecated, customized\n" +
		"flags:\n" +
		"  --config <path>    Explicit path to mimir.toml\n" +
		"  --template <path>  Explicit canonical template mimir.toml path\n" +
		"  --json             Output strict RFC 8259 JSONL\n" +
		"  -h, --help         Show help\n" +
		"exit codes: 0=no actionable diffs, 1=diffs or invalid config, 2=usage/missing file, 3=io\n",
	.Sync = "usage: mimir config sync [--merge] [--required-only] [--dry-run] [--reset] [--config <path>] [--template <path>] [--json]\n" +
		"Safely upgrade or additively merge mimir.toml with the canonical template.\n" +
		"flags:\n" +
		"  --merge            Additive, comment-preserving merge (never modifies user values/comments/overrides)\n" +
		"  --required-only    With --merge: insert only missing required keys (skip optional sections/keys)\n" +
		"  --dry-run          Preview unified diff without writing to disk\n" +
		"  --reset            Overwrite mimir.toml with latest stamped canonical template\n" +
		"  --config <path>    Explicit path to mimir.toml\n" +
		"  --template <path>  Explicit canonical template mimir.toml path\n" +
		"  --json             Output strict RFC 8259 JSONL\n" +
		"  -h, --help         Show help\n" +
		"exit codes: 0=ok/synced, 1=refused or validation failed, 2=usage/missing file, 3=io\n",
}

// Handle `mimir config <status|diff|sync> [flags]`.
@(private = "package", require_results)
_cmd_config :: proc(
	args: []string,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	if len(args) == 0 {
		_write_err_line(io_ctx.stderr, "error: expected 'status', 'diff', or 'sync' after 'mimir config'; usage: mimir config <status|diff|sync> [flags]")
		return .Usage_Or_Config
	}

	sub := args[0]
	rest := args[1:]

	if sub == "-h" || sub == "--help" {
		_, err := write_command_help(io_ctx.stdout, "config")
		return .IO_Error if err != .None else .Ok
	}

	switch sub {
	case "status":
		return _cmd_config_status(rest, io_ctx, allocator)
	case "diff":
		return _cmd_config_diff(rest, io_ctx, allocator)
	case "sync":
		return _cmd_config_sync(rest, io_ctx, allocator)
	}

	if len(sub) > 0 && sub[0] == '-' {
		_write_err_line(io_ctx.stderr, "error: unknown flag '", sub, "' for 'config'; run 'mimir help config'")
	} else {
		_write_err_line(io_ctx.stderr, "error: unknown subcommand '", sub, "' for 'config'; expected 'status', 'diff', or 'sync'")
	}
	return .Usage_Or_Config
}

// =============================================================================
// `mimir config status`
// =============================================================================

@(private = "file", require_results)
_cmd_config_status :: proc(
	args: []string,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	explicit_cfg := ""
	explicit_tpl := ""
	json_mode := false

	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "-h" || arg == "--help" {
			return .IO_Error if _write_str(io_ctx.stdout, _CONFIG_SUBCMD_HELP[.Status]) != .None else .Ok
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
		if val, matched, ok := _parse_flag_value(args, &i, "--template"); matched {
			if !ok {
				_write_err_line(io_ctx.stderr, "error: '--template' requires a non-empty file path")
				return .Usage_Or_Config
			}
			explicit_tpl = val
			continue
		}
		if len(arg) > 0 && arg[0] == '-' {
			_write_err_line(io_ctx.stderr, "error: unknown flag '", arg, "' for 'config status'; run 'mimir config status --help'")
		} else {
			_write_err_line(io_ctx.stderr, "error: unexpected argument '", arg, "' for 'config status'")
		}
		return .Usage_Or_Config
	}

	loaded, load_code := _load_config_and_template(explicit_cfg, explicit_tpl, io_ctx, allocator)
	defer _loaded_config_pair_destroy(&loaded)
	if load_code != .Ok {
		return load_code
	}

	diff := config.compute_config_diff(
		loaded.proj_content,
		loaded.tpl.content,
		config.Config_Diff_Options{is_known_lint_rule = lint_core.is_valid_rule_pattern},
		allocator,
	)
	defer config.config_diff_destroy(&diff)

	if diff.oom_hit {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}

	proj_cfg, val_st := config.parse_and_validate_bytes(loaded.cfg_path, transmute([]u8)loaded.proj_content, allocator)
	defer config.config_destroy(&proj_cfg)

	is_valid := val_st == .Ok && proj_cfg.valid
	if is_valid && (proj_cfg.has_lint || len(proj_cfg.overrides) > 0) {
		rule_bag: diag.Diag_Bag
		if diag.bag_init(&rule_bag, diag.Bag_Options{unlimited = true}, allocator) == .None {
			defer diag.bag_destroy(&rule_bag)
			if !mimir_lint.validate_config_rules(&proj_cfg, &rule_bag) {
				is_valid = false
			}
		}
	}

	status_str := config.managed_template_status_name(diff.template_status)

	if json_mode {
		if _write_config_status_json(io_ctx.stdout, loaded.cfg_path, status_str, is_valid, &diff) != .None {
			return .IO_Error
		}
	} else {
		if _write_config_status_compact(io_ctx.stdout, loaded.cfg_path, status_str, is_valid, &diff) != .None {
			return .IO_Error
		}
	}

	if !is_valid || diff.missing_required_count > 0 || diff.unknown_count > 0 {
		return .Diag_Error
	}
	return .Ok
}

// =============================================================================
// `mimir config diff`
// =============================================================================

@(private = "file", require_results)
_cmd_config_diff :: proc(
	args: []string,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	explicit_cfg := ""
	explicit_tpl := ""
	json_mode := false

	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "-h" || arg == "--help" {
			return .IO_Error if _write_str(io_ctx.stdout, _CONFIG_SUBCMD_HELP[.Diff]) != .None else .Ok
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
		if val, matched, ok := _parse_flag_value(args, &i, "--template"); matched {
			if !ok {
				_write_err_line(io_ctx.stderr, "error: '--template' requires a non-empty file path")
				return .Usage_Or_Config
			}
			explicit_tpl = val
			continue
		}
		if len(arg) > 0 && arg[0] == '-' {
			_write_err_line(io_ctx.stderr, "error: unknown flag '", arg, "' for 'config diff'; run 'mimir config diff --help'")
		} else {
			_write_err_line(io_ctx.stderr, "error: unexpected argument '", arg, "' for 'config diff'")
		}
		return .Usage_Or_Config
	}

	loaded, load_code := _load_config_and_template(explicit_cfg, explicit_tpl, io_ctx, allocator)
	defer _loaded_config_pair_destroy(&loaded)
	if load_code != .Ok {
		return load_code
	}

	diff := config.compute_config_diff(
		loaded.proj_content,
		loaded.tpl.content,
		config.Config_Diff_Options{is_known_lint_rule = lint_core.is_valid_rule_pattern},
		allocator,
	)
	defer config.config_diff_destroy(&diff)

	if diff.oom_hit {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}

	proj_cfg, val_st := config.parse_and_validate_bytes(loaded.cfg_path, transmute([]u8)loaded.proj_content, allocator)
	defer config.config_destroy(&proj_cfg)

	rule_bag: diag.Diag_Bag
	rule_bag_ready := diag.bag_init(&rule_bag, diag.Bag_Options{unlimited = true}, allocator) == .None
	defer if rule_bag_ready {
		diag.bag_destroy(&rule_bag)
	}

	rules_valid := true
	if val_st == .Ok && proj_cfg.valid && (proj_cfg.has_lint || len(proj_cfg.overrides) > 0) {
		if !rule_bag_ready {
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return .IO_Error
		}
		rules_valid = mimir_lint.validate_config_rules(&proj_cfg, &rule_bag)
	}
	is_valid := val_st == .Ok && proj_cfg.valid && rules_valid

	if diff.project_parse_error {
		fmt_err := diag.format_bag_jsonl(io_ctx.stdout, &proj_cfg.diags, &proj_cfg.sf) if json_mode else diag.format_bag_compact(io_ctx.stdout, &proj_cfg.diags, &proj_cfg.sf)
		if fmt_err != .None {
			return .IO_Error
		}
		return .Diag_Error
	}

	status_str := config.managed_template_status_name(diff.template_status)

	if json_mode {
		if _write_config_diff_json(io_ctx.stdout, loaded.cfg_path, status_str, is_valid, &diff) != .None {
			return .IO_Error
		}
		if !is_valid {
			if len(proj_cfg.diags.items) > 0 {
				if diag.format_bag_jsonl(io_ctx.stdout, &proj_cfg.diags, &proj_cfg.sf) != .None {
					return .IO_Error
				}
			}
			if rule_bag_ready && len(rule_bag.items) > 0 {
				if diag.format_bag_jsonl(io_ctx.stdout, &rule_bag, &proj_cfg.sf) != .None {
					return .IO_Error
				}
			}
		}
	} else {
		if _write_config_diff_compact(io_ctx.stdout, loaded.cfg_path, status_str, is_valid, &diff) != .None {
			return .IO_Error
		}
		if !is_valid {
			if _write_str(io_ctx.stdout, "validation_errors:\n") != .None {
				return .IO_Error
			}
			if len(proj_cfg.diags.items) > 0 {
				if diag.format_bag_compact(io_ctx.stdout, &proj_cfg.diags, &proj_cfg.sf) != .None {
					return .IO_Error
				}
			}
			if rule_bag_ready && len(rule_bag.items) > 0 {
				if diag.format_bag_compact(io_ctx.stdout, &rule_bag, &proj_cfg.sf) != .None {
					return .IO_Error
				}
			}
		}
	}

	if !is_valid || config.config_diff_has_actionable(&diff) {
		return .Diag_Error
	}
	return .Ok
}

// =============================================================================
// `mimir config sync`
// =============================================================================

@(private = "file", require_results)
_cmd_config_sync :: proc(
	args: []string,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	explicit_cfg := ""
	explicit_tpl := ""
	do_merge := false
	required_only := false
	dry_run := false
	do_reset := false
	json_mode := false

	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "-h" || arg == "--help" {
			return .IO_Error if _write_str(io_ctx.stdout, _CONFIG_SUBCMD_HELP[.Sync]) != .None else .Ok
		}
		if arg == "--merge" {
			do_merge = true
			continue
		}
		if arg == "--required-only" {
			required_only = true
			continue
		}
		if arg == "--dry-run" {
			dry_run = true
			continue
		}
		if arg == "--reset" {
			do_reset = true
			continue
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
		if val, matched, ok := _parse_flag_value(args, &i, "--template"); matched {
			if !ok {
				_write_err_line(io_ctx.stderr, "error: '--template' requires a non-empty file path")
				return .Usage_Or_Config
			}
			explicit_tpl = val
			continue
		}
		if len(arg) > 0 && arg[0] == '-' {
			_write_err_line(io_ctx.stderr, "error: unknown flag '", arg, "' for 'config sync'; run 'mimir config sync --help'")
		} else {
			_write_err_line(io_ctx.stderr, "error: unexpected argument '", arg, "' for 'config sync'")
		}
		return .Usage_Or_Config
	}

	// Validate mutually exclusive & dependent flags BEFORE touching disk.
	if do_reset && do_merge {
		_write_err_line(io_ctx.stderr, "error: '--reset' and '--merge' cannot be combined")
		return .Usage_Or_Config
	}
	if do_reset && required_only {
		_write_err_line(io_ctx.stderr, "error: '--reset' and '--required-only' cannot be combined")
		return .Usage_Or_Config
	}
	if required_only && !do_merge {
		_write_err_line(io_ctx.stderr, "error: '--required-only' requires '--merge'")
		return .Usage_Or_Config
	}

	loaded, load_code := _load_config_and_template(explicit_cfg, explicit_tpl, io_ctx, allocator)
	defer _loaded_config_pair_destroy(&loaded)
	if load_code != .Ok {
		return load_code
	}

	// Mode 1: --reset -> write latest stamped canonical template (pre-validated).
	if do_reset {
		return _run_config_sync_reset(&loaded, dry_run, json_mode, io_ctx, allocator)
	}

	// Mode 2: --merge -> safe additive comment-preserving merge with strict pre-write validation.
	if do_merge {
		return _run_config_sync_merge(&loaded, required_only, dry_run, json_mode, io_ctx, allocator)
	}

	// Mode 3: Default -> 1:1 upgrade ONLY when up_to_date or clean_outdated; refuse otherwise.
	return _run_config_sync_default(&loaded, dry_run, json_mode, io_ctx, allocator)
}

@(private = "file", require_results)
_run_config_sync_reset :: proc(
	loaded: ^_Loaded_Config_Pair,
	dry_run: bool,
	json_mode: bool,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	stamped, s_err := config.stamp_managed_template(loaded.tpl.content, allocator)
	if s_err != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	defer delete(stamped, allocator)

	// Belt-and-suspenders pre-write strict validation on stamped bytes.
	check_cfg, check_st := config.parse_and_validate_bytes(loaded.cfg_path, transmute([]u8)stamped, allocator)
	defer config.config_destroy(&check_cfg)
	if check_st != .Ok || !check_cfg.valid {
		_write_err_line(io_ctx.stderr, "error: canonical template failed strict validation; refusing to write")
		return .Usage_Or_Config
	}

	changed := loaded.proj_content != stamped

	if dry_run {
		if json_mode {
			diff_str, diff_ok := _render_unified_diff_string("mimir.toml", loaded.proj_content, stamped, allocator)
			if !diff_ok {
				_write_err_line(io_ctx.stderr, "error: out of memory")
				return .IO_Error
			}
			defer delete(diff_str, allocator)
			if _write_sync_simple_json(io_ctx.stdout, "reset", "up_to_date", true, changed, loaded.cfg_path, diff_str, "") != .None {
				return .IO_Error
			}
			return .Ok
		}

		if changed {
			if config.write_config_unified_diff(io_ctx.stdout, "mimir.toml", loaded.proj_content, stamped, allocator) != .None {
				return .IO_Error
			}
			if _write_str(io_ctx.stdout, "dry-run: would reset ") != .None ||
				_write_str(io_ctx.stdout, loaded.cfg_path) != .None ||
				_write_str(io_ctx.stdout, "\n") != .None {
				return .IO_Error
			}
		} else {
			if _write_str(io_ctx.stdout, "ok: ") != .None ||
				_write_str(io_ctx.stdout, loaded.cfg_path) != .None ||
				_write_str(io_ctx.stdout, " is already up to date\n") != .None {
				return .IO_Error
			}
		}
		return .Ok
	}

	if changed {
		if w_err := _atomic_write_file(loaded.cfg_path, stamped, allocator); w_err != nil {
			_write_err_line(io_ctx.stderr, "error: failed to write '", loaded.cfg_path, "': ", os.error_string(w_err))
			return .IO_Error
		}
	}

	if json_mode {
		if _write_sync_simple_json(io_ctx.stdout, "reset", "up_to_date", false, changed, loaded.cfg_path, "", "") != .None {
			return .IO_Error
		}
		return .Ok
	}

	if _write_str(io_ctx.stdout, "reset: ") != .None ||
		_write_str(io_ctx.stdout, loaded.cfg_path) != .None ||
		_write_str(io_ctx.stdout, "\n") != .None {
		return .IO_Error
	}
	return .Ok
}

@(private = "file", require_results)
_run_config_sync_default :: proc(
	loaded: ^_Loaded_Config_Pair,
	dry_run: bool,
	json_mode: bool,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	tpl_status := config.inspect_managed_template(loaded.proj_content, loaded.tpl.content)
	status_str := config.managed_template_status_name(tpl_status)

	switch tpl_status {
	case .Up_To_Date:
		if json_mode {
			if _write_sync_simple_json(io_ctx.stdout, "noop", status_str, dry_run, false, loaded.cfg_path, "", "") != .None {
				return .IO_Error
			}
			return .Ok
		}
		if _write_str(io_ctx.stdout, "ok: ") != .None ||
			_write_str(io_ctx.stdout, loaded.cfg_path) != .None ||
			_write_str(io_ctx.stdout, " is already up to date\n") != .None {
			return .IO_Error
		}
		return .Ok

	case .Clean_Outdated:
		stamped, s_err := config.stamp_managed_template(loaded.tpl.content, allocator)
		if s_err != .None {
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return .IO_Error
		}
		defer delete(stamped, allocator)

		if dry_run {
			if json_mode {
				diff_str, diff_ok := _render_unified_diff_string("mimir.toml", loaded.proj_content, stamped, allocator)
				if !diff_ok {
					_write_err_line(io_ctx.stderr, "error: out of memory")
					return .IO_Error
				}
				defer delete(diff_str, allocator)
				if _write_sync_simple_json(io_ctx.stdout, "upgrade", status_str, true, true, loaded.cfg_path, diff_str, "") != .None {
					return .IO_Error
				}
				return .Ok
			}
			if config.write_config_unified_diff(io_ctx.stdout, "mimir.toml", loaded.proj_content, stamped, allocator) != .None {
				return .IO_Error
			}
			if _write_str(io_ctx.stdout, "dry-run: would upgrade ") != .None ||
				_write_str(io_ctx.stdout, loaded.cfg_path) != .None ||
				_write_str(io_ctx.stdout, " (1:1 template upgrade)\n") != .None {
				return .IO_Error
			}
			return .Ok
		}

		if w_err := _atomic_write_file(loaded.cfg_path, stamped, allocator); w_err != nil {
			_write_err_line(io_ctx.stderr, "error: failed to write '", loaded.cfg_path, "': ", os.error_string(w_err))
			return .IO_Error
		}
		if json_mode {
			if _write_sync_simple_json(io_ctx.stdout, "upgrade", status_str, false, true, loaded.cfg_path, "", "") != .None {
				return .IO_Error
			}
			return .Ok
		}
		if _write_str(io_ctx.stdout, "updated: ") != .None ||
			_write_str(io_ctx.stdout, loaded.cfg_path) != .None ||
			_write_str(io_ctx.stdout, " (1:1 template upgrade)\n") != .None {
			return .IO_Error
		}
		return .Ok

	case .Modified_By_User, .Unmanaged:
		hint := "run 'mimir config diff', 'mimir config sync --merge --dry-run', 'mimir config sync --merge', or 'mimir config sync --reset'"
		if json_mode {
			if _write_sync_simple_json(io_ctx.stdout, "refused", status_str, dry_run, false, loaded.cfg_path, "", hint) != .None {
				return .IO_Error
			}
			return .Diag_Error
		}
		_write_err_line(
			io_ctx.stderr,
			"error: ",
			loaded.cfg_path,
			" has user customizations (",
			status_str,
			"); refusing to overwrite",
		)
		_write_err_line(io_ctx.stderr, "hint: ", hint)
		return .Diag_Error
	}

	return .Diag_Error
}

@(private = "file", require_results)
_run_config_sync_merge :: proc(
	loaded: ^_Loaded_Config_Pair,
	required_only: bool,
	dry_run: bool,
	json_mode: bool,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	mres := config.merge_config_with_template(
		loaded.cfg_path,
		loaded.proj_content,
		loaded.tpl.content,
		config.Config_Merge_Options{required_only = required_only},
		allocator,
	)
	defer config.config_merge_result_destroy(&mres)

	switch mres.status {
	case .OOM:
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error

	case .Template_Parse_Error:
		_write_err_line(io_ctx.stderr, "error: canonical template failed TOML parsing")
		return .Usage_Or_Config

	case .Project_Parse_Error, .Validation_Failed:
		if json_mode {
			if diag.format_bag_jsonl(io_ctx.stdout, &mres.validated_cfg.diags, &mres.validated_cfg.sf) != .None {
				return .IO_Error
			}
		} else {
			_write_err_line(io_ctx.stderr, "error: mimir.toml failed strict validation; file left untouched:")
			_ = diag.format_bag_compact(io_ctx.stderr, &mres.validated_cfg.diags, &mres.validated_cfg.sf)
		}
		return .Diag_Error

	case .No_Changes, .Ok:
		// Also validate [lint.rules] & [overrides.lint.rules] against built-in rule registry before touching disk.
		if mres.validated_cfg.has_lint || len(mres.validated_cfg.overrides) > 0 {
			rule_bag: diag.Diag_Bag
			if diag.bag_init(&rule_bag, diag.Bag_Options{unlimited = true}, allocator) != .None {
				_write_err_line(io_ctx.stderr, "error: out of memory")
				return .IO_Error
			}
			defer diag.bag_destroy(&rule_bag)

			if !mimir_lint.validate_config_rules(&mres.validated_cfg, &rule_bag) {
				if json_mode {
					if diag.format_bag_jsonl(io_ctx.stdout, &rule_bag, &mres.validated_cfg.sf) != .None {
						return .IO_Error
					}
				} else {
					_write_err_line(io_ctx.stderr, "error: mimir.toml contains invalid lint rule override(s); file left untouched:")
					_ = diag.format_bag_compact(io_ctx.stderr, &rule_bag, &mres.validated_cfg.sf)
				}
				return .Diag_Error
			}
		}

		if mres.status == .No_Changes {
			if json_mode {
				if _write_sync_merge_json(io_ctx.stdout, "noop", dry_run, false, loaded.cfg_path, &mres, "") != .None {
					return .IO_Error
				}
				return .Ok
			}
			if _write_str(io_ctx.stdout, "ok: ") != .None ||
				_write_str(io_ctx.stdout, loaded.cfg_path) != .None ||
				_write_str(io_ctx.stdout, " has no missing keys or sections to add\n") != .None {
				return .IO_Error
			}
			return .Ok
		}

		if dry_run {
			if json_mode {
				diff_str, diff_ok := _render_unified_diff_string("mimir.toml", loaded.proj_content, mres.merged, allocator)
				if !diff_ok {
					_write_err_line(io_ctx.stderr, "error: out of memory")
					return .IO_Error
				}
				defer delete(diff_str, allocator)
				if _write_sync_merge_json(io_ctx.stdout, "merge", true, true, loaded.cfg_path, &mres, diff_str) != .None {
					return .IO_Error
				}
				return .Ok
			}
			if config.write_config_unified_diff(io_ctx.stdout, "mimir.toml", loaded.proj_content, mres.merged, allocator) != .None {
				return .IO_Error
			}
			if _write_sync_merge_compact(io_ctx.stdout, true, loaded.cfg_path, &mres) != .None {
				return .IO_Error
			}
			return .Ok
		}

		// Atomic write after passing all validation gates.
		if w_err := _atomic_write_file(loaded.cfg_path, mres.merged, allocator); w_err != nil {
			_write_err_line(io_ctx.stderr, "error: failed to write '", loaded.cfg_path, "': ", os.error_string(w_err))
			return .IO_Error
		}

		if json_mode {
			if _write_sync_merge_json(io_ctx.stdout, "merge", false, true, loaded.cfg_path, &mres, "") != .None {
				return .IO_Error
			}
			return .Ok
		}
		if _write_sync_merge_compact(io_ctx.stdout, false, loaded.cfg_path, &mres) != .None {
			return .IO_Error
		}
		return .Ok
	}

	return .IO_Error
}

// =============================================================================
// Shared Config + Template Loading & Atomic File Write
// =============================================================================

@(private = "file")
_Loaded_Config_Pair :: struct {
	cfg_path:     string,
	proj_content: string,
	tpl:          config.Resolved_Template,
	allocator:    mem.Allocator,
}

@(private = "file")
_loaded_config_pair_destroy :: proc(p: ^_Loaded_Config_Pair) {
	if p == nil {
		return
	}
	if p.allocator.procedure != nil {
		if len(p.cfg_path) > 0 {
			delete(p.cfg_path, p.allocator)
		}
		if len(p.proj_content) > 0 {
			delete(p.proj_content, p.allocator)
		}
	}
	config.resolved_template_destroy(&p.tpl)
	p^ = {}
}

@(private = "file", require_results)
_load_config_and_template :: proc(
	explicit_cfg: string,
	explicit_tpl: string,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> (
	_Loaded_Config_Pair,
	Exit_Code,
) {
	pair: _Loaded_Config_Pair
	pair.allocator = allocator
	ok_ret := false
	defer if !ok_ret {
		_loaded_config_pair_destroy(&pair)
	}

	// 1. Resolve or discover project mimir.toml path.
	cfg_path := ""
	if len(explicit_cfg) > 0 {
		resolved, res_owned, res_ok := _resolve_path_from_dir(io_ctx.cwd, explicit_cfg, allocator)
		if !res_ok {
			_write_err_line(io_ctx.stderr, "error: failed to resolve config path")
			return {}, .IO_Error
		}
		defer if res_owned {
			delete(resolved, allocator)
		}
		abs_p, abs_err := os.get_absolute_path(resolved, allocator)
		if abs_err == nil {
			cfg_path = abs_p
		} else {
			cloned, c_err := strings.clone(resolved, allocator)
			if c_err != .None {
				_write_err_line(io_ctx.stderr, "error: out of memory")
				return {}, .IO_Error
			}
			cfg_path = cloned
		}
	} else {
		start_dir := io_ctx.cwd if len(io_ctx.cwd) > 0 else "."
		found_p, found := config.discover_config(start_dir, allocator)
		if !found {
			_write_err_line(io_ctx.stderr, "error: mimir.toml not found; run 'mimir init' or pass '--config <path>'")
			return {}, .Usage_Or_Config
		}
		cfg_path = found_p
	}
	pair.cfg_path = cfg_path

	// 2. Stat and read project mimir.toml.
	fi, stat_err := os.stat(cfg_path, allocator)
	if stat_err != nil {
		if stat_err == .Not_Exist {
			_write_err_line(io_ctx.stderr, "error: mimir.toml not found at '", cfg_path, "'; run 'mimir init' or pass '--config <path>'")
			return {}, .Usage_Or_Config
		}
		_write_err_line(io_ctx.stderr, "error: failed to stat '", cfg_path, "': ", os.error_string(stat_err))
		return {}, .IO_Error
	}
	ftype := fi.type
	fsize := fi.size
	os.file_info_delete(fi, allocator)

	if ftype == .Directory {
		_write_err_line(io_ctx.stderr, "error: config path points to a directory: '", cfg_path, "'")
		return {}, .Usage_Or_Config
	}
	if fsize > config.MAX_CONFIG_FILE_BYTES {
		_write_err_line(io_ctx.stderr, "error: mimir.toml exceeds 1 MiB size limit: '", cfg_path, "'")
		return {}, .Diag_Error
	}

	proj_raw, read_err := os.read_entire_file(cfg_path, allocator)
	if read_err != nil {
		if read_err == .Not_Exist {
			_write_err_line(io_ctx.stderr, "error: mimir.toml not found at '", cfg_path, "'")
			return {}, .Usage_Or_Config
		}
		_write_err_line(io_ctx.stderr, "error: failed to read '", cfg_path, "': ", os.error_string(read_err))
		return {}, .IO_Error
	}
	pair.proj_content = string(proj_raw)

	// 3. Resolve and strictly validate canonical template.
	resolved_tpl := ""
	resolved_tpl_owned := false
	if len(explicit_tpl) > 0 {
		rt, rt_owned, rt_ok := _resolve_path_from_dir(io_ctx.cwd, explicit_tpl, allocator)
		if !rt_ok {
			_write_err_line(io_ctx.stderr, "error: failed to resolve template path")
			return {}, .IO_Error
		}
		resolved_tpl = rt
		resolved_tpl_owned = rt_owned
	}
	defer if resolved_tpl_owned {
		delete(resolved_tpl, allocator)
	}

	tpl_res := config.resolve_mimir_config_template(resolved_tpl, allocator)
	pair.tpl = tpl_res
	switch tpl_res.status {
	case .Not_Found:
		_write_err_line(io_ctx.stderr, "error: template not found at '", explicit_tpl, "'")
		return {}, .Usage_Or_Config
	case .Too_Large:
		_write_err_line(io_ctx.stderr, "error: template '", explicit_tpl, "' exceeds 1 MiB size limit")
		return {}, .Usage_Or_Config
	case .IO_Error:
		_write_err_line(io_ctx.stderr, "error: failed to read template '", explicit_tpl, "': ", tpl_res.err_detail)
		return {}, .Usage_Or_Config
	case .Ok:
	}

	// Strictly validate canonical template (schema + lint rule registry) before diffing or syncing.
	tpl_label := pair.tpl.source_label
	tpl_cfg, tpl_val_st := config.parse_and_validate_bytes(tpl_label, transmute([]u8)pair.tpl.content, allocator)
	defer config.config_destroy(&tpl_cfg)
	if tpl_val_st != .Ok || !tpl_cfg.valid {
		_write_err_line(io_ctx.stderr, "error: template '", tpl_label, "' failed strict validation:")
		if len(tpl_cfg.diags.items) > 0 {
			_ = diag.format_bag_compact(io_ctx.stderr, &tpl_cfg.diags, &tpl_cfg.sf)
		}
		return {}, .Usage_Or_Config
	}
	if tpl_cfg.has_lint || len(tpl_cfg.overrides) > 0 {
		tpl_rule_bag: diag.Diag_Bag
		if diag.bag_init(&tpl_rule_bag, diag.Bag_Options{unlimited = true}, allocator) != .None {
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return {}, .IO_Error
		}
		defer diag.bag_destroy(&tpl_rule_bag)

		if !mimir_lint.validate_config_rules(&tpl_cfg, &tpl_rule_bag) {
			_write_err_line(io_ctx.stderr, "error: template '", tpl_label, "' contains invalid lint rule override(s):")
			_ = diag.format_bag_compact(io_ctx.stderr, &tpl_rule_bag, &tpl_cfg.sf)
			return {}, .Usage_Or_Config
		}
	}

	ok_ret = true
	return pair, .Ok
}

@(private = "file")
_CONFIG_MAX_SYMLINK_HOPS :: 40

// Resolve symlink chain up to _CONFIG_MAX_SYMLINK_HOPS so atomic rename updates the symlink target
// rather than clobbering the symlink itself. Caller deletes returned path when owned == true.
@(private = "file", require_results)
_resolve_symlink_target :: proc(
	path: string,
	allocator: mem.Allocator,
) -> (
	resolved: string,
	owned: bool,
	err: os.Error,
) {
	cur := path
	cur_owned := false

	for hops := 0; hops < _CONFIG_MAX_SYMLINK_HOPS; hops += 1 {
		fi, st_err := os.stat_do_not_follow_links(cur, allocator)
		if st_err != nil {
			if st_err == .Not_Exist {
				return cur, cur_owned, nil
			}
			if cur_owned {
				delete(cur, allocator)
			}
			return "", false, st_err
		}
		is_link := fi.type == .Symlink
		os.file_info_delete(fi, allocator)
		if !is_link {
			return cur, cur_owned, nil
		}

		target, rl_err := os.read_link(cur, allocator)
		if rl_err != nil {
			if cur_owned {
				delete(cur, allocator)
			}
			return "", false, rl_err
		}

		next := target
		if !os.is_absolute_path(target) {
			parent := os.dir(cur)
			if len(parent) > 0 {
				joined, j_err := os.join_path({parent, target}, allocator)
				delete(target, allocator)
				if j_err != .None {
					if cur_owned {
						delete(cur, allocator)
					}
					return "", false, .Unknown
				}
				next = joined
			}
		}

		if cur_owned {
			delete(cur, allocator)
		}
		cur = next
		cur_owned = true
	}

	if cur_owned {
		delete(cur, allocator)
	}
	return "", false, .Unknown
}

// Atomically write `content` to `dst_path` using a sibling temporary file + os.rename.
// Resolves symlinks first so symlinked files keep their symlink and update the target.
// Preserves existing file permissions, cleans up temp files on any failure, and NEVER falls
// back to a non-atomic truncating write (so ENOSPC/temp-creation failures never corrupt target).
@(private = "package", require_results)
_atomic_write_file :: proc(
	dst_path: string,
	content: string,
	allocator: mem.Allocator,
) -> os.Error {
	real_dst, dst_owned, link_err := _resolve_symlink_target(dst_path, allocator)
	if link_err != nil {
		return link_err
	}
	defer if dst_owned {
		delete(real_dst, allocator)
	}

	perm := os.Permissions_Read_All + {.Write_User}
	if fi, st_err := os.stat(real_dst, allocator); st_err == nil {
		perm = fi.mode
		os.file_info_delete(fi, allocator)
		// Respect existing file's write permissions: POSIX rename() would otherwise overwrite 0444 files.
		chk_f, chk_err := os.open(real_dst, {.Write})
		if chk_err != nil {
			return chk_err
		}
		_ = os.close(chk_f)
	}

	parent := os.dir(real_dst)
	if len(parent) == 0 {
		parent = "."
	}

	tmp_file, create_err := os.create_temp_file(parent, ".mimir-atomic-*.tmp")
	if create_err != nil {
		return create_err
	}

	tmp_path, clone_err := strings.clone(os.name(tmp_file), allocator)
	if clone_err != .None {
		_ = os.remove(os.name(tmp_file))
		_ = os.close(tmp_file)
		return clone_err
	}
	defer delete(tmp_path, allocator)

	write_ok := _write_all_file(tmp_file, transmute([]u8)content)
	if write_ok {
		_ = os.fchange_mode(tmp_file, perm)
	}
	close_err := os.close(tmp_file)
	if !write_ok || close_err != nil {
		_ = os.remove(tmp_path)
		return close_err if close_err != nil else .Unknown
	}

	if ren_err := os.rename(tmp_path, real_dst); ren_err != nil {
		_ = os.remove(tmp_path)
		return ren_err
	}
	return nil
}

@(private = "file", require_results)
_render_unified_diff_string :: proc(
	path: string,
	old_text: string,
	new_text: string,
	allocator: mem.Allocator,
) -> (
	string,
	bool,
) {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	if err := config.write_config_unified_diff(strings.to_writer(&sb), path, old_text, new_text, allocator); err != .None {
		strings.builder_destroy(&sb)
		return "", false
	}
	return strings.to_string(sb), true
}

// =============================================================================
// Output Formatters (Compact & Strict RFC 8259 JSONL)
// =============================================================================

@(private = "file", require_results)
_write_int_str :: proc(w: io.Writer, v: int) -> io.Error {
	buf: [24]u8 = ---
	return _write_str(w, strconv.write_int(buf[:], i64(v), 10))
}

@(private = "file", require_results)
_write_config_status_compact :: proc(
	w: io.Writer,
	cfg_path: string,
	status_str: string,
	is_valid: bool,
	diff: ^config.Config_Diff,
) -> io.Error {
	_write_str(w, "config: ") or_return
	_write_str(w, cfg_path) or_return
	_write_str(w, " (status=") or_return
	_write_str(w, status_str) or_return
	_write_str(w, ", valid=") or_return
	_write_str(w, "true" if is_valid else "false") or_return
	_write_str(w, ")\n") or_return

	_write_str(w, "counts: missing_required=") or_return
	_write_int_str(w, diff.missing_required_count) or_return
	_write_str(w, " missing_optional=") or_return
	_write_int_str(w, diff.missing_optional_count) or_return
	_write_str(w, " unknown=") or_return
	_write_int_str(w, diff.unknown_count) or_return
	_write_str(w, " customized=") or_return
	_write_int_str(w, diff.customized_count) or_return
	_write_str(w, "\n") or_return

	if diff.template_status == .Clean_Outdated {
		_write_str(w, "hint: run 'mimir config sync' for a safe 1:1 template upgrade\n") or_return
	} else if diff.missing_required_count > 0 {
		_write_str(w, "hint: run 'mimir config diff' or 'mimir config sync --merge --required-only --dry-run'\n") or_return
	} else if diff.unknown_count > 0 || !is_valid {
		_write_str(w, "hint: run 'mimir config diff' and 'mimir validate' to inspect errors\n") or_return
	} else if diff.missing_optional_count > 0 {
		_write_str(w, "hint: run 'mimir config diff' or 'mimir config sync --merge --dry-run'\n") or_return
	}
	return .None
}

@(private = "file", require_results)
_write_config_status_json :: proc(
	w: io.Writer,
	cfg_path: string,
	status_str: string,
	is_valid: bool,
	diff: ^config.Config_Diff,
) -> io.Error {
	_write_str(w, `{"type":"status","config":`) or_return
	_write_json_string(w, cfg_path) or_return
	_write_str(w, `,"status":`) or_return
	_write_json_string(w, status_str) or_return
	_write_str(w, `,"valid":`) or_return
	_write_str(w, "true" if is_valid else "false") or_return
	_write_str(w, `,"missing_required":`) or_return
	_write_int_str(w, diff.missing_required_count) or_return
	_write_str(w, `,"missing_optional":`) or_return
	_write_int_str(w, diff.missing_optional_count) or_return
	_write_str(w, `,"unknown":`) or_return
	_write_int_str(w, diff.unknown_count) or_return
	_write_str(w, `,"customized":`) or_return
	_write_int_str(w, diff.customized_count) or_return
	_write_str(w, "}\n") or_return
	return .None
}

@(private = "file", require_results)
_write_config_diff_compact :: proc(
	w: io.Writer,
	cfg_path: string,
	status_str: string,
	is_valid: bool,
	diff: ^config.Config_Diff,
) -> io.Error {
	_write_str(w, "config: ") or_return
	_write_str(w, cfg_path) or_return
	_write_str(w, " (status=") or_return
	_write_str(w, status_str) or_return
	_write_str(w, ", valid=") or_return
	_write_str(w, "true" if is_valid else "false") or_return
	_write_str(w, ", missing_required=") or_return
	_write_int_str(w, diff.missing_required_count) or_return
	_write_str(w, ", missing_optional=") or_return
	_write_int_str(w, diff.missing_optional_count) or_return
	_write_str(w, ", unknown=") or_return
	_write_int_str(w, diff.unknown_count) or_return
	_write_str(w, ", customized=") or_return
	_write_int_str(w, diff.customized_count) or_return
	_write_str(w, ")\n") or_return

	categories := [4]config.Config_Diff_Category{
		.Missing_Required,
		.Missing_Optional,
		.Unknown_Or_Deprecated,
		.Customized,
	}

	for cat in categories {
		has_any := false
		for &it in diff.items {
			if it.category == cat {
				has_any = true
				break
			}
		}
		if !has_any {
			continue
		}

		_write_str(w, config.config_diff_category_name(cat)) or_return
		_write_str(w, ":\n") or_return

		for &it in diff.items {
			if it.category != cat {
				continue
			}
			switch cat {
			case .Missing_Required, .Missing_Optional:
				_write_str(w, "  + ") or_return
				if it.is_section {
					_write_str(w, "[") or_return
					_write_str(w, it.section) or_return
					_write_str(w, "]\n") or_return
				} else {
					_write_str(w, it.section) or_return
					_write_str(w, ".") or_return
					_write_str(w, it.key) or_return
					_write_str(w, " = ") or_return
					_write_str(w, it.default_val) or_return
					_write_str(w, "\n") or_return
				}

			case .Unknown_Or_Deprecated:
				_write_str(w, "  ? ") or_return
				if it.is_section {
					_write_str(w, "[") or_return
					_write_str(w, it.section) or_return
					_write_str(w, "]\n") or_return
				} else if len(it.section) > 0 {
					_write_str(w, it.section) or_return
					_write_str(w, ".") or_return
					_write_str(w, it.key) or_return
					if len(it.current_val) > 0 {
						_write_str(w, " = ") or_return
						_write_str(w, it.current_val) or_return
					}
					_write_str(w, "\n") or_return
				} else {
					_write_str(w, it.key) or_return
					if len(it.current_val) > 0 {
						_write_str(w, " = ") or_return
						_write_str(w, it.current_val) or_return
					}
					_write_str(w, "\n") or_return
				}

			case .Customized:
				_write_str(w, "  ~ ") or_return
				if it.section == "overrides" {
					_write_str(w, "overrides") or_return
					_write_str(w, it.key) or_return
					if len(it.current_val) > 0 {
						_write_str(w, " files=") or_return
						_write_str(w, it.current_val) or_return
					}
					_write_str(w, "\n") or_return
				} else if it.section == "boundaries" {
					_write_str(w, "boundaries") or_return
					_write_str(w, it.key) or_return
					if len(it.current_val) > 0 {
						_write_str(w, " from=") or_return
						_write_str(w, it.current_val) or_return
					}
					_write_str(w, "\n") or_return
				} else {
					_write_str(w, it.section) or_return
					_write_str(w, ".") or_return
					_write_str(w, it.key) or_return
					_write_str(w, " = ") or_return
					_write_str(w, it.current_val) or_return
					if len(it.default_val) > 0 {
						_write_str(w, " (template: ") or_return
						_write_str(w, it.default_val) or_return
						_write_str(w, ")") or_return
					}
					_write_str(w, "\n") or_return
				}
			}
		}
	}

	if is_valid && !config.config_diff_has_actionable(diff) {
		_write_str(w, "ok: no actionable config differences\n") or_return
	}
	return .None
}

@(private = "file", require_results)
_write_config_diff_json :: proc(
	w: io.Writer,
	cfg_path: string,
	status_str: string,
	is_valid: bool,
	diff: ^config.Config_Diff,
) -> io.Error {
	// Line 1: status summary record.
	_write_str(w, `{"type":"status","config":`) or_return
	_write_json_string(w, cfg_path) or_return
	_write_str(w, `,"status":`) or_return
	_write_json_string(w, status_str) or_return
	_write_str(w, `,"valid":`) or_return
	_write_str(w, "true" if is_valid else "false") or_return
	_write_str(w, `,"missing_required":`) or_return
	_write_int_str(w, diff.missing_required_count) or_return
	_write_str(w, `,"missing_optional":`) or_return
	_write_int_str(w, diff.missing_optional_count) or_return
	_write_str(w, `,"unknown":`) or_return
	_write_int_str(w, diff.unknown_count) or_return
	_write_str(w, `,"customized":`) or_return
	_write_int_str(w, diff.customized_count) or_return
	_write_str(w, "}\n") or_return

	// Subsequent lines: per-item diff records.
	for &it in diff.items {
		_write_str(w, `{"type":"diff","category":`) or_return
		_write_json_string(w, config.config_diff_category_name(it.category)) or_return
		_write_str(w, `,"section":`) or_return
		_write_json_string(w, it.section) or_return
		_write_str(w, `,"key":`) or_return
		_write_json_string(w, it.key) or_return
		_write_str(w, `,"is_section":`) or_return
		_write_str(w, "true" if it.is_section else "false") or_return
		_write_str(w, `,"current":`) or_return
		_write_json_string(w, it.current_val) or_return
		_write_str(w, `,"default":`) or_return
		_write_json_string(w, it.default_val) or_return
		_write_str(w, "}\n") or_return
	}
	return .None
}

@(private = "file", require_results)
_write_sync_simple_json :: proc(
	w: io.Writer,
	action: string,
	status_str: string,
	dry_run: bool,
	changed: bool,
	cfg_path: string,
	diff_str: string,
	hint: string,
) -> io.Error {
	_write_str(w, `{"type":"sync","action":`) or_return
	_write_json_string(w, action) or_return
	_write_str(w, `,"status":`) or_return
	_write_json_string(w, status_str) or_return
	_write_str(w, `,"dry_run":`) or_return
	_write_str(w, "true" if dry_run else "false") or_return
	_write_str(w, `,"changed":`) or_return
	_write_str(w, "true" if changed else "false") or_return
	_write_str(w, `,"config":`) or_return
	_write_json_string(w, cfg_path) or_return
	if len(diff_str) > 0 {
		_write_str(w, `,"diff":`) or_return
		_write_json_string(w, diff_str) or_return
	}
	if len(hint) > 0 {
		_write_str(w, `,"hint":`) or_return
		_write_json_string(w, hint) or_return
	}
	_write_str(w, "}\n") or_return
	return .None
}

@(private = "file", require_results)
_write_sync_merge_compact :: proc(
	w: io.Writer,
	dry_run: bool,
	cfg_path: string,
	mres: ^config.Config_Merge_Result,
) -> io.Error {
	has_adds := mres.added_keys > 0 || mres.added_sections > 0
	extra_removed := max(0, mres.removed_keys - mres.migrated_keys)

	if has_adds {
		_write_str(w, "dry-run: would add " if dry_run else "merged: added ") or_return
		_write_int_str(w, mres.added_keys) or_return
		_write_str(w, " key(s) and ") or_return
		_write_int_str(w, mres.added_sections) or_return
		_write_str(w, " section(s)") or_return
		if mres.migrated_keys > 0 {
			_write_str(w, ", migrate " if dry_run else ", migrated ") or_return
			_write_int_str(w, mres.migrated_keys) or_return
			_write_str(w, " key(s)") or_return
		}
		if extra_removed > 0 {
			_write_str(w, ", remove " if dry_run else ", removed ") or_return
			_write_int_str(w, extra_removed) or_return
			_write_str(w, " deprecated key(s)") or_return
		}
		_write_str(w, " to ") or_return
		_write_str(w, cfg_path) or_return
		_write_str(w, "\n") or_return
	} else if mres.migrated_keys > 0 {
		_write_str(w, "dry-run: would migrate " if dry_run else "merged: migrated ") or_return
		_write_int_str(w, mres.migrated_keys) or_return
		_write_str(w, " key(s)") or_return
		if extra_removed > 0 {
			_write_str(w, ", remove " if dry_run else ", removed ") or_return
			_write_int_str(w, extra_removed) or_return
			_write_str(w, " deprecated key(s)") or_return
		}
		_write_str(w, " in ") or_return
		_write_str(w, cfg_path) or_return
		_write_str(w, "\n") or_return
	} else if mres.removed_keys > 0 {
		_write_str(w, "dry-run: would remove " if dry_run else "merged: removed ") or_return
		_write_int_str(w, mres.removed_keys) or_return
		_write_str(w, " deprecated key(s) from ") or_return
		_write_str(w, cfg_path) or_return
		_write_str(w, "\n") or_return
	} else {
		_write_str(w, "dry-run: would update " if dry_run else "merged: updated ") or_return
		_write_str(w, cfg_path) or_return
		_write_str(w, "\n") or_return
	}

	if mres.removed_keys > 0 {
		_write_str(w, "  - map.cache_dir\n") or_return
	}
	for a in mres.additions {
		_write_str(w, "  + ") or_return
		if a.is_section {
			_write_str(w, "[") or_return
			_write_str(w, a.section) or_return
			_write_str(w, "]\n") or_return
		} else {
			_write_str(w, a.section) or_return
			_write_str(w, ".") or_return
			_write_str(w, a.key) or_return
			_write_str(w, "\n") or_return
		}
	}
	return .None
}

@(private = "file", require_results)
_write_sync_merge_json :: proc(
	w: io.Writer,
	action: string,
	dry_run: bool,
	changed: bool,
	cfg_path: string,
	mres: ^config.Config_Merge_Result,
	diff_str: string,
) -> io.Error {
	_write_str(w, `{"type":"sync","action":`) or_return
	_write_json_string(w, action) or_return
	_write_str(w, `,"dry_run":`) or_return
	_write_str(w, "true" if dry_run else "false") or_return
	_write_str(w, `,"changed":`) or_return
	_write_str(w, "true" if changed else "false") or_return
	_write_str(w, `,"added_keys":`) or_return
	_write_int_str(w, mres.added_keys) or_return
	_write_str(w, `,"added_sections":`) or_return
	_write_int_str(w, mres.added_sections) or_return
	_write_str(w, `,"removed_keys":`) or_return
	_write_int_str(w, mres.removed_keys) or_return
	_write_str(w, `,"migrated_keys":`) or_return
	_write_int_str(w, mres.migrated_keys) or_return
	_write_str(w, `,"config":`) or_return
	_write_json_string(w, cfg_path) or_return
	_write_str(w, `,"added":[`) or_return
	for a, i in mres.additions {
		if i > 0 {
			_write_str(w, ",") or_return
		}
		_write_str(w, `{"section":`) or_return
		_write_json_string(w, a.section) or_return
		_write_str(w, `,"key":`) or_return
		_write_json_string(w, a.key) or_return
		_write_str(w, `,"is_section":`) or_return
		_write_str(w, "true" if a.is_section else "false") or_return
		_write_str(w, "}") or_return
	}
	_write_str(w, "]") or_return
	if len(diff_str) > 0 {
		_write_str(w, `,"diff":`) or_return
		_write_json_string(w, diff_str) or_return
	}
	_write_str(w, "}\n") or_return
	return .None
}
