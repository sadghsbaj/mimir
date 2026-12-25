package mimir_cli

import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:source"
import sp "mimir:span"
import json "../json"

@(private = "file")
_Ref_Capture :: struct {
	code:      Exit_Code,
	stdout:    string,
	stderr:    string,
	out_sb:    strings.Builder,
	err_sb:    strings.Builder,
	allocator: mem.Allocator,
}

@(private = "file")
_ref_run_capture :: proc(args: []string, cwd: string, allocator: mem.Allocator) -> _Ref_Capture {
	c := _Ref_Capture{allocator = allocator}
	strings.builder_init(&c.out_sb, allocator)
	strings.builder_init(&c.err_sb, allocator)
	c.code = run(args, Run_IO{
		stdout = strings.to_writer(&c.out_sb),
		stderr = strings.to_writer(&c.err_sb),
		cwd    = cwd,
	}, allocator)
	c.stdout = strings.to_string(c.out_sb)
	c.stderr = strings.to_string(c.err_sb)
	return c
}

@(private = "file")
_ref_capture_destroy :: proc(c: ^_Ref_Capture) {
	strings.builder_destroy(&c.out_sb)
	strings.builder_destroy(&c.err_sb)
	c^ = {}
}

@(private = "file")
_ref_write_file :: proc(t: ^testing.T, root: string, parts: []string, content: string, alloc: mem.Allocator) {
	full := make([]string, len(parts) + 1, alloc)
	defer delete(full, alloc)
	full[0] = root
	for p, i in parts {
		full[i + 1] = p
	}
	path, j_err := os.join_path(full, alloc)
	testing.expect_value(t, j_err, nil)
	defer delete(path, alloc)
	parent := os.dir(path)
	if len(parent) > 0 && !os.is_directory(parent) {
		testing.expect_value(t, os.make_directory_all(parent), nil)
	}
	testing.expect_value(t, os.write_entire_file(path, content), nil)
}

@(private = "file")
_expect_valid_jsonl :: proc(t: ^testing.T, text: string) -> int {
	trimmed := strings.trim_space(text)
	if len(trimmed) == 0 {
		return 0
	}
	a: arena.Arena
	a_err := arena.init(&a, {mode = .Growing_VM, reserve_size = 512 * mem.Kilobyte})
	testing.expect_value(t, a_err, nil)
	defer arena.destroy(&a)

	count := 0
	rem := trimmed
	for len(rem) > 0 {
		nl := strings.index_byte(rem, '\n')
		line := rem[:nl] if nl >= 0 else rem
		rem = rem[nl + 1:] if nl >= 0 else ""
		if len(line) == 0 {
			continue
		}
		sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "jsonl", line, {})
		testing.expect_value(t, sf_err, nil)
		jres := json.parse(&a, &sf, nil, json.JSON_OPTIONS_STRICT)
		testing.expectf(t, !jres.has_errors && jres.doc != nil && jres.doc.has_root, "invalid RFC 8259 JSONL line: %s", line)
		count += 1
	}
	return count
}

