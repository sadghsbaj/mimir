#+vet explicit-allocators
package mimir_report

import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"

// =============================================================================
// Unified Backend Dispatch
// =============================================================================

@(require_results)
backend_push :: proc(
	cfg: ^User_Config,
	doc: ^Report_Doc,
	allocator: mem.Allocator,
	gh: ^Gh_Runner = nil,
) -> (
	Push_Result,
	Report_Error,
) {
	if cfg == nil {
		return {}, report_err_make(.Usage_Or_Config, "user config is nil", "", allocator)
	}
	if doc == nil {
		return {}, report_err_make(.Usage_Or_Config, "report doc is nil", "", allocator)
	}
	if !validate_title(doc.meta.title) {
		return {}, report_err_make(
			.Invalid_Format,
			"invalid report title",
			"title must be 1..200 printable characters without newlines or control chars",
			allocator,
		)
	}
	if len(doc.body) > MAX_REPORT_BODY_BYTES {
		return {}, report_err_make(.Invalid_Format, "report body exceeds 64 KiB limit", "", allocator)
	}

	switch cfg.backend {
	case .Local:
		return _local_backend_push(cfg, doc, allocator)
	case .Github:
		return _github_backend_push(cfg, doc, gh, allocator)
	}
	return {}, report_err_make(.Usage_Or_Config, "unsupported report backend", "", allocator)
}

@(require_results)
backend_get :: proc(
	cfg: ^User_Config,
	remote_id: string,
	allocator: mem.Allocator,
	gh: ^Gh_Runner = nil,
) -> (
	Remote_Issue,
	Report_Error,
) {
	if cfg == nil {
		return {}, report_err_make(.Usage_Or_Config, "user config is nil", "", allocator)
	}
	switch cfg.backend {
	case .Local:
		return _local_backend_get(cfg, remote_id, allocator)
	case .Github:
		return _github_backend_get(cfg, remote_id, gh, allocator)
	}
	return {}, report_err_make(.Usage_Or_Config, "unsupported report backend", "", allocator)
}

@(require_results)
backend_list :: proc(
	cfg: ^User_Config,
	filter: Status_Filter,
	allocator: mem.Allocator,
	gh: ^Gh_Runner = nil,
	limit: int = 0,
) -> (
	[]Remote_Issue,
	Report_Error,
) {
	if cfg == nil {
		return nil, report_err_make(.Usage_Or_Config, "user config is nil", "", allocator)
	}
	switch cfg.backend {
	case .Local:
		return _local_backend_list(cfg, filter, allocator)
	case .Github:
		return _github_backend_list(cfg, filter, gh, allocator, limit)
	}
	return nil, report_err_make(.Usage_Or_Config, "unsupported report backend", "", allocator)
}

@(require_results)
backend_resolve :: proc(
	cfg: ^User_Config,
	remote_id: string,
	commit: string,
	commit_time: string,
	fixed_at: string,
	note: string,
	allocator: mem.Allocator,
	gh: ^Gh_Runner = nil,
) -> Report_Error {
	if cfg == nil {
		return report_err_make(.Usage_Or_Config, "user config is nil", "", allocator)
	}
	switch cfg.backend {
	case .Local:
		return _local_backend_resolve(cfg, remote_id, commit, commit_time, fixed_at, note, allocator)
	case .Github:
		return _github_backend_resolve(cfg, remote_id, commit, commit_time, fixed_at, note, gh, allocator)
	}
	return report_err_make(.Usage_Or_Config, "unsupported report backend", "", allocator)
}

@(require_results)
backend_verify :: proc(
	cfg: ^User_Config,
	remote_id: string,
	note: string,
	repro_ran: bool,
	repro_exit: int,
	env: ^Env_Info,
	allocator: mem.Allocator,
	gh: ^Gh_Runner = nil,
) -> Report_Error {
	if cfg == nil {
		return report_err_make(.Usage_Or_Config, "user config is nil", "", allocator)
	}
	switch cfg.backend {
	case .Local:
		return _local_backend_verify(cfg, remote_id, note, repro_ran, repro_exit, env, allocator)
	case .Github:
		return _github_backend_verify(cfg, remote_id, note, repro_ran, repro_exit, env, gh, allocator)
	}
	return report_err_make(.Usage_Or_Config, "unsupported report backend", "", allocator)
}

