#+vet explicit-allocators
package mimir_report

import "core:fmt"
import "core:mem"
import "core:strings"

// =============================================================================
// Build Metadata & Hard Limits
// =============================================================================

MIMIR_VERSION     :: "0.1.0"
MIMIR_GIT_SHA     :: #config(MIMIR_GIT_SHA, "")
MIMIR_COMMIT_TIME :: #config(MIMIR_COMMIT_TIME, "")
MIMIR_BUILD_TIME  :: #config(MIMIR_BUILD_TIME, "")
MIMIR_GIT_DIRTY   :: #config(MIMIR_GIT_DIRTY, "false")

DEFAULT_LABEL            :: "mimir-report"
DEFAULT_REPRO_TIMEOUT_MS :: 60_000
MIN_REPRO_TIMEOUT_MS     :: 1_000
MAX_REPRO_TIMEOUT_MS     :: 300_000
DEFAULT_GH_TIMEOUT_MS    :: 30_000

MAX_REPORT_BODY_BYTES  :: 64 * 1024
MAX_REPORT_FILE_BYTES  :: 128 * 1024
MAX_CONFIG_FILE_BYTES  :: 64 * 1024
MAX_REPRO_OUTPUT_BYTES :: 256 * 1024

TEMPLATE_FILENAME :: "_template.md"

STATUS_LABEL_OPEN     :: "status:open"
STATUS_LABEL_FIXED    :: "status:fixed"
STATUS_LABEL_VERIFIED :: "status:verified"
STATUS_LABEL_REOPENED :: "status:reopened"

// =============================================================================
// Enums
// =============================================================================

Backend_Kind :: enum u8 {
	Local = 0,
	Github,
}

Report_Status :: enum u8 {
	Draft = 0,
	Open,
	Fixed,
	Verified,
	Reopened,
}

Status_Filter :: enum u8 {
	Actionable = 0, // Open + Reopened
	All,
	Draft,
	Open,
	Fixed,
	Verified,
	Reopened,
}

Binary_Fix_Status :: enum u8 {
	Not_Applicable = 0,
	Included_Exact,
	Likely_Included,
	Outdated,
	Unknown_Dev,
	Unknown_Remote,
}

Report_Error_Kind :: enum u8 {
	None = 0,
	Usage_Or_Config,
	Not_Found,
	Invalid_Format,
	Backend_Failed,
	Repro_Failed,
	Secret_Detected,
	IO_Error,
}

Event_Kind :: enum u8 {
	None = 0,
	Resolve,
	Verify,
	Reopen,
}

// =============================================================================
// Core Structs
// =============================================================================

Report_Error :: struct {
	kind:      Report_Error_Kind,
	message:   string,
	hint:      string,
	allocator: mem.Allocator,
}

User_Config :: struct {
	backend:            Backend_Kind,
	github_repo:        string,
	label:              string,
	local_dir:          string,
	resolved_local_dir: string,
	config_path:        string,
	exists:             bool,
	allocator:          mem.Allocator,
}

Report_Meta :: struct {
	report_id:         string,
	local_id:          string,
	remote_id:         string,
	backend:           Backend_Kind,
	status:            Report_Status,
	title:             string,
	project:           string,
	project_rev:       string,
	command:           string,
	diag_code:         string,
	mimir_version:     string,
	mimir_git_sha:     string,
	mimir_bin_sha256:  string,
	os_arch:           string,
	created_at:        string,
	updated_at:        string,
	fixed_in_commit:   string,
	fixed_commit_time: string,
	fixed_at:          string,
	fix_note:          string,
	allocator:         mem.Allocator,
}

Report_Doc :: struct {
	meta:      Report_Meta,
	body:      string,
	file_path: string,
	allocator: mem.Allocator,
}

Remote_Issue :: struct {
	remote_id: string,
	url:       string,
	state:     string,
	meta:      Report_Meta,
	body:      string,
	labels:    []string,
	allocator: mem.Allocator,
}

Event_Marker :: struct {
	kind:             Event_Kind,
	commit:           string,
	commit_time:      string,
	at:               string,
	note:             string,
	repro_ran:        bool,
	repro_exit:       int,
	mimir_version:    string,
	mimir_git_sha:    string,
	mimir_bin_sha256: string,
	os_arch:          string,
	allocator:        mem.Allocator,
}

Binary_Build_Info :: struct {
	version:     string,
	git_sha:     string,
	commit_time: string,
	build_time:  string,
	git_dirty:   bool,
}

Env_Info :: struct {
	project:          string,
	project_rev:      string,
	mimir_version:    string,
	mimir_git_sha:    string,
	mimir_bin_sha256: string,
	os_arch:          string,
	now_rfc3339:      string,
	allocator:        mem.Allocator,
}

