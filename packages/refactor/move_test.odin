package mimir_refactor

import "core:os"
import "core:strings"
import "core:testing"
import config "../config"

@(private = "file")
_write_test_file :: proc(t: ^testing.T, root: string, parts: []string, content: string) {
	alloc := context.allocator
	full_parts := make([]string, len(parts) + 1, alloc)
	defer delete(full_parts, alloc)
	full_parts[0] = root
	for p, i in parts {
		full_parts[i + 1] = p
	}
	path, j_err := os.join_path(full_parts, alloc)
	testing.expect_value(t, j_err, nil)
	defer delete(path, alloc)

	parent := os.dir(path)
	if len(parent) > 0 && !os.is_directory(parent) {
		mk_err := os.make_directory_all(parent)
		testing.expect_value(t, mk_err, nil)
	}
	w_err := os.write_entire_file(path, content)
	testing.expect_value(t, w_err, nil)
}

@(private = "file")
_read_test_file :: proc(t: ^testing.T, root: string, parts: []string) -> string {
	alloc := context.allocator
	full_parts := make([]string, len(parts) + 1, alloc)
	defer delete(full_parts, alloc)
	full_parts[0] = root
	for p, i in parts {
		full_parts[i + 1] = p
	}
	path, j_err := os.join_path(full_parts, alloc)
	testing.expect_value(t, j_err, nil)
	defer delete(path, alloc)

	data, r_err := os.read_entire_file(path, alloc)
	testing.expect_value(t, r_err, nil)
	return string(data)
}

@(private = "file")
_path_exists_test :: proc(root: string, parts: []string) -> bool {
	alloc := context.allocator
	full_parts := make([]string, len(parts) + 1, alloc)
	defer delete(full_parts, alloc)
	full_parts[0] = root
	for p, i in parts {
		full_parts[i + 1] = p
	}
	path, j_err := os.join_path(full_parts, alloc)
	if j_err != nil {
		return false
	}
	defer delete(path, alloc)
	return os.exists(path)
}

@(private = "file")
_make_workspace_cfg :: proc(t: ^testing.T, root: string, toml_content: string) -> config.Config {
	_write_test_file(t, root, {"mimir.toml"}, toml_content)
	cfg, st := config.load_config_discover(root, "", context.allocator)
	testing.expect_value(t, st, config.Load_Status.Ok)
	return cfg
}

@(private = "file")
_BASIC_MIMIR_TOML :: `[workspace]
include = ["src/**/*"]
ignore = ["node_modules/**", ".mimir/**"]
threads = 1
respect_gitignore = true
`

