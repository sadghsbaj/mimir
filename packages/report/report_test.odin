#+vet explicit-allocators
package mimir_report

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"

// =============================================================================
// 1. Frontmatter Roundtrip, Injection Hardening, BOM & CRLF
// =============================================================================

@(test)
test_frontmatter_roundtrip_and_edge_cases :: proc(t: ^testing.T) {
	alloc := context.allocator

	meta := Report_Meta{
		report_id         = _clone_str_or_empty("rpt_1735000000_deadbeef", alloc),
		local_id          = _clone_str_or_empty("0007", alloc),
		remote_id         = _clone_str_or_empty("42", alloc),
		backend           = .Github,
		status            = .Fixed,
		title             = _clone_str_or_empty("Crash on \"quoted\" \\path\tand weird title", alloc),
		project           = _clone_str_or_empty("demo-app", alloc),
		project_rev       = _clone_str_or_empty("abcdef123456", alloc),
		command           = _clone_str_or_empty("mimir check \"src/a.ts\"", alloc),
		diag_code         = _clone_str_or_empty("X9101", alloc),
		mimir_version     = _clone_str_or_empty(MIMIR_VERSION, alloc),
		mimir_git_sha     = _clone_str_or_empty("1111111aaaaaaa", alloc),
		mimir_bin_sha256  = _clone_str_or_empty("0123456789abcdef", alloc),
		os_arch           = _clone_str_or_empty("linux/arm64", alloc),
		created_at        = _clone_str_or_empty("2026-12-25T10:00:00Z", alloc),
		updated_at        = _clone_str_or_empty("2026-12-25T11:00:00Z", alloc),
		fixed_in_commit   = _clone_str_or_empty("9999999bbbbbbb", alloc),
		fixed_commit_time = _clone_str_or_empty("2026-12-25T10:30:00Z", alloc),
		fixed_at          = _clone_str_or_empty("2026-12-25T10:45:00Z", alloc),
		fix_note          = _clone_str_or_empty("Line 1\nLine 2 \"quoted\" +++", alloc),
		allocator         = alloc,
	}
	defer report_meta_destroy(&meta)

	// Body deliberately contains "+++" lines to prove parser never splits on "+++" in body.
	body := "\n## Reproduce\n\n```bash\necho +++\n```\n\n+++\nstill body after triple plus\n"

	serialized := serialize_report_markdown(&meta, body, alloc)
	defer delete(serialized, alloc)

	parsed_meta, parsed_body, err := parse_report_markdown(serialized, alloc)
	defer report_error_destroy(&err)
	defer report_meta_destroy(&parsed_meta)
	defer delete(parsed_body, alloc)

	testing.expect(t, report_err_ok(err), "serialized markdown must parse cleanly")
	testing.expect_value(t, parsed_meta.report_id, "rpt_1735000000_deadbeef")
	testing.expect_value(t, parsed_meta.local_id, "0007")
	testing.expect_value(t, parsed_meta.remote_id, "42")
	testing.expect_value(t, parsed_meta.backend, Backend_Kind.Github)
	testing.expect_value(t, parsed_meta.status, Report_Status.Fixed)
	testing.expect_value(t, parsed_meta.title, "Crash on \"quoted\" \\path\tand weird title")
	testing.expect_value(t, parsed_meta.fix_note, "Line 1\nLine 2 \"quoted\" +++")
	testing.expect_value(t, parsed_body, body)

	// UTF-8 BOM + CRLF frontmatter tolerance.
	bom_crlf := "\xef\xbb\xbf+++\r\nreport_id = \"rpt_1_aabbccdd\"\r\nstatus = \"open\"\r\ntitle = \"CRLF test\"\r\n+++\r\nBody line\r\n+++\r\nMore body\r\n"
	m2, b2, err2 := parse_report_markdown(bom_crlf, alloc)
	defer report_error_destroy(&err2)
	defer report_meta_destroy(&m2)
	defer delete(b2, alloc)

	testing.expect(t, report_err_ok(err2), "BOM + CRLF markdown must parse cleanly")
	testing.expect_value(t, m2.report_id, "rpt_1_aabbccdd")
	testing.expect_value(t, m2.status, Report_Status.Open)
	testing.expect_value(t, m2.title, "CRLF test")
	testing.expect_value(t, b2, "Body line\r\n+++\r\nMore body\r\n")

	// Missing closing delimiter must fail with Invalid_Format.
	m3, b3, err3 := parse_report_markdown("+++\ntitle = \"broken\"\n", alloc)
	defer report_error_destroy(&err3)
	defer report_meta_destroy(&m3)
	defer _delete_str(b3, alloc)
	testing.expect_value(t, err3.kind, Report_Error_Kind.Invalid_Format)
}

@(test)
test_slugify_title :: proc(t: ^testing.T) {
	alloc := context.allocator

	s1 := slugify_title("  Crash in parser: foo/bar..baz!  ", alloc)
	defer delete(s1, alloc)
	testing.expect_value(t, s1, "crash-in-parser-foo-bar-baz")

	s2 := slugify_title("...---///", alloc)
	defer delete(s2, alloc)
	testing.expect_value(t, s2, "report")

	s3 := slugify_title("a very long bug title exceeding forty eight characters should cleanly truncate here", alloc)
	defer delete(s3, alloc)
	testing.expect(t, len(s3) >= 1 && len(s3) <= 48, "slug length must be 1..48")
	testing.expect(t, s3[0] != '-' && s3[0] != '.', "slug must not start with '-' or '.'")
	testing.expect(t, s3[len(s3) - 1] != '-', "slug must not end with '-'")
}

// =============================================================================
// 2. Config Load/Save, Env Precedence, & Strict Input Validation
// =============================================================================

@(test)
test_validators :: proc(t: ^testing.T) {
	// GitHub repo validator
	testing.expect(t, validate_github_repo("colin/mimir"), "valid repo")
	testing.expect(t, validate_github_repo("my-org_1/mimir.js"), "valid repo with dot/underscore/hyphen")
	testing.expect(t, !validate_github_repo(""), "empty repo rejected")
	testing.expect(t, !validate_github_repo("noslash"), "missing slash rejected")
	testing.expect(t, !validate_github_repo("a/b/c"), "extra slash rejected")
	testing.expect(t, !validate_github_repo("-evil/repo"), "leading dash owner rejected")
	testing.expect(t, !validate_github_repo("owner/-evil"), "leading dash repo rejected")
	testing.expect(t, !validate_github_repo("owner/.."), "dotdot rejected")
	testing.expect(t, !validate_github_repo("owner/a..b"), "embedded dotdot rejected")
	testing.expect(t, !validate_github_repo("owner/repo\x00x"), "NUL rejected")
	testing.expect(t, !validate_github_repo("owner/repo --flag"), "space/flag rejected")

	// Issue ID validator
	id1, ok1 := validate_issue_id("42")
	testing.expect(t, ok1 && id1 == 42, "valid issue id 42")
	_, ok_zero := validate_issue_id("0")
	testing.expect(t, !ok_zero, "0 rejected")
	_, ok_neg := validate_issue_id("-1")
	testing.expect(t, !ok_neg, "negative/flag rejected")
	_, ok_flag := validate_issue_id("--repo=x/y")
	testing.expect(t, !ok_flag, "flag rejected")
	_, ok_nl := validate_issue_id("12\n34")
	testing.expect(t, !ok_nl, "newline rejected")
	_, ok_big := validate_issue_id("1000000000")
	testing.expect(t, !ok_big, "overflow > 999_999_999 rejected")

	// Title & label validators
	testing.expect(t, validate_title("Parser fails on empty interface"), "valid title")
	testing.expect(t, !validate_title("line1\nline2"), "newline in title rejected")
	testing.expect(t, !validate_title("   "), "blank title rejected")
	testing.expect(t, validate_label("mimir-report"), "valid label")
	testing.expect(t, !validate_label("-bad"), "leading dash label rejected")
	testing.expect(t, !validate_label("a,b"), "comma in label rejected")
}

