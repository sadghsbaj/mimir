package mimir_refactor

import "core:os"
import "core:strings"
import "core:testing"
import sp "mimir:span"
import mimir_fmt "mimir_fmt:."
import config "../config"
import workspace "../workspace"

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

@(test)
test_rollback_move_and_edits_atomic_on_mid_commit_failure :: proc(t: ^testing.T) {
	alloc := context.allocator
	proj, tmp_err := os.make_directory_temp("", "mimir-refactor-rb-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		// Restore writable perms before recursive cleanup.
		locked_dir, _ := os.join_path({proj, "src", "locked"}, alloc)
		if os.exists(locked_dir) {
			_ = os.change_mode(locked_dir, os.Permissions_Default_Directory)
		}
		delete(locked_dir, alloc)
		_ = os.remove_all(proj)
		delete(proj, alloc)
	}

	cfg := _make_workspace_cfg(t, proj, _BASIC_MIMIR_TOML)
	defer config.config_destroy(&cfg)

	orig_src := "export const VAL = 7;\n"
	orig_a := "import { VAL } from './target';\nexport const a = VAL;\n"
	orig_b := "import { VAL } from '../target';\nexport const b = VAL;\n"

	_write_test_file(t, proj, {"src", "target.ts"}, orig_src)
	_write_test_file(t, proj, {"src", "a_imp.ts"}, orig_a)
	_write_test_file(t, proj, {"src", "locked", "z_imp.ts"}, orig_b)

	// Make `src/locked` read-only (0555) so updating `z_imp.ts` (2nd importer after `a_imp.ts`) fails mid-commit!
	locked_dir, _ := os.join_path({proj, "src", "locked"}, alloc)
	defer delete(locked_dir, alloc)
	mode_err := os.change_mode(locked_dir, {.Read_User, .Execute_User, .Read_Group, .Execute_Group, .Read_Other, .Execute_Other})
	testing.expect_value(t, mode_err, nil)
	defer _ = os.change_mode(locked_dir, os.Permissions_Default_Directory)

	// Skip rollback permission test only if running as root (uid 0 bypasses 0555 dir perms).
	probe_ok := false
	if probe, p_err := os.create_temp_file(locked_dir, ".probe-*"); p_err == nil {
		p_name := os.name(probe)
		_ = os.close(probe)
		_ = os.remove(p_name)
		probe_ok = true
	}
	if !probe_ok {
		res, err := refactor_move(Move_Options{
			project_root = proj,
			cwd          = proj,
			src          = "src/target.ts",
			dst          = "src/brand/new/dir/target.ts",
			cfg          = &cfg,
			threads      = 1,
		}, alloc)
		defer move_result_destroy(&res)

		testing.expect_value(t, err, Refactor_Error.IO_Error)
		testing.expect(t, res.rollback_done, "mid-commit I/O error must report rollback_done=true")

		// 1st importer MUST be restored verbatim!
		got_a := _read_test_file(t, proj, {"src", "a_imp.ts"})
		defer delete(got_a, alloc)
		testing.expect_value(t, got_a, orig_a)

		// Source MUST remain intact!
		testing.expect(t, _path_exists_test(proj, {"src", "target.ts"}), "src must remain intact after rollback")

		// Destination AND newly created empty ancestor directories (`src/brand/...`) MUST be removed!
		testing.expect(t, !_path_exists_test(proj, {"src", "brand", "new", "dir", "target.ts"}), "dst must be removed on rollback")
		testing.expect(t, !_path_exists_test(proj, {"src", "brand"}), "newly created empty parent dirs must be cleaned up on rollback")

		// Direct test of `commit_edits_atomic` rollback (including `is_moved = true` plan item — M2!).
		a_abs, _ := os.join_path({proj, "src", "a_imp.ts"}, alloc)
		defer delete(a_abs, alloc)
		z_abs, _ := os.join_path({proj, "src", "locked", "z_imp.ts"}, alloc)
		defer delete(z_abs, alloc)

		plans := [2]File_Edit_Plan{
			{rel_path = "src/a_imp.ts", abs_path = a_abs, old_text = orig_a, new_text = "// mutated\n", is_moved = true},
			{rel_path = "src/locked/z_imp.ts", abs_path = z_abs, old_text = orig_b, new_text = "// fail\n", is_moved = false},
		}
		ce_err, ce_rb, ce_detail := commit_edits_atomic(plans[:], alloc, proj)
		if len(ce_detail) > 0 {
			delete(ce_detail, alloc)
		}
		testing.expect_value(t, ce_err, Refactor_Error.IO_Error)
		testing.expect(t, ce_rb, "commit_edits_atomic must roll back on mid-commit failure")

		got_a2 := _read_test_file(t, proj, {"src", "a_imp.ts"})
		defer delete(got_a2, alloc)
		testing.expect_value(t, got_a2, orig_a)
	}
}

