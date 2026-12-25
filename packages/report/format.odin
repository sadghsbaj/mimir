#+vet explicit-allocators
package mimir_report

import "core:fmt"
import "core:mem"
import "core:strings"
import "mimir:arena"
import mjson "../json"
import toml "../toml"

MARKER_REPORT_PREFIX  :: "<!-- mimir-report:v1 "
MARKER_RESOLVE_PREFIX :: "<!-- mimir-report-resolve:v1 "
MARKER_VERIFY_PREFIX  :: "<!-- mimir-report-verify:v1 "
MARKER_REOPEN_PREFIX  :: "<!-- mimir-report-reopen:v1 "
MARKER_SUFFIX         :: " -->"

// =============================================================================
// TOML Frontmatter Markdown Parse & Serialize
// =============================================================================

// Parse TOML frontmatter delimited by line-0 "+++" and the FIRST closing "+++" line.
// Tolerates UTF-8 BOM and CRLF. Never splits on "+++" appearing inside the body.
@(require_results)
parse_report_markdown :: proc(
	raw: string,
	allocator: mem.Allocator,
) -> (
	meta: Report_Meta,
	body: string,
	err: Report_Error,
) {
	if len(raw) > MAX_REPORT_FILE_BYTES {
		return {}, "", report_err_make(
			.Invalid_Format,
			"report file exceeds maximum supported size (128 KiB)",
			"",
			allocator,
		)
	}

	src := raw
	if len(src) >= 3 && src[0] == 0xef && src[1] == 0xbb && src[2] == 0xbf {
		src = src[3:]
	}

	line0, rest0, ok0 := _next_line(src)
	if !ok0 || _strip_trailing_cr(line0) != "+++" {
		return {}, "", report_err_make(
			.Invalid_Format,
			"missing opening TOML frontmatter delimiter '+++' on line 1",
			"report files must start with a '+++' frontmatter block",
			allocator,
		)
	}

	fm_start := len(src) - len(rest0)
	cursor := rest0
	fm_end := -1
	body_slice := ""

	for len(cursor) > 0 {
		line_start := len(src) - len(cursor)
		line, next_rest, ok := _next_line(cursor)
		if !ok {
			break
		}
		if _strip_trailing_cr(line) == "+++" {
			fm_end = line_start
			body_slice = next_rest
			break
		}
		cursor = next_rest
	}

	if fm_end < 0 {
		return {}, "", report_err_make(
			.Invalid_Format,
			"unterminated TOML frontmatter: missing closing '+++' line",
			"",
			allocator,
		)
	}

	if len(body_slice) > MAX_REPORT_BODY_BYTES {
		return {}, "", report_err_make(
			.Invalid_Format,
			"report markdown body exceeds 64 KiB limit",
			"",
			allocator,
		)
	}

	fm_text := src[fm_start:fm_end]

	parse_arena: arena.Arena
	if arena.init(&parse_arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 256 * mem.Kilobyte,
		commit_size  = 16 * mem.Kilobyte,
	}) != nil {
		return {}, "", report_err_make(.IO_Error, "failed to initialize TOML parse arena", "", allocator)
	}
	defer arena.destroy(&parse_arena)

	parsed := toml.parse_string(&parse_arena, fm_text)
	if parsed.has_errors || parsed.doc == nil || parsed.doc.root == nil {
		return {}, "", report_err_make(
			.Invalid_Format,
			"invalid TOML frontmatter syntax",
			"ensure all frontmatter strings are properly quoted and escaped",
			allocator,
		)
	}

	root := parsed.doc.root
	out_meta := Report_Meta{
		backend   = .Local,
		status    = .Draft,
		allocator = allocator,
	}

	if s, ok := toml.table_get_string(root, "report_id"); ok {
		out_meta.report_id = _clone_str_or_empty(s, allocator)
	}
	if s, ok := toml.table_get_string(root, "local_id"); ok {
		out_meta.local_id = _clone_str_or_empty(s, allocator)
	}
	if s, ok := toml.table_get_string(root, "remote_id"); ok {
		out_meta.remote_id = _clone_str_or_empty(s, allocator)
	}
	if s, ok := toml.table_get_string(root, "backend"); ok && len(s) > 0 {
		bk, bk_ok := parse_backend_kind(s)
		if !bk_ok {
			report_meta_destroy(&out_meta)
			return {}, "", report_err_makef(.Invalid_Format, "", allocator, "invalid frontmatter backend '%s'", s)
		}
		out_meta.backend = bk
	}
	if s, ok := toml.table_get_string(root, "status"); ok && len(s) > 0 {
		st, st_ok := parse_report_status(s)
		if !st_ok {
			report_meta_destroy(&out_meta)
			return {}, "", report_err_makef(.Invalid_Format, "", allocator, "invalid frontmatter status '%s'", s)
		}
		out_meta.status = st
	}
	if s, ok := toml.table_get_string(root, "title"); ok {
		out_meta.title = _clone_str_or_empty(s, allocator)
	}
	if s, ok := toml.table_get_string(root, "project"); ok {
		out_meta.project = _clone_str_or_empty(s, allocator)
	}
	if s, ok := toml.table_get_string(root, "project_rev"); ok {
		out_meta.project_rev = _clone_str_or_empty(s, allocator)
	}
	if s, ok := toml.table_get_string(root, "command"); ok {
		out_meta.command = _clone_str_or_empty(s, allocator)
	}
	if s, ok := toml.table_get_string(root, "diag_code"); ok {
		out_meta.diag_code = _clone_str_or_empty(s, allocator)
	}
	if s, ok := toml.table_get_string(root, "mimir_version"); ok {
		out_meta.mimir_version = _clone_str_or_empty(s, allocator)
	}
	if s, ok := toml.table_get_string(root, "mimir_git_sha"); ok {
		out_meta.mimir_git_sha = _clone_str_or_empty(s, allocator)
	}
	if s, ok := toml.table_get_string(root, "mimir_bin_sha256"); ok {
		out_meta.mimir_bin_sha256 = _clone_str_or_empty(s, allocator)
	}
	if s, ok := toml.table_get_string(root, "os_arch"); ok {
		out_meta.os_arch = _clone_str_or_empty(s, allocator)
	}
	if s, ok := toml.table_get_string(root, "created_at"); ok {
		out_meta.created_at = _clone_str_or_empty(s, allocator)
	}
	if s, ok := toml.table_get_string(root, "updated_at"); ok {
		out_meta.updated_at = _clone_str_or_empty(s, allocator)
	}
	if s, ok := toml.table_get_string(root, "fixed_in_commit"); ok {
		out_meta.fixed_in_commit = _clone_str_or_empty(s, allocator)
	}
	if s, ok := toml.table_get_string(root, "fixed_commit_time"); ok {
		out_meta.fixed_commit_time = _clone_str_or_empty(s, allocator)
	}
	if s, ok := toml.table_get_string(root, "fixed_at"); ok {
		out_meta.fixed_at = _clone_str_or_empty(s, allocator)
	}
	if s, ok := toml.table_get_string(root, "fix_note"); ok {
		out_meta.fix_note = _clone_str_or_empty(s, allocator)
	}

	out_body := _clone_str_or_empty(body_slice, allocator)
	return out_meta, out_body, {}
}