@(test)
test_cli_refactor_help_and_usage_errors :: proc(t: ^testing.T) {
	alloc := context.allocator

	// Top-level help must list `refactor`.
	{
		c := _ref_run_capture({"help"}, ".", alloc)
		defer _ref_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c.stdout, "refactor"))
	}

	// `mimir help refactor`, `mimir refactor --help`, `mimir refactor move --help`
	{
		c1 := _ref_run_capture({"help", "refactor"}, ".", alloc)
		defer _ref_capture_destroy(&c1)
		testing.expect_value(t, c1.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c1.stdout, "mimir refactor"))

		c2 := _ref_run_capture({"refactor", "--help"}, ".", alloc)
		defer _ref_capture_destroy(&c2)
		testing.expect_value(t, c2.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c2.stdout, "move <src> <dst>"))

		c3 := _ref_run_capture({"refactor", "move", "--help"}, ".", alloc)
		defer _ref_capture_destroy(&c3)
		testing.expect_value(t, c3.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c3.stdout, "usage: mimir refactor move <src> <dst>"))
	}

	// Usage errors -> exit 2
	{
		c1 := _ref_run_capture({"refactor"}, ".", alloc)
		defer _ref_capture_destroy(&c1)
		testing.expect_value(t, c1.code, Exit_Code.Usage_Or_Config)

		c2 := _ref_run_capture({"refactor", "bogus"}, ".", alloc)
		defer _ref_capture_destroy(&c2)
		testing.expect_value(t, c2.code, Exit_Code.Usage_Or_Config)

		c3 := _ref_run_capture({"refactor", "move", "only_one.ts"}, ".", alloc)
		defer _ref_capture_destroy(&c3)
		testing.expect_value(t, c3.code, Exit_Code.Usage_Or_Config)

		c4 := _ref_run_capture({"refactor", "move", "a.ts", "b.ts", "extra.ts"}, ".", alloc)
		defer _ref_capture_destroy(&c4)
		testing.expect_value(t, c4.code, Exit_Code.Usage_Or_Config)

		c5 := _ref_run_capture({"refactor", "move", "--unknown", "a.ts", "b.ts"}, ".", alloc)
		defer _ref_capture_destroy(&c5)
		testing.expect_value(t, c5.code, Exit_Code.Usage_Or_Config)

		c6 := _ref_run_capture({"refactor", "move", "a\x00.ts", "b.ts"}, ".", alloc)
		defer _ref_capture_destroy(&c6)
		testing.expect_value(t, c6.code, Exit_Code.Usage_Or_Config)
	}
}