@(test)
test_move_all_specifier_forms_and_templates :: proc(t: ^testing.T) {
	alloc := context.allocator
	proj, tmp_err := os.make_directory_temp("", "mimir-refactor-forms-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(proj)
		delete(proj, alloc)
	}

	cfg := _make_workspace_cfg(t, proj, _BASIC_MIMIR_TOML)
	defer config.config_destroy(&cfg)

	_write_test_file(t, proj, {"src", "foo.ts"}, "export const a = 1;\nexport const b = 2;\n")
	_write_test_file(t, proj, {"src", "defs.d.ts"}, "export interface D { id: string; }\n")
	_write_test_file(t, proj, {"src", "a.css"}, ".x { color: red; }\n")
	_write_test_file(
		t,
		proj,
		{"src", "consumer.ts"},
		"export { a } from './foo';\n" +
		"export * as ns from './foo';\n" +
		"import type { D } from './defs.js';\n" +
		"const cjs = require('./foo');\n" +
		"const cjsTpl = require(`./foo`);\n" +
		"export async function loadAll(): Promise<D | undefined> {\n" +
		"\tconst m1 = await import('./foo');\n" +
		"\tconst m2 = await import(`./foo`);\n" +
		"\tvoid cjs; void cjsTpl; void m1; void m2;\n" +
		"\treturn undefined;\n" +
		"}\n",
	)
	_write_test_file(
		t,
		proj,
		{"src", "Lazy.svelte"},
		"{#await import('./foo')}\n\t<p>loading</p>\n{:then mod}\n\t<p>{mod.a}</p>\n{/await}\n",
	)
	_write_test_file(
		t,
		proj,
		{"src", "View.astro"},
		"---\nconst x = 1;\n---\n<div>{x}</div>\n<script src=\"./foo.ts\"></script>\n<script>\nimport { b } from './foo';\nconsole.log(b);\n</script>\n",
	)
	_write_test_file(
		t,
		proj,
		{"src", "sheet.css"},
		"@import url(./a.css);\n@import \"a.css\";\nbody { margin: 0; }\n",
	)

	// 1. Move `src/foo.ts` -> `src/sub/bar.ts` (tests require, export {}, export * as, dynamic import, template literal, Svelte {#await}, Astro <script> & <script src>).
	{
		res, err := refactor_move(Move_Options{
			project_root = proj,
			cwd          = proj,
			src          = "src/foo.ts",
			dst          = "src/sub/bar.ts",
			cfg          = &cfg,
			threads      = 1,
		}, alloc)
		defer move_result_destroy(&res)
		testing.expect_value(t, err, Refactor_Error.None)

		cons := _read_test_file(t, proj, {"src", "consumer.ts"})
		defer delete(cons, alloc)
		testing.expect(t, strings.contains(cons, "export { a } from './sub/bar';"))
		testing.expect(t, strings.contains(cons, "export * as ns from './sub/bar';"))
		testing.expect(t, strings.contains(cons, "require('./sub/bar')"))
		testing.expect(t, strings.contains(cons, "require(`./sub/bar`)"))
		testing.expect(t, strings.contains(cons, "import('./sub/bar')"))
		testing.expect(t, strings.contains(cons, "import(`./sub/bar`)"))

		sv := _read_test_file(t, proj, {"src", "Lazy.svelte"})
		defer delete(sv, alloc)
		testing.expect(t, strings.contains(sv, "{#await import('./sub/bar')}"))

		as := _read_test_file(t, proj, {"src", "View.astro"})
		defer delete(as, alloc)
		testing.expect(t, strings.contains(as, "<script src=\"./sub/bar.ts\"></script>"))
		testing.expect(t, strings.contains(as, "import { b } from './sub/bar';"))
	}

	// 2. Move `.d.ts` imported with NodeNext `.js` extension (M7!).
	{
		res, err := refactor_move(Move_Options{
			project_root = proj,
			cwd          = proj,
			src          = "src/defs.d.ts",
			dst          = "src/types/defs.d.ts",
			cfg          = &cfg,
			threads      = 1,
		}, alloc)
		defer move_result_destroy(&res)
		testing.expect_value(t, err, Refactor_Error.None)

		cons := _read_test_file(t, proj, {"src", "consumer.ts"})
		defer delete(cons, alloc)
		testing.expect(t, strings.contains(cons, "import type { D } from './types/defs.js';"))
	}

	// 3. Move CSS into path with space -> unquoted `url(./a.css)` auto-quotes safely (M8!) and bare `@import "a.css"` rewrites!
	{
		res, err := refactor_move(Move_Options{
			project_root = proj,
			cwd          = proj,
			src          = "src/a.css",
			dst          = "src/my styles/a.css",
			cfg          = &cfg,
			threads      = 1,
		}, alloc)
		defer move_result_destroy(&res)
		testing.expect_value(t, err, Refactor_Error.None)

		sheet := _read_test_file(t, proj, {"src", "sheet.css"})
		defer delete(sheet, alloc)
		testing.expect(t, strings.contains(sheet, "@import url(\"./my styles/a.css\");"))
		testing.expect(t, strings.contains(sheet, "@import \"my styles/a.css\";"))
	}
}