@(test)
test_edit_apply_validation_and_syntax_verify :: proc(t: ^testing.T) {
	alloc := context.allocator

	// 1. Unsorted non-overlapping edits applied accurately in memory.
	src := "import a from './old1';\nimport b from './old2';\n"
	s1 := u32(strings.index(src, "./old1"))
	s2 := u32(strings.index(src, "./old2"))
	edits := [2]Text_Edit{
		{byte_start = s2, byte_end = s2 + 6, new_text = "../new2", old_text = "./old2", line = 2},
		{byte_start = s1, byte_end = s1 + 6, new_text = "../dir/new1", old_text = "./old1", line = 1},
	}
	out, err := apply_text_edits(src, edits[:], alloc)
	testing.expect_value(t, err, Refactor_Error.None)
	defer delete(out, alloc)
	testing.expect_value(t, out, "import a from '../dir/new1';\nimport b from '../new2';\n")

	// 2. Overlapping spans are rejected.
	ov := [2]Text_Edit{
		{byte_start = 5, byte_end = 12, new_text = "x"},
		{byte_start = 10, byte_end = 15, new_text = "y"},
	}
	_, ov_err := apply_text_edits(src, ov[:], alloc)
	testing.expect_value(t, ov_err, Refactor_Error.Edit_Overlap)

	// 3. Duplicate identical spans are rejected.
	dup := [2]Text_Edit{
		{byte_start = 5, byte_end = 8, new_text = "a"},
		{byte_start = 5, byte_end = 8, new_text = "b"},
	}
	_, dup_err := apply_text_edits(src, dup[:], alloc)
	testing.expect_value(t, dup_err, Refactor_Error.Edit_Overlap)

	// 4. Out-of-bounds spans are rejected.
	oob := [1]Text_Edit{{byte_start = 0, byte_end = u32(len(src) + 5), new_text = "x"}}
	_, oob_err := apply_text_edits(src, oob[:], alloc)
	testing.expect_value(t, oob_err, Refactor_Error.Edit_Out_Of_Bounds)

	// 5. Syntax verification catches newly introduced syntax errors across dialects.
	ok_ts, d_ts := verify_buffer_syntax("src/a.ts", "export const x: number = 1;\n", "export const x: number = 2;\n", .TS, alloc)
	defer if len(d_ts) > 0 { delete(d_ts, alloc) }
	testing.expect(t, ok_ts, "valid TS edit must pass verification")

	bad_ts, d_bad := verify_buffer_syntax("src/a.ts", "import a from './x';\n", "import a from './x;\n", .TS, alloc)
	defer if len(d_bad) > 0 { delete(d_bad, alloc) }
	testing.expect(t, !bad_ts, "unterminated string literal must fail TS syntax verification")
	testing.expect(t, strings.contains(d_bad, "pre-write verification failed"))

	bad_css, d_css := verify_buffer_syntax("src/a.css", "@import './t.css';\n", "@import './t.css;\n", .CSS, alloc)
	defer if len(d_css) > 0 { delete(d_css, alloc) }
	testing.expect(t, !bad_css, "broken CSS @import must fail CSS syntax verification")

	// 6. Unified diff & moved diff output.
	sb: strings.Builder
	strings.builder_init(&sb, alloc)
	defer strings.builder_destroy(&sb)
	d_err := write_refactor_moved_diff(strings.to_writer(&sb), "src/a.ts", "src/b.ts", src, out, alloc)
	testing.expect_value(t, d_err, nil)
	diff_str := strings.to_string(sb)
	testing.expect(t, strings.contains(diff_str, "--- a/src/a.ts\n"))
	testing.expect(t, strings.contains(diff_str, "+++ b/src/b.ts\n"))
	testing.expect(t, strings.contains(diff_str, "-import a from './old1';"))
	testing.expect(t, strings.contains(diff_str, "+import a from '../dir/new1';"))
}

