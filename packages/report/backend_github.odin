#+vet explicit-allocators
package mimir_report

import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "mimir:arena"
import mjson "../json"
import test_core "mimir_test:core"

// =============================================================================
// Default Gh_Runner & Subprocess Execution
// =============================================================================

@(require_results)
default_gh_runner :: proc() -> Gh_Runner {
	return Gh_Runner{
		exec       = _default_gh_exec,
		user_data  = nil,
		gh_bin     = "",
		timeout_ms = DEFAULT_GH_TIMEOUT_MS,
	}
}

@(private = "file", require_results)
_default_gh_exec :: proc(
	argv: []string,
	working_dir: string,
	timeout_ms: int,
	user_data: rawptr,
	allocator: mem.Allocator,
) -> Gh_Exec_Result {
	_ = user_data
	if len(argv) == 0 || len(argv[0]) == 0 {
		return Gh_Exec_Result{
			exit_code = -1,
			err_msg   = _clone_str_or_empty("empty gh argv", allocator),
			allocator = allocator,
		}
	}

	tmp_dir, terr := os.make_directory_temp("", "mimir-gh-*", allocator)
	if terr != nil {
		return Gh_Exec_Result{
			exit_code = -1,
			err_msg   = _clone_str_or_empty("failed to create temp dir for gh capture", allocator),
			allocator = allocator,
		}
	}
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, allocator)
	}

	stdout_path, jerr1 := os.join_path({tmp_dir, "stdout.log"}, allocator)
	if jerr1 != .None {
		return Gh_Exec_Result{
			exit_code = -1,
			err_msg   = _clone_str_or_empty("failed to build stdout path", allocator),
			allocator = allocator,
		}
	}
	defer delete(stdout_path, allocator)

	stderr_path, jerr2 := os.join_path({tmp_dir, "stderr.log"}, allocator)
	if jerr2 != .None {
		return Gh_Exec_Result{
			exit_code = -1,
			err_msg   = _clone_str_or_empty("failed to build stderr path", allocator),
			allocator = allocator,
		}
	}
	defer delete(stderr_path, allocator)

	eff_timeout := timeout_ms if timeout_ms > 0 else DEFAULT_GH_TIMEOUT_MS
	env_overrides := [2]test_core.Env_Var{
		{key = "GH_PROMPT_DISABLED", value = "1"},
		{key = "NO_COLOR", value = "1"},
	}

	proc_res := test_core.run_command_with_pgid_timeout(
		test_core.Proc_Options{
			argv          = argv,
			working_dir   = working_dir,
			env_overrides = env_overrides[:],
			stdout_path   = stdout_path,
			stderr_path   = stderr_path,
			timeout_ms    = i64(eff_timeout),
			kill_grace_ms = 250,
		},
		allocator,
	)

	if proc_res.err == .Executable_Not_Found {
		return Gh_Exec_Result{
			exit_code = 127,
			not_found = true,
			err_msg   = _clone_str_or_empty("gh executable not found in PATH", allocator),
			allocator = allocator,
		}
	}

	out_str, _ := _read_capture_file_bounded(stdout_path, MAX_REPRO_OUTPUT_BYTES, allocator)
	err_str, _ := _read_capture_file_bounded(stderr_path, MAX_REPRO_OUTPUT_BYTES, allocator)

	if proc_res.err != .None && proc_res.err != .Timeout {
		return Gh_Exec_Result{
			exit_code = -1,
			stdout    = out_str,
			stderr    = err_str,
			err_msg   = fmt.aprintf("failed to run gh (proc_err=%v, errno=%d)", proc_res.err, proc_res.err_errno, allocator = allocator),
			allocator = allocator,
		}
	}

	exit_code := proc_res.exit_code
	if proc_res.timed_out {
		exit_code = 124
	} else if !proc_res.exited && proc_res.signal > 0 {
		exit_code = 128 + proc_res.signal
	}

	return Gh_Exec_Result{
		exit_code = exit_code,
		timed_out = proc_res.timed_out,
		stdout    = out_str,
		stderr    = err_str,
		allocator = allocator,
	}
}

@(private = "file", require_results)
_resolve_gh_bin :: proc(runner: ^Gh_Runner, allocator: mem.Allocator) -> string {
	if runner != nil && len(runner.gh_bin) > 0 {
		return _clone_str_or_empty(runner.gh_bin, allocator)
	}
	if env_bin, found := os.lookup_env("MIMIR_GH_BIN", allocator); found {
		trimmed := strings.trim_space(env_bin)
		if len(trimmed) > 0 {
			out := _clone_str_or_empty(trimmed, allocator)
			delete(env_bin, allocator)
			return out
		}
		delete(env_bin, allocator)
	}
	return _clone_str_or_empty("gh", allocator)
}

@(private = "file", require_results)
_invoke_gh :: proc(
	runner: ^Gh_Runner,
	args: []string,
	allocator: mem.Allocator,
) -> Gh_Exec_Result {
	eff := default_gh_runner()
	if runner != nil {
		if runner.exec != nil {
			eff.exec = runner.exec
		}
		eff.user_data = runner.user_data
		eff.gh_bin = runner.gh_bin
		if runner.timeout_ms > 0 {
			eff.timeout_ms = runner.timeout_ms
		}
	}

	gh_bin := _resolve_gh_bin(&eff, allocator)
	defer delete(gh_bin, allocator)

	argv, aerr := make([]string, len(args) + 1, allocator)
	if aerr != .None {
		return Gh_Exec_Result{
			exit_code = -1,
			err_msg   = _clone_str_or_empty("out of memory building gh argv", allocator),
			allocator = allocator,
		}
	}
	defer delete(argv, allocator)
	argv[0] = gh_bin
	for arg, i in args {
		argv[i + 1] = arg
	}

	return eff.exec(argv, "", eff.timeout_ms, eff.user_data, allocator)
}