Repro_Result :: struct {
	exit_code:  int,
	timed_out:  bool,
	elapsed_ms: i64,
	stdout:     string,
	stderr:     string,
	truncated:  bool,
	allocator:  mem.Allocator,
}

Gh_Exec_Result :: struct {
	exit_code: int,
	timed_out: bool,
	not_found: bool,
	stdout:    string,
	stderr:    string,
	err_msg:   string,
	allocator: mem.Allocator,
}

Gh_Exec_Proc :: #type proc(
	argv: []string,
	working_dir: string,
	timeout_ms: int,
	user_data: rawptr,
	allocator: mem.Allocator,
) -> Gh_Exec_Result

Gh_Runner :: struct {
	exec:       Gh_Exec_Proc,
	user_data:  rawptr,
	gh_bin:     string,
	timeout_ms: int,
}

Push_Result :: struct {
	remote_id:    string,
	url:          string,
	deduplicated: bool,
	allocator:    mem.Allocator,
}

// =============================================================================
// Enum Name / Parse / Filter Helpers
// =============================================================================

@(rodata)
BACKEND_KIND_NAMES := [Backend_Kind]string{
	.Local  = "local",
	.Github = "github",
}

@(rodata)
REPORT_STATUS_NAMES := [Report_Status]string{
	.Draft    = "draft",
	.Open     = "open",
	.Fixed    = "fixed",
	.Verified = "verified",
	.Reopened = "reopened",
}

@(rodata)
STATUS_FILTER_NAMES := [Status_Filter]string{
	.Actionable = "actionable",
	.All        = "all",
	.Draft      = "draft",
	.Open       = "open",
	.Fixed      = "fixed",
	.Verified   = "verified",
	.Reopened   = "reopened",
}

@(rodata)
BINARY_FIX_STATUS_NAMES := [Binary_Fix_Status]string{
	.Not_Applicable  = "not_applicable",
	.Included_Exact  = "included_exact",
	.Likely_Included = "likely_included",
	.Outdated        = "outdated",
	.Unknown_Dev     = "unknown_dev",
	.Unknown_Remote  = "unknown_remote",
}

@(require_results)
backend_kind_name :: #force_inline proc "contextless" (k: Backend_Kind) -> string {
	return BACKEND_KIND_NAMES[k]
}

@(require_results)
parse_backend_kind :: proc "contextless" (s: string) -> (Backend_Kind, bool) {
	switch s {
	case "local":
		return .Local, true
	case "github":
		return .Github, true
	}
	return .Local, false
}

@(require_results)
report_status_name :: #force_inline proc "contextless" (s: Report_Status) -> string {
	return REPORT_STATUS_NAMES[s]
}

@(require_results)
parse_report_status :: proc "contextless" (s: string) -> (Report_Status, bool) {
	switch s {
	case "draft":
		return .Draft, true
	case "open":
		return .Open, true
	case "fixed":
		return .Fixed, true
	case "verified":
		return .Verified, true
	case "reopened":
		return .Reopened, true
	}
	return .Draft, false
}

@(require_results)
status_filter_name :: #force_inline proc "contextless" (f: Status_Filter) -> string {
	return STATUS_FILTER_NAMES[f]
}

@(require_results)
parse_status_filter :: proc "contextless" (s: string) -> (Status_Filter, bool) {
	switch s {
	case "actionable":
		return .Actionable, true
	case "all":
		return .All, true
	case "draft":
		return .Draft, true
	case "open":
		return .Open, true
	case "fixed":
		return .Fixed, true
	case "verified":
		return .Verified, true
	case "reopened":
		return .Reopened, true
	}
	return .Actionable, false
}

@(require_results)
status_filter_matches :: #force_inline proc "contextless" (
	filter: Status_Filter,
	status: Report_Status,
) -> bool {
	switch filter {
	case .Actionable:
		return status == .Open || status == .Reopened
	case .All:
		return true
	case .Draft:
		return status == .Draft
	case .Open:
		return status == .Open
	case .Fixed:
		return status == .Fixed
	case .Verified:
		return status == .Verified
	case .Reopened:
		return status == .Reopened
	}
	return false
}

@(require_results)
binary_fix_status_name :: #force_inline proc "contextless" (s: Binary_Fix_Status) -> string {
	return BINARY_FIX_STATUS_NAMES[s]
}

@(require_results)
report_status_label :: #force_inline proc "contextless" (s: Report_Status) -> string {
	switch s {
	case .Draft:
		return ""
	case .Open:
		return STATUS_LABEL_OPEN
	case .Fixed:
		return STATUS_LABEL_FIXED
	case .Verified:
		return STATUS_LABEL_VERIFIED
	case .Reopened:
		return STATUS_LABEL_REOPENED
	}
	return ""
}