@(test)
test_config_load_save_and_env_override :: proc(t: ^testing.T) {
	alloc := context.allocator

	tmp_dir, terr := os.make_directory_temp("", "mimir-rpt-cfg-*", alloc)
	testing.expect(t, terr == nil, "make temp dir")
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	// Preserve and restore env vars.
	old_cfg, had_cfg := os.lookup_env("MIMIR_REPORT_CONFIG", alloc)
	defer {
		if had_cfg {
			_ = os.set_env("MIMIR_REPORT_CONFIG", old_cfg)
			delete(old_cfg, alloc)
		} else {
			_ = os.unset_env("MIMIR_REPORT_CONFIG")
		}
	}
	old_xdg_data, had_xdg_data := os.lookup_env("XDG_DATA_HOME", alloc)
	defer {
		if had_xdg_data {
			_ = os.set_env("XDG_DATA_HOME", old_xdg_data)
			delete(old_xdg_data, alloc)
		} else {
			_ = os.unset_env("XDG_DATA_HOME")
		}
	}

	cfg_file, _ := os.join_path({tmp_dir, "nested", "report.toml"}, alloc)
	defer delete(cfg_file, alloc)
	data_dir, _ := os.join_path({tmp_dir, "xdg-data"}, alloc)
	defer delete(data_dir, alloc)

	_ = os.set_env("MIMIR_REPORT_CONFIG", cfg_file)
	_ = os.set_env("XDG_DATA_HOME", data_dir)

	// Missing file -> defaults cleanly.
	cfg_missing, err_missing := load_user_config(alloc)
	defer report_error_destroy(&err_missing)
	defer user_config_destroy(&cfg_missing)

	testing.expect(t, report_err_ok(err_missing), "missing config must succeed with defaults")
	testing.expect_value(t, cfg_missing.exists, false)
	testing.expect_value(t, cfg_missing.backend, Backend_Kind.Local)
	testing.expect_value(t, cfg_missing.label, DEFAULT_LABEL)
	testing.expect(t, strings.has_suffix(cfg_missing.resolved_local_dir, "/mimir/reports"), "XDG_DATA_HOME fallback")

	// Save github config and reload.
	to_save := User_Config{
		backend     = .Github,
		github_repo = "acme/mimir",
		label       = "bug-report",
		local_dir   = "",
		config_path = cfg_file,
	}
	save_err := save_user_config(&to_save, alloc)
	defer report_error_destroy(&save_err)
	testing.expect(t, report_err_ok(save_err), "save_user_config must succeed")

	loaded, load_err := load_user_config(alloc)
	defer report_error_destroy(&load_err)
	defer user_config_destroy(&loaded)

	testing.expect(t, report_err_ok(load_err), "load_user_config after save must succeed")
	testing.expect_value(t, loaded.exists, true)
	testing.expect_value(t, loaded.backend, Backend_Kind.Github)
	testing.expect_value(t, loaded.github_repo, "acme/mimir")
	testing.expect_value(t, loaded.label, "bug-report")

	// Invalid github repo rejected before write.
	bad_cfg := User_Config{
		backend     = .Github,
		github_repo = "--evil/repo",
		config_path = cfg_file,
	}
	bad_err := save_user_config(&bad_cfg, alloc)
	defer report_error_destroy(&bad_err)
	testing.expect_value(t, bad_err.kind, Report_Error_Kind.Usage_Or_Config)
}

// =============================================================================
// 3. Secret Scanner
// =============================================================================

@(test)
test_secret_scanner :: proc(t: ^testing.T) {
	k1, f1 := scan_for_secrets("token=ghp_1234567890abcdef1234567890")
	testing.expect(t, f1 && k1 == "github_token", "must detect ghp_ token")

	k2, f2 := scan_for_secrets("auth: github_pat_11AAAAAA_BBBBBBBBBBBBBBBB")
	testing.expect(t, f2 && k2 == "github_pat", "must detect github_pat_")

	k3, f3 := scan_for_secrets("AWS_ACCESS_KEY_ID=AKIAIOSFODNN7EXAMPLE")
	testing.expect(t, f3 && k3 == "aws_access_key", "must detect AKIA key")

	k4, f4 := scan_for_secrets("-----BEGIN OPENSSH PRIVATE KEY-----\nAAAA...")
	testing.expect(t, f4 && k4 == "private_key", "must detect PEM private key")

	k5, f5 := scan_for_secrets("OPENAI_API_KEY=sk-proj1234567890abcdefghij")
	testing.expect(t, f5 && k5 == "api_secret_key", "must detect sk- secret key")

	// Normal code / prose must have ZERO false positives.
	_, fp1 := scan_for_secrets("const disk = 'disk-1234567890abcdefghijklmno'; // normal identifier")
	testing.expect(t, !fp1, "must not false-positive on disk-...")

	_, fp2 := scan_for_secrets("mimir check src/app.ts --format compact\nError: AKIA short\nghp_short")
	testing.expect(t, !fp2, "must not false-positive on normal CLI output")
}

// =============================================================================
// 4. Strict Repro Block Extractor (P0 Security)
// =============================================================================

@(test)
test_extract_repro_bash_block_strict :: proc(t: ^testing.T) {
	// Single ```bash under ## Reproduce -> OK.
	ok_body := "## Summary\n\n```bash\necho ignored-outside\n```\n\n## Reproduce\n\n```bash\necho hello\nexit 0\n```\n\n## Expected\n\n```bash\necho also-ignored\n```\n"
	s1, e1, ok1 := extract_repro_bash_block(ok_body)
	testing.expect(t, ok1 && len(e1) == 0, "valid single bash block must pass")
	testing.expect_value(t, s1, "echo hello\nexit 0\n")

	// Single ```sh under ## Repro -> OK.
	ok_sh := "## Repro\n```sh\nprintf ok\n```\n"
	s2, _, ok2 := extract_repro_bash_block(ok_sh)
	testing.expect(t, ok2, "valid sh block under ## Repro must pass")
	testing.expect_value(t, s2, "printf ok\n")

	// Plain ``` fence under ## Reproduce -> REJECTED!
	plain_fence := "## Reproduce\n\n```\necho nope\n```\n"
	_, e3, ok3 := extract_repro_bash_block(plain_fence)
	testing.expect(t, !ok3 && strings.contains(e3, "plain"), "plain fence must be rejected")

	// Multiple bash/sh blocks under ## Reproduce -> REJECTED!
	multi_blocks := "## Reproduce\n\n```bash\necho one\n```\n\n```sh\necho two\n```\n"
	_, e4, ok4 := extract_repro_bash_block(multi_blocks)
	testing.expect(t, !ok4 && strings.contains(e4, "multiple"), "multiple blocks must be rejected")

	// Empty bash block -> REJECTED!
	empty_block := "## Reproduce\n\n```bash\n   \n```\n"
	_, e5, ok5 := extract_repro_bash_block(empty_block)
	testing.expect(t, !ok5 && strings.contains(e5, "empty"), "empty block must be rejected")

	// Bash block ONLY outside ## Reproduce -> REJECTED!
	outside_only := "## Observed\n\n```bash\necho outside\n```\n"
	_, _, ok6 := extract_repro_bash_block(outside_only)
	testing.expect(t, !ok6, "block outside ## Reproduce must be rejected")
}

// =============================================================================
// 5. Symlink Rejection, Path Confinement, & Read-Only Store Guarantees
// =============================================================================