// Serialize Report_Meta and markdown body into canonical TOML-frontmatter markdown.
// Escapes every frontmatter string strictly to prevent TOML injection.
@(require_results)
serialize_report_markdown :: proc(
	meta: ^Report_Meta,
	body: string,
	allocator: mem.Allocator,
) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)

	strings.write_string(&sb, "+++\n")
	if meta != nil {
		_write_toml_kv(&sb, "report_id", meta.report_id)
		_write_toml_kv(&sb, "local_id", meta.local_id)
		_write_toml_kv(&sb, "remote_id", meta.remote_id)
		_write_toml_kv(&sb, "backend", backend_kind_name(meta.backend))
		_write_toml_kv(&sb, "status", report_status_name(meta.status))
		_write_toml_kv(&sb, "title", meta.title)
		_write_toml_kv(&sb, "project", meta.project)
		_write_toml_kv(&sb, "project_rev", meta.project_rev)
		_write_toml_kv(&sb, "command", meta.command)
		_write_toml_kv(&sb, "diag_code", meta.diag_code)
		_write_toml_kv(&sb, "mimir_version", meta.mimir_version)
		_write_toml_kv(&sb, "mimir_git_sha", meta.mimir_git_sha)
		_write_toml_kv(&sb, "mimir_bin_sha256", meta.mimir_bin_sha256)
		_write_toml_kv(&sb, "os_arch", meta.os_arch)
		_write_toml_kv(&sb, "created_at", meta.created_at)
		_write_toml_kv(&sb, "updated_at", meta.updated_at)
		_write_toml_kv(&sb, "fixed_in_commit", meta.fixed_in_commit)
		_write_toml_kv(&sb, "fixed_commit_time", meta.fixed_commit_time)
		_write_toml_kv(&sb, "fixed_at", meta.fixed_at)
		_write_toml_kv(&sb, "fix_note", meta.fix_note)
	}
	strings.write_string(&sb, "+++\n")
	strings.write_string(&sb, body)

	return strings.to_string(sb)
}

// Write a TOML basic string with strict escaping for \, ", \b, \t, \n, \f, \r, and control bytes < 0x20 / 0x7f.
write_toml_escaped_string :: proc(sb: ^strings.Builder, s: string) {
	strings.write_byte(sb, '"')
	for i in 0 ..< len(s) {
		c := s[i]
		switch c {
		case '\\':
			strings.write_string(sb, "\\\\")
		case '"':
			strings.write_string(sb, "\\\"")
		case '\b':
			strings.write_string(sb, "\\b")
		case '\t':
			strings.write_string(sb, "\\t")
		case '\n':
			strings.write_string(sb, "\\n")
		case '\f':
			strings.write_string(sb, "\\f")
		case '\r':
			strings.write_string(sb, "\\r")
		case:
			if c < 0x20 || c == 0x7f {
				_write_u00xx(sb, c)
			} else {
				strings.write_byte(sb, c)
			}
		}
	}
	strings.write_byte(sb, '"')
}

// =============================================================================
// Templates & Slugification
// =============================================================================