@(require_results)
backend_reopen :: proc(
	cfg: ^User_Config,
	remote_id: string,
	note: string,
	env: ^Env_Info,
	allocator: mem.Allocator,
	gh: ^Gh_Runner = nil,
) -> Report_Error {
	if cfg == nil {
		return report_err_make(.Usage_Or_Config, "user config is nil", "", allocator)
	}
	switch cfg.backend {
	case .Local:
		return _local_backend_reopen(cfg, remote_id, note, env, allocator)
	case .Github:
		return _github_backend_reopen(cfg, remote_id, note, env, gh, allocator)
	}
	return report_err_make(.Usage_Or_Config, "unsupported report backend", "", allocator)
}

// =============================================================================
// Local Filesystem Backend Implementation (<resolved_local_dir>/<id>.md + _seq)
// =============================================================================

@(private = "file", require_results)
_local_store_dir :: proc(cfg: ^User_Config, allocator: mem.Allocator) -> (string, Report_Error) {
	dir := cfg.resolved_local_dir
	if len(dir) == 0 {
		dir = cfg.local_dir
	}
	if len(dir) == 0 {
		return "", report_err_make(
			.Usage_Or_Config,
			"local backend store directory is not configured",
			"run 'mimir report config --backend local' or set local_dir",
			allocator,
		)
	}
	return dir, {}
}

@(private = "file", require_results)
_local_backend_push :: proc(
	cfg: ^User_Config,
	doc: ^Report_Doc,
	allocator: mem.Allocator,
) -> (
	Push_Result,
	Report_Error,
) {
	store_dir, dir_err := _local_store_dir(cfg, allocator)
	if !report_err_ok(dir_err) {
		return {}, dir_err
	}

	if mk_err := _ensure_dir_all(store_dir, os.perm_number(0o755), allocator); !report_err_ok(mk_err) {
		return {}, mk_err
	}

	// Idempotent duplicate-push check via report_id.
	if len(doc.meta.report_id) > 0 {
		if existing_id, existing_path, found := _local_find_by_report_id(store_dir, doc.meta.report_id, allocator); found {
			return Push_Result{
				remote_id    = existing_id,
				url          = existing_path,
				deduplicated = true,
				allocator    = allocator,
			}, {}
		}
	}

	next_id, seq_err := _local_allocate_next_id(store_dir, allocator)
	if !report_err_ok(seq_err) {
		return {}, seq_err
	}

	id_str := fmt.aprintf("%d", next_id, allocator = allocator)
	filename := fmt.aprintf("%d.md", next_id, allocator = allocator)
	defer delete(filename, allocator)

	target_path, cerr := confine_report_path(store_dir, filename, allocator)
	if !report_err_ok(cerr) {
		delete(id_str, allocator)
		return {}, cerr
	}

	out_meta := report_meta_clone(&doc.meta, allocator)
	defer report_meta_destroy(&out_meta)
	_replace_str(&out_meta.remote_id, id_str, allocator)
	out_meta.backend = .Local
	if out_meta.status == .Draft {
		out_meta.status = .Open
	}

	serialized := serialize_report_markdown(&out_meta, doc.body, allocator)
	defer delete(serialized, allocator)

	if werr := atomic_write_file_no_symlink(
		target_path,
		transmute([]u8)serialized,
		os.perm_number(0o644),
		allocator,
	); !report_err_ok(werr) {
		delete(id_str, allocator)
		delete(target_path, allocator)
		return {}, werr
	}

	return Push_Result{
		remote_id    = id_str,
		url          = target_path,
		deduplicated = false,
		allocator    = allocator,
	}, {}
}