// Classify a failed Gh_Exec_Result into an actionable Report_Error with stable error kind.
@(require_results)
classify_gh_error :: proc(
	res: ^Gh_Exec_Result,
	action: string,
	allocator: mem.Allocator,
) -> Report_Error {
	if res == nil {
		return report_err_make(.Backend_Failed, "gh execution returned nil result", "", allocator)
	}
	if res.not_found {
		return report_err_make(
			.Usage_Or_Config,
			"GitHub CLI 'gh' not found",
			"install 'gh' (https://cli.github.com) or set MIMIR_GH_BIN, then run 'gh auth login'",
			allocator,
		)
	}
	if res.timed_out {
		return report_err_makef(
			.IO_Error,
			"check network connectivity and retry",
			allocator,
			"gh %s timed out",
			action,
		)
	}

	detail := strings.trim_space(res.stderr)
	if len(detail) == 0 {
		detail = strings.trim_space(res.err_msg)
	}
	if len(detail) == 0 {
		detail = strings.trim_space(res.stdout)
	}
	if len(detail) > 240 {
		detail = detail[:240]
	}

	lower := strings.to_lower(detail, allocator)
	defer delete(lower, allocator)

	if strings.contains(lower, "not logged into") ||
	   strings.contains(lower, "gh auth login") ||
	   strings.contains(lower, "authentication") ||
	   strings.contains(lower, "bad credentials") ||
	   strings.contains(lower, "http 401") ||
	   strings.contains(lower, "http 403") ||
	   strings.contains(lower, "resource not accessible") {
		return report_err_makef(
			.Usage_Or_Config,
			"run 'gh auth login' and verify access to the configured repository",
			allocator,
			"gh %s failed: %s",
			action,
			detail,
		)
	}

	if strings.contains(lower, "could not resolve to an issue") ||
	   strings.contains(lower, "http 404") ||
	   strings.contains(lower, "issue not found") {
		return report_err_makef(
			.Not_Found,
			"verify the issue ID and repository",
			allocator,
			"gh %s failed: %s",
			action,
			detail,
		)
	}

	if strings.contains(lower, "rate limit") ||
	   strings.contains(lower, "connection refused") ||
	   strings.contains(lower, "no such host") ||
	   strings.contains(lower, "timed out") ||
	   strings.contains(lower, "timeout") ||
	   strings.contains(lower, "tls") ||
	   strings.contains(lower, "http 502") ||
	   strings.contains(lower, "http 503") ||
	   strings.contains(lower, "http 504") ||
	   strings.contains(lower, "unexpected eof") {
		return report_err_makef(
			.IO_Error,
			"transient GitHub/network error; retry shortly",
			allocator,
			"gh %s failed: %s",
			action,
			detail,
		)
	}

	return report_err_makef(
		.Backend_Failed,
		"",
		allocator,
		"gh %s failed (exit %d): %s",
		action,
		res.exit_code,
		detail,
	)
}

// =============================================================================
// GitHub Backend Operations
// =============================================================================

@(private = "package", require_results)
_github_backend_push :: proc(
	cfg: ^User_Config,
	doc: ^Report_Doc,
	gh: ^Gh_Runner,
	allocator: mem.Allocator,
) -> (
	Push_Result,
	Report_Error,
) {
	if val_err := validate_user_config(cfg, allocator); !report_err_ok(val_err) {
		return {}, val_err
	}
	repo := cfg.github_repo
	label := cfg.label if len(cfg.label) > 0 else DEFAULT_LABEL

	// 1. Idempotent dedup search by report_id.
	if len(doc.meta.report_id) > 0 {
		if dup_id, dup_url, found := _github_find_existing_by_report_id(
			repo,
			label,
			doc.meta.report_id,
			gh,
			allocator,
		); found {
			return Push_Result{
				remote_id    = dup_id,
				url          = dup_url,
				deduplicated = true,
				allocator    = allocator,
			}, {}
		}
	}

	// 2. Write issue body (with HTML-safe JSON marker) to a private 0600 temp file.
	body_with_marker := format_issue_body_with_marker(doc, allocator)
	defer delete(body_with_marker, allocator)

	tmp_dir, body_path, tmp_err := _write_private_body_file(body_with_marker, allocator)
	if !report_err_ok(tmp_err) {
		return {}, tmp_err
	}
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, allocator)
		delete(body_path, allocator)
	}

	repo_flag := fmt.aprintf("--repo=%s", repo, allocator = allocator)
	defer delete(repo_flag, allocator)
	title_flag := fmt.aprintf("--title=%s", doc.meta.title, allocator = allocator)
	defer delete(title_flag, allocator)
	label_flag := fmt.aprintf("--label=%s", label, allocator = allocator)
	defer delete(label_flag, allocator)
	status_flag := fmt.aprintf("--label=%s", STATUS_LABEL_OPEN, allocator = allocator)
	defer delete(status_flag, allocator)
	body_flag := fmt.aprintf("--body-file=%s", body_path, allocator = allocator)
	defer delete(body_flag, allocator)

	create_args := [7]string{
		"issue",
		"create",
		repo_flag,
		title_flag,
		label_flag,
		status_flag,
		body_flag,
	}

	res := _invoke_gh(gh, create_args[:], allocator)
	expected_labels := [2]string{label, STATUS_LABEL_OPEN}
	if res.exit_code != 0 && _is_missing_label_error(res.stderr, expected_labels[:], allocator) {
		gh_exec_result_destroy(&res)
		// Lazy label auto-bootstrap: create ONLY the labels required by this call, then retry ONCE.
		_ensure_github_label(repo, label, gh, allocator)
		_ensure_github_label(repo, STATUS_LABEL_OPEN, gh, allocator)
		res = _invoke_gh(gh, create_args[:], allocator)
	}
	defer gh_exec_result_destroy(&res)

	if res.exit_code != 0 {
		return {}, classify_gh_error(&res, "issue create", allocator)
	}

	issue_url, issue_num, parse_ok := _parse_created_issue_output(res.stdout, allocator)
	if !parse_ok {
		return {}, report_err_makef(
			.Backend_Failed,
			"expected issue URL from gh issue create",
			allocator,
			"could not parse issue number from gh output: %s",
			strings.trim_space(res.stdout),
		)
	}

	return Push_Result{
		remote_id    = issue_num,
		url          = issue_url,
		deduplicated = false,
		allocator    = allocator,
	}, {}
}

