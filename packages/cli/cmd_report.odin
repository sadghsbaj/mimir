#+vet explicit-allocators
package mimir_cli

import "core:fmt"
import "core:io"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"
import bproc "mimir_browser:proc"
import test_core "mimir_test:core"
import report "../report"

// =============================================================================
// Subcommand Metadata & Compact Help
// =============================================================================

@(private = "file")
_Report_Subcmd :: enum u8 {
	Config = 0,
	New,
	List,
	Push,
	Sync,
	Inbox,
	Show,
	Resolve,
	Verify,
	Reopen,
	Delete,
}

@(private = "file")
@(rodata)
_REPORT_SUBCMD_HELP := [_Report_Subcmd]string{
	.Config = "usage: mimir report config [--backend github|local] [--repo <owner/name>] [--local-dir <path>] [--label <name>] [--show] [--json]\n" +
		"Inspect or configure global ~/.config/mimir/report.toml backend.\n" +
		"flags:\n" +
		"  --backend <github|local>  Select sync backend (default inferred from --repo/--local-dir)\n" +
		"  --repo <owner/name>       GitHub repository for 'github' backend (implies --backend github)\n" +
		"  --local-dir <path>        Shared directory for 'local' backend (implies --backend local if no --repo)\n" +
		"  --label <name>            Issue label for reports (default: mimir-report)\n" +
		"  --show                    Show effective config without modifying disk\n" +
		"  --json                    Output strict RFC 8259 minified JSONL\n" +
		"  -h, --help                Show help\n",
	.New = "usage: mimir report new --title <text> [--cmd <cmd>] [--code <code>] [--repro <cmd>] [--expected <text>] [--observed <text>] [--workaround <text>] [--body-file <path>] [--push] [--allow-secrets] [--config <path>] [--json]\n" +
		"Create a local report draft in <cache_dir>/reports/ and optionally push it.\n" +
		"flags:\n" +
		"  --title <text>       Required report title (1..200 printable chars)\n" +
		"  --cmd <cmd>          Command that triggered the bug\n" +
		"  --code <code>        Diagnostic code (e.g. X12345)\n" +
		"  --repro <cmd>        Minimal repro command for ## Reproduce\n" +
		"  --expected <text>    Expected behavior\n" +
		"  --observed <text>    Observed buggy behavior\n" +
		"  --workaround <text>  Temporary workaround\n" +
		"  --body-file <path>   Markdown body file (mutually exclusive with --repro/--expected/--observed/--workaround)\n" +
		"  --push               Push immediately after writing local draft\n" +
		"  --allow-secrets      Bypass pre-push secret scan\n" +
		"  --config <path>      Explicit path to mimir.toml\n" +
		"  --json               Output strict RFC 8259 minified JSONL\n" +
		"  -h, --help           Show help\n",
	.List = "usage: mimir report list [--status all|actionable|draft|open|fixed|verified|reopened] [--limit <N>] [--config <path>] [--json]\n" +
		"List local reports in <cache_dir>/reports/ (strictly read-only).\n" +
		"flags:\n" +
		"  --status <filter>  Status filter (default: all)\n" +
		"  --limit <N>        Maximum number of reports to show (1..500)\n" +
		"  --config <path>    Explicit path to mimir.toml\n" +
		"  --json             Output strict RFC 8259 minified JSONL\n" +
		"  -h, --help         Show help\n",
	.Push = "usage: mimir report push [id_or_file] [--dry-run] [--allow-secrets] [--config <path>] [--json]\n" +
		"Push local draft report(s) to the configured backend after secret scanning.\n" +
		"flags:\n" +
		"  --dry-run        Validate and scan without pushing or modifying files\n" +
		"  --allow-secrets  Bypass pre-push secret scan\n" +
		"  --config <path>  Explicit path to mimir.toml\n" +
		"  --json           Output strict RFC 8259 minified JSONL\n" +
		"  -h, --help       Show help\n",
	.Sync = "usage: mimir report sync [--config <path>] [--json]\n" +
		"Sync remote status into local reports and evaluate running binary freshness.\n" +
		"flags:\n" +
		"  --config <path>  Explicit path to mimir.toml\n" +
		"  --json           Output strict RFC 8259 minified JSONL\n" +
		"  -h, --help       Show help\n",
	.Inbox = "usage: mimir report inbox [--status actionable|open|fixed|reopened|verified|all] [--project <name>] [--limit <N>] [--json]\n" +
		"List incoming reports from the configured backend (works without mimir.toml).\n" +
		"flags:\n" +
		"  --status <filter>  Status filter (default: actionable = open + reopened)\n" +
		"  --project <name>   Filter by consuming project name\n" +
		"  --limit <N>        Maximum reports to show (default: 50, clamped 1..500)\n" +
		"  --json             Output strict RFC 8259 minified JSONL\n" +
		"  -h, --help         Show help\n",
	.Show = "usage: mimir report show <id> [--config <path>] [--json]\n" +
		"Show full metadata and body for a local or remote report (leading #N queries remote directly).\n" +
		"flags:\n" +
		"  --config <path>  Explicit path to mimir.toml\n" +
		"  --json           Output strict RFC 8259 minified JSONL\n" +
		"  -h, --help       Show help\n",
	.Resolve = "usage: mimir report resolve <id> [--commit <sha>] [--commit-time <utc>] --note <text> [--config <path>] [--json]\n" +
		"Mark a report fixed (keeps remote issue OPEN with status:fixed; auto-detects HEAD commit if omitted).\n" +
		"flags:\n" +
		"  --commit <sha>       Fix git commit SHA (default: git rev-parse --short=12 HEAD)\n" +
		"  --commit-time <utc>  Commit timestamp in RFC3339 UTC (default: auto-detected from git)\n" +
		"  --note <text>        Required explanation of the fix\n" +
		"  --config <path>      Explicit path to mimir.toml\n" +
		"  --json               Output strict RFC 8259 minified JSONL\n" +
		"  -h, --help           Show help\n",
	.Verify = "usage: mimir report verify <id> [--run-repro] [--timeout-ms <N>] [--keep-local] [--note <text>] [--config <path>] [--json]\n" +
		"Verify a fix (optionally running local ## Reproduce block), close remote issue, and clean up local file.\n" +
		"flags:\n" +
		"  --run-repro       Execute local workspace report's single sh/bash ## Reproduce block first\n" +
		"  --timeout-ms <N>  Repro timeout in ms (1000..300000; default: 60000)\n" +
		"  --keep-local      Keep local report file (marked verified) instead of deleting it\n" +
		"  --note <text>     Optional verification note\n" +
		"  --config <path>   Explicit path to mimir.toml\n" +
		"  --json            Output strict RFC 8259 minified JSONL\n" +
		"  -h, --help        Show help\n",
	.Reopen = "usage: mimir report reopen <id> --note <text> [--config <path>] [--json]\n" +
		"Reopen a report with status:reopened and current binary metadata.\n" +
		"flags:\n" +
		"  --note <text>    Required explanation of why the bug still reproduces\n" +
		"  --config <path>  Explicit path to mimir.toml\n" +
		"  --json           Output strict RFC 8259 minified JSONL\n" +
		"  -h, --help       Show help\n",
	.Delete = "usage: mimir report delete <id> [--config <path>] [--json]\n" +
		"Delete a local report file from <cache_dir>/reports/ (never touches remote).\n" +
		"flags:\n" +
		"  --config <path>  Explicit path to mimir.toml\n" +
		"  --json           Output strict RFC 8259 minified JSONL\n" +
		"  -h, --help       Show help\n",
}

// =============================================================================
// Top-Level Dispatch: `mimir report <subcommand> [args] [flags]`
// =============================================================================

@(private = "package", require_results)
_cmd_report :: proc(
	args: []string,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	json_hint := _report_args_has_json(args)
	for arg in args {
		if _report_str_has_nul(arg) {
			return _report_fail_msg(
				io_ctx,
				json_hint,
				.Usage_Or_Config,
				"argument must not contain NUL bytes",
				"",
			)
		}
	}

	if len(args) == 0 {
		return _report_fail_msg(
			io_ctx,
			false,
			.Usage_Or_Config,
			"expected a subcommand after 'mimir report'",
			"run 'mimir help report'",
		)
	}

	sub := args[0]
	rest := args[1:]

	if sub == "-h" || sub == "--help" {
		_, err := write_command_help(io_ctx.stdout, "report")
		return .IO_Error if err != .None else .Ok
	}

	switch sub {
	case "config":
		return _cmd_report_config(rest, io_ctx, allocator)
	case "new":
		return _cmd_report_new(rest, io_ctx, allocator)
	case "list":
		return _cmd_report_list(rest, io_ctx, allocator)
	case "push":
		return _cmd_report_push(rest, io_ctx, allocator)
	case "sync":
		return _cmd_report_sync(rest, io_ctx, allocator)
	case "inbox":
		return _cmd_report_inbox(rest, io_ctx, allocator)
	case "show":
		return _cmd_report_show(rest, io_ctx, allocator)
	case "resolve":
		return _cmd_report_resolve(rest, io_ctx, allocator)
	case "verify":
		return _cmd_report_verify(rest, io_ctx, allocator)
	case "reopen":
		return _cmd_report_reopen(rest, io_ctx, allocator)
	case "delete":
		return _cmd_report_delete(rest, io_ctx, allocator)
	}

	if len(sub) > 0 && sub[0] == '-' {
		msg := fmt.aprintf("unknown flag '%s' for 'report'", sub, allocator = allocator)
		defer delete(msg, allocator)
		return _report_fail_msg(io_ctx, json_hint, .Usage_Or_Config, msg, "run 'mimir help report'")
	}
	msg := fmt.aprintf("unknown subcommand '%s' for 'report'", sub, allocator = allocator)
	defer delete(msg, allocator)
	return _report_fail_msg(io_ctx, json_hint, .Usage_Or_Config, msg, "run 'mimir help report'")
}

// =============================================================================
// 1. `mimir report config`
// =============================================================================

@(private = "file", require_results)
_cmd_report_config :: proc(
	args: []string,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	json_mode := _report_args_has_json(args)
	has_backend := false
	backend_val := report.Backend_Kind.Local
	has_repo := false
	repo_val := ""
	has_local_dir := false
	local_dir_val := ""
	has_label := false
	label_val := ""
	show_only := false

	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "-h" || arg == "--help" {
			return .IO_Error if _write_str(io_ctx.stdout, _REPORT_SUBCMD_HELP[.Config]) != .None else .Ok
		}
		if arg == "--json" {
			json_mode = true
			continue
		}
		if arg == "--show" {
			show_only = true
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--backend"); matched {
			if !ok {
				return _report_fail_msg(io_ctx, json_mode, .Usage_Or_Config, "'--backend' requires 'github' or 'local'", "")
			}
			bk, bk_ok := report.parse_backend_kind(val)
			if !bk_ok {
				return _report_fail_msg(io_ctx, json_mode, .Usage_Or_Config, "invalid '--backend' value", "expected 'github' or 'local'")
			}
			has_backend = true
			backend_val = bk
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--repo"); matched {
			if !ok {
				return _report_fail_msg(io_ctx, json_mode, .Usage_Or_Config, "'--repo' requires '<owner/name>'", "")
			}
			has_repo = true
			repo_val = val
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--local-dir"); matched {
			if !ok {
				return _report_fail_msg(io_ctx, json_mode, .Usage_Or_Config, "'--local-dir' requires a non-empty path", "")
			}
			has_local_dir = true
			local_dir_val = val
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--label"); matched {
			if !ok {
				return _report_fail_msg(io_ctx, json_mode, .Usage_Or_Config, "'--label' requires a non-empty label name", "")
			}
			has_label = true
			label_val = val
			continue
		}
		if len(arg) > 0 && arg[0] == '-' {
			msg := fmt.aprintf("unknown flag '%s' for 'report config'", arg, allocator = allocator)
			defer delete(msg, allocator)
			return _report_fail_msg(io_ctx, json_mode, .Usage_Or_Config, msg, "")
		}
		msg := fmt.aprintf("unexpected argument '%s' for 'report config'", arg, allocator = allocator)
		defer delete(msg, allocator)
		return _report_fail_msg(io_ctx, json_mode, .Usage_Or_Config, msg, "")
	}

	mutating := has_backend || has_repo || has_local_dir || has_label
	if show_only && mutating {
		return _report_fail_msg(
			io_ctx,
			json_mode,
			.Usage_Or_Config,
			"'--show' cannot be combined with config modification flags",
			"",
		)
	}

	cfg, load_err := report.load_user_config(allocator)
	if !report.report_err_ok(load_err) {
		defer report.report_error_destroy(&load_err)
		return _report_fail_err(io_ctx, json_mode, &load_err)
	}
	defer report.user_config_destroy(&cfg)

	if !mutating {
		if json_mode {
			if _write_config_json(io_ctx.stdout, &cfg, false) != .None {
				return .IO_Error
			}
			return .Ok
		}
		if _write_config_compact(io_ctx.stdout, &cfg, false, allocator) != .None {
			return .IO_Error
		}
		return .Ok
	}

	if has_repo {
		_report_replace_str(&cfg.github_repo, repo_val, allocator)
	}
	if has_local_dir {
		_report_replace_str(&cfg.local_dir, local_dir_val, allocator)
	}
	if has_label {
		_report_replace_str(&cfg.label, label_val, allocator)
	}
	if has_backend {
		cfg.backend = backend_val
	} else if has_repo {
		cfg.backend = .Github
	} else if has_local_dir && !has_repo {
		cfg.backend = .Local
	}

	if val_err := report.validate_user_config(&cfg, allocator); !report.report_err_ok(val_err) {
		defer report.report_error_destroy(&val_err)
		return _report_fail_err(io_ctx, json_mode, &val_err)
	}

	if save_err := report.save_user_config(&cfg, allocator); !report.report_err_ok(save_err) {
		defer report.report_error_destroy(&save_err)
		return _report_fail_err(io_ctx, json_mode, &save_err)
	}

	reloaded, reload_err := report.load_user_config(allocator)
	if !report.report_err_ok(reload_err) {
		defer report.report_error_destroy(&reload_err)
		return _report_fail_err(io_ctx, json_mode, &reload_err)
	}
	defer report.user_config_destroy(&reloaded)

	if json_mode {
		if _write_config_json(io_ctx.stdout, &reloaded, true) != .None {
			return .IO_Error
		}
		return .Ok
	}
	if _write_config_compact(io_ctx.stdout, &reloaded, true, allocator) != .None {
		return .IO_Error
	}
	return .Ok
}