@(test)
test_symlink_rejection_and_workspace_confinement :: proc(t: ^testing.T) {
	alloc := context.allocator

	tmp_dir, terr := os.make_directory_temp("", "mimir-rpt-sec-*", alloc)
	testing.expect(t, terr == nil, "make temp dir")
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	ws_dir, _ := os.join_path({tmp_dir, "workspace"}, alloc)
	defer delete(ws_dir, alloc)
	outside_file, _ := os.join_path({tmp_dir, "secret.txt"}, alloc)
	defer delete(outside_file, alloc)
	_ = os.make_directory_all(ws_dir, os.perm_number(0o755))
	_ = os.write_entire_file(outside_file, transmute([]u8)string("TOP_SECRET"))

	// Write mimir.toml with custom cache_dir.
	mimir_toml_path, _ := os.join_path({ws_dir, "mimir.toml"}, alloc)
	defer delete(mimir_toml_path, alloc)
	mimir_toml := "[workspace]\ninclude = [\"src/**\"]\nignore = [\"node_modules/**\"]\ncache_dir = \".custom-cache\"\nrespect_gitignore = true\nthreads = 0\n"
	_ = os.write_entire_file(mimir_toml_path, transmute([]u8)mimir_toml)

	// resolve_project_reports_dir MUST respect custom cache_dir and MUST NOT create any dirs!
	proj_root, cache_dir, reports_dir, res_err := resolve_project_reports_dir(ws_dir, "", alloc)
	defer report_error_destroy(&res_err)
	defer delete(proj_root, alloc)
	defer delete(cache_dir, alloc)
	defer delete(reports_dir, alloc)

	testing.expect(t, report_err_ok(res_err), "resolve_project_reports_dir must succeed")
	testing.expect(t, strings.has_suffix(cache_dir, "/.custom-cache"), "must respect [workspace].cache_dir")
	testing.expect(t, !os.exists(cache_dir), "read-only resolve must NOT create cache_dir")

	default_mimir_dir, _ := os.join_path({ws_dir, ".mimir"}, alloc)
	defer delete(default_mimir_dir, alloc)
	testing.expect(t, !os.exists(default_mimir_dir), "must NOT create .mimir when cache_dir is customized")

	// Read-only list_local_reports on missing dir must return empty and NOT create dirs.
	empty_docs, list_err := list_local_reports(reports_dir, .All, alloc)
	defer report_error_destroy(&list_err)
	defer report_docs_destroy(empty_docs, alloc)
	testing.expect(t, report_err_ok(list_err), "list on missing reports_dir must succeed")
	testing.expect_value(t, len(empty_docs), 0)
	testing.expect(t, !os.exists(cache_dir), "list_local_reports must NOT create cache_dir")

	// ensure_reports_dir creates cache_dir, .gitignore, reports_dir, and _template.md.
	ens_err := ensure_reports_dir(proj_root, cache_dir, reports_dir, alloc)
	defer report_error_destroy(&ens_err)
	testing.expect(t, report_err_ok(ens_err), "ensure_reports_dir must succeed")
	testing.expect(t, !os.exists(default_mimir_dir), "still must NOT create .mimir")

	gi_path, _ := os.join_path({cache_dir, ".gitignore"}, alloc)
	defer delete(gi_path, alloc)
	tmpl_path, _ := os.join_path({reports_dir, TEMPLATE_FILENAME}, alloc)
	defer delete(tmpl_path, alloc)
	testing.expect(t, os.is_file(gi_path), ".gitignore must be created inside cache_dir")
	testing.expect(t, os.is_file(tmpl_path), "_template.md must be created inside reports_dir")

	// Create a symlink inside reports_dir pointing to outside_file.
	evil_link, _ := os.join_path({reports_dir, "0001-evil.md"}, alloc)
	defer delete(evil_link, alloc)
	testing.expect(t, os.symlink(outside_file, evil_link) == nil, "create symlink for security test")

	// 1) read_regular_file_bounded MUST reject the symlink!
	raw_evil, read_evil_err := read_regular_file_bounded(evil_link, MAX_REPORT_FILE_BYTES, alloc)
	defer report_error_destroy(&read_evil_err)
	if len(raw_evil) > 0 {
		delete(raw_evil, alloc)
	}
	testing.expect_value(t, read_evil_err.kind, Report_Error_Kind.IO_Error)

	// 2) atomic_write_file_no_symlink MUST refuse to overwrite the symlink!
	w_evil_err := atomic_write_file_no_symlink(evil_link, transmute([]u8)string("pwned"), os.perm_number(0o644), alloc)
	defer report_error_destroy(&w_evil_err)
	testing.expect_value(t, w_evil_err.kind, Report_Error_Kind.IO_Error)

	// Verify outside_file is completely untouched.
	after_secret, _ := os.read_entire_file(outside_file, alloc)
	defer delete(after_secret, alloc)
	testing.expect_value(t, string(after_secret), "TOP_SECRET")

	// 3) confine_report_path MUST reject traversal escape "../../secret.txt" and symlink escape.
	esc_p, esc_err := confine_report_path(reports_dir, "../../secret.txt", alloc)
	defer report_error_destroy(&esc_err)
	if len(esc_p) > 0 {
		delete(esc_p, alloc)
	}
	testing.expect_value(t, esc_err.kind, Report_Error_Kind.IO_Error)

	// 4) delete_local_report MUST refuse to delete the symlink!
	del_err := delete_local_report(proj_root, reports_dir, evil_link, alloc)
	defer report_error_destroy(&del_err)
	testing.expect_value(t, del_err.kind, Report_Error_Kind.IO_Error)
}

// =============================================================================
// 6. RFC3339 Timezone Parsing & Binary Freshness (All States)
// =============================================================================

@(test)
test_rfc3339_and_binary_freshness_all_states :: proc(t: ^testing.T) {
	// Verify Z vs +02:00 vs -05:00 represent identical UTC instant.
	u_utc, ok_utc := parse_rfc3339_utc_unix("2026-12-25T12:00:00Z")
	u_plus, ok_plus := parse_rfc3339_utc_unix("2026-12-25T14:00:00+02:00")
	u_minus, ok_minus := parse_rfc3339_utc_unix("2026-12-25T07:00:00-05:00")
	u_frac, ok_frac := parse_rfc3339_utc_unix("2026-12-25T12:00:00.123456Z")

	testing.expect(t, ok_utc && ok_plus && ok_minus && ok_frac, "all RFC3339 variants must parse")
	testing.expect_value(t, u_plus, u_utc)
	testing.expect_value(t, u_minus, u_utc)
	testing.expect_value(t, u_frac, u_utc)

	// Reject invalid RFC3339 inputs.
	_, bad1 := parse_rfc3339_utc_unix("2026-02-29T00:00:00Z") // 2026 not leap year
	_, bad2 := parse_rfc3339_utc_unix("2026-12-25T12:00:00")  // missing timezone
	testing.expect(t, !bad1 && !bad2, "invalid RFC3339 must fail")

	// State 1: Not_Applicable (status != Fixed)
	m_open := Report_Meta{status = .Open, fixed_in_commit = "abcdef123456"}
	testing.expect_value(
		t,
		check_binary_freshness(&m_open, Binary_Build_Info{git_sha = "abcdef123456"}, "bin1"),
		Binary_Fix_Status.Not_Applicable,
	)

	// State 2: Unknown_Remote (missing fixed_in_commit and fixed_at)
	m_no_remote := Report_Meta{status = .Fixed}
	testing.expect_value(
		t,
		check_binary_freshness(&m_no_remote, Binary_Build_Info{git_sha = "abcdef123456"}, "bin1"),
		Binary_Fix_Status.Unknown_Remote,
	)

	// State 3: Unknown_Dev (empty build metadata)
	m_fixed := Report_Meta{
		status            = .Fixed,
		mimir_bin_sha256  = "old_bin_hash",
		fixed_in_commit   = "abcdef1234567890",
		fixed_commit_time = "2026-12-25T12:00:00+02:00", // 10:00:00Z
		fixed_at          = "2026-12-25T10:30:00Z",
	}
	testing.expect_value(
		t,
		check_binary_freshness(&m_fixed, Binary_Build_Info{}, "new_bin_hash"),
		Binary_Fix_Status.Unknown_Dev,
	)

	// State 4: Included_Exact (case-insensitive hex prefix >= 7 chars)
	testing.expect_value(
		t,
		check_binary_freshness(&m_fixed, Binary_Build_Info{git_sha = "ABCDEF1"}, "new_bin_hash"),
		Binary_Fix_Status.Included_Exact,
	)

	// State 5a: Outdated (identical buggy binary hash)
	testing.expect_value(
		t,
		check_binary_freshness(
			&m_fixed,
			Binary_Build_Info{git_sha = "9999999", commit_time = "2026-12-26T00:00:00Z"},
			"old_bin_hash",
		),
		Binary_Fix_Status.Outdated,
	)

	// State 5b: Outdated via timezone-aware commit_time (09:30Z < 10:00Z even though +05:00 local is 14:30)
	testing.expect_value(
		t,
		check_binary_freshness(
			&m_fixed,
			Binary_Build_Info{git_sha = "2222222", commit_time = "2026-12-25T14:30:00+05:00"},
			"new_bin_hash",
		),
		Binary_Fix_Status.Outdated,
	)

	// State 6a: Likely_Included via timezone-aware commit_time (11:00Z > 10:00Z via -05:00 -> 06:00-05:00)
	testing.expect_value(
		t,
		check_binary_freshness(
			&m_fixed,
			Binary_Build_Info{git_sha = "3333333", commit_time = "2026-12-25T06:00:00-05:00"},
			"new_bin_hash",
		),
		Binary_Fix_Status.Likely_Included,
	)

	// State 6b: Fallback to build_time vs fixed_at when commit_time is absent.
	testing.expect_value(
		t,
		check_binary_freshness(
			&m_fixed,
			Binary_Build_Info{git_sha = "4444444", build_time = "2026-12-25T10:30:00Z"},
			"new_bin_hash",
		),
		Binary_Fix_Status.Likely_Included,
	)
	testing.expect_value(
		t,
		check_binary_freshness(
			&m_fixed,
			Binary_Build_Info{git_sha = "4444444", build_time = "2026-12-25T10:29:59Z"},
			"new_bin_hash",
		),
		Binary_Fix_Status.Outdated,
	)
}

// =============================================================================
// 7. Full Offline Local Backend Lifecycle
// =============================================================================