@(private = "package", require_results)
_github_backend_get :: proc(
	cfg: ^User_Config,
	remote_id: string,
	gh: ^Gh_Runner,
	allocator: mem.Allocator,
) -> (
	Remote_Issue,
	Report_Error,
) {
	if val_err := validate_user_config(cfg, allocator); !report_err_ok(val_err) {
		return {}, val_err
	}
	num, id_ok := validate_issue_id(remote_id)
	if !id_ok {
		return {}, report_err_makef(
			.Usage_Or_Config,
			"expected a positive integer issue ID (1..999999999)",
			allocator,
			"invalid GitHub issue ID '%s'",
			remote_id,
		)
	}

	id_arg := fmt.aprintf("%d", num, allocator = allocator)
	defer delete(id_arg, allocator)
	repo_flag := fmt.aprintf("--repo=%s", cfg.github_repo, allocator = allocator)
	defer delete(repo_flag, allocator)

	args := [5]string{
		"issue",
		"view",
		id_arg,
		repo_flag,
		"--json=number,title,state,url,body,labels,comments,createdAt,updatedAt",
	}

	res := _invoke_gh(gh, args[:], allocator)
	defer gh_exec_result_destroy(&res)
	if res.exit_code != 0 {
		return {}, classify_gh_error(&res, "issue view", allocator)
	}

	return _parse_github_issue_json_doc(res.stdout, allocator)
}

@(private = "package", require_results)
_github_backend_list :: proc(
	cfg: ^User_Config,
	filter: Status_Filter,
	gh: ^Gh_Runner,
	allocator: mem.Allocator,
	limit: int = 0,
) -> (
	[]Remote_Issue,
	Report_Error,
) {
	if val_err := validate_user_config(cfg, allocator); !report_err_ok(val_err) {
		return nil, val_err
	}

	label := cfg.label if len(cfg.label) > 0 else DEFAULT_LABEL
	repo_flag := fmt.aprintf("--repo=%s", cfg.github_repo, allocator = allocator)
	defer delete(repo_flag, allocator)
	label_flag := fmt.aprintf("--label=%s", label, allocator = allocator)
	defer delete(label_flag, allocator)

	gh_limit := limit if limit > 0 else 100
	if gh_limit > 500 {
		gh_limit = 500
	}
	limit_flag := fmt.aprintf("--limit=%d", gh_limit, allocator = allocator)
	defer delete(limit_flag, allocator)

	state_flag := "--state=all"
	if filter == .Actionable || filter == .Open || filter == .Reopened || filter == .Fixed {
		state_flag = "--state=open"
	}

	args := [7]string{
		"issue",
		"list",
		repo_flag,
		state_flag,
		label_flag,
		limit_flag,
		"--json=number,title,state,url,body,labels,comments,createdAt,updatedAt",
	}

	res := _invoke_gh(gh, args[:], allocator)
	defer gh_exec_result_destroy(&res)
	if res.exit_code != 0 {
		return nil, classify_gh_error(&res, "issue list", allocator)
	}

	return _parse_github_issue_list_json(res.stdout, filter, allocator)
}

@(private = "package", require_results)
_github_backend_resolve :: proc(
	cfg: ^User_Config,
	remote_id: string,
	commit: string,
	commit_time: string,
	fixed_at: string,
	note: string,
	gh: ^Gh_Runner,
	allocator: mem.Allocator,
) -> Report_Error {
	if val_err := validate_user_config(cfg, allocator); !report_err_ok(val_err) {
		return val_err
	}
	num, id_ok := validate_issue_id(remote_id)
	if !id_ok {
		return report_err_makef(.Usage_Or_Config, "", allocator, "invalid GitHub issue ID '%s'", remote_id)
	}

	id_arg := fmt.aprintf("%d", num, allocator = allocator)
	defer delete(id_arg, allocator)

	comment := format_resolve_comment(commit, commit_time, fixed_at, note, allocator)
	defer delete(comment, allocator)

	if cerr := _github_post_comment(cfg.github_repo, id_arg, comment, gh, allocator); !report_err_ok(cerr) {
		return cerr
	}

	cur_state, serr := _github_swap_status_label(cfg.github_repo, id_arg, STATUS_LABEL_FIXED, gh, allocator)
	_delete_str(cur_state, allocator)
	return serr
}