@(test)
test_move_multi_host_outgoing_and_incoming_styles :: proc(t: ^testing.T) {
	alloc := context.allocator
	proj, tmp_err := os.make_directory_temp("", "mimir-refactor-multi-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(proj)
		delete(proj, alloc)
	}

	cfg := _make_workspace_cfg(t, proj, _BASIC_MIMIR_TOML)
	defer config.config_destroy(&cfg)

	_write_test_file(t, proj, {"src", "lib", "types.ts"}, "export interface Task { id: number; title: string; }\n")
	_write_test_file(
		t,
		proj,
		{"src", "lib", "tasks.ts"},
		"import type { Task } from './types';\nimport { something } from 'external-pkg';\nexport function makeTask(id: number): Task {\n\tvoid something;\n\treturn { id, title: 'ok' };\n}\n",
	)
	_write_test_file(
		t,
		proj,
		{"src", "lib", "index.ts"},
		"export * from \"./tasks\";\n",
	)
	_write_test_file(
		t,
		proj,
		{"src", "app_extless.ts"},
		"import { makeTask } from './lib/tasks';\nexport const t1 = makeTask(1);\n",
	)
	_write_test_file(
		t,
		proj,
		{"src", "app_nodenext.ts"},
		"import { makeTask } from \"./lib/tasks.js\";\nexport const t2 = makeTask(2);\n",
	)
	_write_test_file(
		t,
		proj,
		{"src", "app_explicit_and_dyn.ts"},
		"import { makeTask } from './lib/tasks.ts';\nexport type Maker = typeof import('./lib/tasks').makeTask;\nexport async function load() {\n\treturn await import(\"./lib/tasks\");\n}\nexport const t3 = makeTask(3);\n",
	)
	_write_test_file(
		t,
		proj,
		{"src", "App.svelte"},
		"<script module lang=\"ts\">\n\timport { makeTask as makeMod } from './lib/tasks';\n\texport const modTask = makeMod(10);\n</script>\n<script lang=\"ts\">\n\timport { makeTask } from \"./lib/tasks\";\n\tconst item = makeTask(20);\n</script>\n<p>{item.title}</p>\n",
	)
	_write_test_file(
		t,
		proj,
		{"src", "pages", "Home.astro"},
		"---\nimport { makeTask } from '../lib/tasks';\nconst task = makeTask(30);\n---\n<h1>{task.title}</h1>\n",
	)

	res, err := refactor_move(Move_Options{
		project_root = proj,
		cwd          = proj,
		src          = "src/lib/tasks.ts",
		dst          = "src/domain/tasks/core.ts",
		cfg          = &cfg,
		threads      = 1,
	}, alloc)
	defer move_result_destroy(&res)

	testing.expect_value(t, err, Refactor_Error.None)
	testing.expect(t, res.verified, "move must be pre-write syntax verified")
	testing.expect(t, !_path_exists_test(proj, {"src", "lib", "tasks.ts"}), "old src must be removed")
	testing.expect(t, _path_exists_test(proj, {"src", "domain", "tasks", "core.ts"}), "new dst must exist")

	// Verify moved file outgoing relative import rewritten & external package untouched.
	moved := _read_test_file(t, proj, {"src", "domain", "tasks", "core.ts"})
	defer delete(moved, alloc)
	testing.expect(t, strings.contains(moved, "import type { Task } from '../../lib/types';"))
	testing.expect(t, strings.contains(moved, "import { something } from 'external-pkg';"))

	// Barrel index.ts
	barrel := _read_test_file(t, proj, {"src", "lib", "index.ts"})
	defer delete(barrel, alloc)
	testing.expect_value(t, barrel, "export * from \"../domain/tasks/core\";\n")

	// Extensionless single-quoted TS importer
	extless := _read_test_file(t, proj, {"src", "app_extless.ts"})
	defer delete(extless, alloc)
	testing.expect(t, strings.contains(extless, "from './domain/tasks/core';"))

	// NodeNext `.js` double-quoted TS importer
	nn := _read_test_file(t, proj, {"src", "app_nodenext.ts"})
	defer delete(nn, alloc)
	testing.expect(t, strings.contains(nn, "from \"./domain/tasks/core.js\";"))

	// Explicit `.ts`, TS `import(...)` type, and static dynamic `import("...")`
	exp := _read_test_file(t, proj, {"src", "app_explicit_and_dyn.ts"})
	defer delete(exp, alloc)
	testing.expect(t, strings.contains(exp, "from './domain/tasks/core.ts';"))
	testing.expect(t, strings.contains(exp, "import('./domain/tasks/core').makeTask"))
	testing.expect(t, strings.contains(exp, "import(\"./domain/tasks/core\")"))

	// Svelte `<script module>` + `<script>`
	sv := _read_test_file(t, proj, {"src", "App.svelte"})
	defer delete(sv, alloc)
	testing.expect(t, strings.contains(sv, "from './domain/tasks/core';"))
	testing.expect(t, strings.contains(sv, "from \"./domain/tasks/core\";"))

	// Astro frontmatter
	as := _read_test_file(t, proj, {"src", "pages", "Home.astro"})
	defer delete(as, alloc)
	testing.expect(t, strings.contains(as, "from '../domain/tasks/core';"))
}

@(test)
test_move_barrel_dir_import_preservation :: proc(t: ^testing.T) {
	alloc := context.allocator
	proj, tmp_err := os.make_directory_temp("", "mimir-refactor-barrel-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(proj)
		delete(proj, alloc)
	}

	cfg := _make_workspace_cfg(t, proj, _BASIC_MIMIR_TOML)
	defer config.config_destroy(&cfg)

	_write_test_file(t, proj, {"src", "foo", "index.ts"}, "export const FOO = 1;\n")
	_write_test_file(t, proj, {"src", "main.ts"}, "import { FOO } from './foo';\nexport const x = FOO;\n")

	// Move `src/foo/index.ts` -> `src/new/dir/index.ts`: directory barrel import stays `./new/dir`.
	{
		res, err := refactor_move(Move_Options{
			project_root = proj,
			cwd          = proj,
			src          = "src/foo/index.ts",
			dst          = "src/new/dir/index.ts",
			cfg          = &cfg,
			threads      = 1,
		}, alloc)
		defer move_result_destroy(&res)
		testing.expect_value(t, err, Refactor_Error.None)

		main_txt := _read_test_file(t, proj, {"src", "main.ts"})
		defer delete(main_txt, alloc)
		testing.expect_value(t, main_txt, "import { FOO } from './new/dir';\nexport const x = FOO;\n")
	}

	// Move `src/new/dir/index.ts` -> `src/new/flat.ts`: barrel dir import rewrites cleanly to `./new/flat`.
	{
		res, err := refactor_move(Move_Options{
			project_root = proj,
			cwd          = proj,
			src          = "src/new/dir/index.ts",
			dst          = "src/new/flat.ts",
			cfg          = &cfg,
			threads      = 1,
		}, alloc)
		defer move_result_destroy(&res)
		testing.expect_value(t, err, Refactor_Error.None)

		main_txt := _read_test_file(t, proj, {"src", "main.ts"})
		defer delete(main_txt, alloc)
		testing.expect_value(t, main_txt, "import { FOO } from './new/flat';\nexport const x = FOO;\n")
	}
}