@(test)
test_move_path_topologies_unbarrel_components_and_self_imports :: proc(t: ^testing.T) {
	alloc := context.allocator
	proj, tmp_err := os.make_directory_temp("", "mimir-refactor-topo-*", alloc)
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

	// 1. B1 regression: `src/utils/index.ts` -> `src/utils.ts` imported from `src/utils/helper.ts` (`'.'` -> `'../utils'`, NEVER `'.'`!).
	_write_test_file(t, proj, {"src", "utils", "index.ts"}, "export const U = 1;\n")
	_write_test_file(t, proj, {"src", "utils", "helper.ts"}, "import { U } from '.';\nexport const h = U;\n")
	{
		res, err := refactor_move(Move_Options{
			project_root = proj,
			cwd          = proj,
			src          = "src/utils/index.ts",
			dst          = "src/utils.ts",
			cfg          = &cfg,
			threads      = 1,
		}, alloc)
		defer move_result_destroy(&res)
		testing.expect_value(t, err, Refactor_Error.None)

		helper := _read_test_file(t, proj, {"src", "utils", "helper.ts"})
		defer delete(helper, alloc)
		testing.expect_value(t, helper, "import { U } from '../utils';\nexport const h = U;\n")
	}

	// 2. Sibling rename (`src/lib/tasks.ts` -> `src/lib/jobs.ts`) + self-import via `@lib/tasks` (B5!) + circular `a <-> b`.
	_write_test_file(
		t,
		proj,
		{"src", "lib", "tasks.ts"},
		"import type { SelfT } from '@lib/tasks';\nimport { other } from './other';\nexport type SelfT = number;\nexport const t = other;\n",
	)
	_write_test_file(t, proj, {"src", "lib", "other.ts"}, "import type { SelfT } from './tasks';\nexport const other: SelfT = 1;\n")
	{
		res, err := refactor_move(Move_Options{
			project_root = proj,
			cwd          = proj,
			src          = "src/lib/tasks.ts",
			dst          = "src/lib/jobs.ts",
			cfg          = &cfg,
			threads      = 1,
		}, alloc)
		defer move_result_destroy(&res)
		testing.expect_value(t, err, Refactor_Error.None)

		jobs := _read_test_file(t, proj, {"src", "lib", "jobs.ts"})
		defer delete(jobs, alloc)
		testing.expect(t, strings.contains(jobs, "from '@lib/jobs';"))
		testing.expect(t, strings.contains(jobs, "from './other';"))

		other := _read_test_file(t, proj, {"src", "lib", "other.ts"})
		defer delete(other, alloc)
		testing.expect(t, strings.contains(other, "from './jobs';"))
	}

	// 3. Deep child <-> parent (`src/a/b/c.ts` -> `src/c.ts` -> `src/a/b/c.ts`).
	_write_test_file(t, proj, {"src", "a", "b", "c.ts"}, "export const C = 3;\n")
	_write_test_file(t, proj, {"src", "a", "b", "use_c.ts"}, "import { C } from './c';\nexport const v = C;\n")
	{
		r1, e1 := refactor_move(Move_Options{project_root = proj, cwd = proj, src = "src/a/b/c.ts", dst = "src/c.ts", cfg = &cfg, threads = 1}, alloc)
		defer move_result_destroy(&r1)
		testing.expect_value(t, e1, Refactor_Error.None)
		u1 := _read_test_file(t, proj, {"src", "a", "b", "use_c.ts"})
		defer delete(u1, alloc)
		testing.expect_value(t, u1, "import { C } from '../../c';\nexport const v = C;\n")

		r2, e2 := refactor_move(Move_Options{project_root = proj, cwd = proj, src = "src/c.ts", dst = "src/a/b/c.ts", cfg = &cfg, threads = 1}, alloc)
		defer move_result_destroy(&r2)
		testing.expect_value(t, e2, Refactor_Error.None)
		u2 := _read_test_file(t, proj, {"src", "a", "b", "use_c.ts"})
		defer delete(u2, alloc)
		testing.expect_value(t, u2, "import { C } from './c';\nexport const v = C;\n")
	}

	// 4. Moving `.svelte` and `.astro` components preserves explicit extensions.
	_write_test_file(t, proj, {"src", "ui", "Btn.svelte"}, "<button>go</button>\n")
	_write_test_file(t, proj, {"src", "ui", "Card.astro"}, "---\n---\n<div>card</div>\n")
	_write_test_file(t, proj, {"src", "App.svelte"}, "<script>\nimport Btn from './ui/Btn.svelte';\n</script>\n<Btn />\n")
	_write_test_file(t, proj, {"src", "Page.astro"}, "---\nimport Card from './ui/Card.astro';\n---\n<Card />\n")
	{
		rs, es := refactor_move(Move_Options{project_root = proj, cwd = proj, src = "src/ui/Btn.svelte", dst = "src/components/Btn.svelte", cfg = &cfg, threads = 1}, alloc)
		defer move_result_destroy(&rs)
		testing.expect_value(t, es, Refactor_Error.None)
		app := _read_test_file(t, proj, {"src", "App.svelte"})
		defer delete(app, alloc)
		testing.expect(t, strings.contains(app, "from './components/Btn.svelte';"))

		ra, ea := refactor_move(Move_Options{project_root = proj, cwd = proj, src = "src/ui/Card.astro", dst = "src/components/Card.astro", cfg = &cfg, threads = 1}, alloc)
		defer move_result_destroy(&ra)
		testing.expect_value(t, ea, Refactor_Error.None)
		page := _read_test_file(t, proj, {"src", "Page.astro"})
		defer delete(page, alloc)
		testing.expect(t, strings.contains(page, "from './components/Card.astro';"))
	}
}

