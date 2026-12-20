#+vet explicit-allocators
package mimir_cli

import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"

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

	// help / -h / --help
	for flag in ([?]string{"help", "-h", "--help"}) {
		c := _run_capture({flag}, ".", alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c.stdout, "check"))
		testing.expect(t, strings.contains(c.stdout, "fmt"))
		testing.expect(t, strings.contains(c.stdout, "validate"))
		testing.expect(t, strings.contains(c.stdout, "init"))
		testing.expect(t, strings.contains(c.stdout, "schema"))
		testing.expect(t, strings.contains(c.stdout, "skill"))
		testing.expect(t, strings.contains(c.stdout, "version"))
		testing.expect_value(t, len(c.stderr), 0)
	}

	// Per-command help
	for cmd in ([?]string{"check", "fmt", "validate", "init", "schema", "skill", "version"}) {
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

	// 1. Fresh init copies template verbatim and creates .mimir/ with NO .gitignore.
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
		testing.expect_value(t, string(copied), string(tpl_bytes))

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

	// 3. Re-init with --force overwrites verbatim.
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
		testing.expect_value(t, string(copied), custom_tpl_content)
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

	// 1. Fresh `mimir skill` creates `.agents/skills/mimir/` from scratch even when `.agents/` does not exist.
	{
		c := _run_capture({"skill"}, proj, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect_value(t, len(c.stderr), 0)
		testing.expect_value(
			t,
			c.stdout,
			"ok: synced mimir skill -> .agents/skills/mimir (4 files: 4 written, 0 unchanged, 0 removed)\n",
		)

		skill_md_path, _ := os.join_path({proj, ".agents", "skills", "mimir", "SKILL.md"}, alloc)
		defer delete(skill_md_path, alloc)
		cfg_md_path, _ := os.join_path({proj, ".agents", "skills", "mimir", "references", "config.md"}, alloc)
		defer delete(cfg_md_path, alloc)
		chk_md_path, _ := os.join_path({proj, ".agents", "skills", "mimir", "references", "check.md"}, alloc)
		defer delete(chk_md_path, alloc)
		fmt_md_path, _ := os.join_path({proj, ".agents", "skills", "mimir", "references", "fmt.md"}, alloc)
		defer delete(fmt_md_path, alloc)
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

		mf_bytes, r5 := os.read_entire_file(manifest_path, alloc)
		testing.expect_value(t, r5, nil)
		defer delete(mf_bytes, alloc)
		testing.expect_value(t, string(mf_bytes), "SKILL.md\nreferences/config.md\nreferences/check.md\nreferences/fmt.md\n")
	}

	// 2. Second run (`mimir skill sync`) is idempotent: 0 written, 4 unchanged, 0 removed.
	{
		c := _run_capture({"skill", "sync"}, proj, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect_value(t, len(c.stderr), 0)
		testing.expect_value(
			t,
			c.stdout,
			"ok: synced mimir skill -> .agents/skills/mimir (4 files: 0 written, 4 unchanged, 0 removed)\n",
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
		"SKILL.md\nreferences/config.md\nreferences/check.md\nreferences/fmt.md\nreferences/old.md\n../other-skill/SKILL.md\nreferences/../custom-notes.md\n/etc/passwd\n",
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
			"ok: synced mimir skill -> .agents/skills/mimir (4 files: 0 written, 4 unchanged, 1 removed)\n",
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
		testing.expect_value(t, string(mf_bytes), "SKILL.md\nreferences/config.md\nreferences/check.md\nreferences/fmt.md\n")
	}

	// 4. Outdated/modified SKILL.md is updated back to embedded content (1 written, 3 unchanged, 0 removed).
	_write_file(t, proj, {".agents", "skills", "mimir", "SKILL.md"}, "# outdated old skill\n", alloc)
	{
		c := _run_capture({"skill", "sync"}, proj, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect_value(
			t,
			c.stdout,
			"ok: synced mimir skill -> .agents/skills/mimir (4 files: 1 written, 3 unchanged, 0 removed)\n",
		)

		skill_md_path, _ := os.join_path({proj, ".agents", "skills", "mimir", "SKILL.md"}, alloc)
		defer delete(skill_md_path, alloc)
		skill_bytes, r_err := os.read_entire_file(skill_md_path, alloc)
		testing.expect_value(t, r_err, nil)
		defer delete(skill_bytes, alloc)
		testing.expect_value(t, string(skill_bytes), EMBEDDED_SKILL_FILES[0].content)
	}

	// 5. Custom base directory via `--dir .claude/skills` writes cleanly to `.claude/skills/mimir/`.
	{
		c := _run_capture({"skill", "--dir", ".claude/skills"}, proj, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect_value(t, len(c.stderr), 0)
		testing.expect_value(
			t,
			c.stdout,
			"ok: synced mimir skill -> .claude/skills/mimir (4 files: 4 written, 0 unchanged, 0 removed)\n",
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
	}
	{
		c := _run_capture({"skill", "sync", "--dir=.claude/skills/"}, proj, alloc)
		defer _capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect_value(
			t,
			c.stdout,
			"ok: synced mimir skill -> .claude/skills/mimir (4 files: 0 written, 4 unchanged, 0 removed)\n",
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