@(test)
test_cli_refactor_move_multi_host_roundtrip_and_check :: proc(t: ^testing.T) {
	alloc := context.allocator
	proj, tmp_err := os.make_directory_temp("", "mimir-cli-refactor-rt-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(proj)
		delete(proj, alloc)
	}

	_ref_write_file(
		t,
		proj,
		{"mimir.toml"},
		`[workspace]
include = ["src/**/*"]
ignore = ["node_modules/**", ".mimir/**"]
threads = 1
respect_gitignore = true

[check]
tsconfig = "tsconfig.json"
lib_dir = ""
svelte = true
astro = true
jsx = false
skip_lib_check = true
warnings_as_errors = false
`,
		alloc,
	)
	_ref_write_file(
		t,
		proj,
		{"tsconfig.json"},
		"{\n  \"compilerOptions\": {\n    \"strict\": true,\n    \"noLib\": true,\n    \"moduleResolution\": \"bundler\"\n  }\n}\n",
		alloc,
	)
	_ref_write_file(t, proj, {"src", "lib", "types.ts"}, "export interface TaskItem { id: number; name: string; }\n", alloc)
	_ref_write_file(
		t,
		proj,
		{"src", "lib", "tasks.ts"},
		"import type { TaskItem } from './types';\nexport function createTask(id: number): TaskItem {\n\treturn { id, name: 'demo' };\n}\n",
		alloc,
	)
	_ref_write_file(t, proj, {"src", "lib", "index.ts"}, "export * from './tasks';\n", alloc)
	_ref_write_file(
		t,
		proj,
		{"src", "main.ts"},
		"import { createTask } from './lib/tasks';\nimport { createTask as createFromJs } from './lib/tasks.js';\nexport const a = createTask(1);\nexport const b = createFromJs(2);\n",
		alloc,
	)
	_ref_write_file(
		t,
		proj,
		{"src", "App.svelte"},
		"<script module lang=\"ts\">\n\timport { createTask as modCreate } from './lib/tasks';\n\texport const m = modCreate(1);\n</script>\n<script lang=\"ts\">\n\timport { createTask } from './lib/tasks';\n\tconst t = createTask(2);\n</script>\n<p>{t.name}</p>\n",
		alloc,
	)
	_ref_write_file(
		t,
		proj,
		{"src", "pages", "Home.astro"},
		"---\nimport { createTask } from '../lib/tasks';\nconst t = createTask(3);\n---\n<h1>{t.name}</h1>\n",
		alloc,
	)

	// 0. Baseline `mimir check` is clean.
	{
		chk := _ref_run_capture({"check"}, proj, alloc)
		defer _ref_capture_destroy(&chk)
		testing.expectf(t, chk.code == .Ok, "baseline check failed: stdout=%s stderr=%s", chk.stdout, chk.stderr)
	}

	// 1. `--dry-run` prints exact unified diff and writes 0 bytes to disk.
	{
		c := _ref_run_capture({"refactor", "move", "src/lib/tasks.ts", "src/domain/tasks/core.ts", "--dry-run"}, proj, alloc)
		defer _ref_capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "dry-run failed: stderr=%s", c.stderr)
		testing.expect(t, strings.contains(c.stdout, "dry-run move: src/lib/tasks.ts -> src/domain/tasks/core.ts"))
		testing.expect(t, strings.contains(c.stdout, "--- a/src/lib/tasks.ts"))
		testing.expect(t, strings.contains(c.stdout, "+++ b/src/domain/tasks/core.ts"))
		testing.expect(t, strings.contains(c.stdout, "--- a/src/main.ts"))
		testing.expect(t, strings.contains(c.stdout, "+import { createTask } from './domain/tasks/core';"))
		testing.expect(t, strings.contains(c.stdout, "+import { createTask as createFromJs } from './domain/tasks/core.js';"))

		src_p, _ := os.join_path({proj, "src", "lib", "tasks.ts"}, alloc)
		defer delete(src_p, alloc)
		dst_p, _ := os.join_path({proj, "src", "domain", "tasks", "core.ts"}, alloc)
		defer delete(dst_p, alloc)
		testing.expect(t, os.exists(src_p), "dry-run must not remove src")
		testing.expect(t, !os.exists(dst_p), "dry-run must not create dst")
	}

	// 2. Real move A -> B succeeds and `mimir check` has 0 errors!
	{
		c := _ref_run_capture({"refactor", "move", "src/lib/tasks.ts", "src/domain/tasks/core.ts"}, proj, alloc)
		defer _ref_capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "move A->B failed: stderr=%s", c.stderr)
		testing.expect(t, strings.contains(c.stdout, "move: src/lib/tasks.ts -> src/domain/tasks/core.ts"))
		testing.expect(t, strings.contains(c.stdout, "(verified)"))

		chk := _ref_run_capture({"check"}, proj, alloc)
		defer _ref_capture_destroy(&chk)
		testing.expectf(t, chk.code == .Ok, "check after move A->B failed: stdout=%s stderr=%s", chk.stdout, chk.stderr)
	}

	// 3. Round-trip invariant: move B -> A succeeds and `mimir check` still has 0 errors!
	{
		c := _ref_run_capture({"refactor", "move", "src/domain/tasks/core.ts", "src/lib/tasks.ts"}, proj, alloc)
		defer _ref_capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "move B->A failed: stderr=%s", c.stderr)
		testing.expect(t, strings.contains(c.stdout, "move: src/domain/tasks/core.ts -> src/lib/tasks.ts"))

		chk := _ref_run_capture({"check"}, proj, alloc)
		defer _ref_capture_destroy(&chk)
		testing.expectf(t, chk.code == .Ok, "check after round-trip B->A failed: stdout=%s stderr=%s", chk.stdout, chk.stderr)

		// Verify `src/lib/tasks.ts` restored its `./types` import cleanly!
		p, _ := os.join_path({proj, "src", "lib", "tasks.ts"}, alloc)
		defer delete(p, alloc)
		data, r_err := os.read_entire_file(p, alloc)
		testing.expect_value(t, r_err, nil)
		defer delete(data, alloc)
		testing.expect(t, strings.contains(string(data), "from './types';"))
	}
}