@(test)
test_move_monorepo_readonly_cache_and_symlink_src_refusal :: proc(t: ^testing.T) {
	alloc := context.allocator
	outer, tmp_err := os.make_directory_temp("", "mimir-refactor-mono-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		cache_dir, _ := os.join_path({outer, "proj", ".mimir", "cache"}, alloc)
		if os.exists(cache_dir) {
			_ = os.change_mode(cache_dir, os.Permissions_Default_Directory)
		}
		delete(cache_dir, alloc)
		_ = os.remove_all(outer)
		delete(outer, alloc)
	}

	proj, _ := os.join_path({outer, "proj"}, alloc)
	defer delete(proj, alloc)
	_write_test_file(t, outer, {"ext.ts"}, "export const EXT = 1;\n")

	mono_toml := `[workspace]
include = ["packages/**/*"]
ignore = ["node_modules/**", ".mimir/**"]
threads = 1
respect_gitignore = true

[check]
tsconfig = "tsconfig.json"
lib_dir = ""
svelte = true
astro = false
jsx = false
skip_lib_check = true
warnings_as_errors = false
`
	cfg := _make_workspace_cfg(t, proj, mono_toml)
	defer config.config_destroy(&cfg)

	// Root tsconfig has NO `@web/*` alias, while `packages/web/tsconfig.json` defines `@web/*` and `@web-dom/*` (B4!).
	_write_test_file(t, proj, {"tsconfig.json"}, "{\"compilerOptions\":{\"strict\":true}}\n")
	_write_test_file(
		t,
		proj,
		{"packages", "web", "tsconfig.json"},
		"{\n  \"compilerOptions\": {\n    \"baseUrl\": \".\",\n    \"paths\": {\n      \"@web/*\": [\"src/lib/*\"],\n      \"@web-dom/*\": [\"src/domain/*\"]\n    }\n  }\n}\n",
	)
	_write_test_file(t, proj, {"packages", "web", "src", "lib", "api.ts"}, "export const API = 1;\n")
	_write_test_file(
		t,
		proj,
		{"packages", "web", "src", "app.ts"},
		"import { API } from '@web/api';\nimport { API as API2 } from '$lib/api';\nexport const total = API + API2;\n",
	)

	// 1. B2: Symlink `<src>` inside project_root -> refused with `.Source_Not_Regular`, real target untouched!
	real_api, _ := os.join_path({proj, "packages", "web", "src", "lib", "api.ts"}, alloc)
	defer delete(real_api, alloc)
	sym_in, _ := os.join_path({proj, "packages", "web", "src", "lib", "api_link.ts"}, alloc)
	defer delete(sym_in, alloc)
	if os.symlink(real_api, sym_in) == nil {
		rs, es := refactor_move(Move_Options{
			project_root = proj,
			cwd          = proj,
			src          = "packages/web/src/lib/api_link.ts",
			dst          = "packages/web/src/lib/moved_link.ts",
			cfg          = &cfg,
			threads      = 1,
		}, alloc)
		defer move_result_destroy(&rs)
		testing.expect_value(t, es, Refactor_Error.Source_Not_Regular)
		testing.expect(t, os.exists(real_api), "symlink refusal must leave real target file intact")
		_ = os.remove(sym_in)
	}

	// B2: Symlink `<src>` pointing outside project_root -> refused with `.Path_Escape`!
	ext_abs, _ := os.join_path({outer, "ext.ts"}, alloc)
	defer delete(ext_abs, alloc)
	sym_out, _ := os.join_path({proj, "packages", "web", "src", "lib", "ext_link.ts"}, alloc)
	defer delete(sym_out, alloc)
	if os.symlink(ext_abs, sym_out) == nil {
		rs, es := refactor_move(Move_Options{
			project_root = proj,
			cwd          = proj,
			src          = "packages/web/src/lib/ext_link.ts",
			dst          = "packages/web/src/lib/stolen.ts",
			cfg          = &cfg,
			threads      = 1,
		}, alloc)
		defer move_result_destroy(&rs)
		testing.expect_value(t, es, Refactor_Error.Path_Escape)
		testing.expect(t, os.exists(ext_abs), "outside target must remain intact")
		_ = os.remove(sym_out)
	}

	// 2. B4 + M5: Move under monorepo subpackage `tsconfig.json` (`@web/api` -> `@web-dom/api`, `$lib/api` -> relative `./domain/api` when moved out of `src/lib`!).
	{
		res, err := refactor_move(Move_Options{
			project_root = proj,
			cwd          = proj,
			src          = "packages/web/src/lib/api.ts",
			dst          = "packages/web/src/domain/api.ts",
			cfg          = &cfg,
			threads      = 1,
		}, alloc)
		defer move_result_destroy(&res)
		testing.expect_value(t, err, Refactor_Error.None)

		app := _read_test_file(t, proj, {"packages", "web", "src", "app.ts"})
		defer delete(app, alloc)
		testing.expect(t, strings.contains(app, "from '@web-dom/api';"))
		testing.expect(t, strings.contains(app, "from './domain/api';"))
	}

	// 3. B3: Read-only `.mimir/cache` (`0555`) with brand-new importer added right before move -> falls back to walk cleanly!
	cache_dir, _ := os.join_path({proj, ".mimir", "cache"}, alloc)
	defer delete(cache_dir, alloc)
	testing.expect(t, os.is_directory(cache_dir), "map cache should exist after first move")
	_ = os.change_mode(cache_dir, {.Read_User, .Execute_User, .Read_Group, .Execute_Group, .Read_Other, .Execute_Other})
	defer _ = os.change_mode(cache_dir, os.Permissions_Default_Directory)

	// Add brand-new importer AFTER cache became read-only!
	_write_test_file(t, proj, {"packages", "web", "src", "fresh_imp.ts"}, "import { API } from './domain/api';\nexport const f = API;\n")
	{
		res, err := refactor_move(Move_Options{
			project_root = proj,
			cwd          = proj,
			src          = "packages/web/src/domain/api.ts",
			dst          = "packages/web/src/lib/api2.ts",
			cfg          = &cfg,
			threads      = 1,
		}, alloc)
		defer move_result_destroy(&res)
		testing.expect_value(t, err, Refactor_Error.None)

		fresh := _read_test_file(t, proj, {"packages", "web", "src", "fresh_imp.ts"})
		defer delete(fresh, alloc)
		testing.expect(t, strings.contains(fresh, "from './lib/api2';"))
	}
}