// =============================================================================
// 2. `mimir report new`
// =============================================================================

@(private = "file", require_results)
_cmd_report_new :: proc(
	args: []string,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	json_mode := _report_args_has_json(args)
	title := ""
	cmd_str := ""
	diag_code := ""
	repro_cmd := ""
	expected := ""
	observed := ""
	workaround := ""
	body_file := ""
	explicit_cfg := ""
	do_push := false
	allow_secrets := false
	has_repro := false
	has_expected := false
	has_observed := false
	has_workaround := false
	has_body_file := false

	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "-h" || arg == "--help" {
			return .IO_Error if _write_str(io_ctx.stdout, _REPORT_SUBCMD_HELP[.New]) != .None else .Ok
		}
		if arg == "--json" {
			json_mode = true
			continue
		}
		if arg == "--push" {
			do_push = true
			continue
		}
		if arg == "--allow-secrets" {
			allow_secrets = true
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--title"); matched {
			if !ok {
				return _report_fail_msg(io_ctx, json_mode, .Usage_Or_Config, "'--title' requires a non-empty value", "")
			}
			title = val
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--cmd"); matched {
			if !ok {
				return _report_fail_msg(io_ctx, json_mode, .Usage_Or_Config, "'--cmd' requires a non-empty value", "")
			}
			cmd_str = val
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--code"); matched {
			if !ok {
				return _report_fail_msg(io_ctx, json_mode, .Usage_Or_Config, "'--code' requires a non-empty value", "")
			}
			diag_code = val
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--repro"); matched {
			if !ok {
				return _report_fail_msg(io_ctx, json_mode, .Usage_Or_Config, "'--repro' requires a non-empty command", "")
			}
			repro_cmd = val
			has_repro = true
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--expected"); matched {
			if !ok {
				return _report_fail_msg(io_ctx, json_mode, .Usage_Or_Config, "'--expected' requires a non-empty value", "")
			}
			expected = val
			has_expected = true
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--observed"); matched {
			if !ok {
				return _report_fail_msg(io_ctx, json_mode, .Usage_Or_Config, "'--observed' requires a non-empty value", "")
			}
			observed = val
			has_observed = true
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--workaround"); matched {
			if !ok {
				return _report_fail_msg(io_ctx, json_mode, .Usage_Or_Config, "'--workaround' requires a non-empty value", "")
			}
			workaround = val
			has_workaround = true
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--body-file"); matched {
			if !ok {
				return _report_fail_msg(io_ctx, json_mode, .Usage_Or_Config, "'--body-file' requires a file path", "")
			}
			body_file = val
			has_body_file = true
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--config"); matched {
			if !ok {
				return _report_fail_msg(io_ctx, json_mode, .Usage_Or_Config, "'--config' requires a file path", "")
			}
			explicit_cfg = val
			continue
		}
		if len(arg) > 0 && arg[0] == '-' {
			msg := fmt.aprintf("unknown flag '%s' for 'report new'", arg, allocator = allocator)
			defer delete(msg, allocator)
			return _report_fail_msg(io_ctx, json_mode, .Usage_Or_Config, msg, "")
		}
		msg := fmt.aprintf("unexpected argument '%s' for 'report new'", arg, allocator = allocator)
		defer delete(msg, allocator)
		return _report_fail_msg(io_ctx, json_mode, .Usage_Or_Config, msg, "")
	}

	if len(title) == 0 {
		return _report_fail_msg(
			io_ctx,
			json_mode,
			.Usage_Or_Config,
			"'report new' requires --title <text>",
			"run 'mimir report new --help'",
		)
	}
	if !report.validate_title(title) {
		return _report_fail_msg(
			io_ctx,
			json_mode,
			.Usage_Or_Config,
			"invalid --title value",
			"title must be 1..200 printable characters without newlines or control chars",
		)
	}
	if has_body_file && (has_repro || has_expected || has_observed || has_workaround) {
		return _report_fail_msg(
			io_ctx,
			json_mode,
			.Usage_Or_Config,
			"'--body-file' cannot be combined with --repro, --expected, --observed, or --workaround",
			"",
		)
	}

	cwd := io_ctx.cwd if len(io_ctx.cwd) > 0 else "."

	body := ""
	if has_body_file {
		resolved_bf, bf_owned, bf_ok := _resolve_path_from_dir(cwd, body_file, allocator)
		if !bf_ok {
			return _report_fail_msg(io_ctx, json_mode, .IO_Error, "failed to resolve --body-file path", "")
		}
		defer if bf_owned {
			delete(resolved_bf, allocator)
		}
		raw_body, rerr := report.read_regular_file_bounded(resolved_bf, report.MAX_REPORT_BODY_BYTES, allocator)
		if !report.report_err_ok(rerr) {
			defer report.report_error_destroy(&rerr)
			return _report_fail_err(io_ctx, json_mode, &rerr)
		}
		body = string(raw_body)
	} else {
		body = report.build_default_report_body(cmd_str, repro_cmd, expected, observed, workaround, allocator)
		if len(body) > report.MAX_REPORT_BODY_BYTES {
			delete(body, allocator)
			return _report_fail_msg(
				io_ctx,
				json_mode,
				.Invalid_Format,
				"report body exceeds 64 KiB limit",
				"",
			)
		}
	}

	resolved_cfg, cfg_owned, cfg_ok := _resolve_path_from_dir(cwd, explicit_cfg, allocator)
	if !cfg_ok {
		_report_delete_str(body, allocator)
		return _report_fail_msg(io_ctx, json_mode, .IO_Error, "failed to resolve --config path", "")
	}
	defer if cfg_owned {
		delete(resolved_cfg, allocator)
	}

	project_root, cache_dir, reports_dir, dir_err := report.resolve_project_reports_dir(cwd, resolved_cfg, allocator)
	if !report.report_err_ok(dir_err) {
		_report_delete_str(body, allocator)
		defer report.report_error_destroy(&dir_err)
		return _report_fail_err(io_ctx, json_mode, &dir_err)
	}
	defer {
		delete(project_root, allocator)
		delete(cache_dir, allocator)
		delete(reports_dir, allocator)
	}

	if ensure_err := report.ensure_reports_dir(project_root, cache_dir, reports_dir, allocator); !report.report_err_ok(ensure_err) {
		_report_delete_str(body, allocator)
		defer report.report_error_destroy(&ensure_err)
		return _report_fail_err(io_ctx, json_mode, &ensure_err)
	}

	local_id, lid_err := report.next_local_id(reports_dir, allocator)
	if !report.report_err_ok(lid_err) {
		_report_delete_str(body, allocator)
		defer report.report_error_destroy(&lid_err)
		return _report_fail_err(io_ctx, json_mode, &lid_err)
	}

	report_id := report.generate_report_id(allocator)
	env := report.collect_env(project_root, allocator)
	defer report.env_info_destroy(&env)

	initial_backend := report.Backend_Kind.Local
	if ucfg, uerr := report.load_user_config(allocator); report.report_err_ok(uerr) {
		initial_backend = ucfg.backend
		report.user_config_destroy(&ucfg)
	} else {
		report.report_error_destroy(&uerr)
	}

	doc := report.Report_Doc{
		meta = report.Report_Meta{
			report_id        = report_id,
			local_id         = local_id,
			remote_id        = "",
			backend          = initial_backend,
			status           = .Draft,
			title            = _report_clone_str(title, allocator),
			project          = _report_clone_str(env.project, allocator),
			project_rev      = _report_clone_str(env.project_rev, allocator),
			command          = _report_clone_str(cmd_str, allocator),
			diag_code        = _report_clone_str(diag_code, allocator),
			mimir_version    = _report_clone_str(env.mimir_version, allocator),
			mimir_git_sha    = _report_clone_str(env.mimir_git_sha, allocator),
			mimir_bin_sha256 = _report_clone_str(env.mimir_bin_sha256, allocator),
			os_arch          = _report_clone_str(env.os_arch, allocator),
			created_at       = _report_clone_str(env.now_rfc3339, allocator),
			updated_at       = _report_clone_str(env.now_rfc3339, allocator),
			allocator        = allocator,
		},
		body      = body,
		file_path = "",
		allocator = allocator,
	}
	defer report.report_doc_destroy(&doc)

	written_path, werr := report.write_local_report(project_root, reports_dir, &doc, allocator)
	if !report.report_err_ok(werr) {
		defer report.report_error_destroy(&werr)
		return _report_fail_err(io_ctx, json_mode, &werr)
	}
	doc.file_path = written_path

	pushed := false
	deduplicated := false
	push_url := ""
	defer _report_delete_str(push_url, allocator)
	fallback_warn := ""
	defer _report_delete_str(fallback_warn, allocator)

	if do_push {
		pres, perr := _push_single_doc(&doc, project_root, reports_dir, allow_secrets, &fallback_warn, allocator)
		if !report.report_err_ok(perr) {
			defer report.report_error_destroy(&perr)
			// Preserve local draft and surface its path in hint.
			hint_with_draft := ""
			if len(perr.hint) > 0 {
				hint_with_draft = fmt.aprintf("%s (local draft preserved at %s)", perr.hint, doc.file_path, allocator = allocator)
			} else {
				hint_with_draft = fmt.aprintf("local draft preserved at %s", doc.file_path, allocator = allocator)
			}
			defer delete(hint_with_draft, allocator)
			return _report_fail_msg(io_ctx, json_mode, perr.kind, perr.message, hint_with_draft)
		}
		defer report.push_result_destroy(&pres)
		if len(fallback_warn) > 0 {
			_ = _write_str(io_ctx.stderr, fallback_warn)
			_ = _write_str(io_ctx.stderr, "\n")
		}
		pushed = true
		deduplicated = pres.deduplicated
		push_url = _report_clone_str(pres.url, allocator)
	}

	if json_mode {
		_ = _write_str(io_ctx.stdout, `{"ok":true,"action":"new","pushed":`)
		_ = _write_str(io_ctx.stdout, "true" if pushed else "false")
		_ = _write_str(io_ctx.stdout, `,"deduplicated":`)
		_ = _write_str(io_ctx.stdout, "true" if deduplicated else "false")
		_ = _write_str(io_ctx.stdout, `,"url":`)
		_ = _write_json_string(io_ctx.stdout, push_url)
		_ = _write_str(io_ctx.stdout, `,"file_path":`)
		_ = _write_json_string(io_ctx.stdout, doc.file_path)
		if len(fallback_warn) > 0 {
			_ = _write_str(io_ctx.stdout, `,"config_exists":false,"warning":`)
			_ = _write_json_string(io_ctx.stdout, fallback_warn)
		}
		_ = _write_str(io_ctx.stdout, `,"report":`)
		if _write_report_meta_json(io_ctx.stdout, &doc.meta) != .None {
			return .IO_Error
		}
		if _write_str(io_ctx.stdout, "}\n") != .None {
			return .IO_Error
		}
		return .Ok
	}

	if pushed {
		line := fmt.aprintf(
			"ok: created and pushed report %s -> #%s (%s) [%s]\n",
			doc.meta.local_id,
			doc.meta.remote_id,
			push_url,
			doc.file_path,
			allocator = allocator,
		)
		defer delete(line, allocator)
		if _write_str(io_ctx.stdout, line) != .None {
			return .IO_Error
		}
		return .Ok
	}

	line := fmt.aprintf("ok: created report %s (draft) -> %s\n", doc.meta.local_id, doc.file_path, allocator = allocator)
	defer delete(line, allocator)
	if _write_str(io_ctx.stdout, line) != .None {
		return .IO_Error
	}
	return .Ok
}

// =============================================================================
// 3. `mimir report list` (Strictly Read-Only)
// =============================================================================