@(test)
test_cli_refactor_move_css_and_tsconfig_paths :: proc(t: ^testing.T) {
	alloc := context.allocator
	proj, tmp_err := os.make_directory_temp("", "mimir-cli-refactor-css-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(proj)
		delete(proj, alloc)
	}

	_ref_write_file(
		t,
		proj,
		{"mimir.toml"},
		`[workspace]
include = ["src/**/*"]
ignore = ["node_modules/**", ".mimir/**"]
threads = 1
respect_gitignore = true
`,
		alloc,
	)
	_ref_write_file(
		t,
		proj,
		{"tsconfig.json"},
		"{\n  \"compilerOptions\": {\n    \"baseUrl\": \".\",\n    \"paths\": {\n      \"@lib/*\": [\"src/lib/*\"],\n      \"@domain/*\": [\"src/domain/*\"]\n    }\n  }\n}\n",
		alloc,
	)
	_ref_write_file(t, proj, {"src", "styles", "tokens.css"}, ":root { --brand: #00f; }\n", alloc)
	_ref_write_file(t, proj, {"src", "styles", "app.css"}, "@import \"./tokens.css\";\nbody { color: var(--brand); }\n", alloc)
	_ref_write_file(
		t,
		proj,
		{"src", "App.svelte"},
		"<div class=\"a\">ok</div>\n<style>\n@import './styles/tokens.css';\n.a { color: var(--brand); }\n</style>\n",
		alloc,
	)
	_ref_write_file(t, proj, {"src", "lib", "tasks.ts"}, "export const X = 1;\n", alloc)
	_ref_write_file(t, proj, {"src", "entry.ts"}, "import { X } from '@lib/tasks';\nexport const y = X;\n", alloc)

	// 1. Move CSS across `.css` and `.svelte` `<style>`.
	{
		c := _ref_run_capture({"refactor", "move", "src/styles/tokens.css", "src/theme/tokens.css"}, proj, alloc)
		defer _ref_capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "css move failed: stderr=%s", c.stderr)

		app_p, _ := os.join_path({proj, "src", "styles", "app.css"}, alloc)
		defer delete(app_p, alloc)
		app_b, _ := os.read_entire_file(app_p, alloc)
		defer delete(app_b, alloc)
		testing.expect(t, strings.contains(string(app_b), "@import \"../theme/tokens.css\";"))

		sv_p, _ := os.join_path({proj, "src", "App.svelte"}, alloc)
		defer delete(sv_p, alloc)
		sv_b, _ := os.read_entire_file(sv_p, alloc)
		defer delete(sv_b, alloc)
		testing.expect(t, strings.contains(string(sv_b), "@import './theme/tokens.css';"))
	}

	// 2. Move TS under `tsconfig.paths`: `@lib/tasks` -> `@domain/tasks`.
	{
		c := _ref_run_capture({"refactor", "move", "src/lib/tasks.ts", "src/domain/tasks.ts"}, proj, alloc)
		defer _ref_capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "paths move failed: stderr=%s", c.stderr)

		ent_p, _ := os.join_path({proj, "src", "entry.ts"}, alloc)
		defer delete(ent_p, alloc)
		ent_b, _ := os.read_entire_file(ent_p, alloc)
		defer delete(ent_b, alloc)
		testing.expect(t, strings.contains(string(ent_b), "from '@domain/tasks';"))
	}
}