@(require_results)
build_default_report_body :: proc(
	cmd: string,
	repro: string,
	expected: string,
	observed: string,
	workaround: string,
	allocator: mem.Allocator,
) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)

	strings.write_string(&sb, "\n## Reproduce\n\n```bash\n")
	if len(repro) > 0 {
		strings.write_string(&sb, repro)
		if repro[len(repro) - 1] != '\n' {
			strings.write_byte(&sb, '\n')
		}
	} else if len(cmd) > 0 {
		strings.write_string(&sb, cmd)
		if cmd[len(cmd) - 1] != '\n' {
			strings.write_byte(&sb, '\n')
		}
	} else {
		strings.write_string(&sb, "# Minimal command that exits non-zero while buggy and 0 when fixed\n")
	}
	strings.write_string(&sb, "```\n\n## Expected\n\n")
	if len(expected) > 0 {
		strings.write_string(&sb, expected)
		if expected[len(expected) - 1] != '\n' {
			strings.write_byte(&sb, '\n')
		}
	} else {
		strings.write_string(&sb, "- Describe expected behavior or diagnostic output.\n")
	}

	strings.write_string(&sb, "\n## Observed\n\n")
	if len(observed) > 0 {
		strings.write_string(&sb, observed)
		if observed[len(observed) - 1] != '\n' {
			strings.write_byte(&sb, '\n')
		}
	} else {
		strings.write_string(&sb, "- Paste minimal error output or failing diagnostic.\n")
	}

	if len(workaround) > 0 {
		strings.write_string(&sb, "\n## Workaround\n\n")
		strings.write_string(&sb, workaround)
		if workaround[len(workaround) - 1] != '\n' {
			strings.write_byte(&sb, '\n')
		}
	}

	return strings.to_string(sb)
}

@(require_results)
render_template_markdown :: proc(allocator: mem.Allocator) -> string {
	tmpl :: `+++
report_id = ""
local_id = "0000"
remote_id = ""
backend = "local"
status = "draft"
title = "Short imperative bug summary"
project = ""
project_rev = ""
command = ""
diag_code = ""
mimir_version = "0.1.0"
mimir_git_sha = ""
mimir_bin_sha256 = ""
os_arch = ""
created_at = ""
updated_at = ""
fixed_in_commit = ""
fixed_commit_time = ""
fixed_at = ""
fix_note = ""
+++

## Reproduce

<!-- Keep exactly ONE bash/sh fenced block under ## Reproduce for 'mimir report verify --run-repro'. -->
` + "```bash" + `
mimir check src/example.ts
` + "```" + `

## Expected

- Expected exit code or diagnostic.

## Observed

- Observed error or incorrect diagnostic.

## Workaround

- Optional temporary workaround.
`
	return _clone_str_or_empty(tmpl, allocator)
}