@(private = "package", require_results)
_github_backend_verify :: proc(
	cfg: ^User_Config,
	remote_id: string,
	note: string,
	repro_ran: bool,
	repro_exit: int,
	env: ^Env_Info,
	gh: ^Gh_Runner,
	allocator: mem.Allocator,
) -> Report_Error {
	if val_err := validate_user_config(cfg, allocator); !report_err_ok(val_err) {
		return val_err
	}
	num, id_ok := validate_issue_id(remote_id)
	if !id_ok {
		return report_err_makef(.Usage_Or_Config, "", allocator, "invalid GitHub issue ID '%s'", remote_id)
	}

	id_arg := fmt.aprintf("%d", num, allocator = allocator)
	defer delete(id_arg, allocator)

	comment := format_verify_comment(note, repro_ran, repro_exit, env, allocator)
	defer delete(comment, allocator)

	if cerr := _github_post_comment(cfg.github_repo, id_arg, comment, gh, allocator); !report_err_ok(cerr) {
		return cerr
	}

	cur_state, serr := _github_swap_status_label(cfg.github_repo, id_arg, STATUS_LABEL_VERIFIED, gh, allocator)
	defer _delete_str(cur_state, allocator)
	if !report_err_ok(serr) {
		return serr
	}

	if !_eq_ascii_ci(cur_state, "CLOSED") {
		repo_flag := fmt.aprintf("--repo=%s", cfg.github_repo, allocator = allocator)
		defer delete(repo_flag, allocator)
		close_args := [5]string{"issue", "close", id_arg, repo_flag, "--reason=completed"}
		res := _invoke_gh(gh, close_args[:], allocator)
		defer gh_exec_result_destroy(&res)
		if res.exit_code != 0 {
			return classify_gh_error(&res, "issue close", allocator)
		}
	}

	return {}
}

@(private = "package", require_results)
_github_backend_reopen :: proc(
	cfg: ^User_Config,
	remote_id: string,
	note: string,
	env: ^Env_Info,
	gh: ^Gh_Runner,
	allocator: mem.Allocator,
) -> Report_Error {
	if val_err := validate_user_config(cfg, allocator); !report_err_ok(val_err) {
		return val_err
	}
	num, id_ok := validate_issue_id(remote_id)
	if !id_ok {
		return report_err_makef(.Usage_Or_Config, "", allocator, "invalid GitHub issue ID '%s'", remote_id)
	}

	id_arg := fmt.aprintf("%d", num, allocator = allocator)
	defer delete(id_arg, allocator)

	comment := format_reopen_comment(note, env, allocator)
	defer delete(comment, allocator)

	if cerr := _github_post_comment(cfg.github_repo, id_arg, comment, gh, allocator); !report_err_ok(cerr) {
		return cerr
	}

	cur_state, serr := _github_swap_status_label(cfg.github_repo, id_arg, STATUS_LABEL_REOPENED, gh, allocator)
	defer _delete_str(cur_state, allocator)
	if !report_err_ok(serr) {
		return serr
	}

	if _eq_ascii_ci(cur_state, "CLOSED") {
		repo_flag := fmt.aprintf("--repo=%s", cfg.github_repo, allocator = allocator)
		defer delete(repo_flag, allocator)
		reopen_args := [4]string{"issue", "reopen", id_arg, repo_flag}
		res := _invoke_gh(gh, reopen_args[:], allocator)
		defer gh_exec_result_destroy(&res)
		if res.exit_code != 0 {
			return classify_gh_error(&res, "issue reopen", allocator)
		}
	}

	return {}
}

// =============================================================================
// GitHub Internal Helpers (Comments, Inspect-Then-Swap Labels, Dedup, JSON)
// =============================================================================

@(private = "file", require_results)
_write_private_body_file :: proc(
	content: string,
	allocator: mem.Allocator,
) -> (
	tmp_dir: string,
	body_path: string,
	err: Report_Error,
) {
	dir, terr := os.make_directory_temp("", "mimir-gh-body-*", allocator)
	if terr != nil {
		return "", "", report_err_makef(
			.IO_Error,
			"",
			allocator,
			"failed to create temp dir for gh body file: %s",
			os.error_string(terr),
		)
	}

	path, jerr := os.join_path({dir, "body.md"}, allocator)
	if jerr != .None {
		_ = os.remove_all(dir)
		delete(dir, allocator)
		return "", "", report_err_make(.IO_Error, "failed to construct body temp path", "", allocator)
	}

	if werr := atomic_write_file_no_symlink(
		path,
		transmute([]u8)content,
		os.perm_number(0o600),
		allocator,
	); !report_err_ok(werr) {
		_ = os.remove_all(dir)
		delete(dir, allocator)
		delete(path, allocator)
		return "", "", werr
	}

	return dir, path, {}
}

