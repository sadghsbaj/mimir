#+vet explicit-allocators
package mimir_cli

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "mimir:arena"
import test_core "mimir_test:core"
import json "../json"
import report "../report"

@(private = "file")
_Report_Cap :: struct {
	code:   Exit_Code,
	stdout: string,
	stderr: string,
	out_sb: strings.Builder,
	err_sb: strings.Builder,
}

@(private = "file", require_results)
_report_cap :: proc(
	args: []string,
	cwd: string,
	allocator: mem.Allocator,
) -> _Report_Cap {
	cap: _Report_Cap
	strings.builder_init(&cap.out_sb, allocator)
	strings.builder_init(&cap.err_sb, allocator)

	io_ctx := Run_IO{
		stdout = strings.to_writer(&cap.out_sb),
		stderr = strings.to_writer(&cap.err_sb),
		cwd    = cwd,
	}
	cap.code = run(args, io_ctx, allocator)
	cap.stdout = strings.to_string(cap.out_sb)
	cap.stderr = strings.to_string(cap.err_sb)
	return cap
}

@(private = "file")
_report_cap_destroy :: proc(cap: ^_Report_Cap) {
	strings.builder_destroy(&cap.out_sb)
	strings.builder_destroy(&cap.err_sb)
	cap^ = {}
}

@(private = "file")
_assert_valid_jsonl :: proc(t: ^testing.T, text: string, min_lines: int) {
	testing.expect(t, len(text) > 0 && text[len(text) - 1] == '\n', "JSONL output must be non-empty and end with LF")
	count := 0
	rem := text
	for line in strings.split_lines_iterator(&rem) {
		if len(line) == 0 {
			continue
		}
		pa: arena.Arena
		testing.expect_value(
			t,
			arena.init(&pa, arena.Arena_Options{mode = .Growing_VM, reserve_size = 128 * mem.Kilobyte, commit_size = 16 * mem.Kilobyte}),
			nil,
		)
		parsed := json.parse_string(&pa, line)
		ok := !parsed.has_errors && parsed.doc != nil && parsed.doc.has_root
		if ok {
			_, is_obj := json.value_object(&parsed.doc.root)
			ok = is_obj
		}
		arena.destroy(&pa)
		testing.expect(t, ok, "every JSONL line must be a valid RFC 8259 JSON object")
		count += 1
	}
	testing.expect(t, count >= min_lines, "JSONL line count below expected minimum")
}

@(private = "file")
_save_restore_env :: proc(key: string, alloc: mem.Allocator) -> (val: string, had: bool) {
	return os.lookup_env(key, alloc)
}

@(private = "file")
_restore_env :: proc(key: string, val: string, had: bool, alloc: mem.Allocator) {
	if had {
		_ = os.set_env(key, val)
		delete(val, alloc)
	} else {
		_ = os.unset_env(key)
	}
}

@(private = "file")
_report_env_mu: sync.Mutex

@(private = "file")
_run_git_setup :: proc(t: ^testing.T, dir: string, args: []string, alloc: mem.Allocator) {
	argv, aerr := make([]string, len(args) + 1, alloc)
	testing.expect_value(t, aerr, mem.Allocator_Error.None)
	defer delete(argv, alloc)
	argv[0] = "git"
	for arg, i in args {
		argv[i + 1] = arg
	}
	env_ov := [2]test_core.Env_Var{
		{key = "GIT_CONFIG_GLOBAL", value = "/dev/null"},
		{key = "GIT_CONFIG_SYSTEM", value = "/dev/null"},
	}
	res := test_core.run_command_with_pgid_timeout(
		test_core.Proc_Options{
			argv          = argv,
			working_dir   = dir,
			env_overrides = env_ov[:],
			timeout_ms    = 5_000,
			kill_grace_ms = 250,
		},
		alloc,
	)
	testing.expect(t, res.err == .None && res.exited && res.exit_code == 0, "git setup command must succeed")
}

// =============================================================================
// 1. `mimir report config` Show / Set / Merge / Inference / Validation + Help
// =============================================================================

@(test)
test_report_config_and_help_and_nul :: proc(t: ^testing.T) {
	sync.mutex_lock(&_report_env_mu)
	defer sync.mutex_unlock(&_report_env_mu)

	alloc := context.allocator

	tmp_root, terr := os.make_directory_temp("", "mimir-cli-rpt-cfg-*", alloc)
	testing.expect_value(t, terr, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	old_cfg, had_cfg := _save_restore_env("MIMIR_REPORT_CONFIG", alloc)
	defer _restore_env("MIMIR_REPORT_CONFIG", old_cfg, had_cfg, alloc)

	cfg_path, _ := os.join_path({tmp_root, "cfg", "report.toml"}, alloc)
	defer delete(cfg_path, alloc)
	local_store, _ := os.join_path({tmp_root, "shared-store"}, alloc)
	defer delete(local_store, alloc)

	_ = os.set_env("MIMIR_REPORT_CONFIG", cfg_path)

	// Per-subcommand --help works for all 11 subcommands.
	for sub in ([?]string{"config", "new", "list", "push", "sync", "inbox", "show", "resolve", "verify", "reopen", "delete"}) {
		ch := _report_cap({"report", sub, "--help"}, tmp_root, alloc)
		defer _report_cap_destroy(&ch)
		testing.expect_value(t, ch.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(ch.stdout, "usage: mimir report "), "subcommand help must contain usage")
		testing.expect_value(t, len(ch.stderr), 0)
	}

	// NUL byte rejection (text + --json).
	{
		c1 := _report_cap({"report", "list", "--status", "all\x00bad"}, tmp_root, alloc)
		defer _report_cap_destroy(&c1)
		testing.expect_value(t, c1.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, strings.contains(c1.stderr, "NUL"))

		c2 := _report_cap({"report", "list", "--json", "--status", "all\x00bad"}, tmp_root, alloc)
		defer _report_cap_destroy(&c2)
		testing.expect_value(t, c2.code, Exit_Code.Usage_Or_Config)
		_assert_valid_jsonl(t, c2.stderr, 1)
	}

	// 1. Show missing config (default local, exists=false).
	{
		c := _report_cap({"report", "config", "--show", "--json"}, tmp_root, alloc)
		defer _report_cap_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		_assert_valid_jsonl(t, c.stdout, 1)
		testing.expect(t, strings.contains(c.stdout, `"exists":false`))
		testing.expect(t, strings.contains(c.stdout, `"backend":"local"`))
		testing.expect(t, !os.exists(cfg_path), "--show must not create report.toml")
	}

	// 2. --local-dir without --backend implies backend = local.
	{
		c := _report_cap({"report", "config", "--local-dir", local_store, "--label", "custom-bug"}, tmp_root, alloc)
		defer _report_cap_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, os.is_file(cfg_path), "report.toml must be written")
		testing.expect(t, strings.contains(c.stdout, "backend: local"))
		testing.expect(t, strings.contains(c.stdout, "label: custom-bug"))
	}

	// 3. --repo without --backend implies backend = github AND merges existing label/local_dir!
	{
		c := _report_cap({"report", "config", "--repo", "acme/mimir", "--json"}, tmp_root, alloc)
		defer _report_cap_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		_assert_valid_jsonl(t, c.stdout, 1)
		testing.expect(t, strings.contains(c.stdout, `"backend":"github"`))
		testing.expect(t, strings.contains(c.stdout, `"github_repo":"acme/mimir"`))
		testing.expect(t, strings.contains(c.stdout, `"label":"custom-bug"`), "merge must preserve existing label")
	}

	// 4. Validation rejects bad repo, bad label, and --show combined with mutating flags.
	{
		c1 := _report_cap({"report", "config", "--repo", "-bad/repo", "--json"}, tmp_root, alloc)
		defer _report_cap_destroy(&c1)
		testing.expect_value(t, c1.code, Exit_Code.Usage_Or_Config)
		_assert_valid_jsonl(t, c1.stderr, 1)

		c2 := _report_cap({"report", "config", "--label", "bad,comma"}, tmp_root, alloc)
		defer _report_cap_destroy(&c2)
		testing.expect_value(t, c2.code, Exit_Code.Usage_Or_Config)

		c3 := _report_cap({"report", "config", "--show", "--backend", "local"}, tmp_root, alloc)
		defer _report_cap_destroy(&c3)
		testing.expect_value(t, c3.code, Exit_Code.Usage_Or_Config)
	}
}