// =============================================================================
// Error Construction & Destruction
// =============================================================================

@(require_results)
report_err_ok :: #force_inline proc "contextless" (err: Report_Error) -> bool {
	return err.kind == .None
}

@(require_results)
report_err_make :: proc(
	kind: Report_Error_Kind,
	message: string,
	hint: string = "",
	allocator: mem.Allocator = context.allocator,
) -> Report_Error {
	if kind == .None {
		return {}
	}
	msg_copy := _clone_str_or_empty(message, allocator)
	hint_copy := _clone_str_or_empty(hint, allocator)
	return Report_Error{
		kind      = kind,
		message   = msg_copy,
		hint      = hint_copy,
		allocator = allocator,
	}
}

@(require_results)
report_err_makef :: proc(
	kind: Report_Error_Kind,
	hint: string,
	allocator: mem.Allocator,
	format: string,
	args: ..any,
) -> Report_Error {
	if kind == .None {
		return {}
	}
	msg := fmt.aprintf(format, ..args, allocator = allocator)
	hint_copy := _clone_str_or_empty(hint, allocator)
	return Report_Error{
		kind      = kind,
		message   = msg,
		hint      = hint_copy,
		allocator = allocator,
	}
}

report_error_destroy :: proc(err: ^Report_Error) {
	if err == nil {
		return
	}
	if err.allocator.procedure != nil {
		if len(err.message) > 0 {
			delete(err.message, err.allocator)
		}
		if len(err.hint) > 0 {
			delete(err.hint, err.allocator)
		}
	}
	err^ = {}
}

// =============================================================================
// Struct Cloners & Destructors
// =============================================================================

user_config_destroy :: proc(cfg: ^User_Config) {
	if cfg == nil {
		return
	}
	if cfg.allocator.procedure != nil {
		_delete_str(cfg.github_repo, cfg.allocator)
		_delete_str(cfg.label, cfg.allocator)
		_delete_str(cfg.local_dir, cfg.allocator)
		_delete_str(cfg.resolved_local_dir, cfg.allocator)
		_delete_str(cfg.config_path, cfg.allocator)
	}
	cfg^ = {}
}

@(require_results)
report_meta_clone :: proc(src: ^Report_Meta, allocator: mem.Allocator) -> Report_Meta {
	if src == nil {
		return Report_Meta{allocator = allocator}
	}
	return Report_Meta{
		report_id         = _clone_str_or_empty(src.report_id, allocator),
		local_id          = _clone_str_or_empty(src.local_id, allocator),
		remote_id         = _clone_str_or_empty(src.remote_id, allocator),
		backend           = src.backend,
		status            = src.status,
		title             = _clone_str_or_empty(src.title, allocator),
		project           = _clone_str_or_empty(src.project, allocator),
		project_rev       = _clone_str_or_empty(src.project_rev, allocator),
		command           = _clone_str_or_empty(src.command, allocator),
		diag_code         = _clone_str_or_empty(src.diag_code, allocator),
		mimir_version     = _clone_str_or_empty(src.mimir_version, allocator),
		mimir_git_sha     = _clone_str_or_empty(src.mimir_git_sha, allocator),
		mimir_bin_sha256  = _clone_str_or_empty(src.mimir_bin_sha256, allocator),
		os_arch           = _clone_str_or_empty(src.os_arch, allocator),
		created_at        = _clone_str_or_empty(src.created_at, allocator),
		updated_at        = _clone_str_or_empty(src.updated_at, allocator),
		fixed_in_commit   = _clone_str_or_empty(src.fixed_in_commit, allocator),
		fixed_commit_time = _clone_str_or_empty(src.fixed_commit_time, allocator),
		fixed_at          = _clone_str_or_empty(src.fixed_at, allocator),
		fix_note          = _clone_str_or_empty(src.fix_note, allocator),
		allocator         = allocator,
	}
}

report_meta_destroy :: proc(meta: ^Report_Meta) {
	if meta == nil {
		return
	}
	if meta.allocator.procedure != nil {
		a := meta.allocator
		_delete_str(meta.report_id, a)
		_delete_str(meta.local_id, a)
		_delete_str(meta.remote_id, a)
		_delete_str(meta.title, a)
		_delete_str(meta.project, a)
		_delete_str(meta.project_rev, a)
		_delete_str(meta.command, a)
		_delete_str(meta.diag_code, a)
		_delete_str(meta.mimir_version, a)
		_delete_str(meta.mimir_git_sha, a)
		_delete_str(meta.mimir_bin_sha256, a)
		_delete_str(meta.os_arch, a)
		_delete_str(meta.created_at, a)
		_delete_str(meta.updated_at, a)
		_delete_str(meta.fixed_in_commit, a)
		_delete_str(meta.fixed_commit_time, a)
		_delete_str(meta.fixed_at, a)
		_delete_str(meta.fix_note, a)
	}
	meta^ = {}
}