@(private = "file", require_results)
_github_post_comment :: proc(
	repo: string,
	id_arg: string,
	comment_body: string,
	gh: ^Gh_Runner,
	allocator: mem.Allocator,
) -> Report_Error {
	tmp_dir, body_path, tmp_err := _write_private_body_file(comment_body, allocator)
	if !report_err_ok(tmp_err) {
		return tmp_err
	}
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, allocator)
		delete(body_path, allocator)
	}

	repo_flag := fmt.aprintf("--repo=%s", repo, allocator = allocator)
	defer delete(repo_flag, allocator)
	body_flag := fmt.aprintf("--body-file=%s", body_path, allocator = allocator)
	defer delete(body_flag, allocator)

	args := [5]string{"issue", "comment", id_arg, repo_flag, body_flag}
	res := _invoke_gh(gh, args[:], allocator)
	defer gh_exec_result_destroy(&res)
	if res.exit_code != 0 {
		return classify_gh_error(&res, "issue comment", allocator)
	}
	return {}
}

// Inspect current labels/state, then pass --remove-label ONLY for status:* labels actually present.
// Lazily creates target_label and retries ONCE if missing.
@(private = "file", require_results)
_github_swap_status_label :: proc(
	repo: string,
	id_arg: string,
	target_label: string,
	gh: ^Gh_Runner,
	allocator: mem.Allocator,
) -> (
	current_state: string,
	err: Report_Error,
) {
	repo_flag := fmt.aprintf("--repo=%s", repo, allocator = allocator)
	defer delete(repo_flag, allocator)

	view_args := [5]string{"issue", "view", id_arg, repo_flag, "--json=state,labels"}
	view_res := _invoke_gh(gh, view_args[:], allocator)
	defer gh_exec_result_destroy(&view_res)
	if view_res.exit_code != 0 {
		return "", classify_gh_error(&view_res, "issue view", allocator)
	}

	state_str, present_labels, parse_ok := _parse_issue_state_and_labels(view_res.stdout, allocator)
	if !parse_ok {
		return "", report_err_make(.Backend_Failed, "failed to parse issue labels JSON from gh", "", allocator)
	}
	defer {
		for lbl in present_labels {
			_delete_str(lbl, allocator)
		}
		if len(present_labels) > 0 {
			delete(present_labels, allocator)
		}
	}

	has_target := false
	removals, mk_err := make([dynamic]string, 0, 4, allocator)
	if mk_err != .None {
		_delete_str(state_str, allocator)
		return "", report_err_make(.IO_Error, "out of memory collecting label removals", "", allocator)
	}
	defer delete(removals)

	for lbl in present_labels {
		if lbl == target_label {
			has_target = true
		} else if _is_status_label(lbl) {
			_, _ = append(&removals, lbl)
		}
	}

	if has_target && len(removals) == 0 {
		return state_str, {}
	}

	edit_args, mk_err2 := make([dynamic]string, 0, 6 + len(removals), allocator)
	if mk_err2 != .None {
		_delete_str(state_str, allocator)
		return "", report_err_make(.IO_Error, "out of memory building edit argv", "", allocator)
	}
	defer delete(edit_args)

	owned_flags, mk_err3 := make([dynamic]string, 0, 1 + len(removals), allocator)
	if mk_err3 != .None {
		_delete_str(state_str, allocator)
		return "", report_err_make(.IO_Error, "out of memory building edit flags", "", allocator)
	}
	defer {
		for fl in owned_flags {
			delete(fl, allocator)
		}
		delete(owned_flags)
	}

	_, _ = append(&edit_args, "issue", "edit", id_arg, repo_flag)
	if !has_target {
		add_flag := fmt.aprintf("--add-label=%s", target_label, allocator = allocator)
		_, _ = append(&owned_flags, add_flag)
		_, _ = append(&edit_args, add_flag)
	}
	for rem in removals {
		rem_flag := fmt.aprintf("--remove-label=%s", rem, allocator = allocator)
		_, _ = append(&owned_flags, rem_flag)
		_, _ = append(&edit_args, rem_flag)
	}

	edit_res := _invoke_gh(gh, edit_args[:], allocator)
	expected_labels := [1]string{target_label}
	if edit_res.exit_code != 0 && _is_missing_label_error(edit_res.stderr, expected_labels[:], allocator) {
		gh_exec_result_destroy(&edit_res)
		_ensure_github_label(repo, target_label, gh, allocator)
		edit_res = _invoke_gh(gh, edit_args[:], allocator)
	}
	defer gh_exec_result_destroy(&edit_res)

	if edit_res.exit_code != 0 {
		_delete_str(state_str, allocator)
		return "", classify_gh_error(&edit_res, "issue edit", allocator)
	}
	return state_str, {}
}

@(private = "file")
_ensure_github_label :: proc(
	repo: string,
	label_name: string,
	gh: ^Gh_Runner,
	allocator: mem.Allocator,
) {
	color := "1d76db"
	desc := "Mimir bug report"
	switch label_name {
	case STATUS_LABEL_OPEN:
		color = "d73a4a"
		desc = "Open Mimir bug report"
	case STATUS_LABEL_FIXED:
		color = "fbca04"
		desc = "Fix landed, awaiting reporter verification"
	case STATUS_LABEL_VERIFIED:
		color = "0e8a16"
		desc = "Fix verified by reporter"
	case STATUS_LABEL_REOPENED:
		color = "b60205"
		desc = "Report reopened after failed verification"
	}

	repo_flag := fmt.aprintf("--repo=%s", repo, allocator = allocator)
	defer delete(repo_flag, allocator)
	color_flag := fmt.aprintf("--color=%s", color, allocator = allocator)
	defer delete(color_flag, allocator)
	desc_flag := fmt.aprintf("--description=%s", desc, allocator = allocator)
	defer delete(desc_flag, allocator)

	args := [7]string{"label", "create", label_name, repo_flag, color_flag, desc_flag, "--force"}
	res := _invoke_gh(gh, args[:], allocator)
	gh_exec_result_destroy(&res)
}