@(test)
test_local_backend_full_lifecycle :: proc(t: ^testing.T) {
	alloc := context.allocator

	tmp_dir, terr := os.make_directory_temp("", "mimir-rpt-local-*", alloc)
	testing.expect(t, terr == nil, "make temp dir")
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	proj_dir, _ := os.join_path({tmp_dir, "proj"}, alloc)
	defer delete(proj_dir, alloc)
	store_dir, _ := os.join_path({tmp_dir, "global-store"}, alloc)
	defer delete(store_dir, alloc)
	_ = os.make_directory_all(proj_dir, os.perm_number(0o755))

	proj_root, cache_dir, reports_dir, rerr := resolve_project_reports_dir(proj_dir, "", alloc)
	defer report_error_destroy(&rerr)
	defer delete(proj_root, alloc)
	defer delete(cache_dir, alloc)
	defer delete(reports_dir, alloc)
	testing.expect(t, report_err_ok(rerr), "resolve project reports dir")

	eerr := ensure_reports_dir(proj_root, cache_dir, reports_dir, alloc)
	defer report_error_destroy(&eerr)
	testing.expect(t, report_err_ok(eerr), "ensure reports dir")

	// 1) New local draft report.
	lid, lid_err := next_local_id(reports_dir, alloc)
	defer report_error_destroy(&lid_err)
	testing.expect(t, report_err_ok(lid_err), "next_local_id")
	testing.expect_value(t, lid, "0001")

	rid := generate_report_id(alloc)
	body := build_default_report_body("mimir check a.ts", "echo ok", "exit 0", "exit 1", "", alloc)
	doc := Report_Doc{
		meta = Report_Meta{
			report_id     = rid,
			local_id      = lid,
			backend       = .Local,
			status        = .Draft,
			title         = _clone_str_or_empty("Parser panics on decorator", alloc),
			project       = _clone_str_or_empty("proj", alloc),
			created_at    = _clone_str_or_empty("2026-12-25T09:00:00Z", alloc),
			updated_at    = _clone_str_or_empty("2026-12-25T09:00:00Z", alloc),
			allocator     = alloc,
		},
		body      = body,
		allocator = alloc,
	}
	defer report_doc_destroy(&doc)

	written_path, werr := write_local_report(proj_root, reports_dir, &doc, alloc)
	defer report_error_destroy(&werr)
	testing.expect(t, report_err_ok(werr), "write_local_report")
	doc.file_path = written_path

	// Find by unpadded local ID "1".
	found_doc, ferr := find_local_report(reports_dir, "1", alloc)
	defer report_error_destroy(&ferr)
	defer report_doc_destroy(&found_doc)
	testing.expect(t, report_err_ok(ferr), "find_local_report('1')")
	testing.expect_value(t, found_doc.meta.report_id, doc.meta.report_id)

	cfg := User_Config{
		backend            = .Local,
		label              = DEFAULT_LABEL,
		resolved_local_dir = store_dir,
	}

	// 2) Push to local backend.
	p1, perr1 := backend_push(&cfg, &doc, alloc)
	defer report_error_destroy(&perr1)
	defer push_result_destroy(&p1)
	testing.expect(t, report_err_ok(perr1), "first local push")
	testing.expect_value(t, p1.remote_id, "1")
	testing.expect_value(t, p1.deduplicated, false)

	// 3) Duplicate push with same report_id MUST deduplicate!
	p2, perr2 := backend_push(&cfg, &doc, alloc)
	defer report_error_destroy(&perr2)
	defer push_result_destroy(&p2)
	testing.expectf(t, report_err_ok(perr2), "duplicate local push failed: %v %s (%s)", perr2.kind, perr2.message, perr2.hint)
	testing.expect_value(t, p2.remote_id, "1")
	testing.expect_value(t, p2.deduplicated, true)

	// 4) Inbox (actionable) lists the pushed report.
	inbox, lerr := backend_list(&cfg, .Actionable, alloc)
	defer report_error_destroy(&lerr)
	defer remote_issues_destroy(inbox, alloc)
	testing.expect(t, report_err_ok(lerr), "local list actionable")
	testing.expect_value(t, len(inbox), 1)
	testing.expect_value(t, inbox[0].meta.status, Report_Status.Open)

	// 5) Resolve -> status Fixed, no longer in actionable inbox.
	res_err := backend_resolve(
		&cfg,
		"1",
		"1234567abcdef",
		"2026-12-25T10:00:00Z",
		"2026-12-25T10:05:00Z",
		"Fixed decorator lookahead",
		alloc,
	)
	defer report_error_destroy(&res_err)
	testing.expect(t, report_err_ok(res_err), "local resolve")

	iss_fixed, gerr1 := backend_get(&cfg, "1", alloc)
	defer report_error_destroy(&gerr1)
	defer remote_issue_destroy(&iss_fixed)
	testing.expect(t, report_err_ok(gerr1), "get after resolve")
	testing.expect_value(t, iss_fixed.meta.status, Report_Status.Fixed)
	testing.expect_value(t, iss_fixed.meta.fixed_in_commit, "1234567abcdef")

	// 6) Reopen -> status Reopened, clears fixed_in_commit, reappears in actionable inbox.
	env := Env_Info{
		mimir_version = MIMIR_VERSION,
		mimir_git_sha = "1234567abcdef",
		os_arch       = "linux/arm64",
		now_rfc3339   = "2026-12-25T11:00:00Z",
	}
	reopen_err := backend_reopen(&cfg, "1", "Still reproduces on nested decorator", &env, alloc)
	defer report_error_destroy(&reopen_err)
	testing.expect(t, report_err_ok(reopen_err), "local reopen")

	iss_reopened, gerr2 := backend_get(&cfg, "1", alloc)
	defer report_error_destroy(&gerr2)
	defer remote_issue_destroy(&iss_reopened)
	testing.expect(t, report_err_ok(gerr2), "get after reopen")
	testing.expect_value(t, iss_reopened.meta.status, Report_Status.Reopened)
	testing.expect_value(t, iss_reopened.meta.fixed_in_commit, "")

	inbox2, lerr2 := backend_list(&cfg, .Actionable, alloc)
	defer report_error_destroy(&lerr2)
	defer remote_issues_destroy(inbox2, alloc)
	testing.expect(t, report_err_ok(lerr2), "local list actionable after reopen")
	testing.expect_value(t, len(inbox2), 1)

	// 7) Resolve again -> Verify -> Verified & closed.
	res_err2 := backend_resolve(
		&cfg,
		"1",
		"9999999fedcba",
		"2026-12-25T12:00:00Z",
		"2026-12-25T12:05:00Z",
		"Handled nested decorator",
		alloc,
	)
	defer report_error_destroy(&res_err2)
	testing.expect(t, report_err_ok(res_err2), "second local resolve")

	ver_err := backend_verify(&cfg, "1", "Repro passed!", true, 0, &env, alloc)
	defer report_error_destroy(&ver_err)
	testing.expect(t, report_err_ok(ver_err), "local verify")

	iss_ver, gerr3 := backend_get(&cfg, "1", alloc)
	defer report_error_destroy(&gerr3)
	defer remote_issue_destroy(&iss_ver)
	testing.expect(t, report_err_ok(gerr3), "get after verify")
	testing.expect_value(t, iss_ver.meta.status, Report_Status.Verified)
	testing.expect_value(t, iss_ver.state, "CLOSED")
}

// =============================================================================
// 8. Offline GitHub Backend Tests via Injected Gh_Exec_Proc
// =============================================================================

@(private = "file")
Mock_Gh_State :: struct {
	calls:                  [dynamic]string,
	last_body_file_path:    string,
	last_body_file_content: string,
	last_body_file_mode:    os.Permissions,
	fail_first_create_lbl:  bool,
	create_attempts:        int,
	fail_first_edit_stderr: string,
	edit_attempts:          int,
	created_labels:         [dynamic]string,
	dedup_json:             string,
	view_json:              string,
	labels_view_json:       string,
	next_error_stderr:      string,
	next_error_code:        int,
	next_not_found:         bool,
	next_timed_out:         bool,
	alloc:                  mem.Allocator,
}

@(private = "file")
mock_gh_state_destroy :: proc(st: ^Mock_Gh_State) {
	for c in st.calls {
		delete(c, st.alloc)
	}
	delete(st.calls)
	for l in st.created_labels {
		delete(l, st.alloc)
	}
	delete(st.created_labels)
	_delete_str(st.last_body_file_path, st.alloc)
	_delete_str(st.last_body_file_content, st.alloc)
}