// Convert title to a strictly safe filename slug: [a-z0-9-], 1..48 chars, no leading '.' or '-', fallback "report".
@(require_results)
slugify_title :: proc(title: string, allocator: mem.Allocator) -> string {
	buf: [48]u8
	out_len := 0
	prev_dash := true

	for i in 0 ..< len(title) {
		if out_len >= 48 {
			break
		}
		c := title[i]
		if c >= 'A' && c <= 'Z' {
			c = c + ('a' - 'A')
		}
		is_alnum := (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9')
		if is_alnum {
			buf[out_len] = c
			out_len += 1
			prev_dash = false
		} else if !prev_dash && out_len < 48 {
			buf[out_len] = '-'
			out_len += 1
			prev_dash = true
		}
	}

	for out_len > 0 && buf[out_len - 1] == '-' {
		out_len -= 1
	}

	if out_len == 0 {
		return _clone_str_or_empty("report", allocator)
	}
	return _clone_str_or_empty(string(buf[:out_len]), allocator)
}

// =============================================================================
// Strict Repro Script Extractor (P0 Security)
// =============================================================================

// Extract a SINGLE unambiguous ```bash or ```sh fenced block strictly under
// ## Reproduce / ## Repro / ## Reproduction.
// Refuses plain ``` fences, empty blocks, unclosed fences, or multiple bash/sh blocks.
@(require_results)
extract_repro_bash_block :: proc(body: string) -> (script: string, err_msg: string, ok: bool) {
	in_repro_section := false
	in_fence := false
	fence_is_shell := false
	block_start := 0
	found_count := 0
	found_script := ""

	cursor := body
	for len(cursor) > 0 {
		line_offset := len(body) - len(cursor)
		line, next_rest, has_line := _next_line(cursor)
		if !has_line {
			break
		}
		clean_line := _strip_trailing_cr(line)
		trimmed := _trim_ascii_ws(clean_line)

		if !in_fence {
			// Track markdown headings only outside fenced blocks.
			if len(trimmed) >= 2 && trimmed[0] == '#' {
				if _is_repro_heading(trimmed) {
					in_repro_section = true
					cursor = next_rest
					continue
				} else if _is_level_1_or_2_heading(trimmed) {
					in_repro_section = false
					cursor = next_rest
					continue
				}
			}

			if strings.has_prefix(clean_line, "```") {
				info := _trim_ascii_ws(clean_line[3:])
				in_fence = true
				fence_is_shell = false
				if in_repro_section {
					if len(info) == 0 {
						return "", "plain ``` code fence under ## Reproduce is refused; specify ```bash or ```sh", false
					}
					if info == "bash" || info == "sh" {
						fence_is_shell = true
						block_start = len(body) - len(next_rest)
					}
				}
			}
		} else {
			if _is_closing_fence(clean_line) {
				if in_repro_section && fence_is_shell {
					block_slice := body[block_start:line_offset]
					if len(_trim_ascii_ws(block_slice)) == 0 {
						return "", "repro bash/sh block under ## Reproduce is empty", false
					}
					found_count += 1
					if found_count > 1 {
						return "", "multiple bash/sh code blocks found under ## Reproduce; expected exactly one", false
					}
					found_script = block_slice
				}
				in_fence = false
				fence_is_shell = false
			}
		}

		cursor = next_rest
	}

	if in_fence && in_repro_section && fence_is_shell {
		return "", "unclosed bash/sh code fence under ## Reproduce", false
	}
	if found_count == 0 {
		return "", "no ```bash or ```sh code block found under ## Reproduce", false
	}
	return found_script, "", true
}

// =============================================================================
// High-Confidence Secret Scanner
// =============================================================================

// Detect common high-confidence secrets before pushing a report to a remote backend.
@(require_results)
scan_for_secrets :: proc "contextless" (text: string) -> (match_kind: string, found: bool) {
	n := len(text)
	for i := 0; i < n; i += 1 {
		c := text[i]
		switch c {
		case 'g':
			// GitHub classic personal access token: ghp_<12+ alnum>
			if i + 16 <= n && text[i:i + 4] == "ghp_" && _is_token_boundary_before(text, i) {
				run := _count_alnum_underscore(text[i + 4:])
				if run >= 12 {
					return "github_token", true
				}
			}
			// GitHub fine-grained PAT: github_pat_<16+ alnum/underscore>
			if i + 27 <= n && text[i:i + 11] == "github_pat_" && _is_token_boundary_before(text, i) {
				run := _count_alnum_underscore(text[i + 11:])
				if run >= 16 {
					return "github_pat", true
				}
			}
		case 'A':
			// AWS access key ID: AKIA[0-9A-Z]{16}
			if i + 20 <= n && text[i:i + 4] == "AKIA" && _is_token_boundary_before(text, i) {
				all_upper_alnum := true
				for j in 4 ..< 20 {
					ch := text[i + j]
					if !((ch >= '0' && ch <= '9') || (ch >= 'A' && ch <= 'Z')) {
						all_upper_alnum = false
						break
					}
				}
				if all_upper_alnum && _is_token_boundary_after(text, i + 20) {
					return "aws_access_key", true
				}
			}
		case '-':
			// PEM private key header: -----BEGIN ... PRIVATE KEY-----
			if i + 26 <= n && text[i:i + 11] == "-----BEGIN " {
				limit := i + 72
				if limit > n {
					limit = n
				}
				window := text[i + 11:limit]
				if _contains_private_key_end_on_line(window) {
					return "private_key", true
				}
			}
		case 's':
			// API secret key: sk-[A-Za-z0-9_-]{20,} with >= 16 alphanumeric chars
			// (catches sk-..., sk-proj-..., sk-ant-... without false-positiving on dashed prose).
			if i + 23 <= n && text[i:i + 3] == "sk-" && _is_token_boundary_before(text, i) {
				total_len, alnum_count := _count_secret_token_chars(text[i + 3:])
				if total_len >= 20 && alnum_count >= 16 {
					return "api_secret_key", true
				}
			}
		}
	}
	return "", false
}

// =============================================================================
// HTML-Safe JSON String Escaping & Structured Markers
// =============================================================================

// Write an RFC 8259 JSON string, additionally escaping <, >, and & as \u003c/\u003e/\u0026
// so "-->" or "<!--" can never break out of an HTML comment marker.
write_html_safe_json_string :: proc(sb: ^strings.Builder, s: string) {
	strings.write_byte(sb, '"')
	for i in 0 ..< len(s) {
		c := s[i]
		switch c {
		case '\\':
			strings.write_string(sb, "\\\\")
		case '"':
			strings.write_string(sb, "\\\"")
		case '\b':
			strings.write_string(sb, "\\b")
		case '\t':
			strings.write_string(sb, "\\t")
		case '\n':
			strings.write_string(sb, "\\n")
		case '\f':
			strings.write_string(sb, "\\f")
		case '\r':
			strings.write_string(sb, "\\r")
		case '<':
			strings.write_string(sb, "\\u003c")
		case '>':
			strings.write_string(sb, "\\u003e")
		case '&':
			strings.write_string(sb, "\\u0026")
		case:
			if c < 0x20 || c == 0x7f {
				_write_u00xx(sb, c)
			} else {
				strings.write_byte(sb, c)
			}
		}
	}
	strings.write_byte(sb, '"')
}

// Format a GitHub issue body with prepended structured HTML comment marker.
@(require_results)
format_issue_body_with_marker :: proc(doc: ^Report_Doc, allocator: mem.Allocator) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)

	strings.write_string(&sb, MARKER_REPORT_PREFIX)
	strings.write_byte(&sb, '{')
	if doc != nil {
		m := &doc.meta
		_write_json_kv_str(&sb, "report_id", m.report_id, true)
		_write_json_kv_str(&sb, "local_id", m.local_id, false)
		_write_json_kv_str(&sb, "status", report_status_name(m.status), false)
		_write_json_kv_str(&sb, "title", m.title, false)
		_write_json_kv_str(&sb, "project", m.project, false)
		_write_json_kv_str(&sb, "project_rev", m.project_rev, false)
		_write_json_kv_str(&sb, "command", m.command, false)
		_write_json_kv_str(&sb, "diag_code", m.diag_code, false)
		_write_json_kv_str(&sb, "mimir_version", m.mimir_version, false)
		_write_json_kv_str(&sb, "mimir_git_sha", m.mimir_git_sha, false)
		_write_json_kv_str(&sb, "mimir_bin_sha256", m.mimir_bin_sha256, false)
		_write_json_kv_str(&sb, "os_arch", m.os_arch, false)
		_write_json_kv_str(&sb, "created_at", m.created_at, false)
		_write_json_kv_str(&sb, "updated_at", m.updated_at, false)
		if len(m.fixed_in_commit) > 0 {
			_write_json_kv_str(&sb, "fixed_in_commit", m.fixed_in_commit, false)
		}
		if len(m.fixed_commit_time) > 0 {
			_write_json_kv_str(&sb, "fixed_commit_time", m.fixed_commit_time, false)
		}
		if len(m.fixed_at) > 0 {
			_write_json_kv_str(&sb, "fixed_at", m.fixed_at, false)
		}
		if len(m.fix_note) > 0 {
			_write_json_kv_str(&sb, "fix_note", m.fix_note, false)
		}
	}
	strings.write_byte(&sb, '}')
	strings.write_string(&sb, MARKER_SUFFIX)
	strings.write_string(&sb, "\n\n")
	if doc != nil {
		strings.write_string(&sb, doc.body)
	}

	return strings.to_string(sb)
}