@(private = "package", require_results)
_is_missing_label_error :: proc(
	stderr: string,
	expected_labels: []string,
	allocator: mem.Allocator,
) -> bool {
	if len(stderr) == 0 {
		return false
	}
	lower := strings.to_lower(stderr, allocator)
	defer delete(lower, allocator)

	if strings.contains(lower, "could not add") {
		return true
	}

	has_label_ref := strings.contains(lower, "label")
	if !has_label_ref {
		for lbl in expected_labels {
			if len(lbl) == 0 {
				continue
			}
			lbl_lower := strings.to_lower(lbl, allocator)
			matched := strings.contains(lower, lbl_lower)
			delete(lbl_lower, allocator)
			if matched {
				has_label_ref = true
				break
			}
		}
	}

	if !has_label_ref {
		return false
	}
	return strings.contains(lower, "not found") || strings.contains(lower, "does not exist")
}

@(private = "file", require_results)
_is_status_label :: proc "contextless" (lbl: string) -> bool {
	return lbl == STATUS_LABEL_OPEN ||
		lbl == STATUS_LABEL_FIXED ||
		lbl == STATUS_LABEL_VERIFIED ||
		lbl == STATUS_LABEL_REOPENED
}

@(private = "file", require_results)
_github_find_existing_by_report_id :: proc(
	repo: string,
	label: string,
	report_id: string,
	gh: ^Gh_Runner,
	allocator: mem.Allocator,
) -> (
	remote_id: string,
	url: string,
	found: bool,
) {
	repo_flag := fmt.aprintf("--repo=%s", repo, allocator = allocator)
	defer delete(repo_flag, allocator)
	label_flag := fmt.aprintf("--label=%s", label, allocator = allocator)
	defer delete(label_flag, allocator)
	search_flag := fmt.aprintf("--search=%s in:body", report_id, allocator = allocator)
	defer delete(search_flag, allocator)

	args := [8]string{
		"issue",
		"list",
		repo_flag,
		"--state=all",
		label_flag,
		search_flag,
		"--limit=5",
		"--json=number,url,body",
	}

	res := _invoke_gh(gh, args[:], allocator)
	defer gh_exec_result_destroy(&res)
	if res.exit_code != 0 || len(strings.trim_space(res.stdout)) == 0 {
		return "", "", false
	}

	parse_arena: arena.Arena
	if arena.init(&parse_arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 256 * mem.Kilobyte,
		commit_size  = 16 * mem.Kilobyte,
	}) != nil {
		return "", "", false
	}
	defer arena.destroy(&parse_arena)

	parsed := mjson.parse_string(&parse_arena, res.stdout)
	if parsed.has_errors || parsed.doc == nil || !parsed.doc.has_root {
		return "", "", false
	}
	arr, arr_ok := mjson.value_array(&parsed.doc.root)
	if !arr_ok {
		return "", "", false
	}

	for i in 0 ..< len(arr) {
		obj, obj_ok := mjson.value_object(&arr[i])
		if !obj_ok || obj == nil {
			continue
		}
		body, body_ok := mjson.object_get_string(obj, "body")
		if !body_ok {
			continue
		}
		marker, mok := parse_issue_body_marker(body, allocator)
		if !mok {
			continue
		}
		matched := marker.report_id == report_id
		report_meta_destroy(&marker)
		if !matched {
			continue
		}
		num, num_ok := mjson.object_get_int(obj, "number")
		if !num_ok || num <= 0 {
			continue
		}
		u, _ := mjson.object_get_string(obj, "url")
		return fmt.aprintf("%d", num, allocator = allocator), _clone_str_or_empty(u, allocator), true
	}

	return "", "", false
}

@(private = "file", require_results)
_parse_created_issue_output :: proc(
	stdout: string,
	allocator: mem.Allocator,
) -> (
	url: string,
	issue_num: string,
	ok: bool,
) {
	trimmed := strings.trim_space(stdout)
	if len(trimmed) == 0 {
		return "", "", false
	}
	// Take the last non-empty line in case warnings preceded the URL.
	last_line := trimmed
	if idx := strings.last_index_byte(trimmed, '\n'); idx >= 0 {
		last_line = strings.trim_space(trimmed[idx + 1:])
	}
	marker := "/issues/"
	pos := strings.last_index(last_line, marker)
	if pos < 0 {
		// Fallback: bare integer output.
		if _, id_ok := validate_issue_id(last_line); id_ok {
			return "", _clone_str_or_empty(last_line, allocator), true
		}
		return "", "", false
	}
	tail := last_line[pos + len(marker):]
	// Strip any trailing slash or fragment.
	end := len(tail)
	for i in 0 ..< len(tail) {
		if tail[i] < '0' || tail[i] > '9' {
			end = i
			break
		}
	}
	num_str := tail[:end]
	if _, id_ok := validate_issue_id(num_str); !id_ok {
		return "", "", false
	}
	return _clone_str_or_empty(last_line, allocator), _clone_str_or_empty(num_str, allocator), true
}

