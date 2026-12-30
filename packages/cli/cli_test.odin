#+vet explicit-allocators
package mimir_cli

import "core:fmt"
import "core:mem"
import "core:net"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"
import "core:unicode/utf8"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import bproc "mimir_browser:proc"
import runner "mimir_browser:runner"
import test_core "mimir_test:core"
import config "../config"
import json "../json"

@(private = "file")
_Run_Capture :: struct {
	code:      Exit_Code,
	stdout:    string,
	stderr:    string,
	out_sb:    strings.Builder,
	err_sb:    strings.Builder,
}

@(private = "file", require_results)
_run_capture :: proc(
	args: []string,
	cwd: string,
	allocator: mem.Allocator,
) -> _Run_Capture {
	cap: _Run_Capture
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

@(private = "file", require_results)
_run_capture_stdin :: proc(
	args: []string,
	cwd: string,
	stdin_data: string,
	allocator: mem.Allocator,
) -> _Run_Capture {
	cap: _Run_Capture
	strings.builder_init(&cap.out_sb, allocator)
	strings.builder_init(&cap.err_sb, allocator)

	io_ctx := Run_IO{
		stdout         = strings.to_writer(&cap.out_sb),
		stderr         = strings.to_writer(&cap.err_sb),
		cwd            = cwd,
		stdin_data     = stdin_data,
		has_stdin_data = true,
	}
	cap.code = run(args, io_ctx, allocator)
	cap.stdout = strings.to_string(cap.out_sb)
	cap.stderr = strings.to_string(cap.err_sb)
	return cap
}

@(private = "file")
_capture_destroy :: proc(cap: ^_Run_Capture) {
	strings.builder_destroy(&cap.out_sb)
	strings.builder_destroy(&cap.err_sb)
	cap^ = {}
}

@(private = "file")
_write_file :: proc(t: ^testing.T, dir: string, rel_parts: []string, content: string, alloc: mem.Allocator) {
	parts, p_err := make([]string, len(rel_parts) + 1, alloc)
	testing.expect_value(t, p_err, mem.Allocator_Error.None)
	defer delete(parts, alloc)
	parts[0] = dir
	for i in 0 ..< len(rel_parts) {
		parts[i + 1] = rel_parts[i]
	}
	full, j_err := os.join_path(parts, alloc)
	testing.expect_value(t, j_err, mem.Allocator_Error.None)
	defer delete(full, alloc)

	parent := os.dir(full)
	if len(parent) > 0 && !os.is_directory(parent) {
		testing.expect_value(t, os.make_directory_all(parent), nil)
	}
	testing.expect_value(t, os.write_entire_file(full, content), nil)
}

@(private = "file")
_write_file_backdated :: proc(t: ^testing.T, dir: string, rel_parts: []string, content: string, backdate_secs: i64, alloc: mem.Allocator) {
	parts, p_err := make([]string, len(rel_parts) + 1, alloc)
	testing.expect_value(t, p_err, mem.Allocator_Error.None)
	defer delete(parts, alloc)
	parts[0] = dir
	for i in 0 ..< len(rel_parts) {
		parts[i + 1] = rel_parts[i]
	}
	full, j_err := os.join_path(parts, alloc)
	testing.expect_value(t, j_err, mem.Allocator_Error.None)
	defer delete(full, alloc)

	parent := os.dir(full)
	if len(parent) > 0 && !os.is_directory(parent) {
		testing.expect_value(t, os.make_directory_all(parent), nil)
	}
	testing.expect_value(t, os.write_entire_file(full, content), nil)
	if backdate_secs > 0 {
		past := time.Time{_nsec = time.now()._nsec - backdate_secs * 1_000_000_000}
		_ = os.change_times(full, past, past)
	}
}

@(private = "file", require_results)
_find_repo_template :: proc(alloc: mem.Allocator) -> (string, bool) {
	candidates := [?]string{
		"templates/mimir.toml",
		"../../templates/mimir.toml",
	}
	for c in candidates {
		if os.is_file(c) {
			abs, err := os.get_absolute_path(c, alloc)
			if err == nil {
				return abs, true
			}
		}
	}
	return "", false
}

@(test)
test_version_help_and_unknown_args :: proc(t: ^testing.T) {
	alloc := context.allocator

	// version / -V / --version
	for flag in ([?]string{"version", "-V", "--version"}) {
		c := _run_capture({flag}, ".", alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, strings.has_prefix(c.stdout, "mimir 0.1.0 ("), "version must start with mimir 0.1.0 (")
		testing.expect(t, strings.contains(c.stdout, "/"), "version must include os/arch")
		testing.expect_value(t, len(c.stderr), 0)
	}

	// version --json -> strict RFC 8259 minified JSONL
	{
		c := _run_capture({"version", "--json"}, ".", alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect_value(t, len(c.stderr), 0)
		testing.expect(t, strings.has_suffix(c.stdout, "\n"), "version --json must end with newline")

		pa: arena.Arena
		testing.expect_value(t, arena.init(&pa, arena.Arena_Options{mode = .Growing_VM, reserve_size = 64 * mem.Kilobyte, commit_size = 16 * mem.Kilobyte}), nil)
		defer arena.destroy(&pa)
		parsed := json.parse_string(&pa, strings.trim_space(c.stdout))
		testing.expect(t, !parsed.has_errors && parsed.doc != nil && parsed.doc.has_root, "version --json must be valid JSON")
		obj, ok := json.value_object(&parsed.doc.root)
		testing.expect(t, ok && obj != nil, "version --json root must be object")
		ver_s, ver_ok := json.object_get_string(obj, "version")
		testing.expect(t, ver_ok && ver_s == "0.1.0", "version field must be 0.1.0")
		_, sha_ok := json.object_get_string(obj, "git_sha")
		_, ct_ok := json.object_get_string(obj, "commit_time")
		_, bt_ok := json.object_get_string(obj, "build_time")
		_, dirty_ok := json.object_get_bool(obj, "dirty")
		os_s, os_ok := json.object_get_string(obj, "os")
		arch_s, arch_ok := json.object_get_string(obj, "arch")
		testing.expect(t, sha_ok && ct_ok && bt_ok && dirty_ok && os_ok && arch_ok, "version --json must contain all build metadata fields")
		testing.expect(t, len(os_s) > 0 && len(arch_s) > 0, "os and arch must be non-empty")
	}

	// help / -h / --help
	for flag in ([?]string{"help", "-h", "--help"}) {
		c := _run_capture({flag}, ".", alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c.stdout, "check"))
		testing.expect(t, strings.contains(c.stdout, "fmt"))
		testing.expect(t, strings.contains(c.stdout, "lint"))
		testing.expect(t, strings.contains(c.stdout, "verify"))
		testing.expect(t, strings.contains(c.stdout, "map"))
		testing.expect(t, strings.contains(c.stdout, "report"))
		testing.expect(t, strings.contains(c.stdout, "validate"))
		testing.expect(t, strings.contains(c.stdout, "init"))
		testing.expect(t, strings.contains(c.stdout, "schema"))
		testing.expect(t, strings.contains(c.stdout, "skill"))
		testing.expect(t, strings.contains(c.stdout, "version"))
		testing.expect_value(t, len(c.stderr), 0)
	}

	// Per-command help
	for cmd in ([?]string{"check", "fmt", "lint", "verify", "map", "report", "validate", "init", "schema", "skill", "version"}) {
		c1 := _run_capture({"help", cmd}, ".", alloc)
		defer _capture_destroy(&c1)
		testing.expect_value(t, c1.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c1.stdout, "usage: mimir "))

		c2 := _run_capture({cmd, "--help"}, ".", alloc)
		defer _capture_destroy(&c2)
		testing.expect_value(t, c2.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c2.stdout, "usage: mimir "))
	}

	// No args -> Usage_Or_Config (2)
	{
		c := _run_capture({}, ".", alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, strings.contains(c.stderr, "usage:"))
	}

	// Unknown command -> exit 2
	{
		c := _run_capture({"frobnicate"}, ".", alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, strings.contains(c.stderr, "unknown command"))
	}

	// Unknown top-level flag -> exit 2
	{
		c := _run_capture({"--bogus"}, ".", alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, strings.contains(c.stderr, "unknown flag"))
	}

	// Unknown help target -> exit 2
	{
		c := _run_capture({"help", "nonexistent"}, ".", alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
	}

	// Unknown flags on subcommands -> exit 2
	{
		c1 := _run_capture({"check", "--unknown"}, ".", alloc)
		defer _capture_destroy(&c1)
		testing.expect_value(t, c1.code, Exit_Code.Usage_Or_Config)

		c2 := _run_capture({"validate", "--unknown"}, ".", alloc)
		defer _capture_destroy(&c2)
		testing.expect_value(t, c2.code, Exit_Code.Usage_Or_Config)

		c3 := _run_capture({"init", "--unknown"}, ".", alloc)
		defer _capture_destroy(&c3)
		testing.expect_value(t, c3.code, Exit_Code.Usage_Or_Config)

		c4 := _run_capture({"version", "--unknown"}, ".", alloc)
		defer _capture_destroy(&c4)
		testing.expect_value(t, c4.code, Exit_Code.Usage_Or_Config)
	}

	// Invalid --threads values -> exit 2
	for bad in ([?]string{"-1", "257", "abc", ""}) {
		c := _run_capture({"check", "--threads", bad}, ".", alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
	}
	{
		c := _run_capture({"check", "--threads"}, ".", alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
	}
}

@(test)
test_schema_command :: proc(t: ^testing.T) {
	alloc := context.allocator

	// All sections
	{
		c := _run_capture({"schema"}, ".", alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c.stdout, "[workspace]"))
		testing.expect(t, strings.contains(c.stdout, "[check]"))
		testing.expect(t, strings.contains(c.stdout, "[fmt]"))
		testing.expect(t, strings.contains(c.stdout, "[map]"))
		testing.expect(t, strings.contains(c.stdout, "[test]"))
		testing.expect(t, strings.contains(c.stdout, "[test.mutate]"))
		testing.expect(t, strings.contains(c.stdout, "[test.fuzz]"))
		testing.expect(t, strings.contains(c.stdout, "[test.e2e]"))
		testing.expect(t, strings.contains(c.stdout, "[[overrides]]"))
		testing.expect_value(t, len(c.stderr), 0)
	}

	// Single section: fmt
	{
		c := _run_capture({"schema", "fmt"}, ".", alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c.stdout, "[fmt]"))
		testing.expect(t, strings.contains(c.stdout, "line_width"))
		testing.expect(t, !strings.contains(c.stdout, "[workspace]"))
	}

	// Single section: workspace
	{
		c := _run_capture({"schema", "workspace"}, ".", alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c.stdout, "[workspace]"))
		testing.expect(t, !strings.contains(c.stdout, "[check]"))
	}

	// Single section: check
	{
		c := _run_capture({"schema", "check"}, ".", alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c.stdout, "[check]"))
		testing.expect(t, !strings.contains(c.stdout, "[workspace]"))
	}

	// Single section: workspace
	{
		c := _run_capture({"schema", "workspace"}, ".", alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c.stdout, "[workspace]"))
		testing.expect(t, strings.contains(c.stdout, "cache_dir"))
		testing.expect(t, !strings.contains(c.stdout, "[map]"))
	}

	// Single section: map
	{
		c := _run_capture({"schema", "map"}, ".", alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c.stdout, "[map]"))
		testing.expect(t, !strings.contains(c.stdout, "cache_dir"))
		testing.expect(t, strings.contains(c.stdout, "include_locals"))
		testing.expect(t, !strings.contains(c.stdout, "[workspace]"))
	}

	// Single section: test + nested subtables test.mutate, test.fuzz, test.e2e
	{
		c := _run_capture({"schema", "test"}, ".", alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c.stdout, "[test]"))
		testing.expect(t, strings.contains(c.stdout, "[test.mutate]"))
		testing.expect(t, strings.contains(c.stdout, "[test.fuzz]"))
		testing.expect(t, strings.contains(c.stdout, "[test.e2e]"))
		testing.expect(t, !strings.contains(c.stdout, "[workspace]"))
	}
	for sub in ([?]struct{ arg, want, reject: string }{
		{"test.mutate", "[test.mutate]", "[test.e2e]"},
		{"test.fuzz", "[test.fuzz]", "[test.mutate]"},
		{"test.e2e", "[test.e2e]", "[test.fuzz]"},
	}) {
		c := _run_capture({"schema", sub.arg}, ".", alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c.stdout, sub.want))
		testing.expect(t, !strings.contains(c.stdout, sub.reject))
		testing.expect(t, !strings.contains(c.stdout, "[workspace]"))
	}

	// Single section: overrides
	{
		c := _run_capture({"schema", "overrides"}, ".", alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c.stdout, "[[overrides]]"))
	}

	// Unknown section -> exit 2
	{
		c := _run_capture({"schema", "bogus"}, ".", alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		testing.expect_value(t, len(c.stdout), 0)
		testing.expect(t, strings.contains(c.stderr, "unknown schema section"))
	}

	// Extra arg -> exit 2
	{
		c := _run_capture({"schema", "workspace", "extra"}, ".", alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
	}
}

@(test)
test_init_command :: proc(t: ^testing.T) {
	alloc := context.allocator
	tpl_abs, tpl_found := _find_repo_template(alloc)
	testing.expect(t, tpl_found, "templates/mimir.toml must exist in repo")
	defer if tpl_found {
		delete(tpl_abs, alloc)
	}

	tpl_bytes, read_tpl_err := os.read_entire_file(tpl_abs, alloc)
	testing.expect_value(t, read_tpl_err, nil)
	defer delete(tpl_bytes, alloc)

	tmp_root, tmp_err := os.make_directory_temp("", "mimir-cli-init-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	proj_ok, _ := os.join_path({tmp_root, "proj_ok"}, alloc)
	defer delete(proj_ok, alloc)
	testing.expect_value(t, os.make_directory(proj_ok), nil)

	// 1. Fresh init writes SHA-256 stamped template and creates .mimir/ with NO .gitignore.
	{
		c := _run_capture({"init", "--template", tpl_abs}, proj_ok, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c.stdout, "ok: initialized mimir.toml and .mimir/"))

		cfg_file, _ := os.join_path({proj_ok, "mimir.toml"}, alloc)
		defer delete(cfg_file, alloc)
		testing.expect(t, os.is_file(cfg_file))

		copied, r_err := os.read_entire_file(cfg_file, alloc)
		testing.expect_value(t, r_err, nil)
		defer delete(copied, alloc)
		_, body, has_hdr := config.strip_managed_template_header(string(copied))
		testing.expect(t, has_hdr, "mimir init must stamp mimir.toml with managed SHA-256 header")
		testing.expect_value(t, body, string(tpl_bytes))
		testing.expect_value(t, config.inspect_managed_template(string(copied), string(tpl_bytes)), config.Managed_Template_Status.Up_To_Date)

		mimir_dir, _ := os.join_path({proj_ok, ".mimir"}, alloc)
		defer delete(mimir_dir, alloc)
		testing.expect(t, os.is_directory(mimir_dir))

		gi_path, _ := os.join_path({mimir_dir, ".gitignore"}, alloc)
		defer delete(gi_path, alloc)
		testing.expect(t, !os.exists(gi_path), ".mimir/ MUST NOT contain .gitignore")
	}

	// 2. Re-init without --force fails fast with exit 2.
	{
		c := _run_capture({"init", "--template", tpl_abs}, proj_ok, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, strings.contains(c.stderr, "--force"))
	}

	// 3. Re-init with --force overwrites with newly stamped template.
	custom_tpl_content := "# custom\n[workspace]\ninclude = [\"src/**\"]\nignore = [\".git/**\"]\nrespect_gitignore = true\nthreads = 2\n"
	custom_tpl, _ := os.join_path({tmp_root, "custom.toml"}, alloc)
	defer delete(custom_tpl, alloc)
	testing.expect_value(t, os.write_entire_file(custom_tpl, custom_tpl_content), nil)
	{
		c := _run_capture({"init", "--force", "--template", custom_tpl}, proj_ok, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)

		cfg_file, _ := os.join_path({proj_ok, "mimir.toml"}, alloc)
		defer delete(cfg_file, alloc)
		copied, r_err := os.read_entire_file(cfg_file, alloc)
		testing.expect_value(t, r_err, nil)
		defer delete(copied, alloc)
		_, body, has_hdr := config.strip_managed_template_header(string(copied))
		testing.expect(t, has_hdr)
		testing.expect_value(t, body, custom_tpl_content)
		testing.expect_value(t, config.inspect_managed_template(string(copied), custom_tpl_content), config.Managed_Template_Status.Up_To_Date)
	}

	// 4. Missing template -> exit 2, mentions make install and --template.
	proj_missing, _ := os.join_path({tmp_root, "proj_missing"}, alloc)
	defer delete(proj_missing, alloc)
	testing.expect_value(t, os.make_directory(proj_missing), nil)
	missing_tpl, _ := os.join_path({tmp_root, "no_such_template.toml"}, alloc)
	defer delete(missing_tpl, alloc)
	{
		c := _run_capture({"init", "--template", missing_tpl}, proj_missing, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, strings.contains(c.stderr, "make install"))
		testing.expect(t, strings.contains(c.stderr, "--template"))

		cfg_file, _ := os.join_path({proj_missing, "mimir.toml"}, alloc)
		defer delete(cfg_file, alloc)
		testing.expect(t, !os.exists(cfg_file))
	}

	// 5. Invalid template -> exit 2 with diagnostics, does NOT write mimir.toml or .mimir/.
	proj_broken, _ := os.join_path({tmp_root, "proj_broken"}, alloc)
	defer delete(proj_broken, alloc)
	testing.expect_value(t, os.make_directory(proj_broken), nil)
	broken_tpl, _ := os.join_path({tmp_root, "broken.toml"}, alloc)
	defer delete(broken_tpl, alloc)
	testing.expect_value(t, os.write_entire_file(broken_tpl, "[workspace]\nbogus_field = 123\n"), nil)
	{
		c := _run_capture({"init", "--template", broken_tpl}, proj_broken, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, strings.contains(c.stderr, "X910"))

		cfg_file, _ := os.join_path({proj_broken, "mimir.toml"}, alloc)
		defer delete(cfg_file, alloc)
		testing.expect(t, !os.exists(cfg_file), "broken template must not write mimir.toml")

		mimir_dir, _ := os.join_path({proj_broken, ".mimir"}, alloc)
		defer delete(mimir_dir, alloc)
		testing.expect(t, !os.exists(mimir_dir), "broken template must not create .mimir/")
	}
}

@(test)
test_validate_command :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp_root, tmp_err := os.make_directory_temp("", "mimir-cli-val-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	// 1. Missing mimir.toml (bounded by .git) -> exit 2.
	no_cfg_dir, _ := os.join_path({tmp_root, "no_cfg"}, alloc)
	defer delete(no_cfg_dir, alloc)
	_write_file(t, no_cfg_dir, {".git"}, "gitdir: /tmp/none\n", alloc)
	{
		c := _run_capture({"validate"}, no_cfg_dir, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, strings.contains(c.stderr, "mimir.toml not found"))
	}

	// 2. Valid mimir.toml -> exit 0 (compact and --json).
	valid_dir, _ := os.join_path({tmp_root, "valid"}, alloc)
	defer delete(valid_dir, alloc)
	_write_file(t, valid_dir, {"mimir.toml"}, `[workspace]
include = ["src/**"]
ignore = [".git/**", "node_modules/**"]
respect_gitignore = true
threads = 0
`, alloc)
	{
		c := _run_capture({"validate"}, valid_dir, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, strings.has_prefix(c.stdout, "ok: "))
		testing.expect(t, strings.contains(c.stdout, "mimir.toml"))
		testing.expect_value(t, len(c.stderr), 0)
	}
	{
		c := _run_capture({"validate", "--json"}, valid_dir, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, strings.has_prefix(c.stdout, `{"ok":true,"config":"`))
		testing.expect(t, strings.has_suffix(c.stdout, "\"}\n"))
		testing.expect_value(t, len(c.stderr), 0)
	}

	// Explicit --config from directory without mimir.toml -> exit 0.
	valid_cfg_path, _ := os.join_path({valid_dir, "mimir.toml"}, alloc)
	defer delete(valid_cfg_path, alloc)
	{
		c := _run_capture({"validate", "--config", valid_cfg_path}, no_cfg_dir, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
	}

	// 3. Invalid mimir.toml -> exit 1 (compact and --json).
	invalid_dir, _ := os.join_path({tmp_root, "invalid"}, alloc)
	defer delete(invalid_dir, alloc)
	_write_file(t, invalid_dir, {"mimir.toml"}, `[workspace]
include = ["src/**"]
ignore = []
respect_gitignore = true
threads = 999
`, alloc)
	{
		c := _run_capture({"validate"}, invalid_dir, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Diag_Error)
		testing.expect(t, strings.contains(c.stdout, "E[X9109]"), "must emit out-of-range config diag")
	}
	{
		c := _run_capture({"validate", "--json"}, invalid_dir, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Diag_Error)
		testing.expect(t, strings.has_prefix(c.stdout, `{"f":`))
		testing.expect(t, strings.contains(c.stdout, `"c":"X9109"`))
		testing.expect(t, strings.contains(c.stdout, `"s":"E"`))
	}
}

@(test)
test_check_ts_valid_and_errors :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp_root, tmp_err := os.make_directory_temp("", "mimir-cli-ts-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	mimir_toml := `[workspace]
include = ["src/**"]
ignore = [".git/**", "node_modules/**", "dist/**"]
respect_gitignore = true
threads = 0

[check]
tsconfig = "tsconfig.json"
svelte = false
astro = false
jsx = true
skip_lib_check = true
warnings_as_errors = false
`
	tsconfig_json := `{
  "compilerOptions": {
    "strict": true,
    "target": "ES2022",
    "module": "ESNext"
  },
  "include": ["src"]
}
`

	// 1. Valid TS project -> exit 0.
	valid_proj, _ := os.join_path({tmp_root, "valid_ts"}, alloc)
	defer delete(valid_proj, alloc)
	_write_file(t, valid_proj, {"mimir.toml"}, mimir_toml, alloc)
	_write_file(t, valid_proj, {"tsconfig.json"}, tsconfig_json, alloc)
	_write_file(t, valid_proj, {"src", "index.ts"}, "export const x: number = 42;\n", alloc)

	{
		c := _run_capture({"check", "--threads", "1"}, valid_proj, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c.stdout, "ok: checked 1 files (0 errors, 0 warnings)"))
		testing.expect_value(t, len(c.stderr), 0)
	}
	{
		c := _run_capture({"check", "--json", "--threads", "1"}, valid_proj, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect_value(t, len(c.stdout), 0)
		testing.expect_value(t, len(c.stderr), 0)
	}

	// 2. TS project with type error (`const x: number = "bad";`) -> exit 1 + T3131.
	bad_proj, _ := os.join_path({tmp_root, "bad_ts"}, alloc)
	defer delete(bad_proj, alloc)
	_write_file(t, bad_proj, {"mimir.toml"}, mimir_toml, alloc)
	_write_file(t, bad_proj, {"tsconfig.json"}, tsconfig_json, alloc)
	_write_file(t, bad_proj, {"src", "index.ts"}, "export const x: number = \"bad\";\n", alloc)

	{
		c := _run_capture({"check", "--threads", "1"}, bad_proj, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Diag_Error)
		testing.expect(t, strings.contains(c.stdout, "T3131"), "must report T3131 type error")
		testing.expect(t, strings.contains(c.stdout, "src/index.ts:1:"), "must report exact relative file:line")
	}

	// 3. TS project with `--json` -> exit 1 + valid JSONL output.
	{
		c := _run_capture({"check", "--json", "--threads", "1"}, bad_proj, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Diag_Error)
		testing.expect(t, strings.has_prefix(c.stdout, `{"f":"src/index.ts"`), "JSONL must start with file key")
		testing.expect(t, strings.contains(c.stdout, `"c":"T3131"`))
		testing.expect(t, strings.contains(c.stdout, `"s":"E"`))
		testing.expect(t, strings.has_suffix(c.stdout, "}\n"))
		testing.expect_value(t, len(c.stderr), 0)
	}

	// 4. Positional path checking (valid file + missing file fail-fast).
	{
		c := _run_capture({"check", "src/index.ts", "--threads", "1"}, bad_proj, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Diag_Error)
		testing.expect(t, strings.contains(c.stdout, "T3131"))
	}
	{
		c := _run_capture({"check", "src/does_not_exist.ts"}, bad_proj, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, strings.contains(c.stderr, "path not found"))
	}
}

@(test)
test_check_svelte_and_astro_e2e :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp_root, tmp_err := os.make_directory_temp("", "mimir-cli-fw-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	// 1. Svelte 5 project with type error inside `.svelte` -> exit 1 + `.svelte` file span.
	svelte_proj, _ := os.join_path({tmp_root, "svelte_proj"}, alloc)
	defer delete(svelte_proj, alloc)
	_write_file(t, svelte_proj, {"mimir.toml"}, `[workspace]
include = ["src/**"]
ignore = [".git/**", "node_modules/**"]
respect_gitignore = true
threads = 1

[check]
tsconfig = "tsconfig.json"
svelte = true
astro = false
jsx = false
skip_lib_check = true
warnings_as_errors = false
`, alloc)
	_write_file(t, svelte_proj, {"tsconfig.json"}, `{
  "compilerOptions": { "strict": true },
  "include": ["src"]
}
`, alloc)
	_write_file(t, svelte_proj, {"src", "App.svelte"}, `<script lang="ts">
let count: number = "oops";
</script>
<p>{count}</p>
`, alloc)

	{
		c := _run_capture({"check"}, svelte_proj, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Diag_Error)
		testing.expect(t, strings.contains(c.stdout, "src/App.svelte:2:"), "must report remapped .svelte file:line")
		testing.expect(t, strings.contains(c.stdout, "T3131"), "must report T3131 inside .svelte")
	}

	// 2. Astro project with type error inside `.astro` -> exit 1 + `.astro` file span.
	astro_proj, _ := os.join_path({tmp_root, "astro_proj"}, alloc)
	defer delete(astro_proj, alloc)
	_write_file(t, astro_proj, {"mimir.toml"}, `[workspace]
include = ["src/**"]
ignore = [".git/**", "node_modules/**"]
respect_gitignore = true
threads = 1

[check]
tsconfig = "tsconfig.json"
svelte = false
astro = true
jsx = false
skip_lib_check = true
warnings_as_errors = false
`, alloc)
	_write_file(t, astro_proj, {"tsconfig.json"}, `{
  "compilerOptions": { "strict": true },
  "include": ["src"]
}
`, alloc)
	_write_file(t, astro_proj, {"src", "Page.astro"}, `---
const title: number = "oops";
---
<h1>{title}</h1>
`, alloc)

	{
		c := _run_capture({"check"}, astro_proj, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Diag_Error)
		testing.expect(t, strings.contains(c.stdout, "src/Page.astro:2:"), "must report remapped .astro file:line")
		testing.expect(t, strings.contains(c.stdout, "T3131"), "must report T3131 inside .astro")
	}
}

@(test)
test_check_config_failures_and_workspace_walk :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp_root, tmp_err := os.make_directory_temp("", "mimir-cli-cfg-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	// 1. Missing mimir.toml (with .git boundary) -> exit 2.
	no_cfg, _ := os.join_path({tmp_root, "no_cfg"}, alloc)
	defer delete(no_cfg, alloc)
	_write_file(t, no_cfg, {".git"}, "gitdir: /tmp/none\n", alloc)
	{
		c := _run_capture({"check"}, no_cfg, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, strings.contains(c.stderr, "mimir.toml not found"))
	}

	// 2. mimir.toml without [check] -> exit 2.
	no_check, _ := os.join_path({tmp_root, "no_check"}, alloc)
	defer delete(no_check, alloc)
	_write_file(t, no_check, {"mimir.toml"}, `[workspace]
include = ["src/**"]
ignore = [".git/**"]
respect_gitignore = true
threads = 0
`, alloc)
	{
		c := _run_capture({"check"}, no_check, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, strings.contains(c.stderr, "[check]"))
	}

	// 3. Missing tsconfig.json when configured -> exit 2.
	no_ts, _ := os.join_path({tmp_root, "no_ts"}, alloc)
	defer delete(no_ts, alloc)
	_write_file(t, no_ts, {"mimir.toml"}, `[workspace]
include = ["src/**"]
ignore = [".git/**"]
respect_gitignore = true
threads = 1

[check]
tsconfig = "tsconfig.missing.json"
svelte = false
astro = false
jsx = false
skip_lib_check = true
warnings_as_errors = false
`, alloc)
	{
		c := _run_capture({"check"}, no_ts, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, strings.contains(c.stderr, "tsconfig not found"))
	}

	// 4. Missing lib_dir when explicitly configured -> exit 2.
	bad_lib, _ := os.join_path({tmp_root, "bad_lib"}, alloc)
	defer delete(bad_lib, alloc)
	_write_file(t, bad_lib, {"mimir.toml"}, `[workspace]
include = ["src/**"]
ignore = [".git/**"]
respect_gitignore = true
threads = 1

[check]
tsconfig = ""
lib_dir = "nonexistent_libs"
svelte = false
astro = false
jsx = false
skip_lib_check = true
warnings_as_errors = false
`, alloc)
	{
		c := _run_capture({"check"}, bad_lib, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, strings.contains(c.stderr, "lib_dir"))
	}

	// 5. `tsconfig = ""` workspace-walk mode discovers included files and ignores excluded dirs.
	walk_proj, _ := os.join_path({tmp_root, "walk_proj"}, alloc)
	defer delete(walk_proj, alloc)
	_write_file(t, walk_proj, {"mimir.toml"}, `[workspace]
include = ["src/**"]
ignore = [".git/**", "dist/**"]
respect_gitignore = true
threads = 1

[check]
tsconfig = ""
svelte = false
astro = false
jsx = false
skip_lib_check = true
warnings_as_errors = false
`, alloc)
	_write_file(t, walk_proj, {"src", "good.ts"}, "export const ok: number = 1;\n", alloc)
	_write_file(t, walk_proj, {"src", "bad.ts"}, "export const bad: number = \"nope\";\n", alloc)
	_write_file(t, walk_proj, {"dist", "ignored.ts"}, "export const ign: number = \"ignored\";\n", alloc)
	{
		c := _run_capture({"check"}, walk_proj, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Diag_Error)
		testing.expect(t, strings.contains(c.stdout, "src/bad.ts:1:"))
		testing.expect(t, strings.contains(c.stdout, "T3131"))
		testing.expect(t, !strings.contains(c.stdout, "dist/ignored.ts"), "ignored dir must not be checked")
	}
}

@(test)
test_check_overrides_warnings_as_errors :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp_root, tmp_err := os.make_directory_temp("", "mimir-cli-ovr-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	proj, _ := os.join_path({tmp_root, "proj"}, alloc)
	defer delete(proj, alloc)

	// Unused scoped CSS selector emits Svelte Warning H5250.
	warn_svelte := "<p>hello</p>\n<style>.never-used { color: red; }</style>\n"
	_write_file(t, proj, {"src", "warn_only", "A.svelte"}, warn_svelte, alloc)
	_write_file(t, proj, {"src", "strict", "B.svelte"}, warn_svelte, alloc)

	// 1. warnings_as_errors = false with NO overrides -> exit 0 (warnings only).
	_write_file(t, proj, {"mimir.toml"}, `[workspace]
include = ["src/**"]
ignore = [".git/**"]
respect_gitignore = true
threads = 1

[check]
tsconfig = ""
svelte = true
astro = false
jsx = false
skip_lib_check = true
warnings_as_errors = false
`, alloc)
	{
		c := _run_capture({"check"}, proj, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c.stdout, "src/warn_only/A.svelte:"))
		testing.expect(t, strings.contains(c.stdout, "src/strict/B.svelte:"))
		testing.expect(t, strings.contains(c.stdout, "W[H5250]"))
		testing.expect(t, !strings.contains(c.stdout, "E[H5250]"))
	}

	// 2. [[overrides]] promotes only `src/strict/**` warnings to errors -> exit 1!
	_write_file(t, proj, {"mimir.toml"}, `[workspace]
include = ["src/**"]
ignore = [".git/**"]
respect_gitignore = true
threads = 1

[check]
tsconfig = ""
svelte = true
astro = false
jsx = false
skip_lib_check = true
warnings_as_errors = false

[[overrides]]
files = ["src/strict/**"]
[overrides.check]
warnings_as_errors = true
`, alloc)
	{
		c := _run_capture({"check"}, proj, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Diag_Error)

		// Verify line-by-line that A.svelte stays W[H5250] and B.svelte is promoted to E[H5250].
		saw_a_warn := false
		saw_b_err := false
		for line in strings.split_lines_iterator(&c.stdout) {
			if strings.contains(line, "src/warn_only/A.svelte:") && strings.contains(line, "W[H5250]") {
				saw_a_warn = true
			}
			if strings.contains(line, "src/strict/B.svelte:") && strings.contains(line, "E[H5250]") {
				saw_b_err = true
			}
		}
		testing.expect(t, saw_a_warn, "src/warn_only/A.svelte must remain a warning")
		testing.expect(t, saw_b_err, "src/strict/B.svelte must be promoted to an error by [[overrides]]")
	}
}

@(test)
test_skill_command :: proc(t: ^testing.T) {
	alloc := context.allocator

	// Unit-check manifest relative-path sanitizer edge cases.
	testing.expect(t, _is_safe_skill_rel_path("SKILL.md"))
	testing.expect(t, _is_safe_skill_rel_path("references/config.md"))
	testing.expect(t, _is_safe_skill_rel_path("references/sub/check.md"))
	testing.expect(t, !_is_safe_skill_rel_path(""))
	testing.expect(t, !_is_safe_skill_rel_path("/etc/passwd"))
	testing.expect(t, !_is_safe_skill_rel_path("../other-skill/SKILL.md"))
	testing.expect(t, !_is_safe_skill_rel_path("references/../custom-notes.md"))
	testing.expect(t, !_is_safe_skill_rel_path("./SKILL.md"))
	testing.expect(t, !_is_safe_skill_rel_path("references//config.md"))
	testing.expect(t, !_is_safe_skill_rel_path("references/"))
	testing.expect(t, !_is_safe_skill_rel_path("references\\old.md"))
	testing.expect(t, !_is_safe_skill_rel_path("bad\x00name.md"))
	testing.expect(t, !_is_safe_skill_rel_path("C:evil.md"))
	testing.expect(t, !_is_safe_skill_rel_path(".mimir-skill-manifest"))

	tmp_root, tmp_err := os.make_directory_temp("", "mimir-cli-skill-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	proj, _ := os.join_path({tmp_root, "empty_proj"}, alloc)
	defer delete(proj, alloc)
	testing.expect_value(t, os.make_directory(proj), nil)

	// 1. Fresh `mimir skill` creates `.agents/skills/mimir/` and `.agents/skills/odin-modern/`
	//    from scratch even when `.agents/` does not exist.
	{
		c := _run_capture({"skill"}, proj, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect_value(t, len(c.stderr), 0)
		testing.expect_value(
			t,
			c.stdout,
			"ok: synced mimir skill -> .agents/skills/mimir (12 files: 12 written, 0 unchanged, 0 removed)\n" +
				"ok: synced odin-modern skill -> .agents/skills/odin-modern (3 files: 3 written, 0 unchanged, 0 removed)\n",
		)

		skill_md_path, _ := os.join_path({proj, ".agents", "skills", "mimir", "SKILL.md"}, alloc)
		defer delete(skill_md_path, alloc)
		cfg_md_path, _ := os.join_path({proj, ".agents", "skills", "mimir", "references", "config.md"}, alloc)
		defer delete(cfg_md_path, alloc)
		chk_md_path, _ := os.join_path({proj, ".agents", "skills", "mimir", "references", "check.md"}, alloc)
		defer delete(chk_md_path, alloc)
		fmt_md_path, _ := os.join_path({proj, ".agents", "skills", "mimir", "references", "fmt.md"}, alloc)
		defer delete(fmt_md_path, alloc)
		lint_md_path, _ := os.join_path({proj, ".agents", "skills", "mimir", "references", "lint.md"}, alloc)
		defer delete(lint_md_path, alloc)
		plug_md_path, _ := os.join_path({proj, ".agents", "skills", "mimir", "references", "plugins.md"}, alloc)
		defer delete(plug_md_path, alloc)
		map_md_path, _ := os.join_path({proj, ".agents", "skills", "mimir", "references", "map.md"}, alloc)
		defer delete(map_md_path, alloc)
		ref_md_path, _ := os.join_path({proj, ".agents", "skills", "mimir", "references", "refactor.md"}, alloc)
		defer delete(ref_md_path, alloc)
		test_md_path, _ := os.join_path({proj, ".agents", "skills", "mimir", "references", "test.md"}, alloc)
		defer delete(test_md_path, alloc)
		browser_md_path, _ := os.join_path({proj, ".agents", "skills", "mimir", "references", "browser.md"}, alloc)
		defer delete(browser_md_path, alloc)
		perf_md_path, _ := os.join_path({proj, ".agents", "skills", "mimir", "references", "perf.md"}, alloc)
		defer delete(perf_md_path, alloc)
		report_md_path, _ := os.join_path({proj, ".agents", "skills", "mimir", "references", "report.md"}, alloc)
		defer delete(report_md_path, alloc)
		manifest_path, _ := os.join_path({proj, ".agents", "skills", "mimir", ".mimir-skill-manifest"}, alloc)
		defer delete(manifest_path, alloc)

		skill_bytes, r1 := os.read_entire_file(skill_md_path, alloc)
		testing.expect_value(t, r1, nil)
		defer delete(skill_bytes, alloc)
		testing.expect_value(t, string(skill_bytes), EMBEDDED_SKILL_FILES[0].content)

		cfg_bytes, r2 := os.read_entire_file(cfg_md_path, alloc)
		testing.expect_value(t, r2, nil)
		defer delete(cfg_bytes, alloc)
		testing.expect_value(t, string(cfg_bytes), EMBEDDED_SKILL_FILES[1].content)

		chk_bytes, r3 := os.read_entire_file(chk_md_path, alloc)
		testing.expect_value(t, r3, nil)
		defer delete(chk_bytes, alloc)
		testing.expect_value(t, string(chk_bytes), EMBEDDED_SKILL_FILES[2].content)

		fmt_bytes, r4 := os.read_entire_file(fmt_md_path, alloc)
		testing.expect_value(t, r4, nil)
		defer delete(fmt_bytes, alloc)
		testing.expect_value(t, string(fmt_bytes), EMBEDDED_SKILL_FILES[3].content)

		lint_bytes, r4b := os.read_entire_file(lint_md_path, alloc)
		testing.expect_value(t, r4b, nil)
		defer delete(lint_bytes, alloc)
		testing.expect_value(t, string(lint_bytes), EMBEDDED_SKILL_FILES[4].content)

		plug_bytes, r4c := os.read_entire_file(plug_md_path, alloc)
		testing.expect_value(t, r4c, nil)
		defer delete(plug_bytes, alloc)
		testing.expect_value(t, string(plug_bytes), EMBEDDED_SKILL_FILES[5].content)

		map_bytes, r4d := os.read_entire_file(map_md_path, alloc)
		testing.expect_value(t, r4d, nil)
		defer delete(map_bytes, alloc)
		testing.expect_value(t, string(map_bytes), EMBEDDED_SKILL_FILES[6].content)

		ref_bytes, r4e := os.read_entire_file(ref_md_path, alloc)
		testing.expect_value(t, r4e, nil)
		defer delete(ref_bytes, alloc)
		testing.expect_value(t, string(ref_bytes), EMBEDDED_SKILL_FILES[7].content)

		test_bytes, r4f := os.read_entire_file(test_md_path, alloc)
		testing.expect_value(t, r4f, nil)
		defer delete(test_bytes, alloc)
		testing.expect_value(t, string(test_bytes), EMBEDDED_SKILL_FILES[8].content)

		browser_bytes, r4g := os.read_entire_file(browser_md_path, alloc)
		testing.expect_value(t, r4g, nil)
		defer delete(browser_bytes, alloc)
		testing.expect_value(t, string(browser_bytes), EMBEDDED_SKILL_FILES[9].content)

		perf_bytes, r4h := os.read_entire_file(perf_md_path, alloc)
		testing.expect_value(t, r4h, nil)
		defer delete(perf_bytes, alloc)
		testing.expect_value(t, string(perf_bytes), EMBEDDED_SKILL_FILES[10].content)

		report_bytes, r4i := os.read_entire_file(report_md_path, alloc)
		testing.expect_value(t, r4i, nil)
		defer delete(report_bytes, alloc)
		testing.expect_value(t, string(report_bytes), EMBEDDED_SKILL_FILES[11].content)

		mf_bytes, r5 := os.read_entire_file(manifest_path, alloc)
		testing.expect_value(t, r5, nil)
		defer delete(mf_bytes, alloc)
		testing.expect_value(
			t,
			string(mf_bytes),
			"SKILL.md\nreferences/config.md\nreferences/check.md\nreferences/fmt.md\nreferences/lint.md\nreferences/plugins.md\nreferences/map.md\nreferences/refactor.md\nreferences/test.md\nreferences/browser.md\nreferences/perf.md\nreferences/report.md\n",
		)

		// Verify embedded `odin-modern` skill files and manifest were provisioned identically.
		odin_skill_path, _ := os.join_path({proj, ".agents", "skills", "odin-modern", "SKILL.md"}, alloc)
		defer delete(odin_skill_path, alloc)
		odin_dev_path, _ := os.join_path({proj, ".agents", "skills", "odin-modern", "references", "dev-2026-12.md"}, alloc)
		defer delete(odin_dev_path, alloc)
		odin_perf_path, _ := os.join_path({proj, ".agents", "skills", "odin-modern", "references", "perf-patterns.md"}, alloc)
		defer delete(odin_perf_path, alloc)
		odin_mf_path, _ := os.join_path({proj, ".agents", "skills", "odin-modern", ".mimir-skill-manifest"}, alloc)
		defer delete(odin_mf_path, alloc)

		odin_s_bytes, or1 := os.read_entire_file(odin_skill_path, alloc)
		testing.expect_value(t, or1, nil)
		defer delete(odin_s_bytes, alloc)
		testing.expect_value(t, string(odin_s_bytes), EMBEDDED_ODIN_SKILL_FILES[0].content)

		odin_d_bytes, or2 := os.read_entire_file(odin_dev_path, alloc)
		testing.expect_value(t, or2, nil)
		defer delete(odin_d_bytes, alloc)
		testing.expect_value(t, string(odin_d_bytes), EMBEDDED_ODIN_SKILL_FILES[1].content)

		odin_p_bytes, or3 := os.read_entire_file(odin_perf_path, alloc)
		testing.expect_value(t, or3, nil)
		defer delete(odin_p_bytes, alloc)
		testing.expect_value(t, string(odin_p_bytes), EMBEDDED_ODIN_SKILL_FILES[2].content)

		odin_mf_bytes, or4 := os.read_entire_file(odin_mf_path, alloc)
		testing.expect_value(t, or4, nil)
		defer delete(odin_mf_bytes, alloc)
		testing.expect_value(
			t,
			string(odin_mf_bytes),
			"SKILL.md\nreferences/dev-2026-12.md\nreferences/perf-patterns.md\n",
		)
	}

	// 2. Second run (`mimir skill sync`) is idempotent for both mimir and managed odin-modern.
	{
		c := _run_capture({"skill", "sync"}, proj, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect_value(t, len(c.stderr), 0)
		testing.expect_value(
			t,
			c.stdout,
			"ok: synced mimir skill -> .agents/skills/mimir (12 files: 0 written, 12 unchanged, 0 removed)\n" +
				"ok: synced odin-modern skill -> .agents/skills/odin-modern (3 files: 0 written, 3 unchanged, 0 removed)\n",
		)
	}

	// 3. Preserve sibling skills & custom untracked user files; remove stale managed files; reject tampered traversal.
	sibling_content := "---\nname: other-skill\n---\nDO NOT TOUCH\n"
	custom_content := "# user custom notes\nkeep forever\n"
	_write_file(t, proj, {".agents", "skills", "other-skill", "SKILL.md"}, sibling_content, alloc)
	_write_file(t, proj, {".agents", "skills", "mimir", "custom-notes.md"}, custom_content, alloc)
	_write_file(t, proj, {".agents", "skills", "mimir", "references", "old.md"}, "obsolete doc\n", alloc)

	// Tamper manifest: include legitimate stale file + dangerous traversal entries.
	_write_file(
		t,
		proj,
		{".agents", "skills", "mimir", ".mimir-skill-manifest"},
		"SKILL.md\nreferences/config.md\nreferences/check.md\nreferences/fmt.md\nreferences/lint.md\nreferences/plugins.md\nreferences/map.md\nreferences/refactor.md\nreferences/test.md\nreferences/browser.md\nreferences/perf.md\nreferences/report.md\nreferences/old.md\n../other-skill/SKILL.md\nreferences/../custom-notes.md\n/etc/passwd\n",
		alloc,
	)

	{
		c := _run_capture({"skill", "sync"}, proj, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect_value(t, len(c.stderr), 0)
		testing.expect_value(
			t,
			c.stdout,
			"ok: synced mimir skill -> .agents/skills/mimir (12 files: 0 written, 12 unchanged, 1 removed)\n" +
				"ok: synced odin-modern skill -> .agents/skills/odin-modern (3 files: 0 written, 3 unchanged, 0 removed)\n",
		)

		// Stale managed file MUST be removed.
		old_path, _ := os.join_path({proj, ".agents", "skills", "mimir", "references", "old.md"}, alloc)
		defer delete(old_path, alloc)
		testing.expect(t, !os.exists(old_path), "stale managed file references/old.md must be removed")

		// Sibling skill MUST remain byte-for-byte untouched.
		sib_path, _ := os.join_path({proj, ".agents", "skills", "other-skill", "SKILL.md"}, alloc)
		defer delete(sib_path, alloc)
		sib_bytes, sib_err := os.read_entire_file(sib_path, alloc)
		testing.expect_value(t, sib_err, nil)
		defer delete(sib_bytes, alloc)
		testing.expect_value(t, string(sib_bytes), sibling_content)

		// Custom untracked file inside mimir/ MUST remain byte-for-byte untouched.
		cust_path, _ := os.join_path({proj, ".agents", "skills", "mimir", "custom-notes.md"}, alloc)
		defer delete(cust_path, alloc)
		cust_bytes, cust_err := os.read_entire_file(cust_path, alloc)
		testing.expect_value(t, cust_err, nil)
		defer delete(cust_bytes, alloc)
		testing.expect_value(t, string(cust_bytes), custom_content)

		// Manifest MUST be rewritten cleanly without stale or tampered entries.
		mf_path, _ := os.join_path({proj, ".agents", "skills", "mimir", ".mimir-skill-manifest"}, alloc)
		defer delete(mf_path, alloc)
		mf_bytes, mf_err := os.read_entire_file(mf_path, alloc)
		testing.expect_value(t, mf_err, nil)
		defer delete(mf_bytes, alloc)
		testing.expect_value(
			t,
			string(mf_bytes),
			"SKILL.md\nreferences/config.md\nreferences/check.md\nreferences/fmt.md\nreferences/lint.md\nreferences/plugins.md\nreferences/map.md\nreferences/refactor.md\nreferences/test.md\nreferences/browser.md\nreferences/perf.md\nreferences/report.md\n",
		)
	}

	// 4. Outdated/modified SKILL.md is updated back to embedded content (1 written, 11 unchanged, 0 removed).
	_write_file(t, proj, {".agents", "skills", "mimir", "SKILL.md"}, "# outdated old skill\n", alloc)
	{
		c := _run_capture({"skill", "sync"}, proj, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect_value(
			t,
			c.stdout,
			"ok: synced mimir skill -> .agents/skills/mimir (12 files: 1 written, 11 unchanged, 0 removed)\n" +
				"ok: synced odin-modern skill -> .agents/skills/odin-modern (3 files: 0 written, 3 unchanged, 0 removed)\n",
		)

		skill_md_path, _ := os.join_path({proj, ".agents", "skills", "mimir", "SKILL.md"}, alloc)
		defer delete(skill_md_path, alloc)
		skill_bytes, r_err := os.read_entire_file(skill_md_path, alloc)
		testing.expect_value(t, r_err, nil)
		defer delete(skill_bytes, alloc)
		testing.expect_value(t, string(skill_bytes), EMBEDDED_SKILL_FILES[0].content)
	}

	// 5. Custom base directory via `--dir .claude/skills` writes cleanly to `.claude/skills/{mimir,odin-modern}/`.
	{
		c := _run_capture({"skill", "--dir", ".claude/skills"}, proj, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect_value(t, len(c.stderr), 0)
		testing.expect_value(
			t,
			c.stdout,
			"ok: synced mimir skill -> .claude/skills/mimir (12 files: 12 written, 0 unchanged, 0 removed)\n" +
				"ok: synced odin-modern skill -> .claude/skills/odin-modern (3 files: 3 written, 0 unchanged, 0 removed)\n",
		)

		claude_skill, _ := os.join_path({proj, ".claude", "skills", "mimir", "SKILL.md"}, alloc)
		defer delete(claude_skill, alloc)
		testing.expect(t, os.is_file(claude_skill))

		claude_chk, _ := os.join_path({proj, ".claude", "skills", "mimir", "references", "check.md"}, alloc)
		defer delete(claude_chk, alloc)
		testing.expect(t, os.is_file(claude_chk))

		claude_fmt, _ := os.join_path({proj, ".claude", "skills", "mimir", "references", "fmt.md"}, alloc)
		defer delete(claude_fmt, alloc)
		testing.expect(t, os.is_file(claude_fmt))

		claude_lint, _ := os.join_path({proj, ".claude", "skills", "mimir", "references", "lint.md"}, alloc)
		defer delete(claude_lint, alloc)
		testing.expect(t, os.is_file(claude_lint))

		claude_plug, _ := os.join_path({proj, ".claude", "skills", "mimir", "references", "plugins.md"}, alloc)
		defer delete(claude_plug, alloc)
		testing.expect(t, os.is_file(claude_plug))

		claude_map, _ := os.join_path({proj, ".claude", "skills", "mimir", "references", "map.md"}, alloc)
		defer delete(claude_map, alloc)
		testing.expect(t, os.is_file(claude_map))

		claude_odin, _ := os.join_path({proj, ".claude", "skills", "odin-modern", "SKILL.md"}, alloc)
		defer delete(claude_odin, alloc)
		testing.expect(t, os.is_file(claude_odin))
	}
	{
		c := _run_capture({"skill", "sync", "--dir=.claude/skills/"}, proj, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect_value(
			t,
			c.stdout,
			"ok: synced mimir skill -> .claude/skills/mimir (12 files: 0 written, 12 unchanged, 0 removed)\n" +
				"ok: synced odin-modern skill -> .claude/skills/odin-modern (3 files: 0 written, 3 unchanged, 0 removed)\n",
		)
	}

	// 6. Bad args fail fast with exit 2.
	{
		c1 := _run_capture({"skill", "bogus"}, proj, alloc)
		defer _capture_destroy(&c1)
		testing.expect_value(t, c1.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, strings.contains(c1.stderr, "unknown subcommand"))

		c2 := _run_capture({"skill", "sync", "extra"}, proj, alloc)
		defer _capture_destroy(&c2)
		testing.expect_value(t, c2.code, Exit_Code.Usage_Or_Config)

		c3 := _run_capture({"skill", "--dir", ""}, proj, alloc)
		defer _capture_destroy(&c3)
		testing.expect_value(t, c3.code, Exit_Code.Usage_Or_Config)

		c4 := _run_capture({"skill", "--dir"}, proj, alloc)
		defer _capture_destroy(&c4)
		testing.expect_value(t, c4.code, Exit_Code.Usage_Or_Config)

		c5 := _run_capture({"skill", "--dir="}, proj, alloc)
		defer _capture_destroy(&c5)
		testing.expect_value(t, c5.code, Exit_Code.Usage_Or_Config)

		c6 := _run_capture({"skill", "--dir", "bad\x00dir"}, proj, alloc)
		defer _capture_destroy(&c6)
		testing.expect_value(t, c6.code, Exit_Code.Usage_Or_Config)

		c7 := _run_capture({"skill", "--unknown"}, proj, alloc)
		defer _capture_destroy(&c7)
		testing.expect_value(t, c7.code, Exit_Code.Usage_Or_Config)
	}
}

@(test)
test_skill_odin_modern_preservation_and_no_odin_flag :: proc(t: ^testing.T) {
	alloc := context.allocator

	// Unit-check Odin skill directory name matcher.
	testing.expect(t, _is_odin_skill_dir_name("odin"))
	testing.expect(t, _is_odin_skill_dir_name("Odin"))
	testing.expect(t, _is_odin_skill_dir_name("odin-modern"))
	testing.expect(t, _is_odin_skill_dir_name("ODIN-custom"))
	testing.expect(t, _is_odin_skill_dir_name("odin_rules"))
	testing.expect(t, !_is_odin_skill_dir_name(""))
	testing.expect(t, !_is_odin_skill_dir_name("odi"))
	testing.expect(t, !_is_odin_skill_dir_name("odinlang"))
	testing.expect(t, !_is_odin_skill_dir_name("mimir"))

	// Help text must document `--no-odin`.
	{
		ch := _run_capture({"help", "skill"}, ".", alloc)
		defer _capture_destroy(&ch)
		testing.expect_value(t, ch.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(ch.stdout, "--no-odin"))
	}

	tmp_root, tmp_err := os.make_directory_temp("", "mimir-cli-skill-odin-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	// 1. Existing user-authored `.agents/skills/odin/` is preserved completely untouched.
	proj_user_odin, _ := os.join_path({tmp_root, "user_odin"}, alloc)
	defer delete(proj_user_odin, alloc)
	user_odin_content := "---\nname: odin\n---\n# User custom Odin skill\n"
	_write_file(t, proj_user_odin, {".agents", "skills", "odin", "SKILL.md"}, user_odin_content, alloc)
	{
		c := _run_capture({"skill"}, proj_user_odin, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect_value(t, len(c.stderr), 0)
		testing.expect_value(
			t,
			c.stdout,
			"ok: synced mimir skill -> .agents/skills/mimir (12 files: 12 written, 0 unchanged, 0 removed)\n" +
				"ok: kept existing user Odin skill -> .agents/skills/odin\n",
		)

		// User `odin/SKILL.md` MUST remain untouched and `odin-modern/` MUST NOT be created.
		u_path, _ := os.join_path({proj_user_odin, ".agents", "skills", "odin", "SKILL.md"}, alloc)
		defer delete(u_path, alloc)
		u_bytes, u_err := os.read_entire_file(u_path, alloc)
		testing.expect_value(t, u_err, nil)
		defer delete(u_bytes, alloc)
		testing.expect_value(t, string(u_bytes), user_odin_content)

		om_dir, _ := os.join_path({proj_user_odin, ".agents", "skills", "odin-modern"}, alloc)
		defer delete(om_dir, alloc)
		testing.expect(t, !os.exists(om_dir), "odin-modern must not be created when user odin/ exists")
	}

	// 2. Existing unmanaged `.agents/skills/odin-modern/` (without `.mimir-skill-manifest`) is preserved untouched.
	proj_unmanaged, _ := os.join_path({tmp_root, "unmanaged_odin_modern"}, alloc)
	defer delete(proj_unmanaged, alloc)
	unmanaged_content := "---\nname: odin-modern\n---\n# Hand-crafted unmanaged Odin skill\n"
	_write_file(t, proj_unmanaged, {".agents", "skills", "odin-modern", "SKILL.md"}, unmanaged_content, alloc)
	{
		c := _run_capture({"skill", "sync"}, proj_unmanaged, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect_value(t, len(c.stderr), 0)
		testing.expect_value(
			t,
			c.stdout,
			"ok: synced mimir skill -> .agents/skills/mimir (12 files: 12 written, 0 unchanged, 0 removed)\n" +
				"ok: kept existing user Odin skill -> .agents/skills/odin-modern\n",
		)

		u_path, _ := os.join_path({proj_unmanaged, ".agents", "skills", "odin-modern", "SKILL.md"}, alloc)
		defer delete(u_path, alloc)
		u_bytes, u_err := os.read_entire_file(u_path, alloc)
		testing.expect_value(t, u_err, nil)
		defer delete(u_bytes, alloc)
		testing.expect_value(t, string(u_bytes), unmanaged_content)

		mf_path, _ := os.join_path({proj_unmanaged, ".agents", "skills", "odin-modern", ".mimir-skill-manifest"}, alloc)
		defer delete(mf_path, alloc)
		testing.expect(t, !os.exists(mf_path), "unmanaged odin-modern must not gain a manifest")
	}

	// 3. `mimir skill --no-odin` installs ONLY `mimir/` and skips `odin-modern/`.
	proj_no_odin, _ := os.join_path({tmp_root, "no_odin"}, alloc)
	defer delete(proj_no_odin, alloc)
	testing.expect_value(t, os.make_directory(proj_no_odin), nil)
	{
		c := _run_capture({"skill", "--no-odin"}, proj_no_odin, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect_value(t, len(c.stderr), 0)
		testing.expect_value(
			t,
			c.stdout,
			"ok: synced mimir skill -> .agents/skills/mimir (12 files: 12 written, 0 unchanged, 0 removed)\n",
		)

		m_path, _ := os.join_path({proj_no_odin, ".agents", "skills", "mimir", "SKILL.md"}, alloc)
		defer delete(m_path, alloc)
		testing.expect(t, os.is_file(m_path), "mimir skill must still be installed with --no-odin")

		om_dir, _ := os.join_path({proj_no_odin, ".agents", "skills", "odin-modern"}, alloc)
		defer delete(om_dir, alloc)
		testing.expect(t, !os.exists(om_dir), "odin-modern must be skipped when --no-odin is passed")
	}
}

@(private = "file")
_TEST_FMT_CONFIG :: `[workspace]
include = ["src/**", "docs/**"]
ignore = [".git/**", "node_modules/**", "dist/**"]
respect_gitignore = true
threads = 0

[fmt]
line_width = 100
indent_style = "space"
indent_width = 2
quotes = "double"
semicolons = "always"
trailing_commas = "all"
html_whitespace = "css"
import_order = ""
css_order = ""
`

@(test)
test_fmt_flags_and_config_failures :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp_root, tmp_err := os.make_directory_temp("", "mimir-cli-fmt-err-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	// 1. Mutually exclusive flags & invalid flags -> exit 2.
	{
		c1 := _run_capture({"fmt", "--write", "--check"}, ".", alloc)
		defer _capture_destroy(&c1)
		testing.expect_value(t, c1.code, Exit_Code.Usage_Or_Config)

		c2 := _run_capture({"fmt", "--write", "--diff"}, ".", alloc)
		defer _capture_destroy(&c2)
		testing.expect_value(t, c2.code, Exit_Code.Usage_Or_Config)

		c3 := _run_capture({"fmt", "--check", "--diff"}, ".", alloc)
		defer _capture_destroy(&c3)
		testing.expect_value(t, c3.code, Exit_Code.Usage_Or_Config)

		c4 := _run_capture({"fmt", "--stdin", "app.ts", "src/a.ts"}, ".", alloc)
		defer _capture_destroy(&c4)
		testing.expect_value(t, c4.code, Exit_Code.Usage_Or_Config)

		c5 := _run_capture({"fmt", "--unknown"}, ".", alloc)
		defer _capture_destroy(&c5)
		testing.expect_value(t, c5.code, Exit_Code.Usage_Or_Config)

		for bad in ([?]string{"-1", "257", "abc", ""}) {
			ct := _run_capture({"fmt", "--threads", bad}, ".", alloc)
			defer _capture_destroy(&ct)
			testing.expect_value(t, ct.code, Exit_Code.Usage_Or_Config)
		}
	}

	// 2. Missing mimir.toml (bounded by .git) -> exit 2.
	no_cfg, _ := os.join_path({tmp_root, "no_cfg"}, alloc)
	defer delete(no_cfg, alloc)
	_write_file(t, no_cfg, {".git"}, "gitdir: /tmp/none\n", alloc)
	{
		c := _run_capture({"fmt"}, no_cfg, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, strings.contains(c.stderr, "mimir.toml not found"))
	}

	// 3. mimir.toml without [fmt] -> exit 2.
	no_fmt, _ := os.join_path({tmp_root, "no_fmt"}, alloc)
	defer delete(no_fmt, alloc)
	_write_file(t, no_fmt, {"mimir.toml"}, `[workspace]
include = ["src/**"]
ignore = [".git/**"]
respect_gitignore = true
threads = 0
`, alloc)
	{
		c := _run_capture({"fmt"}, no_fmt, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, strings.contains(c.stderr, "[fmt]"))
	}

	// 4. Missing positional path & unsupported --stdin dialect -> exit 2.
	proj, _ := os.join_path({tmp_root, "proj"}, alloc)
	defer delete(proj, alloc)
	_write_file(t, proj, {"mimir.toml"}, _TEST_FMT_CONFIG, alloc)
	{
		c1 := _run_capture({"fmt", "src/does_not_exist.ts"}, proj, alloc)
		defer _capture_destroy(&c1)
		testing.expect_value(t, c1.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, strings.contains(c1.stderr, "path not found"))

		c2 := _run_capture_stdin({"fmt", "--stdin", "notes.txt"}, proj, "hello\n", alloc)
		defer _capture_destroy(&c2)
		testing.expect_value(t, c2.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, strings.contains(c2.stderr, "unsupported file dialect"))
	}
}

@(test)
test_fmt_multilang_workspace_write_check_diff :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp_root, tmp_err := os.make_directory_temp("", "mimir-cli-fmt-ws-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	proj, _ := os.join_path({tmp_root, "proj"}, alloc)
	defer delete(proj, alloc)
	_write_file(t, proj, {"mimir.toml"}, _TEST_FMT_CONFIG, alloc)

	// 8 multi-language unformatted files + 1 ignored file.
	_write_file(t, proj, {"src", "app.ts"}, "export const x:number=1+2\n", alloc)
	_write_file(t, proj, {"src", "Counter.svelte"}, "<script lang=\"ts\">let n:number=1+2</script><p>{n+1}</p><style>p{color:red}</style>\n", alloc)
	_write_file(t, proj, {"src", "Page.astro"}, "---\nconst title:string='Hi'\n---\n<h1>{title}</h1><style>h1{color:blue}</style>\n", alloc)
	_write_file(t, proj, {"src", "index.html"}, "<!doctype html><html><body><script>const a=1+2</script><style>body{margin:0}</style></body></html>\n", alloc)
	_write_file(t, proj, {"src", "styles.css"}, ".btn{color:red;padding:4px 8px}\n", alloc)
	_write_file(t, proj, {"src", "data.json"}, "{\"b\":2,\"a\":[1,2]}\n", alloc)
	_write_file(t, proj, {"src", "cfg.toml"}, "[pkg]\nname='mimir'\n", alloc)
	_write_file(t, proj, {"docs", "README.md"}, "#   Title\n\n```ts\nconst y:number=3+4\n```\n", alloc)
	_write_file(t, proj, {"dist", "ignored.ts"}, "const ignored=1+2\n", alloc)

	// 1. `--check` fails with exit 1 and F6006 diagnostics without modifying disk.
	{
		c := _run_capture({"fmt", "--check", "--threads", "2"}, proj, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Diag_Error)
		testing.expect(t, strings.contains(c.stdout, "E[F6006] fmt.not_formatted"))
		testing.expect(t, strings.contains(c.stdout, "src/app.ts:"))
		testing.expect(t, strings.contains(c.stdout, "src/Counter.svelte:"))
		testing.expect(t, strings.contains(c.stdout, "src/Page.astro:"))
		testing.expect(t, strings.contains(c.stdout, "docs/README.md:"))
		testing.expect(t, !strings.contains(c.stdout, "dist/ignored.ts"), "ignored dir must not be formatted")
		testing.expect_value(t, len(c.stderr), 0)
	}

	// 2. `--check --json` emits valid JSONL with F6006.
	{
		c := _run_capture({"fmt", "--check", "--json", "--threads", "2"}, proj, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Diag_Error)
		testing.expect(t, strings.has_prefix(c.stdout, `{"f":"docs/README.md"`), "JSONL output must be deterministically sorted")
		testing.expect(t, strings.contains(c.stdout, `"c":"F6006"`))
		testing.expect(t, strings.contains(c.stdout, `"t":"fmt.not_formatted"`))
		testing.expect(t, strings.contains(c.stdout, `"s":"E"`))
	}

	// 3. `--diff` emits unified diff without modifying files.
	{
		c := _run_capture({"fmt", "--diff", "src/app.ts"}, proj, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Diag_Error)
		testing.expect(t, strings.contains(c.stdout, "--- a/src/app.ts\n"))
		testing.expect(t, strings.contains(c.stdout, "+++ b/src/app.ts\n"))
		testing.expect(t, strings.contains(c.stdout, "-export const x:number=1+2\n"))
		testing.expect(t, strings.contains(c.stdout, "+export const x: number = 1 + 2;\n"))

		app_path, _ := os.join_path({proj, "src", "app.ts"}, alloc)
		defer delete(app_path, alloc)
		raw, r_err := os.read_entire_file(app_path, alloc)
		testing.expect_value(t, r_err, nil)
		defer delete(raw, alloc)
		testing.expect_value(t, string(raw), "export const x:number=1+2\n")
	}

	// 4. Default write mode formats all 8 files in parallel.
	{
		c := _run_capture({"fmt", "--threads", "4"}, proj, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect_value(t, c.stdout, "ok: formatted 8 files (8 changed, 0 unchanged)\n")
		testing.expect_value(t, len(c.stderr), 0)

		// Verify embedded formatting actually took place in .svelte and .md!
		svelte_path, _ := os.join_path({proj, "src", "Counter.svelte"}, alloc)
		defer delete(svelte_path, alloc)
		s_raw, sr_err := os.read_entire_file(svelte_path, alloc)
		testing.expect_value(t, sr_err, nil)
		defer delete(s_raw, alloc)
		testing.expect(t, strings.contains(string(s_raw), "let n: number = 1 + 2;"))
		testing.expect(t, strings.contains(string(s_raw), "{n + 1}"))
		testing.expect(t, strings.contains(string(s_raw), "color: red;"))

		md_path, _ := os.join_path({proj, "docs", "README.md"}, alloc)
		defer delete(md_path, alloc)
		m_raw, mr_err := os.read_entire_file(md_path, alloc)
		testing.expect_value(t, mr_err, nil)
		defer delete(m_raw, alloc)
		testing.expect(t, strings.contains(string(m_raw), "const y: number = 3 + 4;"))
	}

	// 5. Second write run skips all unchanged files (0 changed, 8 unchanged).
	{
		c := _run_capture({"fmt", "--write", "--threads", "4"}, proj, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect_value(t, c.stdout, "ok: formatted 8 files (0 changed, 8 unchanged)\n")
	}

	// 6. `--check`, `--check --json`, and `--diff` all pass with exit 0 now.
	{
		c1 := _run_capture({"fmt", "--check"}, proj, alloc)
		defer _capture_destroy(&c1)
		testing.expect_value(t, c1.code, Exit_Code.Ok)
		testing.expect_value(t, c1.stdout, "ok: checked 8 files (all formatted)\n")

		c2 := _run_capture({"fmt", "--check", "--json"}, proj, alloc)
		defer _capture_destroy(&c2)
		testing.expect_value(t, c2.code, Exit_Code.Ok)
		testing.expect_value(t, len(c2.stdout), 0)

		c3 := _run_capture({"fmt", "--diff"}, proj, alloc)
		defer _capture_destroy(&c3)
		testing.expect_value(t, c3.code, Exit_Code.Ok)
		testing.expect_value(t, len(c3.stdout), 0)
	}
}

@(test)
test_fmt_stdin_overrides_and_syntax_safety :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp_root, tmp_err := os.make_directory_temp("", "mimir-cli-fmt-ovr-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	proj, _ := os.join_path({tmp_root, "proj"}, alloc)
	defer delete(proj, alloc)
	_write_file(t, proj, {"mimir.toml"}, `[workspace]
include = ["src/**"]
ignore = [".git/**"]
respect_gitignore = true
threads = 2

[fmt]
line_width = 100
indent_style = "space"
indent_width = 2
quotes = "double"
semicolons = "always"
trailing_commas = "all"
html_whitespace = "css"
import_order = ""
css_order = ""

[[overrides]]
files = ["src/legacy/**"]
[overrides.fmt]
quotes = "single"
semicolons = "as_needed"
`, alloc)

	// 1. `--stdin app.ts` formats to stdout (default, --check, --diff, and [[overrides]]).
	{
		c1 := _run_capture_stdin({"fmt", "--stdin", "app.ts"}, proj, "const s:string='hi'\n", alloc)
		defer _capture_destroy(&c1)
		testing.expect_value(t, c1.code, Exit_Code.Ok)
		testing.expect_value(t, c1.stdout, "const s: string = \"hi\";\n")

		// Override matches `src/legacy/mod.ts` -> single quotes + no semicolons.
		c2 := _run_capture_stdin({"fmt", "--stdin", "src/legacy/mod.ts"}, proj, "const s:string=\"hi\";\n", alloc)
		defer _capture_destroy(&c2)
		testing.expect_value(t, c2.code, Exit_Code.Ok)
		testing.expect_value(t, c2.stdout, "const s: string = 'hi'\n")

		// `--stdin --check` unformatted -> exit 1 + F6006; already formatted -> exit 0.
		c3 := _run_capture_stdin({"fmt", "--stdin", "app.ts", "--check"}, proj, "const x=1\n", alloc)
		defer _capture_destroy(&c3)
		testing.expect_value(t, c3.code, Exit_Code.Diag_Error)
		testing.expect(t, strings.contains(c3.stdout, "E[F6006]"))

		c4 := _run_capture_stdin({"fmt", "--stdin", "app.ts", "--check"}, proj, "const x = 1;\n", alloc)
		defer _capture_destroy(&c4)
		testing.expect_value(t, c4.code, Exit_Code.Ok)

		// `--stdin --diff` unformatted -> exit 1 + unified diff.
		c5 := _run_capture_stdin({"fmt", "--stdin", "app.ts", "--diff"}, proj, "const x=1\n", alloc)
		defer _capture_destroy(&c5)
		testing.expect_value(t, c5.code, Exit_Code.Diag_Error)
		testing.expect(t, strings.contains(c5.stdout, "--- a/app.ts\n"))
		testing.expect(t, strings.contains(c5.stdout, "+const x = 1;\n"))

		// `--stdin` syntax error -> exit 1 + parse diagnostic.
		c6 := _run_capture_stdin({"fmt", "--stdin", "broken.ts", "--json"}, proj, "const = ;\n", alloc)
		defer _capture_destroy(&c6)
		testing.expect_value(t, c6.code, Exit_Code.Diag_Error)
		testing.expect(t, strings.contains(c6.stdout, `"f":"broken.ts"`))
		testing.expect(t, strings.contains(c6.stdout, `"s":"E"`))
	}

	// 2. Per-glob `[overrides.fmt]` on disk + syntax-error file stays completely untouched!
	broken_src := "export const = ; // broken\n"
	_write_file(t, proj, {"src", "modern.ts"}, "export const a='hello'\n", alloc)
	_write_file(t, proj, {"src", "legacy", "old.ts"}, "export const b=\"world\";\n", alloc)
	_write_file(t, proj, {"src", "broken.ts"}, broken_src, alloc)

	{
		c := _run_capture({"fmt", "--threads", "2"}, proj, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Diag_Error)
		testing.expect(t, strings.contains(c.stdout, "src/broken.ts:"), "must report syntax error on broken.ts")

		// Verify broken.ts was NOT modified on disk.
		broken_path, _ := os.join_path({proj, "src", "broken.ts"}, alloc)
		defer delete(broken_path, alloc)
		b_raw, br_err := os.read_entire_file(broken_path, alloc)
		testing.expect_value(t, br_err, nil)
		defer delete(b_raw, alloc)
		testing.expect_value(t, string(b_raw), broken_src)

		// Verify modern.ts used base [fmt] (double quotes + semi).
		modern_path, _ := os.join_path({proj, "src", "modern.ts"}, alloc)
		defer delete(modern_path, alloc)
		m_raw, mr_err := os.read_entire_file(modern_path, alloc)
		testing.expect_value(t, mr_err, nil)
		defer delete(m_raw, alloc)
		testing.expect_value(t, string(m_raw), "export const a = \"hello\";\n")

		// Verify legacy/old.ts used [overrides.fmt] (single quotes + no semi).
		old_path, _ := os.join_path({proj, "src", "legacy", "old.ts"}, alloc)
		defer delete(old_path, alloc)
		o_raw, or_err := os.read_entire_file(old_path, alloc)
		testing.expect_value(t, or_err, nil)
		defer delete(o_raw, alloc)
		testing.expect_value(t, string(o_raw), "export const b = 'world'\n")
	}
}

@(private = "file")
_populate_redteam_mixed_workspace :: proc(
	t: ^testing.T,
	proj: string,
	rel_paths: ^[dynamic]string,
	alloc: mem.Allocator,
) {
	_write_file(t, proj, {"mimir.toml"}, `[workspace]
include = ["src/**"]
ignore = [".git/**"]
respect_gitignore = true
threads = 0

[fmt]
line_width = 80
indent_style = "space"
indent_width = 2
quotes = "double"
semicolons = "always"
trailing_commas = "all"
html_whitespace = "css"
import_order = ""
css_order = ""
`, alloc)

	Template :: struct {
		ext: string,
		src: string,
	}
	templates := [?]Template{
		{".js", "export function add(a,b){return a+b}\n"},
		{".ts", "export const val:number=1+2+3\n"},
		{".json", "{\"z\":1,\"a\":[1,2,3],\"nested\":{\"k\":\"v\"}}"},
		{".jsonc", "{ // header\n  \"a\": 1, \"b\": [1, 2,] }\n"},
		{".toml", "[pkg]\nname='mimir'\narr=[1,2,3]\n"},
		{".yaml", "name:   mimir\nitems: [  1,   2,   3 ]\n"},
		{".xml", "<root a='1'   b='2'><child>hi</child></root>\n"},
		{".css", ".card{display:flex;gap:8px;color:red}\n"},
		{".html", "<div><span>hi</span><p>world</p></div>\n"},
		{".md", "#   Heading\n\n-  one\n-  two\n"},
	}

	// 110 mixed-language files (11 groups x 10 dialects) across nested subdirectories.
	for i in 0 ..< 110 {
		tmpl := templates[i % len(templates)]
		dir_buf: [16]u8 = ---
		idx_buf: [16]u8 = ---
		dir_s := strconv.write_int(dir_buf[:], i64(i / 10), 10)
		idx_s := strconv.write_int(idx_buf[:], i64(i), 10)

		sub_dir := strings.concatenate({"g", dir_s}, alloc)
		defer delete(sub_dir, alloc)
		fname := strings.concatenate({"file_", idx_s, tmpl.ext}, alloc)
		defer delete(fname, alloc)

		_write_file(t, proj, {"src", sub_dir, fname}, tmpl.src, alloc)

		if rel_paths != nil {
			rel, j_err := os.join_path({"src", sub_dir, fname}, alloc)
			testing.expect_value(t, j_err, mem.Allocator_Error.None)
			_, a_err := append(rel_paths, rel)
			testing.expect_value(t, a_err, mem.Allocator_Error.None)
		}
	}
}

@(test)
test_redteam_fmt_parallel_determinism_110_files :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp_root, tmp_err := os.make_directory_temp("", "mimir-cli-fmt-det-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	ws1, _ := os.join_path({tmp_root, "ws1"}, alloc)
	defer delete(ws1, alloc)
	ws4, _ := os.join_path({tmp_root, "ws4"}, alloc)
	defer delete(ws4, alloc)

	rel_paths, rp_err := make([dynamic]string, 0, 110, alloc)
	testing.expect_value(t, rp_err, mem.Allocator_Error.None)
	defer {
		for p in rel_paths {
			delete(p, alloc)
		}
		delete(rel_paths)
	}

	_populate_redteam_mixed_workspace(t, ws1, &rel_paths, alloc)
	_populate_redteam_mixed_workspace(t, ws4, nil, alloc)

	// 1. `--check --threads 1` vs `--threads 4` MUST be byte-for-byte identical.
	{
		c1 := _run_capture({"fmt", "--check", "--threads", "1"}, ws1, alloc)
		defer _capture_destroy(&c1)
		c4 := _run_capture({"fmt", "--check", "--threads", "4"}, ws4, alloc)
		defer _capture_destroy(&c4)
		testing.expect_value(t, c1.code, Exit_Code.Diag_Error)
		testing.expect_value(t, c4.code, c1.code)
		testing.expect_value(t, c4.stdout, c1.stdout)
		testing.expect_value(t, c4.stderr, c1.stderr)
	}

	// 2. `--diff --threads 1` vs `--threads 4` MUST be byte-for-byte identical.
	{
		d1 := _run_capture({"fmt", "--diff", "--threads", "1"}, ws1, alloc)
		defer _capture_destroy(&d1)
		d4 := _run_capture({"fmt", "--diff", "--threads", "4"}, ws4, alloc)
		defer _capture_destroy(&d4)
		testing.expect_value(t, d1.code, Exit_Code.Diag_Error)
		testing.expect_value(t, d4.code, d1.code)
		testing.expect_value(t, d4.stdout, d1.stdout)
		testing.expect_value(t, d4.stderr, d1.stderr)
	}

	// 3. `--write --threads 1` vs `--threads 4` MUST produce identical stdout and identical files on disk!
	{
		w1 := _run_capture({"fmt", "--write", "--threads", "1"}, ws1, alloc)
		defer _capture_destroy(&w1)
		w4 := _run_capture({"fmt", "--write", "--threads", "4"}, ws4, alloc)
		defer _capture_destroy(&w4)
		testing.expect_value(t, w1.code, Exit_Code.Ok)
		testing.expect_value(t, w4.code, w1.code)
		testing.expect_value(t, w4.stdout, w1.stdout)
		testing.expect_value(t, w4.stderr, w1.stderr)
		testing.expect(t, strings.contains(w1.stdout, "formatted 110 files"), "must format all 110 files")

		for rel in rel_paths {
			p1, _ := os.join_path({ws1, rel}, alloc)
			defer delete(p1, alloc)
			p4, _ := os.join_path({ws4, rel}, alloc)
			defer delete(p4, alloc)

			b1, e1 := os.read_entire_file(p1, alloc)
			testing.expect_value(t, e1, nil)
			defer delete(b1, alloc)
			b4, e4 := os.read_entire_file(p4, alloc)
			testing.expect_value(t, e4, nil)
			defer delete(b4, alloc)

			testing.expectf(t, string(b1) == string(b4), "file %s diverged between threads=1 and threads=4", rel)
		}
	}

	// 4. Subsequent `--check --threads 4` must pass with exit 0.
	{
		chk := _run_capture({"fmt", "--check", "--threads", "4"}, ws4, alloc)
		defer _capture_destroy(&chk)
		testing.expect_value(t, chk.code, Exit_Code.Ok)
		testing.expect_value(t, chk.stdout, "ok: checked 110 files (all formatted)\n")
	}
}

@(test)
test_redteam_fmt_cli_edge_cases :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp_root, tmp_err := os.make_directory_temp("", "mimir-cli-fmt-rt-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	proj, _ := os.join_path({tmp_root, "proj"}, alloc)
	defer delete(proj, alloc)
	_write_file(t, proj, {"mimir.toml"}, `[workspace]
include = ["src/**"]
ignore = [".git/**"]
respect_gitignore = true
threads = 2

[fmt]
line_width = 100
indent_style = "space"
indent_width = 2
quotes = "double"
semicolons = "always"
trailing_commas = "all"
html_whitespace = "css"
import_order = ""
css_order = ""

[[overrides]]
files = ["src/nested/deep/**/*.json"]
[overrides.fmt]
indent_width = 4

[[overrides]]
files = ["src/nested/deep/**/*.ts"]
[overrides.fmt]
quotes = "single"
semicolons = "as_needed"
`, alloc)

	// 1. Empty 0-byte files: .toml/.yaml/.ts succeed unchanged; .json/.xml fail as syntax error untouched.
	_write_file(t, proj, {"src", "empty.toml"}, "", alloc)
	_write_file(t, proj, {"src", "empty.yaml"}, "", alloc)
	_write_file(t, proj, {"src", "empty.ts"}, "", alloc)
	_write_file(t, proj, {"src", "empty.json"}, "", alloc)
	_write_file(t, proj, {"src", "empty.xml"}, "", alloc)
	{
		c_ok := _run_capture({"fmt", "--check", "src/empty.toml", "src/empty.yaml", "src/empty.ts"}, proj, alloc)
		defer _capture_destroy(&c_ok)
		testing.expect_value(t, c_ok.code, Exit_Code.Ok)

		c_bad := _run_capture({"fmt", "src/empty.json", "src/empty.xml"}, proj, alloc)
		defer _capture_destroy(&c_bad)
		testing.expect_value(t, c_bad.code, Exit_Code.Diag_Error)
	}

	// 2. Binary / invalid UTF-8 file MUST be rejected safely and NEVER modified on disk!
	bin_bytes := "a: \"\xff\xfe\x00\x80\"\n"
	_write_file(t, proj, {"src", "binary.yaml"}, bin_bytes, alloc)
	{
		c_bin := _run_capture({"fmt", "src/binary.yaml"}, proj, alloc)
		defer _capture_destroy(&c_bin)
		testing.expect_value(t, c_bin.code, Exit_Code.Diag_Error)
		testing.expect(t, strings.contains(c_bin.stdout, "fmt.invalid_utf8"), "must report fmt.invalid_utf8")

		bin_path, _ := os.join_path({proj, "src", "binary.yaml"}, alloc)
		defer delete(bin_path, alloc)
		raw, rerr := os.read_entire_file(bin_path, alloc)
		testing.expect_value(t, rerr, nil)
		defer delete(raw, alloc)
		testing.expect_value(t, string(raw), bin_bytes)

		// Also `--stdin` with invalid UTF-8 must reject with exit 1.
		c_sbin := _run_capture_stdin({"fmt", "--stdin", "src/binary.yaml"}, proj, bin_bytes, alloc)
		defer _capture_destroy(&c_sbin)
		testing.expect_value(t, c_sbin.code, Exit_Code.Diag_Error)
		testing.expect(t, strings.contains(c_sbin.stdout, "fmt.invalid_utf8"))
	}

	// 3. `--stdin` with empty input & unsupported extension.
	{
		c_et := _run_capture_stdin({"fmt", "--stdin", "empty.toml"}, proj, "", alloc)
		defer _capture_destroy(&c_et)
		testing.expect_value(t, c_et.code, Exit_Code.Ok)
		testing.expect_value(t, c_et.stdout, "")

		c_ej := _run_capture_stdin({"fmt", "--stdin", "empty.json"}, proj, "", alloc)
		defer _capture_destroy(&c_ej)
		testing.expect_value(t, c_ej.code, Exit_Code.Diag_Error)

		c_un := _run_capture_stdin({"fmt", "--stdin", "archive.bin"}, proj, "abc", alloc)
		defer _capture_destroy(&c_un)
		testing.expect_value(t, c_un.code, Exit_Code.Usage_Or_Config)
	}

	// 4. `--diff` on file without trailing newline MUST include `\ No newline at end of file`.
	_write_file(t, proj, {"src", "nonl.json"}, "{\"a\":1,\"b\":2}", alloc)
	{
		c_diff := _run_capture({"fmt", "--diff", "src/nonl.json"}, proj, alloc)
		defer _capture_destroy(&c_diff)
		testing.expect_value(t, c_diff.code, Exit_Code.Diag_Error)
		testing.expect(t, strings.contains(c_diff.stdout, "\\ No newline at end of file\n"), "diff must mark missing EOF newline")
	}

	// 5. Nested `[overrides.fmt]` globs: on-disk AND `--stdin` invoked from nested subdirectory cwd!
	_write_file(t, proj, {"src", "nested", "deep", "sub", "cfg.json"}, "{\"a\":1,\"b\":2,\"c\":3,\"d\":4,\"e\":5,\"f\":6,\"g\":7,\"h\":8,\"i\":9,\"j\":10,\"k\":11,\"l\":12,\"m\":13,\"n\":14}\n", alloc)
	{
		c_ov := _run_capture({"fmt", "src/nested/deep/sub/cfg.json"}, proj, alloc)
		defer _capture_destroy(&c_ov)
		testing.expect_value(t, c_ov.code, Exit_Code.Ok)

		cfg_path, _ := os.join_path({proj, "src", "nested", "deep", "sub", "cfg.json"}, alloc)
		defer delete(cfg_path, alloc)
		raw, rerr := os.read_entire_file(cfg_path, alloc)
		testing.expect_value(t, rerr, nil)
		defer delete(raw, alloc)
		testing.expect(t, strings.contains(string(raw), "\n    \"a\": 1"), "nested glob override must apply indent_width=4")

		// Run `--stdin mod.ts` from nested cwd `proj/src/nested/deep/sub`!
		nested_cwd, _ := os.join_path({proj, "src", "nested", "deep", "sub"}, alloc)
		defer delete(nested_cwd, alloc)
		c_sub := _run_capture_stdin({"fmt", "--stdin", "mod.ts"}, nested_cwd, "export const s:string=\"hi\";\n", alloc)
		defer _capture_destroy(&c_sub)
		testing.expect_value(t, c_sub.code, Exit_Code.Ok)
		testing.expect_value(t, c_sub.stdout, "export const s: string = 'hi'\n")
	}

	// 6. Syntax-error file mixed with valid files: valid files formatted, broken untouched, exit 1.
	mixed_dir, _ := os.join_path({tmp_root, "mixed"}, alloc)
	defer delete(mixed_dir, alloc)
	_write_file(t, mixed_dir, {"mimir.toml"}, _TEST_FMT_CONFIG, alloc)
	_write_file(t, mixed_dir, {"src", "good.json"}, "{\"a\":1}", alloc)
	broken_json := "{\"a\": [1, 2}\n"
	_write_file(t, mixed_dir, {"src", "bad.json"}, broken_json, alloc)
	{
		c_mix := _run_capture({"fmt", "--threads", "2"}, mixed_dir, alloc)
		defer _capture_destroy(&c_mix)
		testing.expect_value(t, c_mix.code, Exit_Code.Diag_Error)

		good_p, _ := os.join_path({mixed_dir, "src", "good.json"}, alloc)
		defer delete(good_p, alloc)
		g_raw, _ := os.read_entire_file(good_p, alloc)
		defer delete(g_raw, alloc)
		testing.expect_value(t, string(g_raw), "{ \"a\": 1 }\n")

		bad_p, _ := os.join_path({mixed_dir, "src", "bad.json"}, alloc)
		defer delete(bad_p, alloc)
		b_raw, _ := os.read_entire_file(bad_p, alloc)
		defer delete(b_raw, alloc)
		testing.expect_value(t, string(b_raw), broken_json)
	}

	// 7. Symlink cycle inside workspace + read-only / permission errors (POSIX).
	when ODIN_OS == .Linux || ODIN_OS == .Darwin {
		sym_ws, _ := os.join_path({tmp_root, "sym_ws"}, alloc)
		defer delete(sym_ws, alloc)
		_write_file(t, sym_ws, {"mimir.toml"}, _TEST_FMT_CONFIG, alloc)
		_write_file(t, sym_ws, {"src", "a.json"}, "{\"x\":1}", alloc)

		link_path, _ := os.join_path({sym_ws, "src", "loop"}, alloc)
		defer delete(link_path, alloc)
		sym_err := os.symlink("..", link_path)
		testing.expect_value(t, sym_err, nil)

		c_sym := _run_capture({"fmt", "--threads", "2"}, sym_ws, alloc)
		defer _capture_destroy(&c_sym)
		testing.expect_value(t, c_sym.code, Exit_Code.Ok)

		// Read-only file write error (skip if running as root uid 0).
		ro_path, _ := os.join_path({sym_ws, "src", "ro.json"}, alloc)
		defer delete(ro_path, alloc)
		_write_file(t, sym_ws, {"src", "ro.json"}, "{\"ro\":1}", alloc)
		if os.change_mode(ro_path, os.perm(0o444)) == nil {
			defer _ = os.change_mode(ro_path, os.perm(0o644))
			// Verify chmod actually blocks writes (not root).
			if w_test_err := os.write_entire_file(ro_path, "{\"ro\":1}"); w_test_err != nil {
				c_ro := _run_capture({"fmt", "src/ro.json"}, sym_ws, alloc)
				defer _capture_destroy(&c_ro)
				testing.expect_value(t, c_ro.code, Exit_Code.IO_Error)
				testing.expect(t, strings.contains(c_ro.stderr, "failed to write"), "must report write error")
			}
		}

		// Unreadable file read error.
		nr_path, _ := os.join_path({sym_ws, "src", "noread.json"}, alloc)
		defer delete(nr_path, alloc)
		_write_file(t, sym_ws, {"src", "noread.json"}, "{\"nr\":1}", alloc)
		if os.change_mode(nr_path, os.perm(0o000)) == nil {
			defer _ = os.change_mode(nr_path, os.perm(0o644))
			if r_test, r_test_err := os.read_entire_file(nr_path, alloc); r_test_err != nil {
				c_nr := _run_capture({"fmt", "src/noread.json"}, sym_ws, alloc)
				defer _capture_destroy(&c_nr)
				testing.expect_value(t, c_nr.code, Exit_Code.IO_Error)
				testing.expect(t, strings.contains(c_nr.stderr, "failed to read"), "must report read error")
			} else {
				delete(r_test, alloc)
			}
		}
	}
}

// =============================================================================
// `mimir lint` & `mimir validate` (Lint Rules + Native Plugins) E2E Tests
// =============================================================================

@(private = "file")
_TEST_LINT_CONFIG :: `[workspace]
include = ["**/*"]
ignore = ["node_modules/**", "dist/**", ".mimir/**"]
respect_gitignore = false
threads = 0

[lint]
type_aware = true
typos = true
unused = true
entry_points = []
ignore_words = ["mimir"]
plugins = []
warnings_as_errors = false
`

@(private = "file")
_TEST_CUSTOM_PLUGIN_SRC :: `package mimir_custom_plugin

MIMIR_PLUGIN_ABI_VERSION :: u32(1)
MIMIR_DIALECT_MASK_ALL   :: u32(0xFFFF_FFFF)
MIMIR_SEV_ERROR          :: u8(2)
MIMIR_FIX_NONE           :: u8(0)

Mimir_Str :: struct {
	ptr:  [^]u8,
	len:  u32,
	_pad: u32,
}

Mimir_Span :: struct {
	start: u32,
	end:   u32,
}

Mimir_Plugin_Token :: struct {
	kind:  u16,
	_pad:  u16,
	start: u32,
	end:   u32,
}

Mimir_Plugin_Fix_Edit :: struct {
	start:       u32,
	end:         u32,
	replacement: Mimir_Str,
}

Mimir_Plugin_Diag :: struct {
	code:       u16,
	severity:   u8,
	fix_kind:   u8,
	_pad0:      u32,
	span:       Mimir_Span,
	rule_name:  Mimir_Str,
	message:    Mimir_Str,
	fix_desc:   Mimir_Str,
	edits:      [^]Mimir_Plugin_Fix_Edit,
	edit_count: u32,
	_pad1:      u32,
}

Mimir_Plugin_File_View :: struct {
	path:        Mimir_Str,
	src:         Mimir_Str,
	dialect:     u8,
	_pad0:       [3]u8,
	line_count:  u32,
	tokens:      [^]Mimir_Plugin_Token,
	token_count: u32,
	_pad1:       u32,
}

Mimir_Plugin_Info :: struct {
	abi_version:  u32,
	dialect_mask: u32,
	name:         Mimir_Str,
	version:      Mimir_Str,
}

Mimir_Plugin_Emit_Fn :: #type proc "c" (ctx: rawptr, d: ^Mimir_Plugin_Diag)

@(private = "file")
_mstr :: #force_inline proc "c" (s: string) -> Mimir_Str {
	return Mimir_Str{ptr = raw_data(s), len = u32(len(s))}
}

@(export)
mimir_plugin_info :: proc "c" () -> Mimir_Plugin_Info {
	return Mimir_Plugin_Info{
		abi_version  = MIMIR_PLUGIN_ABI_VERSION,
		dialect_mask = MIMIR_DIALECT_MASK_ALL,
		name         = _mstr("no-forbidden-marker"),
		version      = _mstr("1.0.0"),
	}
}

@(export)
mimir_plugin_lint :: proc "c" (
	file: ^Mimir_Plugin_File_View,
	emit: Mimir_Plugin_Emit_Fn,
	ctx:  rawptr,
) {
	if file == nil || emit == nil || file.src.ptr == nil || file.src.len < 9 {
		return
	}
	src := file.src.ptr[:file.src.len]
	needle := "FORBIDDEN"
	n := len(src)
	m := len(needle)
	for i := 0; i + m <= n; i += 1 {
		matched := true
		for j := 0; j < m; j += 1 {
			if src[i + j] != needle[j] {
				matched = false
				break
			}
		}
		if matched {
			d := Mimir_Plugin_Diag{
				code      = 18001,
				severity  = MIMIR_SEV_ERROR,
				fix_kind  = MIMIR_FIX_NONE,
				span      = Mimir_Span{start = u32(i), end = u32(i + m)},
				rule_name = _mstr("no-forbidden-marker"),
				message   = _mstr("FORBIDDEN marker is disallowed"),
			}
			emit(ctx, &d)
			i += m - 1
		}
	}
}
`

@(test)
test_lint_list_rules_standalone :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp_root, tmp_err := os.make_directory_temp("", "mimir-cli-lint-list-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	// Works in an empty directory WITHOUT mimir.toml and prints all 113 built-in rules.
	c := _run_capture({"lint", "--list-rules"}, tmp_root, alloc)
	defer _capture_destroy(&c)
	testing.expect_value(t, c.code, Exit_Code.Ok)
	testing.expect_value(t, len(c.stderr), 0)
	testing.expect(t, strings.has_prefix(c.stdout, "code | rule | domain | default | fix | summary\n"))
	testing.expect(t, strings.contains(c.stdout, "X10001 | no-undef"))
	testing.expect(t, strings.contains(c.stdout, "X12011 | prefer-const"))
	testing.expect(t, strings.contains(c.stdout, "X12014 | prefer-node-protocol"))
	testing.expect(t, strings.contains(c.stdout, "X13501 | complexity/max-cognitive"))
	testing.expect(t, strings.contains(c.stdout, "X13502 | complexity/max-nesting"))
	testing.expect(t, strings.contains(c.stdout, "X14404 | svelte/no-class-directive"))
	testing.expect(t, strings.contains(c.stdout, "X14405 | svelte/no-use-action"))
	testing.expect(t, strings.contains(c.stdout, "X14417 | svelte/no-legacy-options"))
	testing.expect(t, strings.contains(c.stdout, "X14603 | astro/no-deprecated-astro-glob"))
	testing.expect(t, strings.contains(c.stdout, "X14604 | astro/no-deprecated-view-transitions"))
	testing.expect(t, strings.contains(c.stdout, "X14605 | astro/no-deprecated-zod-import"))
	testing.expect(t, strings.contains(c.stdout, "X14606 | astro/no-deprecated-entry-render"))
	testing.expect(t, strings.contains(c.stdout, "X14607 | astro/no-set-html-directive"))
	testing.expect(t, strings.contains(c.stdout, "X14608 | astro/no-conflict-set-directives"))
	testing.expect(t, strings.contains(c.stdout, "X14801 | react/rules-of-hooks"))
	testing.expect(t, strings.contains(c.stdout, "X14802 | react/jsx-key"))
	testing.expect(t, strings.contains(c.stdout, "X14808 | react/exhaustive-deps"))
	testing.expect(t, strings.contains(c.stdout, "X14811 | react/no-leaked-conditional-rendering"))
	testing.expect(t, strings.contains(c.stdout, "X14814 | react/no-children-prop"))
	testing.expect(t, strings.contains(c.stdout, "X15001 | ts/no-floating-promises"))
	testing.expect(t, strings.contains(c.stdout, "X16001 | typos/no-misspelling"))
	testing.expect(t, strings.contains(c.stdout, "X17008 | unused/unresolved-imports"))
	testing.expect(t, strings.contains(c.stdout, "X17501 | arch/no-cycles"))
	testing.expect(t, strings.contains(c.stdout, "X17502 | arch/no-boundary-violation"))

	// 1 header line + 113 rule lines = 114 lines total.
	lines := strings.split(strings.trim_right(c.stdout, "\n"), "\n", alloc)
	defer delete(lines, alloc)
	testing.expect_value(t, len(lines), 114)
}

@(test)
test_lint_e2e_workspace_flags_fixes_and_overrides :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp_root, tmp_err := os.make_directory_temp("", "mimir-cli-lint-e2e-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	// 1. Missing [lint] section fails fast with exit 2.
	no_lint_dir, _ := os.join_path({tmp_root, "no_lint"}, alloc)
	defer delete(no_lint_dir, alloc)
	_write_file(
		t,
		no_lint_dir,
		{"mimir.toml"},
		"[workspace]\ninclude = [\"src/**\"]\nignore = []\nrespect_gitignore = false\nthreads = 0\n",
		alloc,
	)
	{
		c := _run_capture({"lint"}, no_lint_dir, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, strings.contains(c.stderr, "[lint]"))
	}

	// 2. Unknown `--only` part fails fast with exit 2.
	proj, _ := os.join_path({tmp_root, "proj"}, alloc)
	defer delete(proj, alloc)
	_write_file(
		t,
		proj,
		{"mimir.toml"},
		_TEST_LINT_CONFIG +
			"\n[[overrides]]\nfiles = [\"src/relaxed.ts\"]\n[overrides.lint]\ntypos = false\n[overrides.lint.rules]\n\"no-explicit-any\" = \"off\"\n",
		alloc,
	)
	_write_file(
		t,
		proj,
		{"package.json"},
		`{"name":"demo","main":"src/index.ts","dependencies":{"unused-pkg":"^1.0.0"}}` + "\n",
		alloc,
	)
	_write_file(
		t,
		proj,
		{"src", "index.ts"},
		"import { helper } from \"./relaxed\";\nasync function job(): Promise<void> {}\n// recieve items\nexport function run() {\n  job();\n  debugger;\n  return helper(1);\n}\n",
		alloc,
	)
	_write_file(
		t,
		proj,
		{"src", "relaxed.ts"},
		"// recieve suppressed by override\nexport function helper(x: any) { return x; }\nexport const deadExport = 42;\n",
		alloc,
	)
	_write_file(
		t,
		proj,
		{"src", "App.svelte"},
		"<script lang=\"ts\">\n  let count = $state(0);\n</script>\n{@debug count}\n<p>{count}</p>\n",
		alloc,
	)
	_write_file(
		t,
		proj,
		{"src", "Page.astro"},
		"---\nconst u = Astro.url;\n---\n<img src=\"/hero.png\" />\n",
		alloc,
	)
	_write_file(
		t,
		proj,
		{"src", "styles.css"},
		".empty {}\n",
		alloc,
	)
	_write_file(
		t,
		proj,
		{"src", "secrets.json"},
		`{"api_key": "q9X7mK2pL8vR4wN6bT3yJ5cH1zF0dG"}` + "\n",
		alloc,
	)

	{
		c := _run_capture({"lint", "--only", "bogus"}, proj, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, strings.contains(c.stderr, "unknown '--only' part"))
	}

	// 3. Full run detects rules, type-aware (X15001), typos (X16001), web/svelte/astro/css, secret (X11003),
	//    and unused/Knip (X17002/X17004), while respecting [[overrides]] on src/relaxed.ts!
	{
		c := _run_capture({"lint", "--threads", "2"}, proj, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Diag_Error)
		testing.expect(t, strings.contains(c.stdout, "X15001"), "must report ts/no-floating-promises")
		testing.expect(t, strings.contains(c.stdout, "X16001"), "must report typos/no-misspelling")
		testing.expect(t, strings.contains(c.stdout, "X12002"), "must report no-debugger")
		testing.expect(t, strings.contains(c.stdout, "X14403"), "must report svelte/no-debug-tag")
		testing.expect(t, strings.contains(c.stdout, "X14001"), "must report html/require-img-alt in Astro")
		testing.expect(t, strings.contains(c.stdout, "X14202"), "must report css/no-empty-block")
		testing.expect(t, strings.contains(c.stdout, "X11003"), "must report security/no-hardcoded-secret in JSON")
		testing.expect(t, strings.contains(c.stdout, "X17004"), "must report unused/dependencies on package.json")
		// Override on src/relaxed.ts disabled `no-explicit-any` (X12006) and `typos`!
		testing.expect(t, !strings.contains(c.stdout, "X12006"), "override must disable no-explicit-any in src/relaxed.ts")
	}

	// 4. `--no-type-aware`, `--no-typos`, `--no-unused`, and `--only` filter cleanly.
	{
		c := _run_capture({"lint", "--no-type-aware", "--no-typos", "--no-unused"}, proj, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Diag_Error)
		testing.expect(t, !strings.contains(c.stdout, "X15001"), "--no-type-aware must skip X15001")
		testing.expect(t, !strings.contains(c.stdout, "X16001"), "--no-typos must skip X16001")
		testing.expect(t, !strings.contains(c.stdout, "X17004"), "--no-unused must skip X17004")
		testing.expect(t, strings.contains(c.stdout, "X12002"), "rules still run")
	}
	{
		c := _run_capture({"lint", "--only", "typos", "--json"}, proj, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c.stdout, `"c":"X16001"`))
		testing.expect(t, !strings.contains(c.stdout, `"c":"X15001"`))
		testing.expect(t, !strings.contains(c.stdout, `"c":"X12002"`))
	}

	// 5. `--fix` removes `.Safe` fixes (`debugger;`, `{@debug count}`, `.empty {}`) in place.
	{
		c := _run_capture({"lint", "--fix", "--no-type-aware", "--no-typos", "--no-unused"}, proj, alloc)
		defer _capture_destroy(&c)
		testing.expect(t, !strings.contains(c.stdout, "X12002"), "debugger should be fixed")
		testing.expect(t, !strings.contains(c.stdout, "X14403"), "{@debug} should be fixed")
		testing.expect(t, !strings.contains(c.stdout, "X14202"), "empty CSS block should be fixed")

		idx_p, _ := os.join_path({proj, "src", "index.ts"}, alloc)
		defer delete(idx_p, alloc)
		idx_raw, _ := os.read_entire_file(idx_p, alloc)
		defer delete(idx_raw, alloc)
		testing.expect(t, !strings.contains(string(idx_raw), "debugger"))
	}
}

@(test)
test_lint_and_validate_unknown_rule_and_plugins :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp_root, tmp_err := os.make_directory_temp("", "mimir-cli-lint-plug-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	// 1. Unknown rule name in [lint.rules] -> exit 2 with Levenshtein suggestion in BOTH `lint` and `validate`.
	bad_rule_dir, _ := os.join_path({tmp_root, "bad_rule"}, alloc)
	defer delete(bad_rule_dir, alloc)
	_write_file(
		t,
		bad_rule_dir,
		{"mimir.toml"},
		_TEST_LINT_CONFIG + "\n[lint.rules]\n\"no-explicid-any\" = \"off\"\n",
		alloc,
	)
	{
		c_lint := _run_capture({"lint"}, bad_rule_dir, alloc)
		defer _capture_destroy(&c_lint)
		testing.expect_value(t, c_lint.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, strings.contains(c_lint.stdout, "lint/unknown-rule"))
		testing.expect(t, strings.contains(c_lint.stdout, "no-explicit-any"))

		c_val := _run_capture({"validate"}, bad_rule_dir, alloc)
		defer _capture_destroy(&c_val)
		testing.expect_value(t, c_val.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, strings.contains(c_val.stdout, "lint/unknown-rule"))
		testing.expect(t, strings.contains(c_val.stdout, "no-explicit-any"))
	}

	// 2. Unregistered `.mimir/plugins/rogue.odin` -> exit 2 with X17101 in BOTH `lint` and `validate`.
	rogue_dir, _ := os.join_path({tmp_root, "rogue_plugin"}, alloc)
	defer delete(rogue_dir, alloc)
	_write_file(t, rogue_dir, {"mimir.toml"}, _TEST_LINT_CONFIG, alloc)
	_write_file(t, rogue_dir, {".mimir", "plugins", "rogue.odin"}, "package rogue\n", alloc)
	_write_file(t, rogue_dir, {"src", "ok.ts"}, "export const x = 1;\n", alloc)
	{
		c_lint := _run_capture({"lint"}, rogue_dir, alloc)
		defer _capture_destroy(&c_lint)
		testing.expect_value(t, c_lint.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, strings.contains(c_lint.stderr, "X17101"))
		testing.expect(t, strings.contains(c_lint.stderr, "rogue.odin"))

		c_val := _run_capture({"validate"}, rogue_dir, alloc)
		defer _capture_destroy(&c_val)
		testing.expect_value(t, c_val.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, strings.contains(c_val.stderr, "X17101"))
		testing.expect(t, strings.contains(c_val.stderr, "rogue.odin"))
	}

	// 3. Registered real `.mimir/plugins/custom.odin` -> compiles, loads, runs, emits X18001 with exit 1!
	plug_dir, _ := os.join_path({tmp_root, "real_plugin"}, alloc)
	defer delete(plug_dir, alloc)
	_write_file(
		t,
		plug_dir,
		{"mimir.toml"},
		"[workspace]\ninclude = [\"src/**\"]\nignore = []\nrespect_gitignore = false\nthreads = 0\n\n" +
			"[lint]\ntype_aware = false\ntypos = false\nunused = false\nentry_points = []\nignore_words = []\n" +
			"plugins = [\".mimir/plugins/custom.odin\"]\nwarnings_as_errors = false\n",
		alloc,
	)
	_write_file(t, plug_dir, {".mimir", "plugins", "custom.odin"}, _TEST_CUSTOM_PLUGIN_SRC, alloc)
	_write_file(t, plug_dir, {"src", "app.ts"}, "export const msg = \"FORBIDDEN\";\n", alloc)

	{
		c_val := _run_capture({"validate"}, plug_dir, alloc)
		defer _capture_destroy(&c_val)
		testing.expect_value(t, c_val.code, Exit_Code.Ok)

		c_lint := _run_capture({"lint"}, plug_dir, alloc)
		defer _capture_destroy(&c_lint)
		testing.expect_value(t, c_lint.code, Exit_Code.Diag_Error)
		testing.expect(t, strings.contains(c_lint.stdout, "X18001"), "must emit X18001 from native plugin")
		testing.expect(t, strings.contains(c_lint.stdout, "plugin/no-forbidden-marker"))
		testing.expect(t, strings.contains(c_lint.stdout, "FORBIDDEN marker is disallowed"))
	}
}

@(test)
test_redteam_lint_cli_edge_cases_and_json_determinism :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp_root, tmp_err := os.make_directory_temp("", "mimir-cli-lint-rt-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	proj, _ := os.join_path({tmp_root, "proj"}, alloc)
	defer delete(proj, alloc)

	_write_file(t, proj, {"mimir.toml"}, _TEST_LINT_CONFIG, alloc)
	_write_file(
		t,
		proj,
		{"package.json"},
		`{"name":"rt-cli","main":"src/index.ts","dependencies":{"unused-dep":"^1.0.0"}}` + "\n",
		alloc,
	)
	_write_file(
		t,
		proj,
		{"src", "index.ts"},
		"import { usedVal } from \"./used\";\nimport { ok } from \"./sub/clean\";\nexport const out = usedVal + ok;\n",
		alloc,
	)
	_write_file(
		t,
		proj,
		{"src", "used.ts"},
		"export const usedVal = 1;\nexport const unusedVal = 2;\n",
		alloc,
	)
	_write_file(
		t,
		proj,
		{"src", "sub", "clean.ts"},
		"export const ok = 42;\n",
		alloc,
	)
	_write_file(
		t,
		proj,
		{"src", "orphan.ts"},
		"export const orphanVal = 99;\n",
		alloc,
	)
	// File with quotes & backslashes in unknown-suppression token to stress strict RFC 8259 JSON escaping!
	_write_file(
		t,
		proj,
		{"src", "sub", "special_json.ts"},
		"// mimir-lint-disable-next-line bad\"rule\\name\nexport const s = 1;\n",
		alloc,
	)

	// 1. Nonexistent explicit path argument MUST exit 2 (`Usage_Or_Config`).
	{
		c := _run_capture({"lint", "src/does-not-exist.ts"}, proj, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, strings.contains(c.stderr, "path not found"))
	}

	// 2. Invalid `--only` values fail with exit 2; duplicate `--only rules,rules` succeeds cleanly.
	for bad_only in ([?]string{"bogus", "rules,", ",rules"}) {
		c := _run_capture({"lint", "--only", bad_only}, proj, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
	}
	{
		c := _run_capture({"lint", "--only", "rules,rules", "src/sub/clean.ts"}, proj, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
	}

	// 3. Explicit single-file arg (`mimir lint src/sub/clean.ts`):
	//    Must run whole-workspace unused graph (so `clean.ts` is NOT falsely marked unused!)
	//    AND must NOT emit unrelated errors for `src/orphan.ts`, `src/used.ts`, or `package.json`!
	{
		c := _run_capture({"lint", "src/sub/clean.ts"}, proj, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, !strings.contains(c.stdout, "orphan.ts"))
		testing.expect(t, !strings.contains(c.stdout, "unused-dep"))
	}

	// 4. Explicit file arg `src/used.ts`: emits `unusedVal` (X17002) ONLY, zero noise from `orphan.ts` / `package.json`!
	{
		c := _run_capture({"lint", "src/used.ts"}, proj, alloc)
		defer _capture_destroy(&c)
		testing.expect(t, strings.contains(c.stdout, "X17002"))
		testing.expect(t, strings.contains(c.stdout, "unusedVal"))
		testing.expect(t, !strings.contains(c.stdout, "orphan.ts"))
		testing.expect(t, !strings.contains(c.stdout, "unused-dep"))
	}

	// 5. Explicit directory arg `src/sub` + `--json`: every line MUST parse strictly as valid RFC 8259 JSON!
	{
		c := _run_capture({"lint", "--json", "src/sub"}, proj, alloc)
		defer _capture_destroy(&c)
		testing.expect(t, len(c.stdout) > 0)
		testing.expect(t, strings.contains(c.stdout, "X12998"))
		testing.expect(t, !strings.contains(c.stdout, "orphan.ts"))

		j_arena: arena.Arena
		testing.expect_value(t, arena.init(&j_arena, {mode = .Growing_VM, reserve_size = 256 * mem.Kilobyte}), nil)
		defer arena.destroy(&j_arena)

		lines := strings.split(strings.trim_right(c.stdout, "\n"), "\n", alloc)
		defer delete(lines, alloc)
		testing.expect(t, len(lines) >= 1)
		for line in lines {
			arena.reset(&j_arena)
			sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "out.jsonl", line, {})
			testing.expect_value(t, sf_err, nil)
			jres := json.parse(&j_arena, &sf, nil, json.JSON_OPTIONS_STRICT)
			testing.expect(t, jres.doc != nil && jres.doc.has_root, "every --json line must be valid RFC 8259 JSON")
		}
	}

	// 6. `--threads 0` vs `--threads 1` vs `--threads 4` MUST be byte-for-byte identical (compact AND JSONL)!
	{
		t0 := _run_capture({"lint", "--threads", "0"}, proj, alloc)
		defer _capture_destroy(&t0)
		t1 := _run_capture({"lint", "--threads", "1"}, proj, alloc)
		defer _capture_destroy(&t1)
		t4 := _run_capture({"lint", "--threads", "4"}, proj, alloc)
		defer _capture_destroy(&t4)
		testing.expect_value(t, t0.code, t1.code)
		testing.expect_value(t, t4.code, t1.code)
		testing.expect_value(t, t0.stdout, t1.stdout)
		testing.expect_value(t, t4.stdout, t1.stdout)
		testing.expect_value(t, t0.stderr, t1.stderr)
		testing.expect_value(t, t4.stderr, t1.stderr)

		j1 := _run_capture({"lint", "--json", "--threads", "1"}, proj, alloc)
		defer _capture_destroy(&j1)
		j4 := _run_capture({"lint", "--json", "--threads", "4"}, proj, alloc)
		defer _capture_destroy(&j4)
		testing.expect_value(t, j4.code, j1.code)
		testing.expect_value(t, j4.stdout, j1.stdout)
		testing.expect_value(t, j4.stderr, j1.stderr)
	}
}

@(test)
test_cli_init_fmt_sorting_and_order_diff_sync :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp_root, tmp_err := os.make_directory_temp("", "mimir-cli-fmt-order-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	proj, _ := os.join_path({tmp_root, "app"}, alloc)
	defer delete(proj, alloc)
	testing.expect_value(t, os.make_directory_all(proj), nil)

	// 1. `mimir init --template` creates mimir.toml, .mimir/{plugins,fmt,lint}/, and SHA-256 stamped order TOMLs.
	tpl_path, _ := os.get_absolute_path("templates/mimir.toml", alloc)
	defer delete(tpl_path, alloc)
	{
		c := _run_capture({"init", "--template", tpl_path}, proj, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)

		for rel in ([?]string{
			"mimir.toml",
			".mimir/fmt/css-order.toml",
			".mimir/fmt/import-order.toml",
		}) {
			p, _ := os.join_path({proj, rel}, alloc)
			defer delete(p, alloc)
			testing.expect(t, os.is_file(p), rel)
		}
		for dir_rel in ([?]string{".mimir/plugins", ".mimir/fmt", ".mimir/lint"}) {
			p, _ := os.join_path({proj, dir_rel}, alloc)
			defer delete(p, alloc)
			testing.expect(t, os.is_directory(p), dir_rel)
		}
	}

	// 2. `mimir fmt` sorts both CSS (outside-in) and TS imports (grouped + specifiers) idempotently.
	_write_file(t, proj, {"src", "app.css"}, ".card {\n  color: red;\n  display: flex;\n  position: relative;\n}\n", alloc)
	_write_file(t, proj, {"src", "main.ts"}, "import { b, a } from \"./local\";\nimport fs from \"node:fs\";\nexport const x = [fs, a, b];\n", alloc)
	css_path, _ := os.join_path({proj, "src", "app.css"}, alloc)
	defer delete(css_path, alloc)
	ts_path, _ := os.join_path({proj, "src", "main.ts"}, alloc)
	defer delete(ts_path, alloc)

	{
		c := _run_capture({"fmt"}, proj, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)

		css_bytes, c_err := os.read_entire_file(css_path, alloc)
		testing.expect_value(t, c_err, nil)
		defer delete(css_bytes, alloc)
		css_out := string(css_bytes)
		pos_idx := strings.index(css_out, "position:")
		disp_idx := strings.index(css_out, "display:")
		col_idx := strings.index(css_out, "color:")
		testing.expect(t, pos_idx >= 0 && disp_idx > pos_idx && col_idx > disp_idx, "CSS properties must be sorted logically")

		ts_bytes, t_err := os.read_entire_file(ts_path, alloc)
		testing.expect_value(t, t_err, nil)
		defer delete(ts_bytes, alloc)
		ts_out := string(ts_bytes)
		node_idx := strings.index(ts_out, "node:fs")
		local_idx := strings.index(ts_out, "./local")
		testing.expect(t, node_idx >= 0 && local_idx > node_idx, "node:* imports must precede sibling imports")
		testing.expect(t, strings.contains(ts_out, "{ a, b }"), "named import specifiers must be sorted")
	}

	// 3. `mimir fmt order sync` protects customized files, `lint` emits notice[X9201], and `--merge` merges cleanly.
	order_path, _ := os.join_path({proj, ".mimir", "fmt", "css-order.toml"}, alloc)
	defer delete(order_path, alloc)
	custom_order := "# user custom order\nunspecified = \"bottom\"\n\n[[group]]\nname = \"my-pos\"\nproperties = [\n  \"position\",\n  \"z-index\",\n]\n"
	testing.expect_value(t, os.write_entire_file(order_path, custom_order), nil)

	// `mimir lint` emits non-fatal notice[X9201] to stderr when css_order is outdated.
	{
		c := _run_capture({"lint", "--only", "rules", "src/app.css"}, proj, alloc)
		defer _capture_destroy(&c)
		testing.expect(t, strings.contains(c.stderr, "notice[X9201]"))
	}

	// Default sync refuses overwrite on customized file (exit 2).
	{
		c := _run_capture({"fmt", "order", "sync"}, proj, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
	}

	// `fmt order diff` reports missing properties cleanly (exit 0).
	{
		c := _run_capture({"fmt", "order", "diff"}, proj, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c.stdout, "missing"))
	}

	// `fmt order sync --merge` merges missing properties while preserving `# user custom order`!
	{
		c := _run_capture({"fmt", "order", "sync", "--merge", "--yes"}, proj, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)

		merged_bytes, m_err := os.read_entire_file(order_path, alloc)
		testing.expect_value(t, m_err, nil)
		defer delete(merged_bytes, alloc)
		testing.expect(t, strings.contains(string(merged_bytes), "# user custom order"))
		testing.expect(t, strings.contains(string(merged_bytes), "\"my-pos\""))
	}

	// After merge, `fmt order diff` reports 0 missing!
	{
		c := _run_capture({"fmt", "order", "diff"}, proj, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c.stdout, "missing=0"))
		testing.expect(t, strings.contains(c.stdout, "ok: all standard CSS properties are present"))
	}
}

@(test)
test_cli_check_solution_tsconfig_references :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp_root, tmp_err := os.make_directory_temp("", "mimir-cli-sol-ts-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	proj, _ := os.join_path({tmp_root, "vite-app"}, alloc)
	defer delete(proj, alloc)

	_write_file(t, proj, {"mimir.toml"}, `[workspace]
include = ["src/**"]
ignore = [".git/**"]
respect_gitignore = true
threads = 1

[check]
tsconfig = "tsconfig.json"
svelte = false
astro = false
jsx = false
skip_lib_check = true
warnings_as_errors = false
`, alloc)
	_write_file(t, proj, {"tsconfig.json"}, `{
  "files": [],
  "references": [
    { "path": "./tsconfig.app.json" },
    { "path": "./tsconfig.node.json" }
  ]
}
`, alloc)
	_write_file(t, proj, {"tsconfig.app.json"}, `{
  "compilerOptions": { "strict": true, "noEmit": true },
  "include": ["src/**/*.ts"]
}
`, alloc)
	_write_file(t, proj, {"tsconfig.node.json"}, `{
  "compilerOptions": { "strict": true, "noEmit": true },
  "include": ["vite.config.ts"]
}
`, alloc)
	_write_file(t, proj, {"src", "app.ts"}, "export const ok: number = 42;\n", alloc)
	_write_file(t, proj, {"vite.config.ts"}, "export const port: number = \"bad\";\n", alloc)

	c := _run_capture({"check"}, proj, alloc)
	defer _capture_destroy(&c)
	testing.expect_value(t, c.code, Exit_Code.Diag_Error)
	testing.expect(t, strings.contains(c.stdout, "vite.config.ts:1:"))
	testing.expect(t, strings.contains(c.stdout, "T3131"))
}

@(test)
test_write_json_string_invalid_utf8_escaping :: proc(t: ^testing.T) {
	alloc := context.allocator

	Case :: struct {
		input:    string,
		expected: string,
	}

	invalid_ff_bytes := [?]u8{'a', '/', 0xFF, '/', 'b', 0xFE, '.', 't', 's'}
	trunc_2_bytes := [?]u8{'p', 0xC3}
	trunc_3_bytes := [?]u8{'p', 0xE2, 0x82, 'x'}
	trunc_4_bytes := [?]u8{0xF0, 0x9F, 0x9A}
	overlong_bytes := [?]u8{0xC0, 0xAF}
	over_max_bytes := [?]u8{0xF4, 0x90, 0x80, 0x80}
	adj_ctrl_bytes := [?]u8{'"', 0xFF, '\n', 0xC0, '"'}
	surrogate_bytes := [?]u8{0xED, 0xA0, 0x80}
	valid_fffd_bytes := [?]u8{0xEF, 0xBF, 0xBD}
	valid_fffd_quoted := [?]u8{'"', 0xEF, 0xBF, 0xBD, '"'}

	cases := []Case{
		{"", `""`},
		{"src/app.ts", `"src/app.ts"`},
		{"a\"b\\c\nd\re\tf\bg\fh\x00\x1f", `"a\"b\\c\nd\re\tf\bg\fh\u0000\u001f"`},
		{"café/日本語/🚀", `"café/日本語/🚀"`},
		{string(valid_fffd_bytes[:]), string(valid_fffd_quoted[:])},
		{string(invalid_ff_bytes[:]), `"a/\uFFFD/b\uFFFD.ts"`},
		{string(trunc_2_bytes[:]), `"p\uFFFD"`},
		{string(trunc_3_bytes[:]), `"p\uFFFD\uFFFDx"`},
		{string(trunc_4_bytes[:]), `"\uFFFD\uFFFD\uFFFD"`},
		{string(overlong_bytes[:]), `"\uFFFD\uFFFD"`},
		{string(over_max_bytes[:]), `"\uFFFD\uFFFD\uFFFD\uFFFD"`},
		{string(adj_ctrl_bytes[:]), `"\"\uFFFD\n\uFFFD\""`},
		{string(surrogate_bytes[:]), `"\uFFFD\uFFFD\uFFFD"`},
	}

	j_arena: arena.Arena
	testing.expect_value(t, arena.init(&j_arena, {mode = .Growing_VM, reserve_size = 64 * mem.Kilobyte}), nil)
	defer arena.destroy(&j_arena)

	for tc in cases {
		sb: strings.Builder
		strings.builder_init(&sb, alloc)
		defer strings.builder_destroy(&sb)

		err := _write_json_string(strings.to_writer(&sb), tc.input)
		testing.expect_value(t, err, nil)
		got := strings.to_string(sb)
		testing.expect_value(t, got, tc.expected)
		testing.expect(t, utf8.valid_string(got), "JSON string output must always be valid UTF-8")

		arena.reset(&j_arena)
		sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "test.json", got, {})
		testing.expect_value(t, sf_err, nil)
		jres := json.parse(&j_arena, &sf, nil, json.JSON_OPTIONS_STRICT)
		testing.expect(t, jres.doc != nil && jres.doc.has_root, "every escaped string must parse strictly as RFC 8259 JSON")
	}
}

@(test)
test_cli_config_exit_code_contract_all_commands :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp_root, tmp_err := os.make_directory_temp("", "mimir-cli-exit-contract-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	// 1. Invalid `mimir.toml` -> ALL 4 commands (`validate`, `check`, `fmt`, `lint`) MUST return Exit_Code.Diag_Error (1).
	invalid_dir, _ := os.join_path({tmp_root, "invalid"}, alloc)
	defer delete(invalid_dir, alloc)
	_write_file(t, invalid_dir, {"mimir.toml"}, `[workspace]
include = ["src/**"]
ignore = []
respect_gitignore = true
threads = 999
`, alloc)

	for cmd in ([?]string{"validate", "check", "fmt", "lint", "map"}) {
		c_txt := _run_capture({cmd}, invalid_dir, alloc)
		defer _capture_destroy(&c_txt)
		testing.expectf(t, c_txt.code == .Diag_Error, "%s on invalid mimir.toml must exit 1 (Diag_Error), got %v", cmd, c_txt.code)
		testing.expectf(t, strings.contains(c_txt.stdout, "X9109"), "%s must emit X9109 diagnostic on stdout", cmd)

		c_json := _run_capture({cmd, "--json"}, invalid_dir, alloc)
		defer _capture_destroy(&c_json)
		testing.expectf(t, c_json.code == .Diag_Error, "%s --json on invalid mimir.toml must exit 1 (Diag_Error), got %v", cmd, c_json.code)
		testing.expectf(t, strings.contains(c_json.stdout, `"c":"X9109"`), "%s --json must emit X9109 JSONL", cmd)
	}

	// 2. Missing `mimir.toml` (bounded by `.git`) -> ALL 5 commands MUST return Exit_Code.Usage_Or_Config (2).
	missing_dir, _ := os.join_path({tmp_root, "missing"}, alloc)
	defer delete(missing_dir, alloc)
	_write_file(t, missing_dir, {".git"}, "gitdir: /tmp/none\n", alloc)

	for cmd in ([?]string{"validate", "check", "fmt", "lint", "map"}) {
		c := _run_capture({cmd}, missing_dir, alloc)
		defer _capture_destroy(&c)
		testing.expectf(t, c.code == .Usage_Or_Config, "%s on missing mimir.toml must exit 2 (Usage_Or_Config), got %v", cmd, c.code)
		testing.expectf(t, strings.contains(c.stderr, "mimir.toml not found"), "%s must report missing mimir.toml on stderr", cmd)
	}
}

@(test)
test_cli_subdirectory_walk_gitignore_ignore_and_overrides :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp_root, tmp_err := os.make_directory_temp("", "mimir-cli-subdir-walk-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	proj, _ := os.join_path({tmp_root, "proj"}, alloc)
	defer delete(proj, alloc)

	_write_file(t, proj, {"mimir.toml"}, `[workspace]
include = ["src/**"]
ignore = [".git/**", "src/sub/gen/**"]
respect_gitignore = true
threads = 1

[check]
tsconfig = ""
svelte = true
astro = false
jsx = false
skip_lib_check = true
warnings_as_errors = false

[fmt]
line_width = 100
indent_style = "space"
indent_width = 2
quotes = "double"
semicolons = "always"
trailing_commas = "all"
html_whitespace = "css"
css_order = ""
import_order = ""

[lint]
type_aware = false
typos = false
unused = false
entry_points = []
ignore_words = []
plugins = []
warnings_as_errors = false

[[overrides]]
files = ["src/sub/legacy/**"]
[overrides.fmt]
semicolons = "as_needed"
[overrides.lint.rules]
"no-explicit-any" = "off"
[overrides.check]
warnings_as_errors = true
`, alloc)

	// Confirm test mimir.toml itself is strictly valid.
	{
		c_val := _run_capture({"validate"}, proj, alloc)
		defer _capture_destroy(&c_val)
		testing.expectf(t, c_val.code == .Ok, "test mimir.toml invalid: stdout=%s stderr=%s", c_val.stdout, c_val.stderr)
	}

	// Root `.gitignore` + intermediate `src/.gitignore`.
	_write_file(t, proj, {".gitignore"}, "*.ignored.ts\nsrc/sub/gi_dir/\n", alloc)
	_write_file(t, proj, {"src", ".gitignore"}, "sub/mid_ignored.ts\n", alloc)

	// Clean file in `src/sub/`.
	_write_file(t, proj, {"src", "sub", "good.ts"}, "export const good: number = 1;\n", alloc)

	// Legacy file governed by `[[overrides]]` (`semicolons = "as_needed"`, `no-explicit-any = "off"`).
	_write_file(t, proj, {"src", "sub", "legacy", "old.ts"}, "export const legacy = (x: any): unknown => x\n", alloc)

	// Files that MUST be ignored (contain unformatted syntax, lint errors, AND type errors!).
	broken := "export const   bad : number = \"wrong\";\ndebugger;\n"
	_write_file(t, proj, {"src", "sub", "bad.ignored.ts"}, broken, alloc)
	_write_file(t, proj, {"src", "sub", "gi_dir", "bad.ts"}, broken, alloc)
	_write_file(t, proj, {"src", "sub", "mid_ignored.ts"}, broken, alloc)
	_write_file(t, proj, {"src", "sub", "gen", "auto.ts"}, broken, alloc)

	src_cwd, _ := os.join_path({proj, "src"}, alloc)
	defer delete(src_cwd, alloc)
	sub_cwd, _ := os.join_path({proj, "src", "sub"}, alloc)
	defer delete(sub_cwd, alloc)

	// 1. `fmt --check` MUST pass identically on root, `src`, `src/`, `src/sub`, `cwd=src` with `sub`, and `cwd=src/sub` with `.`.
	//    (Proves root `.gitignore`, `src/.gitignore`, root-anchored `ignore = ["src/sub/gen/**"]`,
	//    AND `[[overrides]]` `files = ["src/sub/legacy/**"]` `semicolons = "as_needed"` all work identically!)
	{
		c_root := _run_capture({"fmt", "--check"}, proj, alloc)
		defer _capture_destroy(&c_root)
		testing.expect_value(t, c_root.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c_root.stdout, "ok: checked 2 files"))

		c_src := _run_capture({"fmt", "--check", "src"}, proj, alloc)
		defer _capture_destroy(&c_src)
		testing.expect_value(t, c_src.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c_src.stdout, "ok: checked 2 files"))

		c_src_slash := _run_capture({"fmt", "--check", "src/"}, proj, alloc)
		defer _capture_destroy(&c_src_slash)
		testing.expect_value(t, c_src_slash.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c_src_slash.stdout, "ok: checked 2 files"))

		c_sub := _run_capture({"fmt", "--check", "src/sub"}, proj, alloc)
		defer _capture_destroy(&c_sub)
		testing.expect_value(t, c_sub.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c_sub.stdout, "ok: checked 2 files"))

		c_nested := _run_capture({"fmt", "--check", "sub"}, src_cwd, alloc)
		defer _capture_destroy(&c_nested)
		testing.expect_value(t, c_nested.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c_nested.stdout, "ok: checked 2 files"))

		c_dot := _run_capture({"fmt", "--check", "."}, sub_cwd, alloc)
		defer _capture_destroy(&c_dot)
		testing.expect_value(t, c_dot.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c_dot.stdout, "ok: checked 2 files"))
	}

	// 2. `lint --only rules` MUST pass identically on root, `src`, `src/`, `src/sub`, `cwd=src` with `sub`, and `cwd=src/sub` with `.`.
	//    (Ignored files with `debugger;` are skipped; `src/sub/legacy/old.ts` override disables `no-explicit-any`.)
	{
		c_root := _run_capture({"lint", "--only", "rules"}, proj, alloc)
		defer _capture_destroy(&c_root)
		testing.expect_value(t, c_root.code, Exit_Code.Ok)
		testing.expectf(t, strings.contains(c_root.stdout, "ok: linted 2 files"), "unexpected lint root stdout: %s", c_root.stdout)

		c_src := _run_capture({"lint", "--only", "rules", "src"}, proj, alloc)
		defer _capture_destroy(&c_src)
		testing.expect_value(t, c_src.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c_src.stdout, "ok: linted 2 files"))

		c_src_slash := _run_capture({"lint", "--only", "rules", "src/"}, proj, alloc)
		defer _capture_destroy(&c_src_slash)
		testing.expect_value(t, c_src_slash.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c_src_slash.stdout, "ok: linted 2 files"))

		c_sub := _run_capture({"lint", "--only", "rules", "src/sub"}, proj, alloc)
		defer _capture_destroy(&c_sub)
		testing.expect_value(t, c_sub.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c_sub.stdout, "ok: linted 2 files"))

		c_nested := _run_capture({"lint", "--only", "rules", "sub"}, src_cwd, alloc)
		defer _capture_destroy(&c_nested)
		testing.expect_value(t, c_nested.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c_nested.stdout, "ok: linted 2 files"))

		c_dot := _run_capture({"lint", "--only", "rules", "."}, sub_cwd, alloc)
		defer _capture_destroy(&c_dot)
		testing.expect_value(t, c_dot.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c_dot.stdout, "ok: linted 2 files"))
	}

	// 3. `check` MUST pass identically on root, `src`, `src/`, `src/sub`, `cwd=src` with `sub`, and `cwd=src/sub` with `.`.
	{
		c_root := _run_capture({"check"}, proj, alloc)
		defer _capture_destroy(&c_root)
		testing.expect_value(t, c_root.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c_root.stdout, "ok: checked 2 files"))

		c_src := _run_capture({"check", "src"}, proj, alloc)
		defer _capture_destroy(&c_src)
		testing.expect_value(t, c_src.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c_src.stdout, "ok: checked 2 files"))

		c_src_slash := _run_capture({"check", "src/"}, proj, alloc)
		defer _capture_destroy(&c_src_slash)
		testing.expect_value(t, c_src_slash.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c_src_slash.stdout, "ok: checked 2 files"))

		c_sub := _run_capture({"check", "src/sub"}, proj, alloc)
		defer _capture_destroy(&c_sub)
		testing.expect_value(t, c_sub.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c_sub.stdout, "ok: checked 2 files"))

		c_nested := _run_capture({"check", "sub"}, src_cwd, alloc)
		defer _capture_destroy(&c_nested)
		testing.expect_value(t, c_nested.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c_nested.stdout, "ok: checked 2 files"))

		c_dot := _run_capture({"check", "."}, sub_cwd, alloc)
		defer _capture_destroy(&c_dot)
		testing.expect_value(t, c_dot.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c_dot.stdout, "ok: checked 2 files"))
	}

	// 4. Directly targeting an ignored directory (`src/sub/gen`) prunes to 0 files across `fmt`, `lint`, and `check`.
	{
		c_fmt := _run_capture({"fmt", "--check", "src/sub/gen"}, proj, alloc)
		defer _capture_destroy(&c_fmt)
		testing.expect_value(t, c_fmt.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c_fmt.stdout, "ok: checked 0 files"))

		c_lint := _run_capture({"lint", "--only", "rules", "src/sub/gen"}, proj, alloc)
		defer _capture_destroy(&c_lint)
		testing.expect_value(t, c_lint.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c_lint.stdout, "ok: linted 0 files"))

		c_chk := _run_capture({"check", "src/sub/gen"}, proj, alloc)
		defer _capture_destroy(&c_chk)
		testing.expect_value(t, c_chk.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c_chk.stdout, "ok: checked 0 files"))
	}

	// 5. External target directory outside `project_root` (with explicit `--config`) walks cleanly without false ancestor matching.
	ext_dir, _ := os.join_path({tmp_root, "external_pkg"}, alloc)
	defer delete(ext_dir, alloc)
	_write_file(t, ext_dir, {"ext.ts"}, "export const ext: number = 42;\n", alloc)
	cfg_abs, _ := os.join_path({proj, "mimir.toml"}, alloc)
	defer delete(cfg_abs, alloc)
	{
		c_fmt := _run_capture({"fmt", "--check", "--config", cfg_abs, ext_dir}, proj, alloc)
		defer _capture_destroy(&c_fmt)
		testing.expect_value(t, c_fmt.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c_fmt.stdout, "ok: checked 1 files"))

		c_lint := _run_capture({"lint", "--only", "rules", "--config", cfg_abs, ext_dir}, proj, alloc)
		defer _capture_destroy(&c_lint)
		testing.expect_value(t, c_lint.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c_lint.stdout, "ok: linted 1 files"))

		c_chk := _run_capture({"check", "--config", cfg_abs, ext_dir}, proj, alloc)
		defer _capture_destroy(&c_chk)
		testing.expect_value(t, c_chk.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c_chk.stdout, "ok: checked 1 files"))
	}

	// 6. Add a Svelte file with unused-CSS warning inside `src/sub/legacy/` to verify `[overrides.check] warnings_as_errors = true`
	//    triggers identically on root, `src`, AND `src/sub`.
	_write_file(t, proj, {"src", "sub", "legacy", "Warn.svelte"}, "<p>hi</p>\n<style>.never-used { color: red; }</style>\n", alloc)
	{
		c_root := _run_capture({"check"}, proj, alloc)
		defer _capture_destroy(&c_root)
		testing.expect_value(t, c_root.code, Exit_Code.Diag_Error)
		testing.expect(t, strings.contains(c_root.stdout, "src/sub/legacy/Warn.svelte"))
		testing.expect(t, strings.contains(c_root.stdout, "E[H5250]"))

		c_sub := _run_capture({"check", "src/sub"}, proj, alloc)
		defer _capture_destroy(&c_sub)
		testing.expect_value(t, c_sub.code, Exit_Code.Diag_Error)
		testing.expect(t, strings.contains(c_sub.stdout, "src/sub/legacy/Warn.svelte"))
		testing.expect(t, strings.contains(c_sub.stdout, "E[H5250]"))
		testing.expect_value(t, c_sub.stdout, c_root.stdout)
	}
}

@(private = "file")
_expect_strict_jsonl :: proc(t: ^testing.T, output: string, min_lines: int = 1) {
	j_arena: arena.Arena
	testing.expect_value(t, arena.init(&j_arena, {mode = .Growing_VM, reserve_size = 256 * mem.Kilobyte}), nil)
	defer arena.destroy(&j_arena)

	count := 0
	pos := 0
	for pos < len(output) {
		end := pos
		for end < len(output) && output[end] != '\n' {
			end += 1
		}
		line := strings.trim_space(output[pos:end])
		pos = end + 1
		if len(line) == 0 {
			continue
		}
		count += 1
		arena.reset(&j_arena)
		sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "map.jsonl", line, {})
		testing.expect_value(t, sf_err, nil)
		jres := json.parse(&j_arena, &sf, nil, json.JSON_OPTIONS_STRICT)
		testing.expectf(t, !jres.has_errors && jres.doc != nil && jres.doc.has_root, "invalid RFC 8259 JSONL line: %s", line)
	}
	testing.expectf(t, count >= min_lines, "expected >= %d JSONL lines, got %d", min_lines, count)
}

@(test)
test_cli_map_e2e_multihost_queries_jsonl_and_edge_cases :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp_root, tmp_err := os.make_directory_temp("", "mimir-cli-map-e2e-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	proj, _ := os.join_path({tmp_root, "webapp"}, alloc)
	defer delete(proj, alloc)

	// Workspace-only `mimir.toml` (NO `[map]` section -> must work out of the box!).
	_write_file(t, proj, {"mimir.toml"}, `[workspace]
include = ["src/**"]
ignore = [".git/**", "node_modules/**", "dist/**"]
respect_gitignore = true
threads = 1
`, alloc)

	// Realistic multi-host project: TS + barrel + type-only importer + ambiguous symbol + Svelte 5 + Astro + CSS + test file.
	_write_file(t, proj, {"src", "core", "math.ts"}, `/** Computes sum of two numbers. */
export function add(a: number, b: number): number {
	const localTmp = a + b;
	return localTmp;
}

export interface MathConfig {
	precision: number;
}

export function dup(): number {
	return 1;
}
`, alloc)

	_write_file(t, proj, {"src", "core", "index.ts"}, `export { add as sumNums } from "./math";
export * from "./math";
`, alloc)

	_write_file(t, proj, {"src", "core", "types_user.ts"}, `import type { MathConfig } from "./math";

export function describeConfig(cfg: MathConfig): number {
	return cfg.precision;
}
`, alloc)

	_write_file(t, proj, {"src", "extra", "other.ts"}, `export function dup(): number {
	return 2;
}
`, alloc)

	_write_file(t, proj, {"src", "components", "Counter.svelte"}, `<script module lang="ts">
	export function resetAll(): number {
		return 0;
	}
</script>
<script lang="ts">
	import { sumNums } from "../core";
	let { initial = 0 } = $props();
	export function computeTotal(x: number): number {
		return sumNums(initial, x);
	}
</script>
{#snippet badge(v: number)}
	<span>{v}</span>
{/snippet}
<button>{computeTotal(1)}</button>
<style>
	:root { --counter-bg: #fff; }
	button { background: var(--counter-bg); }
</style>
`, alloc)

	_write_file(t, proj, {"src", "pages", "index.astro"}, `---
import Counter from "../components/Counter.svelte";
export interface Props {
	title: string;
}
---
<main>
	<Counter />
</main>
`, alloc)

	_write_file(t, proj, {"src", "styles", "theme.css"}, `:root {
	--brand-accent: #2563eb;
}
.hero {
	color: var(--brand-accent);
}
@keyframes pulse {
	from { opacity: 0.5; }
	to { opacity: 1; }
}
`, alloc)

	_write_file(t, proj, {"src", "core", "math.test.ts"}, `import { sumNums } from "./index";

export function runMathTest(): number {
	return sumNums(2, 3);
}
`, alloc)

	db_path, _ := os.join_path({proj, ".mimir", "cache", "map", "index.v1.sqlite"}, alloc)
	defer delete(db_path, alloc)

	// 1. Per-subcommand help (`mimir help map`, `mimir map --help`, `mimir map <subcmd> --help`).
	{
		c_help := _run_capture({"help", "map"}, proj, alloc)
		defer _capture_destroy(&c_help)
		testing.expect_value(t, c_help.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c_help.stdout, "usage: mimir map"))
		testing.expect(t, strings.contains(c_help.stdout, "outline"))
		testing.expect(t, strings.contains(c_help.stdout, "rebuild"))

		c_mh := _run_capture({"map", "--help"}, proj, alloc)
		defer _capture_destroy(&c_mh)
		testing.expect_value(t, c_mh.code, Exit_Code.Ok)
		testing.expect_value(t, c_mh.stdout, c_help.stdout)

		for sub in ([?]string{"outline", "find", "refs", "callers", "impact", "sql", "status", "rebuild"}) {
			cs := _run_capture({"map", sub, "--help"}, proj, alloc)
			defer _capture_destroy(&cs)
			testing.expectf(t, cs.code == .Ok, "map %s --help must exit 0", sub)
			testing.expectf(t, strings.contains(cs.stdout, "usage: mimir map "), "map %s --help must print usage", sub)
			testing.expect_value(t, len(cs.stderr), 0)
		}
	}

	// 2. `mimir map status` before index is strictly non-mutating (`missing`, exit 0, no DB created).
	{
		c := _run_capture({"map", "status"}, proj, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c.stdout, "status: missing"))
		testing.expect(t, !os.exists(db_path), "map status must not create DB")
	}

	// 3. `mimir map --no-sync` with missing index -> exit 1 and MUST NOT create DB!
	{
		c := _run_capture({"map", "--no-sync"}, proj, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Diag_Error)
		testing.expect_value(t, len(c.stdout), 0)
		testing.expect(t, strings.contains(c.stderr, "not found"))
		testing.expect(t, !os.exists(db_path), "--no-sync must not create DB")
	}

	// 4. `mimir map` (overview) builds index automatically, creates `.mimir/cache/.gitignore`, and outputs valid JSONL!
	{
		c := _run_capture({"map"}, proj, alloc)
		defer _capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "map overview failed: stderr=%s", c.stderr)
		testing.expect(t, strings.contains(c.stdout, "summary:"))
		testing.expect(t, strings.contains(c.stdout, "src/core"))
		testing.expect(t, os.is_file(db_path))

		gi_path, _ := os.join_path({proj, ".mimir", "cache", ".gitignore"}, alloc)
		defer delete(gi_path, alloc)
		gi_bytes, gi_err := os.read_entire_file(gi_path, alloc)
		testing.expect_value(t, gi_err, nil)
		defer delete(gi_bytes, alloc)
		testing.expect_value(t, string(gi_bytes), "*\n")

		cj := _run_capture({"map", "--json", "--depth", "2", "--lang", "astro"}, proj, alloc)
		defer _capture_destroy(&cj)
		testing.expect_value(t, cj.code, Exit_Code.Ok)
		_expect_strict_jsonl(t, cj.stdout, 2)
		testing.expect(t, strings.contains(cj.stdout, `"type":"summary"`))
	}

	// 5. `mimir map outline <file|dir>` (compact + --exported + --locals + --kind + --depth + --json).
	{
		c := _run_capture({"map", "outline", "src/core/math.ts", "--exported", "--kind", "fn"}, proj, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c.stdout, "add"))
		testing.expect(t, !strings.contains(c.stdout, "MathConfig"))

		cj := _run_capture({"map", "outline", "src/components/Counter.svelte", "--json"}, proj, alloc)
		defer _capture_destroy(&cj)
		testing.expect_value(t, cj.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(cj.stdout, "resetAll"))
		testing.expect(t, strings.contains(cj.stdout, "badge"))
		_expect_strict_jsonl(t, cj.stdout, 2)

		cl := _run_capture({"map", "outline", "src/core/math.ts", "--locals"}, proj, alloc)
		defer _capture_destroy(&cl)
		testing.expect_value(t, cl.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(cl.stdout, "localTmp"))

		// Non-existent file -> exit 1
		cm := _run_capture({"map", "outline", "src/does-not-exist.ts"}, proj, alloc)
		defer _capture_destroy(&cm)
		testing.expect_value(t, cm.code, Exit_Code.Diag_Error)
		testing.expect(t, strings.contains(cm.stderr, "not found"))
	}

	// 6. `mimir map find <query>` (ranked search, --in, --exported, --exact, --json, 0 matches -> exit 0).
	{
		c := _run_capture({"map", "find", "resetAll", "--exported", "--in", "src/components"}, proj, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c.stdout, "Counter.svelte"))
		testing.expect(t, strings.contains(c.stdout, "resetAll"))

		c2 := _run_capture({"map", "find", "computeTotal", "--in", "src/components"}, proj, alloc)
		defer _capture_destroy(&c2)
		testing.expect_value(t, c2.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c2.stdout, "Counter.svelte"))
		testing.expect(t, strings.contains(c2.stdout, "computeTotal"))

		cj := _run_capture({"map", "find", "brand", "--json"}, proj, alloc)
		defer _capture_destroy(&cj)
		testing.expect_value(t, cj.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(cj.stdout, "--brand-accent"))
		_expect_strict_jsonl(t, cj.stdout, 1)

		// 0 matches -> exit 0!
		cz := _run_capture({"map", "find", "definitelyNoSuchSymbolXYZ", "--exact"}, proj, alloc)
		defer _capture_destroy(&cz)
		testing.expect_value(t, cz.code, Exit_Code.Ok)
		testing.expect_value(t, len(cz.stdout), 0)
	}

	// 7. `mimir map refs <target>`:
	//    - Ambiguous bare symbol `dup` -> exit 1 + deterministic disambiguation on stderr (compact AND JSONL)!
	//    - Exact `file:line:col` and `file#qualname` -> exit 0, finds barrel-aliased calls across Svelte + tests!
	{
		ca := _run_capture({"map", "refs", "dup"}, proj, alloc)
		defer _capture_destroy(&ca)
		testing.expect_value(t, ca.code, Exit_Code.Diag_Error)
		testing.expect_value(t, len(ca.stdout), 0)
		testing.expect(t, strings.contains(ca.stderr, "ambiguous target"))
		testing.expect(t, strings.contains(ca.stderr, "src/core/math.ts#dup"))
		testing.expect(t, strings.contains(ca.stderr, "src/extra/other.ts#dup"))

		caj := _run_capture({"map", "refs", "dup", "--json"}, proj, alloc)
		defer _capture_destroy(&caj)
		testing.expect_value(t, caj.code, Exit_Code.Diag_Error)
		testing.expect_value(t, len(caj.stdout), 0)
		_expect_strict_jsonl(t, caj.stderr, 2)
		testing.expect(t, strings.contains(caj.stderr, `"type":"disambiguate"`))

		// Exact `file:line:col` -> exit 0!
		cloc := _run_capture({"map", "refs", "src/core/math.ts:2:17", "--exact-only"}, proj, alloc)
		defer _capture_destroy(&cloc)
		testing.expectf(t, cloc.code == .Ok, "refs by file:line:col failed: stderr=%s", cloc.stderr)
		testing.expect(t, strings.contains(cloc.stdout, "src/components/Counter.svelte"))
		testing.expect(t, strings.contains(cloc.stdout, "src/core/math.test.ts"))

		// `--in` + `--kind` filter + `--json`
		cf := _run_capture({"map", "refs", "src/core/math.ts#add", "--kind", "call", "--in", "src/components", "--json"}, proj, alloc)
		defer _capture_destroy(&cf)
		testing.expect_value(t, cf.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(cf.stdout, "src/components/Counter.svelte"))
		testing.expect(t, !strings.contains(cf.stdout, "src/core/math.test.ts"))
		_expect_strict_jsonl(t, cf.stdout, 2)
	}

	// 8. `mimir map callers <target>` (in + out + --json).
	{
		cin := _run_capture({"map", "callers", "src/core/math.ts#add", "--direction", "in", "--depth", "3"}, proj, alloc)
		defer _capture_destroy(&cin)
		testing.expect_value(t, cin.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(cin.stdout, "computeTotal"))
		testing.expect(t, strings.contains(cin.stdout, "runMathTest"))

		cout := _run_capture({"map", "callers", "runMathTest", "--direction", "out", "--depth", "2", "--json"}, proj, alloc)
		defer _capture_destroy(&cout)
		testing.expect_value(t, cout.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(cout.stdout, `"qualname":"add"`))
		_expect_strict_jsonl(t, cout.stdout, 2)
	}

	// 9. `mimir map impact <file|symbol>` (full vs `--runtime-only` + `--json`).
	{
		cfull := _run_capture({"map", "impact", "src/core/math.ts"}, proj, alloc)
		defer _capture_destroy(&cfull)
		testing.expect_value(t, cfull.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(cfull.stdout, "src/core/types_user.ts"), "full impact includes import-type dependent")
		testing.expect(t, strings.contains(cfull.stdout, "src/components/Counter.svelte"))
		testing.expect(t, strings.contains(cfull.stdout, "src/pages/index.astro"))
		testing.expect(t, strings.contains(cfull.stdout, "src/core/math.test.ts"))

		crt := _run_capture({"map", "impact", "src/core/math.ts", "--runtime-only", "--json"}, proj, alloc)
		defer _capture_destroy(&crt)
		testing.expect_value(t, crt.code, Exit_Code.Ok)
		testing.expect(t, !strings.contains(crt.stdout, "src/core/types_user.ts"), "--runtime-only must exclude import-type dependent")
		testing.expect(t, strings.contains(crt.stdout, "src/components/Counter.svelte"))
		testing.expect(t, strings.contains(crt.stdout, "src/pages/index.astro"))
		testing.expect(t, strings.contains(crt.stdout, "src/core/math.test.ts"))
		_expect_strict_jsonl(t, crt.stdout, 4)
	}

	// 10. `mimir map sql` (valid SELECT + JSON/TSV + blocked DROP/zeroblob/multi-stmt -> exit 1!).
	{
		cok := _run_capture({"map", "sql", "SELECT rel_path, language FROM files ORDER BY rel_path", "--format", "tsv"}, proj, alloc)
		defer _capture_destroy(&cok)
		testing.expect_value(t, cok.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(cok.stdout, "rel_path\tlanguage"))
		testing.expect(t, strings.contains(cok.stdout, "src/core/math.ts\tts"))

		cjson := _run_capture({"map", "sql", "SELECT rel_path, language FROM files ORDER BY rel_path", "--json", "--limit", "5"}, proj, alloc)
		defer _capture_destroy(&cjson)
		testing.expect_value(t, cjson.code, Exit_Code.Ok)
		_expect_strict_jsonl(t, cjson.stdout, 5)

		cdrop := _run_capture({"map", "sql", "DROP TABLE files"}, proj, alloc)
		defer _capture_destroy(&cdrop)
		testing.expect_value(t, cdrop.code, Exit_Code.Diag_Error)
		testing.expect_value(t, len(cdrop.stdout), 0)
		testing.expect(t, strings.contains(cdrop.stderr, "denied"))

		cblob := _run_capture({"map", "sql", "SELECT zeroblob(1000000000)", "--timeout-ms", "500"}, proj, alloc)
		defer _capture_destroy(&cblob)
		testing.expect_value(t, cblob.code, Exit_Code.Diag_Error)
		testing.expect_value(t, len(cblob.stdout), 0)

		cmulti := _run_capture({"map", "sql", "SELECT 1; DROP TABLE files"}, proj, alloc)
		defer _capture_destroy(&cmulti)
		testing.expect_value(t, cmulti.code, Exit_Code.Diag_Error)
	}

	// 11. `mimir map status` + `mimir map rebuild` (compact + strict JSONL).
	{
		cst := _run_capture({"map", "status", "--json"}, proj, alloc)
		defer _capture_destroy(&cst)
		testing.expect_value(t, cst.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(cst.stdout, `"exists":true`))
		_expect_strict_jsonl(t, cst.stdout, 2)

		creb := _run_capture({"map", "rebuild", "--json"}, proj, alloc)
		defer _capture_destroy(&creb)
		testing.expect_value(t, creb.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(creb.stdout, `"type":"rebuild"`))
		_expect_strict_jsonl(t, creb.stdout, 2)
	}

	// 12. Subdirectory `cwd` invocation, `--no-sync` with existing index, `--` separator, and path escape rejection (exit 2).
	{
		core_cwd, _ := os.join_path({proj, "src", "core"}, alloc)
		defer delete(core_cwd, alloc)

		c_sub_ov := _run_capture({"map", ".", "--no-sync"}, core_cwd, alloc)
		defer _capture_destroy(&c_sub_ov)
		testing.expectf(t, c_sub_ov.code == .Ok, "nested cwd map . --no-sync failed: stderr=%s", c_sub_ov.stderr)
		testing.expect(t, strings.contains(c_sub_ov.stdout, "src/core"))
		testing.expect(t, !strings.contains(c_sub_ov.stdout, "src/styles"))

		c_sub_out := _run_capture({"map", "outline", "math.ts", "--no-sync"}, core_cwd, alloc)
		defer _capture_destroy(&c_sub_out)
		testing.expect_value(t, c_sub_out.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c_sub_out.stdout, "add"))

		c_sub_ref := _run_capture({"map", "refs", "math.ts:2:17", "--no-sync"}, core_cwd, alloc)
		defer _capture_destroy(&c_sub_ref)
		testing.expect_value(t, c_sub_ref.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c_sub_ref.stdout, "src/components/Counter.svelte"))

		c_sub_imp := _run_capture({"map", "impact", "math.ts", "--no-sync"}, core_cwd, alloc)
		defer _capture_destroy(&c_sub_imp)
		testing.expect_value(t, c_sub_imp.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c_sub_imp.stdout, "src/pages/index.astro"))

		// `--` separator before dash-prefixed arg
		c_dash := _run_capture({"map", "find", "--", "-dash-query"}, core_cwd, alloc)
		defer _capture_destroy(&c_dash)
		testing.expect_value(t, c_dash.code, Exit_Code.Ok)

		// Path escaping project_root -> exit 2!
		c_esc1 := _run_capture({"map", "../../.."}, core_cwd, alloc)
		defer _capture_destroy(&c_esc1)
		testing.expect_value(t, c_esc1.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, strings.contains(c_esc1.stderr, "escapes project root"))

		c_esc2 := _run_capture({"map", "outline", "../../../outside.ts"}, core_cwd, alloc)
		defer _capture_destroy(&c_esc2)
		testing.expect_value(t, c_esc2.code, Exit_Code.Usage_Or_Config)

		c_esc3 := _run_capture({"map", "find", "add", "--in", "../../../outside"}, core_cwd, alloc)
		defer _capture_destroy(&c_esc3)
		testing.expect_value(t, c_esc3.code, Exit_Code.Usage_Or_Config)

		c_esc4 := _run_capture({"map", "refs", "../../../outside.ts#add"}, core_cwd, alloc)
		defer _capture_destroy(&c_esc4)
		testing.expect_value(t, c_esc4.code, Exit_Code.Usage_Or_Config)
	}

	// 13. Strict CLI usage & flag validation -> exit 2.
	{
		bad_invocations := [?][]string{
			{"map", "--unknown-flag"},
			{"map", "outline"},
			{"map", "find"},
			{"map", "refs"},
			{"map", "callers"},
			{"map", "impact"},
			{"map", "sql"},
			{"map", "status", "extra"},
			{"map", "rebuild", "--no-sync"},
			{"map", "refs", "add", "--exact-only", "--all"},
			{"map", "callers", "add", "--direction", "sideways"},
			{"map", "callers", "add", "--depth", "99"},
			{"map", "sql", "SELECT 1", "--format", "xml"},
			{"map", "sql", "SELECT 1", "--json", "--format", "tsv"},
			{"map", "sql", "SELECT 1", "--timeout-ms", "0"},
			{"map", "--limit", "0"},
		}
		for inv in bad_invocations {
			cb := _run_capture(inv, proj, alloc)
			defer _capture_destroy(&cb)
			testing.expectf(t, cb.code == .Usage_Or_Config, "expected exit 2 for %v, got %v (stderr=%s)", inv, cb.code, cb.stderr)
		}
	}

	// 14. Explicit `[workspace].cache_dir` + `[map]` section in `mimir.toml` is respected (custom `cache_dir` + `include_locals`).
	{
		proj_cfg, _ := os.join_path({tmp_root, "custom_map_cfg"}, alloc)
		defer delete(proj_cfg, alloc)
		_write_file(t, proj_cfg, {"mimir.toml"}, `[workspace]
include = ["src/**"]
ignore = [".git/**"]
cache_dir = ".mimir/custom-cache"
respect_gitignore = true
threads = 1

[map]
include_locals = true
max_file_size = 1048576
test_patterns = ["**/*.spec.ts"]
entry_points = ["src/entry.ts"]
`, alloc)
		_write_file(t, proj_cfg, {"src", "entry.ts"}, `export function boot(): number {
	const innerVal = 7;
	return innerVal;
}
`, alloc)

		c := _run_capture({"map", "outline", "src/entry.ts"}, proj_cfg, alloc)
		defer _capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "custom [map] config failed: stderr=%s", c.stderr)
		testing.expect(t, strings.contains(c.stdout, "innerVal"), "include_locals = true from [map] must be honored")

		custom_db, _ := os.join_path({proj_cfg, ".mimir", "custom-cache", "map", "index.v1.sqlite"}, alloc)
		defer delete(custom_db, alloc)
		testing.expect(t, os.is_file(custom_db), "custom [workspace].cache_dir must place map DB under <cache_dir>/map/")

		custom_gi, _ := os.join_path({proj_cfg, ".mimir", "custom-cache", ".gitignore"}, alloc)
		defer delete(custom_gi, alloc)
		testing.expect(t, os.is_file(custom_gi), "custom [workspace].cache_dir must create <cache_dir>/.gitignore")
	}
}

@(test)
test_cli_map_redteam_audit_fixes_and_gaps :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp_root, tmp_err := os.make_directory_temp("", "mimir-cli-map-rt-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	proj, _ := os.join_path({tmp_root, "repo"}, alloc)
	defer delete(proj, alloc)
	outside, _ := os.join_path({tmp_root, "outside"}, alloc)
	defer delete(outside, alloc)

	_write_file(t, outside, {"secret.ts"}, "export function secret(): number { return 99; }\n", alloc)

	_write_file_backdated(t, proj, {"mimir.toml"}, `[workspace]
include = ["**/*"]
ignore = [".git/**", "node_modules/**"]
respect_gitignore = true
threads = 1
`, 10, alloc)

	// --- Fixture for Gap 2 (Filter-Before-LIMIT) ---
	// 3 files in deep dir so it sorts FIRST by file count DESC, plus a root-level dir `top/` (depth 1).
	_write_file_backdated(t, proj, {"a_deep", "sub1", "sub2", "d1.ts"}, "export const d1 = 1;\n", 10, alloc)
	_write_file_backdated(t, proj, {"a_deep", "sub1", "sub2", "d2.ts"}, "export const d2 = 2;\n", 10, alloc)
	_write_file_backdated(t, proj, {"a_deep", "sub1", "sub2", "d3.ts"}, "export const d3 = 3;\n", 10, alloc)
	_write_file_backdated(t, proj, {"top", "one.ts"}, "export const topOne = 1;\n", 10, alloc)
	_write_file_backdated(t, proj, {"z_svelte", "OnlySvelte.svelte"}, "<script lang=\"ts\">\n\tlet { count = 0 } = $props();\n</script>\n<p>{count}</p>\n", 10, alloc)
	_write_file_backdated(t, proj, {"src", "a_class.ts"}, `export class OuterBox {
	methodOne(): number { return 1; }
	methodTwo(): number { return 2; }
	methodThree(): number { return 3; }
}
export function topLevelFn(): number {
	const blockLocalOnly = 42;
	return blockLocalOnly;
}
`, 10, alloc)
	_write_file_backdated(t, proj, {"src", "styles", "s1.css"}, `.hero { color: red; }
`, 10, alloc)
	// Duplicate Markdown headings containing `"` to test Ambiguous_Target JSONL escaping (Gap 6)!
	_write_file_backdated(t, proj, {"docs", "a.md"}, "# Quote \"x\" Title\n", 10, alloc)
	_write_file_backdated(t, proj, {"docs", "b.md"}, "# Quote \"x\" Title\n", 10, alloc)

	// Target for refs filter-before-LIMIT + heuristic callers/refs.
	_write_file_backdated(t, proj, {"src", "target.ts"}, `export function sharedFn(): number {
	const localInShared = 7;
	return localInShared;
}
`, 10, alloc)
	_write_file_backdated(t, proj, {"src", "aaa_read.ts"}, `import { sharedFn } from "./target";
export const fnRef = sharedFn;
`, 10, alloc)
	_write_file_backdated(t, proj, {"src", "zzz_call.ts"}, `import { sharedFn } from "./target";
export function zzzCaller(): number {
	return sharedFn();
}
export function heurCaller(dynObj: any): number {
	return dynObj.sharedFn();
}
`, 10, alloc)

	// --- Fixture for Gap 3 (Transitive 4-file --runtime-only chain) ---
	_write_file_backdated(t, proj, {"src", "chain", "a.ts"}, `export function baseA(): number {
	const chainLocal = 10;
	return chainLocal;
}
`, 10, alloc)
	_write_file_backdated(t, proj, {"src", "chain", "b.ts"}, `import { baseA } from "./a";
export interface BType { n: number; }
export function useA(): number {
	return baseA();
}
`, 10, alloc)
	_write_file_backdated(t, proj, {"src", "chain", "c.ts"}, `import type { BType } from "./b";
export function makeC(x: BType): number {
	return x.n;
}
`, 10, alloc)
	_write_file_backdated(t, proj, {"src", "chain", "d.ts"}, `import { makeC } from "./c";
export const runD = makeC({ n: 1 });
`, 10, alloc)

	// --- Fixture for Gap 4 (real directory literally named `find`) ---
	_write_file_backdated(t, proj, {"find", "item.ts"}, "export const inFindDir = true;\n", 10, alloc)

	// Initial index build.
	{
		c := _run_capture({"map"}, proj, alloc)
		defer _capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "initial map failed: stderr=%s", c.stderr)
	}

	db_path, _ := os.join_path({proj, ".mimir", "cache", "map", "index.v1.sqlite"}, alloc)
	defer delete(db_path, alloc)
	cache_dir, _ := os.join_path({proj, ".mimir", "cache"}, alloc)
	defer delete(cache_dir, alloc)

	// =========================================================================
	// GAP 2: Filter-before-LIMIT tests (overview --lang/--depth, outline --depth, CSS .hero, refs --in/--kind)
	// =========================================================================
	{
		c_lang := _run_capture({"map", "--lang", "svelte", "--limit", "1"}, proj, alloc)
		defer _capture_destroy(&c_lang)
		testing.expect_value(t, c_lang.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c_lang.stdout, "z_svelte"), "overview --lang svelte --limit 1 must filter before LIMIT")
		testing.expect(t, !strings.contains(c_lang.stdout, "a_deep"))

		c_dep := _run_capture({"map", "--depth", "1", "--limit", "1"}, proj, alloc)
		defer _capture_destroy(&c_dep)
		testing.expect_value(t, c_dep.code, Exit_Code.Ok)
		testing.expect(t, !strings.contains(c_dep.stdout, "a_deep/sub1/sub2"), "overview --depth 1 must exclude depth-3 dirs")
		testing.expect(t, strings.contains(c_dep.stdout, "dirs:"), "overview --depth 1 --limit 1 must still return a depth-1 dir")

		c_od := _run_capture({"map", "outline", "src/a_class.ts", "--depth", "1", "--limit", "2"}, proj, alloc)
		defer _capture_destroy(&c_od)
		testing.expect_value(t, c_od.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c_od.stdout, "OuterBox"))
		testing.expect(t, strings.contains(c_od.stdout, "topLevelFn"), "outline --depth 1 --limit 2 must filter child methods before LIMIT")
		testing.expect(t, !strings.contains(c_od.stdout, "methodOne"))

		c_css := _run_capture({"map", "outline", "src/styles/s1.css", "--depth", "1"}, proj, alloc)
		defer _capture_destroy(&c_css)
		testing.expect_value(t, c_css.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c_css.stdout, ".hero"), "CSS .hero selector must be depth 1 via parent_id")

		c_rin := _run_capture({"map", "refs", "src/target.ts#sharedFn", "--in", "src/zzz_call.ts", "--exact-only", "--limit", "1"}, proj, alloc)
		defer _capture_destroy(&c_rin)
		testing.expect_value(t, c_rin.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c_rin.stdout, "src/zzz_call.ts"), "refs --in --limit 1 must filter before LIMIT")
		testing.expect(t, !strings.contains(c_rin.stdout, "src/aaa_read.ts"))

		c_rk := _run_capture({"map", "refs", "src/target.ts#sharedFn", "--kind", "call", "--exact-only", "--limit", "1"}, proj, alloc)
		defer _capture_destroy(&c_rk)
		testing.expect_value(t, c_rk.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c_rk.stdout, "src/zzz_call.ts"), "refs --kind call --limit 1 must filter before LIMIT")
		testing.expect(t, !strings.contains(c_rk.stdout, "src/aaa_read.ts"))
	}

	// =========================================================================
	// GAP 6: Ambiguous_Target JSONL escaping (`Quote "x" Title` in two MD files)
	// =========================================================================
	{
		c_amb := _run_capture({"map", "refs", `Quote "x" Title`, "--json"}, proj, alloc)
		defer _capture_destroy(&c_amb)
		testing.expect_value(t, c_amb.code, Exit_Code.Diag_Error)
		testing.expect_value(t, len(c_amb.stdout), 0)
		_expect_strict_jsonl(t, c_amb.stderr, 2)
		testing.expect(t, strings.contains(c_amb.stderr, `"type":"disambiguate"`))
		testing.expect(t, strings.contains(c_amb.stderr, `Quote \"x\" Title`))
	}

	// =========================================================================
	// GAP 8: Directory outline, callers --include-heuristic, refs --all, non-rebuilding outline --locals
	// =========================================================================
	{
		st_before := _run_capture({"map", "status", "--json"}, proj, alloc)
		defer _capture_destroy(&st_before)
		testing.expect_value(t, st_before.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(st_before.stdout, `"generation":1`))

		// Directory outline
		c_dir := _run_capture({"map", "outline", "src/chain"}, proj, alloc)
		defer _capture_destroy(&c_dir)
		testing.expect_value(t, c_dir.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c_dir.stdout, "src/chain/a.ts"))
		testing.expect(t, strings.contains(c_dir.stdout, "src/chain/b.ts"))
		testing.expect(t, strings.contains(c_dir.stdout, "baseA"))
		testing.expect(t, strings.contains(c_dir.stdout, "useA"))

		// `outline --locals` returns block-local variable AND does NOT bump DB generation!
		c_loc := _run_capture({"map", "outline", "src/chain/a.ts", "--locals"}, proj, alloc)
		defer _capture_destroy(&c_loc)
		testing.expect_value(t, c_loc.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c_loc.stdout, "chainLocal"))

		st_after_loc := _run_capture({"map", "status", "--json"}, proj, alloc)
		defer _capture_destroy(&st_after_loc)
		testing.expect_value(t, st_after_loc.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(st_after_loc.stdout, `"generation":1`), "outline --locals must NOT rebuild DB or bump generation")

		// `refs --all` includes both exact & heuristic sections!
		c_rall := _run_capture({"map", "refs", "src/target.ts#sharedFn", "--all"}, proj, alloc)
		defer _capture_destroy(&c_rall)
		testing.expect_value(t, c_rall.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c_rall.stdout, "exact:"))
		testing.expect(t, strings.contains(c_rall.stdout, "heuristic:"))
		testing.expect(t, strings.contains(c_rall.stdout, "heurCaller"))

		// `callers --include-heuristic` reaches `heurCaller`!
		c_ch := _run_capture({"map", "callers", "src/target.ts#sharedFn", "--include-heuristic", "--depth", "2"}, proj, alloc)
		defer _capture_destroy(&c_ch)
		testing.expect_value(t, c_ch.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c_ch.stdout, "zzzCaller"))
		testing.expect(t, strings.contains(c_ch.stdout, "heurCaller"))
	}

	// =========================================================================
	// GAP 3: Transitive 4-file `--runtime-only` chain + `chmod 0555` read-only cache dir
	// =========================================================================
	{
		c_full := _run_capture({"map", "impact", "src/chain/a.ts"}, proj, alloc)
		defer _capture_destroy(&c_full)
		testing.expect_value(t, c_full.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c_full.stdout, "src/chain/b.ts"))
		testing.expect(t, strings.contains(c_full.stdout, "src/chain/c.ts"))
		testing.expect(t, strings.contains(c_full.stdout, "src/chain/d.ts"))

		c_rt := _run_capture({"map", "impact", "src/chain/a.ts", "--runtime-only"}, proj, alloc)
		defer _capture_destroy(&c_rt)
		testing.expect_value(t, c_rt.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c_rt.stdout, "src/chain/b.ts"))
		testing.expect(t, !strings.contains(c_rt.stdout, "src/chain/c.ts"), "--runtime-only must block type-only hop b->c")
		testing.expect(t, !strings.contains(c_rt.stdout, "src/chain/d.ts"), "--runtime-only must block transitive hop beyond type-only edge")

		c_rt_sym := _run_capture({"map", "impact", "src/chain/a.ts#baseA", "--runtime-only"}, proj, alloc)
		defer _capture_destroy(&c_rt_sym)
		testing.expect_value(t, c_rt_sym.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c_rt_sym.stdout, "src/chain/b.ts"))
		testing.expect(t, !strings.contains(c_rt_sym.stdout, "src/chain/c.ts"))

		c_rt_loc := _run_capture({"map", "impact", "src/chain/a.ts:1:17", "--runtime-only"}, proj, alloc)
		defer _capture_destroy(&c_rt_loc)
		testing.expect_value(t, c_rt_loc.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c_rt_loc.stdout, "src/chain/b.ts"))
		testing.expect(t, !strings.contains(c_rt_loc.stdout, "src/chain/d.ts"))

		// `chmod 0555` on `.mimir/cache` -> `impact --runtime-only` still succeeds cleanly via RO/immutable fallback!
		testing.expect_value(t, os.change_mode(cache_dir, os.perm_number(0o555)), nil)
		defer {
			_ = os.change_mode(cache_dir, os.perm_number(0o755))
		}
		c_ro := _run_capture({"map", "impact", "src/chain/a.ts", "--runtime-only"}, proj, alloc)
		defer _capture_destroy(&c_ro)
		testing.expectf(t, c_ro.code == .Ok, "impact --runtime-only on 0555 cache dir must succeed, stderr=%s", c_ro.stderr)
		testing.expect(t, strings.contains(c_ro.stdout, "src/chain/b.ts"))
		testing.expect(t, !strings.contains(c_ro.stdout, "src/chain/c.ts"))

		// Restore write permissions for subsequent tests.
		testing.expect_value(t, os.change_mode(cache_dir, os.perm_number(0o755)), nil)
	}

	// =========================================================================
	// GAP 1: True non-mutating `--no-sync` test (edit file, assert DB generation & mtime unchanged, new symbol NOT indexed)
	// =========================================================================
	{
		mtime_before, mt_err1 := os.modification_time_by_path(db_path)
		testing.expect_value(t, mt_err1, nil)

		_write_file(t, proj, {"src", "target.ts"}, `export function sharedFn(): number {
	const localInShared = 7;
	return localInShared;
}
export function brandNewAfterNoSync(): number {
	return 12345;
}
`, alloc)

		c_ns_find := _run_capture({"map", "find", "brandNewAfterNoSync", "--no-sync"}, proj, alloc)
		defer _capture_destroy(&c_ns_find)
		testing.expect_value(t, c_ns_find.code, Exit_Code.Ok)
		testing.expect_value(t, len(c_ns_find.stdout), 0)

		c_ns_out := _run_capture({"map", "outline", "src/target.ts", "--no-sync"}, proj, alloc)
		defer _capture_destroy(&c_ns_out)
		testing.expect_value(t, c_ns_out.code, Exit_Code.Ok)
		testing.expect(t, !strings.contains(c_ns_out.stdout, "brandNewAfterNoSync"))

		c_ns_refs := _run_capture({"map", "refs", "src/target.ts#sharedFn", "--no-sync"}, proj, alloc)
		defer _capture_destroy(&c_ns_refs)
		testing.expect_value(t, c_ns_refs.code, Exit_Code.Ok)

		c_ns_sql := _run_capture({"map", "sql", "SELECT name FROM symbols WHERE name = 'brandNewAfterNoSync'", "--no-sync"}, proj, alloc)
		defer _capture_destroy(&c_ns_sql)
		testing.expect_value(t, c_ns_sql.code, Exit_Code.Ok)
		testing.expect(t, !strings.contains(c_ns_sql.stdout, "brandNewAfterNoSync"))

		st_ns := _run_capture({"map", "status", "--json"}, proj, alloc)
		defer _capture_destroy(&st_ns)
		testing.expect_value(t, st_ns.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(st_ns.stdout, `"generation":1`), "--no-sync must NOT bump generation")
		testing.expect(t, strings.contains(st_ns.stdout, `"stale":true`), "index must remain stale after --no-sync reads")

		mtime_after, mt_err2 := os.modification_time_by_path(db_path)
		testing.expect_value(t, mt_err2, nil)
		testing.expect_value(t, mtime_after._nsec, mtime_before._nsec)

		// Now normal query (without `--no-sync`) syncs the edit!
		c_synced := _run_capture({"map", "find", "brandNewAfterNoSync"}, proj, alloc)
		defer _capture_destroy(&c_synced)
		testing.expect_value(t, c_synced.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c_synced.stdout, "brandNewAfterNoSync"))
	}

	// =========================================================================
	// GAP 5: Symlink escape rejection (exit 2), symlinked `cwd` support (exit 0), NUL-byte guard (exit 2)
	// =========================================================================
	{
		esc_dir_link, _ := os.join_path({proj, "src", "escape_dir"}, alloc)
		defer delete(esc_dir_link, alloc)
		testing.expect_value(t, os.symlink(outside, esc_dir_link), nil)

		esc_file_link, _ := os.join_path({proj, "src", "escape_file.ts"}, alloc)
		defer delete(esc_file_link, alloc)
		testing.expect_value(t, os.symlink("../../outside/secret.ts", esc_file_link), nil)

		for inv in ([?][]string{
			{"map", "src/escape_dir"},
			{"map", "outline", "src/escape_file.ts"},
			{"map", "refs", "src/escape_file.ts#secret"},
			{"map", "callers", "src/escape_file.ts:1"},
			{"map", "impact", "src/escape_file.ts"},
			{"map", "find", "secret", "--in", "src/escape_dir"},
			{"map", "outline", "src/a\x00.ts"},
			{"map", "--config", "bad\x00.toml"},
		}) {
			ce := _run_capture(inv, proj, alloc)
			defer _capture_destroy(&ce)
			testing.expectf(t, ce.code == .Usage_Or_Config, "expected exit 2 for escape/NUL %v, got %v (stderr=%s)", inv, ce.code, ce.stderr)
		}

		// Symlinked `cwd` pointing into `project_root` MUST succeed cleanly!
		repo_link, _ := os.join_path({tmp_root, "repo-link"}, alloc)
		defer delete(repo_link, alloc)
		testing.expect_value(t, os.symlink(proj, repo_link), nil)

		sym_src_cwd, _ := os.join_path({repo_link, "src"}, alloc)
		defer delete(sym_src_cwd, alloc)
		cfg_real, _ := os.join_path({proj, "mimir.toml"}, alloc)
		defer delete(cfg_real, alloc)

		c_sym1 := _run_capture({"map", "outline", "target.ts", "--config", cfg_real}, sym_src_cwd, alloc)
		defer _capture_destroy(&c_sym1)
		testing.expectf(t, c_sym1.code == .Ok, "symlinked cwd with real --config failed: stderr=%s", c_sym1.stderr)
		testing.expect(t, strings.contains(c_sym1.stdout, "sharedFn"))

		c_sym2 := _run_capture({"map", "."}, sym_src_cwd, alloc)
		defer _capture_destroy(&c_sym2)
		testing.expectf(t, c_sym2.code == .Ok, "symlinked cwd map . failed: stderr=%s", c_sym2.stderr)
		testing.expect(t, strings.contains(c_sym2.stdout, "src"))
	}

	// =========================================================================
	// GAP 4 & GAP 7: Strict validation (`--kind`, `--lang`, bounds, `--help extra`, `map -- find`, external `--config`)
	// =========================================================================
	{
		// `mimir map -- find` targets real directory named `find`!
		c_find_dir := _run_capture({"map", "--", "find"}, proj, alloc)
		defer _capture_destroy(&c_find_dir)
		testing.expectf(t, c_find_dir.code == .Ok, "map -- find failed: stderr=%s", c_find_dir.stderr)
		testing.expect(t, strings.contains(c_find_dir.stdout, "inFindDir"))

		// Unknown flag on overview says `for 'map'` (NEVER `map overview`)!
		c_unk := _run_capture({"map", "--bogus"}, proj, alloc)
		defer _capture_destroy(&c_unk)
		testing.expect_value(t, c_unk.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, strings.contains(c_unk.stderr, "for 'map'"))
		testing.expect(t, strings.contains(c_unk.stderr, "mimir map --help"))
		testing.expect(t, !strings.contains(c_unk.stderr, "map overview"))

		// Invalid `--kind`, `--lang`, numeric bounds, duplicate positionals, `--help extra`, `.#foo`
		for inv in ([?][]string{
			{"map", "outline", "src/target.ts", "--kind", "function"},
			{"map", "outline", "src/target.ts", "--kind", "bogus"},
			{"map", "find", "sharedFn", "--kind", "function"},
			{"map", "find", "sharedFn", "--kind", "--json"},
			{"map", "refs", "sharedFn", "--kind", "bogus"},
			{"map", "--lang", "typescript"},
			{"map", "--lang", "bogus"},
			{"map", "--limit", "-1"},
			{"map", "--limit", "99999999999999999999999"},
			{"map", "--depth", "0"},
			{"map", "--depth", "-1"},
			{"map", "src", "top"},
			{"map", "outline", "src/target.ts", "src/a_class.ts"},
			{"map", "find", "a", "b"},
			{"map", "refs", "a", "b"},
			{"map", "--help", "extra"},
			{"map", "outline", "--help", "extra"},
			{"map", "find", "-h", "extra"},
			{"map", "refs", ".#sharedFn"},
			{"map", "refs", ".:1"},
		}) {
			cb := _run_capture(inv, proj, alloc)
			defer _capture_destroy(&cb)
			testing.expectf(t, cb.code == .Usage_Or_Config, "expected exit 2 for %v, got %v (stderr=%s)", inv, cb.code, cb.stderr)
		}

		// JS private field `Counter.#secret` MUST NOT be rejected as a path escape (not exit 2 -> Not_Found exit 1)!
		c_priv := _run_capture({"map", "refs", "Counter.#secret"}, proj, alloc)
		defer _capture_destroy(&c_priv)
		testing.expect_value(t, c_priv.code, Exit_Code.Diag_Error)

		// Gap 7: Explicit `--config` from `cwd` outside `project_root`!
		cfg_abs, _ := os.join_path({proj, "mimir.toml"}, alloc)
		defer delete(cfg_abs, alloc)

		c_ext1 := _run_capture({"map", "--config", cfg_abs}, outside, alloc)
		defer _capture_destroy(&c_ext1)
		testing.expectf(t, c_ext1.code == .Ok, "map with external --config failed: stderr=%s", c_ext1.stderr)

		c_ext2 := _run_capture({"map", "outline", "src/target.ts", "--config", cfg_abs}, outside, alloc)
		defer _capture_destroy(&c_ext2)
		testing.expectf(t, c_ext2.code == .Ok, "map outline with external --config failed: stderr=%s", c_ext2.stderr)
		testing.expect(t, strings.contains(c_ext2.stdout, "sharedFn"))

		c_ext_esc := _run_capture({"map", ".", "--config", cfg_abs}, outside, alloc)
		defer _capture_destroy(&c_ext_esc)
		testing.expect_value(t, c_ext_esc.code, Exit_Code.Usage_Or_Config)
	}
}

@(test)
test_cli_map_fresh_status_and_no_sync :: proc(t: ^testing.T) {
	alloc := context.allocator
	proj, tmp_err := os.make_directory_temp("", "mimir-cli-map-fresh-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(proj)
		delete(proj, alloc)
	}

	_write_file(t, proj, {"mimir.toml"}, "[workspace]\ninclude = [\"src/**/*\"]\nignore = [\".git/**\", \"node_modules/**\"]\nrespect_gitignore = true\nthreads = 1\n", alloc)
	_write_file(t, proj, {"src", "fresh.ts"}, "export function greetUser(name: string): string { return name; }\n", alloc)

	// 1. Cold build via `mimir map` with brand-new fresh mtimes (inside 2s racy window!).
	c_map := _run_capture({"map"}, proj, alloc)
	defer _capture_destroy(&c_map)
	testing.expectf(t, c_map.code == .Ok, "mimir map failed: stderr=%s", c_map.stderr)

	// 2. Immediately run `mimir map status --json` -> MUST report `stale: false`, `modified: 0`, `generation: 1`!
	c_st := _run_capture({"map", "status", "--json"}, proj, alloc)
	defer _capture_destroy(&c_st)
	testing.expect_value(t, c_st.code, Exit_Code.Ok)
	testing.expect(t, strings.contains(c_st.stdout, `"stale":false`), "immediate status after mimir map must report stale:false")
	testing.expect(t, strings.contains(c_st.stdout, `"modified":0`), "immediate status after mimir map must report modified:0")
	testing.expect(t, strings.contains(c_st.stdout, `"generation":1`))

	// 3. Immediately run `mimir map status --no-sync --json` -> single-pass clean check!
	c_st_ns := _run_capture({"map", "status", "--no-sync", "--json"}, proj, alloc)
	defer _capture_destroy(&c_st_ns)
	testing.expect_value(t, c_st_ns.code, Exit_Code.Ok)
	testing.expect(t, strings.contains(c_st_ns.stdout, `"stale":false`))
	testing.expect(t, strings.contains(c_st_ns.stdout, `"generation":1`))

	// 4. Immediately run `mimir map find greetUser` -> MUST NOT bump generation!
	c_find := _run_capture({"map", "find", "greetUser"}, proj, alloc)
	defer _capture_destroy(&c_find)
	testing.expect_value(t, c_find.code, Exit_Code.Ok)
	testing.expect(t, strings.contains(c_find.stdout, "greetUser"))

	c_st2 := _run_capture({"map", "status", "--json"}, proj, alloc)
	defer _capture_destroy(&c_st2)
	testing.expect_value(t, c_st2.code, Exit_Code.Ok)
	testing.expect(t, strings.contains(c_st2.stdout, `"generation":1`), "find in racy window must not churn generation")
}

@(test)
test_cli_map_truncation_and_status_symbol_parity :: proc(t: ^testing.T) {
	alloc := context.allocator
	proj, tmp_err := os.make_directory_temp("", "mimir-cli-map-trunc-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(proj)
		delete(proj, alloc)
	}

	_write_file(t, proj, {"mimir.toml"}, "[workspace]\ninclude = [\"src/**/*\"]\nignore = [\".git/**\", \"node_modules/**\"]\nrespect_gitignore = true\nthreads = 1\n", alloc)
	_write_file(t, proj, {"src", "funcs.ts"},
		"export function f1(): number { return 1; }\n" +
		"export function f2(): number { return 2; }\n" +
		"export function f3(): number { return 3; }\n" +
		"export function f4(): number { return 4; }\n",
		alloc,
	)

	// 1. Compact `mimir map outline src/funcs.ts --limit 2` MUST emit `truncated:`.
	c_out := _run_capture({"map", "outline", "src/funcs.ts", "--limit", "2"}, proj, alloc)
	defer _capture_destroy(&c_out)
	testing.expectf(t, c_out.code == .Ok, "outline failed: stderr=%s", c_out.stderr)
	testing.expectf(t, strings.contains(c_out.stdout, "truncated: limit=2"), "expected compact truncated indicator, got:\n%s", c_out.stdout)

	// 2. JSONL `mimir map outline src/funcs.ts --limit 2 --json` MUST emit `{"type":"truncated","limit":2}`.
	c_out_j := _run_capture({"map", "outline", "src/funcs.ts", "--limit", "2", "--json"}, proj, alloc)
	defer _capture_destroy(&c_out_j)
	testing.expect_value(t, c_out_j.code, Exit_Code.Ok)
	_expect_strict_jsonl(t, c_out_j.stdout, 3)
	testing.expectf(t, strings.contains(c_out_j.stdout, `{"type":"truncated","limit":2}`), "expected JSONL truncated record, got:\n%s", c_out_j.stdout)

	// 3. Non-truncated `mimir map outline src/funcs.ts --limit 4` MUST NOT emit `truncated:`.
	c_out_ok := _run_capture({"map", "outline", "src/funcs.ts", "--limit", "4"}, proj, alloc)
	defer _capture_destroy(&c_out_ok)
	testing.expect_value(t, c_out_ok.code, Exit_Code.Ok)
	testing.expectf(t, !strings.contains(c_out_ok.stdout, "truncated:"), "non-truncated outline must not emit truncated:, got:\n%s", c_out_ok.stdout)

	// 4. `mimir map status --json` `symbols` count MUST match `mimir map --json` summary `symbols` count (4, excluding `<module>`)!
	c_ov := _run_capture({"map", "--json"}, proj, alloc)
	defer _capture_destroy(&c_ov)
	testing.expect_value(t, c_ov.code, Exit_Code.Ok)
	_expect_strict_jsonl(t, c_ov.stdout, 1)
	testing.expectf(t, strings.contains(c_ov.stdout, `"symbols":4`), "expected overview symbols=4, got:\n%s", c_ov.stdout)

	c_st := _run_capture({"map", "status", "--json"}, proj, alloc)
	defer _capture_destroy(&c_st)
	testing.expect_value(t, c_st.code, Exit_Code.Ok)
	_expect_strict_jsonl(t, c_st.stdout, 1)
	testing.expectf(t, strings.contains(c_st.stdout, `"symbols":4`), "expected status symbols=4 (matching overview), got:\n%s", c_st.stdout)
}

@(private = "file")
_expect_valid_jsonl :: proc(t: ^testing.T, output: string, expected_min_lines: int) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a, arena.Arena_Options{mode = .Growing_VM, reserve_size = 256 * mem.Kilobyte}), nil)
	defer arena.destroy(&a)

	count := 0
	rem := output
	for len(rem) > 0 {
		nl_idx := strings.index_byte(rem, '\n')
		line: string
		if nl_idx >= 0 {
			line = rem[:nl_idx]
			rem = rem[nl_idx + 1:]
		} else {
			line = rem
			rem = ""
		}
		if len(line) == 0 {
			continue
		}
		res := json.parse_string(&a, line)
		testing.expectf(t, !res.has_errors && res.doc != nil, "invalid RFC 8259 JSONL line: %s", line)
		count += 1
	}
	testing.expectf(t, count >= expected_min_lines, "expected >= %d JSONL lines, got %d", expected_min_lines, count)
}

@(test)
test_cli_config_help_and_usage_errors :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp_root, tmp_err := os.make_directory_temp("", "mimir-cli-cfg-help-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	// 1. Help texts: `mimir help config`, `mimir config --help`, and per-subcommand `--help`.
	{
		c := _run_capture({"help", "config"}, tmp_root, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c.stdout, "mimir config <status|diff|sync>"))
		testing.expect(t, strings.contains(c.stdout, "status"))
		testing.expect(t, strings.contains(c.stdout, "diff"))
		testing.expect(t, strings.contains(c.stdout, "sync"))
	}
	for sub in ([?]string{"", "status", "diff", "sync"}) {
		args: [3]string
		n := 0
		args[n] = "config"
		n += 1
		if len(sub) > 0 {
			args[n] = sub
			n += 1
		}
		args[n] = "--help"
		n += 1
		c := _run_capture(args[:n], tmp_root, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c.stdout, "usage: mimir config"))
	}

	// 2. Missing/unknown subcommand -> exit 2.
	{
		c := _run_capture({"config"}, tmp_root, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
	}
	{
		c := _run_capture({"config", "bogus"}, tmp_root, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
	}

	// 3. Mutually exclusive / dependent sync flags -> exit 2.
	{
		c := _run_capture({"config", "sync", "--reset", "--merge"}, tmp_root, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, strings.contains(c.stderr, "--reset"))
	}
	{
		c := _run_capture({"config", "sync", "--reset", "--required-only"}, tmp_root, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
	}
	{
		c := _run_capture({"config", "sync", "--required-only"}, tmp_root, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, strings.contains(c.stderr, "--merge"))
	}

	// 4. Missing mimir.toml -> exit 2 (mark .git so discovery stops inside tmp_root).
	_write_file(t, tmp_root, {".git", "HEAD"}, "ref: refs/heads/main\n", alloc)
	{
		c := _run_capture({"config", "status"}, tmp_root, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
	}

	// 5. Missing or invalid explicit `--template` -> exit 2.
	_write_file(t, tmp_root, {"mimir.toml"}, config.default_mimir_config_template(), alloc)
	{
		c := _run_capture({"config", "diff", "--template", "no-such-template.toml"}, tmp_root, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
	}
	_write_file(t, tmp_root, {"bad-tpl.toml"}, "[workspace]\nbogus_key = 1\n", alloc)
	{
		c := _run_capture({"config", "diff", "--template", "bad-tpl.toml"}, tmp_root, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, strings.contains(c.stderr, "failed strict validation"))
	}
}

@(test)
test_cli_config_status_diff_and_sync_e2e :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp_root, tmp_err := os.make_directory_temp("", "mimir-cli-cfg-e2e-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	// Template v2 is the canonical default template (includes explicit `[map]` defaults);
	// Template v1 simulates an older pre-`[map]` template so we test real v1 -> v2 upgrades!
	tpl_v2 := config.default_mimir_config_template()
	map_pos := strings.index(tpl_v2, "\n[map]")
	testing.expect(t, map_pos > 0, "default template must include [map]")
	tpl_v1 := tpl_v2[:map_pos]

	tpl_v1_path, _ := os.join_path({tmp_root, "tpl_v1.toml"}, alloc)
	defer delete(tpl_v1_path, alloc)
	testing.expect_value(t, os.write_entire_file(tpl_v1_path, tpl_v1), nil)

	tpl_v2_path, _ := os.join_path({tmp_root, "tpl_v2.toml"}, alloc)
	defer delete(tpl_v2_path, alloc)
	testing.expect_value(t, os.write_entire_file(tpl_v2_path, tpl_v2), nil)

	proj, _ := os.join_path({tmp_root, "proj"}, alloc)
	defer delete(proj, alloc)
	testing.expect_value(t, os.make_directory(proj), nil)
	_write_file(t, proj, {".git", "HEAD"}, "ref: refs/heads/main\n", alloc)

	// 1. Fresh `mimir init --template tpl_v1` -> `status` is immediately `up_to_date` (exit 0), `diff` exits 0, `sync` exits 0!
	{
		c_init := _run_capture({"init", "--template", tpl_v1_path}, proj, alloc)
		defer _capture_destroy(&c_init)
		testing.expect_value(t, c_init.code, Exit_Code.Ok)

		c_st := _run_capture({"config", "status", "--template", tpl_v1_path}, proj, alloc)
		defer _capture_destroy(&c_st)
		testing.expect_value(t, c_st.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c_st.stdout, "status=up_to_date"))
		testing.expect(t, strings.contains(c_st.stdout, "valid=true"))

		c_st_json := _run_capture({"config", "status", "--template", tpl_v1_path, "--json"}, proj, alloc)
		defer _capture_destroy(&c_st_json)
		testing.expect_value(t, c_st_json.code, Exit_Code.Ok)
		_expect_valid_jsonl(t, c_st_json.stdout, 1)
		testing.expect(t, strings.contains(c_st_json.stdout, `"status":"up_to_date"`))
		testing.expect(t, strings.contains(c_st_json.stdout, `"valid":true`))

		c_diff := _run_capture({"config", "diff", "--template", tpl_v1_path}, proj, alloc)
		defer _capture_destroy(&c_diff)
		testing.expect_value(t, c_diff.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c_diff.stdout, "no actionable config differences"))

		c_sync := _run_capture({"config", "sync", "--template", tpl_v1_path}, proj, alloc)
		defer _capture_destroy(&c_sync)
		testing.expect_value(t, c_sync.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c_sync.stdout, "already up to date"))
	}

	cfg_file, _ := os.join_path({proj, "mimir.toml"}, alloc)
	defer delete(cfg_file, alloc)

	// 2. Compare clean v1 project against v2 template -> `clean_outdated`, `--dry-run` non-mutating, `sync` upgrades 1:1!
	{
		before_bytes, b_err := os.read_entire_file(cfg_file, alloc)
		testing.expect_value(t, b_err, nil)
		defer delete(before_bytes, alloc)

		c_st := _run_capture({"config", "status", "--template", tpl_v2_path}, proj, alloc)
		defer _capture_destroy(&c_st)
		testing.expect_value(t, c_st.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c_st.stdout, "status=clean_outdated"))
		testing.expect(t, strings.contains(c_st.stdout, "missing_optional=3"))

		c_dry := _run_capture({"config", "sync", "--dry-run", "--template", tpl_v2_path}, proj, alloc)
		defer _capture_destroy(&c_dry)
		testing.expect_value(t, c_dry.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c_dry.stdout, "--- a/mimir.toml"))
		testing.expect(t, strings.contains(c_dry.stdout, "+[map]"))
		testing.expect(t, strings.contains(c_dry.stdout, "+[test]"))
		testing.expect(t, strings.contains(c_dry.stdout, "+[skill]"))

		after_dry, ad_err := os.read_entire_file(cfg_file, alloc)
		testing.expect_value(t, ad_err, nil)
		defer delete(after_dry, alloc)
		testing.expect_value(t, string(after_dry), string(before_bytes))

		c_up := _run_capture({"config", "sync", "--template", tpl_v2_path}, proj, alloc)
		defer _capture_destroy(&c_up)
		testing.expect_value(t, c_up.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c_up.stdout, "1:1 template upgrade"))

		c_st2 := _run_capture({"config", "status", "--template", tpl_v2_path}, proj, alloc)
		defer _capture_destroy(&c_st2)
		testing.expect_value(t, c_st2.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c_st2.stdout, "status=up_to_date"))
	}

	// 3. User-modified config with missing required key, missing optional [map], custom comments & [[overrides]]:
	//    - default `sync` REFUSES (exit 1)
	//    - `diff` + `diff --json` emits valid RFC 8259 JSONL with all categories
	//    - `--merge --dry-run` prints unified diff without modifying disk
	//    - `--merge --required-only` adds ONLY required keys, preserves comments & overrides, passes `validate`
	//    - `--merge` adds `[map]` before `[[overrides]]`, passes `validate`, and second `--merge` is a no-op!
	custom_cfg := "# mimir-template-sha256: 0000000000000000000000000000000000000000000000000000000000000000\n" +
		"# Project-owned header comment\n" +
		"[workspace]\n" +
		"include = [\"src/**\", \"lib/**\"] # custom include\n" +
		"ignore = [\".git/**\", \"node_modules/**\", \"dist/**\", \"build/**\"]\n" +
		"respect_gitignore = true\n" +
		"\n" +
		"[check]\n" +
		"tsconfig = \"tsconfig.json\"\n" +
		"svelte = true\n" +
		"astro = false\n" +
		"jsx = true\n" +
		"skip_lib_check = true\n" +
		"warnings_as_errors = false\n" +
		"\n" +
		"[fmt]\n" +
		"line_width = 120 # user custom width\n" +
		"indent_style = \"space\"\n" +
		"indent_width = 2\n" +
		"quotes = \"single\"\n" +
		"semicolons = \"always\"\n" +
		"trailing_commas = \"all\"\n" +
		"html_whitespace = \"css\"\n" +
		"import_order = \".mimir/fmt/import-order.toml\"\n" +
		"\n" +
		"[lint]\n" +
		"type_aware = true\n" +
		"typos = true\n" +
		"unused = true\n" +
		"entry_points = []\n" +
		"ignore_words = []\n" +
		"plugins = []\n" +
		"warnings_as_errors = false\n" +
		"\n" +
		"# Keep this override comment!\n" +
		"[[overrides]]\n" +
		"files = [\"**/*.test.ts\"]\n" +
		"[overrides.fmt]\n" +
		"line_width = 80\n"

	testing.expect_value(t, os.write_entire_file(cfg_file, custom_cfg), nil)

	// 3a. Default `sync` refuses modified file (exit 1) and does not touch disk.
	{
		c_ref := _run_capture({"config", "sync", "--template", tpl_v2_path}, proj, alloc)
		defer _capture_destroy(&c_ref)
		testing.expect_value(t, c_ref.code, Exit_Code.Diag_Error)
		testing.expect(t, strings.contains(c_ref.stderr, "mimir config diff"))
		testing.expect(t, strings.contains(c_ref.stderr, "--merge"))
		testing.expect(t, strings.contains(c_ref.stderr, "--reset"))

		c_ref_json := _run_capture({"config", "sync", "--json", "--template", tpl_v2_path}, proj, alloc)
		defer _capture_destroy(&c_ref_json)
		testing.expect_value(t, c_ref_json.code, Exit_Code.Diag_Error)
		_expect_valid_jsonl(t, c_ref_json.stdout, 1)
		testing.expect(t, strings.contains(c_ref_json.stdout, `"action":"refused"`))

		disk_bytes, r_err := os.read_entire_file(cfg_file, alloc)
		testing.expect_value(t, r_err, nil)
		defer delete(disk_bytes, alloc)
		testing.expect_value(t, string(disk_bytes), custom_cfg)
	}

	// 3b. `config diff` compact + strict RFC 8259 `--json` exits 1 and classifies all items cleanly.
	{
		c_d := _run_capture({"config", "diff", "--template", tpl_v2_path}, proj, alloc)
		defer _capture_destroy(&c_d)
		testing.expect_value(t, c_d.code, Exit_Code.Diag_Error)
		testing.expect(t, strings.contains(c_d.stdout, "missing_required:"))
		testing.expect(t, strings.contains(c_d.stdout, "workspace.threads"))
		testing.expect(t, strings.contains(c_d.stdout, "fmt.css_order"))
		testing.expect(t, strings.contains(c_d.stdout, "missing_optional:"))
		testing.expect(t, strings.contains(c_d.stdout, "[map]"))
		testing.expect(t, strings.contains(c_d.stdout, "customized:"))

		c_dj := _run_capture({"config", "diff", "--json", "--template", tpl_v2_path}, proj, alloc)
		defer _capture_destroy(&c_dj)
		testing.expect_value(t, c_dj.code, Exit_Code.Diag_Error)
		_expect_valid_jsonl(t, c_dj.stdout, 5)
		testing.expect(t, strings.contains(c_dj.stdout, `"category":"missing_required"`))
		testing.expect(t, strings.contains(c_dj.stdout, `"category":"missing_optional"`))
		testing.expect(t, strings.contains(c_dj.stdout, `"category":"customized"`))
	}

	// 3c. `--merge --dry-run` previews unified diff without modifying disk.
	{
		c_md := _run_capture({"config", "sync", "--merge", "--dry-run", "--template", tpl_v2_path}, proj, alloc)
		defer _capture_destroy(&c_md)
		testing.expect_value(t, c_md.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c_md.stdout, "--- a/mimir.toml"))
		testing.expect(t, strings.contains(c_md.stdout, "+threads = 0"))
		testing.expect(t, strings.contains(c_md.stdout, "+[map]"))

		c_mdj := _run_capture({"config", "sync", "--merge", "--dry-run", "--json", "--template", tpl_v2_path}, proj, alloc)
		defer _capture_destroy(&c_mdj)
		testing.expect_value(t, c_mdj.code, Exit_Code.Ok)
		_expect_valid_jsonl(t, c_mdj.stdout, 1)
		testing.expect(t, strings.contains(c_mdj.stdout, `"dry_run":true`))
		testing.expect(t, strings.contains(c_mdj.stdout, `"diff":`))

		disk_bytes, r_err := os.read_entire_file(cfg_file, alloc)
		testing.expect_value(t, r_err, nil)
		defer delete(disk_bytes, alloc)
		testing.expect_value(t, string(disk_bytes), custom_cfg)
	}

	// 3d. `--merge --required-only` writes ONLY missing required keys, skips [map], passes `mimir validate`!
	{
		c_req := _run_capture({"config", "sync", "--merge", "--required-only", "--template", tpl_v2_path}, proj, alloc)
		defer _capture_destroy(&c_req)
		testing.expect_value(t, c_req.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c_req.stdout, "2 key(s) and 0 section(s)"))

		disk_bytes, r_err := os.read_entire_file(cfg_file, alloc)
		testing.expect_value(t, r_err, nil)
		defer delete(disk_bytes, alloc)
		txt := string(disk_bytes)
		testing.expect(t, strings.contains(txt, "threads = 0"))
		testing.expect(t, strings.contains(txt, `css_order = ".mimir/fmt/css-order.toml"`))
		testing.expect(t, !strings.contains(txt, "[map]"), "--required-only must skip optional [map]")
		testing.expect(t, strings.contains(txt, "# Project-owned header comment"))
		testing.expect(t, strings.contains(txt, "line_width = 120 # user custom width"))
		testing.expect(t, strings.contains(txt, "# Keep this override comment!"))

		c_val := _run_capture({"validate"}, proj, alloc)
		defer _capture_destroy(&c_val)
		testing.expectf(t, c_val.code == .Ok, "mimir validate failed after --merge --required-only: out=%s err=%s", c_val.stdout, c_val.stderr)
	}

	// 3e. Full `--merge` now adds `workspace.cache_dir` plus `[lint.complexity]`, `[map]`, `[test]` (incl. `[test.e2e.chaos]`), and `[skill]` before `[[overrides]]`, passes `mimir validate`, and second `--merge` is a no-op!
	{
		c_full := _run_capture({"config", "sync", "--merge", "--template", tpl_v2_path}, proj, alloc)
		defer _capture_destroy(&c_full)
		testing.expect_value(t, c_full.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c_full.stdout, "1 key(s) and 4 section(s)"))

		after_full, r_err := os.read_entire_file(cfg_file, alloc)
		testing.expect_value(t, r_err, nil)
		defer delete(after_full, alloc)
		txt := string(after_full)
		testing.expect(t, strings.contains(txt, "[lint.complexity]"))
		testing.expect(t, strings.contains(txt, "[map]"))
		testing.expect(t, strings.contains(txt, "[test]"))
		testing.expect(t, strings.contains(txt, "[test.e2e.chaos]"))
		testing.expect(t, strings.contains(txt, "[skill]"))
		testing.expect(t, strings.index(txt, "[lint.complexity]") < strings.index(txt, "[map]"))
		testing.expect(t, strings.index(txt, "[map]") < strings.index(txt, "[test]"))
		testing.expect(t, strings.index(txt, "[test]") < strings.index(txt, "[skill]"))
		testing.expect(t, strings.index(txt, "[skill]") < strings.index(txt, "# Keep this override comment!"))

		c_val := _run_capture({"validate"}, proj, alloc)
		defer _capture_destroy(&c_val)
		testing.expect_value(t, c_val.code, Exit_Code.Ok)

		c_noop := _run_capture({"config", "sync", "--merge", "--template", tpl_v2_path}, proj, alloc)
		defer _capture_destroy(&c_noop)
		testing.expect_value(t, c_noop.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c_noop.stdout, "no missing keys or sections"))
	}

	// 4. `--merge` refuses to touch disk when config has unknown key or unknown lint rule.
	{
		broken_rule_cfg, br_err := strings.concatenate({tpl_v1, "\n\n[lint.rules]\n\"bogus/does-not-exist\" = \"error\"\n"}, alloc)
		testing.expect_value(t, br_err, mem.Allocator_Error.None)
		defer delete(broken_rule_cfg, alloc)
		testing.expect_value(t, os.write_entire_file(cfg_file, broken_rule_cfg), nil)

		c_st := _run_capture({"config", "status", "--template", tpl_v2_path}, proj, alloc)
		defer _capture_destroy(&c_st)
		testing.expect_value(t, c_st.code, Exit_Code.Diag_Error)
		testing.expect(t, strings.contains(c_st.stdout, "unknown=1"))

		c_bad := _run_capture({"config", "sync", "--merge", "--template", tpl_v2_path}, proj, alloc)
		defer _capture_destroy(&c_bad)
		testing.expect_value(t, c_bad.code, Exit_Code.Diag_Error)

		disk_after, r_err := os.read_entire_file(cfg_file, alloc)
		testing.expect_value(t, r_err, nil)
		defer delete(disk_after, alloc)
		testing.expect_value(t, string(disk_after), broken_rule_cfg)
	}

	// 5. `--reset --dry-run` previews without writing, and `--reset` restores clean stamped `up_to_date` template.
	{
		before_reset, _ := os.read_entire_file(cfg_file, alloc)
		defer delete(before_reset, alloc)

		c_rd := _run_capture({"config", "sync", "--reset", "--dry-run", "--template", tpl_v2_path}, proj, alloc)
		defer _capture_destroy(&c_rd)
		testing.expect_value(t, c_rd.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c_rd.stdout, "dry-run: would reset"))

		still_before, _ := os.read_entire_file(cfg_file, alloc)
		defer delete(still_before, alloc)
		testing.expect_value(t, string(still_before), string(before_reset))

		c_res := _run_capture({"config", "sync", "--reset", "--template", tpl_v2_path}, proj, alloc)
		defer _capture_destroy(&c_res)
		testing.expect_value(t, c_res.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c_res.stdout, "reset:"))

		c_st := _run_capture({"config", "status", "--template", tpl_v2_path}, proj, alloc)
		defer _capture_destroy(&c_st)
		testing.expect_value(t, c_st.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c_st.stdout, "status=up_to_date"))
	}
}

@(test)
test_cli_config_redteam_hardening_and_edge_cases :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp_root, tmp_err := os.make_directory_temp("", "mimir-cli-cfg-rt-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	tpl_base := config.default_mimir_config_template()
	tpl_path, _ := os.join_path({tmp_root, "tpl.toml"}, alloc)
	defer delete(tpl_path, alloc)
	testing.expect_value(t, os.write_entire_file(tpl_path, tpl_base), nil)

	// 1. Nested subdirectory `cwd` discovery (`proj/src/sub`) & explicit `--config <path>` across status/diff/sync.
	{
		proj, _ := os.join_path({tmp_root, "nested_proj"}, alloc)
		defer delete(proj, alloc)
		sub_dir, _ := os.join_path({proj, "src", "sub"}, alloc)
		defer delete(sub_dir, alloc)
		testing.expect_value(t, os.make_directory_all(sub_dir), nil)
		_write_file(t, proj, {".git", "HEAD"}, "ref: refs/heads/main\n", alloc)

		partial_cfg := `[workspace]
include = ["src/**"]
ignore = [".git/**", "node_modules/**", "dist/**", "build/**"]
respect_gitignore = true
`
		_write_file(t, proj, {"mimir.toml"}, partial_cfg, alloc)

		c_st := _run_capture({"config", "status", "--template", tpl_path}, sub_dir, alloc)
		defer _capture_destroy(&c_st)
		testing.expect_value(t, c_st.code, Exit_Code.Diag_Error)
		testing.expect(t, strings.contains(c_st.stdout, "missing_required=1"))

		c_diff := _run_capture({"config", "diff", "--template", tpl_path}, sub_dir, alloc)
		defer _capture_destroy(&c_diff)
		testing.expect_value(t, c_diff.code, Exit_Code.Diag_Error)
		testing.expect(t, strings.contains(c_diff.stdout, "workspace.threads"))

		c_sync := _run_capture({"config", "sync", "--merge", "--required-only", "--template", tpl_path}, sub_dir, alloc)
		defer _capture_destroy(&c_sync)
		testing.expect_value(t, c_sync.code, Exit_Code.Ok)

		// Explicit `--config` from a totally unrelated directory.
		other_dir, _ := os.join_path({tmp_root, "other"}, alloc)
		defer delete(other_dir, alloc)
		testing.expect_value(t, os.make_directory(other_dir), nil)
		explicit_cfg_path, _ := os.join_path({proj, "mimir.toml"}, alloc)
		defer delete(explicit_cfg_path, alloc)

		c_exp_st := _run_capture({"config", "status", "--config", explicit_cfg_path, "--template", tpl_path}, other_dir, alloc)
		defer _capture_destroy(&c_exp_st)
		testing.expect_value(t, c_exp_st.code, Exit_Code.Ok)

		c_exp_sync := _run_capture({"config", "sync", "--merge", "--config", explicit_cfg_path, "--template", tpl_path}, other_dir, alloc)
		defer _capture_destroy(&c_exp_sync)
		testing.expect_value(t, c_exp_sync.code, Exit_Code.Ok)

		c_exp_diff := _run_capture({"config", "diff", "--config", explicit_cfg_path, "--template", tpl_path}, other_dir, alloc)
		defer _capture_destroy(&c_exp_diff)
		testing.expect_value(t, c_exp_diff.code, Exit_Code.Ok)
	}

	// 2. CLI flag & argument edge cases across status/diff/sync -> exit 2.
	for sub in ([?]string{"status", "diff", "sync"}) {
		bad_cases := [5][3]string{
			{"config", sub, "--config"},
			{"config", sub, "--template"},
			{"config", sub, "--config="},
			{"config", sub, "--unknown-flag"},
			{"config", sub, "stray-positional"},
		}
		for &bc in bad_cases {
			c := _run_capture(bc[:], tmp_root, alloc)
			defer _capture_destroy(&c)
			testing.expectf(t, c.code == .Usage_Or_Config, "expected exit 2 for %v, got %v", bc, c.code)
		}
	}

	// 3. Semantically invalid mimir.toml -> `config diff` MUST exit 1 (both compact & `--json`)!
	{
		sem_dir, _ := os.join_path({tmp_root, "sem_invalid"}, alloc)
		defer delete(sem_dir, alloc)
		testing.expect_value(t, os.make_directory(sem_dir), nil)
		_write_file(t, sem_dir, {".git", "HEAD"}, "ref: refs/heads/main\n", alloc)

		invalid_cases := [5]string{
			"fmt = \"bad\"\n[workspace]\ninclude = [\"src/**\"]\nignore = []\nrespect_gitignore = true\nthreads = 0\n",
			"[workspace]\ninclude = [\"src/**\"]\nignore = []\nrespect_gitignore = true\nthreads = 0\n\n[fmt]\nline_width = 99999\nindent_style = \"space\"\nindent_width = 2\nquotes = \"double\"\nsemicolons = \"always\"\ntrailing_commas = \"all\"\nhtml_whitespace = \"css\"\nimport_order = \"\"\ncss_order = \"\"\n",
			"[workspace]\ninclude = [\"src/**\"]\nignore = []\nrespect_gitignore = true\nthreads = 0\n\n[fmt]\nline_width = 100\nindent_style = \"space\"\nindent_width = 2\nquotes = \"invalid\"\nsemicolons = \"always\"\ntrailing_commas = \"all\"\nhtml_whitespace = \"css\"\nimport_order = \"\"\ncss_order = \"\"\n",
			"overrides = 123\n[workspace]\ninclude = [\"src/**\"]\nignore = []\nrespect_gitignore = true\nthreads = 0\n",
			"[workspace]\ninclude = [\"src/**\"]\nignore = []\nrespect_gitignore = true\nthreads = 0\n\n[lint]\ntype_aware = true\ntypos = true\nunused = true\nentry_points = []\nignore_words = []\nplugins = []\nwarnings_as_errors = false\nrules = 123\n",
		}
		for src, idx in invalid_cases {
			_write_file(t, sem_dir, {"mimir.toml"}, src, alloc)

			c_d := _run_capture({"config", "diff", "--template", tpl_path}, sem_dir, alloc)
			defer _capture_destroy(&c_d)
			testing.expectf(t, c_d.code == .Diag_Error, "case %d: expected diff exit 1 on invalid config", idx)
			testing.expect(t, strings.contains(c_d.stdout, "valid=false"))

			c_dj := _run_capture({"config", "diff", "--json", "--template", tpl_path}, sem_dir, alloc)
			defer _capture_destroy(&c_dj)
			testing.expectf(t, c_dj.code == .Diag_Error, "case %d: expected diff --json exit 1 on invalid config", idx)
			_expect_valid_jsonl(t, c_dj.stdout, 1)
			testing.expect(t, strings.contains(c_dj.stdout, `"valid":false`))
		}
	}

	// 4. Oversized mimir.toml (> 1 MiB) -> exit 1 (`.Diag_Error`), never OOMs.
	{
		big_dir, _ := os.join_path({tmp_root, "big_cfg"}, alloc)
		defer delete(big_dir, alloc)
		testing.expect_value(t, os.make_directory(big_dir), nil)
		_write_file(t, big_dir, {".git", "HEAD"}, "ref: refs/heads/main\n", alloc)

		big_buf, b_err := make([]u8, config.MAX_CONFIG_FILE_BYTES + 128, alloc)
		testing.expect_value(t, b_err, mem.Allocator_Error.None)
		defer delete(big_buf, alloc)
		for &b in big_buf {
			b = '#'
		}
		big_path, _ := os.join_path({big_dir, "mimir.toml"}, alloc)
		defer delete(big_path, alloc)
		testing.expect_value(t, os.write_entire_file(big_path, big_buf), nil)

		c_big := _run_capture({"config", "status", "--template", tpl_path}, big_dir, alloc)
		defer _capture_destroy(&c_big)
		testing.expect_value(t, c_big.code, Exit_Code.Diag_Error)
		testing.expect(t, strings.contains(c_big.stderr, "1 MiB"))
	}

	// 5. Template with invalid lint rule is rejected by `--reset --template` (exit 2) without touching disk!
	{
		bad_tpl_dir, _ := os.join_path({tmp_root, "bad_tpl_rule"}, alloc)
		defer delete(bad_tpl_dir, alloc)
		testing.expect_value(t, os.make_directory(bad_tpl_dir), nil)
		_write_file(t, bad_tpl_dir, {".git", "HEAD"}, "ref: refs/heads/main\n", alloc)
		_write_file(t, bad_tpl_dir, {"mimir.toml"}, tpl_base, alloc)

		bad_tpl_src, cat_err := strings.concatenate({tpl_base, "\n\n[lint.rules]\n\"bogus/does-not-exist\" = \"error\"\n"}, alloc)
		testing.expect_value(t, cat_err, mem.Allocator_Error.None)
		defer delete(bad_tpl_src, alloc)
		_write_file(t, bad_tpl_dir, {"bad_tpl.toml"}, bad_tpl_src, alloc)

		c_rst := _run_capture({"config", "sync", "--reset", "--template", "bad_tpl.toml"}, bad_tpl_dir, alloc)
		defer _capture_destroy(&c_rst)
		testing.expect_value(t, c_rst.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, strings.contains(c_rst.stderr, "invalid lint rule"))

		cfg_p, _ := os.join_path({bad_tpl_dir, "mimir.toml"}, alloc)
		defer delete(cfg_p, alloc)
		still, _ := os.read_entire_file(cfg_p, alloc)
		defer delete(still, alloc)
		testing.expect_value(t, string(still), tpl_base)
	}

	// 6. Symlinked mimir.toml is preserved as a symlink on `sync --merge` and updates the real target!
	{
		sym_dir, _ := os.join_path({tmp_root, "sym_proj"}, alloc)
		defer delete(sym_dir, alloc)
		real_dir, _ := os.join_path({tmp_root, "sym_target_dir"}, alloc)
		defer delete(real_dir, alloc)
		testing.expect_value(t, os.make_directory(sym_dir), nil)
		testing.expect_value(t, os.make_directory(real_dir), nil)
		_write_file(t, sym_dir, {".git", "HEAD"}, "ref: refs/heads/main\n", alloc)

		real_cfg, _ := os.join_path({real_dir, "shared-mimir.toml"}, alloc)
		defer delete(real_cfg, alloc)
		testing.expect_value(t, os.write_entire_file(real_cfg, "[workspace]\ninclude = [\"src/**\"]\nignore = [\".git/**\"]\nrespect_gitignore = true\n"), nil)

		link_cfg, _ := os.join_path({sym_dir, "mimir.toml"}, alloc)
		defer delete(link_cfg, alloc)
		sym_err := os.symlink(real_cfg, link_cfg)
		testing.expect_value(t, sym_err, nil)

		c_sym := _run_capture({"config", "sync", "--merge", "--required-only", "--template", tpl_path}, sym_dir, alloc)
		defer _capture_destroy(&c_sym)
		testing.expectf(t, c_sym.code == .Ok, "symlink sync failed: err=%s", c_sym.stderr)

		// Verify symlink is STILL a symlink (NOT replaced by a regular file)!
		lfi, lst_err := os.stat_do_not_follow_links(link_cfg, alloc)
		testing.expect_value(t, lst_err, nil)
		defer os.file_info_delete(lfi, alloc)
		testing.expect_value(t, lfi.type, os.File_Type.Symlink)

		// Verify the real target received the merged `threads = 0`.
		target_bytes, r_err := os.read_entire_file(real_cfg, alloc)
		testing.expect_value(t, r_err, nil)
		defer delete(target_bytes, alloc)
		testing.expect(t, strings.contains(string(target_bytes), "threads = 0"))
	}

	// 7. Missing required key + unknown key combined -> `sync --merge` refuses to touch disk (exit 1).
	{
		combo_dir, _ := os.join_path({tmp_root, "combo_bad"}, alloc)
		defer delete(combo_dir, alloc)
		testing.expect_value(t, os.make_directory(combo_dir), nil)
		_write_file(t, combo_dir, {".git", "HEAD"}, "ref: refs/heads/main\n", alloc)
		combo_src := "[workspace]\ninclude = [\"src/**\"]\nignore = [\".git/**\"]\nrespect_gitignore = true\nobsolete_key = 1\n"
		_write_file(t, combo_dir, {"mimir.toml"}, combo_src, alloc)

		c_bad := _run_capture({"config", "sync", "--merge", "--required-only", "--template", tpl_path}, combo_dir, alloc)
		defer _capture_destroy(&c_bad)
		testing.expect_value(t, c_bad.code, Exit_Code.Diag_Error)

		cfg_p, _ := os.join_path({combo_dir, "mimir.toml"}, alloc)
		defer delete(cfg_p, alloc)
		disk, _ := os.read_entire_file(cfg_p, alloc)
		defer delete(disk, alloc)
		testing.expect_value(t, string(disk), combo_src)
	}

	// 8. Adversarial JSONL escaping (quotes, backslashes, tabs, newlines, control chars in paths/values/diffs).
	{
		adv_dir, _ := os.join_path({tmp_root, `dir"with\tab` + "\t" + `quotes`}, alloc)
		defer delete(adv_dir, alloc)
		testing.expect_value(t, os.make_directory(adv_dir), nil)
		_write_file(t, adv_dir, {".git", "HEAD"}, "ref: refs/heads/main\n", alloc)
		adv_cfg := "[workspace]\ninclude = [\"src/**\"]\nignore = [\".git/**\"]\nrespect_gitignore = true\n\n[lint]\ntype_aware = true\ntypos = true\nunused = true\nentry_points = []\nignore_words = [\"say\\\"hi\\\"\\t\\\\end\\u0007\"]\nplugins = []\nwarnings_as_errors = false\n"
		_write_file(t, adv_dir, {"mimir.toml"}, adv_cfg, alloc)

		c_st := _run_capture({"config", "status", "--json", "--template", tpl_path}, adv_dir, alloc)
		defer _capture_destroy(&c_st)
		_expect_valid_jsonl(t, c_st.stdout, 1)

		c_diff := _run_capture({"config", "diff", "--json", "--template", tpl_path}, adv_dir, alloc)
		defer _capture_destroy(&c_diff)
		_expect_valid_jsonl(t, c_diff.stdout, 3)

		c_dry := _run_capture({"config", "sync", "--merge", "--dry-run", "--json", "--template", tpl_path}, adv_dir, alloc)
		defer _capture_destroy(&c_dry)
		testing.expect_value(t, c_dry.code, Exit_Code.Ok)
		_expect_valid_jsonl(t, c_dry.stdout, 1)
	}

	// 9. CLI E2E: Template `[lint.rules]` round-trip (`diff` exit 1 -> `sync --merge` exit 0 -> `diff` exit 0 + idempotent)
	//    AND non-overridable keys in `[[overrides]]` reported as `unknown_or_deprecated`.
	{
		rt_dir, _ := os.join_path({tmp_root, "rules_rt"}, alloc)
		defer delete(rt_dir, alloc)
		testing.expect_value(t, os.make_directory(rt_dir), nil)
		_write_file(t, rt_dir, {".git", "HEAD"}, "ref: refs/heads/main\n", alloc)

		tpl_rules_src, cat_err := strings.concatenate({tpl_base, "\n\n[lint.rules]\n\"no-explicit-any\" = \"warn\"\n\"no-var\" = \"error\"\n"}, alloc)
		testing.expect_value(t, cat_err, mem.Allocator_Error.None)
		defer delete(tpl_rules_src, alloc)
		tpl_rules_path, _ := os.join_path({tmp_root, "tpl_rules.toml"}, alloc)
		defer delete(tpl_rules_path, alloc)
		testing.expect_value(t, os.write_entire_file(tpl_rules_path, tpl_rules_src), nil)

		_write_file(t, rt_dir, {"mimir.toml"}, tpl_base, alloc)

		c_d1 := _run_capture({"config", "diff", "--template", tpl_rules_path}, rt_dir, alloc)
		defer _capture_destroy(&c_d1)
		testing.expect_value(t, c_d1.code, Exit_Code.Diag_Error)
		testing.expect(t, strings.contains(c_d1.stdout, "lint.rules.no-explicit-any"))

		c_m1 := _run_capture({"config", "sync", "--merge", "--template", tpl_rules_path}, rt_dir, alloc)
		defer _capture_destroy(&c_m1)
		testing.expect_value(t, c_m1.code, Exit_Code.Ok)

		c_d2 := _run_capture({"config", "diff", "--template", tpl_rules_path}, rt_dir, alloc)
		defer _capture_destroy(&c_d2)
		testing.expect_value(t, c_d2.code, Exit_Code.Ok)

		c_m2 := _run_capture({"config", "sync", "--merge", "--template", tpl_rules_path}, rt_dir, alloc)
		defer _capture_destroy(&c_m2)
		testing.expect_value(t, c_m2.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c_m2.stdout, "no missing keys or sections"))

		// Non-overridable keys inside [[overrides]] -> `unknown_or_deprecated` + exit 1.
		ov_bad, ov_err := strings.concatenate({tpl_base, "\n\n[[overrides]]\nfiles = [\"src/**\"]\n[overrides.check]\ntsconfig = \"other.json\"\n[overrides.lint]\nunused = false\n"}, alloc)
		testing.expect_value(t, ov_err, mem.Allocator_Error.None)
		defer delete(ov_bad, alloc)
		_write_file(t, rt_dir, {"mimir.toml"}, ov_bad, alloc)

		c_ov := _run_capture({"config", "diff", "--template", tpl_path}, rt_dir, alloc)
		defer _capture_destroy(&c_ov)
		testing.expect_value(t, c_ov.code, Exit_Code.Diag_Error)
		testing.expect(t, strings.contains(c_ov.stdout, "unknown_or_deprecated:"))
		testing.expect(t, strings.contains(c_ov.stdout, "overrides.check.tsconfig"))
		testing.expect(t, strings.contains(c_ov.stdout, "overrides.lint.unused"))
	}
}


@(test)
test_cli_map_show_e2e_flags_budget_security_and_subdir :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp_root, tmp_err := os.make_directory_temp("", "mimir-cli-map-show-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	proj, _ := os.join_path({tmp_root, "proj"}, alloc)
	defer delete(proj, alloc)
	outside_file, _ := os.join_path({tmp_root, "outside.ts"}, alloc)
	defer delete(outside_file, alloc)
	testing.expect_value(t, os.write_entire_file(outside_file, "export function secret(): number { return 7; }\n"), nil)

	_write_file(t, proj, {".git", "HEAD"}, "ref: refs/heads/main\n", alloc)
	_write_file(t, proj, {"mimir.toml"}, `[workspace]
include = ["src/**"]
ignore = [".git/**"]
respect_gitignore = true
threads = 1
`, alloc)
	_write_file(t, proj, {"src", "lib", "types.ts"},
		"export type TaskPriority = \"low\" | \"medium\" | \"high\";\n" +
		"export interface TaskMeta {\n" +
		"  owner: string;\n" +
		"  priority: TaskPriority;\n" +
		"}\n",
		alloc,
	)
	_write_file(t, proj, {"src", "lib", "fmt.ts"},
		"export function capitalize(s: string): string {\n" +
		"  return s.slice(0, 1).toUpperCase() + s.slice(1);\n" +
		"}\n",
		alloc,
	)
	_write_file(t, proj, {"src", "lib", "tasks.ts"},
		"import { TaskPriority, TaskMeta } from \"./types\";\n" +
		"import { capitalize } from \"./fmt\";\n" +
		"\n" +
		"export function formatPriority(p: TaskPriority, m: TaskMeta): string {\n" +
		"  return capitalize(p) + \"@\" + m.owner;\n" +
		"}\n",
		alloc,
	)
	_write_file(t, proj, {"src", "app.ts"},
		"import { formatPriority } from \"./lib/tasks\";\n" +
		"export function renderBanner(): string {\n" +
		"  return formatPriority(\"high\", { owner: \"ops\", priority: \"high\" });\n" +
		"}\n",
		alloc,
	)
	_write_file(t, proj, {"src", "dup1.ts"}, "export function dupFn(): number { return 1; }\n", alloc)
	_write_file(t, proj, {"src", "dup2.ts"}, "export function dupFn(): number { return 2; }\n", alloc)

	// Create symlink inside `src/` escaping outside `project_root`.
	sym_escape, _ := os.join_path({proj, "src", "escape.ts"}, alloc)
	defer delete(sym_escape, alloc)
	testing.expect_value(t, os.symlink(outside_file, sym_escape), nil)

	// 1. Per-subcommand `--help` and `help map` mention `show`.
	{
		c_sh := _run_capture({"map", "show", "--help"}, proj, alloc)
		defer _capture_destroy(&c_sh)
		testing.expect_value(t, c_sh.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c_sh.stdout, "usage: mimir map show <target>"))
		testing.expect(t, strings.contains(c_sh.stdout, "--with-types"))
		testing.expect(t, strings.contains(c_sh.stdout, "--with-callers"))
		testing.expect(t, strings.contains(c_sh.stdout, "--budget"))

		c_hm := _run_capture({"help", "map"}, proj, alloc)
		defer _capture_destroy(&c_hm)
		testing.expect_value(t, c_hm.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c_hm.stdout, "show <target>"))
	}

	// 2. `--no-sync` before index exists -> exit 1.
	{
		c_ns := _run_capture({"map", "show", "src/lib/tasks.ts#formatPriority", "--no-sync"}, proj, alloc)
		defer _capture_destroy(&c_ns)
		testing.expect_value(t, c_ns.code, Exit_Code.Diag_Error)
		testing.expect(t, strings.contains(c_ns.stderr, "index not found"))
	}

	// 3. Full E2E `show <file#sym> --with-types --with-callers --json` -> strict RFC 8259 JSONL!
	{
		c_j := _run_capture({
			"map", "show", "src/lib/tasks.ts#formatPriority",
			"--with-types", "--with-callers", "--json",
		}, proj, alloc)
		defer _capture_destroy(&c_j)
		testing.expectf(t, c_j.code == .Ok, "show --json failed: stderr=%s", c_j.stderr)
		_expect_strict_jsonl(t, c_j.stdout, 6)
		testing.expect(t, strings.contains(c_j.stdout, `"type":"target","path":"src/lib/tasks.ts","qualname":"formatPriority"`))
		testing.expect(t, strings.contains(c_j.stdout, `"type":"context_type","path":"src/lib/types.ts","qualname":"TaskPriority"`))
		testing.expect(t, strings.contains(c_j.stdout, `"type":"context_type","path":"src/lib/types.ts","qualname":"TaskMeta"`))
		testing.expect(t, strings.contains(c_j.stdout, `"type":"context_callee","path":"src/lib/fmt.ts","qualname":"capitalize"`))
		testing.expect(t, strings.contains(c_j.stdout, `"type":"context_caller","path":"src/app.ts","qualname":"renderBanner"`))
		testing.expect(t, strings.contains(c_j.stdout, `"type":"caveats"`))
	}

	// 4. `--budget` enforcement in compact & `--json`.
	{
		c_bc := _run_capture({
			"map", "show", "src/lib/tasks.ts#formatPriority",
			"--with-types", "--with-callers", "--budget", "45",
		}, proj, alloc)
		defer _capture_destroy(&c_bc)
		testing.expect_value(t, c_bc.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c_bc.stdout, "=== src/lib/tasks.ts:4-6 [exported fn] formatPriority ==="))
		testing.expect(t, strings.contains(c_bc.stdout, "truncated: budget=45 tokens"))

		c_bj := _run_capture({
			"map", "show", "src/lib/tasks.ts#formatPriority",
			"--with-types", "--with-callers", "--budget=45", "--json",
		}, proj, alloc)
		defer _capture_destroy(&c_bj)
		testing.expect_value(t, c_bj.code, Exit_Code.Ok)
		_expect_strict_jsonl(t, c_bj.stdout, 3)
		testing.expect(t, strings.contains(c_bj.stdout, `"type":"truncated","budget":45,`))
	}

	// 5. Invalid `--budget` values, unknown flags, and missing target -> exit 2 (`.Usage_Or_Config`).
	{
		bad_budgets := [?][]string{
			{"map", "show", "formatPriority", "--budget", "0"},
			{"map", "show", "formatPriority", "--budget", "-5"},
			{"map", "show", "formatPriority", "--budget", "abc"},
			{"map", "show", "formatPriority", "--budget", "1000001"},
			{"map", "show", "formatPriority", "--budget", "999999999999999999999"},
			{"map", "show", "formatPriority", "--budget"},
			{"map", "show", "formatPriority", "--budget="},
			{"map", "show", "formatPriority", "--limit", "10"},
			{"map", "show"},
		}
		for argv in bad_budgets {
			c := _run_capture(argv, proj, alloc)
			defer _capture_destroy(&c)
			testing.expectf(t, c.code == .Usage_Or_Config, "expected exit 2 for %v, got %v (stderr=%s)", argv, c.code, c.stderr)
		}
	}

	// 6. Symlink escape & `..` traversal -> exit 2 (`.Usage_Or_Config`).
	{
		c_sym := _run_capture({"map", "show", "src/escape.ts#secret"}, proj, alloc)
		defer _capture_destroy(&c_sym)
		testing.expect_value(t, c_sym.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, strings.contains(c_sym.stderr, "escapes project root"))

		c_dot := _run_capture({"map", "show", "../outside.ts#secret"}, proj, alloc)
		defer _capture_destroy(&c_dot)
		testing.expect_value(t, c_dot.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, strings.contains(c_dot.stderr, "escapes project root"))
	}

	// 7. Subdirectory `cwd` resolves `tasks.ts#formatPriority` cleanly + `--no-sync` succeeds on existing index.
	{
		sub_cwd, _ := os.join_path({proj, "src", "lib"}, alloc)
		defer delete(sub_cwd, alloc)

		c_sub := _run_capture({"map", "show", "tasks.ts#formatPriority", "--with-types", "--no-sync"}, sub_cwd, alloc)
		defer _capture_destroy(&c_sub)
		testing.expectf(t, c_sub.code == .Ok, "subdir cwd show failed: stderr=%s", c_sub.stderr)
		testing.expect(t, strings.contains(c_sub.stdout, "=== src/lib/tasks.ts:4-6 [exported fn] formatPriority ==="))
		testing.expect(t, strings.contains(c_sub.stdout, "TaskPriority"))
	}

	// 8. Ambiguous bare target -> exit 1 + strict JSONL disambiguation on stderr.
	{
		c_amb := _run_capture({"map", "show", "dupFn", "--json"}, proj, alloc)
		defer _capture_destroy(&c_amb)
		testing.expect_value(t, c_amb.code, Exit_Code.Diag_Error)
		testing.expect_value(t, len(c_amb.stdout), 0)
		_expect_strict_jsonl(t, c_amb.stderr, 2)
		testing.expect(t, strings.contains(c_amb.stderr, `"type":"disambiguate","target":"src/dup1.ts#dupFn"`))
		testing.expect(t, strings.contains(c_amb.stderr, `"type":"disambiguate","target":"src/dup2.ts#dupFn"`))
	}

	// 9. CLI Gap 5: `mimir map -- show` (directory named `show`), `mimir map show -- -weird`, and NUL-byte rejection.
	{
		_write_file(t, proj, {"src", "show", "mod.ts"}, "export const inShowDir = 1;\n", alloc)

		// `mimir map -- src/show` routes to Overview (NOT `show` subcommand!).
		c_dir := _run_capture({"map", "--", "src/show"}, proj, alloc)
		defer _capture_destroy(&c_dir)
		testing.expectf(t, c_dir.code == .Ok, "map -- src/show failed: stderr=%s", c_dir.stderr)
		testing.expect(t, strings.contains(c_dir.stdout, "summary:"))

		// Also test exact literal `mimir map -- show` with a root-level `show/` dir.
		_write_file(t, proj, {"show", "entry.ts"}, "export const rootShowDir = 2;\n", alloc)
		c_root_show := _run_capture({"map", "--", "show"}, proj, alloc)
		defer _capture_destroy(&c_root_show)
		testing.expectf(t, c_root_show.code == .Ok, "map -- show failed: stderr=%s", c_root_show.stderr)
		testing.expect(t, strings.contains(c_root_show.stdout, "summary:"))

		// `mimir map show -- -weird` parses `-weird` as positional target (exit 1 Not_Found, NOT exit 2 unknown flag!).
		c_dash := _run_capture({"map", "show", "--", "-weird"}, proj, alloc)
		defer _capture_destroy(&c_dash)
		testing.expect_value(t, c_dash.code, Exit_Code.Diag_Error)
		testing.expect(t, strings.contains(c_dash.stderr, "target not found"))

		// NUL byte in target or flag rejected upfront with exit 2.
		nul_target := "src/app.ts\x00#renderBanner"
		c_nul := _run_capture({"map", "show", nul_target}, proj, alloc)
		defer _capture_destroy(&c_nul)
		testing.expect_value(t, c_nul.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, strings.contains(c_nul.stderr, "NUL"))
	}

	// 10. CLI Gap 6: Symlink swap under `--no-sync` with bare symbol target refuses to read outside file (exit 3).
	{
		_write_file(t, proj, {"src", "swap_cli.ts"}, "export function cliSwapFn(): string { return \"safe\"; }\n", alloc)
		c_sync := _run_capture({"map", "show", "cliSwapFn"}, proj, alloc)
		defer _capture_destroy(&c_sync)
		testing.expect_value(t, c_sync.code, Exit_Code.Ok)

		swap_abs, _ := os.join_path({proj, "src", "swap_cli.ts"}, alloc)
		defer delete(swap_abs, alloc)
		_ = os.remove(swap_abs)
		testing.expect_value(t, os.symlink(outside_file, swap_abs), nil)

		c_atk := _run_capture({"map", "show", "cliSwapFn", "--no-sync"}, proj, alloc)
		defer _capture_destroy(&c_atk)
		testing.expect_value(t, c_atk.code, Exit_Code.IO_Error)
		testing.expect(t, !strings.contains(c_atk.stdout, "secret"))
	}
}

@(test)
test_cli_schema_boundaries_and_lint_arch_guardrails :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp_root, tmp_err := os.make_directory_temp("", "mimir-cli-arch-e2e-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	// 1. `mimir schema boundaries` works standalone and documents `[[boundaries]]`.
	{
		c := _run_capture({"schema", "boundaries"}, tmp_root, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c.stdout, "[[boundaries]]"))
		testing.expect(t, strings.contains(c.stdout, "ignore_type_only"))
	}

	// 2. Full project with `lint.unused = false`, runtime cycle + boundary violation + type-only import.
	_write_file(t, tmp_root, {"mimir.toml"},
		"[workspace]\n" +
		"include = [\"src/**\"]\n" +
		"ignore = [\".git/**\", \"node_modules/**\"]\n" +
		"respect_gitignore = false\n" +
		"threads = 1\n\n" +
		"[lint]\n" +
		"type_aware = false\n" +
		"typos = false\n" +
		"unused = false\n" +
		"entry_points = []\n" +
		"ignore_words = []\n" +
		"plugins = []\n" +
		"warnings_as_errors = false\n\n" +
		"[[boundaries]]\n" +
		"name = \"ui-no-db\"\n" +
		"from = [\"src/ui/**\"]\n" +
		"deny = [\"src/db/**\"]\n",
		alloc,
	)
	_write_file(t, tmp_root, {"src", "a.ts"}, "import { b } from \"./b\";\nexport const a: number = b + 1;\n", alloc)
	_write_file(t, tmp_root, {"src", "b.ts"}, "import { a } from \"./a\";\nexport const b: number = a + 1;\n", alloc)
	_write_file(t, tmp_root, {"src", "ui", "Card.svelte"}, "<script lang=\"ts\">\n  import { query } from \"../db/client\";\n  const x = query();\n</script>\n<p>{x}</p>\n", alloc)
	_write_file(t, tmp_root, {"src", "db", "client.ts"}, "export function query(): number { return 1; }\n", alloc)

	// 2a. `mimir lint --only arch` catches both X17501 and X17502 even when `lint.unused = false`.
	{
		c := _run_capture({"lint", "--only", "arch"}, tmp_root, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Diag_Error)
		testing.expect(t, strings.contains(c.stdout, "X17501"))
		testing.expect(t, strings.contains(c.stdout, "src/a.ts -> src/b.ts -> src/a.ts"))
		testing.expect(t, strings.contains(c.stdout, "X17502"))
		testing.expect(t, strings.contains(c.stdout, "ui-no-db"))
		testing.expect(t, strings.contains(c.stdout, "src/ui/Card.svelte -> src/db/client.ts"))
	}

	// 2b. `mimir lint --no-arch` skips arch checks -> exit 0!
	{
		c := _run_capture({"lint", "--no-arch"}, tmp_root, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, !strings.contains(c.stdout, "X17501"))
		testing.expect(t, !strings.contains(c.stdout, "X17502"))
	}

	// 2c. CLI subset path filtering: `mimir lint src/ui/Card.svelte` flags boundary violation
	//     without leaking the unrelated cycle in `src/a.ts`!
	{
		c := _run_capture({"lint", "src/ui/Card.svelte"}, tmp_root, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Diag_Error)
		testing.expect(t, strings.contains(c.stdout, "X17502"))
		testing.expect(t, strings.contains(c.stdout, "src/ui/Card.svelte -> src/db/client.ts"))
		testing.expect(t, !strings.contains(c.stdout, "X17501"))
	}

	// 2d. Combined `unused = true` + `arch` shared single-parse run with `package.json` + `tsconfig.json`!
	_write_file(t, tmp_root, {"package.json"}, `{"name":"cli-arch-unused","main":"src/a.ts"}` + "\n", alloc)
	_write_file(t, tmp_root, {"tsconfig.json"}, `{"compilerOptions":{"baseUrl":".","paths":{"@/*":["./src/*"]}}}` + "\n", alloc)
	_write_file(t, tmp_root, {"src", "orphan.ts"}, "export const dead: number = 1;\n", alloc)
	_write_file(t, tmp_root, {"mimir.toml"},
		"[workspace]\n" +
		"include = [\"src/**\"]\n" +
		"ignore = [\".git/**\", \"node_modules/**\"]\n" +
		"respect_gitignore = false\n" +
		"threads = 1\n\n" +
		"[lint]\n" +
		"type_aware = false\n" +
		"typos = false\n" +
		"unused = true\n" +
		"entry_points = [\"src/a.ts\", \"src/ui/Card.svelte\"]\n" +
		"ignore_words = []\n" +
		"plugins = []\n" +
		"warnings_as_errors = false\n\n" +
		"[[boundaries]]\n" +
		"name = \"ui-no-db\"\n" +
		"from = [\"src/ui/**\"]\n" +
		"deny = [\"src/db/**\"]\n",
		alloc,
	)
	{
		c := _run_capture({"lint", "--only", "unused,arch"}, tmp_root, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Diag_Error)
		testing.expect(t, strings.contains(c.stdout, "X17001")) // unused/files on orphan.ts
		testing.expect(t, strings.contains(c.stdout, "X17501")) // arch/no-cycles on src/a.ts
		testing.expect(t, strings.contains(c.stdout, "X17502")) // arch/no-boundary-violation on Card.svelte
	}

	// 2e. `--no-unused --no-arch` skips both whole-project graph passes cleanly -> exit 0!
	{
		c := _run_capture({"lint", "--no-unused", "--no-arch"}, tmp_root, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, !strings.contains(c.stdout, "X17001"))
		testing.expect(t, !strings.contains(c.stdout, "X17501"))
		testing.expect(t, !strings.contains(c.stdout, "X17502"))
	}
}

// =============================================================================
// `mimir verify` E2E Tests
// =============================================================================

@(private = "file")
_verify_test_mimir_toml :: proc(include_unused: bool) -> string {
	if include_unused {
		return `[workspace]
include = ["src/**"]
ignore = [".git/**", "node_modules/**", "dist/**"]
respect_gitignore = true
threads = 1

[check]
tsconfig = "tsconfig.json"
svelte = false
astro = false
jsx = false
skip_lib_check = true
warnings_as_errors = false

[fmt]
line_width = 100
indent_style = "space"
indent_width = 2
quotes = "double"
semicolons = "always"
trailing_commas = "all"
html_whitespace = "css"
import_order = ""
css_order = ""

[lint]
type_aware = false
typos = false
unused = true
entry_points = ["src/app.ts", "src/index.ts", "src/unrelated.ts"]
ignore_words = []
plugins = []
warnings_as_errors = false

[map]
include_locals = false
max_file_size = 4194304
test_patterns = ["**/*.test.*"]
entry_points = ["src/app.ts"]
`
	}
	return `[workspace]
include = ["src/**"]
ignore = [".git/**", "node_modules/**", "dist/**"]
respect_gitignore = true
threads = 1

[check]
tsconfig = "tsconfig.json"
svelte = false
astro = false
jsx = false
skip_lib_check = true
warnings_as_errors = false

[fmt]
line_width = 100
indent_style = "space"
indent_width = 2
quotes = "double"
semicolons = "always"
trailing_commas = "all"
html_whitespace = "css"
import_order = ""
css_order = ""

[lint]
type_aware = false
typos = false
unused = false
entry_points = []
ignore_words = []
plugins = []
warnings_as_errors = false
`
}

@(private = "file")
_run_git_cmd :: proc(t: ^testing.T, dir: string, argv: []string, alloc: mem.Allocator) {
	state, out, err_b, err := os.process_exec(os.Process_Desc{
		working_dir = dir,
		command     = argv,
	}, alloc)
	defer delete(out, alloc)
	defer delete(err_b, alloc)
	testing.expectf(t, err == nil, "git exec failed: %v", err)
	testing.expectf(t, state.exited && state.exit_code == 0, "git %v exited %d: %s %s", argv, state.exit_code, string(out), string(err_b))
}

@(private = "file", require_results)
_count_lines_containing :: proc(s: string, needle: string) -> int {
	count := 0
	start := 0
	for i := 0; i <= len(s); i += 1 {
		if i < len(s) && s[i] != '\n' {
			continue
		}
		line := s[start:i]
		start = i + 1
		if len(line) > 0 && strings.contains(line, needle) {
			count += 1
		}
	}
	return count
}

@(private = "file", require_results)
_last_non_empty_line :: proc(s: string) -> string {
	last := ""
	start := 0
	for i := 0; i <= len(s); i += 1 {
		if i < len(s) && s[i] != '\n' {
			continue
		}
		line := s[start:i]
		start = i + 1
		if len(line) > 0 && line[len(line) - 1] == '\r' {
			line = line[:len(line) - 1]
		}
		if len(line) > 0 {
			last = line
		}
	}
	return last
}

@(test)
test_verify_flags_and_config_validation :: proc(t: ^testing.T) {
	alloc := context.allocator

	tmp_root, mk_err := os.make_directory_temp("", "mimir-verify-flags-*", alloc)
	testing.expect_value(t, mk_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	proj_dir, _ := os.join_path({tmp_root, "proj"}, alloc)
	defer delete(proj_dir, alloc)
	testing.expect_value(t, os.make_directory(proj_dir), nil)

	_write_file(t, proj_dir, {"mimir.toml"}, _verify_test_mimir_toml(false), alloc)
	_write_file(t, proj_dir, {"tsconfig.json"}, `{"compilerOptions":{"strict":true}}` + "\n", alloc)
	_write_file(t, proj_dir, {"src", "a.ts"}, "export const a: number = 1;\n", alloc)
	_write_file(t, tmp_root, {"outside.ts"}, "export const out: number = 1;\n", alloc)

	// 1. Help on stdout -> exit 0.
	{
		c := _run_capture({"verify", "--help"}, proj_dir, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c.stdout, "usage: mimir verify"))
		testing.expect_value(t, len(c.stderr), 0)
	}

	// 2. --base without --changed -> exit 2.
	{
		c := _run_capture({"verify", "--base", "main"}, proj_dir, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, strings.contains(c.stderr, "'--base' requires '--changed'"))
	}

	// 3. --base starting with '-' (git flag injection guard) -> exit 2.
	for bad_base in ([?]string{"--evil", "-n", "--exec=id"}) {
		c := _run_capture({"verify", "--changed", "--base", bad_base}, proj_dir, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, strings.contains(c.stderr, "must not start with '-'"))
	}
	{
		c := _run_capture({"verify", "--changed", "--base=--evil"}, proj_dir, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, strings.contains(c.stderr, "must not start with '-'"))
	}

	// 4. --changed combined with positional path -> exit 2.
	{
		c := _run_capture({"verify", "--changed", "src/a.ts"}, proj_dir, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, strings.contains(c.stderr, "cannot be combined with positional paths"))
	}

	// 5. All three --no-fmt --no-check --no-lint -> exit 2.
	{
		c := _run_capture({"verify", "--no-fmt", "--no-check", "--no-lint"}, proj_dir, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, strings.contains(c.stderr, "nothing to verify"))
	}

	// 6. --fix and --fix-unsafe mutually exclusive -> exit 2.
	{
		c := _run_capture({"verify", "--fix", "--fix-unsafe"}, proj_dir, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, strings.contains(c.stderr, "cannot be combined"))
	}

	// 7. Unknown flag & NUL byte rejection -> exit 2.
	{
		c := _run_capture({"verify", "--bogus"}, proj_dir, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, strings.contains(c.stderr, "unknown flag"))
	}
	{
		nul_arg := "src/a.ts\x00evil"
		c := _run_capture({"verify", nul_arg}, proj_dir, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, strings.contains(c.stderr, "NUL"))
	}

	// 8. Path escape (both `..` and symlink pointing outside project_root) -> exit 2.
	{
		c := _run_capture({"verify", "../outside.ts"}, proj_dir, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, strings.contains(c.stderr, "escapes project root"))
	}
	{
		outside_abs, _ := os.join_path({tmp_root, "outside.ts"}, alloc)
		defer delete(outside_abs, alloc)
		escape_link, _ := os.join_path({proj_dir, "src", "escape_link.ts"}, alloc)
		defer delete(escape_link, alloc)
		testing.expect_value(t, os.symlink(outside_abs, escape_link), nil)

		c := _run_capture({"verify", "src/escape_link.ts"}, proj_dir, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, strings.contains(c.stderr, "escapes project root"))
		_ = os.remove(escape_link)
	}

	// 9. Config with none of [fmt]/[check]/[lint] -> exit 2.
	{
		empty_cfg_dir, _ := os.join_path({tmp_root, "no_tools"}, alloc)
		defer delete(empty_cfg_dir, alloc)
		testing.expect_value(t, os.make_directory(empty_cfg_dir), nil)
		_write_file(t, empty_cfg_dir, {"mimir.toml"}, "[workspace]\ninclude = [\"src/**\"]\nignore = []\nrespect_gitignore = true\nthreads = 1\n", alloc)

		c := _run_capture({"verify"}, empty_cfg_dir, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, strings.contains(c.stderr, "none of [fmt], [check], or [lint]"))
	}

	// 10. --changed outside a git repository -> exit 2.
	{
		c := _run_capture({"verify", "--changed"}, proj_dir, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, strings.contains(c.stderr, "git repository"))
	}
}

@(test)
test_verify_clean_and_multi_phase_dedup :: proc(t: ^testing.T) {
	alloc := context.allocator

	tmp_dir, mk_err := os.make_directory_temp("", "mimir-verify-dedup-*", alloc)
	testing.expect_value(t, mk_err, nil)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	_write_file(t, tmp_dir, {".git", "HEAD"}, "ref: refs/heads/main\n", alloc)
	_write_file(t, tmp_dir, {"mimir.toml"}, _verify_test_mimir_toml(false), alloc)
	_write_file(t, tmp_dir, {"tsconfig.json"}, `{"compilerOptions":{"strict":true}}` + "\n", alloc)
	_write_file(t, tmp_dir, {"src", "clean.ts"}, "export function add(a: number, b: number): number {\n  return a + b;\n}\n", alloc)

	// 1. Clean project -> exit 0 in both compact and strict JSONL mode.
	{
		c := _run_capture({"verify"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "expected clean verify ok, got %v out=%s err=%s", c.code, c.stdout, c.stderr)
		testing.expect(t, strings.contains(c.stdout, "ok: verify passed (scope=full, fmt=0, check=0, lint=0)"))
		testing.expect_value(t, len(c.stderr), 0)
	}
	{
		c := _run_capture({"verify", "--json"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		_expect_valid_jsonl(t, c.stdout, 1)

		var_arena: arena.Arena
		testing.expect_value(t, arena.init(&var_arena, {mode = .Growing_VM, reserve_size = 64 * mem.Kilobyte}), nil)
		defer arena.destroy(&var_arena)
		line := _last_non_empty_line(c.stdout)
		sf, _ := source.from_string(sp.SOURCE_ID_FIRST, "summary.jsonl", line, {})
		parsed := json.parse(&var_arena, &sf)
		testing.expect(t, !parsed.has_errors && parsed.doc != nil && parsed.doc.has_root)
		obj, ok_obj := json.value_object(&parsed.doc.root)
		testing.expect(t, ok_obj)
		typ, _ := json.object_get_string(obj, "type")
		ok_val, _ := json.object_get_bool(obj, "ok")
		scope_val, _ := json.object_get_string(obj, "scope")
		esc_val, _ := json.object_get_bool(obj, "escalated")
		testing.expect_value(t, typ, "verify_summary")
		testing.expect_value(t, ok_val, true)
		testing.expect_value(t, scope_val, "full")
		testing.expect_value(t, esc_val, false)
	}

	// 2. Introduce unformatted file + type error + lint error/warning + syntax error (seen by all 3 phases!).
	_write_file(t, tmp_dir, {"src", "unfmt.ts"}, "export const u:number=1\n", alloc)
	_write_file(t, tmp_dir, {"src", "type_err.ts"}, "export const bad: number = \"oops\";\n", alloc)
	_write_file(t, tmp_dir, {"src", "lint_err.ts"}, "export function f(flag: boolean): number {\n  if (flag) {\n    throw Error(\"boom\");\n  }\n  let v = 1;\n  return v;\n}\n", alloc)
	_write_file(t, tmp_dir, {"src", "syntax_err.ts"}, "export const broken = ;\n", alloc)

	// Compact mode: reports all 3 phases, exits 1, and reports syntax_err.ts ONLY ONCE!
	{
		c := _run_capture({"verify"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Diag_Error)
		testing.expect(t, strings.contains(c.stdout, "src/unfmt.ts"))
		testing.expect(t, strings.contains(c.stdout, "F6006"))
		testing.expect(t, strings.contains(c.stdout, "src/type_err.ts"))
		testing.expect(t, strings.contains(c.stdout, "T3131"))
		testing.expect(t, strings.contains(c.stdout, "src/lint_err.ts"))
		testing.expect(t, strings.contains(c.stdout, "throw-new-error"))
		testing.expect(t, strings.contains(c.stdout, "prefer-const"))
		testing.expect(t, strings.contains(c.stdout, "verify failed (scope=full"))

		syntax_lines := _count_lines_containing(c.stdout, "src/syntax_err.ts")
		testing.expectf(t, syntax_lines == 1, "expected src/syntax_err.ts to be deduplicated to 1 line, got %d:\n%s", syntax_lines, c.stdout)
	}

	// JSON mode: strict RFC 8259 JSONL, deduplicated syntax_err.ts, and accurate verify_summary.
	{
		c := _run_capture({"verify", "--json"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Diag_Error)
		_expect_valid_jsonl(t, c.stdout, 6)

		syntax_lines := _count_lines_containing(c.stdout, "src/syntax_err.ts")
		testing.expectf(t, syntax_lines == 1, "expected src/syntax_err.ts JSONL dedup == 1, got %d:\n%s", syntax_lines, c.stdout)

		var_arena: arena.Arena
		testing.expect_value(t, arena.init(&var_arena, {mode = .Growing_VM, reserve_size = 64 * mem.Kilobyte}), nil)
		defer arena.destroy(&var_arena)
		line := _last_non_empty_line(c.stdout)
		sf, _ := source.from_string(sp.SOURCE_ID_FIRST, "summary.jsonl", line, {})
		parsed := json.parse(&var_arena, &sf)
		testing.expect(t, !parsed.has_errors && parsed.doc != nil && parsed.doc.has_root)
		obj, ok_obj := json.value_object(&parsed.doc.root)
		testing.expect(t, ok_obj)
		ok_val, _ := json.object_get_bool(obj, "ok")
		fmt_u, _ := json.object_get_int(obj, "fmt_unformatted")
		chk_e, _ := json.object_get_int(obj, "check_errors")
		lnt_e, _ := json.object_get_int(obj, "lint_errors")
		lnt_w, _ := json.object_get_int(obj, "lint_warnings")
		testing.expect_value(t, ok_val, false)
		testing.expect_value(t, fmt_u, i64(1))
		testing.expectf(t, chk_e >= 2, "expected check_errors >= 2 (type_err + deduped syntax_err), got %d", chk_e)
		testing.expectf(t, lnt_e >= 1, "expected lint_errors >= 1, got %d", lnt_e)
		testing.expectf(t, lnt_w >= 1, "expected lint_warnings >= 1, got %d", lnt_w)
	}

	// Selective --no-fmt --no-check skips fmt & check cleanly (only lint runs on src/lint_err.ts).
	{
		c := _run_capture({"verify", "--no-fmt", "--no-check", "src/lint_err.ts"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Diag_Error)
		testing.expect(t, strings.contains(c.stdout, "throw-new-error"))
		testing.expect(t, !strings.contains(c.stdout, "F6006"))
		testing.expect(t, !strings.contains(c.stdout, "T3131"))
	}
}

@(test)
test_verify_fix_phase_ordering :: proc(t: ^testing.T) {
	alloc := context.allocator

	tmp_dir, mk_err := os.make_directory_temp("", "mimir-verify-fix-*", alloc)
	testing.expect_value(t, mk_err, nil)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	_write_file(t, tmp_dir, {".git", "HEAD"}, "ref: refs/heads/main\n", alloc)
	_write_file(t, tmp_dir, {"mimir.toml"}, _verify_test_mimir_toml(false), alloc)
	_write_file(t, tmp_dir, {"tsconfig.json"}, `{"compilerOptions":{"strict":true}}` + "\n", alloc)
	// Both safe-fixable lint issue (`prefer-const`) AND formatting issues (spacing/semicolon/linebreaks).
	_write_file(t, tmp_dir, {"src", "app.ts"}, "export function compute():number{let answer=42;return answer}\n", alloc)

	// 1. Without --fix -> fails on both fmt and lint.
	{
		c := _run_capture({"verify"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Diag_Error)
		testing.expect(t, strings.contains(c.stdout, "F6006"))
		testing.expect(t, strings.contains(c.stdout, "prefer-const"))
	}

	// 2. With --fix -> runs lint --fix FIRST, then fmt --write, then re-verifies cleanly -> exit 0!
	{
		c := _run_capture({"verify", "--fix", "--json"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "expected verify --fix ok, got %v out=%s err=%s", c.code, c.stdout, c.stderr)
		_expect_valid_jsonl(t, c.stdout, 1)

		var_arena: arena.Arena
		testing.expect_value(t, arena.init(&var_arena, {mode = .Growing_VM, reserve_size = 64 * mem.Kilobyte}), nil)
		defer arena.destroy(&var_arena)
		line := _last_non_empty_line(c.stdout)
		sf, _ := source.from_string(sp.SOURCE_ID_FIRST, "summary.jsonl", line, {})
		parsed := json.parse(&var_arena, &sf)
		testing.expect(t, !parsed.has_errors && parsed.doc != nil && parsed.doc.has_root)
		obj, ok_obj := json.value_object(&parsed.doc.root)
		testing.expect(t, ok_obj)
		ok_val, _ := json.object_get_bool(obj, "ok")
		fixed_lint, _ := json.object_get_int(obj, "fixed_lint")
		fixed_fmt, _ := json.object_get_int(obj, "fixed_fmt")
		fmt_u, _ := json.object_get_int(obj, "fmt_unformatted")
		chk_e, _ := json.object_get_int(obj, "check_errors")
		lnt_e, _ := json.object_get_int(obj, "lint_errors")
		testing.expect_value(t, ok_val, true)
		testing.expect_value(t, fixed_lint, i64(1))
		testing.expect_value(t, fixed_fmt, i64(1))
		testing.expect_value(t, fmt_u, i64(0))
		testing.expect_value(t, chk_e, i64(0))
		testing.expect_value(t, lnt_e, i64(0))
	}

	// Verify final on-disk content is both lint-fixed (`const`) and formatted cleanly!
	{
		app_path, _ := os.join_path({tmp_dir, "src", "app.ts"}, alloc)
		defer delete(app_path, alloc)
		disk, r_err := os.read_entire_file(app_path, alloc)
		testing.expect_value(t, r_err, nil)
		defer delete(disk, alloc)
		testing.expect(t, strings.contains(string(disk), "const answer = 42;"))
		testing.expect(t, !strings.contains(string(disk), "let answer"))
	}

	// 3. Subsequent `mimir verify` passes with 0 errors and 0 fixes needed!
	{
		c := _run_capture({"verify"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c.stdout, "ok: verify passed (scope=full, fmt=0, check=0, lint=0)"))
	}
}

@(test)
test_verify_changed_git_blast_radius_and_escalation :: proc(t: ^testing.T) {
	alloc := context.allocator

	tmp_dir, mk_err := os.make_directory_temp("", "mimir-verify-git-*", alloc)
	testing.expect_value(t, mk_err, nil)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	// Initialize real temp git repository.
	_run_git_cmd(t, tmp_dir, {"git", "init", "-q"}, alloc)
	_run_git_cmd(t, tmp_dir, {"git", "config", "user.email", "test@mimir.dev"}, alloc)
	_run_git_cmd(t, tmp_dir, {"git", "config", "user.name", "Mimir Test"}, alloc)
	_run_git_cmd(t, tmp_dir, {"git", "config", "commit.gpgsign", "false"}, alloc)

	_write_file(t, tmp_dir, {"mimir.toml"}, _verify_test_mimir_toml(true), alloc)
	_write_file(t, tmp_dir, {"tsconfig.json"}, `{"compilerOptions":{"strict":true}}` + "\n", alloc)
	_write_file(t, tmp_dir, {"src", "lib", "math.ts"}, "export function add(a: number, b: number): number {\n  return a + b;\n}\n", alloc)
	_write_file(t, tmp_dir, {"src", "app.ts"}, "import { add } from \"./lib/math\";\n\nexport const total: number = add(1, 2);\n", alloc)
	// Pre-existing unrelated broken file — must NOT be scanned by `--changed` unless escalated!
	_write_file(t, tmp_dir, {"src", "unrelated.ts"}, "export const brokenUnrelated: number = \"bad\";\n", alloc)

	_run_git_cmd(t, tmp_dir, {"git", "add", "."}, alloc)
	_run_git_cmd(t, tmp_dir, {"git", "commit", "-q", "-m", "initial"}, alloc)

	// 1. Clean working tree -> 0 files verified, exit 0!
	{
		c := _run_capture({"verify", "--changed"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "expected clean --changed ok, got %v out=%s err=%s", c.code, c.stdout, c.stderr)
		testing.expect(t, strings.contains(c.stdout, "ok: verify passed (scope=changed, 0 files)"))
	}
	{
		c := _run_capture({"verify", "--changed", "--json"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		_expect_valid_jsonl(t, c.stdout, 1)
		testing.expect(t, strings.contains(c.stdout, `"scope":"changed"`))
		testing.expect(t, strings.contains(c.stdout, `"changed_files":0`))
	}

	// 2. Edit src/lib/math.ts (breaking return type -> string):
	//    `--changed` expands blast radius via `mimir map` to catch broken caller in `src/app.ts`
	//    WITHOUT scanning `src/unrelated.ts`!
	_write_file(t, tmp_dir, {"src", "lib", "math.ts"}, "export function add(a: number, b: number): string {\n  return String(a + b);\n}\n", alloc)

	{
		c := _run_capture({"verify", "--changed"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Diag_Error)
		testing.expect(t, strings.contains(c.stdout, "src/app.ts"))
		testing.expect(t, strings.contains(c.stdout, "T3131"))
		testing.expect(t, !strings.contains(c.stdout, "src/unrelated.ts"))
		testing.expect(t, strings.contains(c.stdout, "scope=changed (1 changed + 1 impacted)"))
		testing.expect(t, strings.contains(c.stdout, "unused=skipped"))
	}
	{
		c := _run_capture({"verify", "--changed", "--json"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Diag_Error)
		_expect_valid_jsonl(t, c.stdout, 2)
		testing.expect(t, !strings.contains(c.stdout, "src/unrelated.ts"))

		var_arena: arena.Arena
		testing.expect_value(t, arena.init(&var_arena, {mode = .Growing_VM, reserve_size = 64 * mem.Kilobyte}), nil)
		defer arena.destroy(&var_arena)
		line := _last_non_empty_line(c.stdout)
		sf, _ := source.from_string(sp.SOURCE_ID_FIRST, "summary.jsonl", line, {})
		parsed := json.parse(&var_arena, &sf)
		testing.expect(t, !parsed.has_errors && parsed.doc != nil && parsed.doc.has_root)
		obj, ok_obj := json.value_object(&parsed.doc.root)
		testing.expect(t, ok_obj)
		ok_val, _ := json.object_get_bool(obj, "ok")
		scope_val, _ := json.object_get_string(obj, "scope")
		esc_val, _ := json.object_get_bool(obj, "escalated")
		chg_n, _ := json.object_get_int(obj, "changed_files")
		imp_n, _ := json.object_get_int(obj, "impacted_files")
		chk_e, _ := json.object_get_int(obj, "check_errors")
		un_skip, _ := json.object_get_bool(obj, "unused_skipped")
		testing.expect_value(t, ok_val, false)
		testing.expect_value(t, scope_val, "changed")
		testing.expect_value(t, esc_val, false)
		testing.expect_value(t, chg_n, i64(1))
		testing.expect_value(t, imp_n, i64(1))
		testing.expect_value(t, chk_e, i64(1))
		testing.expect_value(t, un_skip, true)
	}

	// 3. Commit the change, verify `--changed --base HEAD~1` picks up committed diff + blast radius!
	_run_git_cmd(t, tmp_dir, {"git", "add", "src/lib/math.ts"}, alloc)
	_run_git_cmd(t, tmp_dir, {"git", "commit", "-q", "-m", "break math"}, alloc)

	{
		c_clean := _run_capture({"verify", "--changed"}, tmp_dir, alloc)
		defer _capture_destroy(&c_clean)
		testing.expect_value(t, c_clean.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c_clean.stdout, "0 files"))

		c_base := _run_capture({"verify", "--changed", "--base", "HEAD~1", "--json"}, tmp_dir, alloc)
		defer _capture_destroy(&c_base)
		testing.expect_value(t, c_base.code, Exit_Code.Diag_Error)
		testing.expect(t, strings.contains(c_base.stdout, "src/app.ts"))
		testing.expect(t, !strings.contains(c_base.stdout, "src/unrelated.ts"))
	}

	// 4. Edit `tsconfig.json` -> automatically escalates to `scope=full` (`"escalated":true`)
	//    and catches `src/unrelated.ts`!
	_write_file(t, tmp_dir, {"src", "lib", "math.ts"}, "export function add(a: number, b: number): number {\n  return a + b;\n}\n", alloc)
	_run_git_cmd(t, tmp_dir, {"git", "add", "src/lib/math.ts"}, alloc)
	_run_git_cmd(t, tmp_dir, {"git", "commit", "-q", "-m", "restore math"}, alloc)
	_write_file(t, tmp_dir, {"tsconfig.json"}, `{"compilerOptions":{"strict":true,"noEmit":true}}` + "\n", alloc)

	{
		c_cmp := _run_capture({"verify", "--changed"}, tmp_dir, alloc)
		defer _capture_destroy(&c_cmp)
		testing.expect_value(t, c_cmp.code, Exit_Code.Diag_Error)
		testing.expect(t, strings.contains(c_cmp.stdout, "escalated=true (reason: config/manifest changed)"))
		testing.expect(t, strings.contains(c_cmp.stdout, "src/unrelated.ts"))
	}
	{
		c_js := _run_capture({"verify", "--changed", "--json"}, tmp_dir, alloc)
		defer _capture_destroy(&c_js)
		testing.expect_value(t, c_js.code, Exit_Code.Diag_Error)
		_expect_valid_jsonl(t, c_js.stdout, 2)
		testing.expect(t, strings.contains(c_js.stdout, "src/unrelated.ts"))

		var_arena: arena.Arena
		testing.expect_value(t, arena.init(&var_arena, {mode = .Growing_VM, reserve_size = 64 * mem.Kilobyte}), nil)
		defer arena.destroy(&var_arena)
		line := _last_non_empty_line(c_js.stdout)
		sf, _ := source.from_string(sp.SOURCE_ID_FIRST, "summary.jsonl", line, {})
		parsed := json.parse(&var_arena, &sf)
		testing.expect(t, !parsed.has_errors && parsed.doc != nil && parsed.doc.has_root)
		obj, ok_obj := json.value_object(&parsed.doc.root)
		testing.expect(t, ok_obj)
		scope_val, _ := json.object_get_string(obj, "scope")
		esc_val, _ := json.object_get_bool(obj, "escalated")
		un_skip, _ := json.object_get_bool(obj, "unused_skipped")
		testing.expect_value(t, scope_val, "full")
		testing.expect_value(t, esc_val, true)
		testing.expect_value(t, un_skip, false)
	}
}

@(test)
test_verify_monorepo_subdir_and_diff_relative :: proc(t: ^testing.T) {
	alloc := context.allocator

	tmp_dir, mk_err := os.make_directory_temp("", "mimir-verify-mono-*", alloc)
	testing.expect_value(t, mk_err, nil)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	_run_git_cmd(t, tmp_dir, {"git", "init", "-q"}, alloc)
	_run_git_cmd(t, tmp_dir, {"git", "config", "user.email", "test@mimir.dev"}, alloc)
	_run_git_cmd(t, tmp_dir, {"git", "config", "user.name", "Mimir Test"}, alloc)
	_run_git_cmd(t, tmp_dir, {"git", "config", "commit.gpgsign", "false"}, alloc)
	// Enable `diff.relative = true` to verify `--no-relative` immune behavior!
	_run_git_cmd(t, tmp_dir, {"git", "config", "diff.relative", "true"}, alloc)

	web_dir, _ := os.join_path({tmp_dir, "apps", "web"}, alloc)
	defer delete(web_dir, alloc)

	_write_file(t, web_dir, {"mimir.toml"}, _verify_test_mimir_toml(true), alloc)
	_write_file(t, web_dir, {"tsconfig.json"}, `{"compilerOptions":{"strict":true}}` + "\n", alloc)
	_write_file(t, web_dir, {"src", "lib", "math.ts"}, "export function add(a: number, b: number): number {\n  return a + b;\n}\n", alloc)
	_write_file(t, web_dir, {"src", "app.ts"}, "import { add } from \"./lib/math\";\n\nexport const total: number = add(1, 2);\n", alloc)
	_write_file(t, web_dir, {"src", "unrelated.ts"}, "export const broken: number = \"bad\";\n", alloc)
	_write_file(t, tmp_dir, {"packages", "other", "foo.ts"}, "export const other = 1;\n", alloc)

	_run_git_cmd(t, tmp_dir, {"git", "add", "."}, alloc)
	_run_git_cmd(t, tmp_dir, {"git", "commit", "-q", "-m", "init monorepo"}, alloc)

	// 1. Sibling change outside `apps/web/` -> 0 files changed inside `apps/web/`, exit 0!
	_write_file(t, tmp_dir, {"packages", "other", "foo.ts"}, "export const other = 2;\n", alloc)
	{
		c := _run_capture({"verify", "--changed"}, web_dir, alloc)
		defer _capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "expected sibling-only change ok, got %v out=%s err=%s", c.code, c.stdout, c.stderr)
		testing.expect(t, strings.contains(c.stdout, "0 files"))
	}

	// 2. Change inside `apps/web/src/lib/math.ts` committed + verified via `--base HEAD~1` under `diff.relative = true`.
	_write_file(t, web_dir, {"src", "lib", "math.ts"}, "export function add(a: number, b: number): string {\n  return String(a + b);\n}\n", alloc)
	_run_git_cmd(t, tmp_dir, {"git", "add", "."}, alloc)
	_run_git_cmd(t, tmp_dir, {"git", "commit", "-q", "-m", "break web math"}, alloc)

	{
		c := _run_capture({"verify", "--changed", "--base", "HEAD~1", "--json"}, web_dir, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Diag_Error)
		_expect_valid_jsonl(t, c.stdout, 2)
		testing.expect(t, strings.contains(c.stdout, "src/app.ts"))
		testing.expect(t, !strings.contains(c.stdout, "src/unrelated.ts"))
	}
}

@(test)
test_verify_changed_deleted_and_renamed_files :: proc(t: ^testing.T) {
	alloc := context.allocator

	tmp_dir, mk_err := os.make_directory_temp("", "mimir-verify-delren-*", alloc)
	testing.expect_value(t, mk_err, nil)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	_run_git_cmd(t, tmp_dir, {"git", "init", "-q"}, alloc)
	_run_git_cmd(t, tmp_dir, {"git", "config", "user.email", "test@mimir.dev"}, alloc)
	_run_git_cmd(t, tmp_dir, {"git", "config", "user.name", "Mimir Test"}, alloc)
	_run_git_cmd(t, tmp_dir, {"git", "config", "commit.gpgsign", "false"}, alloc)

	_write_file(t, tmp_dir, {"mimir.toml"}, _verify_test_mimir_toml(false), alloc)
	_write_file(t, tmp_dir, {"tsconfig.json"}, `{"compilerOptions":{"strict":true}}` + "\n", alloc)
	_write_file(t, tmp_dir, {"src", "lib", "math.ts"}, "export function add(a: number, b: number): number {\n  return a + b;\n}\n", alloc)
	_write_file(t, tmp_dir, {"src", "app.ts"}, "import { add } from \"./lib/math\";\n\nexport const total: number = add(1, 2);\n", alloc)

	_run_git_cmd(t, tmp_dir, {"git", "add", "."}, alloc)
	_run_git_cmd(t, tmp_dir, {"git", "commit", "-q", "-m", "initial"}, alloc)

	// 1. Deleted file (`git rm`) in working tree -> escalates and catches T3102 in src/app.ts!
	_run_git_cmd(t, tmp_dir, {"git", "rm", "-q", "src/lib/math.ts"}, alloc)
	{
		c := _run_capture({"verify", "--changed"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Diag_Error)
		testing.expect(t, strings.contains(c.stdout, "escalated=true (reason: deleted/renamed file)"))
		testing.expect(t, strings.contains(c.stdout, "src/app.ts"))
		testing.expect(t, strings.contains(c.stdout, "T3102"))
	}

	// Commit deletion and verify `--changed --base HEAD~1` ALSO escalates and catches T3102!
	_run_git_cmd(t, tmp_dir, {"git", "commit", "-q", "-m", "delete math"}, alloc)
	{
		c := _run_capture({"verify", "--changed", "--base", "HEAD~1", "--json"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Diag_Error)
		_expect_valid_jsonl(t, c.stdout, 2)
		testing.expect(t, strings.contains(c.stdout, `"escalated":true`))
		testing.expect(t, strings.contains(c.stdout, "T3102"))
	}

	// Restore math.ts and commit.
	_write_file(t, tmp_dir, {"src", "lib", "math.ts"}, "export function add(a: number, b: number): number {\n  return a + b;\n}\n", alloc)
	_run_git_cmd(t, tmp_dir, {"git", "add", "src/lib/math.ts"}, alloc)
	_run_git_cmd(t, tmp_dir, {"git", "commit", "-q", "-m", "restore math"}, alloc)

	// 2. Renamed file (`git mv`) -> escalates (both staged AND committed under `--base HEAD~1` via `--no-renames`)!
	_run_git_cmd(t, tmp_dir, {"git", "mv", "src/lib/math.ts", "src/lib/calc.ts"}, alloc)
	{
		c := _run_capture({"verify", "--changed"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Diag_Error)
		testing.expect(t, strings.contains(c.stdout, "escalated=true (reason: deleted/renamed file)"))
		testing.expect(t, strings.contains(c.stdout, "T3102"))
	}
	_run_git_cmd(t, tmp_dir, {"git", "commit", "-q", "-m", "rename math to calc"}, alloc)
	{
		c := _run_capture({"verify", "--changed", "--base", "HEAD~1", "--json"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Diag_Error)
		_expect_valid_jsonl(t, c.stdout, 2)
		testing.expect(t, strings.contains(c.stdout, `"escalated":true`))
		testing.expect(t, strings.contains(c.stdout, "T3102"))
	}
}

@(test)
test_verify_unborn_head_and_invalid_base :: proc(t: ^testing.T) {
	alloc := context.allocator

	tmp_dir, mk_err := os.make_directory_temp("", "mimir-verify-unborn-*", alloc)
	testing.expect_value(t, mk_err, nil)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	_run_git_cmd(t, tmp_dir, {"git", "init", "-q"}, alloc)
	_write_file(t, tmp_dir, {"mimir.toml"}, _verify_test_mimir_toml(false), alloc)
	_write_file(t, tmp_dir, {"tsconfig.json"}, `{"compilerOptions":{"strict":true}}` + "\n", alloc)
	_write_file(t, tmp_dir, {"src", "a.ts"}, "export const bad: number = \"broken\";\n", alloc)

	// Unborn HEAD (0 commits) with untracked files -> works cleanly and catches error!
	{
		c := _run_capture({"verify", "--changed"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Diag_Error)
		testing.expect(t, strings.contains(c.stdout, "T3131"))
	}

	// Nonexistent --base ref -> exit 2 with clear stderr error!
	{
		c := _run_capture({"verify", "--changed", "--base", "nonexistent_branch_xyz"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, strings.contains(c.stderr, "git diff"))
	}
}

@(test)
test_verify_readonly_map_cache_escalation :: proc(t: ^testing.T) {
	alloc := context.allocator

	tmp_dir, mk_err := os.make_directory_temp("", "mimir-verify-ro-*", alloc)
	testing.expect_value(t, mk_err, nil)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	_run_git_cmd(t, tmp_dir, {"git", "init", "-q"}, alloc)
	_run_git_cmd(t, tmp_dir, {"git", "config", "user.email", "test@mimir.dev"}, alloc)
	_run_git_cmd(t, tmp_dir, {"git", "config", "user.name", "Mimir Test"}, alloc)
	_run_git_cmd(t, tmp_dir, {"git", "config", "commit.gpgsign", "false"}, alloc)

	_write_file(t, tmp_dir, {"mimir.toml"}, _verify_test_mimir_toml(true), alloc)
	_write_file(t, tmp_dir, {"tsconfig.json"}, `{"compilerOptions":{"strict":true}}` + "\n", alloc)
	_write_file(t, tmp_dir, {"src", "lib", "math.ts"}, "export function add(a: number, b: number): number {\n  return a + b;\n}\n", alloc)
	_write_file(t, tmp_dir, {"src", "app.ts"}, "import { add } from \"./lib/math\";\n\nexport const total: number = add(1, 2);\n", alloc)
	_write_file(t, tmp_dir, {"src", "unrelated.ts"}, "export const broken: number = \"bad\";\n", alloc)

	_run_git_cmd(t, tmp_dir, {"git", "add", "."}, alloc)
	_run_git_cmd(t, tmp_dir, {"git", "commit", "-q", "-m", "init"}, alloc)

	cache_dir, _ := os.join_path({tmp_dir, ".mimir", "cache"}, alloc)
	defer delete(cache_dir, alloc)
	testing.expect_value(t, os.make_directory_all(cache_dir), nil)
	defer _ = os.change_mode(cache_dir, os.perm(0o755))

	// Edit a source file so blast-radius lookup runs.
	_write_file(t, tmp_dir, {"src", "lib", "math.ts"}, "export function add(a: number, b: number): number {\n  return a + b + 0;\n}\n", alloc)

	// 1. Cold read-only `.mimir/cache` (0555) -> escalates cleanly to full instead of exit 3!
	testing.expect_value(t, os.change_mode(cache_dir, os.perm(0o555)), nil)
	{
		c := _run_capture({"verify", "--changed", "--json"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Diag_Error)
		_expect_valid_jsonl(t, c.stdout, 2)
		testing.expect(t, strings.contains(c.stderr, "escalating verify to full workspace"))
		testing.expect(t, strings.contains(c.stdout, `"scope":"full"`))
		testing.expect(t, strings.contains(c.stdout, `"escalated":true`))
		testing.expect(t, strings.contains(c.stdout, "src/unrelated.ts"))
	}

	// 2. Pre-populated read-only `.mimir/cache` -> warm index, lock down cache dir + sqlite file, then verify!
	testing.expect_value(t, os.change_mode(cache_dir, os.perm(0o755)), nil)
	{
		c_warm := _run_capture({"map", "status"}, tmp_dir, alloc)
		defer _capture_destroy(&c_warm)
		c_build := _run_capture({"map", "rebuild"}, tmp_dir, alloc)
		defer _capture_destroy(&c_build)
		testing.expect_value(t, c_build.code, Exit_Code.Ok)
	}
	map_dir, _ := os.join_path({cache_dir, "map"}, alloc)
	defer delete(map_dir, alloc)
	defer _ = os.change_mode(map_dir, os.perm(0o755))
	db_path, _ := os.join_path({map_dir, "index.v1.sqlite"}, alloc)
	defer delete(db_path, alloc)
	defer _ = os.change_mode(db_path, os.perm(0o644))
	_ = os.change_mode(db_path, os.perm(0o444))
	_ = os.change_mode(map_dir, os.perm(0o555))
	testing.expect_value(t, os.change_mode(cache_dir, os.perm(0o555)), nil)

	// Edit a source file AFTER locking down the pre-populated cache so the DB is stale & read-only!
	_write_file(t, tmp_dir, {"src", "lib", "math.ts"}, "export function add(a: number, b: number): number {\n  return a + b + 1;\n}\n", alloc)

	{
		c := _run_capture({"verify", "--changed"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Diag_Error)
		testing.expect(t, strings.contains(c.stderr, "escalating verify to full workspace"))
		testing.expect(t, strings.contains(c.stdout, "escalated=true (reason: map cache unavailable/read-only)"))
		testing.expect(t, strings.contains(c.stdout, "src/unrelated.ts"))
	}
}

@(test)
test_verify_non_ts_changed_fmt_errors_and_special_filenames :: proc(t: ^testing.T) {
	alloc := context.allocator

	tmp_dir, mk_err := os.make_directory_temp("", "mimir-verify-nonts-*", alloc)
	testing.expect_value(t, mk_err, nil)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	_run_git_cmd(t, tmp_dir, {"git", "init", "-q"}, alloc)
	_run_git_cmd(t, tmp_dir, {"git", "config", "user.email", "test@mimir.dev"}, alloc)
	_run_git_cmd(t, tmp_dir, {"git", "config", "user.name", "Mimir Test"}, alloc)
	_run_git_cmd(t, tmp_dir, {"git", "config", "commit.gpgsign", "false"}, alloc)

	_write_file(t, tmp_dir, {"mimir.toml"}, _verify_test_mimir_toml(false), alloc)
	_write_file(t, tmp_dir, {"tsconfig.json"}, `{"compilerOptions":{"strict":true}}` + "\n", alloc)
	_write_file(t, tmp_dir, {"src", "styles.css"}, ".card {\n  color: red;\n}\n", alloc)
	_write_file(t, tmp_dir, {"src", "ok.ts"}, "export const ok: number = 1;\n", alloc)

	_run_git_cmd(t, tmp_dir, {"git", "add", "."}, alloc)
	_run_git_cmd(t, tmp_dir, {"git", "commit", "-q", "-m", "init"}, alloc)

	// 1. Only `src/styles.css` changed with `[check]` enabled -> `check` skips cleanly (exit 0)!
	_write_file(t, tmp_dir, {"src", "styles.css"}, ".card {\n  color: blue;\n}\n", alloc)
	{
		c := _run_capture({"verify", "--changed", "--json"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "expected CSS-only --changed ok, got %v out=%s err=%s", c.code, c.stdout, c.stderr)
		_expect_valid_jsonl(t, c.stdout, 1)
		testing.expect(t, strings.contains(c.stdout, `"ok":true`))
	}

	// 2. Broken JSON under `--no-check --no-lint --json` reports `"fmt_errors":1` (M3!).
	_write_file(t, tmp_dir, {"src", "broken.json"}, "{invalid\n", alloc)
	{
		c := _run_capture({"verify", "--no-check", "--no-lint", "--json", "src/broken.json"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Diag_Error)
		_expect_valid_jsonl(t, c.stdout, 2)
		testing.expect(t, strings.contains(c.stdout, `"ok":false`))
		testing.expect(t, strings.contains(c.stdout, `"fmt_unformatted":0`))
		testing.expect(t, strings.contains(c.stdout, `"fmt_errors":1`))
	}
	broken_path, _ := os.join_path({tmp_dir, "src", "broken.json"}, alloc)
	defer delete(broken_path, alloc)
	_ = os.remove(broken_path)

	// 3. Filenames with spaces, quotes, and UTF-8 under `--changed --json`.
	_write_file(t, tmp_dir, {"src", `hello "world" café.ts`}, "export const greeting: string = \"hi\";\n", alloc)
	{
		c := _run_capture({"verify", "--changed", "--json"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "expected special filename ok, got %v out=%s err=%s", c.code, c.stdout, c.stderr)
		_expect_valid_jsonl(t, c.stdout, 1)
	}
}

@(test)
test_verify_fix_variants_and_warnings_as_errors :: proc(t: ^testing.T) {
	alloc := context.allocator

	tmp_dir, mk_err := os.make_directory_temp("", "mimir-verify-fixvar-*", alloc)
	testing.expect_value(t, mk_err, nil)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	_write_file(t, tmp_dir, {".git", "HEAD"}, "ref: refs/heads/main\n", alloc)
	_write_file(t, tmp_dir, {"mimir.toml"}, _verify_test_mimir_toml(false), alloc)
	_write_file(t, tmp_dir, {"tsconfig.json"}, `{"compilerOptions":{"strict":true}}` + "\n", alloc)

	// 1. `--fix-unsafe` fixes `.Suggestion` rule (`no-var` -> `let` -> `const`) + formats!
	_write_file(t, tmp_dir, {"src", "unsafe.ts"}, "export function g():number{var x=1;return x}\n", alloc)
	{
		c := _run_capture({"verify", "--fix-unsafe", "--json", "src/unsafe.ts"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "expected --fix-unsafe ok, got %v out=%s err=%s", c.code, c.stdout, c.stderr)
		_expect_valid_jsonl(t, c.stdout, 1)
		p, _ := os.join_path({tmp_dir, "src", "unsafe.ts"}, alloc)
		defer delete(p, alloc)
		disk, _ := os.read_entire_file(p, alloc)
		defer delete(disk, alloc)
		testing.expect(t, !strings.contains(string(disk), "var x"))
		testing.expect(t, strings.contains(string(disk), "const x = 1;"))
	}

	// 2. `--fix --no-lint` formats WITHOUT applying lint fix (`let` stays `let`).
	_write_file(t, tmp_dir, {"src", "nolint.ts"}, "export function h():number{let x=1;return x}\n", alloc)
	{
		c := _run_capture({"verify", "--fix", "--no-lint", "src/nolint.ts"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		p, _ := os.join_path({tmp_dir, "src", "nolint.ts"}, alloc)
		defer delete(p, alloc)
		disk, _ := os.read_entire_file(p, alloc)
		defer delete(disk, alloc)
		testing.expect(t, strings.contains(string(disk), "let x = 1;"))
	}

	// 3. `--fix --no-fmt` applies lint fix WITHOUT formatting!
	_write_file(t, tmp_dir, {"src", "nofmt.ts"}, "export function k():number{let y=2;return y}\n", alloc)
	{
		c := _run_capture({"verify", "--fix", "--no-fmt", "src/nofmt.ts"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		p, _ := os.join_path({tmp_dir, "src", "nofmt.ts"}, alloc)
		defer delete(p, alloc)
		disk, _ := os.read_entire_file(p, alloc)
		defer delete(disk, alloc)
		testing.expect(t, strings.contains(string(disk), "const y=2"))
	}

	// 4. Warnings-only with `warnings_as_errors = false` -> exit 0, `ok:true`, `lint_warnings:1`.
	_write_file(t, tmp_dir, {"src", "warn.ts"}, "export function w(): number {\n  let x = 1;\n  return x;\n}\n", alloc)
	{
		c := _run_capture({"verify", "--json", "src/warn.ts"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		_expect_valid_jsonl(t, c.stdout, 2)
		testing.expect(t, strings.contains(c.stdout, `"ok":true`))
		testing.expect(t, strings.contains(c.stdout, `"lint_warnings":1`))
		testing.expect(t, strings.contains(c.stdout, `"lint_errors":0`))
	}

	// 5. `warnings_as_errors = true` in `[lint]` -> same warning exits 1, `ok:false`, `lint_errors:1`!
	wae_lint_cfg, _ := strings.replace_all(_verify_test_mimir_toml(false), "warnings_as_errors = false", "warnings_as_errors = true", alloc)
	defer delete(wae_lint_cfg, alloc)
	_write_file(t, tmp_dir, {"mimir.toml"}, wae_lint_cfg, alloc)
	{
		c := _run_capture({"verify", "--json", "src/warn.ts"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Diag_Error)
		_expect_valid_jsonl(t, c.stdout, 2)
		testing.expect(t, strings.contains(c.stdout, `"ok":false`))
		testing.expect(t, strings.contains(c.stdout, `"lint_errors":1`))
	}

	// 6. `warnings_as_errors = true` in `[check]` (Svelte unused CSS `H5250`) -> exits 1, `check_errors:1`!
	svelte_cfg := `[workspace]
include = ["src/**"]
ignore = [".git/**"]
respect_gitignore = true
threads = 1

[check]
tsconfig = "tsconfig.json"
svelte = true
astro = false
jsx = false
skip_lib_check = true
warnings_as_errors = true
`
	_write_file(t, tmp_dir, {"mimir.toml"}, svelte_cfg, alloc)
	_write_file(t, tmp_dir, {"src", "Comp.svelte"}, "<p>hi</p>\n<style>.unused { color: red; }</style>\n", alloc)
	{
		c := _run_capture({"verify", "--json", "src/Comp.svelte"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Diag_Error)
		_expect_valid_jsonl(t, c.stdout, 2)
		testing.expect(t, strings.contains(c.stdout, "H5250"))
		testing.expect(t, strings.contains(c.stdout, `"ok":false`))
		testing.expect(t, strings.contains(c.stdout, `"check_errors":1`))
	}
}

@(test)
test_verify_prevalidation_no_disk_mutation_and_negative_dedup :: proc(t: ^testing.T) {
	alloc := context.allocator

	tmp_dir, mk_err := os.make_directory_temp("", "mimir-verify-preval-*", alloc)
	testing.expect_value(t, mk_err, nil)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	_write_file(t, tmp_dir, {".git", "HEAD"}, "ref: refs/heads/main\n", alloc)
	orig_src := "export function f():number{let x=1;return x}\n"
	_write_file(t, tmp_dir, {"src", "app.ts"}, orig_src, alloc)
	app_path, _ := os.join_path({tmp_dir, "src", "app.ts"}, alloc)
	defer delete(app_path, alloc)

	// 1. Missing `css-order.toml` with `mimir verify --fix` -> exit 2 AND ZERO disk mutation!
	bad_css_order_cfg, _ := strings.replace_all(_verify_test_mimir_toml(false), `css_order = ""`, `css_order = ".mimir/fmt/missing-css-order.toml"`, alloc)
	defer delete(bad_css_order_cfg, alloc)
	_write_file(t, tmp_dir, {"mimir.toml"}, bad_css_order_cfg, alloc)
	_write_file(t, tmp_dir, {"tsconfig.json"}, `{"compilerOptions":{"strict":true}}` + "\n", alloc)
	{
		c := _run_capture({"verify", "--fix"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		disk, _ := os.read_entire_file(app_path, alloc)
		defer delete(disk, alloc)
		testing.expect_value(t, string(disk), orig_src)
	}

	// 2. Missing `tsconfig.json` in scoped mode (`mimir verify --fix src/app.ts` AND `mimir check src/app.ts`) -> exit 2 & ZERO disk mutation!
	_write_file(t, tmp_dir, {"mimir.toml"}, _verify_test_mimir_toml(false), alloc)
	ts_path, _ := os.join_path({tmp_dir, "tsconfig.json"}, alloc)
	defer delete(ts_path, alloc)
	_ = os.remove(ts_path)
	{
		c_v := _run_capture({"verify", "--fix", "src/app.ts"}, tmp_dir, alloc)
		defer _capture_destroy(&c_v)
		testing.expect_value(t, c_v.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, strings.contains(c_v.stderr, "tsconfig not found"))
		disk, _ := os.read_entire_file(app_path, alloc)
		defer delete(disk, alloc)
		testing.expect_value(t, string(disk), orig_src)

		c_c := _run_capture({"check", "src/app.ts"}, tmp_dir, alloc)
		defer _capture_destroy(&c_c)
		testing.expect_value(t, c_c.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, strings.contains(c_c.stderr, "tsconfig not found"))
	}

	// 3. Negative dedup tests:
	//    (a) Same-line lint error + type error BOTH survive.
	//    (b) Svelte H5250 semantic warning + parse error on same line BOTH survive.
	//    (c) JS parse error on line 1 + CSS parse error on line 1 BOTH survive.
	//    (d) Distinct diagnostics sharing (file, line, col, code) with different tags BOTH survive.
	{
		collector: _Verify_Diag_Collector
		testing.expect(t, _verify_collector_init(&collector, false, alloc))
		defer _verify_collector_destroy(&collector)

		sf_ts, _ := source.from_string(sp.SOURCE_ID_FIRST, "src/both.ts", "const x: number = \"a\";\n", {})
		d_type := diag.Diagnostic{
			span      = sp.from_bounds(6, 7),
			source_id = sp.SOURCE_ID_FIRST,
			code      = diag.DIAG_T_TYPE_NOT_ASSIGNABLE,
			severity  = .Error,
			tag       = "type_not_assignable",
		}
		d_lint := diag.Diagnostic{
			span      = sp.from_bounds(6, 7),
			source_id = sp.SOURCE_ID_FIRST,
			code      = diag.Diag_Code(10018),
			severity  = .Error,
			tag       = "throw-new-error",
		}
		testing.expect(t, _verify_collector_push_diag(&collector, .Check, &d_type, &sf_ts, nil, alloc))
		testing.expect(t, _verify_collector_push_diag(&collector, .Lint, &d_lint, &sf_ts, nil, alloc))

		// Svelte H5250 semantic warning + H5003 parse error on same line 1 -> BOTH survive!
		sf_sv, _ := source.from_string(sp.Source_Id(2), "src/Comp.svelte", "<style>.x{}</style>\n", {})
		d_sv_parse := diag.Diagnostic{
			span      = sp.from_bounds(0, 1),
			source_id = sp.Source_Id(2),
			code      = diag.Diag_Code(5003),
			severity  = .Error,
			tag       = "svelte.unclosed_tag",
		}
		d_sv_sem := diag.Diagnostic{
			span      = sp.from_bounds(7, 9),
			source_id = sp.Source_Id(2),
			code      = diag.Diag_Code(5250),
			severity  = .Warning,
			tag       = "svelte.unused_css_selector",
		}
		testing.expect(t, _verify_collector_push_diag(&collector, .Fmt, &d_sv_parse, &sf_sv, nil, alloc))
		testing.expect(t, _verify_collector_push_diag(&collector, .Check, &d_sv_sem, &sf_sv, nil, alloc))

		// JS parse error (P1001) + CSS parse error (C8200) on line 1 of same file -> different domains, BOTH survive!
		d_js_p := diag.Diagnostic{
			span      = sp.from_bounds(0, 1),
			source_id = sp.Source_Id(2),
			code      = diag.DIAG_P_UNEXPECTED_TOKEN,
			severity  = .Error,
			tag       = "unexpected_token",
		}
		d_css_p := diag.Diagnostic{
			span      = sp.from_bounds(0, 1),
			source_id = sp.Source_Id(2),
			code      = diag.Diag_Code(8200),
			severity  = .Error,
			tag       = "css.unexpected_token",
		}
		testing.expect(t, _verify_collector_push_diag(&collector, .Check, &d_js_p, &sf_sv, nil, alloc))
		testing.expect(t, _verify_collector_push_diag(&collector, .Fmt, &d_css_p, &sf_sv, nil, alloc))

		// Two plugins sharing X18001 at exact same (file, line, col) with different tags -> BOTH survive!
		d_p1 := diag.Diagnostic{
			span      = sp.from_bounds(0, 1),
			source_id = sp.SOURCE_ID_FIRST,
			code      = diag.Diag_Code(18001),
			severity  = .Error,
			tag       = "plugin/alpha",
		}
		d_p2 := diag.Diagnostic{
			span      = sp.from_bounds(0, 1),
			source_id = sp.SOURCE_ID_FIRST,
			code      = diag.Diag_Code(18001),
			severity  = .Error,
			tag       = "plugin/beta",
		}
		testing.expect(t, _verify_collector_push_diag(&collector, .Lint, &d_p1, &sf_ts, nil, alloc))
		testing.expect(t, _verify_collector_push_diag(&collector, .Lint, &d_p2, &sf_ts, nil, alloc))

		sb: strings.Builder
		strings.builder_init(&sb, alloc)
		defer strings.builder_destroy(&sb)
		summary := _Verify_Summary{scope = .Full}
		ec := _verify_dedup_and_emit(&collector, &summary, strings.to_writer(&sb), false, alloc)
		testing.expect_value(t, ec, Exit_Code.Ok)
		out := strings.to_string(sb)
		testing.expect(t, strings.contains(out, "type_not_assignable"))
		testing.expect(t, strings.contains(out, "throw-new-error"))
		testing.expect(t, strings.contains(out, "svelte.unclosed_tag"))
		testing.expect(t, strings.contains(out, "svelte.unused_css_selector"))
		testing.expect(t, strings.contains(out, "unexpected_token"))
		testing.expect(t, strings.contains(out, "css.unexpected_token"))
		testing.expect(t, strings.contains(out, "plugin/alpha"))
		testing.expect(t, strings.contains(out, "plugin/beta"))
		testing.expect_value(t, summary.total_errors, 7)
		testing.expect_value(t, summary.total_warnings, 1)
	}
}

@(test)
test_git_changed_test_config_escalation_and_extra_files :: proc(t: ^testing.T) {
	alloc := context.allocator

	// 1. Pure predicate checks for `escalate_on_test_configs` + `extra_escalation_files` + `cfg.test.setup_files`
	//    (including non-normalized `./` and `//` segments).
	cfg_src := `[workspace]
include = ["src/**"]
ignore = [".git/**", "node_modules/**", "dist/**"]
respect_gitignore = true
threads = 0

[test]
setup_files = ["tests/./setup.ts", "./tests//globals.ts"]
`
	cfg, cfg_st := config.parse_and_validate_bytes("mimir.toml", transmute([]u8)cfg_src, alloc)
	defer config.config_destroy(&cfg)
	testing.expect_value(t, cfg_st, config.Load_Status.Ok)

	test_cfg_files := [?]string{
		"vitest.config.ts",
		"packages/app/vite.config.mts",
		"vitest.workspace.ts",
		"svelte.config.js",
		"astro.config.mjs",
		"babel.config.cjs",
		".babelrc",
		".babelrc.json",
		"jest.config.ts",
		"package-lock.json",
		"pnpm-lock.yaml",
		"yarn.lock",
		"bun.lock",
		"bun.lockb",
		"npm-shrinkwrap.json",
		".env",
		".env.test",
		".env.local",
		"tests/setup.ts",
		"tests/globals.ts",
	}

	opts_test := _Git_Changed_Options{escalate_on_test_configs = true}
	opts_verify := _Git_Changed_Options{escalate_on_test_configs = false}

	for path in test_cfg_files {
		testing.expectf(t, _is_git_changed_escalation_file(&cfg, path, opts_test),
			"expected '%s' to escalate when escalate_on_test_configs=true", path)
		testing.expectf(t, !_is_git_changed_escalation_file(&cfg, path, opts_verify),
			"expected '%s' NOT to escalate when escalate_on_test_configs=false (verify)", path)
	}

	// Normal source files never escalate.
	for normal in ([?]string{"src/math.ts", "src/utils/env.ts", "tests/math.test.ts"}) {
		testing.expectf(t, !_is_git_changed_escalation_file(&cfg, normal, opts_test),
			"expected normal file '%s' not to escalate", normal)
	}

	// Extra caller-supplied escalation files always escalate (even with non-normalized `./` / `//` segments).
	extra_files := [1]string{"./fixtures/./sub//shared.json"}
	opts_extra := _Git_Changed_Options{extra_escalation_files = extra_files[:]}
	testing.expect(t, _is_git_changed_escalation_file(&cfg, "fixtures/sub/shared.json", opts_extra))
	testing.expect(t, !_is_git_changed_escalation_file(&cfg, "fixtures/other.json", opts_extra))

	// 2. End-to-end real git repo test of `_collect_git_changed_files`.
	tmp_dir, tmp_err := os.make_directory_temp("", "mimir-git-changed-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	_write_file(t, tmp_dir, {"mimir.toml"}, cfg_src, alloc)
	_write_file(t, tmp_dir, {"src", "a.ts"}, "export const a = 1;\n", alloc)
	_write_file(t, tmp_dir, {"tests", "setup.ts"}, "globalThis.ready = true;\n", alloc)
	_write_file(t, tmp_dir, {"vitest.config.ts"}, "export default {};\n", alloc)
	_write_file(t, tmp_dir, {"fixtures", "sub", "shared.json"}, "{}\n", alloc)

	_run_git_cmd(t, tmp_dir, {"git", "init", "-q"}, alloc)
	_run_git_cmd(t, tmp_dir, {"git", "config", "user.email", "test@mimir.dev"}, alloc)
	_run_git_cmd(t, tmp_dir, {"git", "config", "user.name", "Mimir Test"}, alloc)
	_run_git_cmd(t, tmp_dir, {"git", "config", "commit.gpgsign", "false"}, alloc)
	_run_git_cmd(t, tmp_dir, {"git", "add", "."}, alloc)
	_run_git_cmd(t, tmp_dir, {"git", "commit", "-q", "-m", "initial"}, alloc)

	disk_cfg, disk_st := config.load_config_discover(tmp_dir, "", alloc)
	defer config.config_destroy(&disk_cfg)
	testing.expect_value(t, disk_st, config.Load_Status.Ok)

	out_sb, err_sb: strings.Builder
	strings.builder_init(&out_sb, alloc)
	strings.builder_init(&err_sb, alloc)
	defer strings.builder_destroy(&out_sb)
	defer strings.builder_destroy(&err_sb)
	io_ctx := Run_IO{
		stdout = strings.to_writer(&out_sb),
		stderr = strings.to_writer(&err_sb),
		cwd    = tmp_dir,
	}

	// 2a. Editing src/a.ts -> NOT escalated, returns ["src/a.ts"].
	_write_file(t, tmp_dir, {"src", "a.ts"}, "export const a = 2;\n", alloc)
	{
		sc_arena: arena.Arena
		testing.expect_value(t, arena.init(&sc_arena, arena.Arena_Options{mode = .Growing_VM, reserve_size = 64 * mem.Kilobyte}), nil)
		defer arena.destroy(&sc_arena)
		rels, r_err := make([dynamic]string, 0, 8, alloc)
		testing.expect_value(t, r_err, mem.Allocator_Error.None)
		defer delete(rels)

		gres, gcode := _collect_git_changed_files(&disk_cfg, opts_test, &sc_arena, &rels, io_ctx, alloc)
		testing.expect_value(t, gcode, Exit_Code.Ok)
		testing.expect(t, !gres.escalated)
		testing.expect_value(t, gres.changed_files, 1)
		testing.expect_value(t, len(rels), 1)
		if len(rels) == 1 {
			testing.expect_value(t, rels[0], "src/a.ts")
		}
	}

	// 2b. Editing vitest.config.ts -> escalates for test configs, does NOT escalate for verify!
	_write_file(t, tmp_dir, {"vitest.config.ts"}, "export default { test: {} };\n", alloc)
	{
		sc_arena: arena.Arena
		testing.expect_value(t, arena.init(&sc_arena, arena.Arena_Options{mode = .Growing_VM, reserve_size = 64 * mem.Kilobyte}), nil)
		defer arena.destroy(&sc_arena)
		rels, _ := make([dynamic]string, 0, 8, alloc)
		defer delete(rels)

		gres_t, gcode_t := _collect_git_changed_files(&disk_cfg, opts_test, &sc_arena, &rels, io_ctx, alloc)
		testing.expect_value(t, gcode_t, Exit_Code.Ok)
		testing.expect(t, gres_t.escalated)
		testing.expect_value(t, gres_t.escalation_reason, _Git_Changed_Escalation_Reason.Config_Or_Manifest)
		testing.expect_value(t, len(rels), 0)

		gres_v, gcode_v := _collect_git_changed_files(&disk_cfg, opts_verify, &sc_arena, &rels, io_ctx, alloc)
		testing.expect_value(t, gcode_v, Exit_Code.Ok)
		testing.expect(t, !gres_v.escalated)
		testing.expect_value(t, len(rels), 1)
	}

	// 2c. Reset vitest.config.ts, edit setup_file tests/setup.ts -> escalates under escalate_on_test_configs!
	_run_git_cmd(t, tmp_dir, {"git", "checkout", "--", "vitest.config.ts"}, alloc)
	_write_file(t, tmp_dir, {"tests", "setup.ts"}, "globalThis.ready = false;\n", alloc)
	{
		sc_arena: arena.Arena
		testing.expect_value(t, arena.init(&sc_arena, arena.Arena_Options{mode = .Growing_VM, reserve_size = 64 * mem.Kilobyte}), nil)
		defer arena.destroy(&sc_arena)
		rels, _ := make([dynamic]string, 0, 8, alloc)
		defer delete(rels)

		gres, gcode := _collect_git_changed_files(&disk_cfg, opts_test, &sc_arena, &rels, io_ctx, alloc)
		testing.expect_value(t, gcode, Exit_Code.Ok)
		testing.expect(t, gres.escalated)
		testing.expect_value(t, gres.escalation_reason, _Git_Changed_Escalation_Reason.Config_Or_Manifest)
	}

	// 2d. Reset setup.ts, edit extra escalation file fixtures/sub/shared.json -> escalates via extra_escalation_files!
	_run_git_cmd(t, tmp_dir, {"git", "checkout", "--", "tests/setup.ts"}, alloc)
	_write_file(t, tmp_dir, {"fixtures", "sub", "shared.json"}, `{"v":2}` + "\n", alloc)
	{
		sc_arena: arena.Arena
		testing.expect_value(t, arena.init(&sc_arena, arena.Arena_Options{mode = .Growing_VM, reserve_size = 64 * mem.Kilobyte}), nil)
		defer arena.destroy(&sc_arena)
		rels, _ := make([dynamic]string, 0, 8, alloc)
		defer delete(rels)

		gres, gcode := _collect_git_changed_files(&disk_cfg, opts_extra, &sc_arena, &rels, io_ctx, alloc)
		testing.expect_value(t, gcode, Exit_Code.Ok)
		testing.expect(t, gres.escalated)
		testing.expect_value(t, gres.escalation_reason, _Git_Changed_Escalation_Reason.Config_Or_Manifest)
	}

	// 2e. `skip_workspace_include = true` returns files outside `workspace.include` (e.g. `tests/foo.test.ts`)
	//     while STILL excluding `workspace.ignore` (e.g. `dist/out.js`)!
	_run_git_cmd(t, tmp_dir, {"git", "checkout", "--", "fixtures/sub/shared.json"}, alloc)
	_write_file(t, tmp_dir, {"tests", "foo.test.ts"}, "export const ok = true;\n", alloc)
	_write_file(t, tmp_dir, {"dist", "out.js"}, "console.log(1);\n", alloc)
	{
		sc_arena: arena.Arena
		testing.expect_value(t, arena.init(&sc_arena, arena.Arena_Options{mode = .Growing_VM, reserve_size = 64 * mem.Kilobyte}), nil)
		defer arena.destroy(&sc_arena)
		rels, _ := make([dynamic]string, 0, 8, alloc)
		defer delete(rels)

		opts_skip_inc := _Git_Changed_Options{
			escalate_on_test_configs = true,
			skip_workspace_include   = true,
		}
		gres, gcode := _collect_git_changed_files(&disk_cfg, opts_skip_inc, &sc_arena, &rels, io_ctx, alloc)
		testing.expect_value(t, gcode, Exit_Code.Ok)
		testing.expect(t, !gres.escalated)
		saw_a := false
		saw_test := false
		saw_dist := false
		for r in rels {
			if r == "src/a.ts" {
				saw_a = true
			}
			if r == "tests/foo.test.ts" {
				saw_test = true
			}
			if r == "dist/out.js" {
				saw_dist = true
			}
		}
		testing.expect(t, saw_a, "expected src/a.ts")
		testing.expect(t, saw_test, "skip_workspace_include=true must include tests/foo.test.ts outside src/**")
		testing.expect(t, !saw_dist, "skip_workspace_include=true must still respect workspace.ignore for dist/**")
	}

	// 2f. Flag-injection guard: empty or `-`-prefixed `base_ref` is rejected with Usage_Or_Config!
	for bad_ref in ([?]string{"", "--output=/tmp/pwn", "-n"}) {
		sc_arena: arena.Arena
		testing.expect_value(t, arena.init(&sc_arena, arena.Arena_Options{mode = .Growing_VM, reserve_size = 64 * mem.Kilobyte}), nil)
		defer arena.destroy(&sc_arena)
		rels, _ := make([dynamic]string, 0, 4, alloc)
		defer delete(rels)

		opts_bad_base := _Git_Changed_Options{
			has_base = true,
			base_ref = bad_ref,
		}
		_, gcode := _collect_git_changed_files(&disk_cfg, opts_bad_base, &sc_arena, &rels, io_ctx, alloc)
		testing.expectf(t, gcode == .Usage_Or_Config, "expected Usage_Or_Config for base_ref=%q, got %v", bad_ref, gcode)
	}

	// 2g. Delete src/a.ts -> escalates with Deleted_Or_Renamed!
	a_path, _ := os.join_path({tmp_dir, "src", "a.ts"}, alloc)
	defer delete(a_path, alloc)
	testing.expect_value(t, os.remove(a_path), nil)
	{
		sc_arena: arena.Arena
		testing.expect_value(t, arena.init(&sc_arena, arena.Arena_Options{mode = .Growing_VM, reserve_size = 64 * mem.Kilobyte}), nil)
		defer arena.destroy(&sc_arena)
		rels, _ := make([dynamic]string, 0, 8, alloc)
		defer delete(rels)

		gres, gcode := _collect_git_changed_files(&disk_cfg, opts_test, &sc_arena, &rels, io_ctx, alloc)
		testing.expect_value(t, gcode, Exit_Code.Ok)
		testing.expect(t, gres.escalated)
		testing.expect_value(t, gres.escalation_reason, _Git_Changed_Escalation_Reason.Deleted_Or_Renamed)
	}
}

@(test)
test_run_process_streaming_command_predicate :: proc(t: ^testing.T) {
	testing.expect(t, _is_streaming_command({"test"}))
	testing.expect(t, _is_streaming_command({"test", "--help"}))
	testing.expect(t, _is_streaming_command({"test", "mutate", "--changed"}))
	testing.expect(t, _is_streaming_command({"browser"}))
	testing.expect(t, _is_streaming_command({"browser", "--help"}))
	testing.expect(t, _is_streaming_command({"browser", "open", "http://127.0.0.1:5173"}))
	testing.expect(t, !_is_streaming_command({}))
	testing.expect(t, !_is_streaming_command({"-h"}))
	testing.expect(t, !_is_streaming_command({"--help"}))
	testing.expect(t, !_is_streaming_command({"check"}))
	testing.expect(t, !_is_streaming_command({"fmt"}))
	testing.expect(t, !_is_streaming_command({"lint"}))
	testing.expect(t, !_is_streaming_command({"verify"}))
	testing.expect(t, !_is_streaming_command({"schema"}))
}

// =============================================================================
// Track T6: `mimir test`, `mimir test e2e`, and `mimir browser` CLI Tests
// =============================================================================

@(test)
test_test_and_browser_help_and_flag_validation :: proc(t: ^testing.T) {
	alloc := context.allocator

	// 1. Global help lists both `test` and `browser`.
	{
		c := _run_capture({"--help"}, ".", alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c.stdout, "  test "))
		testing.expect(t, strings.contains(c.stdout, "  browser "))
	}

	// 2. Per-command and per-subcommand `--help` invocations all succeed with exit 0.
	help_cases := [?][]string{
		{"test", "--help"},
		{"help", "test"},
		{"test", "e2e", "--help"},
		{"test", "mutate", "--help"},
		{"test", "fuzz", "--help"},
		{"browser", "--help"},
		{"help", "browser"},
		{"browser", "start", "--help"},
		{"browser", "run", "--help"},
		{"browser", "snapshot", "--help"},
		{"browser", "screenshot", "--help"},
		{"browser", "status", "--help"},
		{"browser", "stop", "--help"},
	}
	for hc in help_cases {
		c := _run_capture(hc, ".", alloc)
		testing.expectf(t, c.code == .Ok, "help %v expected exit 0, got %v (stderr=%q)", hc, c.code, c.stderr)
		testing.expectf(t, len(c.stdout) > 20, "help %v expected non-empty stdout", hc)
		_capture_destroy(&c)
	}

	// 3. Mutate & fuzz flag validation rejects invalid flags & conflicting combinations with exit 2.
	bad_mutate_fuzz_cases := [?][]string{
		{"test", "mutate", "--base", "main"},
		{"test", "mutate", "--changed", "--base", "-inject"},
		{"test", "mutate", "--changed", "src/a.ts"},
		{"test", "mutate", "--budget", "-1"},
		{"test", "mutate", "--workers", "999"},
		{"test", "mutate", "--timeout-ms", "10"},
		{"test", "mutate", "--timeout-factor", "0"},
		{"test", "mutate", "--mutators", "not_a_mutator"},
		{"test", "mutate", "--type-check", "--no-type-check"},
		{"test", "mutate", "--cache", "--no-cache"},
		{"test", "mutate", "--min-score", "101"},
		{"test", "mutate", "--min-score", "abc"},
		{"test", "mutate", "--unknown-flag"},
		{"test", "fuzz", "--time", "0"},
		{"test", "fuzz", "--time", "10ms"},
		{"test", "fuzz", "--time", "bogus"},
		{"test", "fuzz", "--runs", "-1"},
		{"test", "fuzz", "--seed", "not-u64"},
		{"test", "fuzz", "--timeout-ms", "10"},
		{"test", "fuzz", "--loader", "bogus"},
		{"test", "fuzz", "--stub-assets", "--no-stub-assets"},
		{"test", "fuzz", "--repro", "c.json", "--regression"},
		{"test", "fuzz", "--repro", "c.json", "src/a.ts#fn"},
		{"test", "fuzz", "--tsconfig", "/nonexistent/tsconfig.json"},
		{"test", "fuzz", "--unknown-flag"},
	}
	for bc in bad_mutate_fuzz_cases {
		c := _run_capture(bc, ".", alloc)
		testing.expectf(t, c.code == .Usage_Or_Config, "%v expected exit 2, got %v (stderr=%q)", bc, c.code, c.stderr)
		testing.expectf(t, len(c.stderr) > 0, "%v expected error on stderr", bc)
		_capture_destroy(&c)
	}

	// 4. Unit test flag validation rejects invalid flags & conflicting combinations with exit 2.
	bad_test_cases := [?][]string{
		{"test", "--base", "main"},
		{"test", "--changed", "--base", "-inject"},
		{"test", "--changed", "src/a.test.ts"},
		{"test", "--coverage-provider", "bogus"},
		{"test", "--runner", "bogus"},
		{"test", "--timeout-ms", "0"},
		{"test", "--timeout-ms", "abc"},
		{"test", "--filter"},
		{"test", "-t"},
		{"test", "--unknown-flag"},
		{"test", "--config", "/nonexistent/mimir.toml"},
	}
	for bc in bad_test_cases {
		c := _run_capture(bc, ".", alloc)
		testing.expectf(t, c.code == .Usage_Or_Config, "%v expected exit 2, got %v", bc, c.code)
		testing.expectf(t, len(c.stderr) > 0, "%v expected error on stderr", bc)
		_capture_destroy(&c)
	}

	// 5. E2E & browser flag validation + X9451 missing-browser fast fail -> exit 2.
	bad_e2e_browser_cases := [?][]string{
		{"test", "e2e", "--headed", "--headless"},
		{"test", "e2e", "--steps", "[]", "a.e2e.toml"},
		{"test", "e2e", "--viewport", "not-a-viewport"},
		{"test", "e2e", "--no-sandbox", "invalid"},
		{"test", "e2e", "--timeout-ms", "0"},
		{"test", "e2e", "--steps", `{"unknown_key":1}`},
		{"test", "e2e", "--browser", "/nonexistent/mimir-fake-chrome", "--steps", `[{"action":"goto","url":"about:blank"}]`},
		{"browser"},
		{"browser", "unknown-subcmd"},
		{"browser", "start", "--headed", "--headless"},
		{"browser", "start", "--idle-timeout", "5"},
		{"browser", "start", "--no-sandbox", "bogus"},
		{"browser", "start", "--browser", "/nonexistent/mimir-fake-chrome"},
		{"browser", "run"},
		{"browser", "run", "--steps", `[{"action":"reload"}]`, "reload"},
		{"browser", "run", "unknown_action"},
		{"browser", "screenshot", "--full-page", "--selector", "#a"},
		{"browser", "screenshot", "--format", "gif"},
		{"browser", "screenshot", "--quality", "200"},
	}
	for bc in bad_e2e_browser_cases {
		c := _run_capture(bc, ".", alloc)
		testing.expectf(t, c.code == .Usage_Or_Config, "%v expected exit 2, got %v (stderr=%q)", bc, c.code, c.stderr)
		testing.expectf(t, len(c.stderr) > 0, "%v expected error on stderr", bc)
		_capture_destroy(&c)
	}

	// Verify X9451 diagnostic code is surfaced on missing browser.
	{
		c := _run_capture({"test", "e2e", "--browser", "/nonexistent/mimir-fake-chrome", "--steps", `[{"action":"goto","url":"about:blank"}]`}, ".", alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, strings.contains(c.stderr, "X9451"), "missing browser must emit X9451")
	}

	// 6. Verify `--no-sandbox` policy mapping to `browser_proc.Sandbox_Mode` (no inverted polarity!).
	testing.expect_value(t, _map_no_sandbox_to_proc_mode(.Auto), bproc.Sandbox_Mode.Auto)
	testing.expect_value(t, _map_no_sandbox_to_proc_mode(.Always), bproc.Sandbox_Mode.Never)
	testing.expect_value(t, _map_no_sandbox_to_proc_mode(.Never), bproc.Sandbox_Mode.Always)

	// 7. Verify browser shorthand builder produces valid strict DSL JSON for representative actions.
	shorthand_cases := [?][]string{
		{"goto", "http://127.0.0.1:5173/login"},
		{"reload"},
		{"back"},
		{"forward"},
		{"click", "role=button[name=\"Save\"]"},
		{"fill", "#email", "a@b.com"},
		{"type", "#search", "hello"},
		{"press", "Enter", "#search"},
		{"select", "#role", "admin"},
		{"check", "#tos"},
		{"uncheck", "#tos"},
		{"wait", "50"},
		{"wait", "#ready"},
		{"eval", "document.title"},
		{"viewport", "mobile"},
		{"viewport", "1024x768"},
		{"expect", "visible", "#banner"},
		{"expect", "text_contains", "#msg", "ok"},
		{"expect", "count", "li", "3"},
		{"expect", "console_clean"},
	}
	for sc_args in shorthand_cases {
		js, emsg, ok := _build_shorthand_step_json(sc_args, alloc)
		testing.expectf(t, ok, "shorthand %v failed: %s", sc_args, emsg)
		delete(emsg, alloc)
		if ok {
			parsed, pmsg, perr := runner.parse_scenario_json(js, alloc)
			testing.expectf(t, perr == .None, "shorthand %v produced invalid DSL %q: %s", sc_args, js, pmsg)
			delete(pmsg, alloc)
			runner.scenario_destroy(&parsed)
			delete(js, alloc)
		}
	}
}

@(test)
test_unit_test_changed_scoping_and_escalation :: proc(t: ^testing.T) {
	alloc := context.allocator

	tmp_dir, tmp_err := os.make_directory_temp("", "mimir-cli-test-changed-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	_write_file(
		t,
		tmp_dir,
		{"mimir.toml"},
		"[workspace]\n" +
		"include = [\"src/**\"]\n" +
		"ignore = [\".git/**\", \"node_modules/**\", \".mimir/**\"]\n" +
		"respect_gitignore = true\n" +
		"threads = 1\n" +
		"\n" +
		"[test]\n" +
		"runner = \"node\"\n" +
		"test_patterns = [\"**/*.test.*\"]\n",
		alloc,
	)
	_write_file(
		t,
		tmp_dir,
		{"src", "math.mjs"},
		"export function add(a, b) { return a + b; }\nexport function neverCalled(x) { return x * 2; }\n",
		alloc,
	)
	_write_file(
		t,
		tmp_dir,
		{"src", "math.test.mjs"},
		"import test from 'node:test';\n" +
		"import assert from 'node:assert/strict';\n" +
		"import { add } from './math.mjs';\n" +
		"test('adds', () => { assert.equal(add(2, 3), 5); });\n",
		alloc,
	)
	_write_file(t, tmp_dir, {"src", "other.mjs"}, "export const x = 1;\n", alloc)
	// Deliberate failure in unrelated test proves `--changed` genuinely skips unrelated tests
	// AND proves escalation on `vitest.config.ts` genuinely triggers the full suite!
	_write_file(
		t,
		tmp_dir,
		{"src", "other.test.mjs"},
		"import test from 'node:test';\n" +
		"import assert from 'node:assert/strict';\n" +
		"import { x } from './other.mjs';\n" +
		"test('other fails on full suite', () => { assert.equal(x, 999); });\n",
		alloc,
	)
	_write_file(t, tmp_dir, {"docs", "readme.md"}, "# Notes\n", alloc)

	_run_git_cmd(t, tmp_dir, {"git", "init", "-q"}, alloc)
	_run_git_cmd(t, tmp_dir, {"git", "config", "user.email", "test@example.com"}, alloc)
	_run_git_cmd(t, tmp_dir, {"git", "config", "user.name", "Test"}, alloc)
	_run_git_cmd(t, tmp_dir, {"git", "config", "commit.gpgsign", "false"}, alloc)
	_run_git_cmd(t, tmp_dir, {"git", "add", "."}, alloc)
	_run_git_cmd(t, tmp_dir, {"git", "commit", "-q", "-m", "init"}, alloc)

	// 1. Clean working tree -> 0 affected test files -> exit 0.
	{
		c := _run_capture({"test", "--changed"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c.stdout, "test: pass (0 affected test files)"), "clean repo must report 0 affected test files")
	}

	// 2. Edit unrelated docs file -> 0 affected test files -> exit 0 (JSONL check).
	_write_file(t, tmp_dir, {"docs", "readme.md"}, "# Updated Notes\n", alloc)
	{
		c := _run_capture({"test", "--changed", "--json"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c.stdout, `"type":"test_summary"`))
		testing.expect(t, strings.contains(c.stdout, `"status":"pass"`))
		testing.expect(t, strings.contains(c.stdout, `"impacted_tests":[]`))
	}

	// 3. Edit `src/math.mjs` -> mimir map blast radius discovers ONLY `src/math.test.mjs`, runs it, passes (exit 0)!
	//    Also enable `--coverage` to verify informative-only coverage + read-only map uncovered-export join (never fails exit 0!).
	_write_file(
		t,
		tmp_dir,
		{"src", "math.mjs"},
		"export function add(a, b) { return Number(a) + Number(b); }\nexport function neverCalled(x) { return x * 2; }\n",
		alloc,
	)
	{
		c := _run_capture({"test", "--changed", "--coverage", "--json"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c.stdout, `"status":"pass"`))
		testing.expect(t, strings.contains(c.stdout, `"src/math.test.mjs"`), "blast radius must include src/math.test.mjs")
		testing.expect(t, !strings.contains(c.stdout, `"src/other.test.mjs"`), "blast radius must exclude unrelated src/other.test.mjs")
		testing.expect(t, strings.contains(c.stdout, `"type":"coverage_summary"`), "--coverage must emit coverage_summary JSONL")
		testing.expect(t, strings.contains(c.stdout, `"map_joined":true`), "coverage must join read-only against index.v1.sqlite")
		testing.expect(t, strings.contains(c.stdout, `"neverCalled"`), "coverage must report 0-hit exported symbol neverCalled")
	}

	// 4. Touch `vitest.config.ts` -> MUST escalate to full suite (`escalated:true`), hitting failing `other.test.mjs` -> exit 1!
	_write_file(t, tmp_dir, {"vitest.config.ts"}, "export default {};\n", alloc)
	{
		c := _run_capture({"test", "--changed", "--json"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Diag_Error)
		testing.expect(t, strings.contains(c.stdout, `"escalated":true`), "vitest.config.ts edit must escalate to full suite")
		testing.expect(t, strings.contains(c.stdout, `"config_or_manifest"`))
	}
}

@(private = "file")
_CLI_E2E_TEST_HTML :: `<!doctype html>
<html>
<head><title>Mimir CLI E2E Fixture</title></head>
<body>
  <h1>Mimir Interactive App</h1>
  <label for="email">Email</label>
  <input id="email" type="text" placeholder="Enter email" />
  <button id="submit" type="button">Submit</button>
  <p id="msg">idle</p>
  <script>
    document.getElementById('submit').addEventListener('click', () => {
      const v = document.getElementById('email').value;
      document.getElementById('msg').textContent = 'Hello ' + v;
    });
  </script>
</body>
</html>`

@(private = "file")
_CLI_Live_HTTP_Server :: struct {
	listener: net.TCP_Socket,
	port:     int,
	stop:     bool,
}

@(private = "file")
_cli_live_http_server_proc :: proc(t: ^thread.Thread) {
	srv := (^_CLI_Live_HTTP_Server)(t.data)
	for !sync.atomic_load_explicit(&srv.stop, .Acquire) {
		sock, _, err := net.accept_tcp(srv.listener)
		if err != nil {
			break
		}
		_ = net.set_option(sock, .Receive_Timeout, 150 * time.Millisecond)
		_ = net.set_option(sock, .Send_Timeout, 1 * time.Second)
		req_buf: [2048]u8
		n, rerr := net.recv_tcp(sock, req_buf[:])
		if rerr == nil && n > 0 {
			body := _CLI_E2E_TEST_HTML
			hdr := fmt.aprintf(
				"HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: %d\r\nConnection: close\r\n\r\n",
				len(body),
				allocator = context.allocator,
			)
			_, _ = net.send_tcp(sock, transmute([]u8)hdr)
			_, _ = net.send_tcp(sock, transmute([]u8)body)
			delete(hdr, context.allocator)
		}
		net.close(sock)
	}
}

@(private = "file")
_cli_daemon_thread_proc :: proc(t: ^thread.Thread) {
	d := (^_Browser_Daemon)(t.data)
	_browser_daemon_run(d, false)
}

@(test)
test_live_test_e2e_cli_chrome_jsonl_and_no_leaks :: proc(t: ^testing.T) {
	alloc := context.allocator

	disc, derr := bproc.discover_browser({}, alloc)
	defer bproc.discover_result_destroy(&disc)
	if derr != .None {
		return
	}

	listener, lerr := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	testing.expect(t, lerr == nil, "listen loopback TCP")
	if lerr != nil {
		return
	}
	ep, eperr := net.bound_endpoint(listener)
	testing.expect(t, eperr == nil)

	http_srv := _CLI_Live_HTTP_Server{listener = listener, port = ep.port}
	srv_th := thread.create(_cli_live_http_server_proc)
	srv_th.data = &http_srv
	thread.start(srv_th)
	defer {
		sync.atomic_store_explicit(&http_srv.stop, true, .Release)
		_ = net.shutdown(http_srv.listener, .Both)
		if wake_s, werr := net.dial_tcp_from_endpoint(
			net.Endpoint{address = net.IP4_Loopback, port = http_srv.port},
		); werr == nil {
			net.close(wake_s)
		}
		net.close(http_srv.listener)
		thread.join(srv_th)
		thread.destroy(srv_th)
	}

	tmp_dir, tmp_err := os.make_directory_temp("", "mimir-cli-e2e-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	base_url := fmt.aprintf("http://127.0.0.1:%d", ep.port, allocator = alloc)
	defer delete(base_url, alloc)

	steps := `[` +
		`{"action":"goto","url":"/"},` +
		`{"action":"fill","selector":"#email","value":"alice@example.com"},` +
		`{"action":"click","selector":"#submit"},` +
		`{"action":"expect","assert":"text","selector":"#msg","text":"Hello alice@example.com"},` +
		`{"action":"snapshot","interactive_only":true},` +
		`{"action":"screenshot","out":"final.png"}` +
		`]`

	{
		c := _run_capture({"test", "e2e", "--url", base_url, "--steps", steps, "--json"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "expected exit 0, got %v (stderr=%q, stdout=%q)", c.code, c.stderr, c.stdout)

		// Validate every JSONL line is strict RFC 8259 JSON and inspect summary & PNG artifact.
		lines := strings.split(strings.trim_space(c.stdout), "\n", alloc)
		defer delete(lines, alloc)
		testing.expect(t, len(lines) >= 7, "expected 6 step lines + 1 summary line")

		a: arena.Arena
		testing.expect_value(t, arena.init(&a, {mode = .Growing_VM, reserve_size = 512 * mem.Kilobyte}), nil)
		defer arena.destroy(&a)

		saw_summary := false
		run_dir_str := ""
		for ln in lines {
			arena.reset(&a)
			sf := source.Source_File{text = ln}
			pr := json.parse(&a, &sf, nil, json.JSON_OPTIONS_STRICT)
			testing.expectf(t, !pr.has_errors && pr.doc != nil && pr.doc.has_root, "invalid JSONL line: %q", ln)
			if obj, ok := json.value_object(&pr.doc.root); ok {
				if typ, tok := json.object_get_string(obj, "type"); tok && typ == "summary" {
					saw_summary = true
					passed, _ := json.object_get_bool(obj, "passed")
					psteps, _ := json.object_get_int(obj, "passed_steps")
					tsteps, _ := json.object_get_int(obj, "total_steps")
					rd, _ := json.object_get_string(obj, "run_dir")
					testing.expect(t, passed)
					testing.expect_value(t, psteps, i64(6))
					testing.expect_value(t, tsteps, i64(6))
					if len(rd) > 0 {
						run_dir_str, _ = strings.clone(rd, alloc)
					}
				}
			}
		}
		defer delete(run_dir_str, alloc)
		testing.expect(t, saw_summary, "JSONL output must contain summary line")
		testing.expect(t, len(run_dir_str) > 0 && os.is_directory(run_dir_str))

		png_path, _ := os.join_path({run_dir_str, "final.png"}, alloc)
		defer delete(png_path, alloc)
		png_bytes, perr := os.read_entire_file(png_path, alloc)
		testing.expect_value(t, perr, nil)
		defer delete(png_bytes, alloc)
		testing.expect(t, len(png_bytes) > 8 && png_bytes[0] == 0x89 && png_bytes[1] == 'P' && png_bytes[2] == 'N' && png_bytes[3] == 'G', "final.png must have valid PNG magic header")
	}

	// Failing scenario with `--no-screenshot-on-failure` -> exit 1 and NO failure png artifact!
	{
		fail_steps := `[{"action":"goto","url":"/"},{"action":"expect","assert":"text","selector":"#msg","text":"NOPE","timeout_ms":200}]`
		c := _run_capture({"test", "e2e", "--url", base_url, "--steps", fail_steps, "--no-screenshot-on-failure", "--json"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Diag_Error)
		testing.expect(t, strings.contains(c.stdout, `"passed":false`))
		testing.expect(t, !strings.contains(c.stdout, `"failure_screenshot"`), "--no-screenshot-on-failure must suppress failure screenshot")
	}
}

@(test)
test_live_browser_daemon_cli_workflow_and_teardown :: proc(t: ^testing.T) {
	alloc := context.allocator

	disc, derr := bproc.discover_browser({}, alloc)
	defer bproc.discover_result_destroy(&disc)
	if derr != .None {
		return
	}

	listener, lerr := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	testing.expect(t, lerr == nil, "listen loopback TCP")
	if lerr != nil {
		return
	}
	ep, eperr := net.bound_endpoint(listener)
	testing.expect(t, eperr == nil)

	http_srv := _CLI_Live_HTTP_Server{listener = listener, port = ep.port}
	srv_th := thread.create(_cli_live_http_server_proc)
	srv_th.data = &http_srv
	thread.start(srv_th)
	defer {
		sync.atomic_store_explicit(&http_srv.stop, true, .Release)
		_ = net.shutdown(http_srv.listener, .Both)
		if wake_s, werr := net.dial_tcp_from_endpoint(
			net.Endpoint{address = net.IP4_Loopback, port = http_srv.port},
		); werr == nil {
			net.close(wake_s)
		}
		net.close(http_srv.listener)
		thread.join(srv_th)
		thread.destroy(srv_th)
	}

	tmp_dir, tmp_err := os.make_directory_temp("", "mimir-cli-brw-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	// 1. Before daemon starts, `mimir browser status` reports stopped (exit 0).
	{
		c := _run_capture({"browser", "status", "--session", "live-s1", "--json"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c.stdout, `"running":false`))
	}

	// 2. Launch the real CLI daemon server on main thread (so Linux PR_SET_PDEATHSIG stays valid)
	//    and run its IPC accept loop on a worker thread.
	d, init_detail, init_err := _browser_daemon_init(
		_Browser_Daemon_Config{
			workspace_root = tmp_dir,
			session_name   = "live-s1",
			viewport       = "1280x720",
			idle_timeout_s = 60,
			ready_pipe_fd  = -1,
			browser_opts   = bproc.Chrome_Options{
				browser_path = disc.path,
				sandbox      = .Auto,
				headed       = false,
			},
		},
		alloc,
	)
	delete(init_detail, alloc)
	testing.expect(t, init_err == .None && d != nil, "browser daemon init must succeed")
	if init_err != .None || d == nil {
		return
	}

	chrome_pid := d.browser.chrome.child.pid
	chrome_pgid := d.browser.chrome.child.pgid
	sock_copy, _ := strings.clone(d.sock_path, alloc)
	defer delete(sock_copy, alloc)
	state_copy, _ := strings.clone(d.state_path, alloc)
	defer delete(state_copy, alloc)

	d_th := thread.create(_cli_daemon_thread_proc)
	d_th.data = d
	thread.start(d_th)

	// 3. `mimir browser status` reports running + chrome up.
	{
		c := _run_capture({"browser", "status", "--session", "live-s1", "--json"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c.stdout, `"running":true`))
		testing.expect(t, strings.contains(c.stdout, `"browser_running":true`))
	}

	// 4. Stateful interactive sequence across separate `mimir browser run` calls:
	//    goto -> fill -> click -> expect text (proves persistent BrowserContext!).
	page_url := fmt.aprintf("http://127.0.0.1:%d/", ep.port, allocator = alloc)
	defer delete(page_url, alloc)

	{
		c := _run_capture({"browser", "run", "--session", "live-s1", "goto", page_url}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "goto failed: stderr=%q stdout=%q", c.stderr, c.stdout)
		testing.expect(t, strings.contains(c.stdout, "PASS"))
	}
	{
		c := _run_capture({"browser", "run", "--session", "live-s1", "fill", "#email", "bob@mimir.dev"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "fill failed: stderr=%q stdout=%q", c.stderr, c.stdout)
	}
	{
		c := _run_capture({"browser", "run", "--session", "live-s1", "click", "#submit"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "click failed: stderr=%q stdout=%q", c.stderr, c.stdout)
	}
	{
		c := _run_capture({"browser", "run", "--session", "live-s1", "expect", "text", "#msg", "Hello bob@mimir.dev"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "expect failed: stderr=%q stdout=%q", c.stderr, c.stdout)
	}

	// 5. `mimir browser snapshot -i --json` returns compact A11y tree with `@e` refs.
	{
		c := _run_capture({"browser", "snapshot", "--session", "live-s1", "-i", "--json"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "snapshot failed: stderr=%q", c.stderr)
		testing.expect(t, strings.contains(c.stdout, `"type":"snapshot"`))
		testing.expect(t, strings.contains(c.stdout, "@e"), "snapshot must assign @eN interactive refs")
		testing.expect(t, strings.contains(c.stdout, "Submit"))
	}

	// 6. `mimir browser screenshot --out page.png --json` saves a real PNG confined to workspace.
	{
		c := _run_capture({"browser", "screenshot", "--session", "live-s1", "--out", "page.png", "--json"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "screenshot failed: stderr=%q", c.stderr)
		testing.expect(t, strings.contains(c.stdout, `"type":"screenshot"`))

		shot_path, _ := os.join_path({tmp_dir, "page.png"}, alloc)
		defer delete(shot_path, alloc)
		png_bytes, perr := os.read_entire_file(shot_path, alloc)
		testing.expect_value(t, perr, nil)
		defer delete(png_bytes, alloc)
		testing.expect(t, len(png_bytes) > 8 && png_bytes[0] == 0x89 && png_bytes[1] == 'P' && png_bytes[2] == 'N' && png_bytes[3] == 'G', "page.png must have valid PNG magic bytes")
	}

	// 7. `mimir browser stop` shuts down daemon IPC cleanly; join + destroy cleans Chrome & files!
	{
		c := _run_capture({"browser", "stop", "--session", "live-s1", "--json"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c.stdout, `"stopped":true`))
		testing.expect(t, strings.contains(c.stdout, `"was_running":true`))
	}

	thread.join(d_th)
	thread.destroy(d_th)
	_browser_daemon_destroy(d)

	// 8. Verify ZERO lingering Chrome processes and ZERO lingering socket/state files!
	testing.expect(t, !bproc.is_pid_alive(chrome_pid), "Chrome leader PID must be dead after stop")
	if chrome_pgid > 1 {
		testing.expect(t, !bproc.has_live_process_in_pgid(chrome_pgid, alloc), "zero lingering Chrome helper processes in PGID")
	}
	testing.expect(t, !os.exists(sock_copy), "daemon socket must be removed")
	testing.expect(t, !os.exists(state_copy), "daemon state must be removed")

	// 9. `mimir browser status` now cleanly reports stopped again.
	{
		c := _run_capture({"browser", "status", "--session", "live-s1"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c.stdout, "stopped"))
	}
}

// =============================================================================
// Track T7: `mimir test mutate`, `mimir test fuzz`, and Red-Team P0/P1 Tests
// =============================================================================

@(test)
test_mutate_cli_dry_run_live_and_min_score :: proc(t: ^testing.T) {
	alloc := context.allocator

	tmp_dir, tmp_err := os.make_directory_temp("", "mimir-cli-mutate-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	// Write a tiny real JS module with two arithmetic expressions:
	//   - `a + b` (covered & killed by test)
	//   - `a - b` in `diff(a, b)` where the test only asserts `typeof diff(3, 1) === 'number'` -> SURVIVES!
	_write_file(
		t,
		tmp_dir,
		{"src", "calc.mjs"},
		"export function add(a, b) { return a + b; }\nexport function diff(a, b) { return a - b; }\n",
		alloc,
	)

	// Zero-dependency Node shim mimicking Vitest JSON reporter + dry-run coverage against real Mimir schemata!
	_write_file(
		t,
		tmp_dir,
		{"fake-vitest.mjs"},
		`import fs from 'node:fs';
import path from 'node:path';
import { pathToFileURL } from 'node:url';

const args = process.argv.slice(2);
let outFile = '';
let cfgFile = '';
for (let i = 0; i < args.length; i++) {
  if (args[i].startsWith('--outputFile=')) outFile = args[i].slice('--outputFile='.length);
  else if (args[i] === '--config' && i + 1 < args.length) cfgFile = args[++i];
}

const runDir = path.dirname(cfgFile);
const manifest = JSON.parse(fs.readFileSync(path.join(runDir, 'manifest.json'), 'utf8'));
const entry = manifest.files[0];
const mode = process.env.MIMIR_MUTATE_MODE || 'run';
const covDir = process.env.MIMIR_MUTATE_COV_DIR || path.join(runDir, 'cov');
const activeId = Number(process.env.MIMIR_ACTIVE_MUTANT || '0');

const hits = new Set();
globalThis.__mm = (id) => {
  if (mode === 'dry-run') {
    hits.add(id);
    return false;
  }
  return id === activeId;
};

const mod = await import(pathToFileURL(entry.schemataPath).href + '?r=' + Math.random());
let failed = false;
let failMsg = '';
try {
  if (mod.add(2, 3) !== 5) {
    failed = true;
    failMsg = 'expected add(2, 3) to equal 5';
  }
  if (typeof mod.diff(4, 2) !== 'number') {
    failed = true;
    failMsg = 'expected diff to return a number';
  }
} catch (err) {
  failed = true;
  failMsg = String(err && err.message || err);
}

if (mode === 'dry-run') {
  fs.mkdirSync(covDir, { recursive: true });
  const rec = {
    type: 'test',
    file: path.join(process.cwd(), 'src', 'calc.test.mjs'),
    name: 'calc',
    duration_ms: 5,
    ids: Array.from(hits),
  };
  fs.writeFileSync(path.join(covDir, 'cov-fake.ndjson'), JSON.stringify(rec) + '\n');
}

const report = {
  success: !failed,
  numTotalTests: 1,
  numPassedTests: failed ? 0 : 1,
  numFailedTests: failed ? 1 : 0,
  numPendingTests: 0,
  numTodoTests: 0,
  numTotalTestSuites: 1,
  numPassedTestSuites: failed ? 0 : 1,
  numFailedTestSuites: failed ? 1 : 0,
  testResults: [{
    name: path.join(process.cwd(), 'src', 'calc.test.mjs'),
    status: failed ? 'failed' : 'passed',
    assertionResults: [{
      ancestorTitles: ['calc'],
      title: 'adds and diffs',
      status: failed ? 'failed' : 'passed',
      failureMessages: failed ? [failMsg] : [],
    }],
  }],
};
if (outFile) fs.writeFileSync(outFile, JSON.stringify(report));
process.exit(failed ? 1 : 0);
`,
		alloc,
	)

	// 1. Without a configured runner -> X9422 runner unavailable -> exit 2.
	{
		c := _run_capture({"test", "mutate", "--no-type-check", "--no-cache", "--json"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, strings.contains(c.stdout, `"code":"X9422"`), "missing runner must emit X9422 JSONL")
	}

	// Write mimir.toml pointing [test].runner_cmd to our zero-dep Node Vitest shim.
	_write_file(
		t,
		tmp_dir,
		{"mimir.toml"},
		"[workspace]\n" +
		"include = [\"src/**\"]\n" +
		"ignore = [\".git/**\", \"node_modules/**\", \".mimir/**\"]\n" +
		"respect_gitignore = true\n" +
		"threads = 1\n" +
		"\n" +
		"[test]\n" +
		"runner = \"custom\"\n" +
		"runner_cmd = [\"node\", \"fake-vitest.mjs\"]\n" +
		"\n" +
		"[test.mutate]\n" +
		"include = [\"src/**\"]\n" +
		"mutators = [\"arithmetic\"]\n" +
		"type_check = false\n" +
		"cache = false\n",
		alloc,
	)

	// 2. `--dry-run --json` discovers mutants & runs dry-run coverage without executing mutations -> exit 0!
	{
		c := _run_capture({"test", "mutate", "--dry-run", "--json"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "dry-run failed: code=%v stderr=%q stdout=%q", c.code, c.stderr, c.stdout)
		testing.expect(t, strings.contains(c.stdout, `"type":"mutate_summary"`))
		testing.expect(t, strings.contains(c.stdout, `"ok":true`))
		testing.expect(t, strings.contains(c.stdout, `"pending":2`), "arithmetic mutants must remain pending after --dry-run")
	}

	// 3. Live mutation run (JSONL): 1 killed (`a + b` -> `a - b`), 1 survived (`a - b` -> `a + b`), score 50.0%!
	//    Informative default -> exits 0 even with a surviving mutant!
	{
		c := _run_capture({"test", "mutate", "--mutators", "arithmetic", "--json"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "live mutate expected informative exit 0, got %v (stderr=%q stdout=%q)", c.code, c.stderr, c.stdout)
		testing.expect(t, strings.contains(c.stdout, `"killed":1`), "expected 1 killed mutant")
		testing.expect(t, strings.contains(c.stdout, `"survived":1`), "expected 1 survived mutant")
		testing.expect(t, strings.contains(c.stdout, `"score":50.00`), "expected 50.00% Stryker score")

		// Validate every JSONL line is strict RFC 8259 JSON.
		a: arena.Arena
		testing.expect_value(t, arena.init(&a, {mode = .Growing_VM, reserve_size = 256 * mem.Kilobyte}), nil)
		defer arena.destroy(&a)
		lines := strings.split(strings.trim_space(c.stdout), "\n", alloc)
		defer delete(lines, alloc)
		for ln in lines {
			arena.reset(&a)
			sf := source.Source_File{text = ln}
			pr := json.parse(&a, &sf, nil, json.JSON_OPTIONS_STRICT)
			testing.expectf(t, !pr.has_errors && pr.doc != nil && pr.doc.has_root, "invalid mutate JSONL: %q", ln)
		}
	}

	// 4. Compact output prints score & SURVIVED line cleanly, exits 0.
	{
		c := _run_capture({"test", "mutate", "--mutators", "arithmetic"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c.stdout, "mutate: score=50.0%"))
		testing.expect(t, strings.contains(c.stdout, "SURVIVED src/calc.mjs"))
	}

	// 5. Optional `--min-score` CI gating: 80 fails with exit 1; 40 passes with exit 0!
	{
		c_fail := _run_capture({"test", "mutate", "--mutators", "arithmetic", "--min-score", "80"}, tmp_dir, alloc)
		defer _capture_destroy(&c_fail)
		testing.expect_value(t, c_fail.code, Exit_Code.Diag_Error)
		testing.expect(t, strings.contains(c_fail.stderr, "--min-score"))

		c_pass := _run_capture({"test", "mutate", "--mutators", "arithmetic", "--min-score", "40"}, tmp_dir, alloc)
		defer _capture_destroy(&c_pass)
		testing.expect_value(t, c_pass.code, Exit_Code.Ok)
	}
}

@(test)
test_fuzz_cli_live_discovery_shrink_repro_and_regression :: proc(t: ^testing.T) {
	alloc := context.allocator

	// Duration parser unit checks.
	{
		d1, ok1 := _parse_fuzz_duration_ms("500ms")
		testing.expect(t, ok1 && d1 == 500)
		d2, ok2 := _parse_fuzz_duration_ms("5s")
		testing.expect(t, ok2 && d2 == 5000)
		d3, ok3 := _parse_fuzz_duration_ms("2m")
		testing.expect(t, ok3 && d3 == 120_000)
		d4, ok4 := _parse_fuzz_duration_ms("2500")
		testing.expect(t, ok4 && d4 == 2500)
		_, ok_bad := _parse_fuzz_duration_ms("0s")
		testing.expect(t, !ok_bad)
	}

	tmp_dir, tmp_err := os.make_directory_temp("", "mimir-cli-fuzz-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	// Deliberate bug: throws on any negative number (trivial for fuzzer to find & shrink deterministically!).
	_write_file(
		t,
		tmp_dir,
		{"src", "buggy.ts"},
		"export function checkNonNeg(x: number): number {\n" +
		"  if (x < 0) {\n" +
		"    throw new Error('negative input not allowed');\n" +
		"  }\n" +
		"  return x + 1;\n" +
		"}\n",
		alloc,
	)

	// 1. Live fuzzing via Node v22 discovers bug, shrinks it, persists crash JSON, exits 1!
	crash_file := ""
	defer delete(crash_file, alloc)
	{
		c := _run_capture(
			{"test", "fuzz", "src/buggy.ts#checkNonNeg", "--runs", "200", "--seed", "42", "--allow-throws", "none", "--json"},
			tmp_dir,
			alloc,
		)
		defer _capture_destroy(&c)
		testing.expectf(t, c.code == .Diag_Error, "expected exit 1 on fuzz bug, got %v (stderr=%q stdout=%q)", c.code, c.stderr, c.stdout)
		testing.expect(t, strings.contains(c.stdout, `"type":"fuzz_summary"`))
		testing.expect(t, strings.contains(c.stdout, `"type":"fuzz_finding"`))

		// Parse strict JSONL and extract persisted crash_file!
		a: arena.Arena
		testing.expect_value(t, arena.init(&a, {mode = .Growing_VM, reserve_size = 256 * mem.Kilobyte}), nil)
		defer arena.destroy(&a)
		lines := strings.split(strings.trim_space(c.stdout), "\n", alloc)
		defer delete(lines, alloc)
		for ln in lines {
			arena.reset(&a)
			sf := source.Source_File{text = ln}
			pr := json.parse(&a, &sf, nil, json.JSON_OPTIONS_STRICT)
			testing.expectf(t, !pr.has_errors && pr.doc != nil && pr.doc.has_root, "invalid fuzz JSONL: %q", ln)
			if obj, ok := json.value_object(&pr.doc.root); ok {
				if typ, tok := json.object_get_string(obj, "type"); tok && typ == "fuzz_finding" {
					if cf, has_cf := json.object_get_string(obj, "crash_file"); has_cf && len(cf) > 0 {
						crash_file, _ = strings.clone(cf, alloc)
					}
				}
			}
		}
		testing.expect(t, len(crash_file) > 0 && os.is_file(crash_file), "fuzz must persist crash_file on disk")
	}

	// 2. `--repro <crash-file>` reproduces the bug -> exits 1!
	{
		c := _run_capture({"test", "fuzz", "--repro", crash_file, "--allow-throws", "none", "--json"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expectf(t, c.code == .Diag_Error, "repro before fix expected exit 1, got %v (stdout=%q)", c.code, c.stdout)
		testing.expect(t, strings.contains(c.stdout, `"passed":false`))
	}

	// 3. `--regression` (no positional args -> scans .mimir/cache/fuzz/crashes/) -> exits 1!
	{
		c := _run_capture({"test", "fuzz", "--regression", "--allow-throws", "none", "--json"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expectf(t, c.code == .Diag_Error, "regression before fix expected exit 1, got %v (stdout=%q)", c.code, c.stdout)
	}

	// 4. Fix the bug -> `--repro` AND `--regression` now both pass with exit 0!
	_write_file(
		t,
		tmp_dir,
		{"src", "buggy.ts"},
		"export function checkNonNeg(x: number): number {\n" +
		"  return Math.abs(x) + 1;\n" +
		"}\n",
		alloc,
	)
	{
		c_repro := _run_capture({"test", "fuzz", "--repro", crash_file, "--allow-throws", "none", "--json"}, tmp_dir, alloc)
		defer _capture_destroy(&c_repro)
		testing.expectf(t, c_repro.code == .Ok, "repro after fix expected exit 0, got %v (stderr=%q stdout=%q)", c_repro.code, c_repro.stderr, c_repro.stdout)
		testing.expect(t, strings.contains(c_repro.stdout, `"passed":true`))

		c_reg := _run_capture({"test", "fuzz", "--regression", "--allow-throws", "none"}, tmp_dir, alloc)
		defer _capture_destroy(&c_reg)
		testing.expectf(t, c_reg.code == .Ok, "regression after fix expected exit 0, got %v (stderr=%q stdout=%q)", c_reg.code, c_reg.stderr, c_reg.stdout)
		testing.expect(t, strings.contains(c_reg.stdout, "fuzz PASS"))
	}
}

@(private = "file")
_CLI_REDTEAM_HTML :: `<!doctype html>
<html>
<head><title>RedTeam Fixture</title></head>
<body>
  <button id="b1" data-cy="custom-btn" type="button">First</button>
  <button id="b2" type="button">Second</button>
  <p id="out">initial</p>
  <script>
    document.getElementById('b1').addEventListener('click', () => {
      document.getElementById('out').textContent = 'clicked-cy';
    });
    if (location.search.includes('console_err=1')) {
      console.error('deliberate-console-boom');
    }
  </script>
</body>
</html>`

@(private = "file")
_CLI_RedTeam_HTTP_Server :: struct {
	listener: net.TCP_Socket,
	port:     int,
	stop:     bool,
}

@(private = "file")
_cli_redteam_http_server_proc :: proc(t: ^thread.Thread) {
	srv := (^_CLI_RedTeam_HTTP_Server)(t.data)
	for !sync.atomic_load_explicit(&srv.stop, .Acquire) {
		sock, _, err := net.accept_tcp(srv.listener)
		if err != nil {
			break
		}
		_ = net.set_option(sock, .Receive_Timeout, 150 * time.Millisecond)
		_ = net.set_option(sock, .Send_Timeout, 1 * time.Second)
		req_buf: [2048]u8
		n, rerr := net.recv_tcp(sock, req_buf[:])
		if rerr == nil && n > 0 {
			body := _CLI_REDTEAM_HTML
			hdr := fmt.aprintf(
				"HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: %d\r\nConnection: close\r\n\r\n",
				len(body),
				allocator = context.allocator,
			)
			_, _ = net.send_tcp(sock, transmute([]u8)hdr)
			_, _ = net.send_tcp(sock, transmute([]u8)body)
			delete(hdr, context.allocator)
		}
		net.close(sock)
	}
}

@(test)
test_redteam_t6_p0_and_p1_regressions :: proc(t: ^testing.T) {
	alloc := context.allocator

	// 1. P0-7: test_core compact formatter never leaks stray JSONL fragments.
	{
		sb: strings.Builder
		strings.builder_init(&sb, alloc)
		defer strings.builder_destroy(&sb)
		res := test_core.Test_Run_Result{
			status      = .Runner_Error,
			stderr_tail = "fatal error",
			stdout_tail = "partial out",
		}
		test_core.format_run_result_compact(strings.to_writer(&sb), &res)
		out := strings.to_string(sb)
		testing.expect(t, !strings.contains(out, `,"stderr_tail":`))
		testing.expect(t, !strings.contains(out, `,"stdout_tail":`))
		testing.expect(t, strings.contains(out, "stderr: fatal error\n"))
		testing.expect(t, strings.contains(out, "stdout: partial out\n"))
	}

	// 2. P1-2: `_wrap_scenario_with_video` skips double-wrapping if `.Record_Start` already present.
	{
		sc, msg, perr := runner.parse_scenario_json(`[{"action":"record_start"},{"action":"reload"},{"action":"record_stop"}]`, alloc)
		delete(msg, alloc)
		testing.expect_value(t, perr, runner.Runner_Error.None)
		defer runner.scenario_destroy(&sc)
		testing.expect(t, _wrap_scenario_with_video(&sc))
		testing.expect_value(t, len(sc.steps), 3)
	}

	// Live Chrome regressions (P0-1, P0-2, P0-5, P0-8, P0-10, P0-11, P1-1, P1-5, P1-7).
	disc, derr := bproc.discover_browser({}, alloc)
	defer bproc.discover_result_destroy(&disc)
	if derr != .None {
		return
	}

	listener, lerr := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	testing.expect(t, lerr == nil)
	if lerr != nil {
		return
	}
	ep, eperr := net.bound_endpoint(listener)
	testing.expect(t, eperr == nil)

	http_srv := _CLI_RedTeam_HTTP_Server{listener = listener, port = ep.port}
	srv_th := thread.create(_cli_redteam_http_server_proc)
	srv_th.data = &http_srv
	thread.start(srv_th)
	defer {
		sync.atomic_store_explicit(&http_srv.stop, true, .Release)
		_ = net.shutdown(http_srv.listener, .Both)
		if wake_s, werr := net.dial_tcp_from_endpoint(
			net.Endpoint{address = net.IP4_Loopback, port = http_srv.port},
		); werr == nil {
			net.close(wake_s)
		}
		net.close(http_srv.listener)
		thread.join(srv_th)
		thread.destroy(srv_th)
	}

	tmp_dir, tmp_err := os.make_directory_temp("", "mimir-cli-rt6-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	// Write mimir.toml with a BOGUS default url ("http://127.0.0.1:1") and custom testid_attr = "data-cy"!
	// Scenario `.e2e.toml` sets its OWN valid `base_url` + `timeout_ms` — proving P0-8 & P0-11!
	_write_file(
		t,
		tmp_dir,
		{"mimir.toml"},
		"[workspace]\n" +
		"include = [\"src/**\"]\n" +
		"ignore = [\".git/**\", \"node_modules/**\", \".mimir/**\"]\n" +
		"respect_gitignore = true\n" +
		"threads = 1\n" +
		"\n" +
		"[test.e2e]\n" +
		"url = \"http://127.0.0.1:1\"\n" +
		"testid_attr = \"data-cy\"\n" +
		"navigation_timeout_ms = 15000\n" +
		"expect_timeout_ms = 2000\n" +
		"action_timeout_ms = 2000\n" +
		"fail_on_console_error = true\n",
		alloc,
	)

	toml_sc := fmt.aprintf(
		"name = \"scenario-precedence\"\n" +
		"base_url = \"http://127.0.0.1:%d\"\n" +
		"timeout_ms = 4000\n" +
		"\n" +
		"[[steps]]\n" +
		"action = \"goto\"\n" +
		"url = \"/?console_err=1\"\n" +
		"\n" +
		"[[steps]]\n" +
		"action = \"click\"\n" +
		"selector = \"testid=custom-btn\"\n" +
		"\n" +
		"[[steps]]\n" +
		"action = \"expect\"\n" +
		"assert = \"text\"\n" +
		"selector = \"#out\"\n" +
		"text = \"clicked-cy\"\n",
		ep.port,
		allocator = alloc,
	)
	defer delete(toml_sc, alloc)
	_write_file(t, tmp_dir, {"tests", "e2e", "custom.e2e.toml"}, toml_sc, alloc)

	// 3a. Without `--no-fail-on-console-error`: console.error fails with X9475 (exit 1),
	//     yet `base_url` AND `testid=custom-btn` (`data-cy`) succeeded on steps 0..2!
	{
		c := _run_capture({"test", "e2e", "tests/e2e/custom.e2e.toml", "--json"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Diag_Error)
		testing.expect(t, strings.contains(c.stdout, `"passed_steps":3`), "scenario base_url + data-cy testid_attr must pass all 3 steps")
		testing.expect(t, strings.contains(c.stdout, `"X9475"`), "console error must trigger X9475")
	}

	// 3b. With `--no-fail-on-console-error`: same scenario passes cleanly (exit 0)!
	{
		c := _run_capture({"test", "e2e", "tests/e2e/custom.e2e.toml", "--no-fail-on-console-error", "--json"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "--no-fail-on-console-error expected exit 0, got %v (stderr=%q stdout=%q)", c.code, c.stderr, c.stdout)
		testing.expect(t, strings.contains(c.stdout, `"passed":true`))
	}

	// 4. Live daemon regressions: multi-line --steps JSON (P0-1), ambiguous expect negate/hidden (P0-2),
	//    --timeout-ms firing cleanly on daemon (P0-5), delta fail_on_console_error (P1-1), browser_run JSONL (P1-5)!
	d, init_detail, init_err := _browser_daemon_init(
		_Browser_Daemon_Config{
			workspace_root = tmp_dir,
			session_name   = "rt6",
			viewport       = "1280x720",
			testid_attr    = "data-cy",
			idle_timeout_s = 60,
			ready_pipe_fd  = -1,
			browser_opts   = bproc.Chrome_Options{
				browser_path = disc.path,
				sandbox      = .Auto,
				headed       = false,
			},
		},
		alloc,
	)
	delete(init_detail, alloc)
	testing.expect(t, init_err == .None && d != nil)
	if init_err != .None || d == nil {
		return
	}

	d_th := thread.create(_cli_daemon_thread_proc)
	d_th.data = d
	thread.start(d_th)
	defer {
		_browser_daemon_request_stop(d)
		thread.join(d_th)
		thread.destroy(d_th)
		_browser_daemon_destroy(d)
	}

	// 4a. P0-1 + P1-5: Multi-line `--steps` JSON works cleanly over newline-delimited IPC and emits `"type":"browser_run"` + `"session":"rt6"`!
	multiline_steps := fmt.aprintf(
		"[\n  {{\n    \"action\": \"goto\",\n    \"url\": \"http://127.0.0.1:%d/\"\n  }},\n  {{\n    \"action\": \"click\",\n    \"selector\": \"testid=custom-btn\"\n  }}\n]",
		ep.port,
		allocator = alloc,
	)
	defer delete(multiline_steps, alloc)
	{
		c := _run_capture({"browser", "run", "--session", "rt6", "--steps", multiline_steps, "--json"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "multiline --steps failed: code=%v stderr=%q stdout=%q", c.code, c.stderr, c.stdout)
		testing.expect(t, strings.contains(c.stdout, `"type":"browser_run"`))
		testing.expect(t, strings.contains(c.stdout, `"session":"rt6"`))
		testing.expect(t, strings.contains(c.stdout, `"passed":true`))
	}

	// 4b. P0-2: `expect` with `negate: true` AND `hidden` on ambiguous locator (`button` matching 2 elements!)
	//     MUST FAIL cleanly with X9455 (NEVER false-pass!).
	{
		c_neg := _run_capture(
			{"browser", "run", "--session", "rt6", "--steps", `[{"action":"expect","assert":"visible","selector":"button","negate":true,"timeout_ms":200}]`, "--json"},
			tmp_dir,
			alloc,
		)
		defer _capture_destroy(&c_neg)
		testing.expect_value(t, c_neg.code, Exit_Code.Diag_Error)
		testing.expect(t, strings.contains(c_neg.stdout, `"X9455"`), "negated expect on ambiguous locator must fail with X9455")

		c_hid := _run_capture(
			{"browser", "run", "--session", "rt6", "--steps", `[{"action":"expect","assert":"hidden","selector":"button","timeout_ms":200}]`, "--json"},
			tmp_dir,
			alloc,
		)
		defer _capture_destroy(&c_hid)
		testing.expect_value(t, c_hid.code, Exit_Code.Diag_Error)
		testing.expect(t, strings.contains(c_hid.stdout, `"X9455"`), "hidden expect on ambiguous locator must fail with X9455")
	}

	// 4c. P0-5: `--timeout-ms 150` fires cleanly on the daemon (exit 1, NOT IPC disconnect exit 3!).
	{
		c := _run_capture(
			{"browser", "run", "--session", "rt6", "expect", "visible", "#does-not-exist", "--timeout-ms", "150", "--json"},
			tmp_dir,
			alloc,
		)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Diag_Error)
		testing.expect(t, strings.contains(c.stdout, `"type":"browser_run"`))
		testing.expect(t, strings.contains(c.stdout, `"passed":false`))
	}

	// 4d. P1-1: Scenario-level `fail_on_console_error: true` in `browser run --steps` fails with X9475 on delta console.error!
	console_steps := fmt.aprintf(
		`{{"fail_on_console_error":true,"steps":[{{"action":"goto","url":"http://127.0.0.1:%d/?console_err=1"}}]}}`,
		ep.port,
		allocator = alloc,
	)
	defer delete(console_steps, alloc)
	{
		c := _run_capture({"browser", "run", "--session", "rt6", "--steps", console_steps, "--json"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Diag_Error)
		testing.expect(t, strings.contains(c.stdout, `"X9475"`), "daemon fail_on_console_error must trigger X9475")
	}
}

@(test)
test_live_detached_browser_start_status_run_stop_binary :: proc(t: ^testing.T) {
	alloc := context.allocator

	// Exercise the REAL detached `mimir browser start` (`spawn_detached_self`) -> `status` -> `run` -> `stop`
	// lifecycle when `./bin/mimir` is built (skips cleanly if `make build` hasn't produced bin/mimir yet).
	bin_path := ""
	if os.is_file("bin/mimir") {
		if abs_b, aerr := os.get_absolute_path("bin/mimir", alloc); aerr == nil {
			bin_path = abs_b
		}
	} else if os.is_file("../../bin/mimir") {
		if abs_b, aerr := os.get_absolute_path("../../bin/mimir", alloc); aerr == nil {
			bin_path = abs_b
		}
	}
	if len(bin_path) == 0 {
		return
	}
	defer delete(bin_path, alloc)

	disc, derr := bproc.discover_browser({}, alloc)
	defer bproc.discover_result_destroy(&disc)
	if derr != .None {
		return
	}

	listener, lerr := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	testing.expect(t, lerr == nil)
	if lerr != nil {
		return
	}
	ep, eperr := net.bound_endpoint(listener)
	testing.expect(t, eperr == nil)

	http_srv := _CLI_RedTeam_HTTP_Server{listener = listener, port = ep.port}
	srv_th := thread.create(_cli_redteam_http_server_proc)
	srv_th.data = &http_srv
	thread.start(srv_th)
	defer {
		sync.atomic_store_explicit(&http_srv.stop, true, .Release)
		_ = net.shutdown(http_srv.listener, .Both)
		if wake_s, werr := net.dial_tcp_from_endpoint(
			net.Endpoint{address = net.IP4_Loopback, port = http_srv.port},
		); werr == nil {
			net.close(wake_s)
		}
		net.close(http_srv.listener)
		thread.join(srv_th)
		thread.destroy(srv_th)
	}

	tmp_dir, tmp_err := os.make_directory_temp("", "mimir-cli-detached-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	page_url := fmt.aprintf("http://127.0.0.1:%d/", ep.port, allocator = alloc)
	defer delete(page_url, alloc)

	// 1. Detached `mimir browser start --session det1 --url <page_url> --json` (exercises spawn_detached_self + P0-4 IPC goto!).
	{
		st, out, err_b, perr := os.process_exec(os.Process_Desc{
			working_dir = tmp_dir,
			command     = []string{bin_path, "browser", "start", "--session", "det1", "--url", page_url, "--json"},
		}, alloc)
		defer delete(out, alloc)
		defer delete(err_b, alloc)
		testing.expectf(t, perr == nil && st.exited && st.exit_code == 0, "detached browser start failed: code=%d stderr=%q stdout=%q", st.exit_code, string(err_b), string(out))
		testing.expect(t, strings.contains(string(out), `"type":"browser_start"`))
		testing.expect(t, strings.contains(string(out), `"already_running":false`))
	}

	// Ensure stop always cleans up even if an intermediate assertion fails.
	defer {
		_, so, se, _ := os.process_exec(os.Process_Desc{
			working_dir = tmp_dir,
			command     = []string{bin_path, "browser", "stop", "--session", "det1"},
		}, alloc)
		delete(so, alloc)
		delete(se, alloc)
	}

	// 2. `status` reports running + chrome up + initial URL loaded!
	{
		st, out, err_b, perr := os.process_exec(os.Process_Desc{
			working_dir = tmp_dir,
			command     = []string{bin_path, "browser", "status", "--session", "det1", "--json"},
		}, alloc)
		defer delete(out, alloc)
		defer delete(err_b, alloc)
		testing.expectf(t, perr == nil && st.exited && st.exit_code == 0, "status failed: stderr=%q", string(err_b))
		testing.expect(t, strings.contains(string(out), `"running":true`))
		testing.expect(t, strings.contains(string(out), `"browser_running":true`))
		testing.expect(t, strings.contains(string(out), page_url))
	}

	// 3. `run` executes shorthand click + expect cleanly against detached daemon!
	{
		st, out, err_b, perr := os.process_exec(os.Process_Desc{
			working_dir = tmp_dir,
			command     = []string{bin_path, "browser", "run", "--session", "det1", "click", "#b1", "--json"},
		}, alloc)
		defer delete(out, alloc)
		defer delete(err_b, alloc)
		testing.expectf(t, perr == nil && st.exited && st.exit_code == 0, "run click failed: stderr=%q stdout=%q", string(err_b), string(out))
		testing.expect(t, strings.contains(string(out), `"type":"browser_run"`))
		testing.expect(t, strings.contains(string(out), `"passed":true`))
	}
	{
		st, out, err_b, perr := os.process_exec(os.Process_Desc{
			working_dir = tmp_dir,
			command     = []string{bin_path, "browser", "run", "--session", "det1", "expect", "text", "#out", "clicked-cy", "--json"},
		}, alloc)
		defer delete(out, alloc)
		defer delete(err_b, alloc)
		testing.expectf(t, perr == nil && st.exited && st.exit_code == 0, "run expect failed: stderr=%q stdout=%q", string(err_b), string(out))
	}

	// 4. `stop` cleanly shuts down detached daemon + Chrome and removes socket/state!
	{
		st, out, err_b, perr := os.process_exec(os.Process_Desc{
			working_dir = tmp_dir,
			command     = []string{bin_path, "browser", "stop", "--session", "det1", "--json"},
		}, alloc)
		defer delete(out, alloc)
		defer delete(err_b, alloc)
		testing.expectf(t, perr == nil && st.exited && st.exit_code == 0, "stop failed: stderr=%q", string(err_b))
		testing.expect(t, strings.contains(string(out), `"stopped":true`))
		testing.expect(t, strings.contains(string(out), `"was_running":true`))
	}

	// 5. `status` confirms stopped!
	{
		st, out, err_b, perr := os.process_exec(os.Process_Desc{
			working_dir = tmp_dir,
			command     = []string{bin_path, "browser", "status", "--session", "det1", "--json"},
		}, alloc)
		defer delete(out, alloc)
		defer delete(err_b, alloc)
		testing.expect(t, perr == nil && st.exited && st.exit_code == 0)
		testing.expect(t, strings.contains(string(out), `"running":false`))
	}
}

@(test)
test_cli_unified_custom_cache_dir_and_config_migration :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp_dir, tmp_err := os.make_directory_temp("", "mimir-cli-cache-mig-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	// 1. Legacy `mimir.toml` with `[map].cache_dir = ".custom-cache"` -> `validate` emits X9105 with migration hint,
	//    `config diff` reports missing `[workspace].cache_dir` + unknown `[map].cache_dir`,
	//    and `config sync --merge` upgrades cleanly preserving `.custom-cache` under `[workspace]`!
	_write_file(t, tmp_dir, {"mimir.toml"}, `[workspace]
include = ["src/**"]
ignore = [".git/**", "node_modules/**"]
respect_gitignore = true
threads = 1

[fmt]
line_width = 100
indent_style = "space"
indent_width = 2
quotes = "double"
semicolons = "always"
trailing_commas = "all"
html_whitespace = "css"
import_order = ""
css_order = ""

[map]
cache_dir = ".custom-cache"
include_locals = false
max_file_size = 4194304
test_patterns = ["**/*.test.*"]
entry_points = []
`, alloc)
	_write_file(t, tmp_dir, {"src", "math.mjs"}, "export function add(a, b) {\n\treturn a + b;\n}\nexport function unusedExport(x) {\n\treturn x * 2;\n}\n", alloc)
	_write_file(t, tmp_dir, {"src", "math.test.mjs"}, `import test from "node:test";
import assert from "node:assert/strict";
import { add } from "./math.mjs";
test("adds numbers", () => {
	assert.equal(add(2, 3), 5);
});
`, alloc)
	_write_file(t, tmp_dir, {"src", "math.fuzz.mjs"}, `export function fuzzAdd(x) {
	if (typeof x === "number" && x > 10) {
		throw new Error("boom");
	}
}
`, alloc)

	{
		c_val := _run_capture({"validate"}, tmp_dir, alloc)
		defer _capture_destroy(&c_val)
		testing.expect_value(t, c_val.code, Exit_Code.Diag_Error)
		testing.expect(t, strings.contains(c_val.stdout, "X9105"))
		testing.expect(t, strings.contains(c_val.stdout, "cache_dir moved from [map] to [workspace]"))
	}

	{
		c_diff := _run_capture({"config", "diff", "--json"}, tmp_dir, alloc)
		defer _capture_destroy(&c_diff)
		testing.expect_value(t, c_diff.code, Exit_Code.Diag_Error)
		testing.expect(t, strings.contains(c_diff.stdout, `"section":"workspace","key":"cache_dir"`))
		testing.expect(t, strings.contains(c_diff.stdout, `"section":"map","key":"cache_dir"`))
	}

	{
		c_sync := _run_capture({"config", "sync", "--merge"}, tmp_dir, alloc)
		defer _capture_destroy(&c_sync)
		testing.expectf(t, c_sync.code == .Ok, "config sync --merge failed: stdout=%s stderr=%s", c_sync.stdout, c_sync.stderr)
	}

	{
		c_val2 := _run_capture({"validate"}, tmp_dir, alloc)
		defer _capture_destroy(&c_val2)
		testing.expectf(t, c_val2.code == .Ok, "post-migration validate failed: stdout=%s stderr=%s", c_val2.stdout, c_val2.stderr)
	}

	// 2. Verify `mimir map` honors migrated `[workspace].cache_dir = ".custom-cache"` -> `.custom-cache/map/index.v1.sqlite` + `.custom-cache/.gitignore`!
	{
		c_map := _run_capture({"map"}, tmp_dir, alloc)
		defer _capture_destroy(&c_map)
		testing.expectf(t, c_map.code == .Ok, "mimir map failed: stderr=%s", c_map.stderr)

		map_db, _ := os.join_path({tmp_dir, ".custom-cache", "map", "index.v1.sqlite"}, alloc)
		defer delete(map_db, alloc)
		testing.expect(t, os.is_file(map_db), "map DB must live under .custom-cache/map/index.v1.sqlite")

		gi_path, _ := os.join_path({tmp_dir, ".custom-cache", ".gitignore"}, alloc)
		defer delete(gi_path, alloc)
		gi_data, gi_err := os.read_entire_file(gi_path, alloc)
		testing.expect_value(t, gi_err, nil)
		defer delete(gi_data, alloc)
		testing.expect_value(t, string(gi_data), "*\n")

		mimir_dir, _ := os.join_path({tmp_dir, ".mimir"}, alloc)
		defer delete(mimir_dir, alloc)
		testing.expect(t, !os.exists(mimir_dir), "custom cache_dir must not create .mimir/")
	}

	// 3. Verify `mimir test --runner node --coverage --json` uses `.custom-cache/test/` AND joins `.custom-cache/map/index.v1.sqlite`!
	{
		c_test := _run_capture({"test", "--runner", "node", "--coverage", "--json", "src/math.test.mjs"}, tmp_dir, alloc)
		defer _capture_destroy(&c_test)
		testing.expectf(t, c_test.code == .Ok, "mimir test --coverage failed: stdout=%s stderr=%s", c_test.stdout, c_test.stderr)
		testing.expect(t, strings.contains(c_test.stdout, `"map_joined":true`), "coverage must join .custom-cache/map/index.v1.sqlite")
		testing.expect(t, strings.contains(c_test.stdout, "unusedExport"), "uncovered export must be surfaced via custom cache_dir map join")

		test_cache_dir, _ := os.join_path({tmp_dir, ".custom-cache", "test"}, alloc)
		defer delete(test_cache_dir, alloc)
		testing.expect(t, os.is_directory(test_cache_dir), "test sandbox parent must live under .custom-cache/test")

		mimir_dir, _ := os.join_path({tmp_dir, ".mimir"}, alloc)
		defer delete(mimir_dir, alloc)
		testing.expect(t, !os.exists(mimir_dir), "test with custom cache_dir must not create .mimir/")
	}

	// 4. Verify `mimir test mutate` stores its incremental cache DB under `.custom-cache/mutate/mutate.v1.sqlite`!
	{
		_write_file(t, tmp_dir, {"fake-vitest.mjs"}, `import fs from "node:fs";
import { add } from "./src/math.mjs";
const args = process.argv.slice(2);
let outFile = "";
for (let i = 0; i < args.length; i++) {
  if (args[i].startsWith("--outputFile=")) outFile = args[i].slice("--outputFile=".length);
  else if (args[i] === "--outputFile" && i + 1 < args.length) outFile = args[++i];
}
const failed = add(2, 3) !== 5;
const report = {
  success: !failed,
  numTotalTests: 1,
  numPassedTests: failed ? 0 : 1,
  numFailedTests: failed ? 1 : 0,
  testResults: [{
    name: process.cwd() + "/src/math.test.mjs",
    status: failed ? "failed" : "passed",
    assertionResults: [{ fullName: "adds numbers", title: "adds numbers", status: failed ? "failed" : "passed", duration: 1 }],
  }],
};
if (outFile) fs.writeFileSync(outFile, JSON.stringify(report));
process.exit(failed ? 1 : 0);
`, alloc)
		_write_file(t, tmp_dir, {"mimir.toml"}, `[workspace]
include = ["src/**"]
ignore = [".git/**", "node_modules/**"]
cache_dir = ".custom-cache"
respect_gitignore = true
threads = 1

[test]
runner = "custom"
runner_cmd = ["node", "fake-vitest.mjs"]

[test.mutate]
include = ["src/math.mjs"]
exclude = ["**/*.test.*", "**/*.fuzz.*"]
mutators = ["arithmetic"]
type_check = false
cache = true
`, alloc)
		c_mut := _run_capture({"test", "mutate", "src/math.mjs", "--json"}, tmp_dir, alloc)
		defer _capture_destroy(&c_mut)
		testing.expectf(t, c_mut.code == .Ok, "mimir test mutate failed: stdout=%s stderr=%s", c_mut.stdout, c_mut.stderr)

		mut_db, _ := os.join_path({tmp_dir, ".custom-cache", "mutate", "mutate.v1.sqlite"}, alloc)
		defer delete(mut_db, alloc)
		testing.expect(t, os.is_file(mut_db), "mutate cache DB must live under .custom-cache/mutate/mutate.v1.sqlite")

		mimir_dir, _ := os.join_path({tmp_dir, ".mimir"}, alloc)
		defer delete(mimir_dir, alloc)
		testing.expect(t, !os.exists(mimir_dir), "mutate with custom cache_dir must not create .mimir/")
	}

	// 5. Verify `mimir test fuzz` honors `[workspace].cache_dir = ".custom-cache"` -> `.custom-cache/fuzz/crashes/...`!
	{
		c_fuzz := _run_capture({"test", "fuzz", "src/math.fuzz.mjs#fuzzAdd", "--runs", "200", "--time-ms", "1500", "--seed", "7"}, tmp_dir, alloc)
		defer _capture_destroy(&c_fuzz)
		testing.expect_value(t, c_fuzz.code, Exit_Code.Diag_Error)

		fuzz_crashes, _ := os.join_path({tmp_dir, ".custom-cache", "fuzz", "crashes"}, alloc)
		defer delete(fuzz_crashes, alloc)
		testing.expect(t, os.is_directory(fuzz_crashes), "fuzz crashes must live under .custom-cache/fuzz/crashes")

		mimir_dir, _ := os.join_path({tmp_dir, ".mimir"}, alloc)
		defer delete(mimir_dir, alloc)
		testing.expect(t, !os.exists(mimir_dir), "fuzz with custom cache_dir must not create .mimir/")
	}
}

@(private = "file")
_cli_make_symlink :: proc(target: string, link_path: string, alloc: mem.Allocator) -> bool {
	tc, e1 := strings.clone_to_cstring(target, alloc)
	if e1 != .None {
		return false
	}
	defer delete(tc, alloc)
	lc, e2 := strings.clone_to_cstring(link_path, alloc)
	if e2 != .None {
		return false
	}
	defer delete(lc, alloc)
	return posix.symlink(tc, lc) == .OK
}

@(test)
test_f1_cli_config_sync_migration_counts_and_custom_cache_pruning :: proc(t: ^testing.T) {
	alloc := context.allocator

	// 1. QA #9 + RT-1 P2 #6: `config sync --merge` compact & JSON output when removing duplicate `[map].cache_dir`
	//    NEVER prints misleading "added 0 key(s) and 0 section(s)", and preserves inline comments on migration!
	{
		tmp_dir, tmp_err := os.make_directory_temp("", "mimir-cli-f1-sync-*", alloc)
		testing.expect_value(t, tmp_err, nil)
		defer {
			_ = os.remove_all(tmp_dir)
			delete(tmp_dir, alloc)
		}

		min_tpl := `[workspace]
include = ["src/**"]
ignore = [".git/**", "node_modules/**"]
cache_dir = ".mimir/cache"
respect_gitignore = true
threads = 1

[map]
include_locals = false
max_file_size = 4194304
test_patterns = ["**/*.test.*"]
entry_points = []
`
		_write_file(t, tmp_dir, {"tpl.toml"}, min_tpl, alloc)
		tpl_path, _ := os.join_path({tmp_dir, "tpl.toml"}, alloc)
		defer delete(tpl_path, alloc)

		// 1a. Duplicate `[map].cache_dir` while `[workspace].cache_dir` already exists -> removed_keys=1, added_keys=0!
		_write_file(t, tmp_dir, {"mimir.toml"}, `[workspace]
include = ["src/**"]
ignore = [".git/**", "node_modules/**"]
cache_dir = ".ws-custom"
respect_gitignore = true
threads = 1

[map]
cache_dir = ".old-map"
include_locals = false
max_file_size = 4194304
test_patterns = ["**/*.test.*"]
entry_points = []
`, alloc)

		c_dry := _run_capture({"config", "sync", "--merge", "--dry-run", "--template", tpl_path}, tmp_dir, alloc)
		defer _capture_destroy(&c_dry)
		testing.expect_value(t, c_dry.code, Exit_Code.Ok)
		testing.expect(t, !strings.contains(c_dry.stdout, "added 0 key(s) and 0 section(s)"), "must never print misleading 0 added summary")
		testing.expect(t, strings.contains(c_dry.stdout, "would remove 1 deprecated key(s)"), "dry-run must report deprecated key removal")
		testing.expect(t, strings.contains(c_dry.stdout, "  - map.cache_dir"))

		c_dry_j := _run_capture({"config", "sync", "--merge", "--dry-run", "--json", "--template", tpl_path}, tmp_dir, alloc)
		defer _capture_destroy(&c_dry_j)
		testing.expect_value(t, c_dry_j.code, Exit_Code.Ok)
		_expect_valid_jsonl(t, c_dry_j.stdout, 1)
		testing.expect(t, strings.contains(c_dry_j.stdout, `"removed_keys":1`))
		testing.expect(t, strings.contains(c_dry_j.stdout, `"migrated_keys":0`))

		c_apply := _run_capture({"config", "sync", "--merge", "--template", tpl_path}, tmp_dir, alloc)
		defer _capture_destroy(&c_apply)
		testing.expect_value(t, c_apply.code, Exit_Code.Ok)
		testing.expect(t, !strings.contains(c_apply.stdout, "added 0 key(s) and 0 section(s)"))
		testing.expect(t, strings.contains(c_apply.stdout, "removed 1 deprecated key(s)"))

		// 1b. Migration with trailing inline comment preserves comment & reports `migrated_keys:1`.
		_write_file(t, tmp_dir, {"mimir.toml"}, `[workspace]
include = ["src/**"]
ignore = [".git/**", "node_modules/**"]
respect_gitignore = true
threads = 1

[map]
cache_dir = ".legacy" # keep me
include_locals = false
max_file_size = 4194304
test_patterns = ["**/*.test.*"]
entry_points = []
`, alloc)

		c_mig_j := _run_capture({"config", "sync", "--merge", "--json", "--template", tpl_path}, tmp_dir, alloc)
		defer _capture_destroy(&c_mig_j)
		testing.expect_value(t, c_mig_j.code, Exit_Code.Ok)
		_expect_valid_jsonl(t, c_mig_j.stdout, 1)
		testing.expect(t, strings.contains(c_mig_j.stdout, `"migrated_keys":1`))
		testing.expect(t, strings.contains(c_mig_j.stdout, `"removed_keys":1`))

		cfg_path, _ := os.join_path({tmp_dir, "mimir.toml"}, alloc)
		defer delete(cfg_path, alloc)
		migrated_bytes, rerr := os.read_entire_file(cfg_path, alloc)
		testing.expect_value(t, rerr, nil)
		defer delete(migrated_bytes, alloc)
		testing.expect(t, strings.contains(string(migrated_bytes), `cache_dir = ".legacy" # keep me`))
	}

	// 2. RT-1 #5: Custom `[workspace].cache_dir = ".custom-cache"` MUST be pruned by `check`, `fmt`,
	//    and `lint` (including Knip `unused`) even when `respect_gitignore = false` and `.custom-cache`
	//    is NOT listed in `[workspace].ignore`!
	{
		tmp_dir, tmp_err := os.make_directory_temp("", "mimir-cli-f1-prune-*", alloc)
		testing.expect_value(t, tmp_err, nil)
		defer {
			_ = os.remove_all(tmp_dir)
			delete(tmp_dir, alloc)
		}

		_write_file(t, tmp_dir, {"mimir.toml"}, `[workspace]
include = ["**/*.ts"]
ignore = [".git/**", "node_modules/**"]
cache_dir = ".custom-cache"
respect_gitignore = false
threads = 1

[check]
tsconfig = ""
lib_dir = ""
svelte = false
astro = false
jsx = false
skip_lib_check = true
warnings_as_errors = false

[fmt]
line_width = 100
indent_style = "space"
indent_width = 2
quotes = "double"
semicolons = "always"
trailing_commas = "all"
html_whitespace = "css"
import_order = ""
css_order = ""

[lint]
type_aware = false
typos = false
unused = true
entry_points = ["src/index.ts"]
ignore_words = []
plugins = []
warnings_as_errors = false
`, alloc)

		_write_file(t, tmp_dir, {"package.json"}, "{\n  \"name\": \"prune-test\",\n  \"main\": \"src/index.ts\"\n}\n", alloc)
		_write_file(t, tmp_dir, {"src", "index.ts"}, "export const ok: number = 1;\nconsole.log(ok);\n", alloc)
		{
			c_prep := _run_capture({"fmt", "package.json", "mimir.toml"}, tmp_dir, alloc)
			defer _capture_destroy(&c_prep)
			testing.expect_value(t, c_prep.code, Exit_Code.Ok)
		}
		// Deliberately broken TS + bad formatting + `debugger` lint error + unused export inside `.custom-cache/`!
		_write_file(t, tmp_dir, {".custom-cache", "bad.ts"}, "const   x : number   =   \"not-a-number\";debugger;export const leakedUnused = x;\n", alloc)

		c_chk := _run_capture({"check"}, tmp_dir, alloc)
		defer _capture_destroy(&c_chk)
		testing.expectf(t, c_chk.code == .Ok, "mimir check walked custom cache_dir: stdout=%q stderr=%q", c_chk.stdout, c_chk.stderr)

		c_chk_dir := _run_capture({"check", "."}, tmp_dir, alloc)
		defer _capture_destroy(&c_chk_dir)
		testing.expectf(t, c_chk_dir.code == .Ok, "mimir check . walked custom cache_dir: stdout=%q stderr=%q", c_chk_dir.stdout, c_chk_dir.stderr)

		c_fmt := _run_capture({"fmt", "--check"}, tmp_dir, alloc)
		defer _capture_destroy(&c_fmt)
		testing.expectf(t, c_fmt.code == .Ok, "mimir fmt --check walked custom cache_dir: stdout=%q stderr=%q", c_fmt.stdout, c_fmt.stderr)

		c_fmt_dir := _run_capture({"fmt", "--check", "."}, tmp_dir, alloc)
		defer _capture_destroy(&c_fmt_dir)
		testing.expectf(t, c_fmt_dir.code == .Ok, "mimir fmt --check . walked custom cache_dir: stdout=%q stderr=%q", c_fmt_dir.stdout, c_fmt_dir.stderr)

		c_lint := _run_capture({"lint"}, tmp_dir, alloc)
		defer _capture_destroy(&c_lint)
		testing.expectf(t, c_lint.code == .Ok, "mimir lint (with unused=true) walked custom cache_dir: stdout=%q stderr=%q", c_lint.stdout, c_lint.stderr)

		c_lint_dir := _run_capture({"lint", "."}, tmp_dir, alloc)
		defer _capture_destroy(&c_lint_dir)
		testing.expectf(t, c_lint_dir.code == .Ok, "mimir lint . walked custom cache_dir: stdout=%q stderr=%q", c_lint_dir.stdout, c_lint_dir.stderr)
	}
}

@(test)
test_f1_cli_test_e2e_json_errors_dev_server_wiring_and_symlink_guard :: proc(t: ^testing.T) {
	alloc := context.allocator

	tmp_dir, tmp_err := os.make_directory_temp("", "mimir-cli-f1-e2e-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	_write_file(t, tmp_dir, {"mimir.toml"}, `[workspace]
include = ["src/**"]
ignore = [".git/**", "node_modules/**"]
respect_gitignore = true
threads = 1
`, alloc)

	// 1. QA #8: `--json` error envelopes on stdout for X9470 parse errors, missing scenarios, and X9451 browser not found
	//    (while keeping non-JSON stderr untouched!).
	{
		c_bad_steps_j := _run_capture({"test", "e2e", "--steps", "{not-json", "--json"}, tmp_dir, alloc)
		defer _capture_destroy(&c_bad_steps_j)
		testing.expect_value(t, c_bad_steps_j.code, Exit_Code.Usage_Or_Config)
		_expect_valid_jsonl(t, c_bad_steps_j.stdout, 1)
		testing.expect(t, strings.contains(c_bad_steps_j.stdout, `"type":"e2e_error"`))
		testing.expect(t, strings.contains(c_bad_steps_j.stdout, `"ok":false`))
		testing.expect(t, strings.contains(c_bad_steps_j.stdout, `"code":"X9470"`))

		c_bad_steps_txt := _run_capture({"test", "e2e", "--steps", "{not-json"}, tmp_dir, alloc)
		defer _capture_destroy(&c_bad_steps_txt)
		testing.expect_value(t, c_bad_steps_txt.code, Exit_Code.Usage_Or_Config)
		testing.expect_value(t, c_bad_steps_txt.stdout, "")
		testing.expect(t, len(c_bad_steps_txt.stderr) > 0)

		_write_file(t, tmp_dir, {"tests", "e2e", "broken.e2e.toml"}, "[[steps]]\naction = [invalid\n", alloc)
		c_bad_toml_j := _run_capture({"test", "e2e", "tests/e2e/broken.e2e.toml", "--json"}, tmp_dir, alloc)
		defer _capture_destroy(&c_bad_toml_j)
		testing.expect_value(t, c_bad_toml_j.code, Exit_Code.Usage_Or_Config)
		_expect_valid_jsonl(t, c_bad_toml_j.stdout, 1)
		testing.expect(t, strings.contains(c_bad_toml_j.stdout, `"type":"e2e_error"`))
		testing.expect(t, strings.contains(c_bad_toml_j.stdout, `"code":"X9470"`))

		c_missing_j := _run_capture({"test", "e2e", "tests/e2e/does-not-exist.e2e.toml", "--json"}, tmp_dir, alloc)
		defer _capture_destroy(&c_missing_j)
		testing.expect_value(t, c_missing_j.code, Exit_Code.Usage_Or_Config)
		_expect_valid_jsonl(t, c_missing_j.stdout, 1)
		testing.expect(t, strings.contains(c_missing_j.stdout, `"type":"e2e_error"`))

		c_nobrowser_j := _run_capture(
			{"test", "e2e", "--browser", "/nonexistent-mimir-chrome-bin", "--steps", `[{"action":"goto","url":"about:blank"}]`, "--json"},
			tmp_dir,
			alloc,
		)
		defer _capture_destroy(&c_nobrowser_j)
		testing.expect_value(t, c_nobrowser_j.code, Exit_Code.Usage_Or_Config)
		_expect_valid_jsonl(t, c_nobrowser_j.stdout, 1)
		testing.expect(t, strings.contains(c_nobrowser_j.stdout, `"type":"e2e_error"`))
		testing.expect(t, strings.contains(c_nobrowser_j.stdout, `"code":"X9451"`))
	}

	// Below tests require Chrome discovery so execution reaches Step 3 (dev-server wiring / pre-Chrome checks).
	disc, derr := bproc.discover_browser({}, alloc)
	defer bproc.discover_result_destroy(&disc)
	if derr != .None {
		return
	}

	// Start a lightweight loopback HTTP server returning `<h1>Mimir F1 OK</h1>`.
	listener, lerr := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	testing.expect(t, lerr == nil)
	if lerr != nil {
		return
	}
	ep, eperr := net.bound_endpoint(listener)
	testing.expect(t, eperr == nil)

	http_srv := _CLI_RedTeam_HTTP_Server{listener = listener, port = ep.port}
	srv_th := thread.create(_cli_redteam_http_server_proc)
	srv_th.data = &http_srv
	thread.start(srv_th)
	defer {
		sync.atomic_store_explicit(&http_srv.stop, true, .Release)
		_ = net.shutdown(http_srv.listener, .Both)
		if wake_s, werr := net.dial_tcp_from_endpoint(
			net.Endpoint{address = net.IP4_Loopback, port = http_srv.port},
		); werr == nil {
			net.close(wake_s)
		}
		net.close(http_srv.listener)
		thread.join(srv_th)
		thread.destroy(srv_th)
	}

	// 2. RT-2 P0-3: Fail-fast BEFORE launching Chrome on unresolved `--url auto`, `--url http://127.0.0.1:{port}`,
	//    and scenario `base_url = "http://127.0.0.1:{port}"` when no `start_command` is configured!
	{
		c_auto := _run_capture(
			{"test", "e2e", "--url", "auto", "--steps", `[{"action":"goto","url":"/"}]`, "--json"},
			tmp_dir,
			alloc,
		)
		defer _capture_destroy(&c_auto)
		testing.expect_value(t, c_auto.code, Exit_Code.Usage_Or_Config)
		_expect_valid_jsonl(t, c_auto.stdout, 1)
		testing.expect(t, strings.contains(c_auto.stdout, `"type":"e2e_error"`))

		c_port := _run_capture(
			{"test", "e2e", "--url", "http://127.0.0.1:{port}", "--steps", `[{"action":"goto","url":"/"}]`, "--json"},
			tmp_dir,
			alloc,
		)
		defer _capture_destroy(&c_port)
		testing.expect_value(t, c_port.code, Exit_Code.Usage_Or_Config)
		_expect_valid_jsonl(t, c_port.stdout, 1)
		testing.expect(t, strings.contains(c_port.stdout, `"type":"e2e_error"`))

		_write_file(t, tmp_dir, {"tests", "e2e", "port_sc.e2e.toml"}, "name = \"port-sc\"\nbase_url = \"http://127.0.0.1:{port}\"\n\n[[steps]]\naction = \"goto\"\nurl = \"/\"\n", alloc)
		c_sc_port := _run_capture({"test", "e2e", "tests/e2e/port_sc.e2e.toml", "--json"}, tmp_dir, alloc)
		defer _capture_destroy(&c_sc_port)
		testing.expect_value(t, c_sc_port.code, Exit_Code.Usage_Or_Config)
		_expect_valid_jsonl(t, c_sc_port.stdout, 1)
		testing.expect(t, strings.contains(c_sc_port.stdout, `"type":"e2e_error"`))
		testing.expect(t, strings.contains(c_sc_port.stdout, `{port}`))
	}

	// 3. RT-2 P1-5: Static URL with `reuse_existing_server = true` and `ready_contains` mismatch FAILS CLOSED!
	{
		cfg_mismatch := fmt.aprintf(
			"[workspace]\ninclude = [\"src/**\"]\nignore = [\".git/**\"]\nrespect_gitignore = true\nthreads = 1\n\n" +
			"[test.e2e]\nurl = \"http://127.0.0.1:%d\"\nreuse_existing_server = true\nready_contains = \"THIS_MARKER_IS_NOT_IN_BODY\"\n",
			ep.port,
			allocator = alloc,
		)
		defer delete(cfg_mismatch, alloc)
		_write_file(t, tmp_dir, {"mimir.toml"}, cfg_mismatch, alloc)

		c_mm := _run_capture({"test", "e2e", "--steps", `[{"action":"goto","url":"/"}]`, "--json"}, tmp_dir, alloc)
		defer _capture_destroy(&c_mm)
		testing.expect_value(t, c_mm.code, Exit_Code.Usage_Or_Config)
		_expect_valid_jsonl(t, c_mm.stdout, 1)
		testing.expect(t, strings.contains(c_mm.stdout, `"type":"e2e_error"`))
		testing.expect(t, strings.contains(c_mm.stdout, `"code":"X9477"`))
	}

	// 4. QA #8: Failing `start_command` emits JSONL `e2e_error` on stdout!
	//    AND concrete `--url http://127.0.0.1:<live_port>` bypasses `start_command` completely and PASSES!
	{
		_write_file(t, tmp_dir, {"mimir.toml"}, `[workspace]
include = ["src/**"]
ignore = [".git/**"]
respect_gitignore = true
threads = 1

[test.e2e]
url = "http://127.0.0.1:{port}"
start_command = ["node", "-e", "console.error('boom-start'); process.exit(1)"]
ready_timeout_ms = 3000
`, alloc)

		c_fail_ds := _run_capture({"test", "e2e", "--steps", `[{"action":"goto","url":"/"}]`, "--json"}, tmp_dir, alloc)
		defer _capture_destroy(&c_fail_ds)
		testing.expect_value(t, c_fail_ds.code, Exit_Code.Usage_Or_Config)
		_expect_valid_jsonl(t, c_fail_ds.stdout, 1)
		testing.expect(t, strings.contains(c_fail_ds.stdout, `"type":"e2e_error"`))
		testing.expect(t, strings.contains(c_fail_ds.stdout, `"code":"X9477"`))

		// Concrete `--url` MUST NOT spawn the broken `start_command` — hits live HTTP server directly and PASSES!
		ext_url := fmt.aprintf("http://127.0.0.1:%d", ep.port, allocator = alloc)
		defer delete(ext_url, alloc)
		c_ext := _run_capture(
			{"test", "e2e", "--url", ext_url, "--steps", `[{"action":"goto","url":"/"},{"action":"expect","assert":"visible","selector":"#b1"}]`, "--json"},
			tmp_dir,
			alloc,
		)
		defer _capture_destroy(&c_ext)
		testing.expectf(t, c_ext.code == .Ok, "concrete --url must skip start_command and pass: stdout=%q stderr=%q", c_ext.stdout, c_ext.stderr)
		testing.expect(t, strings.contains(c_ext.stdout, `"passed":true`))
	}

	// 5. RT-2 P0-3: Template `--url http://127.0.0.1:{port}` spawns `start_command` AND uses `dev_srv.url` (NOT raw `{port}`)!
	{
		_write_file(t, tmp_dir, {"dyn-srv.mjs"}, `import http from "node:http";
const port = Number(process.argv[2] || process.env.MIMIR_E2E_PORT);
const srv = http.createServer((req, res) => {
  res.writeHead(200, { "content-type": "text/html" });
  res.end("<!doctype html><html><body><h1 id='dyn'>PORT-" + port + "</h1></body></html>");
});
srv.listen(port, "127.0.0.1");
`, alloc)
		_write_file(t, tmp_dir, {"mimir.toml"}, `[workspace]
include = ["src/**"]
ignore = [".git/**"]
respect_gitignore = true
threads = 1

[test.e2e]
url = "http://127.0.0.1:1"
start_command = ["node", "dyn-srv.mjs", "{port}"]
ready_timeout_ms = 5000
`, alloc)

		c_dyn := _run_capture(
			{"test", "e2e", "--url", "http://127.0.0.1:{port}", "--steps", `[{"action":"goto","url":"/"},{"action":"expect","assert":"visible","selector":"#dyn"}]`, "--json"},
			tmp_dir,
			alloc,
		)
		defer _capture_destroy(&c_dyn)
		testing.expectf(t, c_dyn.code == .Ok, "template --url {port} must spawn start_command and use resolved dev_srv.url: stdout=%q stderr=%q", c_dyn.stdout, c_dyn.stderr)
		testing.expect(t, strings.contains(c_dyn.stdout, `"passed":true`))
	}

	// 6. QA #2 + RT-1 #4: Symlinked `cache_dir` escaping workspace triggers `create_run_dir` -> `.Path_Escape`,
	//    and `cmd_test_e2e` MUST emit clear `X9465` diagnostics (NEVER silent `FAIL scenario="" steps=0/0`!).
	{
		outside, oerr := os.make_directory_temp("", "mimir-cli-f1-out-*", alloc)
		testing.expect_value(t, oerr, nil)
		defer {
			_ = os.remove_all(outside)
			delete(outside, alloc)
		}

		esc_link, _ := os.join_path({tmp_dir, ".esc-cache"}, alloc)
		defer delete(esc_link, alloc)
		testing.expect(t, _cli_make_symlink(outside, esc_link, alloc))

		_write_file(t, tmp_dir, {"mimir.toml"}, `[workspace]
include = ["src/**"]
ignore = [".git/**"]
cache_dir = ".esc-cache"
respect_gitignore = true
threads = 1
`, alloc)

		ext_url := fmt.aprintf("http://127.0.0.1:%d", ep.port, allocator = alloc)
		defer delete(ext_url, alloc)

		c_esc_j := _run_capture(
			{"test", "e2e", "--url", ext_url, "--steps", `[{"action":"goto","url":"/"}]`, "--json"},
			tmp_dir,
			alloc,
		)
		defer _capture_destroy(&c_esc_j)
		testing.expect_value(t, c_esc_j.code, Exit_Code.Diag_Error)
		_expect_valid_jsonl(t, c_esc_j.stdout, 1)
		testing.expect(t, strings.contains(c_esc_j.stdout, `"type":"e2e_error"`))
		testing.expect(t, strings.contains(c_esc_j.stdout, `"code":"X9465"`))

		c_esc_txt := _run_capture(
			{"test", "e2e", "--url", ext_url, "--steps", `[{"action":"goto","url":"/"}]`},
			tmp_dir,
			alloc,
		)
		defer _capture_destroy(&c_esc_txt)
		testing.expect_value(t, c_esc_txt.code, Exit_Code.Diag_Error)
		testing.expect(t, !strings.contains(c_esc_txt.stdout, `scenario="" steps=0/0`), "must never print silent empty failure summary")
		testing.expect(t, strings.contains(c_esc_txt.stderr, "X9465"), "stderr must clearly report X9465 pre-execution failure")

		outside_gi, _ := os.join_path({outside, ".gitignore"}, alloc)
		defer delete(outside_gi, alloc)
		testing.expect(t, !os.exists(outside_gi), "symlink escape must NEVER write outside/.gitignore")
	}
}

@(test)
test_cli_map_hotspots_and_schema_lint_complexity :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp_root, tmp_err := os.make_directory_temp("", "mimir-cli-hotspots-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	// 1. `mimir schema lint.complexity` works without mimir.toml.
	{
		c := _run_capture({"schema", "lint.complexity"}, tmp_root, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c.stdout, "[lint.complexity] (optional, overridable)"))
		testing.expect(t, strings.contains(c.stdout, "cognitive_warn: int[1..1000]"))
	}

	// 2. `mimir map hotspots` end-to-end (compact + JSONL + flags).
	_write_file(t, tmp_root, {"mimir.toml"}, `[workspace]
include = ["src/**"]
ignore = [".git/**"]
respect_gitignore = true
threads = 1
`, alloc)
	_write_file(t, tmp_root, {"src", "engine.ts"},
		"export function evaluate(a: boolean, b: boolean, c: boolean): number {\n" +
		"  if (a) {\n" +
		"    if (b) {\n" +
		"      if (c) return 1;\n" +
		"    }\n" +
		"  }\n" +
		"  return 0;\n" +
		"}\n",
		alloc,
	)
	_write_file(t, tmp_root, {"src", "use.ts"},
		"import { evaluate } from './engine';\n" +
		"export const res = evaluate(true, true, false);\n",
		alloc,
	)

	{
		c_txt := _run_capture({"map", "hotspots", "--sort", "risk", "--limit", "5"}, tmp_root, alloc)
		defer _capture_destroy(&c_txt)
		testing.expect_value(t, c_txt.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c_txt.stdout, "hotspots: 1 shown (sort=risk)"))
		testing.expect(t, strings.contains(c_txt.stdout, "risk=12  cog=6 cyc=4 nest=3 params=3 refs=1 lines=8  src/engine.ts:1-8  evaluate (fn)"))

		c_json := _run_capture({"map", "hotspots", "--json"}, tmp_root, alloc)
		defer _capture_destroy(&c_json)
		testing.expect_value(t, c_json.code, Exit_Code.Ok)
		_expect_valid_jsonl(t, c_json.stdout, 1)
		testing.expect(t, strings.contains(c_json.stdout, `"type":"hotspot","file":"src/engine.ts","qualname":"evaluate"`))
		testing.expect(t, strings.contains(c_json.stdout, `"risk":12`))

		c_bad := _run_capture({"map", "hotspots", "--sort", "bogus"}, tmp_root, alloc)
		defer _capture_destroy(&c_bad)
		testing.expect_value(t, c_bad.code, Exit_Code.Usage_Or_Config)
	}
}

@(test)
test_cli_coverage_auto_syncs_stale_map_after_edit :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp_root, tmp_err := os.make_directory_temp("", "mimir-cli-cov-autosync-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	_write_file(t, tmp_root, {"mimir.toml"}, `[workspace]
include = ["src/**"]
ignore = [".git/**", "node_modules/**", ".mimir/**"]
respect_gitignore = true
threads = 1

[test]
runner = "node"
`, alloc)

	_write_file(t, tmp_root, {"src", "math.ts"},
		"export function add(a: number, b: number): number {\n" +
		"  return a + b;\n" +
		"}\n" +
		"\n" +
		"export function oldUntested(x: number): number {\n" +
		"  return x - 1;\n" +
		"}\n",
		alloc,
	)

	_write_file(t, tmp_root, {"src", "math.test.ts"},
		"import test from 'node:test';\n" +
		"import assert from 'node:assert/strict';\n" +
		"import { add } from './math.ts';\n" +
		"\n" +
		"test('adds numbers', () => {\n" +
		"  assert.equal(add(2, 3), 5);\n" +
		"});\n",
		alloc,
	)

	// 1. Build initial map index (`index.v1.sqlite`).
	{
		c_map := _run_capture({"map"}, tmp_root, alloc)
		defer _capture_destroy(&c_map)
		testing.expectf(t, c_map.code == .Ok, "initial mimir map failed: stderr=%s", c_map.stderr)
	}

	// 2. Edit `src/math.ts` WITHOUT running `mimir map`: shift existing exports and add a brand-new untested export!
	_write_file(t, tmp_root, {"src", "math.ts"},
		"// Leading comment to shift line numbers.\n" +
		"export function add(a: number, b: number): number {\n" +
		"  return a + b;\n" +
		"}\n" +
		"\n" +
		"export function oldUntested(x: number): number {\n" +
		"  return x - 1;\n" +
		"}\n" +
		"\n" +
		"export function neverTestedHelper(x: number): number {\n" +
		"  return x * 2;\n" +
		"}\n",
		alloc,
	)

	// 3. Run `mimir test --runner node --coverage --json`: MUST auto-sync stale map and report BOTH uncovered exports!
	{
		c_cov := _run_capture({"test", "--runner", "node", "--coverage", "--json", "src/math.test.ts"}, tmp_root, alloc)
		defer _capture_destroy(&c_cov)
		testing.expectf(t, c_cov.code == .Ok, "mimir test --coverage failed: stdout=%s stderr=%s", c_cov.stdout, c_cov.stderr)
		testing.expectf(t, strings.contains(c_cov.stdout, `"map_joined":true`), "expected map_joined:true, stdout=%s", c_cov.stdout)
		testing.expectf(t, strings.contains(c_cov.stdout, `"neverTestedHelper"`), "newly added untested export must appear in uncovered_exports, stdout=%s", c_cov.stdout)
		testing.expectf(t, strings.contains(c_cov.stdout, `"oldUntested"`), "line-shifted existing untested export must still appear in uncovered_exports, stdout=%s", c_cov.stdout)
	}
}

@(test)
test_cli_mutate_fail_fast_on_node_runner :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp_root, tmp_err := os.make_directory_temp("", "mimir-cli-mutate-node-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	_write_file(t, tmp_root, {"mimir.toml"}, `[workspace]
include = ["src/**"]
ignore = [".git/**", "node_modules/**", ".mimir/**"]
respect_gitignore = true
threads = 1

[test]
runner = "node"
`, alloc)

	_write_file(t, tmp_root, {"src", "calc.ts"},
		"export function add(a: number, b: number): number {\n" +
		"  return a + b;\n" +
		"}\n",
		alloc,
	)

	c := _run_capture({"test", "mutate", "--json"}, tmp_root, alloc)
	defer _capture_destroy(&c)
	testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
	testing.expectf(t, strings.contains(c.stdout, `"code":"X9422"`), "expected X9422 in JSONL stdout, got:\n%s", c.stdout)
	testing.expectf(t, strings.contains(c.stdout, "configured runner is 'node'"), "expected actionable message mentioning 'node', got:\n%s", c.stdout)
}

@(test)
test_cli_lint_unused_honors_workspace_include_and_nested_subproject :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp_root, tmp_err := os.make_directory_temp("", "mimir-cli-unused-include-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	_write_file(t, tmp_root, {"mimir.toml"}, `[workspace]
include = ["src/**"]
ignore = [".git/**", "node_modules/**", ".mimir/**"]
respect_gitignore = false
threads = 1

[lint]
type_aware = false
typos = false
unused = true
warnings_as_errors = false
entry_points = []
ignore_words = []
plugins = []
`, alloc)

	_write_file(t, tmp_root, {"package.json"}, `{
  "name": "cli-unused-include-test",
  "private": true,
  "main": "src/index.ts"
}
`, alloc)

	_write_file(t, tmp_root, {"src", "index.ts"}, "import { live } from './live';\nconsole.log(live);\n", alloc)
	_write_file(t, tmp_root, {"src", "live.ts"}, "export const live = 42;\n", alloc)
	_write_file(t, tmp_root, {"src", "dead.ts"}, "export const dead = 99;\n", alloc)

	// Sibling astro/ directory WITHOUT mimir.toml (outside [workspace].include = ["src/**"]).
	_write_file(t, tmp_root, {"astro", "astro.config.mjs"}, "export default {};\n", alloc)
	_write_file(t, tmp_root, {"astro", "src", "pages", "index.astro"}, "---\nconst title = 'Hi';\n---\n<h1>{title}</h1>\n", alloc)

	// 1. Run `mimir lint --only unused`: MUST NOT report astro/**, MUST report src/dead.ts!
	{
		c := _run_capture({"lint", "--only", "unused"}, tmp_root, alloc)
		defer _capture_destroy(&c)
		testing.expectf(t, !strings.contains(c.stdout, "astro/"), "expected zero unused warnings on astro/**, got:\n%s", c.stdout)
		testing.expectf(t, strings.contains(c.stdout, "src/dead.ts") && strings.contains(c.stdout, "X17001"), "expected X17001 on src/dead.ts, got:\n%s", c.stdout)
	}

	// 2. Also add `astro/mimir.toml` and verify same clean behavior with nested sub-project!
	_write_file(t, tmp_root, {"astro", "mimir.toml"}, "[workspace]\ninclude = [\"src/**\"]\n\n[lint]\n", alloc)
	{
		c := _run_capture({"lint", "--only", "unused"}, tmp_root, alloc)
		defer _capture_destroy(&c)
		testing.expectf(t, !strings.contains(c.stdout, "astro/"), "expected zero unused warnings on nested astro/**, got:\n%s", c.stdout)
		testing.expectf(t, strings.contains(c.stdout, "src/dead.ts") && strings.contains(c.stdout, "X17001"), "expected X17001 on src/dead.ts, got:\n%s", c.stdout)
	}
}

@(test)
test_cli_lint_unused_root_config_consumers_with_workspace_include :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp_root, tmp_err := os.make_directory_temp("", "mimir-cli-unused-root-cfg-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	_write_file(t, tmp_root, {"mimir.toml"}, `[workspace]
include = ["src/**"]
ignore = [".git/**", "node_modules/**", ".mimir/**"]
respect_gitignore = false
threads = 1

[lint]
type_aware = false
typos = false
unused = true
warnings_as_errors = false
entry_points = []
ignore_words = []
plugins = []
`, alloc)

	_write_file(t, tmp_root, {"package.json"}, `{
  "name": "cli-unused-root-config-test",
  "private": true,
  "main": "src/index.ts",
  "devDependencies": {
    "vite": "^6.0.0",
    "@sveltejs/vite-plugin-svelte": "^5.0.0",
    "truly-unused-dev-dep": "^1.0.0"
  }
}
`, alloc)

	_write_file(t, tmp_root, {"vite.config.ts"}, `import { defineConfig } from "vite";
import { svelte } from "@sveltejs/vite-plugin-svelte";
import { banner } from "./src/vite-helper";

export default defineConfig({
  define: { __BANNER__: JSON.stringify(banner) },
  plugins: [svelte()],
});
`, alloc)

	_write_file(t, tmp_root, {"src", "index.ts"}, "console.log('ready');\n", alloc)
	_write_file(t, tmp_root, {"src", "vite-helper.ts"}, "export const banner = 'mimir';\n", alloc)
	_write_file(t, tmp_root, {"src", "orphan.ts"}, "export const orphan = 42;\n", alloc)

	// Nested sibling astro/ directory (must never be flagged by unused/files or scanned at depth 2).
	_write_file(t, tmp_root, {"astro", "astro.config.mjs"}, "export default {};\n", alloc)
	_write_file(t, tmp_root, {"astro", "src", "index.ts"}, "export const astroUnused = 1;\n", alloc)

	c := _run_capture({"lint", "--only", "unused"}, tmp_root, alloc)
	defer _capture_destroy(&c)

	testing.expectf(t, !strings.contains(c.stdout, "@sveltejs/vite-plugin-svelte"), "expected 0 unused/dependencies FP on @sveltejs/vite-plugin-svelte, got:\n%s", c.stdout)
	testing.expectf(t, !strings.contains(c.stdout, `"vite"`) && !strings.contains(c.stdout, "'vite'"), "expected 0 unused/dependencies FP on vite, got:\n%s", c.stdout)
	testing.expectf(t, !strings.contains(c.stdout, "vite.config.ts"), "expected 0 unused/files FP on vite.config.ts, got:\n%s", c.stdout)
	testing.expectf(t, !strings.contains(c.stdout, "vite-helper.ts"), "expected 0 unused/files FP on src/vite-helper.ts imported by vite.config.ts, got:\n%s", c.stdout)
	testing.expectf(t, !strings.contains(c.stdout, "astro/"), "expected 0 unused warnings on astro/**, got:\n%s", c.stdout)
	testing.expectf(t, strings.contains(c.stdout, "truly-unused-dev-dep") && strings.contains(c.stdout, "X17004"), "expected X17004 on truly-unused-dev-dep, got:\n%s", c.stdout)
	testing.expectf(t, strings.contains(c.stdout, "src/orphan.ts") && strings.contains(c.stdout, "X17001"), "expected X17001 on src/orphan.ts, got:\n%s", c.stdout)
}

@(test)
test_check_astro_prelude_gating_non_astro_vs_astro :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp_root, tmp_err := os.make_directory_temp("", "mimir-cli-astro-gate-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	// 1. Non-Astro Vite/TS project with default `astro = true`:
	//    ASTRO_PRELUDE_DTS must NOT be injected, so Vite-style `ImportMeta.glob` in `env.d.ts`
	//    is never shadowed and `astro:content` is NOT spuriously resolved as an ambient module.
	vite_proj, _ := os.join_path({tmp_root, "vite_proj"}, alloc)
	defer delete(vite_proj, alloc)
	_write_file(t, vite_proj, {"mimir.toml"}, `[workspace]
include = ["src/**"]
ignore = [".git/**", "node_modules/**"]
respect_gitignore = true
threads = 1

[check]
tsconfig = "tsconfig.json"
svelte = false
astro = true
jsx = false
skip_lib_check = true
warnings_as_errors = false
`, alloc)
	_write_file(t, vite_proj, {"package.json"}, `{
  "name": "vite-only-app",
  "devDependencies": { "vite": "^6.0.0", "typescript": "^5.8.0" }
}
`, alloc)
	_write_file(t, vite_proj, {"tsconfig.json"}, `{
  "compilerOptions": { "strict": true },
  "include": ["src"]
}
`, alloc)
	_write_file(t, vite_proj, {"src", "env.d.ts"}, `interface ViteGlobFn {
  <T = unknown>(pattern: string, options: { eager: true }): Record<string, T>;
  <T = unknown>(pattern: string, options?: { eager?: false }): Record<string, () => Promise<T>>;
}
interface ImportMeta {
  readonly glob: ViteGlobFn;
}
`, alloc)
	_write_file(t, vite_proj, {"src", "main.ts"}, `declare const meta: ImportMeta;
export const eager: Record<string, string> = meta.glob<string>("./*.txt", { eager: true });
export const resolved: string = meta.resolve("./x.ts");
`, alloc)

	{
		c := _run_capture({"check"}, vite_proj, alloc)
		defer _capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "non-Astro Vite project must pass with 0 errors (no ASTRO_PRELUDE_DTS shadowing), got:\n%s\n%s", c.stdout, c.stderr)
	}

	// Verify `astro:content` is NOT ambiently resolved in this non-Astro project.
	_write_file(t, vite_proj, {"src", "bad_astro_imp.ts"}, `import { getCollection } from "astro:content";
export const x = getCollection;
`, alloc)
	{
		c := _run_capture({"check", "src/bad_astro_imp.ts"}, vite_proj, alloc)
		defer _capture_destroy(&c)
		testing.expectf(t, c.code == .Diag_Error, "non-Astro project must NOT resolve astro:content ambiently, got:\n%s", c.stdout)
	}

	// 2. Direct `mimir check Page.astro` without `astro.config.*` or `package.json` MUST still inject ASTRO_PRELUDE_DTS!
	standalone_dir, _ := os.join_path({tmp_root, "standalone_astro"}, alloc)
	defer delete(standalone_dir, alloc)
	_write_file(t, standalone_dir, {"mimir.toml"}, `[workspace]
include = ["**"]
ignore = [".git/**", "node_modules/**"]
respect_gitignore = true
threads = 1

[check]
tsconfig = ""
svelte = false
astro = true
jsx = false
skip_lib_check = true
warnings_as_errors = false
`, alloc)
	_write_file(t, standalone_dir, {"Page.astro"}, `---
interface Props { title: string; }
const { title } = Astro.props;
---
<h1>{title}</h1>
`, alloc)

	{
		c := _run_capture({"check", "Page.astro"}, standalone_dir, alloc)
		defer _capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "direct `mimir check Page.astro` without astro.config.* must inject ASTRO_PRELUDE_DTS and pass, got:\n%s\n%s", c.stdout, c.stderr)
	}

	// 3. Checking a `.ts` file inside an Astro repo (`astro.config.mjs`) MUST inject ASTRO_PRELUDE_DTS!
	astro_ts_proj, _ := os.join_path({tmp_root, "astro_ts_proj"}, alloc)
	defer delete(astro_ts_proj, alloc)
	_write_file(t, astro_ts_proj, {"mimir.toml"}, `[workspace]
include = ["src/**"]
ignore = [".git/**", "node_modules/**"]
respect_gitignore = true
threads = 1

[check]
tsconfig = "tsconfig.json"
svelte = false
astro = true
jsx = false
skip_lib_check = true
warnings_as_errors = false
`, alloc)
	_write_file(t, astro_ts_proj, {"astro.config.mjs"}, "export default {};\n", alloc)
	_write_file(t, astro_ts_proj, {"tsconfig.json"}, `{
  "compilerOptions": { "strict": true },
  "include": ["src"]
}
`, alloc)
	_write_file(t, astro_ts_proj, {"src", "content.ts"}, `import { getCollection } from "astro:content";
export const loadPosts = () => getCollection("blog");
`, alloc)

	{
		c := _run_capture({"check", "src/content.ts"}, astro_ts_proj, alloc)
		defer _capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "checking .ts file inside Astro repo must inject ASTRO_PRELUDE_DTS, got:\n%s\n%s", c.stdout, c.stderr)
	}
}

// =============================================================================
// BUG-3A-4 (P3): Warn on `--bail` with `--runner node` / non-Vitest runner, AND
// do NOT count Node TAP empty-match (`1..0`) files as passed tests!
// =============================================================================

@(test)
test_w3_node_tap_empty_match_and_bail_warning :: proc(t: ^testing.T) {
	alloc := context.allocator

	// 1. Unit test `_parse_node_tap_report` on exact Node TAP v13 empty-match (`1..0`) output:
	//    1a) 2 empty-match files -> total=0, passed=0 (NOT 2!)
	{
		a: arena.Arena
		testing.expect_value(t, arena.init(&a, arena.Arena_Options{mode = .Growing_VM, reserve_size = 64 * mem.Kilobyte}), nil)
		defer arena.destroy(&a)

		tap_two_empty := "TAP version 13\n" +
			"1..0\n" +
			"# Subtest: /tmp/a.test.mjs\n" +
			"ok 1 - /tmp/a.test.mjs\n" +
			"  ---\n" +
			"  duration_ms: 80.1\n" +
			"  type: 'test'\n" +
			"  ...\n" +
			"1..0\n" +
			"# Subtest: /tmp/b.test.mjs\n" +
			"ok 2 - /tmp/b.test.mjs\n" +
			"  ---\n" +
			"  duration_ms: 82.4\n" +
			"  type: 'test'\n" +
			"  ...\n" +
			"1..2\n" +
			"# tests 2\n" +
			"# suites 0\n" +
			"# pass 2\n" +
			"# fail 0\n" +
			"# cancelled 0\n" +
			"# skipped 0\n" +
			"# todo 0\n"
		res: test_core.Test_Run_Result
		_parse_node_tap_report(&a, tap_two_empty, "/tmp", &res, alloc)
		testing.expect(t, res.report_valid)
		testing.expect_value(t, res.total, 0)
		testing.expect_value(t, res.passed, 0)
		testing.expect_value(t, res.failed, 0)
	}

	//    1b) 1 real passing test + 1 empty-match file -> total=1, passed=1 (NOT 2!)
	{
		a: arena.Arena
		testing.expect_value(t, arena.init(&a, arena.Arena_Options{mode = .Growing_VM, reserve_size = 64 * mem.Kilobyte}), nil)
		defer arena.destroy(&a)

		tap_mixed := "TAP version 13\n" +
			"# Subtest: alpha\n" +
			"ok 1 - alpha\n" +
			"  ---\n" +
			"  duration_ms: 0.8\n" +
			"  type: 'test'\n" +
			"  ...\n" +
			"1..0\n" +
			"# Subtest: /tmp/b.test.mjs\n" +
			"ok 2 - /tmp/b.test.mjs\n" +
			"  ---\n" +
			"  duration_ms: 85.4\n" +
			"  type: 'test'\n" +
			"  ...\n" +
			"1..2\n" +
			"# tests 2\n" +
			"# suites 0\n" +
			"# pass 2\n" +
			"# fail 0\n" +
			"# cancelled 0\n" +
			"# skipped 0\n" +
			"# todo 0\n"
		res: test_core.Test_Run_Result
		_parse_node_tap_report(&a, tap_mixed, "/tmp", &res, alloc)
		testing.expect(t, res.report_valid)
		testing.expect_value(t, res.total, 1)
		testing.expect_value(t, res.passed, 1)
		testing.expect_value(t, res.failed, 0)
	}

	// 2. End-to-end CLI test: `mimir test --runner node --bail --filter NONEXISTENT` emits
	//    warning on stderr for `--bail` AND reports passed=0, total=0 (not passed=1)!
	tmp_dir, terr := os.make_directory_temp("", "mimir-cli-w3-node-bail-*", alloc)
	testing.expect_value(t, terr, nil)
	if terr != nil {
		return
	}
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	_write_file(t, tmp_dir, {"sample.test.mjs"}, "import test from 'node:test';\ntest('alpha', () => {});\n", alloc)

	c := _run_capture({"test", "--runner", "node", "--bail", "--filter", "NONEXISTENT_W3_FILTER", "--json", "sample.test.mjs"}, tmp_dir, alloc)
	defer _capture_destroy(&c)
	testing.expect_value(t, c.code, Exit_Code.Ok)
	testing.expectf(t, strings.contains(c.stderr, "--bail"), "expected --bail warning on stderr, got: %q", c.stderr)
	testing.expectf(t, strings.contains(c.stdout, `"passed":0`) && strings.contains(c.stdout, `"total":0`), "empty-match file must not count as passed test, got:\n%s", c.stdout)
}

@(test)
test_cli_polyglot_single_frontend_vitest_node_coverage_and_changed :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux && ODIN_OS != .Darwin {
		return
	}
	alloc := context.allocator

	tmp_dir, terr := os.make_directory_temp("", "mimir-cli-polyglot-single-*", alloc)
	testing.expect_value(t, terr, nil)
	if terr != nil {
		return
	}
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	// Polyglot root: NO root `package.json`, NO root `vitest.config.*`.
	_write_file(t, tmp_dir, {"mimir.toml"}, `[workspace]
include = ["apps/desktop/frontend/**"]
ignore = [".git/**", "node_modules/**", ".mimir/**"]
respect_gitignore = true
threads = 1
`, alloc)

	// Rust & Android sibling trees (must NEVER be scanned by `--runner node` or escalate JS `--changed`!).
	_write_file(t, tmp_dir, {"crates", "core", "Cargo.toml"}, "[package]\nname = \"core\"\nversion = \"0.1.0\"\n", alloc)
	_write_file(t, tmp_dir, {"crates", "core", "src", "lib.rs"}, "pub fn add(a: i32, b: i32) -> i32 { a + b }\n", alloc)
	_write_file(t, tmp_dir, {"apps", "android", "build.gradle"}, "plugins { id 'com.android.application' }\n", alloc)
	_write_file(t, tmp_dir, {"apps", "android", "broken.test.mjs"}, "throw new Error('ANDROID_DIR_MUST_NOT_BE_SCANNED');\n", alloc)

	// Single frontend package under `apps/desktop/frontend/`.
	_write_file(t, tmp_dir, {"apps", "desktop", "frontend", "package.json"}, `{"name":"desktop-fe","type":"module"}`, alloc)
	_write_file(t, tmp_dir, {"apps", "desktop", "frontend", "src", "calc.ts"}, `export function add(a: number, b: number) {
  return a + b;
}

export function unusedExport(a: number) {
  return a * 2;
}
`, alloc)
	_write_file(t, tmp_dir, {"apps", "desktop", "frontend", "src", "calc.test.ts"}, `import { add } from './calc.ts';
export const ok = add(1, 2);
`, alloc)
	_write_file(t, tmp_dir, {"apps", "desktop", "frontend", "src", "nodecalc.mjs"}, `export function mul(a, b) {
  return a * b;
}
export function deadNodeFn(a) {
  return a - 1;
}
`, alloc)
	_write_file(t, tmp_dir, {"apps", "desktop", "frontend", "src", "nodecalc.test.mjs"}, `import test from 'node:test';
import assert from 'node:assert/strict';
import { mul } from './nodecalc.mjs';
test('multiplies inside frontend cwd', () => {
  assert.ok(process.cwd().endsWith('apps/desktop/frontend'));
  assert.equal(mul(3, 4), 12);
});
`, alloc)

	// Zero-dep Vitest shim in `apps/desktop/frontend/node_modules/.bin/vitest`.
	vitest_shim := `#!/usr/bin/env node
import fs from 'node:fs';
import path from 'node:path';
import { pathToFileURL } from 'node:url';

const args = process.argv.slice(2);
const cwd = process.cwd();
fs.writeFileSync(path.join(cwd, 'last-invocation.json'), JSON.stringify({ cwd, args }));

let outFile = '';
let cfgFile = '';
let filterPat = '';
for (let i = 0; i < args.length; i++) {
  const a = args[i];
  if (a.startsWith('--outputFile=')) outFile = a.slice('--outputFile='.length);
  else if (a === '--config' && i + 1 < args.length) cfgFile = args[++i];
  else if (a === '-t' && i + 1 < args.length) filterPat = args[++i];
}

const calcFile = path.join(cwd, 'src', 'calc.ts');
const calcText = fs.readFileSync(calcFile, 'utf8');
const unusedIdx = calcText.indexOf('export function unusedExport');

if (cfgFile && cfgFile.endsWith('vitest.cov.mjs')) {
  // Parse v8_out_dir from generated sibling setup-cov.mjs (proves wrapper directs v8 snapshots to shared v8-out!).
  const setupSrc = fs.readFileSync(path.join(path.dirname(cfgFile), 'setup-cov.mjs'), 'utf8');
  const m = setupSrc.match(/const runDir = ("[^"]+");/);
  const v8Dir = m ? JSON.parse(m[1]) : path.dirname(cfgFile);
  fs.mkdirSync(v8Dir, { recursive: true });
  const snap = {
    result: [{
      scriptId: '1',
      url: pathToFileURL(calcFile).href,
      functions: [
        { functionName: '', ranges: [{ startOffset: 0, endOffset: calcText.length, count: 1 }], isBlockCoverage: true },
        { functionName: 'add', ranges: [{ startOffset: 0, endOffset: unusedIdx, count: 1 }], isBlockCoverage: true },
        { functionName: 'unusedExport', ranges: [{ startOffset: unusedIdx, endOffset: calcText.length, count: 0 }], isBlockCoverage: true },
      ],
    }],
  };
  fs.writeFileSync(path.join(v8Dir, 'v8-polyglot-1.json'), JSON.stringify(snap));
}

const shouldFail = filterPat === 'FORCE_FAIL';
const testFile = path.join(cwd, 'src', 'calc.test.ts');
const report = {
  numTotalTestSuites: 1,
  numPassedTestSuites: shouldFail ? 0 : 1,
  numFailedTestSuites: shouldFail ? 1 : 0,
  numTotalTests: 1,
  numPassedTests: shouldFail ? 0 : 1,
  numFailedTests: shouldFail ? 1 : 0,
  numPendingTests: 0,
  numTodoTests: 0,
  startTime: Date.now(),
  success: !shouldFail,
  testResults: [{
    name: testFile,
    status: shouldFail ? 'failed' : 'passed',
    startTime: Date.now(),
    endTime: Date.now() + 1,
    assertionResults: [{
      ancestorTitles: ['calc'],
      title: 'adds',
      status: shouldFail ? 'failed' : 'passed',
      location: { line: 2, column: 1 },
      failureMessages: shouldFail ? ['AssertionError: expected 3 to equal 4\n    at ' + testFile + ':2:1'] : [],
    }],
  }],
};
if (outFile) {
  fs.mkdirSync(path.dirname(outFile), { recursive: true });
  fs.writeFileSync(outFile, JSON.stringify(report));
}
process.exit(shouldFail ? 1 : 0);
`
	_write_file(t, tmp_dir, {"apps", "desktop", "frontend", "node_modules", ".bin", "vitest"}, vitest_shim, alloc)
	fe_vbin, jerr := os.join_path({tmp_dir, "apps", "desktop", "frontend", "node_modules", ".bin", "vitest"}, alloc)
	testing.expect_value(t, jerr, mem.Allocator_Error.None)
	defer delete(fe_vbin, alloc)
	testing.expect_value(t, os.chmod(fe_vbin, os.perm(0o755)), nil)

	inv_path, ierr := os.join_path({tmp_dir, "apps", "desktop", "frontend", "last-invocation.json"}, alloc)
	testing.expect_value(t, ierr, mem.Allocator_Error.None)
	defer delete(inv_path, alloc)

	// 1. Full `mimir test --coverage --json` from polyglot root:
	//    - Runs Vitest inside `apps/desktop/frontend`
	//    - Emits `mimir-v8` coverage with `project_root`-relative path AND `map_join` `uncovered_exports`!
	{
		c := _run_capture({"test", "--coverage", "--json"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "polyglot test --coverage failed: out=%s err=%s", c.stdout, c.stderr)
		testing.expectf(t, strings.contains(c.stdout, `"passed":1`), "expected passed=1, got: %s", c.stdout)
		testing.expectf(t, strings.contains(c.stdout, `"type":"coverage_summary"`), "expected coverage_summary, got: %s", c.stdout)
		testing.expectf(t, strings.contains(c.stdout, `"provider":"mimir-v8"`), "expected mimir-v8 provider, got: %s", c.stdout)
		testing.expectf(t, strings.contains(c.stdout, `"file":"apps/desktop/frontend/src/calc.ts"`), "expected workspace-relative coverage path, got: %s", c.stdout)
		testing.expectf(t, strings.contains(c.stdout, `"qualname":"unusedExport"`), "expected map_join uncovered_exports for unusedExport, got: %s", c.stdout)

		raw_inv, rerr := os.read_entire_file(inv_path, alloc)
		testing.expect_value(t, rerr, nil)
		defer delete(raw_inv, alloc)
		testing.expectf(t, strings.contains(string(raw_inv), "apps/desktop/frontend"), "vitest cwd must be apps/desktop/frontend, got: %s", string(raw_inv))
	}

	// 2. Failure path & stack frame relativization + explicit positional target rebasing!
	{
		c := _run_capture({"test", "--filter", "FORCE_FAIL", "--json", "apps/desktop/frontend/src/calc.test.ts"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Diag_Error)
		testing.expectf(t, strings.contains(c.stdout, `"file":"apps/desktop/frontend/src/calc.test.ts"`), "failure path must be project_root-relative, got: %s", c.stdout)

		raw_inv, rerr := os.read_entire_file(inv_path, alloc)
		testing.expect_value(t, rerr, nil)
		defer delete(raw_inv, alloc)
		testing.expectf(t, strings.contains(string(raw_inv), `"src/calc.test.ts"`), "target must be rebased to pkg_root, got: %s", string(raw_inv))
		testing.expectf(t, !strings.contains(string(raw_inv), `"apps/desktop/frontend/src/calc.test.ts"`), "unrebased target must not be passed to vitest, got: %s", string(raw_inv))
	}

	// 3. Native `mimir test --runner node --coverage --json` with NO explicit targets:
	//    Must run ONLY `apps/desktop/frontend/src/nodecalc.test.mjs` inside `apps/desktop/frontend`,
	//    NEVER touching `apps/android/broken.test.mjs`!
	{
		c := _run_capture({"test", "--runner", "node", "--coverage", "--json"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "polyglot node --coverage failed: out=%s err=%s", c.stdout, c.stderr)
		testing.expectf(t, strings.contains(c.stdout, `"passed":2`), "expected passed=2 (calc.test.ts + nodecalc.test.mjs), got: %s", c.stdout)
		testing.expectf(t, strings.contains(c.stdout, `"file":"apps/desktop/frontend/src/nodecalc.mjs"`), "expected project_root-relative node coverage path, got: %s", c.stdout)
	}

	// 4. P1-4 (`--changed` in polyglot git repo):
	//    Editing `crates/core/Cargo.toml` and `apps/android/build.gradle` MUST NOT escalate JS tests!
	_run_git_cmd(t, tmp_dir, {"git", "init", "-q"}, alloc)
	_run_git_cmd(t, tmp_dir, {"git", "config", "user.email", "test@mimir.dev"}, alloc)
	_run_git_cmd(t, tmp_dir, {"git", "config", "user.name", "Mimir Test"}, alloc)
	_run_git_cmd(t, tmp_dir, {"git", "config", "commit.gpgsign", "false"}, alloc)
	_run_git_cmd(t, tmp_dir, {"git", "add", "."}, alloc)
	_run_git_cmd(t, tmp_dir, {"git", "commit", "-q", "-m", "init"}, alloc)

	_write_file(t, tmp_dir, {"crates", "core", "Cargo.toml"}, "[package]\nname = \"core\"\nversion = \"0.2.0\"\n", alloc)
	_write_file(t, tmp_dir, {"apps", "android", "build.gradle"}, "plugins { id 'com.android.application' }\n// updated\n", alloc)
	{
		c := _run_capture({"test", "--changed", "--json"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "non-JS manifest edits must not fail: out=%s err=%s", c.stdout, c.stderr)
		testing.expectf(t, strings.contains(c.stdout, `"escalated":false`), "Cargo.toml / build.gradle must NOT escalate JS tests, got: %s", c.stdout)
		testing.expectf(t, strings.contains(c.stdout, `"impacted_tests":[]`), "expected 0 impacted JS tests, got: %s", c.stdout)
	}

	// Deleting a Rust source file outside `[workspace].include` also MUST NOT escalate JS tests!
	rust_lib, rj_err := os.join_path({tmp_dir, "crates", "core", "src", "lib.rs"}, alloc)
	testing.expect_value(t, rj_err, mem.Allocator_Error.None)
	defer delete(rust_lib, alloc)
	_ = os.remove(rust_lib)
	{
		c := _run_capture({"test", "--changed", "--json"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "non-JS file deletion must not escalate: out=%s err=%s", c.stdout, c.stderr)
		testing.expectf(t, strings.contains(c.stdout, `"escalated":false`), "deleted crates/core/src/lib.rs must NOT escalate JS tests, got: %s", c.stdout)
	}
}

@(test)
test_cli_polyglot_two_frontends_aggregation_bail_and_status_precedence :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux && ODIN_OS != .Darwin {
		return
	}
	alloc := context.allocator

	tmp_dir, terr := os.make_directory_temp("", "mimir-cli-polyglot-two-*", alloc)
	testing.expect_value(t, terr, nil)
	if terr != nil {
		return
	}
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	// Polyglot root with TWO frontends + a pure-types subpackage (NO vitest, NO tests — must be skipped!).
	_write_file(t, tmp_dir, {"mimir.toml"}, `[workspace]
include = ["apps/**", "packages/**"]
ignore = [".git/**", "node_modules/**", ".mimir/**"]
respect_gitignore = true
threads = 1
`, alloc)

	_write_file(t, tmp_dir, {"packages", "types", "package.json"}, `{"name":"shared-types"}`, alloc)
	_write_file(t, tmp_dir, {"packages", "types", "src", "index.ts"}, "export type ID = string;\n", alloc)

	_write_file(t, tmp_dir, {"apps", "desktop", "frontend", "package.json"}, `{"name":"desktop-fe","type":"module"}`, alloc)
	_write_file(t, tmp_dir, {"apps", "desktop", "frontend", "src", "a.ts"}, "export function a() { return 1; }\n", alloc)
	_write_file(t, tmp_dir, {"apps", "desktop", "frontend", "src", "a.test.ts"}, "export const t = 1;\n", alloc)
	_write_file(t, tmp_dir, {"apps", "desktop", "frontend", "node_modules", "@vitest", "coverage-v8", "package.json"}, `{"name":"@vitest/coverage-v8"}`, alloc)

	_write_file(t, tmp_dir, {"apps", "web", "package.json"}, `{"name":"web-fe","type":"module"}`, alloc)
	_write_file(t, tmp_dir, {"apps", "web", "src", "b.ts"}, "export function b() { return 2; }\n", alloc)
	_write_file(t, tmp_dir, {"apps", "web", "src", "b.test.ts"}, "export const t = 2;\n", alloc)
	_write_file(t, tmp_dir, {"apps", "web", "node_modules", "@vitest", "coverage-v8", "package.json"}, `{"name":"@vitest/coverage-v8"}`, alloc)

	// Configurable shim controlled by `-t` filter flag:
	//   - default / PASS_BOTH: desktop=2 pass, web=3 pass
	//   - WEB_NO_TESTS:        desktop=2 pass, web=0 tests (No_Tests)
	//   - DESKTOP_FAIL:        desktop=1 fail, web=3 pass
	make_shim :: proc(pkg_id: string, src_rel: string, test_rel: string, pass_cnt: int, alloc: mem.Allocator) -> string {
		hdr := fmt.aprintf(
			"#!/usr/bin/env node\nconst pkgId = %q;\nconst srcRel = %q;\nconst testRel = %q;\nconst passCount = %d;\n",
			pkg_id, src_rel, test_rel, pass_cnt,
			allocator = alloc,
		)
		defer delete(hdr, alloc)
		body :: `import fs from 'node:fs';
import path from 'node:path';
import { pathToFileURL } from 'node:url';

const args = process.argv.slice(2);
const cwd = process.cwd();
fs.writeFileSync(path.join(cwd, 'ran.marker'), JSON.stringify(args));

let outFile = '';
let cfgFile = '';
let covDir = '';
let covEnabled = false;
let filterPat = '';
for (let i = 0; i < args.length; i++) {
  const a = args[i];
  if (a.startsWith('--outputFile=')) outFile = a.slice('--outputFile='.length);
  else if (a === '--config' && i + 1 < args.length) cfgFile = args[++i];
  else if (a === '--coverage.enabled=true') covEnabled = true;
  else if (a.startsWith('--coverage.reportsDirectory=')) covDir = a.slice('--coverage.reportsDirectory='.length);
  else if (a === '-t' && i + 1 < args.length) filterPat = args[++i];
}

const srcFile = path.join(cwd, srcRel);
const testFile = path.join(cwd, testRel);
const srcText = fs.readFileSync(srcFile, 'utf8');

if (covEnabled && covDir) {
  fs.mkdirSync(covDir, { recursive: true });
  const istanbul = {
    [srcFile]: {
      path: srcFile,
      statementMap: { '0': { start: { line: 1, column: 0 }, end: { line: 1, column: 20 } } },
      fnMap: { '0': { name: pkgId, decl: { start: { line: 1, column: 0 }, end: { line: 1, column: 10 } }, loc: { start: { line: 1, column: 0 }, end: { line: 1, column: 20 } }, line: 1 } },
      branchMap: {},
      s: { '0': 1 },
      f: { '0': 1 },
      b: {},
    },
  };
  fs.writeFileSync(path.join(covDir, 'coverage-final.json'), JSON.stringify(istanbul));
} else if (cfgFile && cfgFile.endsWith('vitest.cov.mjs')) {
  const setupSrc = fs.readFileSync(path.join(path.dirname(cfgFile), 'setup-cov.mjs'), 'utf8');
  const m = setupSrc.match(/const runDir = ("[^"]+");/);
  const v8Dir = m ? JSON.parse(m[1]) : path.dirname(cfgFile);
  fs.mkdirSync(v8Dir, { recursive: true });
  const snap = {
    result: [{
      scriptId: pkgId,
      url: pathToFileURL(srcFile).href,
      functions: [{ functionName: pkgId, ranges: [{ startOffset: 0, endOffset: srcText.length, count: 1 }], isBlockCoverage: true }],
    }],
  };
  fs.writeFileSync(path.join(v8Dir, 'v8-' + pkgId + '.json'), JSON.stringify(snap));
}

if (pkgId === 'web' && filterPat === 'WEB_NO_TESTS') {
  const report = {
    numTotalTestSuites: 0, numPassedTestSuites: 0, numFailedTestSuites: 0,
    numTotalTests: 0, numPassedTests: 0, numFailedTests: 0,
    numPendingTests: 0, numTodoTests: 0, startTime: Date.now(), success: true, testResults: [],
  };
  if (outFile) { fs.mkdirSync(path.dirname(outFile), { recursive: true }); fs.writeFileSync(outFile, JSON.stringify(report)); }
  process.exit(0);
}

const shouldFail = (pkgId === 'desktop' && filterPat === 'DESKTOP_FAIL');
const passN = shouldFail ? 0 : passCount;
const failN = shouldFail ? 1 : 0;
const report = {
  numTotalTestSuites: 1,
  numPassedTestSuites: shouldFail ? 0 : 1,
  numFailedTestSuites: shouldFail ? 1 : 0,
  numTotalTests: passN + failN,
  numPassedTests: passN,
  numFailedTests: failN,
  numPendingTests: 0,
  numTodoTests: 0,
  startTime: Date.now(),
  success: !shouldFail,
  testResults: [{
    name: testFile,
    status: shouldFail ? 'failed' : 'passed',
    startTime: Date.now(),
    endTime: Date.now() + 1,
    assertionResults: shouldFail ? [{
      ancestorTitles: [pkgId],
      title: 'desktop failure',
      status: 'failed',
      location: { line: 1, column: 1 },
      failureMessages: ['AssertionError: expected 1 to equal 2\n    at ' + testFile + ':1:1'],
    }] : [{
      ancestorTitles: [pkgId],
      title: 'ok',
      status: 'passed',
      failureMessages: [],
    }],
  }],
};
if (outFile) {
  fs.mkdirSync(path.dirname(outFile), { recursive: true });
  fs.writeFileSync(outFile, JSON.stringify(report));
}
process.exit(shouldFail ? 1 : 0);
`
		out, _ := strings.concatenate({hdr, body}, alloc)
		return out
	}

	desk_shim := make_shim("desktop", "src/a.ts", "src/a.test.ts", 2, alloc)
	defer delete(desk_shim, alloc)
	_write_file(t, tmp_dir, {"apps", "desktop", "frontend", "node_modules", ".bin", "vitest"}, desk_shim, alloc)
	desk_bin, _ := os.join_path({tmp_dir, "apps", "desktop", "frontend", "node_modules", ".bin", "vitest"}, alloc)
	defer delete(desk_bin, alloc)
	testing.expect_value(t, os.chmod(desk_bin, os.perm(0o755)), nil)

	web_shim := make_shim("web", "src/b.ts", "src/b.test.ts", 3, alloc)
	defer delete(web_shim, alloc)
	_write_file(t, tmp_dir, {"apps", "web", "node_modules", ".bin", "vitest"}, web_shim, alloc)
	web_bin, _ := os.join_path({tmp_dir, "apps", "web", "node_modules", ".bin", "vitest"}, alloc)
	defer delete(web_bin, alloc)
	testing.expect_value(t, os.chmod(web_bin, os.perm(0o755)), nil)

	web_marker, _ := os.join_path({tmp_dir, "apps", "web", "ran.marker"}, alloc)
	defer delete(web_marker, alloc)

	// 1. Full run across both frontends (skipping pure-types `packages/types/`!):
	//    Aggregated passed=5, total=5, suites=2/2 + merged Path B `mimir-v8` coverage across BOTH frontends!
	{
		c := _run_capture({"test", "--coverage", "--json"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "two-frontend mimir-v8 failed: out=%s err=%s", c.stdout, c.stderr)
		testing.expectf(t, strings.contains(c.stdout, `"passed":5`), "expected aggregated passed=5, got: %s", c.stdout)
		testing.expectf(t, strings.contains(c.stdout, `"suites_passed":2`), "expected suites_passed=2, got: %s", c.stdout)
		testing.expectf(t, strings.contains(c.stdout, `"files_total":2`), "expected 2 files in merged mimir-v8 coverage, got: %s", c.stdout)
		testing.expect(t, !strings.contains(c.stdout, "RUNNER_NOT_FOUND"), "pure-types package must be skipped cleanly")
	}

	// 2. Path A (`--coverage-provider v8`) merges BOTH frontends' Istanbul reports!
	{
		c := _run_capture({"test", "--coverage", "--coverage-provider", "v8", "--json"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "two-frontend Path A v8 failed: out=%s err=%s", c.stdout, c.stderr)
		testing.expectf(t, strings.contains(c.stdout, `"provider":"vitest-v8"`), "expected vitest-v8 provider, got: %s", c.stdout)
		testing.expectf(t, strings.contains(c.stdout, `"files_total":2`), "expected 2 files in merged Path A coverage, got: %s", c.stdout)
	}

	// 3. Status precedence: `Pass` (desktop) + `No_Tests` (web) == `Pass`!
	{
		c := _run_capture({"test", "-t", "WEB_NO_TESTS", "--json"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "Pass + No_Tests must exit Ok: out=%s err=%s", c.stdout, c.stderr)
		testing.expectf(t, strings.contains(c.stdout, `"status":"pass"`), "Pass + No_Tests must aggregate to pass, got: %s", c.stdout)
		testing.expectf(t, strings.contains(c.stdout, `"passed":2`), "expected passed=2, got: %s", c.stdout)
	}

	// 4. Failure without `--bail` runs BOTH frontends (failed=1, passed=3, total=4).
	_ = os.remove(web_marker)
	{
		c := _run_capture({"test", "-t", "DESKTOP_FAIL", "--json"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Diag_Error)
		testing.expectf(t, strings.contains(c.stdout, `"status":"fail"`), "expected fail status, got: %s", c.stdout)
		testing.expectf(t, strings.contains(c.stdout, `"passed":3`), "without --bail web must still run, got: %s", c.stdout)
		testing.expectf(t, strings.contains(c.stdout, `"failed":1`), "expected failed=1, got: %s", c.stdout)
		testing.expectf(t, strings.contains(c.stdout, `"file":"apps/desktop/frontend/src/a.test.ts"`), "failure file must be repo-relative, got: %s", c.stdout)
		testing.expect(t, os.is_file(web_marker), "web ran when --bail was not set")
	}

	// 5. Failure WITH `--bail` stops immediately after `apps/desktop/frontend` fails (NEVER runs `apps/web`!).
	_ = os.remove(web_marker)
	{
		c := _run_capture({"test", "-t", "DESKTOP_FAIL", "--bail", "--json"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Diag_Error)
		testing.expectf(t, strings.contains(c.stdout, `"failed":1`), "expected failed=1, got: %s", c.stdout)
		testing.expectf(t, strings.contains(c.stdout, `"passed":0`), "with --bail web must NOT run, got: %s", c.stdout)
		testing.expect(t, !os.exists(web_marker), "apps/web must NOT be executed after --bail in pkg 1")
	}

	// 6. Classic subdirectory `mimir init` inside hoisted monorepo (unchanged!):
	//    `mono/node_modules/.bin/vitest` hoisted above `mono/packages/sub/mimir.toml` (sub has package.json without vitest).
	mono_dir, merr := os.make_directory_temp("", "mimir-cli-classic-sub-*", alloc)
	testing.expect_value(t, merr, nil)
	if merr != nil {
		return
	}
	defer {
		_ = os.remove_all(mono_dir)
		delete(mono_dir, alloc)
	}
	_write_file(t, mono_dir, {"node_modules", ".bin", "vitest"}, desk_shim, alloc)
	hoisted_bin, _ := os.join_path({mono_dir, "node_modules", ".bin", "vitest"}, alloc)
	defer delete(hoisted_bin, alloc)
	testing.expect_value(t, os.chmod(hoisted_bin, os.perm(0o755)), nil)

	_write_file(t, mono_dir, {"packages", "sub", "mimir.toml"}, `[workspace]
include = ["src/**"]
ignore = [".git/**", "**/node_modules/**", ".mimir/**"]
respect_gitignore = true
threads = 1
`, alloc)
	_write_file(t, mono_dir, {"packages", "sub", "package.json"}, `{"name":"sub-pkg"}`, alloc)
	_write_file(t, mono_dir, {"packages", "sub", "src", "a.ts"}, "export const x = 1;\n", alloc)
	_write_file(t, mono_dir, {"packages", "sub", "src", "a.test.ts"}, "export const t = 1;\n", alloc)

	sub_dir, _ := os.join_path({mono_dir, "packages", "sub"}, alloc)
	defer delete(sub_dir, alloc)
	{
		c := _run_capture({"test", "--json"}, sub_dir, alloc)
		defer _capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "classic subdirectory mimir init must still find hoisted vitest: out=%s err=%s", c.stdout, c.stderr)
		testing.expectf(t, strings.contains(c.stdout, `"passed":2`), "expected passed=2, got: %s", c.stdout)
	}
}

@(test)
test_cli_check_solution_tsconfig_positional_matching :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp_dir, merr := os.make_directory_temp("", "mimir-cli-sol-pos-*", alloc)
	testing.expect_value(t, merr, nil)
	if merr != nil {
		return
	}
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	_write_file(t, tmp_dir, {"mimir.toml"}, `[workspace]
include = ["src/**"]
ignore = [".git/**", "**/node_modules/**", ".mimir/**"]
respect_gitignore = true
threads = 1

[check]
tsconfig = "tsconfig.json"
svelte = false
astro = false
jsx = true
skip_lib_check = true
warnings_as_errors = false
`, alloc)

	// Solution-style tsconfig.json referencing node (index 0) and renderer (index 1).
	_write_file(t, tmp_dir, {"tsconfig.json"}, `{
  "files": [],
  "references": [
    { "path": "./tsconfig.node.json" },
    { "path": "./tsconfig.renderer.json" }
  ]
}
`, alloc)

	_write_file(t, tmp_dir, {"tsconfig.node.json"}, `{
  "compilerOptions": {
    "target": "ES2022",
    "lib": ["ES2022"],
    "strict": true,
    "noEmit": true
  },
  "include": ["src/main/**/*"]
}
`, alloc)

	_write_file(t, tmp_dir, {"tsconfig.renderer.json"}, `{
  "compilerOptions": {
    "target": "ES2022",
    "lib": ["ES2022", "DOM"],
    "jsx": "preserve",
    "strict": true,
    "noEmit": true,
    "paths": {
      "@renderer/*": ["./src/renderer/*"]
    }
  },
  "include": ["src/renderer/**/*"]
}
`, alloc)

	_write_file(t, tmp_dir, {"src", "main", "env.d.ts"}, "declare const NODE_ONLY_GLOBAL: string;\n", alloc)
	_write_file(t, tmp_dir, {"src", "main", "index.ts"}, "export const mainId: string = NODE_ONLY_GLOBAL;\n", alloc)
	_write_file(t, tmp_dir, {"src", "renderer", "env.d.ts"}, "declare const RENDERER_ONLY_GLOBAL: number;\ndeclare namespace JSX { interface IntrinsicElements { div: { children?: unknown }; } }\n", alloc)
	_write_file(t, tmp_dir, {"src", "renderer", "util.ts"}, "export const label = 'ok';\n", alloc)
	_write_file(t, tmp_dir, {"src", "renderer", "Menu.tsx"}, `import { label } from "@renderer/util";
export const n: number = RENDERER_ONLY_GLOBAL;
export const el = <div>{label}</div>;
`, alloc)

	// 1. Scoped positional check on a renderer file MUST match `tsconfig.renderer.json`
	//    (inheriting `@renderer/*` path alias, DOM lib, JSX, and renderer's `env.d.ts`).
	{
		c := _run_capture({"check", "src/renderer/Menu.tsx"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "renderer positional check must match tsconfig.renderer.json: out=%s err=%s", c.stdout, c.stderr)
	}

	// 2. Scoped positional check spanning BOTH referenced projects runs both with their own configs!
	{
		c := _run_capture({"check", "src/main/index.ts", "src/renderer/Menu.tsx"}, tmp_dir, alloc)
		defer _capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "multi-project positional check must pass both projects: out=%s err=%s", c.stdout, c.stderr)
	}
}

@(test)
test_cli_report_push_warns_on_missing_config :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp_dir, merr := os.make_directory_temp("", "mimir-cli-rep-warn-*", alloc)
	testing.expect_value(t, merr, nil)
	if merr != nil {
		return
	}
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	// Save & restore report env vars to isolate from real user ~/.config/mimir/report.toml.
	orig_cfg, had_cfg := os.lookup_env("MIMIR_REPORT_CONFIG", alloc)
	defer {
		if had_cfg {
			_ = os.set_env("MIMIR_REPORT_CONFIG", orig_cfg)
			delete(orig_cfg, alloc)
		} else {
			_ = os.unset_env("MIMIR_REPORT_CONFIG")
		}
	}
	orig_xdg, had_xdg := os.lookup_env("XDG_DATA_HOME", alloc)
	defer {
		if had_xdg {
			_ = os.set_env("XDG_DATA_HOME", orig_xdg)
			delete(orig_xdg, alloc)
		} else {
			_ = os.unset_env("XDG_DATA_HOME")
		}
	}

	missing_cfg, _ := os.join_path({tmp_dir, "missing", "report.toml"}, alloc)
	defer delete(missing_cfg, alloc)
	data_home, _ := os.join_path({tmp_dir, "xdg-data"}, alloc)
	defer delete(data_home, alloc)

	testing.expect_value(t, os.set_env("MIMIR_REPORT_CONFIG", missing_cfg), nil)
	testing.expect_value(t, os.set_env("XDG_DATA_HOME", data_home), nil)

	_write_file(t, tmp_dir, {"mimir.toml"}, "[workspace]\ninclude = [\"src/**\"]\n", alloc)

	// Create two local drafts.
	{
		c1 := _run_capture({"report", "new", "--title", "Missing config push text test"}, tmp_dir, alloc)
		defer _capture_destroy(&c1)
		testing.expect_value(t, c1.code, Exit_Code.Ok)

		c2 := _run_capture({"report", "new", "--title", "Missing config push json test"}, tmp_dir, alloc)
		defer _capture_destroy(&c2)
		testing.expect_value(t, c2.code, Exit_Code.Ok)
	}

	// 1. Text `report push 0001` succeeds non-fatally and emits clear stderr warning.
	{
		cp := _run_capture({"report", "push", "0001"}, tmp_dir, alloc)
		defer _capture_destroy(&cp)
		testing.expectf(t, cp.code == .Ok, "push must succeed non-fatally: out=%s err=%s", cp.stdout, cp.stderr)
		testing.expectf(t, strings.contains(cp.stderr, "warning: report config not found at "), "missing stderr warning: %s", cp.stderr)
		testing.expectf(t, strings.contains(cp.stderr, "falling back to local backend ("), "missing local backend note: %s", cp.stderr)
		testing.expectf(t, strings.contains(cp.stderr, "Run 'mimir report config' or run outside sandbox to sync with GitHub."), "missing remediation hint: %s", cp.stderr)
	}

	// 2. JSON `report push 0002 --json` emits warning on stderr AND includes config_exists/warning in summary JSON.
	{
		cp := _run_capture({"report", "push", "0002", "--json"}, tmp_dir, alloc)
		defer _capture_destroy(&cp)
		testing.expectf(t, cp.code == .Ok, "json push must succeed non-fatally: out=%s err=%s", cp.stdout, cp.stderr)
		testing.expect(t, strings.contains(cp.stderr, "warning: report config not found at "))
		testing.expectf(t, strings.contains(cp.stdout, `"config_exists":false`), "expected config_exists:false in json summary: %s", cp.stdout)
		testing.expectf(t, strings.contains(cp.stdout, `"warning":"warning: report config not found at `), "expected warning in json summary: %s", cp.stdout)
	}
}

@(test)
test_cli_schema_skill_and_help :: proc(t: ^testing.T) {
	alloc := context.allocator

	// 1. `mimir schema skill` prints only the [skill] section schema.
	{
		c := _run_capture({"schema", "skill"}, ".", alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect_value(t, len(c.stderr), 0)
		testing.expect(t, strings.contains(c.stdout, "[skill]"))
		testing.expect(t, strings.contains(c.stdout, "dir:"))
		testing.expect(t, strings.contains(c.stdout, "packs:"))
		testing.expect(t, !strings.contains(c.stdout, "[workspace]"))
	}

	// 2. `mimir schema` includes [skill], `help schema` lists `skill`, unknown section mentions `skill`.
	{
		c1 := _run_capture({"schema"}, ".", alloc)
		defer _capture_destroy(&c1)
		testing.expect_value(t, c1.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c1.stdout, "[skill]"))

		c2 := _run_capture({"help", "schema"}, ".", alloc)
		defer _capture_destroy(&c2)
		testing.expect_value(t, c2.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c2.stdout, "skill"))

		c3 := _run_capture({"schema", "bogus_section"}, ".", alloc)
		defer _capture_destroy(&c3)
		testing.expect_value(t, c3.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, strings.contains(c3.stderr, "skill"))
	}

	// 3. `mimir help skill` documents sync|status|path and all flags.
	{
		c := _run_capture({"help", "skill"}, ".", alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c.stdout, "sync|status|path"))
		testing.expect(t, strings.contains(c.stdout, "--dir"))
		testing.expect(t, strings.contains(c.stdout, "--no-odin"))
		testing.expect(t, strings.contains(c.stdout, "--prune"))
		testing.expect(t, strings.contains(c.stdout, "--config"))
		testing.expect(t, strings.contains(c.stdout, "--json"))
	}
}

@(test)
test_skill_config_discovery_packs_and_overrides :: proc(t: ^testing.T) {
	alloc := context.allocator

	tmp_root, tmp_err := os.make_directory_temp("", "mimir-cli-skill-cfg-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	proj, _ := os.join_path({tmp_root, "proj"}, alloc)
	defer delete(proj, alloc)
	nested, _ := os.join_path({proj, "src", "nested"}, alloc)
	defer delete(nested, alloc)
	testing.expect_value(t, os.make_directory_all(nested), nil)

	_write_file(t, proj, {"mimir.toml"}, `[workspace]
include = ["src/**"]
ignore = [".git/**", "node_modules/**"]
respect_gitignore = true
threads = 0

[skill]
dir = "specs/skills"
packs = ["mimir", "odin-modern"]
`, alloc)

	// 1. Subcommand discovery from nested subdirectory writes relative to project_root (`proj/specs/skills`), not `nested`.
	{
		c := _run_capture({"skill", "sync"}, nested, alloc)
		defer _capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "sync from nested failed: out=%s err=%s", c.stdout, c.stderr)
		testing.expect_value(t, len(c.stderr), 0)
		testing.expect_value(
			t,
			c.stdout,
			"ok: synced mimir skill -> specs/skills/mimir (12 files: 12 written, 0 unchanged, 0 removed)\n" +
				"ok: synced odin-modern skill -> specs/skills/odin-modern (3 files: 3 written, 0 unchanged, 0 removed)\n",
		)

		root_mimir, _ := os.join_path({proj, "specs", "skills", "mimir", "SKILL.md"}, alloc)
		defer delete(root_mimir, alloc)
		testing.expect(t, os.is_file(root_mimir), "mimir skill must be installed under project_root/specs/skills")

		root_odin, _ := os.join_path({proj, "specs", "skills", "odin-modern", "SKILL.md"}, alloc)
		defer delete(root_odin, alloc)
		testing.expect(t, os.is_file(root_odin), "odin-modern skill must be installed under project_root/specs/skills")

		nested_wrong, _ := os.join_path({nested, "specs"}, alloc)
		defer delete(nested_wrong, alloc)
		testing.expect(t, !os.exists(nested_wrong), "must not create specs/ inside nested cwd")
	}

	// 2. `--dir` overrides `[skill].dir` relative to cwd for a one-off sync.
	{
		c := _run_capture({"skill", "sync", "--dir", "local_skills"}, nested, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		// `src/nested/local_skills` is inside `workspace.include = ["src/**"]`, so overlap warning fires!
		testing.expect(t, strings.contains(c.stderr, "src/nested/local_skills"))

		local_mimir, _ := os.join_path({nested, "local_skills", "mimir", "SKILL.md"}, alloc)
		defer delete(local_mimir, alloc)
		testing.expect(t, os.is_file(local_mimir), "--dir must resolve relative to cwd")
	}
	{
		c := _run_capture({"skill", "sync", "--dir", "custom_skills"}, proj, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect_value(t, len(c.stderr), 0)

		custom_mimir, _ := os.join_path({proj, "custom_skills", "mimir", "SKILL.md"}, alloc)
		defer delete(custom_mimir, alloc)
		testing.expect(t, os.is_file(custom_mimir))
	}

	// 3. `packs = ["mimir"]` installs only mimir.
	proj_mimir_only, _ := os.join_path({tmp_root, "mimir_only"}, alloc)
	defer delete(proj_mimir_only, alloc)
	_write_file(t, proj_mimir_only, {"mimir.toml"}, `[workspace]
include = ["src/**"]
ignore = []
respect_gitignore = true
threads = 0

[skill]
dir = "specs/skills"
packs = ["mimir"]
`, alloc)
	{
		c := _run_capture({"skill", "sync"}, proj_mimir_only, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect_value(t, len(c.stderr), 0)
		testing.expect_value(
			t,
			c.stdout,
			"ok: synced mimir skill -> specs/skills/mimir (12 files: 12 written, 0 unchanged, 0 removed)\n",
		)

		odin_dir, _ := os.join_path({proj_mimir_only, "specs", "skills", "odin-modern"}, alloc)
		defer delete(odin_dir, alloc)
		testing.expect(t, !os.exists(odin_dir), "odin-modern must not be created when packs = [\"mimir\"]")
	}

	// 4. `packs = []` prints 0 packs summary cleanly.
	proj_empty_packs, _ := os.join_path({tmp_root, "empty_packs"}, alloc)
	defer delete(proj_empty_packs, alloc)
	_write_file(t, proj_empty_packs, {"mimir.toml"}, `[workspace]
include = ["src/**"]
ignore = []
respect_gitignore = true
threads = 0

[skill]
dir = "specs/skills"
packs = []
`, alloc)
	{
		c := _run_capture({"skill", "sync"}, proj_empty_packs, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect_value(t, len(c.stderr), 0)
		testing.expect_value(t, c.stdout, "ok: synced 0 skill packs -> specs/skills (packs = [])\n")
	}

	// 5. `--config <path>` valid, missing, and invalid; broken discovered `mimir.toml` fails loudly.
	{
		custom_cfg, _ := os.join_path({proj_mimir_only, "mimir.toml"}, alloc)
		defer delete(custom_cfg, alloc)

		c_ok := _run_capture({"skill", "path", "--config", custom_cfg}, tmp_root, alloc)
		defer _capture_destroy(&c_ok)
		testing.expect_value(t, c_ok.code, Exit_Code.Ok)
		testing.expect_value(t, c_ok.stdout, "specs/skills\n")
		testing.expect_value(t, len(c_ok.stderr), 0)

		c_miss := _run_capture({"skill", "sync", "--config", "does-not-exist.toml"}, tmp_root, alloc)
		defer _capture_destroy(&c_miss)
		testing.expect_value(t, c_miss.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, strings.contains(c_miss.stderr, "not found"))
	}

	proj_broken, _ := os.join_path({tmp_root, "broken_cfg"}, alloc)
	defer delete(proj_broken, alloc)
	_write_file(t, proj_broken, {"mimir.toml"}, `[workspace]
include = ["src/**"]
ignore = []
respect_gitignore = true
threads = 0

[skill]
dir = "../escape"
`, alloc)
	{
		c_sync := _run_capture({"skill", "sync"}, proj_broken, alloc)
		defer _capture_destroy(&c_sync)
		testing.expect_value(t, c_sync.code, Exit_Code.Diag_Error)
		testing.expect_value(t, len(c_sync.stdout), 0)
		testing.expect(t, strings.contains(c_sync.stderr, "X9114"))

		c_path := _run_capture({"skill", "path"}, proj_broken, alloc)
		defer _capture_destroy(&c_path)
		testing.expect_value(t, c_path.code, Exit_Code.Diag_Error)
		testing.expect_value(t, len(c_path.stdout), 0)

		c_stat := _run_capture({"skill", "status", "--json"}, proj_broken, alloc)
		defer _capture_destroy(&c_stat)
		testing.expect_value(t, c_stat.code, Exit_Code.Diag_Error)
		testing.expect_value(t, len(c_stat.stdout), 0)
	}

	// 6. Subcommand-specific flag rejections.
	{
		c1 := _run_capture({"skill", "sync", "--json"}, proj, alloc)
		defer _capture_destroy(&c1)
		testing.expect_value(t, c1.code, Exit_Code.Usage_Or_Config)

		c2 := _run_capture({"skill", "status", "--prune"}, proj, alloc)
		defer _capture_destroy(&c2)
		testing.expect_value(t, c2.code, Exit_Code.Usage_Or_Config)

		c3 := _run_capture({"skill", "path", "--prune"}, proj, alloc)
		defer _capture_destroy(&c3)
		testing.expect_value(t, c3.code, Exit_Code.Usage_Or_Config)

		c4 := _run_capture({"skill", "path", "--json"}, proj, alloc)
		defer _capture_destroy(&c4)
		testing.expect_value(t, c4.code, Exit_Code.Usage_Or_Config)

		c5 := _run_capture({"skill", "path", "--no-odin"}, proj, alloc)
		defer _capture_destroy(&c5)
		testing.expect_value(t, c5.code, Exit_Code.Usage_Or_Config)
	}
}

@(test)
test_skill_legacy_ghosts_disabled_packs_and_prune :: proc(t: ^testing.T) {
	alloc := context.allocator

	tmp_root, tmp_err := os.make_directory_temp("", "mimir-cli-skill-prune-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	// 1. Legacy ghost warning & selective `--prune` preserving sibling skills & untracked user files.
	proj, _ := os.join_path({tmp_root, "migrate"}, alloc)
	defer delete(proj, alloc)
	testing.expect_value(t, os.make_directory(proj), nil)

	// Install in default `.agents/skills` first.
	{
		c := _run_capture({"skill", "sync"}, proj, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
	}

	// Add sibling user skill and untracked file inside `.agents/skills/mimir`.
	sib_text := "# keep sibling skill\n"
	untracked_text := "# keep user notes\n"
	_write_file(t, proj, {".agents", "skills", "user-skill", "SKILL.md"}, sib_text, alloc)
	_write_file(t, proj, {".agents", "skills", "mimir", "my-notes.md"}, untracked_text, alloc)

	// Now configure `[skill] dir = "specs/skills"` in `mimir.toml`.
	_write_file(t, proj, {"mimir.toml"}, `[workspace]
include = ["src/**"]
ignore = [".git/**"]
respect_gitignore = true
threads = 0

[skill]
dir = "specs/skills"
packs = ["mimir", "odin-modern"]
`, alloc)

	// Sync without `--prune` warns on stderr and NEVER deletes legacy files.
	{
		c := _run_capture({"skill", "sync"}, proj, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c.stderr, ".agents/skills/mimir"), "must warn about legacy mimir ghost")
		testing.expect(t, strings.contains(c.stderr, ".agents/skills/odin-modern"), "must warn about legacy odin-modern ghost")
		testing.expect(t, strings.contains(c.stderr, "mimir skill sync --prune"), "warning must hint --prune")

		leg_mimir, _ := os.join_path({proj, ".agents", "skills", "mimir", "SKILL.md"}, alloc)
		defer delete(leg_mimir, alloc)
		testing.expect(t, os.is_file(leg_mimir), "legacy files must stay untouched without --prune")
	}

	// Sync with `--prune` removes ONLY manifest-managed files & empty dirs, preserving sibling & untracked files.
	{
		c := _run_capture({"skill", "sync", "--prune"}, proj, alloc)
		defer _capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "sync --prune failed: out=%s err=%s", c.stdout, c.stderr)
		testing.expect_value(t, len(c.stderr), 0)
		testing.expect(t, strings.contains(c.stdout, "ok: pruned mimir skill <- .agents/skills/mimir (12 files removed)"))
		testing.expect(t, strings.contains(c.stdout, "ok: pruned odin-modern skill <- .agents/skills/odin-modern (3 files removed)"))

		leg_mimir_skill, _ := os.join_path({proj, ".agents", "skills", "mimir", "SKILL.md"}, alloc)
		defer delete(leg_mimir_skill, alloc)
		testing.expect(t, !os.exists(leg_mimir_skill), "managed SKILL.md must be pruned")

		leg_mimir_mf, _ := os.join_path({proj, ".agents", "skills", "mimir", ".mimir-skill-manifest"}, alloc)
		defer delete(leg_mimir_mf, alloc)
		testing.expect(t, !os.exists(leg_mimir_mf), "managed manifest must be pruned")

		leg_mimir_refs, _ := os.join_path({proj, ".agents", "skills", "mimir", "references"}, alloc)
		defer delete(leg_mimir_refs, alloc)
		testing.expect(t, !os.exists(leg_mimir_refs), "empty references/ subdir must be removed")

		leg_odin_dir, _ := os.join_path({proj, ".agents", "skills", "odin-modern"}, alloc)
		defer delete(leg_odin_dir, alloc)
		testing.expect(t, !os.exists(leg_odin_dir), "empty legacy odin-modern dir must be removed")

		// Untracked user file inside `.agents/skills/mimir/` and sibling skill MUST remain untouched!
		untracked_path, _ := os.join_path({proj, ".agents", "skills", "mimir", "my-notes.md"}, alloc)
		defer delete(untracked_path, alloc)
		u_bytes, u_err := os.read_entire_file(untracked_path, alloc)
		testing.expect_value(t, u_err, nil)
		defer delete(u_bytes, alloc)
		testing.expect_value(t, string(u_bytes), untracked_text)

		sib_path, _ := os.join_path({proj, ".agents", "skills", "user-skill", "SKILL.md"}, alloc)
		defer delete(sib_path, alloc)
		s_bytes, s_err := os.read_entire_file(sib_path, alloc)
		testing.expect_value(t, s_err, nil)
		defer delete(s_bytes, alloc)
		testing.expect_value(t, string(s_bytes), sib_text)
	}

	// 2. When legacy `.agents/skills` has no sibling/untracked files, `--prune` removes `.agents/skills` completely.
	proj_clean_leg, _ := os.join_path({tmp_root, "clean_legacy"}, alloc)
	defer delete(proj_clean_leg, alloc)
	testing.expect_value(t, os.make_directory(proj_clean_leg), nil)
	{
		c0 := _run_capture({"skill", "sync"}, proj_clean_leg, alloc)
		defer _capture_destroy(&c0)
		testing.expect_value(t, c0.code, Exit_Code.Ok)
	}
	_write_file(t, proj_clean_leg, {"mimir.toml"}, `[workspace]
include = ["src/**"]
ignore = []
respect_gitignore = true
threads = 0

[skill]
dir = "specs/skills"
packs = ["mimir"]
`, alloc)
	{
		c := _run_capture({"skill", "sync", "--prune"}, proj_clean_leg, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		leg_base, _ := os.join_path({proj_clean_leg, ".agents", "skills"}, alloc)
		defer delete(leg_base, alloc)
		testing.expect(t, !os.exists(leg_base), "empty legacy .agents/skills dir must be removed on prune")
	}

	// 3. One-off `--no-odin --prune` does NOT prune config-enabled `odin-modern`.
	{
		c := _run_capture({"skill", "sync", "--no-odin", "--prune"}, proj, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect_value(t, len(c.stderr), 0)
		odin_file, _ := os.join_path({proj, "specs", "skills", "odin-modern", "SKILL.md"}, alloc)
		defer delete(odin_file, alloc)
		testing.expect(t, os.is_file(odin_file), "one-off --no-odin --prune must not prune config-enabled odin-modern")
	}

	// 4. Disabling `odin-modern` in `[skill].packs` warns and then prunes managed `odin-modern`,
	//    while preserving unmanaged user `odin-modern`.
	_write_file(t, proj, {"mimir.toml"}, `[workspace]
include = ["src/**"]
ignore = [".git/**"]
respect_gitignore = true
threads = 0

[skill]
dir = "specs/skills"
packs = ["mimir"]
`, alloc)
	{
		c_warn := _run_capture({"skill", "sync"}, proj, alloc)
		defer _capture_destroy(&c_warn)
		testing.expect_value(t, c_warn.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c_warn.stderr, "specs/skills/odin-modern"))
		testing.expect(t, strings.contains(c_warn.stderr, "disabled_pack"))

		c_prune := _run_capture({"skill", "sync", "--prune"}, proj, alloc)
		defer _capture_destroy(&c_prune)
		testing.expect_value(t, c_prune.code, Exit_Code.Ok)
		testing.expect_value(t, len(c_prune.stderr), 0)
		testing.expect(t, strings.contains(c_prune.stdout, "ok: pruned odin-modern skill <- specs/skills/odin-modern (3 files removed)"))

		odin_dir, _ := os.join_path({proj, "specs", "skills", "odin-modern"}, alloc)
		defer delete(odin_dir, alloc)
		testing.expect(t, !os.exists(odin_dir), "managed disabled odin-modern must be pruned")
	}

	// Plant an unmanaged user `specs/skills/odin-modern/SKILL.md` (no manifest) -> MUST NOT warn or prune!
	user_odin_text := "# custom hand-written odin-modern\n"
	_write_file(t, proj, {"specs", "skills", "odin-modern", "SKILL.md"}, user_odin_text, alloc)
	{
		c := _run_capture({"skill", "sync", "--prune"}, proj, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect_value(t, len(c.stderr), 0)
		testing.expect(t, !strings.contains(c.stdout, "pruned"))

		uo_path, _ := os.join_path({proj, "specs", "skills", "odin-modern", "SKILL.md"}, alloc)
		defer delete(uo_path, alloc)
		uo_bytes, uo_err := os.read_entire_file(uo_path, alloc)
		testing.expect_value(t, uo_err, nil)
		defer delete(uo_bytes, alloc)
		testing.expect_value(t, string(uo_bytes), user_odin_text)
	}
}

@(test)
test_skill_symlink_hardening_sync_and_prune :: proc(t: ^testing.T) {
	alloc := context.allocator

	tmp_root, tmp_err := os.make_directory_temp("", "mimir-cli-skill-sym-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	ext_dir, _ := os.join_path({tmp_root, "external"}, alloc)
	defer delete(ext_dir, alloc)
	ext_sentinel_text := "EXTERNAL_SENTINEL_UNTOUCHED\n"
	_write_file(t, ext_dir, {"SKILL.md"}, ext_sentinel_text, alloc)
	_write_file(t, ext_dir, {"config.md"}, ext_sentinel_text, alloc)
	_write_file(t, ext_dir, {".mimir-skill-manifest"}, "SKILL.md\n", alloc)

	ext_skill_file, _ := os.join_path({ext_dir, "SKILL.md"}, alloc)
	defer delete(ext_skill_file, alloc)
	ext_cfg_file, _ := os.join_path({ext_dir, "config.md"}, alloc)
	defer delete(ext_cfg_file, alloc)
	ext_mf_file, _ := os.join_path({ext_dir, ".mimir-skill-manifest"}, alloc)
	defer delete(ext_mf_file, alloc)

	base_cfg := `[workspace]
include = ["src/**"]
ignore = []
respect_gitignore = true
threads = 0

[skill]
dir = "specs/skills"
packs = ["mimir"]
`

	// --- SYNC symlink rejections ---

	// 1. Symlinked target base dir (`specs/skills` -> `ext_dir`).
	{
		p, _ := os.join_path({tmp_root, "sync_base_sym"}, alloc)
		defer delete(p, alloc)
		_write_file(t, p, {"mimir.toml"}, base_cfg, alloc)
		specs_dir, _ := os.join_path({p, "specs"}, alloc)
		defer delete(specs_dir, alloc)
		testing.expect_value(t, os.make_directory_all(specs_dir), nil)
		link_base, _ := os.join_path({specs_dir, "skills"}, alloc)
		defer delete(link_base, alloc)
		testing.expect_value(t, os.symlink(ext_dir, link_base), nil)

		c := _run_capture({"skill", "sync"}, p, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.IO_Error)
		testing.expect(t, strings.contains(c.stderr, "symlink"))
	}

	// 2. Symlinked intermediate ancestor dir (`specs` -> `ext_dir`).
	{
		p, _ := os.join_path({tmp_root, "sync_ancestor_sym"}, alloc)
		defer delete(p, alloc)
		_write_file(t, p, {"mimir.toml"}, base_cfg, alloc)
		link_specs, _ := os.join_path({p, "specs"}, alloc)
		defer delete(link_specs, alloc)
		testing.expect_value(t, os.symlink(ext_dir, link_specs), nil)

		c := _run_capture({"skill", "sync"}, p, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.IO_Error)
		testing.expect(t, strings.contains(c.stderr, "symlink"))
	}

	// 3. Symlinked pack dir (`specs/skills/mimir` -> `ext_dir`).
	{
		p, _ := os.join_path({tmp_root, "sync_pack_sym"}, alloc)
		defer delete(p, alloc)
		_write_file(t, p, {"mimir.toml"}, base_cfg, alloc)
		skills_dir, _ := os.join_path({p, "specs", "skills"}, alloc)
		defer delete(skills_dir, alloc)
		testing.expect_value(t, os.make_directory_all(skills_dir), nil)
		link_pack, _ := os.join_path({skills_dir, "mimir"}, alloc)
		defer delete(link_pack, alloc)
		testing.expect_value(t, os.symlink(ext_dir, link_pack), nil)

		c := _run_capture({"skill", "sync"}, p, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.IO_Error)
		testing.expect(t, strings.contains(c.stderr, "symlink"))
	}

	// 4. Symlinked `references/` subdir (`specs/skills/mimir/references` -> `ext_dir`).
	{
		p, _ := os.join_path({tmp_root, "sync_refs_sym"}, alloc)
		defer delete(p, alloc)
		_write_file(t, p, {"mimir.toml"}, base_cfg, alloc)
		mimir_dir, _ := os.join_path({p, "specs", "skills", "mimir"}, alloc)
		defer delete(mimir_dir, alloc)
		testing.expect_value(t, os.make_directory_all(mimir_dir), nil)
		link_refs, _ := os.join_path({mimir_dir, "references"}, alloc)
		defer delete(link_refs, alloc)
		testing.expect_value(t, os.symlink(ext_dir, link_refs), nil)

		c := _run_capture({"skill", "sync"}, p, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.IO_Error)
		testing.expect(t, strings.contains(c.stderr, "symlink"))
	}

	// 5. Symlinked target file (`specs/skills/mimir/SKILL.md` -> `ext_skill_file`).
	{
		p, _ := os.join_path({tmp_root, "sync_file_sym"}, alloc)
		defer delete(p, alloc)
		_write_file(t, p, {"mimir.toml"}, base_cfg, alloc)
		mimir_dir, _ := os.join_path({p, "specs", "skills", "mimir"}, alloc)
		defer delete(mimir_dir, alloc)
		testing.expect_value(t, os.make_directory_all(mimir_dir), nil)
		link_file, _ := os.join_path({mimir_dir, "SKILL.md"}, alloc)
		defer delete(link_file, alloc)
		testing.expect_value(t, os.symlink(ext_skill_file, link_file), nil)

		c := _run_capture({"skill", "sync"}, p, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.IO_Error)
	}

	// 6. Symlinked manifest (`specs/skills/mimir/.mimir-skill-manifest` -> `ext_mf_file`).
	{
		p, _ := os.join_path({tmp_root, "sync_mf_sym"}, alloc)
		defer delete(p, alloc)
		_write_file(t, p, {"mimir.toml"}, base_cfg, alloc)
		mimir_dir, _ := os.join_path({p, "specs", "skills", "mimir"}, alloc)
		defer delete(mimir_dir, alloc)
		testing.expect_value(t, os.make_directory_all(mimir_dir), nil)
		link_mf, _ := os.join_path({mimir_dir, ".mimir-skill-manifest"}, alloc)
		defer delete(link_mf, alloc)
		testing.expect_value(t, os.symlink(ext_mf_file, link_mf), nil)

		c := _run_capture({"skill", "sync"}, p, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.IO_Error)
	}

	// --- PRUNE symlink rejections ---

	// 7. Symlinked legacy base dir (`.agents/skills` -> `ext_dir`).
	{
		p, _ := os.join_path({tmp_root, "prune_base_sym"}, alloc)
		defer delete(p, alloc)
		_write_file(t, p, {"mimir.toml"}, base_cfg, alloc)
		agents_dir, _ := os.join_path({p, ".agents"}, alloc)
		defer delete(agents_dir, alloc)
		testing.expect_value(t, os.make_directory_all(agents_dir), nil)
		link_base, _ := os.join_path({agents_dir, "skills"}, alloc)
		defer delete(link_base, alloc)
		testing.expect_value(t, os.symlink(ext_dir, link_base), nil)

		c := _run_capture({"skill", "sync", "--prune"}, p, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.IO_Error)
		testing.expect(t, strings.contains(c.stderr, "symlink"))
	}

	// 8. Symlinked legacy pack dir (`.agents/skills/mimir` -> `ext_dir`).
	{
		p, _ := os.join_path({tmp_root, "prune_pack_sym"}, alloc)
		defer delete(p, alloc)
		_write_file(t, p, {"mimir.toml"}, base_cfg, alloc)
		leg_skills, _ := os.join_path({p, ".agents", "skills"}, alloc)
		defer delete(leg_skills, alloc)
		testing.expect_value(t, os.make_directory_all(leg_skills), nil)
		link_pack, _ := os.join_path({leg_skills, "mimir"}, alloc)
		defer delete(link_pack, alloc)
		testing.expect_value(t, os.symlink(ext_dir, link_pack), nil)

		c := _run_capture({"skill", "sync", "--prune"}, p, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.IO_Error)
		testing.expect(t, strings.contains(c.stderr, "symlink"))
	}

	// 9. Symlinked legacy manifest (`.agents/skills/mimir/.mimir-skill-manifest` -> `ext_mf_file`).
	{
		p, _ := os.join_path({tmp_root, "prune_mf_sym"}, alloc)
		defer delete(p, alloc)
		_write_file(t, p, {"mimir.toml"}, base_cfg, alloc)
		leg_mimir, _ := os.join_path({p, ".agents", "skills", "mimir"}, alloc)
		defer delete(leg_mimir, alloc)
		testing.expect_value(t, os.make_directory_all(leg_mimir), nil)
		link_mf, _ := os.join_path({leg_mimir, ".mimir-skill-manifest"}, alloc)
		defer delete(link_mf, alloc)
		testing.expect_value(t, os.symlink(ext_mf_file, link_mf), nil)

		c := _run_capture({"skill", "sync", "--prune"}, p, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.IO_Error)
		testing.expect(t, strings.contains(c.stderr, "symlink"))
	}

	// 10. Symlinked `references/` subdir inside legacy pack during `--prune`.
	{
		p, _ := os.join_path({tmp_root, "prune_refs_sym"}, alloc)
		defer delete(p, alloc)
		_write_file(t, p, {"mimir.toml"}, base_cfg, alloc)
		_write_file(t, p, {".agents", "skills", "mimir", "SKILL.md"}, "local\n", alloc)
		_write_file(t, p, {".agents", "skills", "mimir", ".mimir-skill-manifest"}, "SKILL.md\nreferences/config.md\n", alloc)
		link_refs, _ := os.join_path({p, ".agents", "skills", "mimir", "references"}, alloc)
		defer delete(link_refs, alloc)
		testing.expect_value(t, os.symlink(ext_dir, link_refs), nil)

		c := _run_capture({"skill", "sync", "--prune"}, p, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.IO_Error)
		testing.expect(t, strings.contains(c.stderr, "symlink"))

		// Preflight must have prevented deleting local SKILL.md too.
		local_skill, _ := os.join_path({p, ".agents", "skills", "mimir", "SKILL.md"}, alloc)
		defer delete(local_skill, alloc)
		testing.expect(t, os.is_file(local_skill), "preflight symlink failure must not partially delete files")
	}

	// 11. Symlinked file inside legacy pack during `--prune`.
	{
		p, _ := os.join_path({tmp_root, "prune_file_sym"}, alloc)
		defer delete(p, alloc)
		_write_file(t, p, {"mimir.toml"}, base_cfg, alloc)
		_write_file(t, p, {".agents", "skills", "mimir", ".mimir-skill-manifest"}, "SKILL.md\n", alloc)
		link_file, _ := os.join_path({p, ".agents", "skills", "mimir", "SKILL.md"}, alloc)
		defer delete(link_file, alloc)
		testing.expect_value(t, os.symlink(ext_skill_file, link_file), nil)

		c := _run_capture({"skill", "sync", "--prune"}, p, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.IO_Error)
		testing.expect(t, strings.contains(c.stderr, "symlink"))
	}

	// Verify all external sentinel files remain byte-for-byte untouched!
	for fpath in ([?]string{ext_skill_file, ext_cfg_file}) {
		data, err := os.read_entire_file(fpath, alloc)
		testing.expect_value(t, err, nil)
		defer delete(data, alloc)
		testing.expect_value(t, string(data), ext_sentinel_text)
	}
}

@(test)
test_skill_workspace_overlap_path_and_status :: proc(t: ^testing.T) {
	alloc := context.allocator

	tmp_root, tmp_err := os.make_directory_temp("", "mimir-cli-skill-status-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	// 1. Default path without mimir.toml.
	empty_dir, _ := os.join_path({tmp_root, "empty"}, alloc)
	defer delete(empty_dir, alloc)
	testing.expect_value(t, os.make_directory(empty_dir), nil)
	{
		cp := _run_capture({"skill", "path"}, empty_dir, alloc)
		defer _capture_destroy(&cp)
		testing.expect_value(t, cp.code, Exit_Code.Ok)
		testing.expect_value(t, cp.stdout, ".agents/skills\n")
		testing.expect_value(t, len(cp.stderr), 0)

		cp_flag := _run_capture({"skill", "path", "--dir", ".claude/skills/"}, empty_dir, alloc)
		defer _capture_destroy(&cp_flag)
		testing.expect_value(t, cp_flag.code, Exit_Code.Ok)
		testing.expect_value(t, cp_flag.stdout, ".claude/skills\n")
	}

	// 2. Project with overlapping `[workspace].include = ["specs/**"]` and `[skill] dir = "specs/skills"`.
	proj, _ := os.join_path({tmp_root, "overlap_proj"}, alloc)
	defer delete(proj, alloc)
	nested, _ := os.join_path({proj, "specs", "sub"}, alloc)
	defer delete(nested, alloc)
	testing.expect_value(t, os.make_directory_all(nested), nil)

	_write_file(t, proj, {"mimir.toml"}, `[workspace]
include = ["specs/**"]
ignore = [".git/**"]
respect_gitignore = true
threads = 0

[skill]
dir = "specs/skills"
packs = ["mimir", "odin-modern"]
`, alloc)

	// `path` from nested subdir returns configured `specs/skills`.
	{
		c := _run_capture({"skill", "path"}, nested, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect_value(t, c.stdout, "specs/skills\n")
	}

	// `status` before sync reports missing + workspace_overlap: true (text + JSON).
	{
		ct := _run_capture({"skill", "status"}, proj, alloc)
		defer _capture_destroy(&ct)
		testing.expect_value(t, ct.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(ct.stdout, "dir: specs/skills (source: config)"))
		testing.expect(t, strings.contains(ct.stdout, "pack mimir: missing (specs/skills/mimir)"))
		testing.expect(t, strings.contains(ct.stdout, "pack odin-modern: missing (specs/skills/odin-modern)"))
		testing.expect(t, strings.contains(ct.stdout, "workspace_overlap: true"))

		cj := _run_capture({"skill", "status", "--json"}, proj, alloc)
		defer _capture_destroy(&cj)
		testing.expect_value(t, cj.code, Exit_Code.Ok)
		testing.expect_value(t, len(cj.stderr), 0)
		testing.expect(t, strings.has_suffix(cj.stdout, "\n"))

		pa: arena.Arena
		testing.expect_value(t, arena.init(&pa, arena.Arena_Options{mode = .Growing_VM, reserve_size = 64 * mem.Kilobyte, commit_size = 16 * mem.Kilobyte}), nil)
		defer arena.destroy(&pa)
		parsed := json.parse_string(&pa, strings.trim_space(cj.stdout))
		testing.expect(t, !parsed.has_errors && parsed.doc != nil && parsed.doc.has_root, "status --json must be valid JSON")
		obj, obj_ok := json.value_object(&parsed.doc.root)
		testing.expect(t, obj_ok && obj != nil)
		dir_s, dir_ok := json.object_get_string(obj, "dir")
		src_s, src_ok := json.object_get_string(obj, "source")
		ov_b, ov_ok := json.object_get_bool(obj, "workspace_overlap")
		testing.expect(t, dir_ok && dir_s == "specs/skills")
		testing.expect(t, src_ok && src_s == "config")
		testing.expect(t, ov_ok && ov_b == true)
		testing.expect(t, strings.contains(cj.stdout, `"status":"missing"`))
	}

	// `sync` emits non-fatal overlap warning on stderr.
	{
		c := _run_capture({"skill", "sync"}, proj, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c.stderr, "specs/skills"))
		testing.expect(t, strings.contains(c.stderr, "specs/skills/**"))
	}

	// After adding `"specs/skills/**"` to `[workspace].ignore`, overlap warning disappears and status reports `synced` + `workspace_overlap: false`.
	_write_file(t, proj, {"mimir.toml"}, `[workspace]
include = ["specs/**"]
ignore = [".git/**", "specs/skills/**"]
respect_gitignore = true
threads = 0

[skill]
dir = "specs/skills"
packs = ["mimir", "odin-modern"]
`, alloc)
	{
		c_sync := _run_capture({"skill", "sync"}, proj, alloc)
		defer _capture_destroy(&c_sync)
		testing.expect_value(t, c_sync.code, Exit_Code.Ok)
		testing.expect_value(t, len(c_sync.stderr), 0)

		cj := _run_capture({"skill", "status", "--json"}, proj, alloc)
		defer _capture_destroy(&cj)
		testing.expect_value(t, cj.code, Exit_Code.Ok)

		pa: arena.Arena
		testing.expect_value(t, arena.init(&pa, arena.Arena_Options{mode = .Growing_VM, reserve_size = 64 * mem.Kilobyte, commit_size = 16 * mem.Kilobyte}), nil)
		defer arena.destroy(&pa)
		parsed := json.parse_string(&pa, strings.trim_space(cj.stdout))
		testing.expect(t, !parsed.has_errors && parsed.doc != nil && parsed.doc.has_root)
		obj, obj_ok := json.value_object(&parsed.doc.root)
		testing.expect(t, obj_ok && obj != nil)
		ov_b, ov_ok := json.object_get_bool(obj, "workspace_overlap")
		testing.expect(t, ov_ok && ov_b == false)
		testing.expect(t, strings.contains(cj.stdout, `{"name":"mimir","status":"synced","path":"specs/skills/mimir"}`))
		testing.expect(t, strings.contains(cj.stdout, `{"name":"odin-modern","status":"synced","path":"specs/skills/odin-modern"}`))
	}

	// Modify `SKILL.md` -> status reports `"outdated"`.
	_write_file(t, proj, {"specs", "skills", "mimir", "SKILL.md"}, "# modified\n", alloc)
	{
		cj := _run_capture({"skill", "status", "--json"}, proj, alloc)
		defer _capture_destroy(&cj)
		testing.expect_value(t, cj.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(cj.stdout, `{"name":"mimir","status":"outdated","path":"specs/skills/mimir"}`))
	}

	// User-authored `odin/` directory -> status reports `"kept_user"`.
	proj_kept, _ := os.join_path({tmp_root, "kept_proj"}, alloc)
	defer delete(proj_kept, alloc)
	_write_file(t, proj_kept, {".agents", "skills", "odin", "SKILL.md"}, "# user odin\n", alloc)
	{
		c_sync := _run_capture({"skill", "sync"}, proj_kept, alloc)
		defer _capture_destroy(&c_sync)
		testing.expect_value(t, c_sync.code, Exit_Code.Ok)

		cj := _run_capture({"skill", "status", "--json"}, proj_kept, alloc)
		defer _capture_destroy(&cj)
		testing.expect_value(t, cj.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(cj.stdout, `{"name":"mimir","status":"synced","path":".agents/skills/mimir"}`))
		testing.expect(t, strings.contains(cj.stdout, `{"name":"odin-modern","status":"kept_user","path":".agents/skills/odin"}`))
		testing.expect(t, strings.contains(cj.stdout, `"source":"default"`))
	}

	// Non-overlapping `include = ["src/**"]` -> no overlap warning and `workspace_overlap: false`.
	proj_no_ov, _ := os.join_path({tmp_root, "no_overlap"}, alloc)
	defer delete(proj_no_ov, alloc)
	_write_file(t, proj_no_ov, {"mimir.toml"}, `[workspace]
include = ["src/**"]
ignore = []
respect_gitignore = true
threads = 0

[skill]
dir = "specs/skills"
packs = ["mimir"]
`, alloc)
	{
		c := _run_capture({"skill", "sync"}, proj_no_ov, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect_value(t, len(c.stderr), 0)
	}
}

@(test)
test_skill_redteam_regressions :: proc(t: ^testing.T) {
	alloc := context.allocator

	tmp_root, tmp_err := os.make_directory_temp("", "mimir-cli-skill-rt-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	ext_dir, _ := os.join_path({tmp_root, "external"}, alloc)
	defer delete(ext_dir, alloc)
	ext_sentinel := "REDTEAM_SENTINEL_UNTOUCHED\n"
	_write_file(t, ext_dir, {"sentinel.txt"}, ext_sentinel, alloc)

	// 1. Trailing-slash symlink bypass (`--dir <abs_symlink>/`) MUST be rejected on sync & status.
	{
		p, _ := os.join_path({tmp_root, "trailing_slash_sym"}, alloc)
		defer delete(p, alloc)
		testing.expect_value(t, os.make_directory(p), nil)
		sym_dir, _ := os.join_path({p, "linked_skills"}, alloc)
		defer delete(sym_dir, alloc)
		testing.expect_value(t, os.symlink(ext_dir, sym_dir), nil)

		sym_with_slash, _ := strings.concatenate({sym_dir, "/"}, alloc)
		defer delete(sym_with_slash, alloc)

		cs := _run_capture({"skill", "sync", "--dir", sym_with_slash}, p, alloc)
		defer _capture_destroy(&cs)
		testing.expect_value(t, cs.code, Exit_Code.IO_Error)
		testing.expect(t, strings.contains(cs.stderr, "symlink"))

		cst := _run_capture({"skill", "status", "--dir", sym_with_slash}, p, alloc)
		defer _capture_destroy(&cst)
		testing.expect_value(t, cst.code, Exit_Code.IO_Error)
		testing.expect(t, strings.contains(cst.stderr, "symlink"))

		mimir_escaped, _ := os.join_path({ext_dir, "mimir"}, alloc)
		defer delete(mimir_escaped, alloc)
		testing.expect(t, !os.exists(mimir_escaped), "trailing-slash symlink must never be dereferenced into ext_dir")
	}

	// 2. Symlinked ancestor directory bypass on BOTH absolute `--dir /repo/.agents/skills`
	//    AND relative `..` `--dir ../../.agents/skills` (from nested subdir) AND outside `../other/.agents/skills`.
	{
		repo, _ := os.join_path({tmp_root, "ancestor_repo"}, alloc)
		defer delete(repo, alloc)
		nested, _ := os.join_path({repo, "src", "nested"}, alloc)
		defer delete(nested, alloc)
		testing.expect_value(t, os.make_directory_all(nested), nil)
		_write_file(t, repo, {"mimir.toml"}, `[workspace]
include = ["src/**"]
ignore = []
respect_gitignore = true
threads = 0
`, alloc)

		// Plant symlink at `<repo>/.agents` -> `ext_dir`
		agents_link, _ := os.join_path({repo, ".agents"}, alloc)
		defer delete(agents_link, alloc)
		testing.expect_value(t, os.symlink(ext_dir, agents_link), nil)

		abs_target, _ := os.join_path({repo, ".agents", "skills"}, alloc)
		defer delete(abs_target, alloc)

		// 2a. Absolute path inside repo with symlinked `.agents` ancestor.
		c_abs := _run_capture({"skill", "sync", "--dir", abs_target}, repo, alloc)
		defer _capture_destroy(&c_abs)
		testing.expect_value(t, c_abs.code, Exit_Code.IO_Error)
		testing.expect(t, strings.contains(c_abs.stderr, "symlink"))

		// 2b. Relative `../../.agents/skills` from `src/nested`.
		c_rel := _run_capture({"skill", "sync", "--dir", "../../.agents/skills"}, nested, alloc)
		defer _capture_destroy(&c_rel)
		testing.expect_value(t, c_rel.code, Exit_Code.IO_Error)
		testing.expect(t, strings.contains(c_rel.stderr, "symlink"))

		// 2c. Relative `../other/.agents/skills` stepping outside repo where `other/.agents` is a symlink.
		other_dir, _ := os.join_path({tmp_root, "other"}, alloc)
		defer delete(other_dir, alloc)
		testing.expect_value(t, os.make_directory(other_dir), nil)
		other_agents_link, _ := os.join_path({other_dir, ".agents"}, alloc)
		defer delete(other_agents_link, alloc)
		testing.expect_value(t, os.symlink(ext_dir, other_agents_link), nil)

		c_out := _run_capture({"skill", "sync", "--dir", "../other/.agents/skills"}, repo, alloc)
		defer _capture_destroy(&c_out)
		testing.expect_value(t, c_out.code, Exit_Code.IO_Error)
		testing.expect(t, strings.contains(c_out.stderr, "symlink"))

		skills_escaped, _ := os.join_path({ext_dir, "skills"}, alloc)
		defer delete(skills_escaped, alloc)
		testing.expect(t, !os.exists(skills_escaped), "ancestor symlink must never allow creating skills/ inside ext_dir")
	}

	// 3. Symlinked `odin-modern` pack directory MUST report `"outdated"` (NOT `"kept_user"`) in `mimir skill status --json`.
	{
		p, _ := os.join_path({tmp_root, "sym_odin_status"}, alloc)
		defer delete(p, alloc)
		skills_dir, _ := os.join_path({p, ".agents", "skills"}, alloc)
		defer delete(skills_dir, alloc)
		testing.expect_value(t, os.make_directory_all(skills_dir), nil)

		odin_link, _ := os.join_path({skills_dir, "odin-modern"}, alloc)
		defer delete(odin_link, alloc)
		testing.expect_value(t, os.symlink(ext_dir, odin_link), nil)

		cj := _run_capture({"skill", "status", "--json"}, p, alloc)
		defer _capture_destroy(&cj)
		testing.expect_value(t, cj.code, Exit_Code.Ok)
		testing.expectf(t, strings.contains(cj.stdout, `{"name":"odin-modern","status":"outdated","path":".agents/skills/odin-modern"}`), "expected outdated for symlinked odin-modern, got: %s", cj.stdout)
		testing.expect(t, !strings.contains(cj.stdout, `"kept_user"`), "symlinked odin-modern must not report kept_user")
	}

	// 4. Single-wildcard `[workspace].ignore = ["src/*"]` with `include = ["src/**"]` and `dir = "src/skills"`
	//    MUST still report `workspace_overlap: true` (matches `packages/workspace/walk.odin`).
	{
		p, _ := os.join_path({tmp_root, "wildcard_ignore"}, alloc)
		defer delete(p, alloc)
		_write_file(t, p, {"mimir.toml"}, `[workspace]
include = ["src/**"]
ignore = ["src/*"]
respect_gitignore = true
threads = 0

[skill]
dir = "src/skills"
packs = ["mimir"]
`, alloc)

		cj := _run_capture({"skill", "status", "--json"}, p, alloc)
		defer _capture_destroy(&cj)
		testing.expect_value(t, cj.code, Exit_Code.Ok)
		testing.expectf(t, strings.contains(cj.stdout, `"workspace_overlap":true`), "expected workspace_overlap:true with ignore=[\"src/*\"], got: %s", cj.stdout)

		cs := _run_capture({"skill", "sync"}, p, alloc)
		defer _capture_destroy(&cs)
		testing.expect_value(t, cs.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(cs.stderr, "src/skills/**"))
	}

	// 5. `packs = []` reports `workspace_overlap = false`, and `packs = ["odin-modern"]` + `--no-odin`
	//    prints `(skipped by --no-odin)`.
	{
		p_empty, _ := os.join_path({tmp_root, "empty_packs_ov"}, alloc)
		defer delete(p_empty, alloc)
		_write_file(t, p_empty, {"mimir.toml"}, `[workspace]
include = ["specs/**"]
ignore = []
respect_gitignore = true
threads = 0

[skill]
dir = "specs/skills"
packs = []
`, alloc)

		cj := _run_capture({"skill", "status", "--json"}, p_empty, alloc)
		defer _capture_destroy(&cj)
		testing.expect_value(t, cj.code, Exit_Code.Ok)
		testing.expectf(t, strings.contains(cj.stdout, `"workspace_overlap":false`), "packs = [] must report workspace_overlap:false, got: %s", cj.stdout)

		cs := _run_capture({"skill", "sync"}, p_empty, alloc)
		defer _capture_destroy(&cs)
		testing.expect_value(t, cs.code, Exit_Code.Ok)
		testing.expect_value(t, len(cs.stderr), 0)
		testing.expect_value(t, cs.stdout, "ok: synced 0 skill packs -> specs/skills (packs = [])\n")

		p_odin_only, _ := os.join_path({tmp_root, "odin_only_skip"}, alloc)
		defer delete(p_odin_only, alloc)
		_write_file(t, p_odin_only, {"mimir.toml"}, `[workspace]
include = ["specs/**"]
ignore = []
respect_gitignore = true
threads = 0

[skill]
dir = "specs/skills"
packs = ["odin-modern"]
`, alloc)

		c_skip := _run_capture({"skill", "sync", "--no-odin"}, p_odin_only, alloc)
		defer _capture_destroy(&c_skip)
		testing.expect_value(t, c_skip.code, Exit_Code.Ok)
		testing.expect_value(t, len(c_skip.stderr), 0)
		testing.expect_value(t, c_skip.stdout, "ok: synced 0 skill packs -> specs/skills (skipped by --no-odin)\n")
	}

	// 6. Verify non-regular/symlinked target file error path writes full path safely (UAF regression under ASan).
	{
		p, _ := os.join_path({tmp_root, "uaf_file_sym"}, alloc)
		defer delete(p, alloc)
		mimir_dir, _ := os.join_path({p, ".agents", "skills", "mimir"}, alloc)
		defer delete(mimir_dir, alloc)
		testing.expect_value(t, os.make_directory_all(mimir_dir), nil)
		ext_s, _ := os.join_path({ext_dir, "sentinel.txt"}, alloc)
		defer delete(ext_s, alloc)
		link_skill, _ := os.join_path({mimir_dir, "SKILL.md"}, alloc)
		defer delete(link_skill, alloc)
		testing.expect_value(t, os.symlink(ext_s, link_skill), nil)

		c := _run_capture({"skill", "sync"}, p, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.IO_Error)
		testing.expect(t, strings.contains(c.stderr, "not a regular file"))
		testing.expect(t, strings.contains(c.stderr, "SKILL.md"))
	}

	// Verify external sentinel remained byte-for-byte untouched.
	{
		ext_s, _ := os.join_path({ext_dir, "sentinel.txt"}, alloc)
		defer delete(ext_s, alloc)
		data, err := os.read_entire_file(ext_s, alloc)
		testing.expect_value(t, err, nil)
		defer delete(data, alloc)
		testing.expect_value(t, string(data), ext_sentinel)
	}
}