@(test)
test_move_css_across_css_svelte_and_astro :: proc(t: ^testing.T) {
	alloc := context.allocator
	proj, tmp_err := os.make_directory_temp("", "mimir-refactor-css-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(proj)
		delete(proj, alloc)
	}

	cfg := _make_workspace_cfg(t, proj, _BASIC_MIMIR_TOML)
	defer config.config_destroy(&cfg)

	_write_test_file(t, proj, {"src", "styles", "base.css"}, ":root { --gap: 8px; }\n")
	_write_test_file(t, proj, {"src", "styles", "tokens.css"}, "@import './base.css';\n:root { --accent: blue; }\n")
	_write_test_file(
		t,
		proj,
		{"src", "styles", "app.css"},
		"@import \"./tokens.css\";\n@import url('./tokens.css');\nbody { color: var(--accent); }\n",
	)
	_write_test_file(
		t,
		proj,
		{"src", "App.svelte"},
		"<div class=\"box\">hi</div>\n<style>\n@import \"./styles/tokens.css\";\n.box { color: var(--accent); }\n</style>\n",
	)
	_write_test_file(
		t,
		proj,
		{"src", "Page.astro"},
		"---\nconst title = 'hi';\n---\n<h1>{title}</h1>\n<style>\n@import './styles/tokens.css';\nh1 { color: var(--accent); }\n</style>\n",
	)

	res, err := refactor_move(Move_Options{
		project_root = proj,
		cwd          = proj,
		src          = "src/styles/tokens.css",
		dst          = "src/theme/tokens.css",
		cfg          = &cfg,
		threads      = 1,
	}, alloc)
	defer move_result_destroy(&res)

	testing.expect_value(t, err, Refactor_Error.None)
	testing.expect(t, res.verified)

	moved := _read_test_file(t, proj, {"src", "theme", "tokens.css"})
	defer delete(moved, alloc)
	testing.expect(t, strings.contains(moved, "@import '../styles/base.css';"))

	app_css := _read_test_file(t, proj, {"src", "styles", "app.css"})
	defer delete(app_css, alloc)
	testing.expect(t, strings.contains(app_css, "@import \"../theme/tokens.css\";"))
	testing.expect(t, strings.contains(app_css, "@import url('../theme/tokens.css');"))

	sv := _read_test_file(t, proj, {"src", "App.svelte"})
	defer delete(sv, alloc)
	testing.expect(t, strings.contains(sv, "@import \"./theme/tokens.css\";"))

	as := _read_test_file(t, proj, {"src", "Page.astro"})
	defer delete(as, alloc)
	testing.expect(t, strings.contains(as, "@import './theme/tokens.css';"))
}