@(private = "file", require_results)
_parse_issue_state_and_labels :: proc(
	raw_json: string,
	allocator: mem.Allocator,
) -> (
	state: string,
	labels: []string,
	ok: bool,
) {
	parse_arena: arena.Arena
	if arena.init(&parse_arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 128 * mem.Kilobyte,
		commit_size  = 16 * mem.Kilobyte,
	}) != nil {
		return "", nil, false
	}
	defer arena.destroy(&parse_arena)

	parsed := mjson.parse_string(&parse_arena, raw_json)
	if parsed.has_errors || parsed.doc == nil || !parsed.doc.has_root {
		return "", nil, false
	}
	obj, obj_ok := mjson.value_object(&parsed.doc.root)
	if !obj_ok || obj == nil {
		return "", nil, false
	}

	st, _ := mjson.object_get_string(obj, "state")
	out_state := _clone_str_or_empty(st, allocator)

	out_labels := _extract_json_labels(obj, allocator)
	return out_state, out_labels, true
}

@(private = "file", require_results)
_parse_github_issue_json_doc :: proc(
	raw_json: string,
	allocator: mem.Allocator,
) -> (
	Remote_Issue,
	Report_Error,
) {
	parse_arena: arena.Arena
	if arena.init(&parse_arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 512 * mem.Kilobyte,
		commit_size  = 16 * mem.Kilobyte,
	}) != nil {
		return {}, report_err_make(.IO_Error, "failed to init JSON arena", "", allocator)
	}
	defer arena.destroy(&parse_arena)

	parsed := mjson.parse_string(&parse_arena, raw_json)
	if parsed.has_errors || parsed.doc == nil || !parsed.doc.has_root {
		return {}, report_err_make(.Backend_Failed, "invalid JSON returned by gh issue view", "", allocator)
	}
	obj, obj_ok := mjson.value_object(&parsed.doc.root)
	if !obj_ok || obj == nil {
		return {}, report_err_make(.Backend_Failed, "expected JSON object from gh issue view", "", allocator)
	}
	return _decode_github_issue_object(obj, allocator), {}
}

@(private = "file", require_results)
_parse_github_issue_list_json :: proc(
	raw_json: string,
	filter: Status_Filter,
	allocator: mem.Allocator,
) -> (
	[]Remote_Issue,
	Report_Error,
) {
	parse_arena: arena.Arena
	if arena.init(&parse_arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 1 * mem.Megabyte,
		commit_size  = 32 * mem.Kilobyte,
	}) != nil {
		return nil, report_err_make(.IO_Error, "failed to init JSON arena", "", allocator)
	}
	defer arena.destroy(&parse_arena)

	parsed := mjson.parse_string(&parse_arena, raw_json)
	if parsed.has_errors || parsed.doc == nil || !parsed.doc.has_root {
		return nil, report_err_make(.Backend_Failed, "invalid JSON returned by gh issue list", "", allocator)
	}
	arr, arr_ok := mjson.value_array(&parsed.doc.root)
	if !arr_ok {
		return nil, report_err_make(.Backend_Failed, "expected JSON array from gh issue list", "", allocator)
	}

	items, mk_err := make([dynamic]Remote_Issue, 0, len(arr), allocator)
	if mk_err != .None {
		return nil, report_err_make(.IO_Error, "out of memory allocating issue list", "", allocator)
	}
	cleanup := true
	defer if cleanup {
		for i in 0 ..< len(items) {
			remote_issue_destroy(&items[i])
		}
		delete(items)
	}

	for i in 0 ..< len(arr) {
		obj, obj_ok := mjson.value_object(&arr[i])
		if !obj_ok || obj == nil {
			continue
		}
		issue := _decode_github_issue_object(obj, allocator)
		if !status_filter_matches(filter, issue.meta.status) {
			remote_issue_destroy(&issue)
			continue
		}
		if _, aerr := append(&items, issue); aerr != .None {
			remote_issue_destroy(&issue)
			return nil, report_err_make(.IO_Error, "out of memory appending issue", "", allocator)
		}
	}

	slice.sort_by(items[:], proc(a, b: Remote_Issue) -> bool {
		na, oka := validate_issue_id(a.remote_id)
		nb, okb := validate_issue_id(b.remote_id)
		if oka && okb {
			return na < nb
		}
		return a.remote_id < b.remote_id
	})

	cleanup = false
	if len(items) == 0 {
		delete(items)
		return nil, {}
	}
	return items[:], {}
}