@(test)
test_cli_refactor_move_subdir_cwd_warnings_and_jsonl :: proc(t: ^testing.T) {
	alloc := context.allocator
	outer, tmp_err := os.make_directory_temp("", "mimir-cli-refactor-json-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(outer)
		delete(outer, alloc)
	}

	proj, _ := os.join_path({outer, "proj"}, alloc)
	defer delete(proj, alloc)
	_ref_write_file(t, outer, {"outside.ts"}, "export const OUT = 1;\n", alloc)

	_ref_write_file(
		t,
		proj,
		{"mimir.toml"},
		`[workspace]
include = ["src/**/*"]
ignore = ["node_modules/**", ".mimir/**"]
threads = 1
respect_gitignore = true

[map]
entry_points = ["src/lib/tasks.ts"]
`,
		alloc,
	)
	_ref_write_file(t, proj, {"src", "lib", "tasks.ts"}, "export const N = 42;\n", alloc)
	_ref_write_file(
		t,
		proj,
		{"src", "app.ts"},
		"import { N } from './lib/tasks';\nexport const val = N;\nexport async function dyn(p: string) { return await import(p); }\nexport const globs = import.meta.glob('./lib/*.ts');\n",
		alloc,
	)
	_ref_write_file(t, proj, {"src", "taken.ts"}, "export const TAKEN = true;\n", alloc)

	src_cwd, _ := os.join_path({proj, "src"}, alloc)
	defer delete(src_cwd, alloc)

	// 1. Refusals from CLI: existing dst -> exit 1; cross-dialect -> exit 1; path/symlink escape -> exit 2.
	{
		c_ex := _ref_run_capture({"refactor", "move", "lib/tasks.ts", "taken.ts"}, src_cwd, alloc)
		defer _ref_capture_destroy(&c_ex)
		testing.expect_value(t, c_ex.code, Exit_Code.Diag_Error)
		testing.expect(t, strings.contains(c_ex.stderr, "already exists"))

		c_dia := _ref_run_capture({"refactor", "move", "lib/tasks.ts", "lib/tasks.css"}, src_cwd, alloc)
		defer _ref_capture_destroy(&c_dia)
		testing.expect_value(t, c_dia.code, Exit_Code.Diag_Error)

		c_esc := _ref_run_capture({"refactor", "move", "lib/tasks.ts", "../../outside2.ts"}, src_cwd, alloc)
		defer _ref_capture_destroy(&c_esc)
		testing.expect_value(t, c_esc.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, strings.contains(c_esc.stderr, "escapes project root"))

		link_dir, _ := os.join_path({proj, "src", "sym_out"}, alloc)
		defer delete(link_dir, alloc)
		if sl_err := os.symlink(outer, link_dir); sl_err == nil {
			c_sym := _ref_run_capture({"refactor", "move", "lib/tasks.ts", "sym_out/bad.ts"}, src_cwd, alloc)
			defer _ref_capture_destroy(&c_sym)
			testing.expect_value(t, c_sym.code, Exit_Code.Usage_Or_Config)
		}
	}

	// 2. Subdir `cwd` invocation with `--json`: strict RFC 8259 JSONL with move, edit, warnings, summary!
	{
		c := _ref_run_capture({"refactor", "move", "lib/tasks.ts", "domain/core.ts", "--json"}, src_cwd, alloc)
		defer _ref_capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "subdir move --json failed: stderr=%s", c.stderr)
		testing.expect_value(t, len(c.stderr), 0)

		line_cnt := _expect_valid_jsonl(t, c.stdout)
		testing.expect(t, line_cnt >= 5, "JSONL must emit move, edit, warnings, and summary lines")
		testing.expect(t, strings.contains(c.stdout, `"type":"move","from":"src/lib/tasks.ts","to":"src/domain/core.ts","dry_run":false`))
		testing.expect(t, strings.contains(c.stdout, `"type":"edit","path":"src/app.ts","line":1,"old":"./lib/tasks","new":"./domain/core"`))
		testing.expect(t, strings.contains(c.stdout, `"type":"warning","code":"dynamic_import"`))
		testing.expect(t, strings.contains(c.stdout, `"type":"warning","code":"import_meta_glob"`))
		testing.expect(t, strings.contains(c.stdout, `"type":"warning","code":"mimir_config_ref"`))
		testing.expect(t, strings.contains(c.stdout, `"type":"refactor_summary","command":"move"`))
	}
}