@(test)
test_move_import_meta_glob_ts_cast_warning :: proc(t: ^testing.T) {
	alloc := context.allocator
	proj, terr := os.make_directory_temp("", "mimir-move-globcast-*", alloc)
	testing.expect_value(t, terr, nil)
	defer {
		_ = os.remove_all(proj)
		delete(proj, alloc)
	}

	_write_test_file(t, proj, {"src", "lib", "util.ts"}, "export const U = 1;\n")
	_write_test_file(
		t,
		proj,
		{"src", "loader.ts"},
		"type GlobMeta = { glob: (pat: string) => Record<string, unknown> };\nexport const mods = (import.meta as GlobMeta).glob(\"./lib/*.ts\");\n",
	)

	cfg := _make_workspace_cfg(t, proj, _BASIC_MIMIR_TOML)
	defer config.config_destroy(&cfg)
	res, err := refactor_move(Move_Options{
		project_root = proj,
		cwd          = proj,
		src          = "src/lib/util.ts",
		dst          = "src/core/util.ts",
		cfg          = &cfg,
		dry_run      = true,
		threads      = 1,
	}, alloc)
	defer move_result_destroy(&res)
	testing.expect_value(t, err, Refactor_Error.None)

	has_glob_warn := false
	for w in res.warnings {
		if w.code == "import_meta_glob" && w.path == "src/loader.ts" {
			has_glob_warn = true
		}
	}
	testing.expect(t, has_glob_warn, "expected import_meta_glob warning for `(import.meta as GlobMeta).glob(...)`")
}