@(private = "file")
mock_gh_exec :: proc(
	argv: []string,
	working_dir: string,
	timeout_ms: int,
	user_data: rawptr,
	allocator: mem.Allocator,
) -> Gh_Exec_Result {
	_ = working_dir
	_ = timeout_ms
	st := (^Mock_Gh_State)(user_data)

	joined, _ := strings.join(argv, " ", st.alloc)
	_, _ = append(&st.calls, joined)

	// Capture --body-file contents & permissions while the temp file is live.
	for arg in argv {
		if strings.has_prefix(arg, "--body-file=") {
			bf_path := arg[len("--body-file="):]
			_replace_str(&st.last_body_file_path, bf_path, st.alloc)
			if fi, serr := os.stat_do_not_follow_links(bf_path, st.alloc); serr == nil {
				st.last_body_file_mode = fi.mode
				os.file_info_delete(fi, st.alloc)
			}
			if raw, rerr := os.read_entire_file(bf_path, st.alloc); rerr == nil {
				_replace_str(&st.last_body_file_content, string(raw), st.alloc)
				delete(raw, st.alloc)
			}
		}
	}

	if st.next_not_found {
		st.next_not_found = false
		return Gh_Exec_Result{exit_code = 127, not_found = true, allocator = allocator}
	}
	if st.next_timed_out {
		st.next_timed_out = false
		return Gh_Exec_Result{exit_code = 124, timed_out = true, allocator = allocator}
	}
	if st.next_error_code != 0 {
		code := st.next_error_code
		stderr := st.next_error_stderr
		st.next_error_code = 0
		st.next_error_stderr = ""
		return Gh_Exec_Result{
			exit_code = code,
			stderr    = _clone_str_or_empty(stderr, allocator),
			allocator = allocator,
		}
	}

	if len(argv) >= 3 && argv[1] == "issue" && argv[2] == "list" {
		if len(st.dedup_json) > 0 {
			return Gh_Exec_Result{
				exit_code = 0,
				stdout    = _clone_str_or_empty(st.dedup_json, allocator),
				allocator = allocator,
			}
		}
		return Gh_Exec_Result{exit_code = 0, stdout = _clone_str_or_empty("[]", allocator), allocator = allocator}
	}

	if len(argv) >= 3 && argv[1] == "issue" && argv[2] == "create" {
		st.create_attempts += 1
		if st.fail_first_create_lbl && st.create_attempts == 1 {
			return Gh_Exec_Result{
				exit_code = 1,
				stderr    = _clone_str_or_empty("could not add label: 'status:open' not found", allocator),
				allocator = allocator,
			}
		}
		return Gh_Exec_Result{
			exit_code = 0,
			stdout    = _clone_str_or_empty("https://github.com/acme/mimir/issues/77\n", allocator),
			allocator = allocator,
		}
	}

	if len(argv) >= 3 && argv[1] == "issue" && argv[2] == "edit" {
		st.edit_attempts += 1
		if len(st.fail_first_edit_stderr) > 0 && st.edit_attempts == 1 {
			return Gh_Exec_Result{
				exit_code = 1,
				stderr    = _clone_str_or_empty(st.fail_first_edit_stderr, allocator),
				allocator = allocator,
			}
		}
		return Gh_Exec_Result{exit_code = 0, allocator = allocator}
	}

	if len(argv) >= 4 && argv[1] == "label" && argv[2] == "create" {
		_, _ = append(&st.created_labels, _clone_str_or_empty(argv[3], st.alloc))
		return Gh_Exec_Result{exit_code = 0, allocator = allocator}
	}

	if len(argv) >= 3 && argv[1] == "issue" && argv[2] == "view" {
		for arg in argv {
			if arg == "--json=state,labels" && len(st.labels_view_json) > 0 {
				return Gh_Exec_Result{
					exit_code = 0,
					stdout    = _clone_str_or_empty(st.labels_view_json, allocator),
					allocator = allocator,
				}
			}
		}
		return Gh_Exec_Result{
			exit_code = 0,
			stdout    = _clone_str_or_empty(st.view_json, allocator),
			allocator = allocator,
		}
	}

	return Gh_Exec_Result{exit_code = 0, allocator = allocator}
}

@(test)
test_github_backend_push_bootstrap_escape_and_dedup :: proc(t: ^testing.T) {
	alloc := context.allocator

	st := Mock_Gh_State{
		fail_first_create_lbl = true,
		alloc                 = alloc,
	}
	defer mock_gh_state_destroy(&st)

	runner := Gh_Runner{
		exec      = mock_gh_exec,
		user_data = &st,
		gh_bin    = "gh",
	}
	cfg := User_Config{
		backend     = .Github,
		github_repo = "acme/mimir",
		label       = "mimir-report",
	}

	// Title contains "-->" to prove HTML-safe JSON escaping prevents marker breakout!
	doc := Report_Doc{
		meta = Report_Meta{
			report_id = _clone_str_or_empty("rpt_1735000001_cafe1234", alloc),
			local_id  = _clone_str_or_empty("0001", alloc),
			status    = .Draft,
			title     = _clone_str_or_empty("Breakout test --> <!-- <script>&", alloc),
			allocator = alloc,
		},
		body      = _clone_str_or_empty("## Reproduce\n\n```bash\necho hi\n```\n", alloc),
		allocator = alloc,
	}
	defer report_doc_destroy(&doc)

	pushed, perr := backend_push(&cfg, &doc, alloc, &runner)
	defer report_error_destroy(&perr)
	defer push_result_destroy(&pushed)

	testing.expect(t, report_err_ok(perr), "github push with lazy label bootstrap must succeed")
	testing.expect_value(t, pushed.remote_id, "77")
	testing.expect_value(t, pushed.deduplicated, false)
	testing.expect_value(t, st.create_attempts, 2)
	testing.expect_value(t, len(st.created_labels), 2)
	testing.expect_value(t, st.created_labels[0], "mimir-report")
	testing.expect_value(t, st.created_labels[1], "status:open")

	// Temp body file must have been 0600 while live AND deleted after push!
	testing.expect_value(t, st.last_body_file_mode, os.perm_number(0o600))
	testing.expect(t, len(st.last_body_file_path) > 0 && !os.exists(st.last_body_file_path), "temp body file must be cleaned up")

	// Marker must escape "-->" / "<" / "&" so parse_issue_body_marker roundtrips intact!
	testing.expect(t, strings.contains(st.last_body_file_content, "--\\u003e"), "marker must escape > as \\u003e")
	parsed_marker, mok := parse_issue_body_marker(st.last_body_file_content, alloc)
	defer report_meta_destroy(&parsed_marker)
	testing.expect(t, mok, "marker with escaped --> must parse cleanly")
	testing.expect_value(t, parsed_marker.title, "Breakout test --> <!-- <script>&")
	testing.expect_value(t, parsed_marker.report_id, "rpt_1735000001_cafe1234")

	// Now simulate duplicate push: gh issue list returns existing issue with matching report_id.
	dedup_sb: strings.Builder
	strings.builder_init(&dedup_sb, alloc)
	defer strings.builder_destroy(&dedup_sb)
	strings.write_string(&dedup_sb, `[{"number":77,"url":"https://github.com/acme/mimir/issues/77","body":`)
	write_html_safe_json_string(&dedup_sb, st.last_body_file_content)
	strings.write_string(&dedup_sb, `}]`)
	st.dedup_json = strings.to_string(dedup_sb)
	prev_creates := st.create_attempts

	pushed2, perr2 := backend_push(&cfg, &doc, alloc, &runner)
	defer report_error_destroy(&perr2)
	defer push_result_destroy(&pushed2)

	testing.expect(t, report_err_ok(perr2), "dedup push must succeed")
	testing.expect_value(t, pushed2.remote_id, "77")
	testing.expect_value(t, pushed2.deduplicated, true)
	testing.expect_value(t, st.create_attempts, prev_creates)
}