@(test)
test_cli_refactor_move_no_verify_dash_files_syntax_refusal_rollback_and_json_escape :: proc(t: ^testing.T) {
	alloc := context.allocator
	proj, tmp_err := os.make_directory_temp("", "mimir-cli-refactor-edge-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		locked_dir, _ := os.join_path({proj, "src", "locked"}, alloc)
		if os.exists(locked_dir) {
			_ = os.change_mode(locked_dir, os.Permissions_Default_Directory)
		}
		delete(locked_dir, alloc)
		_ = os.remove_all(proj)
		delete(proj, alloc)
	}

	_ref_write_file(
		t,
		proj,
		{"mimir.toml"},
		`[workspace]
include = ["src/**/*"]
ignore = ["node_modules/**", ".mimir/**"]
threads = 1
respect_gitignore = true
`,
		alloc,
	)

	// 1. `--` separator with dash-prefixed filenames (`src/-dash.ts` -> `src/-moved.ts`).
	_ref_write_file(t, proj, {"src", "-dash.ts"}, "export const D = 1;\n", alloc)
	_ref_write_file(t, proj, {"src", "use_dash.ts"}, "import { D } from './-dash';\nexport const u = D;\n", alloc)
	{
		src_cwd, _ := os.join_path({proj, "src"}, alloc)
		defer delete(src_cwd, alloc)
		c := _ref_run_capture({"refactor", "move", "--", "-dash.ts", "-moved.ts"}, src_cwd, alloc)
		defer _ref_capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "dash filename move failed: stderr=%s", c.stderr)

		u_p, _ := os.join_path({proj, "src", "use_dash.ts"}, alloc)
		defer delete(u_p, alloc)
		u_b, _ := os.read_entire_file(u_p, alloc)
		defer delete(u_b, alloc)
		testing.expect(t, strings.contains(string(u_b), "from './-moved';"))
	}

	// 2. B7: Pre-existing syntax error in importer refuses move (exit 1, 0 bytes written) UNLESS `--no-verify` is passed!
	_ref_write_file(t, proj, {"src", "mod.ts"}, "export const M = 1;\n", alloc)
	_ref_write_file(t, proj, {"src", "broken.ts"}, "import { M } from './mod';\nexport const x = (;\n", alloc)
	{
		c_refuse := _ref_run_capture({"refactor", "move", "src/mod.ts", "src/mod2.ts"}, proj, alloc)
		defer _ref_capture_destroy(&c_refuse)
		testing.expect_value(t, c_refuse.code, Exit_Code.Diag_Error)
		testing.expect(t, strings.contains(c_refuse.stderr, "already contains syntax error"))

		mod_p, _ := os.join_path({proj, "src", "mod.ts"}, alloc)
		defer delete(mod_p, alloc)
		mod2_p, _ := os.join_path({proj, "src", "mod2.ts"}, alloc)
		defer delete(mod2_p, alloc)
		testing.expect(t, os.exists(mod_p), "refused move must leave src intact")
		testing.expect(t, !os.exists(mod2_p), "refused move must not create dst")

		// With `--no-verify`: succeeds and marks `(unverified)`!
		c_nv := _ref_run_capture({"refactor", "move", "src/mod.ts", "src/mod2.ts", "--no-verify"}, proj, alloc)
		defer _ref_capture_destroy(&c_nv)
		testing.expectf(t, c_nv.code == .Ok, "--no-verify move failed: stderr=%s", c_nv.stderr)
		testing.expect(t, strings.contains(c_nv.stdout, "(unverified)"))
	}

	// 3. JSONL strict RFC 8259 escaping when destination filename contains quotes (`"` and `'`) — tests both M8 JS escaping and JSONL `\"` + `\\` escaping!
	_ref_write_file(t, proj, {"src", "plain.ts"}, "export const P = 1;\n", alloc)
	_ref_write_file(t, proj, {"src", "use_plain.ts"}, "import { P } from './plain';\nexport const p = P;\n", alloc)
	{
		c := _ref_run_capture({"refactor", "move", "src/plain.ts", `src/q'd"name.ts`, "--json"}, proj, alloc)
		defer _ref_capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "quoted dst move failed: stderr=%s", c.stderr)
		lines := _expect_valid_jsonl(t, c.stdout)
		testing.expect(t, lines >= 3, "JSONL must parse strictly with quotes and backslashes escaped")
		testing.expect(t, strings.contains(c.stdout, `\"`))
		testing.expect(t, strings.contains(c.stdout, `\\'`))
	}

	// 4. Mid-commit rollback via CLI returns exit 3 (`.IO_Error`) and restores earlier importers!
	_ref_write_file(t, proj, {"src", "rb_src.ts"}, "export const R = 1;\n", alloc)
	orig_a := "import { R } from './rb_src';\nexport const ra = R;\n"
	_ref_write_file(t, proj, {"src", "a_rb.ts"}, orig_a, alloc)
	_ref_write_file(t, proj, {"src", "locked", "z_rb.ts"}, "import { R } from '../rb_src';\nexport const rz = R;\n", alloc)
	locked_dir, _ := os.join_path({proj, "src", "locked"}, alloc)
	defer delete(locked_dir, alloc)
	_ = os.change_mode(locked_dir, {.Read_User, .Execute_User, .Read_Group, .Execute_Group, .Read_Other, .Execute_Other})
	defer _ = os.change_mode(locked_dir, os.Permissions_Default_Directory)

	probe_ok := false
	if probe, p_err := os.create_temp_file(locked_dir, ".probe-*"); p_err == nil {
		p_name := os.name(probe)
		_ = os.close(probe)
		_ = os.remove(p_name)
		probe_ok = true
	}
	if !probe_ok {
		c_rb := _ref_run_capture({"refactor", "move", "src/rb_src.ts", "src/newdir/rb_dst.ts"}, proj, alloc)
		defer _ref_capture_destroy(&c_rb)
		testing.expect_value(t, c_rb.code, Exit_Code.IO_Error)
		testing.expect(t, strings.contains(c_rb.stderr, "rolled back"))

		a_p, _ := os.join_path({proj, "src", "a_rb.ts"}, alloc)
		defer delete(a_p, alloc)
		a_b, _ := os.read_entire_file(a_p, alloc)
		defer delete(a_b, alloc)
		testing.expect_value(t, string(a_b), orig_a)
	}

	// 5. BUG-4A-10: `refactor move --json` emits strict RFC 8259 JSONL error objects on ALL error paths!
	{
		c1 := _ref_run_capture({"refactor", "move", "src/does_not_exist.ts", "src/dst.ts", "--json"}, proj, alloc)
		defer _ref_capture_destroy(&c1)
		testing.expect_value(t, c1.code, Exit_Code.Diag_Error)
		testing.expect_value(t, c1.stdout, "")
		testing.expect_value(t, _expect_valid_jsonl(t, c1.stderr), 1)
		testing.expect(t, strings.contains(c1.stderr, `"type":"error"`))
		testing.expect(t, strings.contains(c1.stderr, `"code":"source_not_found"`))

		c2 := _ref_run_capture({"refactor", "move", "--bogus-flag", "a.ts", "b.ts", "--json"}, proj, alloc)
		defer _ref_capture_destroy(&c2)
		testing.expect_value(t, c2.code, Exit_Code.Usage_Or_Config)
		testing.expect_value(t, c2.stdout, "")
		testing.expect_value(t, _expect_valid_jsonl(t, c2.stderr), 1)
		testing.expect(t, strings.contains(c2.stderr, `"code":"usage_error"`))
	}
}