@(private = "file", require_results)
_cmd_report_list :: proc(
	args: []string,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	json_mode := _report_args_has_json(args)
	filter := report.Status_Filter.All
	explicit_cfg := ""
	limit := 0 // 0 = unlimited

	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "-h" || arg == "--help" {
			return .IO_Error if _write_str(io_ctx.stdout, _REPORT_SUBCMD_HELP[.List]) != .None else .Ok
		}
		if arg == "--json" {
			json_mode = true
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--status"); matched {
			if !ok {
				return _report_fail_msg(io_ctx, json_mode, .Usage_Or_Config, "'--status' requires a filter value", "")
			}
			f, fok := report.parse_status_filter(val)
			if !fok {
				return _report_fail_msg(
					io_ctx,
					json_mode,
					.Usage_Or_Config,
					"invalid '--status' value",
					"expected all|actionable|draft|open|fixed|verified|reopened",
				)
			}
			filter = f
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--limit"); matched {
			if !ok {
				return _report_fail_msg(io_ctx, json_mode, .Usage_Or_Config, "'--limit' requires an integer", "")
			}
			n, nok := strconv.parse_int(val, 10)
			if !nok || n < 1 || n > 500 {
				return _report_fail_msg(io_ctx, json_mode, .Usage_Or_Config, "invalid '--limit' value", "expected integer in 1..500")
			}
			limit = n
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--config"); matched {
			if !ok {
				return _report_fail_msg(io_ctx, json_mode, .Usage_Or_Config, "'--config' requires a file path", "")
			}
			explicit_cfg = val
			continue
		}
		if len(arg) > 0 && arg[0] == '-' {
			msg := fmt.aprintf("unknown flag '%s' for 'report list'", arg, allocator = allocator)
			defer delete(msg, allocator)
			return _report_fail_msg(io_ctx, json_mode, .Usage_Or_Config, msg, "")
		}
		msg := fmt.aprintf("unexpected argument '%s' for 'report list'", arg, allocator = allocator)
		defer delete(msg, allocator)
		return _report_fail_msg(io_ctx, json_mode, .Usage_Or_Config, msg, "")
	}

	cwd := io_ctx.cwd if len(io_ctx.cwd) > 0 else "."
	resolved_cfg, cfg_owned, cfg_ok := _resolve_path_from_dir(cwd, explicit_cfg, allocator)
	if !cfg_ok {
		return _report_fail_msg(io_ctx, json_mode, .IO_Error, "failed to resolve --config path", "")
	}
	defer if cfg_owned {
		delete(resolved_cfg, allocator)
	}

	project_root, cache_dir, reports_dir, dir_err := report.resolve_project_reports_dir(cwd, resolved_cfg, allocator)
	if !report.report_err_ok(dir_err) {
		defer report.report_error_destroy(&dir_err)
		return _report_fail_err(io_ctx, json_mode, &dir_err)
	}
	defer {
		delete(project_root, allocator)
		delete(cache_dir, allocator)
		delete(reports_dir, allocator)
	}

	docs, list_err := report.list_local_reports(reports_dir, filter, allocator)
	if !report.report_err_ok(list_err) {
		defer report.report_error_destroy(&list_err)
		return _report_fail_err(io_ctx, json_mode, &list_err)
	}
	defer report.report_docs_destroy(docs, allocator)

	shown := len(docs)
	if limit > 0 && shown > limit {
		shown = limit
	}

	if json_mode {
		for i in 0 ..< shown {
			d := &docs[i]
			_ = _write_str(io_ctx.stdout, `{"type":"report","file_path":`)
			_ = _write_json_string(io_ctx.stdout, d.file_path)
			_ = _write_str(io_ctx.stdout, `,"report":`)
			if _write_report_meta_json(io_ctx.stdout, &d.meta) != .None {
				return .IO_Error
			}
			if _write_str(io_ctx.stdout, "}\n") != .None {
				return .IO_Error
			}
		}
		_ = _write_str(io_ctx.stdout, `{"type":"report_list_summary","ok":true,"status":`)
		_ = _write_json_string(io_ctx.stdout, report.status_filter_name(filter))
		cnt_buf: [24]u8 = ---
		_ = _write_str(io_ctx.stdout, `,"count":`)
		_ = _write_str(io_ctx.stdout, strconv.write_int(cnt_buf[:], i64(shown), 10))
		if _write_str(io_ctx.stdout, "}\n") != .None {
			return .IO_Error
		}
		return .Ok
	}

	if shown == 0 {
		line := fmt.aprintf("ok: 0 local reports (status=%s)\n", report.status_filter_name(filter), allocator = allocator)
		defer delete(line, allocator)
		return .IO_Error if _write_str(io_ctx.stdout, line) != .None else .Ok
	}

	for i in 0 ..< shown {
		d := &docs[i]
		rid := fmt.aprintf("#%s", d.meta.remote_id, allocator = allocator) if len(d.meta.remote_id) > 0 else _report_clone_str("-", allocator)
		defer delete(rid, allocator)
		line := fmt.aprintf(
			"%s\t%s\t%s\t%s\t%s\n",
			d.meta.local_id,
			rid,
			report.report_status_name(d.meta.status),
			d.meta.title,
			os.base(d.file_path),
			allocator = allocator,
		)
		defer delete(line, allocator)
		if _write_str(io_ctx.stdout, line) != .None {
			return .IO_Error
		}
	}
	return .Ok
}

// =============================================================================
// 4. `mimir report push`
// =============================================================================

@(private = "file", require_results)
_cmd_report_push :: proc(
	args: []string,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	json_mode := _report_args_has_json(args)
	target := ""
	explicit_cfg := ""
	dry_run := false
	allow_secrets := false

	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "-h" || arg == "--help" {
			return .IO_Error if _write_str(io_ctx.stdout, _REPORT_SUBCMD_HELP[.Push]) != .None else .Ok
		}
		if arg == "--json" {
			json_mode = true
			continue
		}
		if arg == "--dry-run" {
			dry_run = true
			continue
		}
		if arg == "--allow-secrets" {
			allow_secrets = true
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--config"); matched {
			if !ok {
				return _report_fail_msg(io_ctx, json_mode, .Usage_Or_Config, "'--config' requires a file path", "")
			}
			explicit_cfg = val
			continue
		}
		if len(arg) > 0 && arg[0] == '-' {
			msg := fmt.aprintf("unknown flag '%s' for 'report push'", arg, allocator = allocator)
			defer delete(msg, allocator)
			return _report_fail_msg(io_ctx, json_mode, .Usage_Or_Config, msg, "")
		}
		if len(target) > 0 {
			return _report_fail_msg(io_ctx, json_mode, .Usage_Or_Config, "'report push' accepts at most one [id_or_file] argument", "")
		}
		target = arg
	}

	cwd := io_ctx.cwd if len(io_ctx.cwd) > 0 else "."
	resolved_cfg, cfg_owned, cfg_ok := _resolve_path_from_dir(cwd, explicit_cfg, allocator)
	if !cfg_ok {
		return _report_fail_msg(io_ctx, json_mode, .IO_Error, "failed to resolve --config path", "")
	}
	defer if cfg_owned {
		delete(resolved_cfg, allocator)
	}

	project_root, cache_dir, reports_dir, dir_err := report.resolve_project_reports_dir(cwd, resolved_cfg, allocator)
	if !report.report_err_ok(dir_err) {
		defer report.report_error_destroy(&dir_err)
		return _report_fail_err(io_ctx, json_mode, &dir_err)
	}
	defer {
		delete(project_root, allocator)
		delete(cache_dir, allocator)
		delete(reports_dir, allocator)
	}

	docs: [dynamic]report.Report_Doc
	docs.allocator = allocator
	defer {
		for i in 0 ..< len(docs) {
			report.report_doc_destroy(&docs[i])
		}
		delete(docs)
	}

	if len(target) > 0 {
		found_doc, ferr := _find_local_report_flexible(reports_dir, target, allocator)
		if !report.report_err_ok(ferr) {
			defer report.report_error_destroy(&ferr)
			return _report_fail_err(io_ctx, json_mode, &ferr)
		}
		if _, aerr := append(&docs, found_doc); aerr != .None {
			report.report_doc_destroy(&found_doc)
			return _report_fail_msg(io_ctx, json_mode, .IO_Error, "out of memory", "")
		}
	} else {
		drafts, lerr := report.list_local_reports(reports_dir, .Draft, allocator)
		if !report.report_err_ok(lerr) {
			defer report.report_error_destroy(&lerr)
			return _report_fail_err(io_ctx, json_mode, &lerr)
		}
		for i in 0 ..< len(drafts) {
			if _, aerr := append(&docs, drafts[i]); aerr != .None {
				for j in i ..< len(drafts) {
					report.report_doc_destroy(&drafts[j])
				}
				delete(drafts, allocator)
				return _report_fail_msg(io_ctx, json_mode, .IO_Error, "out of memory", "")
			}
		}
		if len(drafts) > 0 {
			delete(drafts, allocator)
		}
	}

	if len(docs) == 0 {
		if json_mode {
			_ = _write_str(io_ctx.stdout, `{"type":"report_push_summary","ok":true,"pushed":0,"skipped":0,"dry_run":`)
			_ = _write_str(io_ctx.stdout, "true" if dry_run else "false")
			return .IO_Error if _write_str(io_ctx.stdout, "}\n") != .None else .Ok
		}
		return .IO_Error if _write_str(io_ctx.stdout, "ok: 0 draft reports to push\n") != .None else .Ok
	}

	// Secret-scan all unpushed targets first so any leak fails before uploading anything.
	if !allow_secrets {
		for i in 0 ..< len(docs) {
			d := &docs[i]
			if len(d.meta.remote_id) > 0 {
				continue
			}
			if kind, found := _scan_doc_secrets(d); found {
				msg := fmt.aprintf(
					"potential secret detected in report '%s' (%s); refusing to push",
					d.meta.local_id,
					kind,
					allocator = allocator,
				)
				defer delete(msg, allocator)
				return _report_fail_msg(
					io_ctx,
					json_mode,
					.Secret_Detected,
					msg,
					"redact the secret or re-run with --allow-secrets if it is a false positive",
				)
			}
		}
	}

	ucfg, uerr := report.load_user_config(allocator)
	if !report.report_err_ok(uerr) {
		defer report.report_error_destroy(&uerr)
		return _report_fail_err(io_ctx, json_mode, &uerr)
	}
	defer report.user_config_destroy(&ucfg)

	if verr := report.validate_user_config(&ucfg, allocator); !report.report_err_ok(verr) {
		defer report.report_error_destroy(&verr)
		return _report_fail_err(io_ctx, json_mode, &verr)
	}

	fallback_warn := _report_missing_config_warning(&ucfg, allocator)
	defer _report_delete_str(fallback_warn, allocator)
	if len(fallback_warn) > 0 {
		_ = _write_str(io_ctx.stderr, fallback_warn)
		_ = _write_str(io_ctx.stderr, "\n")
	}

	pushed_count := 0
	skipped_count := 0

	for i in 0 ..< len(docs) {
		d := &docs[i]
		if len(d.meta.remote_id) > 0 {
			skipped_count += 1
			if json_mode {
				_ = _write_str(io_ctx.stdout, `{"type":"report_push_item","local_id":`)
				_ = _write_json_string(io_ctx.stdout, d.meta.local_id)
				_ = _write_str(io_ctx.stdout, `,"remote_id":`)
				_ = _write_json_string(io_ctx.stdout, d.meta.remote_id)
				_ = _write_str(io_ctx.stdout, `,"url":"","deduplicated":true,"already_pushed":true,"dry_run":`)
				_ = _write_str(io_ctx.stdout, "true" if dry_run else "false")
				_ = _write_str(io_ctx.stdout, `,"file_path":`)
				_ = _write_json_string(io_ctx.stdout, d.file_path)
				if _write_str(io_ctx.stdout, "}\n") != .None {
					return .IO_Error
				}
			} else {
				line := fmt.aprintf("ok: report %s already pushed -> #%s (skipped)\n", d.meta.local_id, d.meta.remote_id, allocator = allocator)
				defer delete(line, allocator)
				if _write_str(io_ctx.stdout, line) != .None {
					return .IO_Error
				}
			}
			continue
		}

		if dry_run {
			pushed_count += 1
			if json_mode {
				_ = _write_str(io_ctx.stdout, `{"type":"report_push_item","local_id":`)
				_ = _write_json_string(io_ctx.stdout, d.meta.local_id)
				_ = _write_str(io_ctx.stdout, `,"remote_id":"","url":"","deduplicated":false,"already_pushed":false,"dry_run":true,"backend":`)
				_ = _write_json_string(io_ctx.stdout, report.backend_kind_name(ucfg.backend))
				_ = _write_str(io_ctx.stdout, `,"file_path":`)
				_ = _write_json_string(io_ctx.stdout, d.file_path)
				if _write_str(io_ctx.stdout, "}\n") != .None {
					return .IO_Error
				}
			} else {
				line := fmt.aprintf(
					"dry-run: would push report %s (%s) via %s backend\n",
					d.meta.local_id,
					d.meta.title,
					report.backend_kind_name(ucfg.backend),
					allocator = allocator,
				)
				defer delete(line, allocator)
				if _write_str(io_ctx.stdout, line) != .None {
					return .IO_Error
				}
			}
			continue
		}

		pres, perr := report.backend_push(&ucfg, d, allocator)
		if !report.report_err_ok(perr) {
			defer report.report_error_destroy(&perr)
			return _report_fail_err(io_ctx, json_mode, &perr)
		}
		defer report.push_result_destroy(&pres)

		now_str := report.format_utc_rfc3339(time.now(), allocator)
		defer delete(now_str, allocator)

		_report_replace_str(&d.meta.remote_id, pres.remote_id, allocator)
		d.meta.backend = ucfg.backend
		if d.meta.status == .Draft {
			d.meta.status = .Open
		}
		_report_replace_str(&d.meta.updated_at, now_str, allocator)

		new_path, werr := report.write_local_report(project_root, reports_dir, d, allocator)
		if !report.report_err_ok(werr) {
			defer report.report_error_destroy(&werr)
			return _report_fail_err(io_ctx, json_mode, &werr)
		}
		_report_delete_str(d.file_path, allocator)
		d.file_path = new_path

		pushed_count += 1
		if json_mode {
			_ = _write_str(io_ctx.stdout, `{"type":"report_push_item","local_id":`)
			_ = _write_json_string(io_ctx.stdout, d.meta.local_id)
			_ = _write_str(io_ctx.stdout, `,"remote_id":`)
			_ = _write_json_string(io_ctx.stdout, d.meta.remote_id)
			_ = _write_str(io_ctx.stdout, `,"url":`)
			_ = _write_json_string(io_ctx.stdout, pres.url)
			_ = _write_str(io_ctx.stdout, `,"deduplicated":`)
			_ = _write_str(io_ctx.stdout, "true" if pres.deduplicated else "false")
			_ = _write_str(io_ctx.stdout, `,"already_pushed":false,"dry_run":false,"file_path":`)
			_ = _write_json_string(io_ctx.stdout, d.file_path)
			if _write_str(io_ctx.stdout, "}\n") != .None {
				return .IO_Error
			}
		} else {
			line := fmt.aprintf(
				"ok: pushed report %s -> #%s (%s)\n",
				d.meta.local_id,
				d.meta.remote_id,
				pres.url,
				allocator = allocator,
			)
			defer delete(line, allocator)
			if _write_str(io_ctx.stdout, line) != .None {
				return .IO_Error
			}
		}
	}

	if json_mode {
		p_buf: [24]u8 = ---
		s_buf: [24]u8 = ---
		_ = _write_str(io_ctx.stdout, `{"type":"report_push_summary","ok":true,"pushed":`)
		_ = _write_str(io_ctx.stdout, strconv.write_int(p_buf[:], i64(pushed_count), 10))
		_ = _write_str(io_ctx.stdout, `,"skipped":`)
		_ = _write_str(io_ctx.stdout, strconv.write_int(s_buf[:], i64(skipped_count), 10))
		_ = _write_str(io_ctx.stdout, `,"dry_run":`)
		_ = _write_str(io_ctx.stdout, "true" if dry_run else "false")
		if len(fallback_warn) > 0 {
			_ = _write_str(io_ctx.stdout, `,"config_exists":false,"warning":`)
			_ = _write_json_string(io_ctx.stdout, fallback_warn)
		}
		if _write_str(io_ctx.stdout, "}\n") != .None {
			return .IO_Error
		}
	}
	return .Ok
}