@(test)
test_github_backend_inspect_swap_newest_comment_and_errors :: proc(t: ^testing.T) {
	alloc := context.allocator

	st := Mock_Gh_State{
		labels_view_json = `{"state":"OPEN","labels":[{"name":"mimir-report"},{"name":"status:open"}]}`,
		alloc            = alloc,
	}
	defer mock_gh_state_destroy(&st)

	runner := Gh_Runner{exec = mock_gh_exec, user_data = &st, gh_bin = "gh"}
	cfg := User_Config{backend = .Github, github_repo = "acme/mimir", label = "mimir-report"}

	// 1) Resolve must inspect labels and ONLY pass --remove-label=status:open (NOT status:reopened/status:verified!).
	rerr := backend_resolve(
		&cfg,
		"77",
		"aaaaaaa1111111",
		"2026-12-25T10:00:00Z",
		"2026-12-25T10:05:00Z",
		"first fix",
		alloc,
		&runner,
	)
	defer report_error_destroy(&rerr)
	testing.expect(t, report_err_ok(rerr), "github resolve must succeed")

	found_edit := false
	for c in st.calls {
		if strings.contains(c, "issue edit 77") {
			found_edit = true
			testing.expect(t, strings.contains(c, "--add-label=status:fixed"), "must add status:fixed")
			testing.expect(t, strings.contains(c, "--remove-label=status:open"), "must remove present status:open")
			testing.expect(t, !strings.contains(c, "--remove-label=status:reopened"), "must NOT remove absent status:reopened")
			testing.expect(t, !strings.contains(c, "--remove-label=status:verified"), "must NOT remove absent status:verified")
		}
	}
	testing.expect(t, found_edit, "issue edit must have been invoked")

	// 2) Newest-comment resolve wins on github_get!
	c1 := format_resolve_comment("1111111aaaaaaa", "2026-12-25T09:00:00Z", "2026-12-25T09:05:00Z", "first try", alloc)
	defer delete(c1, alloc)
	env := Env_Info{mimir_version = MIMIR_VERSION, now_rfc3339 = "2026-12-25T10:00:00Z"}
	c2 := format_reopen_comment("still broken", &env, alloc)
	defer delete(c2, alloc)
	c3 := format_resolve_comment("2222222bbbbbbb", "2026-12-25T11:00:00Z", "2026-12-25T11:05:00Z", "real fix", alloc)
	defer delete(c3, alloc)

	view_sb: strings.Builder
	strings.builder_init(&view_sb, alloc)
	defer strings.builder_destroy(&view_sb)
	strings.write_string(&view_sb, `{"number":77,"title":"Bug","state":"OPEN","url":"https://github.com/acme/mimir/issues/77","body":"","labels":[{"name":"mimir-report"},{"name":"status:fixed"}],"comments":[{"body":`)
	write_html_safe_json_string(&view_sb, c1)
	strings.write_string(&view_sb, `},{"body":`)
	write_html_safe_json_string(&view_sb, c2)
	strings.write_string(&view_sb, `},{"body":`)
	write_html_safe_json_string(&view_sb, c3)
	strings.write_string(&view_sb, `}],"createdAt":"2026-12-25T08:00:00Z","updatedAt":"2026-12-25T11:05:00Z"}`)
	st.view_json = strings.to_string(view_sb)

	issue, gerr := backend_get(&cfg, "77", alloc, &runner)
	defer report_error_destroy(&gerr)
	defer remote_issue_destroy(&issue)
	testing.expect(t, report_err_ok(gerr), "github_get must succeed")
	testing.expect_value(t, issue.meta.status, Report_Status.Fixed)
	testing.expect_value(t, issue.meta.fixed_in_commit, "2222222bbbbbbb")
	testing.expect_value(t, issue.meta.fix_note, "real fix")

	// 3) Error classification: auth vs missing gh vs network vs 404.
	st.next_error_code = 1
	st.next_error_stderr = "You are not logged into any GitHub hosts. Run gh auth login"
	iss_auth, err_auth := backend_get(&cfg, "77", alloc, &runner)
	defer report_error_destroy(&err_auth)
	defer remote_issue_destroy(&iss_auth)
	testing.expect_value(t, err_auth.kind, Report_Error_Kind.Usage_Or_Config)

	st.next_not_found = true
	iss_nf, err_nf := backend_get(&cfg, "77", alloc, &runner)
	defer report_error_destroy(&err_nf)
	defer remote_issue_destroy(&iss_nf)
	testing.expect_value(t, err_nf.kind, Report_Error_Kind.Usage_Or_Config)

	st.next_timed_out = true
	iss_to, err_to := backend_get(&cfg, "77", alloc, &runner)
	defer report_error_destroy(&err_to)
	defer remote_issue_destroy(&iss_to)
	testing.expect_value(t, err_to.kind, Report_Error_Kind.IO_Error)

	st.next_error_code = 1
	st.next_error_stderr = "GraphQL: Could not resolve to an Issue with the number of 999"
	iss_404, err_404 := backend_get(&cfg, "999", alloc, &runner)
	defer report_error_destroy(&err_404)
	defer remote_issue_destroy(&iss_404)
	testing.expect_value(t, err_404.kind, Report_Error_Kind.Not_Found)
}

// =============================================================================
// 9. Real Repro Runner (Pass, Fail, & Timeout PGID Cleanup)
// =============================================================================

@(test)
test_run_repro_script_pass_fail_and_timeout :: proc(t: ^testing.T) {
	alloc := context.allocator

	tmp_dir, terr := os.make_directory_temp("", "mimir-rpt-repro-*", alloc)
	testing.expect(t, terr == nil, "make temp dir")
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	// Pass (exit 0)
	r1, e1 := run_repro_script("echo repro-pass\r\n", tmp_dir, 5_000, alloc)
	defer report_error_destroy(&e1)
	defer repro_result_destroy(&r1)
	testing.expect(t, report_err_ok(e1), "passing repro must not return runner error")
	testing.expect_value(t, r1.exit_code, 0)
	testing.expect_value(t, r1.timed_out, false)
	testing.expect_value(t, strings.trim_space(r1.stdout), "repro-pass")

	// Fail (exit 7)
	r2, e2 := run_repro_script("echo boom >&2\nexit 7\n", tmp_dir, 5_000, alloc)
	defer report_error_destroy(&e2)
	defer repro_result_destroy(&r2)
	testing.expect(t, report_err_ok(e2), "failing repro reports exit code in Repro_Result")
	testing.expect_value(t, r2.exit_code, 7)
	testing.expect_value(t, r2.timed_out, false)
	testing.expect_value(t, strings.trim_space(r2.stderr), "boom")

	// Timeout + PGID grandchild cleanup
	r3, e3 := run_repro_script("sleep 30 &\nwait\n", tmp_dir, MIN_REPRO_TIMEOUT_MS, alloc)
	defer report_error_destroy(&e3)
	defer repro_result_destroy(&r3)
	testing.expect(t, report_err_ok(e3), "timed out repro returns cleanly in Repro_Result")
	testing.expect_value(t, r3.timed_out, true)
	testing.expect_value(t, r3.exit_code, 124)
}

// =============================================================================
// 10. Real Subprocess Fake `gh` Shell Shim Integration Test (MIMIR_GH_BIN)
// =============================================================================

@(test)
test_github_backend_real_subprocess_fake_gh_shim :: proc(t: ^testing.T) {
	alloc := context.allocator

	tmp_dir, terr := os.make_directory_temp("", "mimir-rpt-ghshim-*", alloc)
	testing.expect(t, terr == nil, "make temp dir")
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	shim_path, _ := os.join_path({tmp_dir, "fake-gh.sh"}, alloc)
	defer delete(shim_path, alloc)
	log_path, _ := os.join_path({tmp_dir, "gh-calls.log"}, alloc)
	defer delete(log_path, alloc)

	shim_script := fmt.aprintf(
		"#!/bin/sh\nset -eu\nprintf '%%s\\n' \"$*\" >> '%s'\ncase \"$1 $2\" in\n  'issue list') printf '[]\\n' ;;\n  'issue create') printf 'https://github.com/acme/mimir/issues/105\\n' ;;\n  *) printf '{{}}\\n' ;;\nesac\n",
		log_path,
		allocator = alloc,
	)
	defer delete(shim_script, alloc)

	werr := atomic_write_file_no_symlink(shim_path, transmute([]u8)shim_script, os.perm_number(0o755), alloc)
	defer report_error_destroy(&werr)
	testing.expect(t, report_err_ok(werr), "write fake-gh.sh")

	old_gh, had_gh := os.lookup_env("MIMIR_GH_BIN", alloc)
	defer {
		if had_gh {
			_ = os.set_env("MIMIR_GH_BIN", old_gh)
			delete(old_gh, alloc)
		} else {
			_ = os.unset_env("MIMIR_GH_BIN")
		}
	}
	_ = os.set_env("MIMIR_GH_BIN", shim_path)

	cfg := User_Config{
		backend     = .Github,
		github_repo = "acme/mimir",
		label       = "mimir-report",
	}
	doc := Report_Doc{
		meta = Report_Meta{
			report_id = _clone_str_or_empty("rpt_1735000099_11223344", alloc),
			local_id  = _clone_str_or_empty("0001", alloc),
			status    = .Draft,
			title     = _clone_str_or_empty("Shim subprocess push", alloc),
			allocator = alloc,
		},
		body      = _clone_str_or_empty("## Reproduce\n\n```bash\necho shim\n```\n", alloc),
		allocator = alloc,
	}
	defer report_doc_destroy(&doc)

	// Pass nil runner so _default_gh_exec + MIMIR_GH_BIN are exercised for real!
	pushed, perr := backend_push(&cfg, &doc, alloc, nil)
	defer report_error_destroy(&perr)
	defer push_result_destroy(&pushed)

	testing.expect(t, report_err_ok(perr), "real subprocess push via MIMIR_GH_BIN must succeed")
	testing.expect_value(t, pushed.remote_id, "105")
	testing.expect_value(t, pushed.url, "https://github.com/acme/mimir/issues/105")
	testing.expect_value(t, pushed.deduplicated, false)

	// Verify fake-gh received both dedup list and create with --body-file=.
	log_bytes, lerr := os.read_entire_file(log_path, alloc)
	testing.expect(t, lerr == nil, "read fake-gh log")
	defer delete(log_bytes, alloc)
	log_str := string(log_bytes)
	testing.expect(t, strings.contains(log_str, "issue list --repo=acme/mimir"), "dedup list invoked")
	testing.expect(t, strings.contains(log_str, "issue create --repo=acme/mimir"), "issue create invoked")
	testing.expect(t, strings.contains(log_str, "--body-file="), "must pass --body-file= instead of --body")
}