report_doc_destroy :: proc(doc: ^Report_Doc) {
	if doc == nil {
		return
	}
	report_meta_destroy(&doc.meta)
	if doc.allocator.procedure != nil {
		_delete_str(doc.body, doc.allocator)
		_delete_str(doc.file_path, doc.allocator)
	}
	doc^ = {}
}

report_docs_destroy :: proc(docs: []Report_Doc, allocator: mem.Allocator) {
	for i in 0 ..< len(docs) {
		report_doc_destroy(&docs[i])
	}
	if len(docs) > 0 {
		delete(docs, allocator)
	}
}

remote_issue_destroy :: proc(issue: ^Remote_Issue) {
	if issue == nil {
		return
	}
	report_meta_destroy(&issue.meta)
	if issue.allocator.procedure != nil {
		a := issue.allocator
		_delete_str(issue.remote_id, a)
		_delete_str(issue.url, a)
		_delete_str(issue.state, a)
		_delete_str(issue.body, a)
		for lbl in issue.labels {
			_delete_str(lbl, a)
		}
		if len(issue.labels) > 0 {
			delete(issue.labels, a)
		}
	}
	issue^ = {}
}

remote_issues_destroy :: proc(issues: []Remote_Issue, allocator: mem.Allocator) {
	for i in 0 ..< len(issues) {
		remote_issue_destroy(&issues[i])
	}
	if len(issues) > 0 {
		delete(issues, allocator)
	}
}

event_marker_destroy :: proc(ev: ^Event_Marker) {
	if ev == nil {
		return
	}
	if ev.allocator.procedure != nil {
		a := ev.allocator
		_delete_str(ev.commit, a)
		_delete_str(ev.commit_time, a)
		_delete_str(ev.at, a)
		_delete_str(ev.note, a)
		_delete_str(ev.mimir_version, a)
		_delete_str(ev.mimir_git_sha, a)
		_delete_str(ev.mimir_bin_sha256, a)
		_delete_str(ev.os_arch, a)
	}
	ev^ = {}
}

env_info_destroy :: proc(info: ^Env_Info) {
	if info == nil {
		return
	}
	if info.allocator.procedure != nil {
		a := info.allocator
		_delete_str(info.project, a)
		_delete_str(info.project_rev, a)
		_delete_str(info.mimir_version, a)
		_delete_str(info.mimir_git_sha, a)
		_delete_str(info.mimir_bin_sha256, a)
		_delete_str(info.os_arch, a)
		_delete_str(info.now_rfc3339, a)
	}
	info^ = {}
}

repro_result_destroy :: proc(res: ^Repro_Result) {
	if res == nil {
		return
	}
	if res.allocator.procedure != nil {
		_delete_str(res.stdout, res.allocator)
		_delete_str(res.stderr, res.allocator)
	}
	res^ = {}
}

gh_exec_result_destroy :: proc(res: ^Gh_Exec_Result) {
	if res == nil {
		return
	}
	if res.allocator.procedure != nil {
		_delete_str(res.stdout, res.allocator)
		_delete_str(res.stderr, res.allocator)
		_delete_str(res.err_msg, res.allocator)
	}
	res^ = {}
}

push_result_destroy :: proc(res: ^Push_Result) {
	if res == nil {
		return
	}
	if res.allocator.procedure != nil {
		_delete_str(res.remote_id, res.allocator)
		_delete_str(res.url, res.allocator)
	}
	res^ = {}
}

// =============================================================================
// Internal String Allocation Helpers
// =============================================================================

@(private = "package", require_results)
_clone_str_or_empty :: proc(s: string, allocator: mem.Allocator) -> string {
	if len(s) == 0 {
		return ""
	}
	out, err := strings.clone(s, allocator)
	if err != .None {
		return ""
	}
	return out
}

@(private = "package")
_delete_str :: #force_inline proc(s: string, allocator: mem.Allocator) {
	if len(s) > 0 {
		delete(s, allocator)
	}
}

@(private = "package")
_replace_str :: proc(slot: ^string, value: string, allocator: mem.Allocator) {
	if slot == nil {
		return
	}
	old := slot^
	slot^ = _clone_str_or_empty(value, allocator)
	_delete_str(old, allocator)
}