// =============================================================================
// 5. `mimir report sync`
// =============================================================================

@(private = "file", require_results)
_cmd_report_sync :: proc(
	args: []string,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	json_mode := _report_args_has_json(args)
	explicit_cfg := ""

	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "-h" || arg == "--help" {
			return .IO_Error if _write_str(io_ctx.stdout, _REPORT_SUBCMD_HELP[.Sync]) != .None else .Ok
		}
		if arg == "--json" {
			json_mode = true
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--config"); matched {
			if !ok {
				return _report_fail_msg(io_ctx, json_mode, .Usage_Or_Config, "'--config' requires a file path", "")
			}
			explicit_cfg = val
			continue
		}
		if len(arg) > 0 && arg[0] == '-' {
			msg := fmt.aprintf("unknown flag '%s' for 'report sync'", arg, allocator = allocator)
			defer delete(msg, allocator)
			return _report_fail_msg(io_ctx, json_mode, .Usage_Or_Config, msg, "")
		}
		msg := fmt.aprintf("unexpected argument '%s' for 'report sync'", arg, allocator = allocator)
		defer delete(msg, allocator)
		return _report_fail_msg(io_ctx, json_mode, .Usage_Or_Config, msg, "")
	}

	cwd := io_ctx.cwd if len(io_ctx.cwd) > 0 else "."
	resolved_cfg, cfg_owned, cfg_ok := _resolve_path_from_dir(cwd, explicit_cfg, allocator)
	if !cfg_ok {
		return _report_fail_msg(io_ctx, json_mode, .IO_Error, "failed to resolve --config path", "")
	}
	defer if cfg_owned {
		delete(resolved_cfg, allocator)
	}

	project_root, cache_dir, reports_dir, dir_err := report.resolve_project_reports_dir(cwd, resolved_cfg, allocator)
	if !report.report_err_ok(dir_err) {
		defer report.report_error_destroy(&dir_err)
		return _report_fail_err(io_ctx, json_mode, &dir_err)
	}
	defer {
		delete(project_root, allocator)
		delete(cache_dir, allocator)
		delete(reports_dir, allocator)
	}

	docs, lerr := report.list_local_reports(reports_dir, .All, allocator)
	if !report.report_err_ok(lerr) {
		defer report.report_error_destroy(&lerr)
		return _report_fail_err(io_ctx, json_mode, &lerr)
	}
	defer report.report_docs_destroy(docs, allocator)

	tracked_count := 0
	for i in 0 ..< len(docs) {
		if len(docs[i].meta.remote_id) > 0 {
			tracked_count += 1
		}
	}

	if tracked_count == 0 {
		if json_mode {
			return .IO_Error if _write_str(io_ctx.stdout, `{"type":"report_sync_summary","ok":true,"synced":0,"updated":0}` + "\n") != .None else .Ok
		}
		return .IO_Error if _write_str(io_ctx.stdout, "ok: 0 tracked reports to sync\n") != .None else .Ok
	}

	ucfg, uerr := report.load_user_config(allocator)
	if !report.report_err_ok(uerr) {
		defer report.report_error_destroy(&uerr)
		return _report_fail_err(io_ctx, json_mode, &uerr)
	}
	defer report.user_config_destroy(&ucfg)

	if verr := report.validate_user_config(&ucfg, allocator); !report.report_err_ok(verr) {
		defer report.report_error_destroy(&verr)
		return _report_fail_err(io_ctx, json_mode, &verr)
	}

	build := report.current_build_info()
	env := report.collect_env(project_root, allocator)
	defer report.env_info_destroy(&env)

	synced := 0
	updated := 0

	for i in 0 ..< len(docs) {
		d := &docs[i]
		if len(d.meta.remote_id) == 0 {
			continue
		}

		remote, gerr := report.backend_get(&ucfg, d.meta.remote_id, allocator)
		if !report.report_err_ok(gerr) {
			defer report.report_error_destroy(&gerr)
			return _report_fail_err(io_ctx, json_mode, &gerr)
		}
		defer report.remote_issue_destroy(&remote)

		changed := false
		if d.meta.status != remote.meta.status {
			d.meta.status = remote.meta.status
			changed = true
		}
		if len(remote.meta.updated_at) > 0 && d.meta.updated_at != remote.meta.updated_at {
			_report_replace_str(&d.meta.updated_at, remote.meta.updated_at, allocator)
			changed = true
		}
		if d.meta.fixed_in_commit != remote.meta.fixed_in_commit {
			_report_replace_str(&d.meta.fixed_in_commit, remote.meta.fixed_in_commit, allocator)
			changed = true
		}
		if d.meta.fixed_commit_time != remote.meta.fixed_commit_time {
			_report_replace_str(&d.meta.fixed_commit_time, remote.meta.fixed_commit_time, allocator)
			changed = true
		}
		if d.meta.fixed_at != remote.meta.fixed_at {
			_report_replace_str(&d.meta.fixed_at, remote.meta.fixed_at, allocator)
			changed = true
		}
		if d.meta.fix_note != remote.meta.fix_note {
			_report_replace_str(&d.meta.fix_note, remote.meta.fix_note, allocator)
			changed = true
		}

		if changed {
			new_path, werr := report.write_local_report(project_root, reports_dir, d, allocator)
			if !report.report_err_ok(werr) {
				defer report.report_error_destroy(&werr)
				return _report_fail_err(io_ctx, json_mode, &werr)
			}
			_report_delete_str(d.file_path, allocator)
			d.file_path = new_path
			updated += 1
		}

		freshness := report.check_binary_freshness(&d.meta, build, env.mimir_bin_sha256)
		guidance := _freshness_guidance(freshness)
		synced += 1

		if json_mode {
			_ = _write_str(io_ctx.stdout, `{"type":"report_sync_item","local_id":`)
			_ = _write_json_string(io_ctx.stdout, d.meta.local_id)
			_ = _write_str(io_ctx.stdout, `,"remote_id":`)
			_ = _write_json_string(io_ctx.stdout, d.meta.remote_id)
			_ = _write_str(io_ctx.stdout, `,"status":`)
			_ = _write_json_string(io_ctx.stdout, report.report_status_name(d.meta.status))
			_ = _write_str(io_ctx.stdout, `,"changed":`)
			_ = _write_str(io_ctx.stdout, "true" if changed else "false")
			_ = _write_str(io_ctx.stdout, `,"freshness":`)
			_ = _write_json_string(io_ctx.stdout, report.binary_fix_status_name(freshness))
			_ = _write_str(io_ctx.stdout, `,"guidance":`)
			_ = _write_json_string(io_ctx.stdout, guidance)
			_ = _write_str(io_ctx.stdout, `,"fixed_in_commit":`)
			_ = _write_json_string(io_ctx.stdout, d.meta.fixed_in_commit)
			_ = _write_str(io_ctx.stdout, `,"fixed_commit_time":`)
			_ = _write_json_string(io_ctx.stdout, d.meta.fixed_commit_time)
			_ = _write_str(io_ctx.stdout, `,"fix_note":`)
			_ = _write_json_string(io_ctx.stdout, d.meta.fix_note)
			_ = _write_str(io_ctx.stdout, `,"file_path":`)
			_ = _write_json_string(io_ctx.stdout, d.file_path)
			if _write_str(io_ctx.stdout, "}\n") != .None {
				return .IO_Error
			}
		} else {
			if d.meta.status == .Fixed {
				line := fmt.aprintf(
					"%s (#%s)\tstatus=fixed\tfreshness=%s\t%s\tcommit=%s\tnote=%s\n",
					d.meta.local_id,
					d.meta.remote_id,
					report.binary_fix_status_name(freshness),
					guidance,
					d.meta.fixed_in_commit if len(d.meta.fixed_in_commit) > 0 else "-",
					d.meta.fix_note if len(d.meta.fix_note) > 0 else "-",
					allocator = allocator,
				)
				defer delete(line, allocator)
				if _write_str(io_ctx.stdout, line) != .None {
					return .IO_Error
				}
			} else {
				line := fmt.aprintf(
					"%s (#%s)\tstatus=%s\n",
					d.meta.local_id,
					d.meta.remote_id,
					report.report_status_name(d.meta.status),
					allocator = allocator,
				)
				defer delete(line, allocator)
				if _write_str(io_ctx.stdout, line) != .None {
					return .IO_Error
				}
			}
		}
	}

	if json_mode {
		s_buf: [24]u8 = ---
		u_buf: [24]u8 = ---
		_ = _write_str(io_ctx.stdout, `{"type":"report_sync_summary","ok":true,"synced":`)
		_ = _write_str(io_ctx.stdout, strconv.write_int(s_buf[:], i64(synced), 10))
		_ = _write_str(io_ctx.stdout, `,"updated":`)
		_ = _write_str(io_ctx.stdout, strconv.write_int(u_buf[:], i64(updated), 10))
		if _write_str(io_ctx.stdout, "}\n") != .None {
			return .IO_Error
		}
	}
	return .Ok
}

// =============================================================================
// 6. `mimir report inbox` (Works Without `mimir.toml`)
// =============================================================================

@(private = "file", require_results)
_cmd_report_inbox :: proc(
	args: []string,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	json_mode := _report_args_has_json(args)
	filter := report.Status_Filter.Actionable
	project_filter := ""
	limit := 50

	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "-h" || arg == "--help" {
			return .IO_Error if _write_str(io_ctx.stdout, _REPORT_SUBCMD_HELP[.Inbox]) != .None else .Ok
		}
		if arg == "--json" {
			json_mode = true
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--status"); matched {
			if !ok {
				return _report_fail_msg(io_ctx, json_mode, .Usage_Or_Config, "'--status' requires a filter value", "")
			}
			f, fok := report.parse_status_filter(val)
			if !fok || f == .Draft {
				return _report_fail_msg(
					io_ctx,
					json_mode,
					.Usage_Or_Config,
					"invalid '--status' value for inbox",
					"expected actionable|open|fixed|reopened|verified|all",
				)
			}
			filter = f
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--project"); matched {
			if !ok {
				return _report_fail_msg(io_ctx, json_mode, .Usage_Or_Config, "'--project' requires a project name", "")
			}
			project_filter = val
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--limit"); matched {
			if !ok {
				return _report_fail_msg(io_ctx, json_mode, .Usage_Or_Config, "'--limit' requires an integer", "")
			}
			n, nok := strconv.parse_int(val, 10)
			if !nok {
				return _report_fail_msg(io_ctx, json_mode, .Usage_Or_Config, "invalid '--limit' value", "expected an integer (clamped 1..500)")
			}
			if n < 1 {
				n = 1
			} else if n > 500 {
				n = 500
			}
			limit = n
			continue
		}
		if len(arg) > 0 && arg[0] == '-' {
			msg := fmt.aprintf("unknown flag '%s' for 'report inbox'", arg, allocator = allocator)
			defer delete(msg, allocator)
			return _report_fail_msg(io_ctx, json_mode, .Usage_Or_Config, msg, "")
		}
		msg := fmt.aprintf("unexpected argument '%s' for 'report inbox'", arg, allocator = allocator)
		defer delete(msg, allocator)
		return _report_fail_msg(io_ctx, json_mode, .Usage_Or_Config, msg, "")
	}

	ucfg, uerr := report.load_user_config(allocator)
	if !report.report_err_ok(uerr) {
		defer report.report_error_destroy(&uerr)
		return _report_fail_err(io_ctx, json_mode, &uerr)
	}
	defer report.user_config_destroy(&ucfg)

	if verr := report.validate_user_config(&ucfg, allocator); !report.report_err_ok(verr) {
		defer report.report_error_destroy(&verr)
		return _report_fail_err(io_ctx, json_mode, &verr)
	}

	fetch_limit := min(limit + 1, 500)
	issues, lerr := report.backend_list(&ucfg, filter, allocator, nil, fetch_limit)
	if !report.report_err_ok(lerr) {
		defer report.report_error_destroy(&lerr)
		return _report_fail_err(io_ctx, json_mode, &lerr)
	}
	defer report.remote_issues_destroy(issues, allocator)

	matched_indices, mk_err := make([dynamic]int, 0, len(issues), allocator)
	if mk_err != .None {
		return _report_fail_msg(io_ctx, json_mode, .IO_Error, "out of memory filtering inbox", "")
	}
	defer delete(matched_indices)

	for i in 0 ..< len(issues) {
		if len(project_filter) > 0 && issues[i].meta.project != project_filter {
			continue
		}
		_, _ = append(&matched_indices, i)
	}

	shown := len(matched_indices)
	if shown > limit {
		shown = limit
	}
	truncated := len(matched_indices) > limit || (limit == 500 && len(issues) >= 500)

	if json_mode {
		for k in 0 ..< shown {
			iss := &issues[matched_indices[k]]
			_ = _write_str(io_ctx.stdout, `{"type":"report_inbox_item","remote_id":`)
			_ = _write_json_string(io_ctx.stdout, iss.remote_id)
			_ = _write_str(io_ctx.stdout, `,"state":`)
			_ = _write_json_string(io_ctx.stdout, iss.state)
			_ = _write_str(io_ctx.stdout, `,"url":`)
			_ = _write_json_string(io_ctx.stdout, iss.url)
			_ = _write_str(io_ctx.stdout, `,"report":`)
			if _write_report_meta_json(io_ctx.stdout, &iss.meta) != .None {
				return .IO_Error
			}
			if _write_str(io_ctx.stdout, "}\n") != .None {
				return .IO_Error
			}
		}
		c_buf: [24]u8 = ---
		l_buf: [24]u8 = ---
		_ = _write_str(io_ctx.stdout, `{"type":"report_inbox_summary","ok":true,"status":`)
		_ = _write_json_string(io_ctx.stdout, report.status_filter_name(filter))
		_ = _write_str(io_ctx.stdout, `,"count":`)
		_ = _write_str(io_ctx.stdout, strconv.write_int(c_buf[:], i64(shown), 10))
		_ = _write_str(io_ctx.stdout, `,"limit":`)
		_ = _write_str(io_ctx.stdout, strconv.write_int(l_buf[:], i64(limit), 10))
		_ = _write_str(io_ctx.stdout, `,"truncated":`)
		_ = _write_str(io_ctx.stdout, "true" if truncated else "false")
		if _write_str(io_ctx.stdout, "}\n") != .None {
			return .IO_Error
		}
		return .Ok
	}

	if shown == 0 {
		line := fmt.aprintf("ok: 0 inbox reports (status=%s)\n", report.status_filter_name(filter), allocator = allocator)
		defer delete(line, allocator)
		return .IO_Error if _write_str(io_ctx.stdout, line) != .None else .Ok
	}

	for k in 0 ..< shown {
		iss := &issues[matched_indices[k]]
		proj := iss.meta.project if len(iss.meta.project) > 0 else "-"
		line := fmt.aprintf(
			"#%s\t%s\t%s\t%s\t%s\n",
			iss.remote_id,
			report.report_status_name(iss.meta.status),
			proj,
			iss.meta.title,
			iss.url,
			allocator = allocator,
		)
		defer delete(line, allocator)
		if _write_str(io_ctx.stdout, line) != .None {
			return .IO_Error
		}
	}

	if truncated {
		warn := fmt.aprintf("warning: inbox output reached limit=%d; pass a higher --limit to view more\n", limit, allocator = allocator)
		defer delete(warn, allocator)
		_ = _write_str(io_ctx.stderr, warn)
	}
	return .Ok
}