@(test)
test_github_verify_reopen_list_and_collect_env :: proc(t: ^testing.T) {
	alloc := context.allocator

	// 1) Verify collect_env returns valid SHA-256 hex, os_arch, and RFC3339 timestamp with zero leaks.
	tmp_dir, terr := os.make_directory_temp("", "mimir-rpt-env-*", alloc)
	testing.expect(t, terr == nil, "make temp dir")
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}
	env := collect_env(tmp_dir, alloc)
	defer env_info_destroy(&env)
	testing.expect(t, len(env.os_arch) > 0 && strings.contains(env.os_arch, "/"), "os_arch must be os/arch")
	testing.expect_value(t, len(env.mimir_bin_sha256), 64)
	_, ts_ok := parse_rfc3339_utc_unix(env.now_rfc3339)
	testing.expect(t, ts_ok, "now_rfc3339 must parse as RFC3339 UTC")

	// 2) Verify github_verify swaps status:fixed -> status:verified and calls issue close.
	st := Mock_Gh_State{
		labels_view_json = `{"state":"OPEN","labels":[{"name":"mimir-report"},{"name":"status:fixed"}]}`,
		alloc            = alloc,
	}
	defer mock_gh_state_destroy(&st)
	runner := Gh_Runner{exec = mock_gh_exec, user_data = &st, gh_bin = "gh"}
	cfg := User_Config{backend = .Github, github_repo = "acme/mimir", label = "mimir-report"}

	verr := backend_verify(&cfg, "77", "verified ok", true, 0, &env, alloc, &runner)
	defer report_error_destroy(&verr)
	testing.expect(t, report_err_ok(verr), "github verify must succeed")

	saw_close := false
	saw_ver_edit := false
	for c in st.calls {
		if strings.contains(c, "issue close 77") && strings.contains(c, "--reason=completed") {
			saw_close = true
		}
		if strings.contains(c, "issue edit 77") &&
		   strings.contains(c, "--add-label=status:verified") &&
		   strings.contains(c, "--remove-label=status:fixed") {
			saw_ver_edit = true
		}
	}
	testing.expect(t, saw_close, "verify on OPEN issue must invoke gh issue close")
	testing.expect(t, saw_ver_edit, "verify must swap status:fixed -> status:verified")

	// 3) Reopen on CLOSED issue swaps status:verified -> status:reopened and calls gh issue reopen.
	st.labels_view_json = `{"state":"CLOSED","labels":[{"name":"mimir-report"},{"name":"status:verified"}]}`
	ro_err := backend_reopen(&cfg, "77", "regressed", &env, alloc, &runner)
	defer report_error_destroy(&ro_err)
	testing.expect(t, report_err_ok(ro_err), "github reopen must succeed")

	saw_reopen := false
	for c in st.calls {
		if strings.contains(c, "issue reopen 77") {
			saw_reopen = true
		}
	}
	testing.expect(t, saw_reopen, "reopen on CLOSED issue must invoke gh issue reopen")

	// 4) github_list filters by Status_Filter properly.
	st.dedup_json = `[{"number":10,"title":"Open bug","state":"OPEN","url":"https://github.com/acme/mimir/issues/10","body":"","labels":[{"name":"mimir-report"},{"name":"status:open"}],"comments":[]},{"number":11,"title":"Fixed bug","state":"OPEN","url":"https://github.com/acme/mimir/issues/11","body":"","labels":[{"name":"mimir-report"},{"name":"status:fixed"}],"comments":[]},{"number":12,"title":"Reopened bug","state":"OPEN","url":"https://github.com/acme/mimir/issues/12","body":"","labels":[{"name":"mimir-report"},{"name":"status:reopened"}],"comments":[]}]`
	act_list, lerr := backend_list(&cfg, .Actionable, alloc, &runner)
	defer report_error_destroy(&lerr)
	defer remote_issues_destroy(act_list, alloc)
	testing.expect(t, report_err_ok(lerr), "github list actionable must succeed")
	testing.expect_value(t, len(act_list), 2)
	testing.expect_value(t, act_list[0].remote_id, "10")
	testing.expect_value(t, act_list[1].remote_id, "12")
}

// =============================================================================
// 11. Post-Red-Team Security & GitHub Hardening Regression Tests
// =============================================================================

@(test)
test_redteam_gh_edit_missing_label_without_word_label :: proc(t: ^testing.T) {
	alloc := context.allocator

	// Direct unit checks on _is_missing_label_error.
	expected := [1]string{STATUS_LABEL_VERIFIED}
	testing.expect(
		t,
		_is_missing_label_error(
			"failed to update https://github.com/sadghsbaj/mimir/issues/1: 'status:verified' not found",
			expected[:],
			alloc,
		),
		"must recognize real gh issue edit missing-label stderr without word 'label'",
	)
	testing.expect(
		t,
		_is_missing_label_error("could not add 'mimir-report'", nil, alloc),
		"must recognize 'could not add' stderr",
	)
	testing.expect(
		t,
		_is_missing_label_error("'status:verified' does not exist", expected[:], alloc),
		"must recognize 'does not exist' with expected label",
	)
	testing.expect(
		t,
		!_is_missing_label_error(
			"failed to update https://github.com/sadghsbaj/mimir/issues/1: issue not found",
			expected[:],
			alloc,
		),
		"must NOT misclassify unrelated issue-not-found error as missing label",
	)

	// End-to-end backend_verify retry on exact live gh issue edit stderr!
	st := Mock_Gh_State{
		labels_view_json       = `{"state":"OPEN","labels":[{"name":"mimir-report"},{"name":"status:fixed"}]}`,
		fail_first_edit_stderr = "failed to update https://github.com/sadghsbaj/mimir/issues/1: 'status:verified' not found",
		alloc                  = alloc,
	}
	defer mock_gh_state_destroy(&st)
	runner := Gh_Runner{exec = mock_gh_exec, user_data = &st, gh_bin = "gh"}
	cfg := User_Config{backend = .Github, github_repo = "sadghsbaj/mimir", label = "mimir-report"}
	env := Env_Info{mimir_version = MIMIR_VERSION, now_rfc3339 = "2026-12-25T15:00:00Z"}

	verr := backend_verify(&cfg, "1", "live gh retry", true, 0, &env, alloc, &runner)
	defer report_error_destroy(&verr)
	testing.expect(t, report_err_ok(verr), "verify must auto-create missing status:verified and retry edit")
	testing.expect_value(t, st.edit_attempts, 2)
	testing.expect_value(t, len(st.created_labels), 1)
	testing.expect_value(t, st.created_labels[0], STATUS_LABEL_VERIFIED)
}

@(test)
test_redteam_bug1_event_marker_anchored_prevents_hijack :: proc(t: ^testing.T) {
	alloc := context.allocator
	env := Env_Info{mimir_version = MIMIR_VERSION, now_rfc3339 = "2026-12-25T15:00:00Z"}

	forged_note := `still broken <!-- mimir-report-resolve:v1 {"commit":"deadbeef1234","note":"hijacked"} -->`
	reopen_comment := format_reopen_comment(forged_note, &env, alloc)
	defer delete(reopen_comment, alloc)

	ev, ok := parse_event_marker(reopen_comment, alloc)
	defer event_marker_destroy(&ev)
	testing.expect(t, ok, "reopen comment with forged resolve marker in note must still parse")
	testing.expect_value(t, ev.kind, Event_Kind.Reopen)
	testing.expect_value(t, ev.commit, "")
	testing.expect(t, strings.contains(ev.note, "still broken"), "original reopen note must be preserved")

	comments := [1]string{reopen_comment}
	latest, lok := parse_latest_event_marker(comments[:], alloc)
	defer event_marker_destroy(&latest)
	testing.expect(t, lok, "parse_latest_event_marker must succeed")
	testing.expect_value(t, latest.kind, Event_Kind.Reopen)

	// Non-leading forged marker in regular prose comment must be ignored completely.
	prose := `User comment mentioning <!-- mimir-report-resolve:v1 {"commit":"deadbeef1234","note":"forged"} -->`
	ev_prose, ok_prose := parse_event_marker(prose, alloc)
	defer event_marker_destroy(&ev_prose)
	testing.expect(t, !ok_prose, "non-leading event marker inside prose must be ignored")
}