@(private = "file", require_results)
_local_backend_get :: proc(
	cfg: ^User_Config,
	remote_id: string,
	allocator: mem.Allocator,
) -> (
	Remote_Issue,
	Report_Error,
) {
	store_dir, dir_err := _local_store_dir(cfg, allocator)
	if !report_err_ok(dir_err) {
		return {}, dir_err
	}

	num, id_ok := validate_issue_id(remote_id)
	if !id_ok {
		return {}, report_err_makef(
			.Usage_Or_Config,
			"expected a positive integer issue ID (1..999999999)",
			allocator,
			"invalid remote issue ID '%s'",
			remote_id,
		)
	}

	filename := fmt.aprintf("%d.md", num, allocator = allocator)
	defer delete(filename, allocator)

	target_path, cerr := confine_report_path(store_dir, filename, allocator)
	if !report_err_ok(cerr) {
		return {}, cerr
	}

	raw, rerr := read_regular_file_bounded(target_path, MAX_REPORT_FILE_BYTES, allocator)
	if !report_err_ok(rerr) {
		delete(target_path, allocator)
		return {}, rerr
	}
	defer delete(raw, allocator)

	meta, body, perr := parse_report_markdown(string(raw), allocator)
	if !report_err_ok(perr) {
		delete(target_path, allocator)
		return {}, perr
	}

	id_str := fmt.aprintf("%d", num, allocator = allocator)
	if len(meta.remote_id) == 0 {
		_replace_str(&meta.remote_id, id_str, allocator)
	}
	meta.backend = .Local

	state_str := "CLOSED" if meta.status == .Verified else "OPEN"
	eff_label := cfg.label if len(cfg.label) > 0 else DEFAULT_LABEL
	status_lbl := report_status_label(meta.status)

	lbl_count := 1 + (1 if len(status_lbl) > 0 else 0)
	labels, lerr := make([]string, lbl_count, allocator)
	if lerr != .None {
		delete(id_str, allocator)
		delete(target_path, allocator)
		report_meta_destroy(&meta)
		_delete_str(body, allocator)
		return {}, report_err_make(.IO_Error, "out of memory allocating labels", "", allocator)
	}
	labels[0] = _clone_str_or_empty(eff_label, allocator)
	if len(status_lbl) > 0 {
		labels[1] = _clone_str_or_empty(status_lbl, allocator)
	}

	return Remote_Issue{
		remote_id = id_str,
		url       = target_path,
		state     = _clone_str_or_empty(state_str, allocator),
		meta      = meta,
		body      = body,
		labels    = labels,
		allocator = allocator,
	}, {}
}