@(private = "file", require_results)
_decode_github_issue_object :: proc(obj: ^mjson.Object, allocator: mem.Allocator) -> Remote_Issue {
	num, _ := mjson.object_get_int(obj, "number")
	id_str := fmt.aprintf("%d", num, allocator = allocator) if num > 0 else ""
	title_str, _ := mjson.object_get_string(obj, "title")
	state_str, _ := mjson.object_get_string(obj, "state")
	url_str, _ := mjson.object_get_string(obj, "url")
	body_str, _ := mjson.object_get_string(obj, "body")
	created_str, _ := mjson.object_get_string(obj, "createdAt")
	updated_str, _ := mjson.object_get_string(obj, "updatedAt")

	labels := _extract_json_labels(obj, allocator)

	meta, marker_ok := parse_issue_body_marker(body_str, allocator)
	if !marker_ok {
		meta = Report_Meta{
			backend   = .Github,
			status    = .Open,
			allocator = allocator,
		}
	}
	meta.backend = .Github
	_replace_str(&meta.remote_id, id_str, allocator)
	if len(title_str) > 0 {
		_replace_str(&meta.title, title_str, allocator)
	}
	if len(meta.created_at) == 0 && len(created_str) > 0 {
		_replace_str(&meta.created_at, created_str, allocator)
	}
	if len(updated_str) > 0 {
		_replace_str(&meta.updated_at, updated_str, allocator)
	}

	// Derive authoritative status from issue state + status:* labels.
	// CLOSED state always overrides stale open/fixed/reopened labels.
	label_status, has_label_status := _status_from_labels(labels)
	if _eq_ascii_ci(state_str, "CLOSED") {
		meta.status = .Verified
	} else if has_label_status {
		meta.status = label_status
	} else {
		meta.status = .Open
	}

	// Apply latest resolve/verify/reopen comment marker (newest wins!).
	comment_bodies := _extract_json_comment_bodies(obj, allocator)
	defer delete(comment_bodies, allocator)

	if latest, ev_ok := parse_latest_event_marker(comment_bodies, allocator); ev_ok {
		defer event_marker_destroy(&latest)
		#partial switch latest.kind {
		case .Resolve:
			_replace_str(&meta.fixed_in_commit, latest.commit, allocator)
			_replace_str(&meta.fixed_commit_time, latest.commit_time, allocator)
			_replace_str(&meta.fixed_at, latest.at, allocator)
			_replace_str(&meta.fix_note, latest.note, allocator)
			if !has_label_status && !_eq_ascii_ci(state_str, "CLOSED") {
				meta.status = .Fixed
			}
		case .Reopen:
			_replace_str(&meta.fixed_in_commit, "", allocator)
			_replace_str(&meta.fixed_commit_time, "", allocator)
			_replace_str(&meta.fixed_at, "", allocator)
			_replace_str(&meta.fix_note, "", allocator)
			if !has_label_status && !_eq_ascii_ci(state_str, "CLOSED") {
				meta.status = .Reopened
			}
		case .Verify:
			if !has_label_status && _eq_ascii_ci(state_str, "CLOSED") {
				meta.status = .Verified
			}
			// Preserve fix metadata from the latest resolve event prior to verification (unless reopened in between).
			#reverse for comment in comment_bodies {
				if ev, ok := parse_event_marker(comment, allocator); ok {
					defer event_marker_destroy(&ev)
					if ev.kind == .Reopen {
						break
					}
					if ev.kind == .Resolve {
						_replace_str(&meta.fixed_in_commit, ev.commit, allocator)
						_replace_str(&meta.fixed_commit_time, ev.commit_time, allocator)
						_replace_str(&meta.fixed_at, ev.at, allocator)
						_replace_str(&meta.fix_note, ev.note, allocator)
						break
					}
				}
			}
		}
	}

	return Remote_Issue{
		remote_id = id_str,
		url       = _clone_str_or_empty(url_str, allocator),
		state     = _clone_str_or_empty(state_str, allocator),
		meta      = meta,
		body      = _clone_str_or_empty(body_str, allocator),
		labels    = labels,
		allocator = allocator,
	}
}

@(private = "file", require_results)
_extract_json_labels :: proc(obj: ^mjson.Object, allocator: mem.Allocator) -> []string {
	arr, ok := mjson.object_get_array(obj, "labels")
	if !ok || len(arr) == 0 {
		return nil
	}
	out, mk_err := make([dynamic]string, 0, len(arr), allocator)
	if mk_err != .None {
		return nil
	}
	for i in 0 ..< len(arr) {
		if s, sok := mjson.value_string(&arr[i]); sok {
			_, _ = append(&out, _clone_str_or_empty(s, allocator))
		} else if lobj, lok := mjson.value_object(&arr[i]); lok && lobj != nil {
			if name, nok := mjson.object_get_string(lobj, "name"); nok {
				_, _ = append(&out, _clone_str_or_empty(name, allocator))
			}
		}
	}
	if len(out) == 0 {
		delete(out)
		return nil
	}
	return out[:]
}

@(private = "file", require_results)
_extract_json_comment_bodies :: proc(obj: ^mjson.Object, allocator: mem.Allocator) -> []string {
	arr, ok := mjson.object_get_array(obj, "comments")
	if !ok || len(arr) == 0 {
		return nil
	}
	out, mk_err := make([dynamic]string, 0, len(arr), allocator)
	if mk_err != .None {
		return nil
	}
	for i in 0 ..< len(arr) {
		if s, sok := mjson.value_string(&arr[i]); sok {
			_, _ = append(&out, s)
		} else if cobj, cok := mjson.value_object(&arr[i]); cok && cobj != nil {
			if body, bok := mjson.object_get_string(cobj, "body"); bok {
				_, _ = append(&out, body)
			}
		}
	}
	if len(out) == 0 {
		delete(out)
		return nil
	}
	return out[:]
}

@(private = "file", require_results)
_status_from_labels :: proc "contextless" (labels: []string) -> (Report_Status, bool) {
	// Precedence if multiple status labels ever coexist on an issue.
	for lbl in labels {
		if lbl == STATUS_LABEL_VERIFIED {
			return .Verified, true
		}
	}
	for lbl in labels {
		if lbl == STATUS_LABEL_REOPENED {
			return .Reopened, true
		}
	}
	for lbl in labels {
		if lbl == STATUS_LABEL_FIXED {
			return .Fixed, true
		}
	}
	for lbl in labels {
		if lbl == STATUS_LABEL_OPEN {
			return .Open, true
		}
	}
	return .Open, false
}