// =============================================================================
// 7. `mimir report show <id>` (Strictly Read-Only)
// =============================================================================

@(private = "file", require_results)
_cmd_report_show :: proc(
	args: []string,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	json_mode := _report_args_has_json(args)
	target := ""
	explicit_cfg := ""

	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "-h" || arg == "--help" {
			return .IO_Error if _write_str(io_ctx.stdout, _REPORT_SUBCMD_HELP[.Show]) != .None else .Ok
		}
		if arg == "--json" {
			json_mode = true
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--config"); matched {
			if !ok {
				return _report_fail_msg(io_ctx, json_mode, .Usage_Or_Config, "'--config' requires a file path", "")
			}
			explicit_cfg = val
			continue
		}
		if len(arg) > 0 && arg[0] == '-' {
			msg := fmt.aprintf("unknown flag '%s' for 'report show'", arg, allocator = allocator)
			defer delete(msg, allocator)
			return _report_fail_msg(io_ctx, json_mode, .Usage_Or_Config, msg, "")
		}
		if len(target) > 0 {
			return _report_fail_msg(io_ctx, json_mode, .Usage_Or_Config, "'report show' expects exactly one <id>", "")
		}
		target = arg
	}

	if len(target) == 0 {
		return _report_fail_msg(io_ctx, json_mode, .Usage_Or_Config, "'report show' requires <id>", "run 'mimir report show --help'")
	}

	// Leading #<N> queries remote backend directly.
	if len(target) > 1 && target[0] == '#' {
		remote_id := target[1:]
		return _show_remote_report(remote_id, io_ctx, json_mode, allocator)
	}

	// Try local lookup first (strictly read-only).
	cwd := io_ctx.cwd if len(io_ctx.cwd) > 0 else "."
	resolved_cfg, cfg_owned, cfg_ok := _resolve_path_from_dir(cwd, explicit_cfg, allocator)
	if !cfg_ok {
		return _report_fail_msg(io_ctx, json_mode, .IO_Error, "failed to resolve --config path", "")
	}
	defer if cfg_owned {
		delete(resolved_cfg, allocator)
	}

	project_root, cache_dir, reports_dir, dir_err := report.resolve_project_reports_dir(cwd, resolved_cfg, allocator)
	if report.report_err_ok(dir_err) {
		defer {
			delete(project_root, allocator)
			delete(cache_dir, allocator)
			delete(reports_dir, allocator)
		}
		local_doc, ferr := _find_local_report_flexible(reports_dir, target, allocator)
		if report.report_err_ok(ferr) {
			defer report.report_doc_destroy(&local_doc)
			return _emit_show_doc(&local_doc.meta, local_doc.body, "local", local_doc.file_path, "", io_ctx, json_mode, allocator)
		}
		ferr_kind := ferr.kind
		if ferr_kind != .Not_Found {
			defer report.report_error_destroy(&ferr)
			return _report_fail_err(io_ctx, json_mode, &ferr)
		}
		report.report_error_destroy(&ferr)
	} else {
		if len(explicit_cfg) > 0 {
			defer report.report_error_destroy(&dir_err)
			return _report_fail_err(io_ctx, json_mode, &dir_err)
		}
		report.report_error_destroy(&dir_err)
	}

	// Fall back to remote lookup if target is a valid remote issue ID.
	if _, valid_id := report.validate_issue_id(target); valid_id {
		return _show_remote_report(target, io_ctx, json_mode, allocator)
	}

	msg := fmt.aprintf("report '%s' not found", target, allocator = allocator)
	defer delete(msg, allocator)
	return _report_fail_msg(io_ctx, json_mode, .Not_Found, msg, "")
}

// =============================================================================
// 8. `mimir report resolve <id>`
// =============================================================================

@(private = "file", require_results)
_cmd_report_resolve :: proc(
	args: []string,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	json_mode := _report_args_has_json(args)
	target := ""
	commit_sha := ""
	commit_time := ""
	note := ""
	explicit_cfg := ""

	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "-h" || arg == "--help" {
			return .IO_Error if _write_str(io_ctx.stdout, _REPORT_SUBCMD_HELP[.Resolve]) != .None else .Ok
		}
		if arg == "--json" {
			json_mode = true
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--commit"); matched {
			if !ok {
				return _report_fail_msg(io_ctx, json_mode, .Usage_Or_Config, "'--commit' requires a git commit SHA", "")
			}
			commit_sha = val
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--commit-time"); matched {
			if !ok {
				return _report_fail_msg(io_ctx, json_mode, .Usage_Or_Config, "'--commit-time' requires an RFC3339 UTC timestamp", "")
			}
			commit_time = val
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--note"); matched {
			if !ok {
				return _report_fail_msg(io_ctx, json_mode, .Usage_Or_Config, "'--note' requires a non-empty explanation", "")
			}
			note = val
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--config"); matched {
			if !ok {
				return _report_fail_msg(io_ctx, json_mode, .Usage_Or_Config, "'--config' requires a file path", "")
			}
			explicit_cfg = val
			continue
		}
		if len(arg) > 0 && arg[0] == '-' {
			msg := fmt.aprintf("unknown flag '%s' for 'report resolve'", arg, allocator = allocator)
			defer delete(msg, allocator)
			return _report_fail_msg(io_ctx, json_mode, .Usage_Or_Config, msg, "")
		}
		if len(target) > 0 {
			return _report_fail_msg(io_ctx, json_mode, .Usage_Or_Config, "'report resolve' expects exactly one <id>", "")
		}
		target = arg
	}

	if len(target) == 0 {
		return _report_fail_msg(io_ctx, json_mode, .Usage_Or_Config, "'report resolve' requires <id>", "")
	}
	if len(strings.trim_space(note)) == 0 {
		return _report_fail_msg(io_ctx, json_mode, .Usage_Or_Config, "'report resolve' requires --note <text>", "")
	}

	cwd := io_ctx.cwd if len(io_ctx.cwd) > 0 else "."

	// Resolve or validate commit SHA and commit time.
	owned_commit := ""
	defer _report_delete_str(owned_commit, allocator)
	owned_commit_time := ""
	defer _report_delete_str(owned_commit_time, allocator)

	eff_commit := commit_sha
	eff_commit_time := commit_time

	if len(eff_commit) == 0 {
		detected_sha, sha_ok := _detect_git_head_sha(cwd, allocator)
		if !sha_ok || !report.validate_commit_sha(detected_sha) {
			_report_delete_str(detected_sha, allocator)
			return _report_fail_msg(
				io_ctx,
				json_mode,
				.Usage_Or_Config,
				"could not auto-detect git HEAD commit SHA",
				"pass --commit <sha> explicitly",
			)
		}
		owned_commit = detected_sha
		eff_commit = owned_commit

		if len(eff_commit_time) == 0 {
			if detected_ct, ct_ok := _detect_git_commit_time_utc(cwd, "HEAD", allocator); ct_ok {
				owned_commit_time = detected_ct
				eff_commit_time = owned_commit_time
			}
		}
	} else {
		if !report.validate_commit_sha(eff_commit) {
			return _report_fail_msg(
				io_ctx,
				json_mode,
				.Usage_Or_Config,
				"invalid --commit SHA",
				"expected 7..40 hex characters",
			)
		}
		if len(eff_commit_time) == 0 {
			if detected_ct, ct_ok := _detect_git_commit_time_utc(cwd, eff_commit, allocator); ct_ok {
				owned_commit_time = detected_ct
				eff_commit_time = owned_commit_time
			}
		}
	}

	if len(eff_commit_time) > 0 {
		if _, ct_valid := report.parse_rfc3339_utc_unix(eff_commit_time); !ct_valid {
			return _report_fail_msg(
				io_ctx,
				json_mode,
				.Usage_Or_Config,
				"invalid --commit-time timestamp",
				"expected RFC3339 UTC timestamp (e.g. 2026-12-25T12:00:00Z)",
			)
		}
	}

	ucfg, uerr := report.load_user_config(allocator)
	if !report.report_err_ok(uerr) {
		defer report.report_error_destroy(&uerr)
		return _report_fail_err(io_ctx, json_mode, &uerr)
	}
	defer report.user_config_destroy(&ucfg)

	if verr := report.validate_user_config(&ucfg, allocator); !report.report_err_ok(verr) {
		defer report.report_error_destroy(&verr)
		return _report_fail_err(io_ctx, json_mode, &verr)
	}

	// Best-effort lookup of matching local workspace report so we can also update it.
	resolved_cfg, cfg_owned, cfg_ok := _resolve_path_from_dir(cwd, explicit_cfg, allocator)
	if !cfg_ok {
		return _report_fail_msg(io_ctx, json_mode, .IO_Error, "failed to resolve --config path", "")
	}
	defer if cfg_owned {
		delete(resolved_cfg, allocator)
	}

	project_root := ""
	cache_dir := ""
	reports_dir := ""
	has_local_dirs := false
	defer if has_local_dirs {
		delete(project_root, allocator)
		delete(cache_dir, allocator)
		delete(reports_dir, allocator)
	}
	if pr, cd, rd, derr := report.resolve_project_reports_dir(cwd, resolved_cfg, allocator); report.report_err_ok(derr) {
		project_root = pr
		cache_dir = cd
		reports_dir = rd
		has_local_dirs = true
	} else {
		if len(explicit_cfg) > 0 {
			defer report.report_error_destroy(&derr)
			return _report_fail_err(io_ctx, json_mode, &derr)
		}
		report.report_error_destroy(&derr)
	}

	local_doc: report.Report_Doc
	has_local := false
	defer if has_local {
		report.report_doc_destroy(&local_doc)
	}

	if has_local_dirs {
		if found_doc, ferr := _find_local_report_flexible(reports_dir, target, allocator); report.report_err_ok(ferr) {
			local_doc = found_doc
			has_local = true
		} else {
			report.report_error_destroy(&ferr)
		}
	}

	remote_id := _extract_remote_id_for_action(target, &local_doc, has_local)
	if len(remote_id) == 0 {
		return _report_fail_msg(
			io_ctx,
			json_mode,
			.Usage_Or_Config,
			"target report has no remote ID",
			"push the report first or pass a remote issue ID like #1",
		)
	}

	fixed_at := report.format_utc_rfc3339(time.now(), allocator)
	defer delete(fixed_at, allocator)

	if rerr := report.backend_resolve(&ucfg, remote_id, eff_commit, eff_commit_time, fixed_at, note, allocator); !report.report_err_ok(rerr) {
		defer report.report_error_destroy(&rerr)
		return _report_fail_err(io_ctx, json_mode, &rerr)
	}

	local_updated := false
	if has_local {
		local_doc.meta.status = .Fixed
		_report_replace_str(&local_doc.meta.fixed_in_commit, eff_commit, allocator)
		_report_replace_str(&local_doc.meta.fixed_commit_time, eff_commit_time, allocator)
		_report_replace_str(&local_doc.meta.fixed_at, fixed_at, allocator)
		_report_replace_str(&local_doc.meta.fix_note, note, allocator)
		_report_replace_str(&local_doc.meta.updated_at, fixed_at, allocator)
		new_path, werr := report.write_local_report(project_root, reports_dir, &local_doc, allocator)
		if !report.report_err_ok(werr) {
			defer report.report_error_destroy(&werr)
			return _report_fail_err(io_ctx, json_mode, &werr)
		}
		_report_delete_str(local_doc.file_path, allocator)
		local_doc.file_path = new_path
		local_updated = true
	}

	if json_mode {
		_ = _write_str(io_ctx.stdout, `{"ok":true,"action":"resolve","remote_id":`)
		_ = _write_json_string(io_ctx.stdout, remote_id)
		_ = _write_str(io_ctx.stdout, `,"status":"fixed","commit":`)
		_ = _write_json_string(io_ctx.stdout, eff_commit)
		_ = _write_str(io_ctx.stdout, `,"commit_time":`)
		_ = _write_json_string(io_ctx.stdout, eff_commit_time)
		_ = _write_str(io_ctx.stdout, `,"fixed_at":`)
		_ = _write_json_string(io_ctx.stdout, fixed_at)
		_ = _write_str(io_ctx.stdout, `,"note":`)
		_ = _write_json_string(io_ctx.stdout, note)
		_ = _write_str(io_ctx.stdout, `,"local_updated":`)
		_ = _write_str(io_ctx.stdout, "true" if local_updated else "false")
		return .IO_Error if _write_str(io_ctx.stdout, "}\n") != .None else .Ok
	}

	line := fmt.aprintf(
		"ok: resolved #%s in %s (status=fixed, local_updated=%v)\n",
		remote_id,
		eff_commit,
		local_updated,
		allocator = allocator,
	)
	defer delete(line, allocator)
	return .IO_Error if _write_str(io_ctx.stdout, line) != .None else .Ok
}