@(private = "file", require_results)
_local_backend_list :: proc(
	cfg: ^User_Config,
	filter: Status_Filter,
	allocator: mem.Allocator,
) -> (
	[]Remote_Issue,
	Report_Error,
) {
	store_dir, dir_err := _local_store_dir(cfg, allocator)
	if !report_err_ok(dir_err) {
		return nil, dir_err
	}

	fi, serr := os.stat_do_not_follow_links(store_dir, allocator)
	if serr == .Not_Exist {
		return nil, {}
	}
	if serr != nil {
		return nil, report_err_makef(
			.IO_Error,
			"",
			allocator,
			"failed to stat local store '%s': %s",
			store_dir,
			os.error_string(serr),
		)
	}
	ftype := fi.type
	os.file_info_delete(fi, allocator)
	if ftype != .Directory {
		return nil, report_err_makef(
			.IO_Error,
			"",
			allocator,
			"local store path is not a directory: %s",
			store_dir,
		)
	}

	entries, derr := os.read_all_directory_by_path(store_dir, allocator)
	if derr != nil {
		return nil, report_err_makef(
			.IO_Error,
			"",
			allocator,
			"failed to read local store '%s': %s",
			store_dir,
			os.error_string(derr),
		)
	}
	defer os.file_info_slice_delete(entries, allocator)

	items, mk_err := make([dynamic]Remote_Issue, 0, len(entries), allocator)
	if mk_err != .None {
		return nil, report_err_make(.IO_Error, "out of memory listing local store", "", allocator)
	}
	cleanup := true
	defer if cleanup {
		for i in 0 ..< len(items) {
			remote_issue_destroy(&items[i])
		}
		delete(items)
	}

	for entry in entries {
		if !strings.has_suffix(entry.name, ".md") || entry.name[0] == '_' || entry.name[0] == '.' {
			continue
		}
		stem := strings.trim_suffix(entry.name, ".md")
		if _, ok := validate_issue_id(stem); !ok {
			continue
		}
		issue, gerr := _local_backend_get(cfg, stem, allocator)
		if !report_err_ok(gerr) {
			report_error_destroy(&gerr)
			continue
		}
		if !status_filter_matches(filter, issue.meta.status) {
			remote_issue_destroy(&issue)
			continue
		}
		if _, aerr := append(&items, issue); aerr != .None {
			remote_issue_destroy(&issue)
			return nil, report_err_make(.IO_Error, "out of memory appending local issue", "", allocator)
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
_local_backend_resolve :: proc(
	cfg: ^User_Config,
	remote_id: string,
	commit: string,
	commit_time: string,
	fixed_at: string,
	note: string,
	allocator: mem.Allocator,
) -> Report_Error {
	issue, gerr := _local_backend_get(cfg, remote_id, allocator)
	if !report_err_ok(gerr) {
		return gerr
	}
	defer remote_issue_destroy(&issue)

	issue.meta.status = .Fixed
	_replace_str(&issue.meta.fixed_in_commit, commit, allocator)
	_replace_str(&issue.meta.fixed_commit_time, commit_time, allocator)
	_replace_str(&issue.meta.fixed_at, fixed_at, allocator)
	_replace_str(&issue.meta.fix_note, note, allocator)
	if len(fixed_at) > 0 {
		_replace_str(&issue.meta.updated_at, fixed_at, allocator)
	}

	comment := format_resolve_comment(commit, commit_time, fixed_at, note, allocator)
	defer delete(comment, allocator)

	new_body := _append_section_comment(issue.body, comment, allocator)
	defer delete(new_body, allocator)

	serialized := serialize_report_markdown(&issue.meta, new_body, allocator)
	defer delete(serialized, allocator)

	return atomic_write_file_no_symlink(
		issue.url,
		transmute([]u8)serialized,
		os.perm_number(0o644),
		allocator,
	)
}

@(private = "file", require_results)
_local_backend_verify :: proc(
	cfg: ^User_Config,
	remote_id: string,
	note: string,
	repro_ran: bool,
	repro_exit: int,
	env: ^Env_Info,
	allocator: mem.Allocator,
) -> Report_Error {
	issue, gerr := _local_backend_get(cfg, remote_id, allocator)
	if !report_err_ok(gerr) {
		return gerr
	}
	defer remote_issue_destroy(&issue)

	issue.meta.status = .Verified
	if env != nil && len(env.now_rfc3339) > 0 {
		_replace_str(&issue.meta.updated_at, env.now_rfc3339, allocator)
	}

	comment := format_verify_comment(note, repro_ran, repro_exit, env, allocator)
	defer delete(comment, allocator)

	new_body := _append_section_comment(issue.body, comment, allocator)
	defer delete(new_body, allocator)

	serialized := serialize_report_markdown(&issue.meta, new_body, allocator)
	defer delete(serialized, allocator)

	return atomic_write_file_no_symlink(
		issue.url,
		transmute([]u8)serialized,
		os.perm_number(0o644),
		allocator,
	)
}

@(private = "file", require_results)
_local_backend_reopen :: proc(
	cfg: ^User_Config,
	remote_id: string,
	note: string,
	env: ^Env_Info,
	allocator: mem.Allocator,
) -> Report_Error {
	issue, gerr := _local_backend_get(cfg, remote_id, allocator)
	if !report_err_ok(gerr) {
		return gerr
	}
	defer remote_issue_destroy(&issue)

	issue.meta.status = .Reopened
	_replace_str(&issue.meta.fixed_in_commit, "", allocator)
	_replace_str(&issue.meta.fixed_commit_time, "", allocator)
	_replace_str(&issue.meta.fixed_at, "", allocator)
	_replace_str(&issue.meta.fix_note, "", allocator)
	if env != nil && len(env.now_rfc3339) > 0 {
		_replace_str(&issue.meta.updated_at, env.now_rfc3339, allocator)
	}

	comment := format_reopen_comment(note, env, allocator)
	defer delete(comment, allocator)

	new_body := _append_section_comment(issue.body, comment, allocator)
	defer delete(new_body, allocator)

	serialized := serialize_report_markdown(&issue.meta, new_body, allocator)
	defer delete(serialized, allocator)

	return atomic_write_file_no_symlink(
		issue.url,
		transmute([]u8)serialized,
		os.perm_number(0o644),
		allocator,
	)
}

@(private = "file", require_results)
_local_find_by_report_id :: proc(
	store_dir: string,
	report_id: string,
	allocator: mem.Allocator,
) -> (
	remote_id: string,
	file_path: string,
	found: bool,
) {
	entries, derr := os.read_all_directory_by_path(store_dir, allocator)
	if derr != nil {
		return "", "", false
	}
	defer os.file_info_slice_delete(entries, allocator)

	for entry in entries {
		if !strings.has_suffix(entry.name, ".md") || entry.name[0] == '_' || entry.name[0] == '.' {
			continue
		}
		stem := strings.trim_suffix(entry.name, ".md")
		if _, ok := validate_issue_id(stem); !ok {
			continue
		}
		fpath, cerr := confine_report_path(store_dir, entry.name, allocator)
		if !report_err_ok(cerr) {
			report_error_destroy(&cerr)
			continue
		}
		raw, rerr := read_regular_file_bounded(fpath, MAX_REPORT_FILE_BYTES, allocator)
		if !report_err_ok(rerr) {
			report_error_destroy(&rerr)
			delete(fpath, allocator)
			continue
		}
		meta, body, perr := parse_report_markdown(string(raw), allocator)
		delete(raw, allocator)
		if !report_err_ok(perr) {
			report_error_destroy(&perr)
			delete(fpath, allocator)
			continue
		}
		matched := meta.report_id == report_id
		report_meta_destroy(&meta)
		_delete_str(body, allocator)
		if matched {
			return _clone_str_or_empty(stem, allocator), fpath, true
		}
		delete(fpath, allocator)
	}
	return "", "", false
}

@(private = "file", require_results)
_local_allocate_next_id :: proc(store_dir: string, allocator: mem.Allocator) -> (i64, Report_Error) {
	max_id: i64 = 0

	seq_path, serr := confine_report_path(store_dir, "_seq", allocator)
	if !report_err_ok(serr) {
		return 0, serr
	}
	defer delete(seq_path, allocator)

	if raw, rerr := read_regular_file_bounded(seq_path, 64, allocator); report_err_ok(rerr) {
		trimmed := strings.trim_space(string(raw))
		if v, ok := _parse_exact_uint(trimmed); ok && v > max_id {
			max_id = v
		}
		delete(raw, allocator)
	} else {
		report_error_destroy(&rerr)
	}

	if entries, derr := os.read_all_directory_by_path(store_dir, allocator); derr == nil {
		defer os.file_info_slice_delete(entries, allocator)
		for entry in entries {
			if !strings.has_suffix(entry.name, ".md") || entry.name[0] == '_' || entry.name[0] == '.' {
				continue
			}
			stem := strings.trim_suffix(entry.name, ".md")
			if v, ok := validate_issue_id(stem); ok && v > max_id {
				max_id = v
			}
		}
	}

	next_id := max_id + 1
	seq_text := fmt.aprintf("%d\n", next_id, allocator = allocator)
	defer delete(seq_text, allocator)

	if werr := atomic_write_file_no_symlink(
		seq_path,
		transmute([]u8)seq_text,
		os.perm_number(0o644),
		allocator,
	); !report_err_ok(werr) {
		return 0, werr
	}
	return next_id, {}
}

@(private = "file", require_results)
_append_section_comment :: proc(body, comment: string, allocator: mem.Allocator) -> string {
	sb: strings.Builder
	strings.builder_init_len_cap(&sb, 0, len(body) + len(comment) + 8, allocator)
	strings.write_string(&sb, body)
	if len(body) > 0 && body[len(body) - 1] != '\n' {
		strings.write_byte(&sb, '\n')
	}
	strings.write_string(&sb, "\n---\n\n")
	strings.write_string(&sb, comment)
	return strings.to_string(sb)
}