@(test)
test_move_auto_formats_with_workspace_fmt_config :: proc(t: ^testing.T) {
	alloc := context.allocator
	proj, terr := os.make_directory_temp("", "mimir-move-autofmt-*", alloc)
	testing.expect_value(t, terr, nil)
	defer {
		_ = os.remove_all(proj)
		delete(proj, alloc)
	}

	cfg := _make_workspace_cfg(
		t,
		proj,
		"[workspace]\n" +
		"include = [\"src/**/*\"]\n" +
		"ignore = [\"node_modules/**\", \".mimir/**\"]\n" +
		"respect_gitignore = true\n" +
		"threads = 1\n" +
		"[fmt]\n" +
		"line_width = 60\n" +
		"indent_width = 2\n" +
		"indent_style = \"space\"\n" +
		"quotes = \"double\"\n" +
		"semicolons = \"always\"\n" +
		"trailing_commas = \"all\"\n" +
		"html_whitespace = \"css\"\n" +
		"import_order = \"\"\n" +
		"css_order = \"\"\n",
	)
	defer config.config_destroy(&cfg)

	_write_test_file(t, proj, {"src", "types.ts"}, "export interface Item { id: number; }\n")
	_write_test_file(
		t,
		proj,
		{"src", "util.ts"},
		"import type { Item } from \"./types\";\n\nexport function makeItem(id: number): Item {\n  return { id };\n}\n",
	)
	_write_test_file(
		t,
		proj,
		{"src", "app.ts"},
		"import { makeItem } from \"./util\";\n\nexport const created = makeItem(1);\n",
	)

	res, err := refactor_move(Move_Options{
		project_root = proj,
		cwd          = proj,
		src          = "src/util.ts",
		dst          = "src/deeply/nested/domain/helpers/item_factory_util.ts",
		cfg          = &cfg,
		threads      = 1,
	}, alloc)
	defer move_result_destroy(&res)
	testing.expect_value(t, err, Refactor_Error.None)
	testing.expect(t, res.verified, "move must pass pre-write verification")

	fmt_opts := mimir_fmt.options_from_config(cfg.fmt)

	// Both moved file (rewrote outgoing import) and importer (import line pushed past line_width = 60)
	// must already match Mimir's formatter byte-for-byte!
	for rel in ([?]string{"src/deeply/nested/domain/helpers/item_factory_util.ts", "src/app.ts"}) {
		abs_p, j_err := os.join_path({proj, rel}, alloc)
		testing.expect_value(t, j_err, nil)
		defer delete(abs_p, alloc)
		raw, r_err := os.read_entire_file(abs_p, alloc)
		testing.expect_value(t, r_err, nil)
		defer delete(raw, alloc)

		got := string(raw)
		fres := mimir_fmt.format_source(got, workspace.File_Kind.TS, fmt_opts, nil, nil, sp.SOURCE_ID_FIRST, alloc)
		defer if len(fres.output) > 0 {
			delete(fres.output, alloc)
		}
		testing.expect(t, fres.ok, "formatter must succeed on moved/updated file")
		testing.expect_value(t, got, fres.output)
	}
}