// =============================================================================
// 9. `mimir report verify <id>`
// =============================================================================

@(private = "file", require_results)
_cmd_report_verify :: proc(
	args: []string,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	json_mode := _report_args_has_json(args)
	target := ""
	run_repro := false
	timeout_ms := report.DEFAULT_REPRO_TIMEOUT_MS
	keep_local := false
	note := ""
	explicit_cfg := ""

	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "-h" || arg == "--help" {
			return .IO_Error if _write_str(io_ctx.stdout, _REPORT_SUBCMD_HELP[.Verify]) != .None else .Ok
		}
		if arg == "--json" {
			json_mode = true
			continue
		}
		if arg == "--run-repro" {
			run_repro = true
			continue
		}
		if arg == "--keep-local" {
			keep_local = true
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--timeout-ms"); matched {
			if !ok {
				return _report_fail_msg(io_ctx, json_mode, .Usage_Or_Config, "'--timeout-ms' requires an integer", "")
			}
			n, nok := strconv.parse_int(val, 10)
			if !nok || n < report.MIN_REPRO_TIMEOUT_MS || n > report.MAX_REPRO_TIMEOUT_MS {
				return _report_fail_msg(
					io_ctx,
					json_mode,
					.Usage_Or_Config,
					"invalid '--timeout-ms' value",
					"expected integer in 1000..300000",
				)
			}
			timeout_ms = n
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--note"); matched {
			if !ok {
				return _report_fail_msg(io_ctx, json_mode, .Usage_Or_Config, "'--note' requires a non-empty value", "")
			}
			note = val
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--config"); matched {
			if !ok {
				return _report_fail_msg(io_ctx, json_mode, .Usage_Or_Config, "'--config' requires a file path", "")
			}
			explicit_cfg = val
			continue
		}
		if len(arg) > 0 && arg[0] == '-' {
			msg := fmt.aprintf("unknown flag '%s' for 'report verify'", arg, allocator = allocator)
			defer delete(msg, allocator)
			return _report_fail_msg(io_ctx, json_mode, .Usage_Or_Config, msg, "")
		}
		if len(target) > 0 {
			return _report_fail_msg(io_ctx, json_mode, .Usage_Or_Config, "'report verify' expects exactly one <id>", "")
		}
		target = arg
	}

	if len(target) == 0 {
		return _report_fail_msg(io_ctx, json_mode, .Usage_Or_Config, "'report verify' requires <id>", "")
	}

	cwd := io_ctx.cwd if len(io_ctx.cwd) > 0 else "."
	resolved_cfg, cfg_owned, cfg_ok := _resolve_path_from_dir(cwd, explicit_cfg, allocator)
	if !cfg_ok {
		return _report_fail_msg(io_ctx, json_mode, .IO_Error, "failed to resolve --config path", "")
	}
	defer if cfg_owned {
		delete(resolved_cfg, allocator)
	}

	project_root, cache_dir, reports_dir, dir_err := report.resolve_project_reports_dir(cwd, resolved_cfg, allocator)
	if !report.report_err_ok(dir_err) {
		defer report.report_error_destroy(&dir_err)
		return _report_fail_err(io_ctx, json_mode, &dir_err)
	}
	defer {
		delete(project_root, allocator)
		delete(cache_dir, allocator)
		delete(reports_dir, allocator)
	}

	local_doc: report.Report_Doc
	has_local := false
	defer if has_local {
		report.report_doc_destroy(&local_doc)
	}

	// Strictly read-only local lookup.
	if found_doc, ferr := _find_local_report_flexible(reports_dir, target, allocator); report.report_err_ok(ferr) {
		local_doc = found_doc
		has_local = true
	} else {
		report.report_error_destroy(&ferr)
	}

	repro_ran := false
	repro_exit := 0

	// P0 SECURITY: --run-repro ONLY reads from a local workspace report file!
	if run_repro {
		if !has_local {
			return _report_fail_msg(
				io_ctx,
				json_mode,
				.Usage_Or_Config,
				"'--run-repro' requires a local workspace report file; refusing to execute remote report content",
				"verify with a local report ID in <cache_dir>/reports/ or omit --run-repro",
			)
		}

		script, extract_err, extract_ok := report.extract_repro_bash_block(local_doc.body)
		if !extract_ok {
			return _report_fail_msg(
				io_ctx,
				json_mode,
				.Invalid_Format,
				extract_err,
				"ensure the local report contains exactly one ```bash or ```sh fence under ## Reproduce",
			)
		}

		sig_guard := bproc.install_pgid_cleanup_signal_handlers()
		defer bproc.restore_pgid_cleanup_signal_handlers(&sig_guard)

		repro_res, rerr := report.run_repro_script(script, project_root, timeout_ms, allocator)
		if !report.report_err_ok(rerr) {
			defer report.report_error_destroy(&rerr)
			return _report_fail_err(io_ctx, json_mode, &rerr)
		}
		defer report.repro_result_destroy(&repro_res)

		repro_ran = true
		repro_exit = repro_res.exit_code

		if repro_res.timed_out || repro_res.exit_code != 0 {
			if json_mode {
				_ = _write_repro_fail_json(io_ctx.stderr, &repro_res)
				return .Diag_Error
			}
			if repro_res.timed_out {
				msg := fmt.aprintf(
					"repro script timed out after %d ms (exit=%d); remote issue NOT closed",
					repro_res.elapsed_ms,
					repro_res.exit_code,
					allocator = allocator,
				)
				defer delete(msg, allocator)
				_write_err_line(io_ctx.stderr, "error: ", msg)
			} else {
				msg := fmt.aprintf(
					"repro script failed with exit code %d (%d ms); remote issue NOT closed",
					repro_res.exit_code,
					repro_res.elapsed_ms,
					allocator = allocator,
				)
				defer delete(msg, allocator)
				_write_err_line(io_ctx.stderr, "error: ", msg)
			}
			if len(repro_res.stderr) > 0 {
				_write_err_line(io_ctx.stderr, "repro stderr: ", strings.trim_space(repro_res.stderr))
			} else if len(repro_res.stdout) > 0 {
				_write_err_line(io_ctx.stderr, "repro stdout: ", strings.trim_space(repro_res.stdout))
			}
			return .Diag_Error
		}
	}

	remote_id := _extract_remote_id_for_action(target, &local_doc, has_local)
	if len(remote_id) == 0 {
		return _report_fail_msg(
			io_ctx,
			json_mode,
			.Usage_Or_Config,
			"target report has no remote ID",
			"push the report first or pass a remote issue ID like #1",
		)
	}

	ucfg, uerr := report.load_user_config(allocator)
	if !report.report_err_ok(uerr) {
		defer report.report_error_destroy(&uerr)
		return _report_fail_err(io_ctx, json_mode, &uerr)
	}
	defer report.user_config_destroy(&ucfg)

	if verr := report.validate_user_config(&ucfg, allocator); !report.report_err_ok(verr) {
		defer report.report_error_destroy(&verr)
		return _report_fail_err(io_ctx, json_mode, &verr)
	}

	env := report.collect_env(project_root, allocator)
	defer report.env_info_destroy(&env)

	if berr := report.backend_verify(&ucfg, remote_id, note, repro_ran, repro_exit, &env, allocator); !report.report_err_ok(berr) {
		defer report.report_error_destroy(&berr)
		return _report_fail_err(io_ctx, json_mode, &berr)
	}

	local_deleted := false
	local_kept := false

	if has_local {
		if keep_local {
			local_doc.meta.status = .Verified
			_report_replace_str(&local_doc.meta.updated_at, env.now_rfc3339, allocator)
			new_path, werr := report.write_local_report(project_root, reports_dir, &local_doc, allocator)
			if !report.report_err_ok(werr) {
				defer report.report_error_destroy(&werr)
				return _report_fail_err(io_ctx, json_mode, &werr)
			}
			_report_delete_str(local_doc.file_path, allocator)
			local_doc.file_path = new_path
			local_kept = true
		} else {
			if derr := report.delete_local_report(project_root, reports_dir, local_doc.file_path, allocator); !report.report_err_ok(derr) {
				defer report.report_error_destroy(&derr)
				return _report_fail_err(io_ctx, json_mode, &derr)
			}
			local_deleted = true
		}
	}

	if json_mode {
		e_buf: [24]u8 = ---
		_ = _write_str(io_ctx.stdout, `{"ok":true,"action":"verify","remote_id":`)
		_ = _write_json_string(io_ctx.stdout, remote_id)
		_ = _write_str(io_ctx.stdout, `,"status":"verified","repro_ran":`)
		_ = _write_str(io_ctx.stdout, "true" if repro_ran else "false")
		_ = _write_str(io_ctx.stdout, `,"repro_exit":`)
		_ = _write_str(io_ctx.stdout, strconv.write_int(e_buf[:], i64(repro_exit), 10))
		_ = _write_str(io_ctx.stdout, `,"local_deleted":`)
		_ = _write_str(io_ctx.stdout, "true" if local_deleted else "false")
		_ = _write_str(io_ctx.stdout, `,"local_kept":`)
		_ = _write_str(io_ctx.stdout, "true" if local_kept else "false")
		return .IO_Error if _write_str(io_ctx.stdout, "}\n") != .None else .Ok
	}

	line := fmt.aprintf(
		"ok: verified #%s (status=verified, repro_ran=%v, local_deleted=%v)\n",
		remote_id,
		repro_ran,
		local_deleted,
		allocator = allocator,
	)
	defer delete(line, allocator)
	return .IO_Error if _write_str(io_ctx.stdout, line) != .None else .Ok
}

// =============================================================================
// 10. `mimir report reopen <id>`
// =============================================================================

@(private = "file", require_results)
_cmd_report_reopen :: proc(
	args: []string,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	json_mode := _report_args_has_json(args)
	target := ""
	note := ""
	explicit_cfg := ""

	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "-h" || arg == "--help" {
			return .IO_Error if _write_str(io_ctx.stdout, _REPORT_SUBCMD_HELP[.Reopen]) != .None else .Ok
		}
		if arg == "--json" {
			json_mode = true
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--note"); matched {
			if !ok {
				return _report_fail_msg(io_ctx, json_mode, .Usage_Or_Config, "'--note' requires a non-empty explanation", "")
			}
			note = val
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--config"); matched {
			if !ok {
				return _report_fail_msg(io_ctx, json_mode, .Usage_Or_Config, "'--config' requires a file path", "")
			}
			explicit_cfg = val
			continue
		}
		if len(arg) > 0 && arg[0] == '-' {
			msg := fmt.aprintf("unknown flag '%s' for 'report reopen'", arg, allocator = allocator)
			defer delete(msg, allocator)
			return _report_fail_msg(io_ctx, json_mode, .Usage_Or_Config, msg, "")
		}
		if len(target) > 0 {
			return _report_fail_msg(io_ctx, json_mode, .Usage_Or_Config, "'report reopen' expects exactly one <id>", "")
		}
		target = arg
	}

	if len(target) == 0 {
		return _report_fail_msg(io_ctx, json_mode, .Usage_Or_Config, "'report reopen' requires <id>", "")
	}
	if len(strings.trim_space(note)) == 0 {
		return _report_fail_msg(io_ctx, json_mode, .Usage_Or_Config, "'report reopen' requires --note <text>", "")
	}

	cwd := io_ctx.cwd if len(io_ctx.cwd) > 0 else "."
	resolved_cfg, cfg_owned, cfg_ok := _resolve_path_from_dir(cwd, explicit_cfg, allocator)
	if !cfg_ok {
		return _report_fail_msg(io_ctx, json_mode, .IO_Error, "failed to resolve --config path", "")
	}
	defer if cfg_owned {
		delete(resolved_cfg, allocator)
	}

	project_root := ""
	cache_dir := ""
	reports_dir := ""
	has_local_dirs := false
	defer if has_local_dirs {
		delete(project_root, allocator)
		delete(cache_dir, allocator)
		delete(reports_dir, allocator)
	}
	if pr, cd, rd, derr := report.resolve_project_reports_dir(cwd, resolved_cfg, allocator); report.report_err_ok(derr) {
		project_root = pr
		cache_dir = cd
		reports_dir = rd
		has_local_dirs = true
	} else {
		if len(explicit_cfg) > 0 {
			defer report.report_error_destroy(&derr)
			return _report_fail_err(io_ctx, json_mode, &derr)
		}
		report.report_error_destroy(&derr)
	}

	local_doc: report.Report_Doc
	has_local := false
	defer if has_local {
		report.report_doc_destroy(&local_doc)
	}

	if has_local_dirs {
		if found_doc, ferr := _find_local_report_flexible(reports_dir, target, allocator); report.report_err_ok(ferr) {
			local_doc = found_doc
			has_local = true
		} else {
			report.report_error_destroy(&ferr)
		}
	}

	remote_id := _extract_remote_id_for_action(target, &local_doc, has_local)
	if len(remote_id) == 0 {
		return _report_fail_msg(
			io_ctx,
			json_mode,
			.Usage_Or_Config,
			"target report has no remote ID",
			"push the report first or pass a remote issue ID like #1",
		)
	}

	ucfg, uerr := report.load_user_config(allocator)
	if !report.report_err_ok(uerr) {
		defer report.report_error_destroy(&uerr)
		return _report_fail_err(io_ctx, json_mode, &uerr)
	}
	defer report.user_config_destroy(&ucfg)

	if verr := report.validate_user_config(&ucfg, allocator); !report.report_err_ok(verr) {
		defer report.report_error_destroy(&verr)
		return _report_fail_err(io_ctx, json_mode, &verr)
	}

	env_root := project_root if has_local_dirs else cwd
	env := report.collect_env(env_root, allocator)
	defer report.env_info_destroy(&env)

	if berr := report.backend_reopen(&ucfg, remote_id, note, &env, allocator); !report.report_err_ok(berr) {
		defer report.report_error_destroy(&berr)
		return _report_fail_err(io_ctx, json_mode, &berr)
	}

	local_updated := false
	if has_local {
		local_doc.meta.status = .Reopened
		_report_replace_str(&local_doc.meta.fixed_in_commit, "", allocator)
		_report_replace_str(&local_doc.meta.fixed_commit_time, "", allocator)
		_report_replace_str(&local_doc.meta.fixed_at, "", allocator)
		_report_replace_str(&local_doc.meta.fix_note, "", allocator)
		_report_replace_str(&local_doc.meta.updated_at, env.now_rfc3339, allocator)
		new_path, werr := report.write_local_report(project_root, reports_dir, &local_doc, allocator)
		if !report.report_err_ok(werr) {
			defer report.report_error_destroy(&werr)
			return _report_fail_err(io_ctx, json_mode, &werr)
		}
		_report_delete_str(local_doc.file_path, allocator)
		local_doc.file_path = new_path
		local_updated = true
	}

	if json_mode {
		_ = _write_str(io_ctx.stdout, `{"ok":true,"action":"reopen","remote_id":`)
		_ = _write_json_string(io_ctx.stdout, remote_id)
		_ = _write_str(io_ctx.stdout, `,"status":"reopened","note":`)
		_ = _write_json_string(io_ctx.stdout, note)
		_ = _write_str(io_ctx.stdout, `,"local_updated":`)
		_ = _write_str(io_ctx.stdout, "true" if local_updated else "false")
		return .IO_Error if _write_str(io_ctx.stdout, "}\n") != .None else .Ok
	}

	line := fmt.aprintf("ok: reopened #%s (status=reopened, local_updated=%v)\n", remote_id, local_updated, allocator = allocator)
	defer delete(line, allocator)
	return .IO_Error if _write_str(io_ctx.stdout, line) != .None else .Ok
}