// Parse the <!-- mimir-report:v1 {...} --> marker from an issue body via packages/json.
@(require_results)
parse_issue_body_marker :: proc(
	body: string,
	allocator: mem.Allocator,
) -> (
	meta: Report_Meta,
	ok: bool,
) {
	payload, found := _extract_marker_json(body, MARKER_REPORT_PREFIX)
	if !found {
		return {}, false
	}

	parse_arena: arena.Arena
	if arena.init(&parse_arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 256 * mem.Kilobyte,
		commit_size  = 16 * mem.Kilobyte,
	}) != nil {
		return {}, false
	}
	defer arena.destroy(&parse_arena)

	parsed := mjson.parse_string(&parse_arena, payload)
	if parsed.has_errors || parsed.doc == nil || !parsed.doc.has_root {
		return {}, false
	}
	obj, obj_ok := mjson.value_object(&parsed.doc.root)
	if !obj_ok || obj == nil {
		return {}, false
	}

	out := Report_Meta{
		backend   = .Github,
		status    = .Open,
		allocator = allocator,
	}
	if s, sok := mjson.object_get_string(obj, "report_id"); sok {
		out.report_id = _clone_str_or_empty(s, allocator)
	}
	if s, sok := mjson.object_get_string(obj, "local_id"); sok {
		out.local_id = _clone_str_or_empty(s, allocator)
	}
	if s, sok := mjson.object_get_string(obj, "status"); sok {
		if st, st_ok := parse_report_status(s); st_ok {
			out.status = st
		}
	}
	if s, sok := mjson.object_get_string(obj, "title"); sok {
		out.title = _clone_str_or_empty(s, allocator)
	}
	if s, sok := mjson.object_get_string(obj, "project"); sok {
		out.project = _clone_str_or_empty(s, allocator)
	}
	if s, sok := mjson.object_get_string(obj, "project_rev"); sok {
		out.project_rev = _clone_str_or_empty(s, allocator)
	}
	if s, sok := mjson.object_get_string(obj, "command"); sok {
		out.command = _clone_str_or_empty(s, allocator)
	}
	if s, sok := mjson.object_get_string(obj, "diag_code"); sok {
		out.diag_code = _clone_str_or_empty(s, allocator)
	}
	if s, sok := mjson.object_get_string(obj, "mimir_version"); sok {
		out.mimir_version = _clone_str_or_empty(s, allocator)
	}
	if s, sok := mjson.object_get_string(obj, "mimir_git_sha"); sok {
		out.mimir_git_sha = _clone_str_or_empty(s, allocator)
	}
	if s, sok := mjson.object_get_string(obj, "mimir_bin_sha256"); sok {
		out.mimir_bin_sha256 = _clone_str_or_empty(s, allocator)
	}
	if s, sok := mjson.object_get_string(obj, "os_arch"); sok {
		out.os_arch = _clone_str_or_empty(s, allocator)
	}
	if s, sok := mjson.object_get_string(obj, "created_at"); sok {
		out.created_at = _clone_str_or_empty(s, allocator)
	}
	if s, sok := mjson.object_get_string(obj, "updated_at"); sok {
		out.updated_at = _clone_str_or_empty(s, allocator)
	}
	if s, sok := mjson.object_get_string(obj, "fixed_in_commit"); sok {
		out.fixed_in_commit = _clone_str_or_empty(s, allocator)
	}
	if s, sok := mjson.object_get_string(obj, "fixed_commit_time"); sok {
		out.fixed_commit_time = _clone_str_or_empty(s, allocator)
	}
	if s, sok := mjson.object_get_string(obj, "fixed_at"); sok {
		out.fixed_at = _clone_str_or_empty(s, allocator)
	}
	if s, sok := mjson.object_get_string(obj, "fix_note"); sok {
		out.fix_note = _clone_str_or_empty(s, allocator)
	}
	return out, true
}