@(test)
test_move_tsconfig_paths_alias_rewrite_and_fallback :: proc(t: ^testing.T) {
	alloc := context.allocator
	proj, tmp_err := os.make_directory_temp("", "mimir-refactor-paths-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(proj)
		delete(proj, alloc)
	}

	cfg := _make_workspace_cfg(t, proj, _BASIC_MIMIR_TOML)
	defer config.config_destroy(&cfg)

	_write_test_file(
		t,
		proj,
		{"tsconfig.json"},
		"{\n  \"compilerOptions\": {\n    \"baseUrl\": \".\",\n    \"paths\": {\n      \"@lib/*\": [\"src/lib/*\"],\n      \"@domain/*\": [\"src/domain/*\"]\n    }\n  }\n}\n",
	)
	_write_test_file(t, proj, {"src", "lib", "tasks.ts"}, "export const VERSION = 1;\n")
	_write_test_file(t, proj, {"src", "app.ts"}, "import { VERSION } from '@lib/tasks';\nexport const v = VERSION;\n")

	// 1. Move into another aliased tree (`@lib/tasks` -> `@domain/tasks/core`).
	{
		res, err := refactor_move(Move_Options{
			project_root = proj,
			cwd          = proj,
			src          = "src/lib/tasks.ts",
			dst          = "src/domain/tasks/core.ts",
			cfg          = &cfg,
			threads      = 1,
		}, alloc)
		defer move_result_destroy(&res)
		testing.expect_value(t, err, Refactor_Error.None)

		app_txt := _read_test_file(t, proj, {"src", "app.ts"})
		defer delete(app_txt, alloc)
		testing.expect_value(t, app_txt, "import { VERSION } from '@domain/tasks/core';\nexport const v = VERSION;\n")
	}

	// 2. Move outside any `tsconfig.paths` rule -> clean relative fallback!
	{
		res, err := refactor_move(Move_Options{
			project_root = proj,
			cwd          = proj,
			src          = "src/domain/tasks/core.ts",
			dst          = "src/misc/core.ts",
			cfg          = &cfg,
			threads      = 1,
		}, alloc)
		defer move_result_destroy(&res)
		testing.expect_value(t, err, Refactor_Error.None)

		app_txt := _read_test_file(t, proj, {"src", "app.ts"})
		defer delete(app_txt, alloc)
		testing.expect_value(t, app_txt, "import { VERSION } from './misc/core';\nexport const v = VERSION;\n")
	}
}

@(test)
test_move_warnings_dynamic_glob_and_config :: proc(t: ^testing.T) {
	alloc := context.allocator
	proj, tmp_err := os.make_directory_temp("", "mimir-refactor-warn-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(proj)
		delete(proj, alloc)
	}

	toml_cfg := `[workspace]
include = ["src/**/*"]
ignore = ["node_modules/**", ".mimir/**"]
threads = 1
respect_gitignore = true

[map]
entry_points = ["src/lib/tasks.ts"]
`
	cfg := _make_workspace_cfg(t, proj, toml_cfg)
	defer config.config_destroy(&cfg)

	_write_test_file(t, proj, {"src", "lib", "tasks.ts"}, "export const x = 1;\n")
	_write_test_file(
		t,
		proj,
		{"src", "loader.ts"},
		"export async function loadDyn(p: string) {\n\treturn await import(p);\n}\nexport const mods = import.meta.glob('./lib/*.ts');\n",
	)

	res, err := refactor_move(Move_Options{
		project_root = proj,
		cwd          = proj,
		src          = "src/lib/tasks.ts",
		dst          = "src/domain/tasks.ts",
		cfg          = &cfg,
		threads      = 1,
		dry_run      = true,
	}, alloc)
	defer move_result_destroy(&res)

	testing.expect_value(t, err, Refactor_Error.None)
	has_dyn := false
	has_glob := false
	has_cfg := false
	for w in res.warnings {
		if w.code == "dynamic_import" {
			has_dyn = true
		}
		if w.code == "import_meta_glob" {
			has_glob = true
		}
		if w.code == "mimir_config_ref" {
			has_cfg = true
		}
	}
	testing.expect(t, has_dyn, "must emit dynamic_import warning")
	testing.expect(t, has_glob, "must emit import_meta_glob warning")
	testing.expect(t, has_cfg, "must emit mimir_config_ref warning")
}