// =============================================================================
// 11. `mimir report delete <id>` (Local Only)
// =============================================================================

@(private = "file", require_results)
_cmd_report_delete :: proc(
	args: []string,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	json_mode := _report_args_has_json(args)
	target := ""
	explicit_cfg := ""

	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "-h" || arg == "--help" {
			return .IO_Error if _write_str(io_ctx.stdout, _REPORT_SUBCMD_HELP[.Delete]) != .None else .Ok
		}
		if arg == "--json" {
			json_mode = true
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--config"); matched {
			if !ok {
				return _report_fail_msg(io_ctx, json_mode, .Usage_Or_Config, "'--config' requires a file path", "")
			}
			explicit_cfg = val
			continue
		}
		if len(arg) > 0 && arg[0] == '-' {
			msg := fmt.aprintf("unknown flag '%s' for 'report delete'", arg, allocator = allocator)
			defer delete(msg, allocator)
			return _report_fail_msg(io_ctx, json_mode, .Usage_Or_Config, msg, "")
		}
		if len(target) > 0 {
			return _report_fail_msg(io_ctx, json_mode, .Usage_Or_Config, "'report delete' expects exactly one <id>", "")
		}
		target = arg
	}

	if len(target) == 0 {
		return _report_fail_msg(io_ctx, json_mode, .Usage_Or_Config, "'report delete' requires <id>", "")
	}

	cwd := io_ctx.cwd if len(io_ctx.cwd) > 0 else "."
	resolved_cfg, cfg_owned, cfg_ok := _resolve_path_from_dir(cwd, explicit_cfg, allocator)
	if !cfg_ok {
		return _report_fail_msg(io_ctx, json_mode, .IO_Error, "failed to resolve --config path", "")
	}
	defer if cfg_owned {
		delete(resolved_cfg, allocator)
	}

	project_root, cache_dir, reports_dir, dir_err := report.resolve_project_reports_dir(cwd, resolved_cfg, allocator)
	if !report.report_err_ok(dir_err) {
		defer report.report_error_destroy(&dir_err)
		return _report_fail_err(io_ctx, json_mode, &dir_err)
	}
	defer {
		delete(project_root, allocator)
		delete(cache_dir, allocator)
		delete(reports_dir, allocator)
	}

	doc, ferr := _find_local_report_flexible(reports_dir, target, allocator)
	if !report.report_err_ok(ferr) {
		defer report.report_error_destroy(&ferr)
		return _report_fail_err(io_ctx, json_mode, &ferr)
	}
	defer report.report_doc_destroy(&doc)

	if derr := report.delete_local_report(project_root, reports_dir, doc.file_path, allocator); !report.report_err_ok(derr) {
		defer report.report_error_destroy(&derr)
		return _report_fail_err(io_ctx, json_mode, &derr)
	}

	if json_mode {
		_ = _write_str(io_ctx.stdout, `{"ok":true,"action":"delete","local_id":`)
		_ = _write_json_string(io_ctx.stdout, doc.meta.local_id)
		_ = _write_str(io_ctx.stdout, `,"remote_id":`)
		_ = _write_json_string(io_ctx.stdout, doc.meta.remote_id)
		_ = _write_str(io_ctx.stdout, `,"file_path":`)
		_ = _write_json_string(io_ctx.stdout, doc.file_path)
		return .IO_Error if _write_str(io_ctx.stdout, "}\n") != .None else .Ok
	}

	line := fmt.aprintf("ok: deleted local report %s (%s)\n", doc.meta.local_id, doc.file_path, allocator = allocator)
	defer delete(line, allocator)
	return .IO_Error if _write_str(io_ctx.stdout, line) != .None else .Ok
}

// =============================================================================
// Shared Internal Helpers
// =============================================================================

@(private = "file", require_results)
_report_missing_config_warning :: proc(
	ucfg: ^report.User_Config,
	allocator: mem.Allocator,
) -> string {
	if ucfg == nil || ucfg.exists {
		return ""
	}
	local_dir := ucfg.resolved_local_dir if len(ucfg.resolved_local_dir) > 0 else ucfg.local_dir
	return fmt.aprintf(
		"warning: report config not found at %s; falling back to local backend (%s). Run 'mimir report config' or run outside sandbox to sync with GitHub.",
		ucfg.config_path,
		local_dir,
		allocator = allocator,
	)
}

@(private = "file", require_results)
_push_single_doc :: proc(
	doc: ^report.Report_Doc,
	project_root: string,
	reports_dir: string,
	allow_secrets: bool,
	fallback_warn_out: ^string,
	allocator: mem.Allocator,
) -> (
	report.Push_Result,
	report.Report_Error,
) {
	if !allow_secrets {
		if kind, found := _scan_doc_secrets(doc); found {
			return {}, report.report_err_makef(
				.Secret_Detected,
				"redact the secret or pass --allow-secrets",
				allocator,
				"potential secret detected in report '%s' (%s); refusing to push",
				doc.meta.local_id,
				kind,
			)
		}
	}

	ucfg, uerr := report.load_user_config(allocator)
	if !report.report_err_ok(uerr) {
		return {}, uerr
	}
	defer report.user_config_destroy(&ucfg)

	if verr := report.validate_user_config(&ucfg, allocator); !report.report_err_ok(verr) {
		return {}, verr
	}

	pres, perr := report.backend_push(&ucfg, doc, allocator)
	if !report.report_err_ok(perr) {
		return {}, perr
	}

	if fallback_warn_out != nil && !ucfg.exists {
		fallback_warn_out^ = _report_missing_config_warning(&ucfg, allocator)
	}

	now_str := report.format_utc_rfc3339(time.now(), allocator)
	defer delete(now_str, allocator)

	_report_replace_str(&doc.meta.remote_id, pres.remote_id, allocator)
	doc.meta.backend = ucfg.backend
	if doc.meta.status == .Draft {
		doc.meta.status = .Open
	}
	_report_replace_str(&doc.meta.updated_at, now_str, allocator)

	new_path, werr := report.write_local_report(project_root, reports_dir, doc, allocator)
	if !report.report_err_ok(werr) {
		report.push_result_destroy(&pres)
		return {}, werr
	}
	_report_delete_str(doc.file_path, allocator)
	doc.file_path = new_path

	return pres, {}
}

@(private = "file", require_results)
_scan_doc_secrets :: proc "contextless" (doc: ^report.Report_Doc) -> (string, bool) {
	if doc == nil {
		return "", false
	}
	if kind, found := report.scan_for_secrets(doc.meta.title); found {
		return kind, true
	}
	if kind, found := report.scan_for_secrets(doc.meta.command); found {
		return kind, true
	}
	if kind, found := report.scan_for_secrets(doc.meta.diag_code); found {
		return kind, true
	}
	if kind, found := report.scan_for_secrets(doc.meta.fix_note); found {
		return kind, true
	}
	if kind, found := report.scan_for_secrets(doc.body); found {
		return kind, true
	}
	return "", false
}

@(private = "file", require_results)
_find_local_report_flexible :: proc(
	reports_dir: string,
	query: string,
	allocator: mem.Allocator,
) -> (
	report.Report_Doc,
	report.Report_Error,
) {
	trimmed := strings.trim_space(query)
	if strings.contains_any(trimmed, "/\\") || strings.contains(trimmed, "..") {
		// Strictly confine path-like queries to reports_dir; NEVER strip via os.base!
		confined, cerr := report.confine_report_path(reports_dir, trimmed, allocator)
		if !report.report_err_ok(cerr) {
			return {}, cerr
		}
		defer delete(confined, allocator)

		docs, lerr := report.list_local_reports(reports_dir, .All, allocator)
		if !report.report_err_ok(lerr) {
			return {}, lerr
		}
		match_idx := -1
		for i in 0 ..< len(docs) {
			if docs[i].file_path == confined {
				match_idx = i
				break
			}
		}
		if match_idx < 0 {
			report.report_docs_destroy(docs, allocator)
			return {}, report.report_err_makef(.Not_Found, "", allocator, "report '%s' not found", trimmed)
		}
		found := docs[match_idx]
		for i in 0 ..< len(docs) {
			if i != match_idx {
				report.report_doc_destroy(&docs[i])
			}
		}
		delete(docs, allocator)
		return found, {}
	}
	return report.find_local_report(reports_dir, trimmed, allocator)
}

@(private = "file", require_results)
_normalize_numeric_id :: proc "contextless" (s: string) -> string {
	if len(s) == 0 {
		return ""
	}
	for i in 0 ..< len(s) {
		if s[i] < '0' || s[i] > '9' {
			return s
		}
	}
	start := 0
	for start + 1 < len(s) && s[start] == '0' {
		start += 1
	}
	return s[start:]
}

@(private = "file", require_results)
_extract_remote_id_for_action :: proc "contextless" (
	target: string,
	local_doc: ^report.Report_Doc,
	has_local: bool,
) -> string {
	if has_local && local_doc != nil && len(local_doc.meta.remote_id) > 0 {
		return _normalize_numeric_id(local_doc.meta.remote_id)
	}
	if len(target) > 1 && target[0] == '#' {
		return _normalize_numeric_id(target[1:])
	}
	if !has_local {
		return _normalize_numeric_id(target)
	}
	return ""
}

@(private = "file", require_results)
_show_remote_report :: proc(
	remote_id: string,
	io_ctx: Run_IO,
	json_mode: bool,
	allocator: mem.Allocator,
) -> Exit_Code {
	ucfg, uerr := report.load_user_config(allocator)
	if !report.report_err_ok(uerr) {
		defer report.report_error_destroy(&uerr)
		return _report_fail_err(io_ctx, json_mode, &uerr)
	}
	defer report.user_config_destroy(&ucfg)

	if verr := report.validate_user_config(&ucfg, allocator); !report.report_err_ok(verr) {
		defer report.report_error_destroy(&verr)
		return _report_fail_err(io_ctx, json_mode, &verr)
	}

	issue, gerr := report.backend_get(&ucfg, remote_id, allocator)
	if !report.report_err_ok(gerr) {
		defer report.report_error_destroy(&gerr)
		return _report_fail_err(io_ctx, json_mode, &gerr)
	}
	defer report.remote_issue_destroy(&issue)

	return _emit_show_doc(&issue.meta, issue.body, "remote", "", issue.url, io_ctx, json_mode, allocator)
}

@(private = "file", require_results)
_emit_show_doc :: proc(
	meta: ^report.Report_Meta,
	body: string,
	source_kind: string,
	file_path: string,
	url: string,
	io_ctx: Run_IO,
	json_mode: bool,
	allocator: mem.Allocator,
) -> Exit_Code {
	if json_mode {
		_ = _write_str(io_ctx.stdout, `{"ok":true,"action":"show","source":`)
		_ = _write_json_string(io_ctx.stdout, source_kind)
		_ = _write_str(io_ctx.stdout, `,"file_path":`)
		_ = _write_json_string(io_ctx.stdout, file_path)
		_ = _write_str(io_ctx.stdout, `,"url":`)
		_ = _write_json_string(io_ctx.stdout, url)
		_ = _write_str(io_ctx.stdout, `,"report":`)
		if _write_report_meta_json(io_ctx.stdout, meta) != .None {
			return .IO_Error
		}
		_ = _write_str(io_ctx.stdout, `,"body":`)
		_ = _write_json_string(io_ctx.stdout, body)
		return .IO_Error if _write_str(io_ctx.stdout, "}\n") != .None else .Ok
	}

	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	defer strings.builder_destroy(&sb)

	fmt.sbprintf(&sb, "source: %s\n", source_kind)
	if len(meta.local_id) > 0 {
		fmt.sbprintf(&sb, "local_id: %s\n", meta.local_id)
	}
	if len(meta.remote_id) > 0 {
		fmt.sbprintf(&sb, "remote_id: #%s\n", meta.remote_id)
	}
	if len(meta.report_id) > 0 {
		fmt.sbprintf(&sb, "report_id: %s\n", meta.report_id)
	}
	fmt.sbprintf(&sb, "status: %s\n", report.report_status_name(meta.status))
	fmt.sbprintf(&sb, "title: %s\n", meta.title)
	if len(meta.project) > 0 {
		fmt.sbprintf(&sb, "project: %s\n", meta.project)
	}
	if len(meta.command) > 0 {
		fmt.sbprintf(&sb, "command: %s\n", meta.command)
	}
	if len(meta.diag_code) > 0 {
		fmt.sbprintf(&sb, "diag_code: %s\n", meta.diag_code)
	}
	if len(meta.mimir_version) > 0 {
		fmt.sbprintf(&sb, "mimir_version: %s\n", meta.mimir_version)
	}
	if len(meta.mimir_git_sha) > 0 {
		fmt.sbprintf(&sb, "mimir_git_sha: %s\n", meta.mimir_git_sha)
	}
	if len(meta.fixed_in_commit) > 0 {
		fmt.sbprintf(&sb, "fixed_in_commit: %s\n", meta.fixed_in_commit)
	}
	if len(meta.fix_note) > 0 {
		fmt.sbprintf(&sb, "fix_note: %s\n", meta.fix_note)
	}
	if len(file_path) > 0 {
		fmt.sbprintf(&sb, "file_path: %s\n", file_path)
	}
	if len(url) > 0 {
		fmt.sbprintf(&sb, "url: %s\n", url)
	}
	strings.write_string(&sb, "---\n")
	strings.write_string(&sb, body)
	if len(body) == 0 || body[len(body) - 1] != '\n' {
		strings.write_byte(&sb, '\n')
	}

	return .IO_Error if _write_str(io_ctx.stdout, strings.to_string(sb)) != .None else .Ok
}