@(require_results)
format_resolve_comment :: proc(
	commit: string,
	commit_time: string,
	fixed_at: string,
	note: string,
	allocator: mem.Allocator,
) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)

	strings.write_string(&sb, MARKER_RESOLVE_PREFIX)
	strings.write_byte(&sb, '{')
	_write_json_kv_str(&sb, "commit", commit, true)
	_write_json_kv_str(&sb, "commit_time", commit_time, false)
	_write_json_kv_str(&sb, "fixed_at", fixed_at, false)
	_write_json_kv_str(&sb, "note", note, false)
	strings.write_byte(&sb, '}')
	strings.write_string(&sb, MARKER_SUFFIX)
	strings.write_string(&sb, "\n\n**Resolved** in `")
	strings.write_string(&sb, commit)
	strings.write_string(&sb, "`")
	if len(fixed_at) > 0 {
		strings.write_string(&sb, " at ")
		strings.write_string(&sb, fixed_at)
	}
	strings.write_byte(&sb, '\n')
	if len(note) > 0 {
		strings.write_byte(&sb, '\n')
		strings.write_string(&sb, note)
		strings.write_byte(&sb, '\n')
	}

	return strings.to_string(sb)
}

@(require_results)
format_verify_comment :: proc(
	note: string,
	repro_ran: bool,
	repro_exit: int,
	env: ^Env_Info,
	allocator: mem.Allocator,
) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)

	at := env.now_rfc3339 if env != nil else ""
	ver := env.mimir_version if env != nil else ""
	sha := env.mimir_git_sha if env != nil else ""
	bin_sha := env.mimir_bin_sha256 if env != nil else ""
	os_arch := env.os_arch if env != nil else ""

	strings.write_string(&sb, MARKER_VERIFY_PREFIX)
	strings.write_byte(&sb, '{')
	_write_json_kv_str(&sb, "at", at, true)
	_write_json_kv_str(&sb, "note", note, false)
	strings.write_string(&sb, ",\"repro_ran\":")
	strings.write_string(&sb, "true" if repro_ran else "false")
	strings.write_string(&sb, ",\"repro_exit\":")
	fmt.sbprintf(&sb, "%d", repro_exit)
	_write_json_kv_str(&sb, "mimir_version", ver, false)
	_write_json_kv_str(&sb, "mimir_git_sha", sha, false)
	_write_json_kv_str(&sb, "mimir_bin_sha256", bin_sha, false)
	_write_json_kv_str(&sb, "os_arch", os_arch, false)
	strings.write_byte(&sb, '}')
	strings.write_string(&sb, MARKER_SUFFIX)
	strings.write_string(&sb, "\n\n**Verified** fix")
	if repro_ran {
		fmt.sbprintf(&sb, " (repro exit=%d)", repro_exit)
	}
	if len(sha) > 0 {
		strings.write_string(&sb, " on `")
		strings.write_string(&sb, sha)
		strings.write_string(&sb, "`")
	}
	strings.write_byte(&sb, '\n')
	if len(note) > 0 {
		strings.write_byte(&sb, '\n')
		strings.write_string(&sb, note)
		strings.write_byte(&sb, '\n')
	}

	return strings.to_string(sb)
}

@(require_results)
format_reopen_comment :: proc(
	note: string,
	env: ^Env_Info,
	allocator: mem.Allocator,
) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)

	at := env.now_rfc3339 if env != nil else ""
	ver := env.mimir_version if env != nil else ""
	sha := env.mimir_git_sha if env != nil else ""
	bin_sha := env.mimir_bin_sha256 if env != nil else ""
	os_arch := env.os_arch if env != nil else ""

	strings.write_string(&sb, MARKER_REOPEN_PREFIX)
	strings.write_byte(&sb, '{')
	_write_json_kv_str(&sb, "at", at, true)
	_write_json_kv_str(&sb, "note", note, false)
	_write_json_kv_str(&sb, "mimir_version", ver, false)
	_write_json_kv_str(&sb, "mimir_git_sha", sha, false)
	_write_json_kv_str(&sb, "mimir_bin_sha256", bin_sha, false)
	_write_json_kv_str(&sb, "os_arch", os_arch, false)
	strings.write_byte(&sb, '}')
	strings.write_string(&sb, MARKER_SUFFIX)
	strings.write_string(&sb, "\n\n**Reopened** report")
	if len(sha) > 0 {
		strings.write_string(&sb, " on `")
		strings.write_string(&sb, sha)
		strings.write_string(&sb, "`")
	}
	strings.write_byte(&sb, '\n')
	if len(note) > 0 {
		strings.write_byte(&sb, '\n')
		strings.write_string(&sb, note)
		strings.write_byte(&sb, '\n')
	}

	return strings.to_string(sb)
}