// =============================================================================
// BUG-4A-8: Astro `<link rel="stylesheet" href="...">` Rewrite on Move
// =============================================================================

@(test)
test_move_rewrites_astro_link_stylesheet_href :: proc(t: ^testing.T) {
	alloc := context.allocator
	proj, tmp_err := os.make_directory_temp("", "mimir-move-astro-link-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(proj)
		delete(proj, alloc)
	}

	cfg := _make_workspace_cfg(t, proj, _BASIC_MIMIR_TOML)
	defer config.config_destroy(&cfg)

	_write_test_file(t, proj, {"src", "styles", "theme.css"}, ":root { --bg: #fff; }\n")
	_write_test_file(
		t,
		proj,
		{"src", "pages", "index.astro"},
		"---\nconst title = 'Home';\n---\n<html>\n<head>\n\t<link rel=\"stylesheet\" href=\"../styles/theme.css\" />\n\t<link rel=\"alternate stylesheet\" href='../styles/theme.css' />\n</head>\n<body><h1>{title}</h1></body>\n</html>\n",
	)

	res, err := refactor_move(Move_Options{
		project_root = proj,
		cwd          = proj,
		src          = "src/styles/theme.css",
		dst          = "src/assets/css/theme.css",
		cfg          = &cfg,
		threads      = 1,
	}, alloc)
	defer move_result_destroy(&res)
	testing.expect_value(t, err, Refactor_Error.None)
	testing.expect(t, res.verified, "astro move must verify cleanly")
	testing.expect_value(t, res.total_edits, 2)

	got := _read_test_file(t, proj, {"src", "pages", "index.astro"})
	defer delete(got, alloc)
	testing.expect(t, strings.contains(got, `href="../assets/css/theme.css"`))
	testing.expect(t, strings.contains(got, `href='../assets/css/theme.css'`))
}