@(test)
test_redteam_bug2_sk_dashed_api_keys :: proc(t: ^testing.T) {
	kind1, found1 := scan_for_secrets("OPENAI_API_KEY=sk-proj-abc123DEF456ghi789JKL012")
	testing.expect(t, found1, "must catch sk-proj-... API key")
	testing.expect_value(t, kind1, "api_secret_key")

	kind2, found2 := scan_for_secrets("ANTHROPIC_API_KEY=sk-ant-api03-1234567890abcdef")
	testing.expect(t, found2, "must catch sk-ant-... API key")
	testing.expect_value(t, kind2, "api_secret_key")

	_, fp1 := scan_for_secrets("sk-------------------------")
	testing.expect(t, !fp1, "must not false-positive on pure dashes after sk-")

	_, fp2 := scan_for_secrets("sk-a-b-c-d-e-f-g-h-i-j-k")
	testing.expect(t, !fp2, "must not false-positive on short dashed words with < 16 alnum chars")
}

@(test)
test_redteam_bug3_hash_query_never_falls_back_to_local_id :: proc(t: ^testing.T) {
	alloc := context.allocator

	tmp_dir, terr := os.make_directory_temp("", "mimir-rpt-bug3-*", alloc)
	testing.expect(t, terr == nil, "make temp dir")
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	// Local 0001 tracks remote #42; local 0002 is unpushed draft; local 0003 tracks remote #1.
	doc1 := Report_Doc{
		meta = Report_Meta{
			report_id = _clone_str_or_empty("rpt_1735000101_aaaaaaaa", alloc),
			local_id  = _clone_str_or_empty("0001", alloc),
			remote_id = _clone_str_or_empty("42", alloc),
			status    = .Open,
			title     = _clone_str_or_empty("Tracks remote 42", alloc),
			allocator = alloc,
		},
		body      = _clone_str_or_empty("body1\n", alloc),
		allocator = alloc,
	}
	defer report_doc_destroy(&doc1)
	p1, e1 := write_local_report(tmp_dir, tmp_dir, &doc1, alloc)
	defer report_error_destroy(&e1)
	defer _delete_str(p1, alloc)
	testing.expect(t, report_err_ok(e1), "write doc1")

	// Before doc3 exists, "#1" MUST NOT match local 0001 (which tracks #42)!
	f_miss, em_miss := find_local_report(tmp_dir, "#1", alloc)
	defer report_doc_destroy(&f_miss)
	defer report_error_destroy(&em_miss)
	testing.expect_value(t, em_miss.kind, Report_Error_Kind.Not_Found)

	// Unpushed draft 0002 MUST NOT match "#2"!
	doc2 := Report_Doc{
		meta = Report_Meta{
			report_id = _clone_str_or_empty("rpt_1735000102_bbbbbbbb", alloc),
			local_id  = _clone_str_or_empty("0002", alloc),
			remote_id = "",
			status    = .Draft,
			title     = _clone_str_or_empty("Unpushed draft 0002", alloc),
			allocator = alloc,
		},
		body      = _clone_str_or_empty("body2\n", alloc),
		allocator = alloc,
	}
	defer report_doc_destroy(&doc2)
	p2, e2 := write_local_report(tmp_dir, tmp_dir, &doc2, alloc)
	defer report_error_destroy(&e2)
	defer _delete_str(p2, alloc)
	testing.expect(t, report_err_ok(e2), "write doc2")

	f_draft, em_draft := find_local_report(tmp_dir, "#2", alloc)
	defer report_doc_destroy(&f_draft)
	defer report_error_destroy(&em_draft)
	testing.expect_value(t, em_draft.kind, Report_Error_Kind.Not_Found)

	// Local 0003 tracks remote #1 -> "#1" and "#0001" MUST match 0003!
	doc3 := Report_Doc{
		meta = Report_Meta{
			report_id = _clone_str_or_empty("rpt_1735000103_cccccccc", alloc),
			local_id  = _clone_str_or_empty("0003", alloc),
			remote_id = _clone_str_or_empty("1", alloc),
			status    = .Open,
			title     = _clone_str_or_empty("Tracks remote 1", alloc),
			allocator = alloc,
		},
		body      = _clone_str_or_empty("body3\n", alloc),
		allocator = alloc,
	}
	defer report_doc_destroy(&doc3)
	p3, e3 := write_local_report(tmp_dir, tmp_dir, &doc3, alloc)
	defer report_error_destroy(&e3)
	defer _delete_str(p3, alloc)
	testing.expect(t, report_err_ok(e3), "write doc3")

	f_hit, em_hit := find_local_report(tmp_dir, "#0001", alloc)
	defer report_doc_destroy(&f_hit)
	defer report_error_destroy(&em_hit)
	testing.expect(t, report_err_ok(em_hit), "#0001 must match local report tracking remote #1")
	testing.expect_value(t, f_hit.meta.local_id, "0003")
	testing.expect_value(t, f_hit.meta.remote_id, "1")
}

@(test)
test_redteam_bug4_closed_github_issue_overrides_stale_labels :: proc(t: ^testing.T) {
	alloc := context.allocator
	st := Mock_Gh_State{
		view_json = `{"number":88,"title":"Manually closed","state":"CLOSED","url":"https://github.com/acme/mimir/issues/88","body":"","labels":[{"name":"mimir-report"},{"name":"status:open"}],"comments":[],"createdAt":"2026-12-25T08:00:00Z","updatedAt":"2026-12-25T09:00:00Z"}`,
		alloc     = alloc,
	}
	defer mock_gh_state_destroy(&st)
	runner := Gh_Runner{exec = mock_gh_exec, user_data = &st, gh_bin = "gh"}
	cfg := User_Config{backend = .Github, github_repo = "acme/mimir", label = "mimir-report"}

	iss1, err1 := backend_get(&cfg, "88", alloc, &runner)
	defer report_error_destroy(&err1)
	defer remote_issue_destroy(&iss1)
	testing.expect(t, report_err_ok(err1), "get closed issue with stale status:open")
	testing.expect_value(t, iss1.meta.status, Report_Status.Verified)

	st.view_json = `{"number":89,"title":"Manually closed fixed","state":"CLOSED","url":"https://github.com/acme/mimir/issues/89","body":"","labels":[{"name":"mimir-report"},{"name":"status:fixed"}],"comments":[],"createdAt":"2026-12-25T08:00:00Z","updatedAt":"2026-12-25T09:00:00Z"}`
	iss2, err2 := backend_get(&cfg, "89", alloc, &runner)
	defer report_error_destroy(&err2)
	defer remote_issue_destroy(&iss2)
	testing.expect(t, report_err_ok(err2), "get closed issue with stale status:fixed")
	testing.expect_value(t, iss2.meta.status, Report_Status.Verified)
}

@(test)
test_redteam_bug6_github_list_respects_limit_and_bug7_hints :: proc(t: ^testing.T) {
	alloc := context.allocator

	// BUG-6: backend_list forwards limit (up to 500) to gh issue list --limit=<N>.
	st := Mock_Gh_State{dedup_json = `[]`, alloc = alloc}
	defer mock_gh_state_destroy(&st)
	runner := Gh_Runner{exec = mock_gh_exec, user_data = &st, gh_bin = "gh"}
	cfg := User_Config{backend = .Github, github_repo = "acme/mimir", label = "mimir-report"}

	l1, e1 := backend_list(&cfg, .All, alloc, &runner, 201)
	defer report_error_destroy(&e1)
	defer remote_issues_destroy(l1, alloc)
	testing.expect(t, report_err_ok(e1), "github list with limit=201")
	testing.expect(t, len(st.calls) == 1 && strings.contains(st.calls[0], "--limit=201"), "must pass --limit=201 to gh")

	l2, e2 := backend_list(&cfg, .All, alloc, &runner, 999)
	defer report_error_destroy(&e2)
	defer remote_issues_destroy(l2, alloc)
	testing.expect(t, report_err_ok(e2), "github list with limit=999 clamped")
	testing.expect(t, len(st.calls) == 2 && strings.contains(st.calls[1], "--limit=500"), "must clamp --limit to 500")

	// BUG-7: stale 'mimir report setup' hints replaced with 'mimir report config'.
	empty_local := User_Config{backend = .Local}
	l3, e3 := backend_list(&empty_local, .All, alloc)
	defer report_error_destroy(&e3)
	defer remote_issues_destroy(l3, alloc)
	testing.expect_value(t, e3.kind, Report_Error_Kind.Usage_Or_Config)
	testing.expect(t, strings.contains(e3.hint, "mimir report config"), "hint must reference 'mimir report config'")
	testing.expect(t, !strings.contains(e3.hint, "report setup"), "hint must not reference stale 'report setup'")
}