@(test)
test_move_dry_run_and_safety_refusals :: proc(t: ^testing.T) {
	alloc := context.allocator
	outer, tmp_err := os.make_directory_temp("", "mimir-refactor-safe-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(outer)
		delete(outer, alloc)
	}

	proj, _ := os.join_path({outer, "proj"}, alloc)
	defer delete(proj, alloc)
	_write_test_file(t, outer, {"outside.ts"}, "export const secret = 1;\n")

	cfg := _make_workspace_cfg(t, proj, _BASIC_MIMIR_TOML)
	defer config.config_destroy(&cfg)

	_write_test_file(t, proj, {"src", "a.ts"}, "export const A = 1;\n")
	_write_test_file(t, proj, {"src", "existing.ts"}, "export const KEEP = true;\n")
	_write_test_file(t, proj, {"src", "main.ts"}, "import { A } from './a';\nexport const m = A;\n")

	// 1. `--dry-run` mutates 0 bytes on disk.
	{
		res, err := refactor_move(Move_Options{
			project_root = proj,
			cwd          = proj,
			src          = "src/a.ts",
			dst          = "src/b.ts",
			cfg          = &cfg,
			threads      = 1,
			dry_run      = true,
		}, alloc)
		defer move_result_destroy(&res)
		testing.expect_value(t, err, Refactor_Error.None)
		testing.expect_value(t, res.total_edits, 1)
		testing.expect(t, _path_exists_test(proj, {"src", "a.ts"}), "dry-run must keep src")
		testing.expect(t, !_path_exists_test(proj, {"src", "b.ts"}), "dry-run must not create dst")
		main_txt := _read_test_file(t, proj, {"src", "main.ts"})
		defer delete(main_txt, alloc)
		testing.expect(t, strings.contains(main_txt, "'./a'"), "dry-run must not modify importer")
	}

	// 2. Existing destination is refused without overwriting.
	{
		res, err := refactor_move(Move_Options{
			project_root = proj,
			cwd          = proj,
			src          = "src/a.ts",
			dst          = "src/existing.ts",
			cfg          = &cfg,
			threads      = 1,
		}, alloc)
		defer move_result_destroy(&res)
		testing.expect_value(t, err, Refactor_Error.Dest_Exists)
		keep := _read_test_file(t, proj, {"src", "existing.ts"})
		defer delete(keep, alloc)
		testing.expect_value(t, keep, "export const KEEP = true;\n")
	}

	// 3. Same path refused.
	{
		res, err := refactor_move(Move_Options{
			project_root = proj,
			cwd          = proj,
			src          = "src/a.ts",
			dst          = "./src/a.ts",
			cfg          = &cfg,
			threads      = 1,
		}, alloc)
		defer move_result_destroy(&res)
		testing.expect_value(t, err, Refactor_Error.Same_Path)
	}

	// 4. Missing source & directory source refused.
	{
		r1, e1 := refactor_move(Move_Options{project_root = proj, cwd = proj, src = "src/missing.ts", dst = "src/x.ts", cfg = &cfg}, alloc)
		defer move_result_destroy(&r1)
		testing.expect_value(t, e1, Refactor_Error.Source_Not_Found)

		r2, e2 := refactor_move(Move_Options{project_root = proj, cwd = proj, src = "src", dst = "src2", cfg = &cfg}, alloc)
		defer move_result_destroy(&r2)
		testing.expect_value(t, e2, Refactor_Error.Source_Not_Regular)
	}

	// 5. Cross-dialect mismatch refused.
	{
		r1, e1 := refactor_move(Move_Options{project_root = proj, cwd = proj, src = "src/a.ts", dst = "src/a.css", cfg = &cfg}, alloc)
		defer move_result_destroy(&r1)
		testing.expect_value(t, e1, Refactor_Error.Dialect_Mismatch)
	}

	// 6. Path escape, symlink escape, and NUL byte refused.
	{
		r1, e1 := refactor_move(Move_Options{project_root = proj, cwd = proj, src = "src/a.ts", dst = "../escaped.ts", cfg = &cfg}, alloc)
		defer move_result_destroy(&r1)
		testing.expect_value(t, e1, Refactor_Error.Path_Escape)

		r2, e2 := refactor_move(Move_Options{project_root = proj, cwd = proj, src = "../outside.ts", dst = "src/in.ts", cfg = &cfg}, alloc)
		defer move_result_destroy(&r2)
		testing.expect_value(t, e2, Refactor_Error.Path_Escape)

		r3, e3 := refactor_move(Move_Options{project_root = proj, cwd = proj, src = "src/a\x00.ts", dst = "src/b.ts", cfg = &cfg}, alloc)
		defer move_result_destroy(&r3)
		testing.expect_value(t, e3, Refactor_Error.Invalid_Options)

		// Symlink pointing outside project_root -> rejected as Path_Escape!
		link_path, _ := os.join_path({proj, "src", "escape_link"}, alloc)
		defer delete(link_path, alloc)
		if sl_err := os.symlink(outer, link_path); sl_err == nil {
			r4, e4 := refactor_move(Move_Options{project_root = proj, cwd = proj, src = "src/a.ts", dst = "src/escape_link/evil.ts", cfg = &cfg}, alloc)
			defer move_result_destroy(&r4)
			testing.expect_value(t, e4, Refactor_Error.Path_Escape)
		}
	}
}
