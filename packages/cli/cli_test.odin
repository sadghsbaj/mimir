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
		testing.expect(t, strings.contains(c.stdout, "validate"))
		testing.expect(t, strings.contains(c.stdout, "init"))
		testing.expect(t, strings.contains(c.stdout, "schema"))
		testing.expect(t, strings.contains(c.stdout, "version"))
		testing.expect_value(t, len(c.stderr), 0)
	}

	// Per-command help
	for cmd in ([?]string{"check", "validate", "init", "schema", "version"}) {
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
		testing.expect(t, strings.contains(c.stdout, "[[overrides]]"))
		testing.expect_value(t, len(c.stderr), 0)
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