// =============================================================================
// Git Auto-Detection Helpers (POSIX-Portable, Zero core:sys/linux)
// =============================================================================

@(private = "file", require_results)
_detect_git_head_sha :: proc(working_dir: string, allocator: mem.Allocator) -> (string, bool) {
	return _run_git_stdout(working_dir, {"rev-parse", "--short=12", "HEAD"}, nil, allocator)
}

@(private = "file", require_results)
_detect_git_commit_time_utc :: proc(working_dir: string, rev: string, allocator: mem.Allocator) -> (string, bool) {
	env_ov := [1]test_core.Env_Var{{key = "TZ", value = "UTC"}}
	return _run_git_stdout(
		working_dir,
		{"show", "-s", "--format=%cd", "--date=format-local:%Y-%m-%dT%H:%M:%SZ", rev},
		env_ov[:],
		allocator,
	)
}

@(private = "file", require_results)
_run_git_stdout :: proc(
	working_dir: string,
	args: []string,
	env_overrides: []test_core.Env_Var,
	allocator: mem.Allocator,
) -> (
	string,
	bool,
) {
	if len(working_dir) == 0 || !os.is_directory(working_dir) {
		return "", false
	}
	tmp_dir, terr := os.make_directory_temp("", "mimir-cli-git-*", allocator)
	if terr != nil {
		return "", false
	}
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, allocator)
	}

	out_path, jerr := os.join_path({tmp_dir, "out.txt"}, allocator)
	if jerr != .None {
		return "", false
	}
	defer delete(out_path, allocator)

	argv, aerr := make([]string, len(args) + 1, allocator)
	if aerr != .None {
		return "", false
	}
	defer delete(argv, allocator)
	argv[0] = "git"
	for arg, i in args {
		argv[i + 1] = arg
	}

	res := test_core.run_command_with_pgid_timeout(
		test_core.Proc_Options{
			argv          = argv,
			working_dir   = working_dir,
			env_overrides = env_overrides,
			stdout_path   = out_path,
			timeout_ms    = 2_000,
			kill_grace_ms = 250,
		},
		allocator,
	)
	if res.err != .None || res.timed_out || !res.exited || res.exit_code != 0 {
		return "", false
	}

	raw, rerr := report.read_regular_file_bounded(out_path, 4096, allocator)
	if !report.report_err_ok(rerr) {
		report.report_error_destroy(&rerr)
		return "", false
	}
	defer delete(raw, allocator)

	trimmed := strings.trim_space(string(raw))
	if len(trimmed) == 0 {
		return "", false
	}
	return _report_clone_str(trimmed, allocator), true
}

// =============================================================================
// Formatting, Error & Exit Code Helpers
// =============================================================================

@(private = "file", require_results)
_freshness_guidance :: proc "contextless" (s: report.Binary_Fix_Status) -> string {
	switch s {
	case .Included_Exact, .Likely_Included:
		return "READY_TO_VERIFY"
	case .Outdated:
		return "REBUILD_REQUIRED"
	case .Unknown_Dev, .Unknown_Remote:
		return "CHECK_BINARY"
	case .Not_Applicable:
		return ""
	}
	return ""
}

@(private = "file", require_results)
_report_err_exit_code :: proc "contextless" (kind: report.Report_Error_Kind) -> Exit_Code {
	switch kind {
	case .None:
		return .Ok
	case .Not_Found, .Backend_Failed, .Repro_Failed, .Invalid_Format:
		return .Diag_Error
	case .Usage_Or_Config, .Secret_Detected:
		return .Usage_Or_Config
	case .IO_Error:
		return .IO_Error
	}
	return .Usage_Or_Config
}

@(private = "file", require_results)
_report_err_kind_name :: proc "contextless" (kind: report.Report_Error_Kind) -> string {
	switch kind {
	case .None:
		return "none"
	case .Usage_Or_Config:
		return "usage_or_config"
	case .Not_Found:
		return "not_found"
	case .Invalid_Format:
		return "invalid_format"
	case .Backend_Failed:
		return "backend_failed"
	case .Repro_Failed:
		return "repro_failed"
	case .Secret_Detected:
		return "secret_detected"
	case .IO_Error:
		return "io_error"
	}
	return "unknown"
}

@(private = "file", require_results)
_report_fail_err :: proc(
	io_ctx: Run_IO,
	json_mode: bool,
	err: ^report.Report_Error,
) -> Exit_Code {
	if err == nil || err.kind == .None {
		return .Ok
	}
	return _report_fail_msg(io_ctx, json_mode, err.kind, err.message, err.hint)
}

@(private = "file", require_results)
_report_fail_msg :: proc(
	io_ctx: Run_IO,
	json_mode: bool,
	kind: report.Report_Error_Kind,
	message: string,
	hint: string,
) -> Exit_Code {
	if json_mode {
		_ = _write_str(io_ctx.stderr, `{"ok":false,"error":{"kind":`)
		_ = _write_json_string(io_ctx.stderr, _report_err_kind_name(kind))
		_ = _write_str(io_ctx.stderr, `,"message":`)
		_ = _write_json_string(io_ctx.stderr, message)
		if len(hint) > 0 {
			_ = _write_str(io_ctx.stderr, `,"hint":`)
			_ = _write_json_string(io_ctx.stderr, hint)
		}
		_ = _write_str(io_ctx.stderr, "}}\n")
	} else {
		_write_err_line(io_ctx.stderr, "error: ", message)
		if len(hint) > 0 {
			_write_err_line(io_ctx.stderr, "hint: ", hint)
		}
	}
	return _report_err_exit_code(kind)
}

@(private = "file", require_results)
_write_repro_fail_json :: proc(w: io.Writer, res: ^report.Repro_Result) -> io.Error {
	e_buf: [24]u8 = ---
	ms_buf: [24]u8 = ---
	_write_str(w, `{"ok":false,"error":{"kind":"repro_failed","message":"repro script failed; remote issue not closed","exit_code":`) or_return
	_write_str(w, strconv.write_int(e_buf[:], i64(res.exit_code), 10)) or_return
	_write_str(w, `,"timed_out":`) or_return
	_write_str(w, "true" if res.timed_out else "false") or_return
	_write_str(w, `,"elapsed_ms":`) or_return
	_write_str(w, strconv.write_int(ms_buf[:], res.elapsed_ms, 10)) or_return
	_write_str(w, `,"stdout":`) or_return
	_write_json_string(w, res.stdout) or_return
	_write_str(w, `,"stderr":`) or_return
	_write_json_string(w, res.stderr) or_return
	_write_str(w, "}}\n") or_return
	return .None
}

@(private = "file", require_results)
_write_config_json :: proc(w: io.Writer, cfg: ^report.User_Config, saved: bool) -> io.Error {
	_write_str(w, `{"ok":true,"action":"config","saved":`) or_return
	_write_str(w, "true" if saved else "false") or_return
	_write_str(w, `,"exists":`) or_return
	_write_str(w, "true" if cfg.exists else "false") or_return
	_write_str(w, `,"config_path":`) or_return
	_write_json_string(w, cfg.config_path) or_return
	_write_str(w, `,"backend":`) or_return
	_write_json_string(w, report.backend_kind_name(cfg.backend)) or_return
	_write_str(w, `,"github_repo":`) or_return
	_write_json_string(w, cfg.github_repo) or_return
	_write_str(w, `,"local_dir":`) or_return
	_write_json_string(w, cfg.local_dir) or_return
	_write_str(w, `,"resolved_local_dir":`) or_return
	_write_json_string(w, cfg.resolved_local_dir) or_return
	_write_str(w, `,"label":`) or_return
	_write_json_string(w, cfg.label) or_return
	_write_str(w, "}\n") or_return
	return .None
}

@(private = "file", require_results)
_write_config_compact :: proc(
	w: io.Writer,
	cfg: ^report.User_Config,
	saved: bool,
	allocator: mem.Allocator,
) -> io.Error {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	defer strings.builder_destroy(&sb)

	if saved {
		fmt.sbprintf(&sb, "ok: saved report config -> %s\n", cfg.config_path)
	} else {
		state := "exists" if cfg.exists else "not_created"
		fmt.sbprintf(&sb, "config: %s (%s)\n", cfg.config_path, state)
	}
	fmt.sbprintf(&sb, "backend: %s\n", report.backend_kind_name(cfg.backend))
	if len(cfg.github_repo) > 0 {
		fmt.sbprintf(&sb, "github_repo: %s\n", cfg.github_repo)
	}
	if len(cfg.resolved_local_dir) > 0 {
		fmt.sbprintf(&sb, "local_dir: %s\n", cfg.resolved_local_dir)
	} else if len(cfg.local_dir) > 0 {
		fmt.sbprintf(&sb, "local_dir: %s\n", cfg.local_dir)
	}
	fmt.sbprintf(&sb, "label: %s\n", cfg.label if len(cfg.label) > 0 else report.DEFAULT_LABEL)
	return _write_str(w, strings.to_string(sb))
}

@(private = "file", require_results)
_write_report_meta_json :: proc(w: io.Writer, meta: ^report.Report_Meta) -> io.Error {
	_write_str(w, `{"report_id":`) or_return
	_write_json_string(w, meta.report_id) or_return
	_write_str(w, `,"local_id":`) or_return
	_write_json_string(w, meta.local_id) or_return
	_write_str(w, `,"remote_id":`) or_return
	_write_json_string(w, meta.remote_id) or_return
	_write_str(w, `,"backend":`) or_return
	_write_json_string(w, report.backend_kind_name(meta.backend)) or_return
	_write_str(w, `,"status":`) or_return
	_write_json_string(w, report.report_status_name(meta.status)) or_return
	_write_str(w, `,"title":`) or_return
	_write_json_string(w, meta.title) or_return
	_write_str(w, `,"project":`) or_return
	_write_json_string(w, meta.project) or_return
	_write_str(w, `,"project_rev":`) or_return
	_write_json_string(w, meta.project_rev) or_return
	_write_str(w, `,"command":`) or_return
	_write_json_string(w, meta.command) or_return
	_write_str(w, `,"diag_code":`) or_return
	_write_json_string(w, meta.diag_code) or_return
	_write_str(w, `,"mimir_version":`) or_return
	_write_json_string(w, meta.mimir_version) or_return
	_write_str(w, `,"mimir_git_sha":`) or_return
	_write_json_string(w, meta.mimir_git_sha) or_return
	_write_str(w, `,"mimir_bin_sha256":`) or_return
	_write_json_string(w, meta.mimir_bin_sha256) or_return
	_write_str(w, `,"os_arch":`) or_return
	_write_json_string(w, meta.os_arch) or_return
	_write_str(w, `,"created_at":`) or_return
	_write_json_string(w, meta.created_at) or_return
	_write_str(w, `,"updated_at":`) or_return
	_write_json_string(w, meta.updated_at) or_return
	_write_str(w, `,"fixed_in_commit":`) or_return
	_write_json_string(w, meta.fixed_in_commit) or_return
	_write_str(w, `,"fixed_commit_time":`) or_return
	_write_json_string(w, meta.fixed_commit_time) or_return
	_write_str(w, `,"fixed_at":`) or_return
	_write_json_string(w, meta.fixed_at) or_return
	_write_str(w, `,"fix_note":`) or_return
	_write_json_string(w, meta.fix_note) or_return
	_write_str(w, "}") or_return
	return .None
}

@(private = "file", require_results)
_report_flag_takes_value :: proc "contextless" (arg: string) -> bool {
	switch arg {
	case "--title", "--note", "--cmd", "--code", "--repro",
		"--expected", "--observed", "--workaround", "--body-file",
		"--config", "--repo", "--local-dir", "--label", "--backend",
		"--status", "--project", "--limit", "--commit",
		"--commit-time", "--timeout-ms":
		return true
	}
	return false
}

@(private = "file", require_results)
_report_args_has_json :: proc "contextless" (args: []string) -> bool {
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "--" {
			break
		}
		if arg == "--json" {
			return true
		}
		if _report_flag_takes_value(arg) {
			i += 1
		}
	}
	return false
}

@(private = "file", require_results)
_report_str_has_nul :: proc "contextless" (s: string) -> bool {
	for i in 0 ..< len(s) {
		if s[i] == 0 {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_report_clone_str :: proc(s: string, allocator: mem.Allocator) -> string {
	if len(s) == 0 {
		return ""
	}
	out, err := strings.clone(s, allocator)
	if err != .None {
		return ""
	}
	return out
}

@(private = "file")
_report_delete_str :: #force_inline proc(s: string, allocator: mem.Allocator) {
	if len(s) > 0 {
		delete(s, allocator)
	}
}

@(private = "file")
_report_replace_str :: proc(slot: ^string, value: string, allocator: mem.Allocator) {
	if slot == nil {
		return
	}
	old := slot^
	slot^ = _report_clone_str(value, allocator)
	_report_delete_str(old, allocator)
}