// =============================================================================
// 2. Full Bidirectional Lifecycle (Local Backend) + Secret Scan + Repro + Sync
// =============================================================================

@(test)
test_report_full_lifecycle_local_backend :: proc(t: ^testing.T) {
	sync.mutex_lock(&_report_env_mu)
	defer sync.mutex_unlock(&_report_env_mu)

	alloc := context.allocator

	tmp_root, terr := os.make_directory_temp("", "mimir-cli-rpt-e2e-*", alloc)
	testing.expect_value(t, terr, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	old_cfg, had_cfg := _save_restore_env("MIMIR_REPORT_CONFIG", alloc)
	defer _restore_env("MIMIR_REPORT_CONFIG", old_cfg, had_cfg, alloc)

	cfg_path, _ := os.join_path({tmp_root, "report.toml"}, alloc)
	defer delete(cfg_path, alloc)
	shared_dir, _ := os.join_path({tmp_root, "remote-store"}, alloc)
	defer delete(shared_dir, alloc)
	proj_dir, _ := os.join_path({tmp_root, "consumer-app"}, alloc)
	defer delete(proj_dir, alloc)
	mimir_dev_dir, _ := os.join_path({tmp_root, "mimir-dev"}, alloc)
	defer delete(mimir_dev_dir, alloc)

	testing.expect_value(t, os.make_directory_all(proj_dir), nil)
	testing.expect_value(t, os.make_directory_all(mimir_dev_dir), nil)

	// Initialize a minimal git repo in mimir_dev_dir to test commit auto-detection on resolve!
	_run_git_setup(t, mimir_dev_dir, {"init", "-q"}, alloc)
	_run_git_setup(t, mimir_dev_dir, {"config", "user.email", "dev@example.com"}, alloc)
	_run_git_setup(t, mimir_dev_dir, {"config", "user.name", "Mimir Dev"}, alloc)
	dev_file, _ := os.join_path({mimir_dev_dir, "fix.txt"}, alloc)
	defer delete(dev_file, alloc)
	testing.expect_value(t, os.write_entire_file(dev_file, "fix\n"), nil)
	_run_git_setup(t, mimir_dev_dir, {"add", "fix.txt"}, alloc)
	_run_git_setup(t, mimir_dev_dir, {"commit", "-q", "-m", "fix bug"}, alloc)

	_ = os.set_env("MIMIR_REPORT_CONFIG", cfg_path)

	// Configure local backend.
	{
		c := _report_cap({"report", "config", "--backend", "local", "--local-dir", shared_dir}, proj_dir, alloc)
		defer _report_cap_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
	}

	// Read-only commands MUST NOT create .mimir/ before any write!
	{
		c1 := _report_cap({"report", "list"}, proj_dir, alloc)
		defer _report_cap_destroy(&c1)
		testing.expect_value(t, c1.code, Exit_Code.Ok)

		c2 := _report_cap({"report", "inbox"}, mimir_dev_dir, alloc)
		defer _report_cap_destroy(&c2)
		testing.expect_value(t, c2.code, Exit_Code.Ok)

		c3 := _report_cap({"report", "show", "0001"}, proj_dir, alloc)
		defer _report_cap_destroy(&c3)
		testing.expect_value(t, c3.code, Exit_Code.Diag_Error)

		c4 := _report_cap({"report", "sync"}, proj_dir, alloc)
		defer _report_cap_destroy(&c4)
		testing.expect_value(t, c4.code, Exit_Code.Ok)

		mimir_dir, _ := os.join_path({proj_dir, ".mimir"}, alloc)
		defer delete(mimir_dir, alloc)
		testing.expect(t, !os.exists(mimir_dir), "read-only commands must NEVER create .mimir/")
	}

	// A sentinel file controls whether the repro script fails or passes!
	sentinel_path, _ := os.join_path({proj_dir, "fixed.flag"}, alloc)
	defer delete(sentinel_path, alloc)
	repro_cmd := fmt.aprintf("test -f '%s'", sentinel_path, allocator = alloc)
	defer delete(repro_cmd, alloc)

	// 1. `new` creates local draft + <cache_dir>/.gitignore + _template.md.
	// Also test mutual exclusion with --body-file.
	{
		c_bad := _report_cap({"report", "new", "--title", "Bad", "--body-file", "x.md", "--repro", "true"}, proj_dir, alloc)
		defer _report_cap_destroy(&c_bad)
		testing.expect_value(t, c_bad.code, Exit_Code.Usage_Or_Config)
	}
	{
		c := _report_cap(
			{
				"report", "new",
				"--title", "False positive X12345 on Svelte snippet",
				"--cmd", "mimir lint src/App.svelte",
				"--code", "X12345",
				"--repro", repro_cmd,
				"--expected", "0 diagnostics",
				"--observed", "X12345 reported",
				"--workaround", "disable comment",
				"--json",
			},
			proj_dir,
			alloc,
		)
		defer _report_cap_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		_assert_valid_jsonl(t, c.stdout, 1)
		testing.expect(t, strings.contains(c.stdout, `"local_id":"0001"`))
		testing.expect(t, strings.contains(c.stdout, `"status":"draft"`))

		gi, _ := os.join_path({proj_dir, ".mimir", "cache", ".gitignore"}, alloc)
		defer delete(gi, alloc)
		testing.expect(t, os.is_file(gi), "<cache_dir>/.gitignore must be created")

		tmpl, _ := os.join_path({proj_dir, ".mimir", "cache", "reports", "_template.md"}, alloc)
		defer delete(tmpl, alloc)
		testing.expect(t, os.is_file(tmpl), "_template.md must be created")
	}

	// 2. `new --push` with secret in observed -> blocks push with exit 2 (secret_detected), PRESERVES local draft!
	{
		c := _report_cap(
			{
				"report", "new",
				"--title", "Leaked token draft",
				"--observed", "token=ghp_1234567890abcdef123456",
				"--push",
				"--json",
			},
			proj_dir,
			alloc,
		)
		defer _report_cap_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		_assert_valid_jsonl(t, c.stderr, 1)
		testing.expect(t, strings.contains(c.stderr, `"kind":"secret_detected"`))
		testing.expect(t, strings.contains(c.stderr, "github_token"))
		testing.expect(t, strings.contains(c.stderr, "local draft preserved"))

		// Draft 0002 MUST exist locally!
		cl := _report_cap({"report", "list", "--status", "draft", "--json"}, proj_dir, alloc)
		defer _report_cap_destroy(&cl)
		testing.expect_value(t, cl.code, Exit_Code.Ok)
		_assert_valid_jsonl(t, cl.stdout, 3)
		testing.expect(t, strings.contains(cl.stdout, `"local_id":"0002"`))
	}

	// 3. `push 0002` blocks on secret; `push 0002 --allow-secrets` succeeds!
	{
		c_blk := _report_cap({"report", "push", "0002"}, proj_dir, alloc)
		defer _report_cap_destroy(&c_blk)
		testing.expect_value(t, c_blk.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, strings.contains(c_blk.stderr, "github_token"))

		c_dry := _report_cap({"report", "push", "0001", "--dry-run", "--json"}, proj_dir, alloc)
		defer _report_cap_destroy(&c_dry)
		testing.expect_value(t, c_dry.code, Exit_Code.Ok)
		_assert_valid_jsonl(t, c_dry.stdout, 2)
		testing.expect(t, strings.contains(c_dry.stdout, `"dry_run":true`))

		// Push 0001 normally -> becomes remote #1.
		c_p1 := _report_cap({"report", "push", "0001", "--json"}, proj_dir, alloc)
		defer _report_cap_destroy(&c_p1)
		testing.expect_value(t, c_p1.code, Exit_Code.Ok)
		_assert_valid_jsonl(t, c_p1.stdout, 2)
		testing.expect(t, strings.contains(c_p1.stdout, `"remote_id":"1"`))

		// Duplicate push 0001 is idempotent!
		c_dup := _report_cap({"report", "push", "0001", "--json"}, proj_dir, alloc)
		defer _report_cap_destroy(&c_dup)
		testing.expect_value(t, c_dup.code, Exit_Code.Ok)
		_assert_valid_jsonl(t, c_dup.stdout, 2)
		testing.expect(t, strings.contains(c_dup.stdout, `"already_pushed":true`))

		// Push 0002 with --allow-secrets -> becomes remote #2.
		c_p2 := _report_cap({"report", "push", "0002", "--allow-secrets"}, proj_dir, alloc)
		defer _report_cap_destroy(&c_p2)
		testing.expect_value(t, c_p2.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c_p2.stdout, "#2"))
	}

	// 4. `inbox` from mimir_dev_dir (NO mimir.toml!) shows actionable reports (#1 and #2) + --limit warning.
	{
		ci := _report_cap({"report", "inbox", "--project", "consumer-app", "--json"}, mimir_dev_dir, alloc)
		defer _report_cap_destroy(&ci)
		testing.expect_value(t, ci.code, Exit_Code.Ok)
		_assert_valid_jsonl(t, ci.stdout, 3)
		testing.expect(t, strings.contains(ci.stdout, `"remote_id":"1"`))
		testing.expect(t, strings.contains(ci.stdout, `"remote_id":"2"`))

		// --limit 1 warns on truncation.
		ci_lim := _report_cap({"report", "inbox", "--limit", "1"}, mimir_dev_dir, alloc)
		defer _report_cap_destroy(&ci_lim)
		testing.expect_value(t, ci_lim.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(ci_lim.stderr, "warning:"), "must warn when len == limit")
	}

	// 5. `show` local vs `#1` remote direct vs remote fallback.
	{
		cs_loc := _report_cap({"report", "show", "0001", "--json"}, proj_dir, alloc)
		defer _report_cap_destroy(&cs_loc)
		testing.expect_value(t, cs_loc.code, Exit_Code.Ok)
		_assert_valid_jsonl(t, cs_loc.stdout, 1)
		testing.expect(t, strings.contains(cs_loc.stdout, `"source":"local"`))

		cs_rem := _report_cap({"report", "show", "#1", "--json"}, proj_dir, alloc)
		defer _report_cap_destroy(&cs_rem)
		testing.expect_value(t, cs_rem.code, Exit_Code.Ok)
		_assert_valid_jsonl(t, cs_rem.stdout, 1)
		testing.expect(t, strings.contains(cs_rem.stdout, `"source":"remote"`))

		cs_fb := _report_cap({"report", "show", "1", "--json"}, mimir_dev_dir, alloc)
		defer _report_cap_destroy(&cs_fb)
		testing.expect_value(t, cs_fb.code, Exit_Code.Ok)
		_assert_valid_jsonl(t, cs_fb.stdout, 1)
		testing.expect(t, strings.contains(cs_fb.stdout, `"source":"remote"`))
	}

	// 6. `resolve #1` from mimir_dev_dir auto-detects git HEAD commit & UTC commit time!
	{
		cr := _report_cap({"report", "resolve", "#1", "--note", "Fixed snippet scope lookup", "--json"}, mimir_dev_dir, alloc)
		defer _report_cap_destroy(&cr)
		testing.expect_value(t, cr.code, Exit_Code.Ok)
		_assert_valid_jsonl(t, cr.stdout, 1)
		testing.expect(t, strings.contains(cr.stdout, `"status":"fixed"`))
		testing.expect(t, strings.contains(cr.stdout, `"note":"Fixed snippet scope lookup"`))
	}

	// 7. `sync` in consumer-app pulls fixed status, computes freshness, prints guidance + fix_note!
	{
		cs := _report_cap({"report", "sync", "--json"}, proj_dir, alloc)
		defer _report_cap_destroy(&cs)
		testing.expect_value(t, cs.code, Exit_Code.Ok)
		_assert_valid_jsonl(t, cs.stdout, 3)
		testing.expect(t, strings.contains(cs.stdout, `"status":"fixed"`))
		testing.expect(t, strings.contains(cs.stdout, `"fix_note":"Fixed snippet scope lookup"`))
		testing.expect(t, strings.contains(cs.stdout, `"guidance":"`), "must include freshness guidance")
	}

	// 8. `reopen 0001` reopens remote & local report.
	{
		cro := _report_cap({"report", "reopen", "0001", "--note", "Still fails inside nested each", "--json"}, proj_dir, alloc)
		defer _report_cap_destroy(&cro)
		testing.expect_value(t, cro.code, Exit_Code.Ok)
		_assert_valid_jsonl(t, cro.stdout, 1)
		testing.expect(t, strings.contains(cro.stdout, `"status":"reopened"`))
		testing.expect(t, strings.contains(cro.stdout, `"local_updated":true`))
	}

	// 9. Resolve again with explicit commit, then sync.
	{
		cr2 := _report_cap({"report", "resolve", "#1", "--commit", "abcdef123456", "--note", "Handled nested each blocks"}, mimir_dev_dir, alloc)
		defer _report_cap_destroy(&cr2)
		testing.expect_value(t, cr2.code, Exit_Code.Ok)

		cs2 := _report_cap({"report", "sync"}, proj_dir, alloc)
		defer _report_cap_destroy(&cs2)
		testing.expect_value(t, cs2.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(cs2.stdout, "status=fixed"))
		testing.expect(t, strings.contains(cs2.stdout, "Handled nested each blocks"))
	}

	// 10. `verify 0001 --run-repro` when repro FAILS -> exit 1, remote MUST remain fixed (NOT closed)!
	{
		cv_fail := _report_cap({"report", "verify", "0001", "--run-repro", "--json"}, proj_dir, alloc)
		defer _report_cap_destroy(&cv_fail)
		testing.expect_value(t, cv_fail.code, Exit_Code.Diag_Error)
		_assert_valid_jsonl(t, cv_fail.stderr, 1)
		testing.expect(t, strings.contains(cv_fail.stderr, `"kind":"repro_failed"`))

		// Remote #1 must STILL be status=fixed!
		chk := _report_cap({"report", "show", "#1", "--json"}, proj_dir, alloc)
		defer _report_cap_destroy(&chk)
		testing.expect_value(t, chk.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(chk.stdout, `"status":"fixed"`))
	}

	// 11. P0 SECURITY: `verify #1 --run-repro` from mimir_dev_dir (no local file!) MUST fail with exit 2!
	{
		cv_sec := _report_cap({"report", "verify", "#1", "--run-repro", "--json"}, mimir_dev_dir, alloc)
		defer _report_cap_destroy(&cv_sec)
		testing.expect_value(t, cv_sec.code, Exit_Code.Usage_Or_Config)
		_assert_valid_jsonl(t, cv_sec.stderr, 1)
		testing.expect(t, strings.contains(cv_sec.stderr, "local workspace report file"))
	}

	// 12. Make repro PASS -> `verify 0001 --run-repro` closes remote #1 AND deletes local 0001!
	testing.expect_value(t, os.write_entire_file(sentinel_path, "fixed\n"), nil)
	{
		cv_ok := _report_cap({"report", "verify", "0001", "--run-repro", "--note", "Confirmed fixed", "--json"}, proj_dir, alloc)
		defer _report_cap_destroy(&cv_ok)
		testing.expect_value(t, cv_ok.code, Exit_Code.Ok)
		_assert_valid_jsonl(t, cv_ok.stdout, 1)
		testing.expect(t, strings.contains(cv_ok.stdout, `"status":"verified"`))
		testing.expect(t, strings.contains(cv_ok.stdout, `"repro_ran":true`))
		testing.expect(t, strings.contains(cv_ok.stdout, `"repro_exit":0`))
		testing.expect(t, strings.contains(cv_ok.stdout, `"local_deleted":true`))

		// Local 0001 must be deleted; remote #1 must be verified.
		cl_after := _report_cap({"report", "list", "--json"}, proj_dir, alloc)
		defer _report_cap_destroy(&cl_after)
		testing.expect_value(t, cl_after.code, Exit_Code.Ok)
		testing.expect(t, !strings.contains(cl_after.stdout, `"local_id":"0001"`), "local 0001 must be deleted after verify")

		cr_after := _report_cap({"report", "show", "#1", "--json"}, proj_dir, alloc)
		defer _report_cap_destroy(&cr_after)
		testing.expect_value(t, cr_after.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(cr_after.stdout, `"status":"verified"`))
	}

	// 13. `verify 0002 --keep-local` marks local verified without deleting; then `delete 0002` deletes local only!
	{
		cv_keep := _report_cap({"report", "verify", "0002", "--keep-local", "--json"}, proj_dir, alloc)
		defer _report_cap_destroy(&cv_keep)
		testing.expect_value(t, cv_keep.code, Exit_Code.Ok)
		_assert_valid_jsonl(t, cv_keep.stdout, 1)
		testing.expect(t, strings.contains(cv_keep.stdout, `"local_kept":true`))
		testing.expect(t, strings.contains(cv_keep.stdout, `"local_deleted":false`))

		cdel := _report_cap({"report", "delete", "0002", "--json"}, proj_dir, alloc)
		defer _report_cap_destroy(&cdel)
		testing.expect_value(t, cdel.code, Exit_Code.Ok)
		_assert_valid_jsonl(t, cdel.stdout, 1)
		testing.expect(t, strings.contains(cdel.stdout, `"local_id":"0002"`))

		// Remote #2 MUST still exist after local delete!
		c_rem2 := _report_cap({"report", "show", "#2"}, proj_dir, alloc)
		defer _report_cap_destroy(&c_rem2)
		testing.expect_value(t, c_rem2.code, Exit_Code.Ok)
	}
}