// Scan comments in reverse order so the newest resolve/verify/reopen marker wins.
@(require_results)
parse_latest_event_marker :: proc(
	comments: []string,
	allocator: mem.Allocator,
) -> (
	ev: Event_Marker,
	ok: bool,
) {
	#reverse for comment in comments {
		if parsed, parsed_ok := parse_event_marker(comment, allocator); parsed_ok {
			return parsed, true
		}
	}
	return {}, false
}

// Parse a single resolve/verify/reopen event marker anchored at the start of a comment.
@(require_results)
parse_event_marker :: proc(
	comment: string,
	allocator: mem.Allocator,
) -> (
	ev: Event_Marker,
	ok: bool,
) {
	trimmed := strings.trim_left_space(comment)
	kind := Event_Kind.None
	payload := ""

	if p, found := _extract_leading_marker_json(trimmed, MARKER_RESOLVE_PREFIX); found {
		kind = .Resolve
		payload = p
	} else if p2, found2 := _extract_leading_marker_json(trimmed, MARKER_VERIFY_PREFIX); found2 {
		kind = .Verify
		payload = p2
	} else if p3, found3 := _extract_leading_marker_json(trimmed, MARKER_REOPEN_PREFIX); found3 {
		kind = .Reopen
		payload = p3
	} else {
		return {}, false
	}

	parse_arena: arena.Arena
	if arena.init(&parse_arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 128 * mem.Kilobyte,
		commit_size  = 16 * mem.Kilobyte,
	}) != nil {
		return {}, false
	}
	defer arena.destroy(&parse_arena)

	parsed := mjson.parse_string(&parse_arena, payload)
	if parsed.has_errors || parsed.doc == nil || !parsed.doc.has_root {
		return {}, false
	}
	obj, obj_ok := mjson.value_object(&parsed.doc.root)
	if !obj_ok || obj == nil {
		return {}, false
	}

	out := Event_Marker{
		kind      = kind,
		allocator = allocator,
	}
	if s, sok := mjson.object_get_string(obj, "commit"); sok {
		out.commit = _clone_str_or_empty(s, allocator)
	}
	if s, sok := mjson.object_get_string(obj, "commit_time"); sok {
		out.commit_time = _clone_str_or_empty(s, allocator)
	}
	if s, sok := mjson.object_get_string(obj, "fixed_at"); sok {
		out.at = _clone_str_or_empty(s, allocator)
	} else if s2, sok2 := mjson.object_get_string(obj, "at"); sok2 {
		out.at = _clone_str_or_empty(s2, allocator)
	}
	if s, sok := mjson.object_get_string(obj, "note"); sok {
		out.note = _clone_str_or_empty(s, allocator)
	}
	if b, bok := mjson.object_get_bool(obj, "repro_ran"); bok {
		out.repro_ran = b
	}
	if iv, iok := mjson.object_get_int(obj, "repro_exit"); iok {
		out.repro_exit = int(iv)
	}
	if s, sok := mjson.object_get_string(obj, "mimir_version"); sok {
		out.mimir_version = _clone_str_or_empty(s, allocator)
	}
	if s, sok := mjson.object_get_string(obj, "mimir_git_sha"); sok {
		out.mimir_git_sha = _clone_str_or_empty(s, allocator)
	}
	if s, sok := mjson.object_get_string(obj, "mimir_bin_sha256"); sok {
		out.mimir_bin_sha256 = _clone_str_or_empty(s, allocator)
	}
	if s, sok := mjson.object_get_string(obj, "os_arch"); sok {
		out.os_arch = _clone_str_or_empty(s, allocator)
	}
	return out, true
}

// =============================================================================
// Internal Helpers
// =============================================================================

@(private = "file")
_write_toml_kv :: proc(sb: ^strings.Builder, key, value: string) {
	strings.write_string(sb, key)
	strings.write_string(sb, " = ")
	write_toml_escaped_string(sb, value)
	strings.write_byte(sb, '\n')
}

@(private = "file")
_write_json_kv_str :: proc(sb: ^strings.Builder, key, value: string, first: bool) {
	if !first {
		strings.write_byte(sb, ',')
	}
	write_html_safe_json_string(sb, key)
	strings.write_byte(sb, ':')
	write_html_safe_json_string(sb, value)
}

@(private = "file")
_write_u00xx :: proc(sb: ^strings.Builder, b: u8) {
	hex := "0123456789abcdef"
	strings.write_string(sb, "\\u00")
	strings.write_byte(sb, hex[(b >> 4) & 0x0f])
	strings.write_byte(sb, hex[b & 0x0f])
}

@(private = "file", require_results)
_next_line :: proc "contextless" (s: string) -> (line: string, rest: string, ok: bool) {
	if len(s) == 0 {
		return "", "", false
	}
	for i in 0 ..< len(s) {
		if s[i] == '\n' {
			return s[:i], s[i + 1:], true
		}
	}
	return s, "", true
}

@(private = "file", require_results)
_strip_trailing_cr :: proc "contextless" (s: string) -> string {
	if len(s) > 0 && s[len(s) - 1] == '\r' {
		return s[:len(s) - 1]
	}
	return s
}

@(private = "file", require_results)
_is_repro_heading :: proc "contextless" (trimmed: string) -> bool {
	if len(trimmed) < 4 || trimmed[0] != '#' || trimmed[1] != '#' {
		return false
	}
	if len(trimmed) >= 3 && trimmed[2] == '#' {
		return false
	}
	if trimmed[2] != ' ' && trimmed[2] != '\t' {
		return false
	}
	title := _trim_ascii_ws(trimmed[3:])
	return _eq_ascii_ci(title, "reproduce") ||
		_eq_ascii_ci(title, "repro") ||
		_eq_ascii_ci(title, "reproduction")
}

@(private = "file", require_results)
_is_level_1_or_2_heading :: proc "contextless" (trimmed: string) -> bool {
	if len(trimmed) >= 2 && trimmed[0] == '#' && (trimmed[1] == ' ' || trimmed[1] == '\t') {
		return true
	}
	if len(trimmed) >= 3 && trimmed[0] == '#' && trimmed[1] == '#' && (trimmed[2] == ' ' || trimmed[2] == '\t') {
		return true
	}
	return false
}

@(private = "file", require_results)
_is_closing_fence :: proc "contextless" (clean_line: string) -> bool {
	if len(clean_line) < 3 {
		return false
	}
	if clean_line[0] != '`' || clean_line[1] != '`' || clean_line[2] != '`' {
		return false
	}
	for i in 3 ..< len(clean_line) {
		c := clean_line[i]
		if c != '`' && c != ' ' && c != '\t' {
			return false
		}
	}
	return true
}

@(private = "package", require_results)
_eq_ascii_ci :: proc "contextless" (a, b: string) -> bool {
	if len(a) != len(b) {
		return false
	}
	for i in 0 ..< len(a) {
		ca := a[i]
		cb := b[i]
		if ca >= 'A' && ca <= 'Z' {
			ca += 32
		}
		if cb >= 'A' && cb <= 'Z' {
			cb += 32
		}
		if ca != cb {
			return false
		}
	}
	return true
}

@(private = "file", require_results)
_is_token_boundary_before :: proc "contextless" (s: string, idx: int) -> bool {
	if idx == 0 {
		return true
	}
	c := s[idx - 1]
	is_word := (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_'
	return !is_word
}

@(private = "file", require_results)
_is_token_boundary_after :: proc "contextless" (s: string, idx: int) -> bool {
	if idx >= len(s) {
		return true
	}
	c := s[idx]
	is_word := (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_'
	return !is_word
}

@(private = "file", require_results)
_count_secret_token_chars :: proc "contextless" (s: string) -> (total: int, alnum: int) {
	for total < len(s) {
		c := s[total]
		if (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') {
			total += 1
			alnum += 1
		} else if c == '-' || c == '_' {
			total += 1
		} else {
			break
		}
	}
	return total, alnum
}

@(private = "file", require_results)
_count_alnum_underscore :: proc "contextless" (s: string) -> int {
	n := 0
	for n < len(s) {
		c := s[n]
		if (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_' {
			n += 1
		} else {
			break
		}
	}
	return n
}

@(private = "file", require_results)
_contains_private_key_end_on_line :: proc "contextless" (window: string) -> bool {
	NEEDLE :: "PRIVATE KEY-----"
	end := len(window)
	for i in 0 ..< len(window) {
		if window[i] == '\n' || window[i] == '\r' {
			end = i
			break
		}
	}
	line := window[:end]
	if len(line) < len(NEEDLE) {
		return false
	}
	for i in 0 ..= len(line) - len(NEEDLE) {
		if line[i:i + len(NEEDLE)] == NEEDLE {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_extract_leading_marker_json :: proc "contextless" (trimmed_text, prefix: string) -> (string, bool) {
	if len(trimmed_text) < len(prefix) + len(MARKER_SUFFIX) {
		return "", false
	}
	if trimmed_text[:len(prefix)] != prefix {
		return "", false
	}
	rem := trimmed_text[len(prefix):]
	for i in 0 ..= len(rem) - len(MARKER_SUFFIX) {
		if rem[i:i + len(MARKER_SUFFIX)] == MARKER_SUFFIX {
			return _trim_ascii_ws(rem[:i]), true
		}
	}
	return "", false
}

@(private = "file", require_results)
_extract_marker_json :: proc "contextless" (text, prefix: string) -> (string, bool) {
	if len(text) < len(prefix) + len(MARKER_SUFFIX) {
		return "", false
	}
	start := -1
	for i in 0 ..= len(text) - len(prefix) {
		if text[i:i + len(prefix)] == prefix {
			start = i + len(prefix)
			break
		}
	}
	if start < 0 {
		return "", false
	}
	rem := text[start:]
	if len(rem) < len(MARKER_SUFFIX) {
		return "", false
	}
	for i in 0 ..= len(rem) - len(MARKER_SUFFIX) {
		if rem[i:i + len(MARKER_SUFFIX)] == MARKER_SUFFIX {
			return _trim_ascii_ws(rem[:i]), true
		}
	}
	return "", false
}