// =============================================================================
// 3. GitHub Backend CLI E2E via Fake `MIMIR_GH_BIN` Shell Shim + Custom cache_dir
// =============================================================================

@(test)
test_report_github_shim_and_custom_cache_dir :: proc(t: ^testing.T) {
	sync.mutex_lock(&_report_env_mu)
	defer sync.mutex_unlock(&_report_env_mu)

	alloc := context.allocator

	tmp_root, terr := os.make_directory_temp("", "mimir-cli-rpt-gh-*", alloc)
	testing.expect_value(t, terr, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	old_cfg, had_cfg := _save_restore_env("MIMIR_REPORT_CONFIG", alloc)
	defer _restore_env("MIMIR_REPORT_CONFIG", old_cfg, had_cfg, alloc)
	old_gh, had_gh := _save_restore_env("MIMIR_GH_BIN", alloc)
	defer _restore_env("MIMIR_GH_BIN", old_gh, had_gh, alloc)

	cfg_path, _ := os.join_path({tmp_root, "report.toml"}, alloc)
	defer delete(cfg_path, alloc)
	proj_dir, _ := os.join_path({tmp_root, "custom-proj"}, alloc)
	defer delete(proj_dir, alloc)
	testing.expect_value(t, os.make_directory_all(proj_dir), nil)

	// Configure custom [workspace].cache_dir in mimir.toml to verify read-only non-creation & write placement!
	mimir_toml, _ := os.join_path({proj_dir, "mimir.toml"}, alloc)
	defer delete(mimir_toml, alloc)
	testing.expect_value(
		t,
		os.write_entire_file(
			mimir_toml,
			"[workspace]\ninclude = [\"src/**\"]\nignore = [\".git/**\"]\nrespect_gitignore = true\nthreads = 0\ncache_dir = \".custom-cache\"\n",
		),
		nil,
	)

	// Read-only list must NOT create .custom-cache!
	{
		cl := _report_cap({"report", "list"}, proj_dir, alloc)
		defer _report_cap_destroy(&cl)
		testing.expect_value(t, cl.code, Exit_Code.Ok)
		custom_cache, _ := os.join_path({proj_dir, ".custom-cache"}, alloc)
		defer delete(custom_cache, alloc)
		testing.expect(t, !os.exists(custom_cache), "read-only list must never create custom cache_dir")
	}

	// Build a stateful fake `gh` shell shim backed by files in tmp_root/gh-state.
	gh_state_dir, _ := os.join_path({tmp_root, "gh-state"}, alloc)
	defer delete(gh_state_dir, alloc)
	testing.expect_value(t, os.make_directory_all(gh_state_dir), nil)

	gh_shim_path, _ := os.join_path({tmp_root, "fake-gh.sh"}, alloc)
	defer delete(gh_shim_path, alloc)

	shim_script, shim_err := strings.concatenate(
		{
			"#!/bin/sh\nset -eu\nSTATE=\"",
			gh_state_dir,
			"\"\n",
			`sub1="${1:-}"
sub2="${2:-}"
if [ "$sub1" = "issue" ] && [ "$sub2" = "list" ]; then
  if [ -f "$STATE/issue.json" ]; then
    printf '['
    cat "$STATE/issue.json"
    printf ']\n'
  else
    printf '[]\n'
  fi
  exit 0
fi
if [ "$sub1" = "issue" ] && [ "$sub2" = "create" ]; then
  body_file=""
  for a in "$@"; do
    case "$a" in
      --body-file=*) body_file="${a#--body-file=}" ;;
    esac
  done
  if [ -n "$body_file" ]; then
    cp "$body_file" "$STATE/body.md"
  fi
  printf 'OPEN' > "$STATE/state.txt"
  printf 'status:open' > "$STATE/status_label.txt"
  cat > "$STATE/issue.json" <<'JSONEOF'
{"number":42,"title":"GH shim bug","state":"OPEN","url":"https://github.com/acme/mimir/issues/42","body":"<!-- mimir-report:v1 {\"report_id\":\"rpt_gh_1\",\"local_id\":\"0001\",\"status\":\"open\",\"title\":\"GH shim bug\",\"project\":\"custom-proj\"} -->\n\n## Reproduce\n","labels":[{"name":"mimir-report"},{"name":"status:open"}],"comments":[],"createdAt":"2026-12-25T10:00:00Z","updatedAt":"2026-12-25T10:00:00Z"}
JSONEOF
  printf 'https://github.com/acme/mimir/issues/42\n'
  exit 0
fi
if [ "$sub1" = "issue" ] && [ "$sub2" = "comment" ]; then
  body_file=""
  for a in "$@"; do
    case "$a" in
      --body-file=*) body_file="${a#--body-file=}" ;;
    esac
  done
  if [ -n "$body_file" ]; then
    cp "$body_file" "$STATE/last_comment.md"
  fi
  exit 0
fi
if [ "$sub1" = "issue" ] && [ "$sub2" = "edit" ]; then
  for a in "$@"; do
    case "$a" in
      --add-label=status:fixed)
        printf 'status:fixed' > "$STATE/status_label.txt"
        cat > "$STATE/issue.json" <<'JSONEOF'
{"number":42,"title":"GH shim bug","state":"OPEN","url":"https://github.com/acme/mimir/issues/42","body":"<!-- mimir-report:v1 {\"report_id\":\"rpt_gh_1\",\"local_id\":\"0001\",\"status\":\"open\",\"title\":\"GH shim bug\",\"project\":\"custom-proj\"} -->\n\n## Reproduce\n","labels":[{"name":"mimir-report"},{"name":"status:fixed"}],"comments":[{"body":"<!-- mimir-report-resolve:v1 {\"commit\":\"deadbeef1234\",\"commit_time\":\"2026-12-25T11:00:00Z\",\"fixed_at\":\"2026-12-25T11:05:00Z\",\"note\":\"fixed via gh shim\"} -->\n\nResolved"}],"createdAt":"2026-12-25T10:00:00Z","updatedAt":"2026-12-25T11:05:00Z"}
JSONEOF
        ;;
      --add-label=status:verified)
        printf 'status:verified' > "$STATE/status_label.txt"
        ;;
    esac
  done
  exit 0
fi
if [ "$sub1" = "issue" ] && [ "$sub2" = "close" ]; then
  printf 'CLOSED' > "$STATE/state.txt"
  cat > "$STATE/issue.json" <<'JSONEOF'
{"number":42,"title":"GH shim bug","state":"CLOSED","url":"https://github.com/acme/mimir/issues/42","body":"<!-- mimir-report:v1 {\"report_id\":\"rpt_gh_1\",\"local_id\":\"0001\",\"status\":\"open\",\"title\":\"GH shim bug\",\"project\":\"custom-proj\"} -->\n\n## Reproduce\n","labels":[{"name":"mimir-report"},{"name":"status:verified"}],"comments":[{"body":"<!-- mimir-report-verify:v1 {\"at\":\"2026-12-25T12:00:00Z\",\"note\":\"verified\"} -->\n\nVerified"}],"createdAt":"2026-12-25T10:00:00Z","updatedAt":"2026-12-25T12:00:00Z"}
JSONEOF
  exit 0
fi
if [ "$sub1" = "issue" ] && [ "$sub2" = "view" ]; then
  cat "$STATE/issue.json"
  exit 0
fi
echo "unexpected fake-gh invocation: $*" >&2
exit 1
`,
		},
		alloc,
	)
	testing.expect_value(t, shim_err, mem.Allocator_Error.None)
	defer delete(shim_script, alloc)

	testing.expect_value(t, os.write_entire_file(gh_shim_path, shim_script), nil)
	testing.expect_value(t, os.change_mode(gh_shim_path, os.perm_number(0o755)), nil)

	_ = os.set_env("MIMIR_REPORT_CONFIG", cfg_path)
	_ = os.set_env("MIMIR_GH_BIN", gh_shim_path)

	// 1. Configure GitHub backend.
	{
		c := _report_cap({"report", "config", "--repo", "acme/mimir"}, proj_dir, alloc)
		defer _report_cap_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
	}

	// 2. `new --push` creates in .custom-cache/reports/ and pushes to fake gh -> #42.
	{
		c := _report_cap({"report", "new", "--title", "GH shim bug", "--repro", "true", "--push", "--json"}, proj_dir, alloc)
		defer _report_cap_destroy(&c)
		testing.expectf(t, c.code == .Ok, "new --push failed: code=%v stderr=%s stdout=%s", c.code, c.stderr, c.stdout)
		_assert_valid_jsonl(t, c.stdout, 1)
		testing.expect(t, strings.contains(c.stdout, `"remote_id":"42"`))
		testing.expect(t, strings.contains(c.stdout, ".custom-cache/reports/"))
	}

	// 3. `inbox` reads #42 via fake gh.
	{
		c := _report_cap({"report", "inbox", "--json"}, proj_dir, alloc)
		defer _report_cap_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		_assert_valid_jsonl(t, c.stdout, 2)
		testing.expect(t, strings.contains(c.stdout, `"remote_id":"42"`))
	}

	// 4. `resolve #42` -> `sync` -> `verify 0001 --run-repro` via fake gh!
	{
		cr := _report_cap({"report", "resolve", "#42", "--commit", "deadbeef1234", "--note", "fixed via gh shim"}, proj_dir, alloc)
		defer _report_cap_destroy(&cr)
		testing.expect_value(t, cr.code, Exit_Code.Ok)

		cs := _report_cap({"report", "sync", "--json"}, proj_dir, alloc)
		defer _report_cap_destroy(&cs)
		testing.expect_value(t, cs.code, Exit_Code.Ok)
		_assert_valid_jsonl(t, cs.stdout, 2)
		testing.expect(t, strings.contains(cs.stdout, `"status":"fixed"`))
		testing.expect(t, strings.contains(cs.stdout, `"fix_note":"fixed via gh shim"`))

		cv := _report_cap({"report", "verify", "0001", "--run-repro", "--note", "gh verified", "--json"}, proj_dir, alloc)
		defer _report_cap_destroy(&cv)
		testing.expect_value(t, cv.code, Exit_Code.Ok)
		_assert_valid_jsonl(t, cv.stdout, 1)
		testing.expect(t, strings.contains(cv.stdout, `"status":"verified"`))
		testing.expect(t, strings.contains(cv.stdout, `"local_deleted":true`))
	}

	// Sanity check unused import guard.
	_ = report.MIMIR_VERSION
}

// =============================================================================
// 4. `--body-file` (Valid + Oversized), Batch `push`, Inbox Filters & Not-Found Errors
// =============================================================================

@(test)
test_report_body_file_and_batch_push :: proc(t: ^testing.T) {
	sync.mutex_lock(&_report_env_mu)
	defer sync.mutex_unlock(&_report_env_mu)

	alloc := context.allocator

	tmp_root, terr := os.make_directory_temp("", "mimir-cli-rpt-bf-*", alloc)
	testing.expect_value(t, terr, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	old_cfg, had_cfg := _save_restore_env("MIMIR_REPORT_CONFIG", alloc)
	defer _restore_env("MIMIR_REPORT_CONFIG", old_cfg, had_cfg, alloc)

	cfg_path, _ := os.join_path({tmp_root, "report.toml"}, alloc)
	defer delete(cfg_path, alloc)
	store_dir, _ := os.join_path({tmp_root, "store"}, alloc)
	defer delete(store_dir, alloc)
	proj_dir, _ := os.join_path({tmp_root, "proj"}, alloc)
	defer delete(proj_dir, alloc)
	testing.expect_value(t, os.make_directory_all(proj_dir), nil)

	_ = os.set_env("MIMIR_REPORT_CONFIG", cfg_path)

	{
		c := _report_cap({"report", "config", "--local-dir", store_dir}, proj_dir, alloc)
		defer _report_cap_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
	}

	// 1. Valid --body-file
	body_path, _ := os.join_path({proj_dir, "custom_body.md"}, alloc)
	defer delete(body_path, alloc)
	testing.expect_value(t, os.write_entire_file(body_path, "\n## Reproduce\n\n```sh\necho custom-ok\n```\n"), nil)

	{
		c := _report_cap({"report", "new", "--title", "Custom body report", "--body-file", "custom_body.md", "--json"}, proj_dir, alloc)
		defer _report_cap_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		_assert_valid_jsonl(t, c.stdout, 1)
		testing.expect(t, strings.contains(c.stdout, `"local_id":"0001"`))
	}

	// 2. Oversized --body-file (> 64 KiB) rejected cleanly with exit 1 (invalid_format).
	big_path, _ := os.join_path({proj_dir, "too_big.md"}, alloc)
	defer delete(big_path, alloc)
	big_buf, berr := make([]u8, report.MAX_REPORT_BODY_BYTES + 128, alloc)
	testing.expect_value(t, berr, mem.Allocator_Error.None)
	defer delete(big_buf, alloc)
	for i in 0 ..< len(big_buf) {
		big_buf[i] = 'a'
	}
	testing.expect_value(t, os.write_entire_file(big_path, string(big_buf)), nil)

	{
		c := _report_cap({"report", "new", "--title", "Too large body", "--body-file", "too_big.md", "--json"}, proj_dir, alloc)
		defer _report_cap_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Diag_Error)
		_assert_valid_jsonl(t, c.stderr, 1)
		testing.expect(t, strings.contains(c.stderr, `"kind":"invalid_format"`))
	}

	// 3. Second draft + batch `push` (no id arg) pushes both drafts in one shot.
	{
		c2 := _report_cap({"report", "new", "--title", "Second draft"}, proj_dir, alloc)
		defer _report_cap_destroy(&c2)
		testing.expect_value(t, c2.code, Exit_Code.Ok)

		cp := _report_cap({"report", "push", "--json"}, proj_dir, alloc)
		defer _report_cap_destroy(&cp)
		testing.expect_value(t, cp.code, Exit_Code.Ok)
		_assert_valid_jsonl(t, cp.stdout, 3)
		testing.expect(t, strings.contains(cp.stdout, `"pushed":2`))

		// Second batch push finds 0 drafts.
		cp2 := _report_cap({"report", "push", "--json"}, proj_dir, alloc)
		defer _report_cap_destroy(&cp2)
		testing.expect_value(t, cp2.code, Exit_Code.Ok)
		_assert_valid_jsonl(t, cp2.stdout, 1)
		testing.expect(t, strings.contains(cp2.stdout, `"pushed":0`))
	}

	// 4. Not-found errors on show & delete return exit 1 + valid JSONL on stderr.
	{
		cs := _report_cap({"report", "show", "9999", "--json"}, proj_dir, alloc)
		defer _report_cap_destroy(&cs)
		testing.expect_value(t, cs.code, Exit_Code.Diag_Error)
		_assert_valid_jsonl(t, cs.stderr, 1)
		testing.expect(t, strings.contains(cs.stderr, `"kind":"not_found"`))

		cd := _report_cap({"report", "delete", "9999", "--json"}, proj_dir, alloc)
		defer _report_cap_destroy(&cd)
		testing.expect_value(t, cd.code, Exit_Code.Diag_Error)
		_assert_valid_jsonl(t, cd.stderr, 1)
		testing.expect(t, strings.contains(cd.stderr, `"kind":"not_found"`))
	}
}

// =============================================================================
// 5. Post-Red-Team Security & Hardening Regression Suite (BUG-2, 3, 5, 6, 7)
// =============================================================================

@(test)
test_report_redteam_hardening_regressions :: proc(t: ^testing.T) {
	sync.mutex_lock(&_report_env_mu)
	defer sync.mutex_unlock(&_report_env_mu)

	alloc := context.allocator

	tmp_root, terr := os.make_directory_temp("", "mimir-cli-rpt-rt-*", alloc)
	testing.expect_value(t, terr, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	old_cfg, had_cfg := _save_restore_env("MIMIR_REPORT_CONFIG", alloc)
	defer _restore_env("MIMIR_REPORT_CONFIG", old_cfg, had_cfg, alloc)

	cfg_path, _ := os.join_path({tmp_root, "report.toml"}, alloc)
	defer delete(cfg_path, alloc)
	store_dir, _ := os.join_path({tmp_root, "store"}, alloc)
	defer delete(store_dir, alloc)
	proj_a, _ := os.join_path({tmp_root, "proj-a"}, alloc)
	defer delete(proj_a, alloc)
	proj_b, _ := os.join_path({tmp_root, "proj-b"}, alloc)
	defer delete(proj_b, alloc)
	testing.expect_value(t, os.make_directory_all(proj_a), nil)
	testing.expect_value(t, os.make_directory_all(proj_b), nil)

	_ = os.set_env("MIMIR_REPORT_CONFIG", cfg_path)

	{
		c := _report_cap({"report", "config", "--local-dir", store_dir}, proj_a, alloc)
		defer _report_cap_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
	}

	// --- BUG-2: Secret in --cmd (with --repro so --cmd is only in meta.command!) & sk-proj-... ---
	{
		c_cmd := _report_cap(
			{
				"report", "new",
				"--title", "Command secret regression",
				"--cmd", "GH_TOKEN=ghp_1234567890abcdef mimir check",
				"--repro", "true",
				"--push",
				"--json",
			},
			proj_a,
			alloc,
		)
		defer _report_cap_destroy(&c_cmd)
		testing.expect_value(t, c_cmd.code, Exit_Code.Usage_Or_Config)
		_assert_valid_jsonl(t, c_cmd.stderr, 1)
		testing.expect(t, strings.contains(c_cmd.stderr, `"kind":"secret_detected"`))
		testing.expect(t, strings.contains(c_cmd.stderr, "github_token"))

		c_sk := _report_cap(
			{
				"report", "new",
				"--title", "Leaked sk-proj-abc123DEF456ghi789JKL012",
				"--repro", "true",
				"--push",
				"--json",
			},
			proj_a,
			alloc,
		)
		defer _report_cap_destroy(&c_sk)
		testing.expect_value(t, c_sk.code, Exit_Code.Usage_Or_Config)
		_assert_valid_jsonl(t, c_sk.stderr, 1)
		testing.expect(t, strings.contains(c_sk.stderr, `"kind":"secret_detected"`))
		testing.expect(t, strings.contains(c_sk.stderr, "api_secret_key"))

		c_code := _report_cap(
			{
				"report", "new",
				"--title", "Code secret regression",
				"--code", "sk-ant-api03-1234567890abcdef",
				"--repro", "true",
				"--push",
				"--json",
			},
			proj_a,
			alloc,
		)
		defer _report_cap_destroy(&c_code)
		testing.expect_value(t, c_code.code, Exit_Code.Usage_Or_Config)
		_assert_valid_jsonl(t, c_code.stderr, 1)
		testing.expect(t, strings.contains(c_code.stderr, `"kind":"secret_detected"`))
	}

	// --- BUG-7: --title "--json" must NOT falsely trigger JSON mode ---
	{
		c_nojson := _report_cap({"report", "new", "--title", "--json"}, proj_a, alloc)
		defer _report_cap_destroy(&c_nojson)
		testing.expect_value(t, c_nojson.code, Exit_Code.Ok)
		testing.expect(t, strings.has_prefix(c_nojson.stdout, "ok: created report "), "plain text output expected when --json is a flag value")
		testing.expect(t, !strings.has_prefix(c_nojson.stdout, "{"), "must not emit JSON when --json is value of --title")
	}

	// --- BUG-5: Traversal query "../../etc/0001-..." must NEVER strip via os.base & delete local report ---
	{
		// Find exact filename of local 0001 in proj_a.
		cl := _report_cap({"report", "list", "--json"}, proj_a, alloc)
		defer _report_cap_destroy(&cl)
		testing.expect_value(t, cl.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(cl.stdout, `"local_id":"0001"`))

		reports_dir_a, _ := os.join_path({proj_a, ".mimir", "cache", "reports"}, alloc)
		defer delete(reports_dir_a, alloc)
		doc1, ferr1 := report.find_local_report(reports_dir_a, "0001", alloc)
		defer report.report_error_destroy(&ferr1)
		defer report.report_doc_destroy(&doc1)
		testing.expect(t, report.report_err_ok(ferr1), "0001 must exist before traversal delete")

		traversal_query := fmt.aprintf("../../etc/%s", os.base(doc1.file_path), allocator = alloc)
		defer delete(traversal_query, alloc)

		cdel := _report_cap({"report", "delete", traversal_query, "--json"}, proj_a, alloc)
		defer _report_cap_destroy(&cdel)
		testing.expect(t, cdel.code != .Ok, "path traversal delete must fail")
		_assert_valid_jsonl(t, cdel.stderr, 1)
		testing.expect(t, os.is_file(doc1.file_path), "local report 0001 must NOT be deleted by traversal query")
	}

	// --- BUG-3 (Repro 2): `verify #1 --run-repro` when local 0001 is unpushed draft -> MUST exit 2 without touching draft 0001! ---
	{
		marker_file, _ := os.join_path({proj_b, "repro_ran.marker"}, alloc)
		defer delete(marker_file, alloc)
		repro_touch := fmt.aprintf("touch '%s'", marker_file, allocator = alloc)
		defer delete(repro_touch, alloc)

		cn := _report_cap({"report", "new", "--title", "Unpushed draft in proj-b", "--repro", repro_touch}, proj_b, alloc)
		defer _report_cap_destroy(&cn)
		testing.expect_value(t, cn.code, Exit_Code.Ok)

		cv_unpushed := _report_cap({"report", "verify", "#1", "--run-repro", "--json"}, proj_b, alloc)
		defer _report_cap_destroy(&cv_unpushed)
		testing.expect_value(t, cv_unpushed.code, Exit_Code.Usage_Or_Config)
		_assert_valid_jsonl(t, cv_unpushed.stderr, 1)
		testing.expect(t, !os.exists(marker_file), "repro script of unrelated unpushed draft 0001 MUST NOT execute")

		cl_b := _report_cap({"report", "list", "--json"}, proj_b, alloc)
		defer _report_cap_destroy(&cl_b)
		testing.expect_value(t, cl_b.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(cl_b.stdout, `"local_id":"0001"`), "unpushed draft 0001 must remain untouched")
	}

	// --- BUG-6: Inbox truncated=false when count == limit (1 item, --limit 1), truncated=true when 2 items, --limit 1 ---
	{
		// Push 1 report from proj_a (#1) -> inbox has exactly 1 item!
		c1 := _report_cap({"report", "new", "--title", "First remote report", "--push", "--json"}, proj_a, alloc)
		defer _report_cap_destroy(&c1)
		testing.expect_value(t, c1.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c1.stdout, `"remote_id":"1"`))

		ci_exact := _report_cap({"report", "inbox", "--limit", "1", "--json"}, tmp_root, alloc)
		defer _report_cap_destroy(&ci_exact)
		testing.expect_value(t, ci_exact.code, Exit_Code.Ok)
		_assert_valid_jsonl(t, ci_exact.stdout, 2)
		testing.expect(t, strings.contains(ci_exact.stdout, `"count":1,"limit":1,"truncated":false`), "1 item with --limit 1 must have truncated:false")

		ci_exact_txt := _report_cap({"report", "inbox", "--limit", "1"}, tmp_root, alloc)
		defer _report_cap_destroy(&ci_exact_txt)
		testing.expect_value(t, ci_exact_txt.code, Exit_Code.Ok)
		testing.expect(t, !strings.contains(ci_exact_txt.stderr, "warning:"), "1 item with --limit 1 must not print truncation warning")

		// Push 2nd report from proj_b (its local 0001 now tracks remote #2!).
		cp_b := _report_cap({"report", "push", "0001", "--json"}, proj_b, alloc)
		defer _report_cap_destroy(&cp_b)
		testing.expect_value(t, cp_b.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(cp_b.stdout, `"remote_id":"2"`))

		ci_trunc := _report_cap({"report", "inbox", "--limit", "1", "--json"}, tmp_root, alloc)
		defer _report_cap_destroy(&ci_trunc)
		testing.expect_value(t, ci_trunc.code, Exit_Code.Ok)
		_assert_valid_jsonl(t, ci_trunc.stdout, 2)
		testing.expect(t, strings.contains(ci_trunc.stdout, `"count":1,"limit":1,"truncated":true`), "2 items with --limit 1 must have truncated:true")
	}

	// --- BUG-7: Leading zeros normalized in remote_id on resolve "#0001" ---
	{
		cr_norm := _report_cap({"report", "resolve", "#0001", "--commit", "abcdef123456", "--note", "normalized id", "--json"}, tmp_root, alloc)
		defer _report_cap_destroy(&cr_norm)
		testing.expect_value(t, cr_norm.code, Exit_Code.Ok)
		_assert_valid_jsonl(t, cr_norm.stdout, 1)
		testing.expect(t, strings.contains(cr_norm.stdout, `"remote_id":"1"`), "remote_id must be normalized from #0001 to 1")
	}

	// --- BUG-3 (Repro 1): `verify #1` in proj_b where local 0001 tracks #2 -> MUST close #1 ONLY, NEVER close #2 or delete proj_b's 0001! ---
	{
		cv_hash := _report_cap({"report", "verify", "#1", "--note", "verify remote 1 only", "--json"}, proj_b, alloc)
		defer _report_cap_destroy(&cv_hash)
		testing.expect_value(t, cv_hash.code, Exit_Code.Ok)
		_assert_valid_jsonl(t, cv_hash.stdout, 1)
		testing.expect(t, strings.contains(cv_hash.stdout, `"remote_id":"1"`))
		testing.expect(t, strings.contains(cv_hash.stdout, `"local_deleted":false`), "unrelated local 0001 tracking #2 must not be deleted")

		// Remote #1 is verified, remote #2 is STILL open, and proj_b's local 0001 still exists!
		s1 := _report_cap({"report", "show", "#1", "--json"}, tmp_root, alloc)
		defer _report_cap_destroy(&s1)
		testing.expect_value(t, s1.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(s1.stdout, `"status":"verified"`))

		s2 := _report_cap({"report", "show", "#2", "--json"}, tmp_root, alloc)
		defer _report_cap_destroy(&s2)
		testing.expect_value(t, s2.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(s2.stdout, `"status":"open"`), "remote #2 must remain open")

		cl_b2 := _report_cap({"report", "list", "--json"}, proj_b, alloc)
		defer _report_cap_destroy(&cl_b2)
		testing.expect_value(t, cl_b2.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(cl_b2.stdout, `"local_id":"0001"`), "proj_b local 0001 must remain intact")
	}
}

