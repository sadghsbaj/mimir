#+vet explicit-allocators
package mimir_config

import "core:io"
import "core:os"
import "core:strings"
import "core:testing"
import "mimir:diag"
import "mimir:source"

@(private = "file")
VALID_WORKSPACE_ONLY :: `[workspace]
include = ["src/**"]
ignore = [".git/**", "node_modules/**"]
respect_gitignore = true
threads = 0
`

@(private = "file")
VALID_FULL_CONFIG :: `[workspace]
include = ["src/**", "packages/**/*.{ts,tsx,svelte,astro}"]
ignore = [".git/**", "node_modules/**", "dist/**"]
respect_gitignore = false
threads = 8

[check]
tsconfig = "tsconfig.app.json"
lib_dir = ".mimir/ts-libs"
svelte = true
astro = false
jsx = true
skip_lib_check = false
warnings_as_errors = true

[[overrides]]
files = ["src/legacy/**"]
[overrides.check]
svelte = false
warnings_as_errors = false

[[overrides]]
files = ["src/pages/**/*.astro", "src/components/[a-z]*.tsx"]
[overrides.check]
astro = true
jsx = true
skip_lib_check = true
`

@(test)
test_template_mimir_toml_valid :: proc(t: ^testing.T) {
	alloc := context.allocator
	tpl_path := "templates/mimir.toml"
	if !os.is_file(tpl_path) {
		tpl_path = "../../templates/mimir.toml"
	}

	cfg, status := load_config_file(tpl_path, alloc)
	defer config_destroy(&cfg)

	testing.expect_value(t, status, Load_Status.Ok)
	testing.expect(t, cfg.valid, "templates/mimir.toml must pass strict validation")
	testing.expect_value(t, cfg.diags.error_count, u32(0))
	testing.expect(t, cfg.has_workspace, "template must include [workspace]")
	testing.expect(t, cfg.has_check, "template must include [check]")
	testing.expect(t, cfg.has_fmt, "template must include [fmt]")

	testing.expect_value(t, len(cfg.workspace.include), 1)
	if len(cfg.workspace.include) == 1 {
		testing.expect_value(t, cfg.workspace.include[0], "src/**")
	}
	testing.expect_value(t, len(cfg.workspace.ignore), 4)
	for pat in cfg.workspace.ignore {
		testing.expect(t, !strings.contains(pat, ".mimir"), "templates/mimir.toml must NOT ignore .mimir/**")
	}
	testing.expect_value(t, cfg.workspace.respect_gitignore, true)
	testing.expect_value(t, cfg.workspace.threads, 0)

	testing.expect_value(t, cfg.check.tsconfig, "tsconfig.json")
	testing.expect_value(t, cfg.check.lib_dir, "")
	testing.expect_value(t, cfg.check.svelte, true)
	testing.expect_value(t, cfg.check.astro, true)
	testing.expect_value(t, cfg.check.jsx, true)
	testing.expect_value(t, cfg.check.skip_lib_check, true)
	testing.expect_value(t, cfg.check.warnings_as_errors, false)

	testing.expect_value(t, cfg.fmt.line_width, 100)
	testing.expect_value(t, cfg.fmt.indent_style, Fmt_Indent_Style.Space)
	testing.expect_value(t, cfg.fmt.indent_width, 2)
	testing.expect_value(t, cfg.fmt.quotes, Fmt_Quote_Style.Double)
	testing.expect_value(t, cfg.fmt.semicolons, Fmt_Semicolon_Style.Always)
	testing.expect_value(t, cfg.fmt.trailing_commas, Fmt_Trailing_Comma_Style.All)
	testing.expect_value(t, cfg.fmt.html_whitespace, Fmt_Html_Whitespace.Css)
	testing.expect(t, len(cfg.project_root) > 0, "load_config_file must set project_root")
}

@(test)
test_valid_workspace_only_opt_in :: proc(t: ^testing.T) {
	alloc := context.allocator
	cfg, status := parse_and_validate_bytes("mimir.toml", transmute([]u8)string(VALID_WORKSPACE_ONLY), alloc)
	defer config_destroy(&cfg)

	testing.expect_value(t, status, Load_Status.Ok)
	testing.expect(t, cfg.valid)
	testing.expect(t, cfg.has_workspace)
	testing.expect(t, !cfg.has_check, "[check] must be optional opt-in")
	testing.expect(t, !cfg.has_fmt, "[fmt] must be optional opt-in")
	testing.expect_value(t, len(cfg.overrides), 0)
	testing.expect_value(t, cfg.workspace.threads, 0)
	testing.expect_value(t, cfg.workspace.respect_gitignore, true)
	testing.expect_value(t, len(cfg.workspace.include), 1)
	testing.expect_value(t, len(cfg.workspace.ignore), 2)
}

@(test)
test_valid_full_config_with_overrides :: proc(t: ^testing.T) {
	alloc := context.allocator
	cfg, status := parse_and_validate_bytes("mimir.toml", transmute([]u8)string(VALID_FULL_CONFIG), alloc)
	defer config_destroy(&cfg)

	testing.expect_value(t, status, Load_Status.Ok)
	testing.expect(t, cfg.valid)
	testing.expect_value(t, cfg.diags.error_count, u32(0))
	testing.expect(t, cfg.has_workspace)
	testing.expect(t, cfg.has_check)

	testing.expect_value(t, cfg.workspace.threads, 8)
	testing.expect_value(t, cfg.workspace.respect_gitignore, false)
	testing.expect_value(t, len(cfg.workspace.include), 2)
	testing.expect_value(t, len(cfg.workspace.ignore), 3)

	testing.expect_value(t, cfg.check.tsconfig, "tsconfig.app.json")
	testing.expect_value(t, cfg.check.lib_dir, ".mimir/ts-libs")
	testing.expect_value(t, cfg.check.svelte, true)
	testing.expect_value(t, cfg.check.astro, false)
	testing.expect_value(t, cfg.check.jsx, true)
	testing.expect_value(t, cfg.check.skip_lib_check, false)
	testing.expect_value(t, cfg.check.warnings_as_errors, true)

	testing.expect_value(t, len(cfg.overrides), 2)
	if len(cfg.overrides) == 2 {
		r0 := cfg.overrides[0]
		testing.expect_value(t, len(r0.files), 1)
		testing.expect_value(t, r0.files[0], "src/legacy/**")
		testing.expect(t, r0.has_check)
		testing.expect(t, r0.check.has_svelte)
		testing.expect_value(t, r0.check.svelte, false)
		testing.expect(t, !r0.check.has_astro)
		testing.expect(t, !r0.check.has_jsx)
		testing.expect(t, !r0.check.has_skip_lib_check)
		testing.expect(t, r0.check.has_warnings_as_errors)
		testing.expect_value(t, r0.check.warnings_as_errors, false)

		r1 := cfg.overrides[1]
		testing.expect_value(t, len(r1.files), 2)
		testing.expect(t, r1.has_check)
		testing.expect(t, !r1.check.has_svelte)
		testing.expect(t, r1.check.has_astro)
		testing.expect_value(t, r1.check.astro, true)
		testing.expect(t, r1.check.has_jsx)
		testing.expect_value(t, r1.check.jsx, true)
		testing.expect(t, r1.check.has_skip_lib_check)
		testing.expect_value(t, r1.check.skip_lib_check, true)
		testing.expect(t, !r1.check.has_warnings_as_errors)
	}
}

@(test)
test_missing_workspace_section :: proc(t: ^testing.T) {
	alloc := context.allocator
	src := `[check]
tsconfig = "tsconfig.json"
svelte = true
astro = true
jsx = true
skip_lib_check = true
warnings_as_errors = false
`
	cfg, status := parse_and_validate_bytes("mimir.toml", transmute([]u8)src, alloc)
	defer config_destroy(&cfg)

	testing.expect_value(t, status, Load_Status.Invalid)
	testing.expect(t, !cfg.valid)
	testing.expect_value(t, cfg.diags.error_count, u32(1))
	if len(cfg.diags.items) == 1 {
		d := cfg.diags.items[0]
		testing.expect_value(t, d.code, DIAG_X_CFG_MISSING_SECTION)
		testing.expect_value(t, d.source_id, CONFIG_SOURCE_ID)
		testing.expect_value(t, d.expected, "[workspace]")
	}
}

@(test)
test_missing_required_keys :: proc(t: ^testing.T) {
	alloc := context.allocator
	src := `[workspace]
include = ["src/**"]
respect_gitignore = true

[check]
svelte = true
astro = true
jsx = true
skip_lib_check = true
`
	cfg, status := parse_and_validate_bytes("mimir.toml", transmute([]u8)src, alloc)
	defer config_destroy(&cfg)

	testing.expect_value(t, status, Load_Status.Invalid)
	testing.expect(t, !cfg.valid)
	// Missing: workspace.ignore, workspace.threads, check.tsconfig, check.warnings_as_errors (lib_dir is optional!)
	testing.expect_value(t, cfg.diags.error_count, u32(4))

	missing_ignore := false
	missing_threads := false
	missing_tsconfig := false
	missing_wae := false
	for d in cfg.diags.items {
		testing.expect_value(t, d.code, DIAG_X_CFG_MISSING_KEY)
		switch d.expected {
		case "ignore":
			missing_ignore = true
		case "threads":
			missing_threads = true
		case "tsconfig":
			missing_tsconfig = true
		case "warnings_as_errors":
			missing_wae = true
		}
	}
	testing.expect(t, missing_ignore)
	testing.expect(t, missing_threads)
	testing.expect(t, missing_tsconfig)
	testing.expect(t, missing_wae)
}

@(test)
test_unknown_section_and_key_levenshtein_fix :: proc(t: ^testing.T) {
	alloc := context.allocator
	src := `[workspce]
include = ["src/**"]

[workspace]
include = ["src/**"]
ignore = []
respect_gitignore = true
threads = 0
treads = 4
totally_unrelated_xyz = true

[check]
tsconfig = "tsconfig.json"
svelte = true
svelta = false
astro = true
jsx = true
skip_lib_check = true
warnings_as_errors = false
`
	cfg, status := parse_and_validate_bytes("mimir.toml", transmute([]u8)src, alloc)
	defer config_destroy(&cfg)

	testing.expect_value(t, status, Load_Status.Invalid)
	testing.expect(t, !cfg.valid)
	testing.expect_value(t, cfg.diags.error_count, u32(4))

	saw_section_fix := false
	saw_threads_fix := false
	saw_unrelated_no_fix := false
	saw_svelte_fix := false

	for &d in cfg.diags.items {
		sliced, slice_ok := source.slice(&cfg.sf, d.span)
		testing.expect(t, slice_ok)

		switch d.found {
		case "workspce":
			saw_section_fix = true
			testing.expect_value(t, d.code, DIAG_X_CFG_UNKNOWN_SECTION)
			testing.expect_value(t, sliced, "workspce")
			testing.expect_value(t, d.hint, `Did you mean "workspace"?`)
			testing.expect_value(t, diag.diag_fix_count(&d), 1)
			edits := diag.diag_fix_edits(&d)
			testing.expect_value(t, edits[0].span, d.span)
			testing.expect_value(t, edits[0].replacement, "workspace")

		case "treads":
			saw_threads_fix = true
			testing.expect_value(t, d.code, DIAG_X_CFG_UNKNOWN_KEY)
			testing.expect_value(t, sliced, "treads")
			testing.expect_value(t, d.hint, `Did you mean "threads"?`)
			testing.expect_value(t, diag.diag_fix_count(&d), 1)
			edits := diag.diag_fix_edits(&d)
			testing.expect_value(t, edits[0].span, d.span)
			testing.expect_value(t, edits[0].replacement, "threads")

		case "totally_unrelated_xyz":
			saw_unrelated_no_fix = true
			testing.expect_value(t, d.code, DIAG_X_CFG_UNKNOWN_KEY)
			testing.expect_value(t, sliced, "totally_unrelated_xyz")
			testing.expect_value(t, diag.diag_fix_count(&d), 0)

		case "svelta":
			saw_svelte_fix = true
			testing.expect_value(t, d.code, DIAG_X_CFG_UNKNOWN_KEY)
			testing.expect_value(t, sliced, "svelta")
			testing.expect_value(t, d.hint, `Did you mean "svelte"?`)
			testing.expect_value(t, diag.diag_fix_count(&d), 1)
			edits := diag.diag_fix_edits(&d)
			testing.expect_value(t, edits[0].span, d.span)
			testing.expect_value(t, edits[0].replacement, "svelte")
		}
	}

	testing.expect(t, saw_section_fix)
	testing.expect(t, saw_threads_fix)
	testing.expect(t, saw_unrelated_no_fix)
	testing.expect(t, saw_svelte_fix)
}

@(test)
test_type_mismatch_and_threads_bounds :: proc(t: ^testing.T) {
	alloc := context.allocator

	// Negative threads (-1) -> out of range.
	neg_src := `[workspace]
include = ["src/**"]
ignore = []
respect_gitignore = true
threads = -1
`
	cfg_neg, st_neg := parse_and_validate_bytes("mimir.toml", transmute([]u8)neg_src, alloc)
	defer config_destroy(&cfg_neg)
	testing.expect_value(t, st_neg, Load_Status.Invalid)
	testing.expect_value(t, cfg_neg.diags.error_count, u32(1))
	if len(cfg_neg.diags.items) == 1 {
		testing.expect_value(t, cfg_neg.diags.items[0].code, DIAG_X_CFG_VALUE_OUT_OF_RANGE)
		testing.expect_value(t, cfg_neg.diags.items[0].found, "-1")
	}

	// Excess threads (257) -> out of range.
	hi_src := `[workspace]
include = ["src/**"]
ignore = []
respect_gitignore = true
threads = 257
`
	cfg_hi, st_hi := parse_and_validate_bytes("mimir.toml", transmute([]u8)hi_src, alloc)
	defer config_destroy(&cfg_hi)
	testing.expect_value(t, st_hi, Load_Status.Invalid)
	testing.expect_value(t, cfg_hi.diags.error_count, u32(1))
	if len(cfg_hi.diags.items) == 1 {
		testing.expect_value(t, cfg_hi.diags.items[0].code, DIAG_X_CFG_VALUE_OUT_OF_RANGE)
		testing.expect_value(t, cfg_hi.diags.items[0].found, "257")
	}

	// Exact boundary threads = 256 -> valid.
	max_src := `[workspace]
include = ["src/**"]
ignore = []
respect_gitignore = true
threads = 256
`
	cfg_max, st_max := parse_and_validate_bytes("mimir.toml", transmute([]u8)max_src, alloc)
	defer config_destroy(&cfg_max)
	testing.expect_value(t, st_max, Load_Status.Ok)
	testing.expect_value(t, cfg_max.workspace.threads, 256)

	// Type mismatches across sections.
	bad_types := `[workspace]
include = "src/**"
ignore = [123]
respect_gitignore = "yes"
threads = "4"

[check]
tsconfig = 42
lib_dir = true
svelte = "true"
astro = 0
jsx = []
skip_lib_check = 1
warnings_as_errors = "no"
`
	cfg_bad, st_bad := parse_and_validate_bytes("mimir.toml", transmute([]u8)bad_types, alloc)
	defer config_destroy(&cfg_bad)
	testing.expect_value(t, st_bad, Load_Status.Invalid)
	testing.expect_value(t, cfg_bad.diags.error_count, u32(11))
	for d in cfg_bad.diags.items {
		testing.expect_value(t, d.code, DIAG_X_CFG_TYPE_MISMATCH)
	}
}

@(test)
test_glob_syntax_validation :: proc(t: ^testing.T) {
	alloc := context.allocator

	// Direct syntax checks for edge cases.
	valid_globs := [?]string{
		"src/**",
		"**/*.{ts,tsx,svelte,astro}",
		"src/[a-z]*.ts",
		"src/[!a-z]*.ts",
		"src/[-a].ts",
		"src/[a-].ts",
		"{{{{ok}}}}",
		`src/foo\]bar`,
	}
	for g in valid_globs {
		ok, reason := _validate_glob_syntax(g)
		testing.expectf(t, ok, "expected glob %q to be valid, got error: %s", g, reason)
	}

	invalid_globs := [?]string{
		"",
		"[unclosed",
		"unmatched]",
		"{a,b",
		"a,b}",
		"[z-a]",
		"[!z-a]",
		"[]",
		"{{{{{too_deep}}}}}",
		`trailing\`,
	}
	for g in invalid_globs {
		ok, _ := _validate_glob_syntax(g)
		testing.expectf(t, !ok, "expected glob %q to be rejected", g)
	}

	// End-to-end config diagnostic verification for invalid globs.
	src := `[workspace]
include = ["[unclosed", "{a,b", "[z-a]"]
ignore = []
respect_gitignore = true
threads = 0
`
	cfg, status := parse_and_validate_bytes("mimir.toml", transmute([]u8)src, alloc)
	defer config_destroy(&cfg)
	testing.expect_value(t, status, Load_Status.Invalid)
	testing.expect_value(t, cfg.diags.error_count, u32(3))
	for d in cfg.diags.items {
		testing.expect_value(t, d.code, DIAG_X_CFG_INVALID_GLOB)
	}
}

@(test)
test_overrides_validation :: proc(t: ^testing.T) {
	alloc := context.allocator
	src := `[workspace]
include = ["src/**"]
ignore = []
respect_gitignore = true
threads = 0

[[overrides]]
files = []

[[overrides]]
files = ["src/**"]
filez = ["extra/**"]
[overrides.check]
tsconfig = "other.json"
astor = false
`
	cfg, status := parse_and_validate_bytes("mimir.toml", transmute([]u8)src, alloc)
	defer config_destroy(&cfg)

	testing.expect_value(t, status, Load_Status.Invalid)
	testing.expect_value(t, cfg.diags.error_count, u32(4))

	saw_empty_files := false
	saw_filez_fix := false
	saw_tsconfig_disallowed := false
	saw_astro_fix := false

	for &d in cfg.diags.items {
		if d.code == DIAG_X_CFG_INVALID_OVERRIDE && d.found == "[]" {
			saw_empty_files = true
		} else if d.code == DIAG_X_CFG_UNKNOWN_KEY && d.found == "filez" {
			saw_filez_fix = true
			testing.expect_value(t, diag.diag_fix_count(&d), 1)
			testing.expect_value(t, diag.diag_fix_edits(&d)[0].replacement, "files")
		} else if d.code == DIAG_X_CFG_INVALID_OVERRIDE && d.found == "tsconfig" {
			saw_tsconfig_disallowed = true
		} else if d.code == DIAG_X_CFG_UNKNOWN_KEY && d.found == "astor" {
			saw_astro_fix = true
			testing.expect_value(t, diag.diag_fix_count(&d), 1)
			testing.expect_value(t, diag.diag_fix_edits(&d)[0].replacement, "astro")
		}
	}

	testing.expect(t, saw_empty_files)
	testing.expect(t, saw_filez_fix)
	testing.expect(t, saw_tsconfig_disallowed)
	testing.expect(t, saw_astro_fix)
}

@(test)
test_toml_syntax_error_and_format_integration :: proc(t: ^testing.T) {
	alloc := context.allocator
	broken := "[workspace\nthreads = 0\n"
	cfg, status := parse_and_validate_bytes("mimir.toml", transmute([]u8)broken, alloc)
	defer config_destroy(&cfg)

	testing.expect_value(t, status, Load_Status.Invalid)
	testing.expect(t, !cfg.valid)
	testing.expect(t, cfg.diags.error_count > 0)
	for d in cfg.diags.items {
		testing.expect_value(t, d.source_id, CONFIG_SOURCE_ID)
	}

	// Verify CLI diagnostic rendering against cfg.sf works seamlessly.
	sb: strings.Builder
	strings.builder_init(&sb, alloc)
	defer strings.builder_destroy(&sb)
	fmt_err := diag.format_bag_compact(strings.to_writer(&sb), &cfg.diags, &cfg.sf)
	testing.expect_value(t, fmt_err, io.Error.None)
	rendered := strings.to_string(sb)
	testing.expect(t, strings.contains(rendered, "mimir.toml:1:"), "formatted diagnostic must contain file:line")
}

@(test)
test_max_config_file_bytes_guard :: proc(t: ^testing.T) {
	alloc := context.allocator
	oversized, err := make([]u8, MAX_CONFIG_FILE_BYTES + 1, alloc)
	testing.expect_value(t, err, nil)
	defer delete(oversized, alloc)

	cfg, status := parse_and_validate_bytes("mimir.toml", oversized, alloc)
	defer config_destroy(&cfg)

	testing.expect_value(t, status, Load_Status.Too_Large)
	testing.expect(t, !cfg.valid)
	testing.expect_value(t, cfg.diags.error_count, u32(1))
	if len(cfg.diags.items) == 1 {
		testing.expect_value(t, cfg.diags.items[0].code, DIAG_X_CFG_TOO_LARGE)
	}
}

@(test)
test_discover_config_and_git_boundary :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp_root, tmp_err := os.make_directory_temp("", "mimir-cfg-disc-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	// Layout:
	//   <tmp>/mimir.toml                 (outer config above repos)
	//   <tmp>/repo_no_cfg/.git/          (git dir boundary)
	//   <tmp>/repo_no_cfg/sub/deep/
	//   <tmp>/worktree_no_cfg/.git       (git file boundary)
	//   <tmp>/worktree_no_cfg/sub/
	//   <tmp>/repo_with_cfg/.git/
	//   <tmp>/repo_with_cfg/mimir.toml
	//   <tmp>/repo_with_cfg/a/b/
	outer_cfg, _ := os.join_path({tmp_root, CONFIG_FILENAME}, alloc)
	defer delete(outer_cfg, alloc)
	testing.expect_value(t, os.write_entire_file(outer_cfg, VALID_WORKSPACE_ONLY), nil)

	repo_no_cfg_git, _ := os.join_path({tmp_root, "repo_no_cfg", ".git"}, alloc)
	defer delete(repo_no_cfg_git, alloc)
	testing.expect_value(t, os.make_directory_all(repo_no_cfg_git), nil)

	repo_no_cfg_deep, _ := os.join_path({tmp_root, "repo_no_cfg", "sub", "deep"}, alloc)
	defer delete(repo_no_cfg_deep, alloc)
	testing.expect_value(t, os.make_directory_all(repo_no_cfg_deep), nil)

	wt_sub, _ := os.join_path({tmp_root, "worktree_no_cfg", "sub"}, alloc)
	defer delete(wt_sub, alloc)
	testing.expect_value(t, os.make_directory_all(wt_sub), nil)
	wt_git_file, _ := os.join_path({tmp_root, "worktree_no_cfg", ".git"}, alloc)
	defer delete(wt_git_file, alloc)
	testing.expect_value(t, os.write_entire_file(wt_git_file, "gitdir: /tmp/fake\n"), nil)

	repo_with_cfg_root, _ := os.join_path({tmp_root, "repo_with_cfg"}, alloc)
	defer delete(repo_with_cfg_root, alloc)
	repo_with_cfg_git, _ := os.join_path({repo_with_cfg_root, ".git"}, alloc)
	defer delete(repo_with_cfg_git, alloc)
	testing.expect_value(t, os.make_directory_all(repo_with_cfg_git), nil)
	repo_with_cfg_deep, _ := os.join_path({repo_with_cfg_root, "a", "b"}, alloc)
	defer delete(repo_with_cfg_deep, alloc)
	testing.expect_value(t, os.make_directory_all(repo_with_cfg_deep), nil)
	repo_with_cfg_toml, _ := os.join_path({repo_with_cfg_root, CONFIG_FILENAME}, alloc)
	defer delete(repo_with_cfg_toml, alloc)
	testing.expect_value(t, os.write_entire_file(repo_with_cfg_toml, VALID_WORKSPACE_ONLY), nil)

	// 1. Discovers mimir.toml in ancestor directory inside the same git repo.
	found_path, found := discover_config(repo_with_cfg_deep, alloc)
	defer if found {
		delete(found_path, alloc)
	}
	testing.expect(t, found, "must find mimir.toml in parent directory")
	if found {
		expected_abs, _ := os.get_absolute_path(repo_with_cfg_toml, alloc)
		defer delete(expected_abs, alloc)
		testing.expect_value(t, found_path, expected_abs)
	}

	// 2. Stops at .git directory boundary — MUST NOT walk up to <tmp>/mimir.toml!
	leaked_path, leaked := discover_config(repo_no_cfg_deep, alloc)
	defer if leaked {
		delete(leaked_path, alloc)
	}
	testing.expect(t, !leaked, "discover_config must stop at .git directory boundary")

	// 3. Stops at .git file boundary (worktree/submodule) — MUST NOT walk up to <tmp>/mimir.toml!
	wt_leaked_path, wt_leaked := discover_config(wt_sub, alloc)
	defer if wt_leaked {
		delete(wt_leaked_path, alloc)
	}
	testing.expect(t, !wt_leaked, "discover_config must stop at .git file boundary")

	// 4. load_config_discover fails fast (.Not_Found) with DIAG_X_CFG_NOT_FOUND when missing.
	missing_cfg, missing_status := load_config_discover(repo_no_cfg_deep, "", alloc)
	defer config_destroy(&missing_cfg)
	testing.expect_value(t, missing_status, Load_Status.Not_Found)
	testing.expect(t, !missing_cfg.valid)
	testing.expect_value(t, missing_cfg.diags.error_count, u32(1))
	if len(missing_cfg.diags.items) == 1 {
		testing.expect_value(t, missing_cfg.diags.items[0].code, DIAG_X_CFG_NOT_FOUND)
	}

	// 5. Explicit --config path bypasses discovery and loads directly.
	explicit_cfg, explicit_status := load_config_discover(repo_no_cfg_deep, repo_with_cfg_toml, alloc)
	defer config_destroy(&explicit_cfg)
	testing.expect_value(t, explicit_status, Load_Status.Ok)
	testing.expect(t, explicit_cfg.valid)
	expected_root, _ := os.get_absolute_path(repo_with_cfg_root, alloc)
	defer delete(expected_root, alloc)
	testing.expect_value(t, explicit_cfg.project_root, expected_root)

	// 6. Explicit --config to non-existent file fails fast (.Not_Found).
	nonexistent, _ := os.join_path({tmp_root, "does-not-exist.toml"}, alloc)
	defer delete(nonexistent, alloc)
	nf_cfg, nf_status := load_config_discover(repo_with_cfg_root, nonexistent, alloc)
	defer config_destroy(&nf_cfg)
	testing.expect_value(t, nf_status, Load_Status.Not_Found)
}

@(test)
test_init_project_workflow :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp_root, tmp_err := os.make_directory_temp("", "mimir-cfg-init-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	tpl_v1, _ := os.join_path({tmp_root, "tpl_v1.toml"}, alloc)
	defer delete(tpl_v1, alloc)
	tpl_v1_content := "# user custom template comment\n" + VALID_WORKSPACE_ONLY
	testing.expect_value(t, os.write_entire_file(tpl_v1, tpl_v1_content), nil)

	tpl_v2, _ := os.join_path({tmp_root, "tpl_v2.toml"}, alloc)
	defer delete(tpl_v2, alloc)
	testing.expect_value(t, os.write_entire_file(tpl_v2, VALID_FULL_CONFIG), nil)

	tpl_invalid, _ := os.join_path({tmp_root, "tpl_invalid.toml"}, alloc)
	defer delete(tpl_invalid, alloc)
	testing.expect_value(t, os.write_entire_file(tpl_invalid, "[workspace]\nbogus_key = 1\n"), nil)

	proj_ok, _ := os.join_path({tmp_root, "proj_ok"}, alloc)
	defer delete(proj_ok, alloc)
	testing.expect_value(t, os.make_directory(proj_ok), nil)

	// 1. Fresh init copies template verbatim and creates .mimir/ with NO .gitignore inside.
	r1 := init_project(proj_ok, tpl_v1, force = false, allocator = alloc)
	defer init_result_destroy(&r1)
	testing.expect_value(t, r1.status, Init_Status.Ok)
	testing.expect(t, os.is_file(r1.config_path))
	testing.expect(t, os.is_directory(r1.mimir_dir))

	copied_bytes, read_err := os.read_entire_file(r1.config_path, alloc)
	testing.expect_value(t, read_err, nil)
	defer delete(copied_bytes, alloc)
	testing.expect_value(t, string(copied_bytes), tpl_v1_content)

	mimir_gitignore, _ := os.join_path({r1.mimir_dir, ".gitignore"}, alloc)
	defer delete(mimir_gitignore, alloc)
	testing.expect(t, !os.exists(mimir_gitignore), ".mimir/ MUST NOT contain a .gitignore")

	// 2. Re-init without force fails fast with .Config_Already_Exists and leaves file untouched.
	r2 := init_project(proj_ok, tpl_v2, force = false, allocator = alloc)
	defer init_result_destroy(&r2)
	testing.expect_value(t, r2.status, Init_Status.Config_Already_Exists)
	after_r2, _ := os.read_entire_file(r1.config_path, alloc)
	defer delete(after_r2, alloc)
	testing.expect_value(t, string(after_r2), tpl_v1_content)

	// 3. Re-init with force=true overwrites verbatim.
	r3 := init_project(proj_ok, tpl_v2, force = true, allocator = alloc)
	defer init_result_destroy(&r3)
	testing.expect_value(t, r3.status, Init_Status.Ok)
	after_r3, _ := os.read_entire_file(r3.config_path, alloc)
	defer delete(after_r3, alloc)
	testing.expect_value(t, string(after_r3), VALID_FULL_CONFIG)

	// 4. Missing template fails fast without touching target dir.
	proj_missing, _ := os.join_path({tmp_root, "proj_missing"}, alloc)
	defer delete(proj_missing, alloc)
	testing.expect_value(t, os.make_directory(proj_missing), nil)
	missing_tpl, _ := os.join_path({tmp_root, "no_such_tpl.toml"}, alloc)
	defer delete(missing_tpl, alloc)

	r4 := init_project(proj_missing, missing_tpl, force = false, allocator = alloc)
	defer init_result_destroy(&r4)
	testing.expect_value(t, r4.status, Init_Status.Template_Not_Found)
	testing.expect(t, !os.exists(r4.config_path))
	testing.expect(t, !os.exists(r4.mimir_dir))

	// 5. Invalid template fails fast with diagnostics and does NOT write mimir.toml or .mimir/.
	proj_invalid, _ := os.join_path({tmp_root, "proj_invalid"}, alloc)
	defer delete(proj_invalid, alloc)
	testing.expect_value(t, os.make_directory(proj_invalid), nil)

	r5 := init_project(proj_invalid, tpl_invalid, force = false, allocator = alloc)
	defer init_result_destroy(&r5)
	testing.expect_value(t, r5.status, Init_Status.Template_Invalid)
	testing.expect(t, r5.template_cfg.diags.error_count > 0, "invalid template must report diagnostics")
	testing.expect(t, !os.exists(r5.config_path), "invalid template must NOT write mimir.toml")
	testing.expect(t, !os.exists(r5.mimir_dir), "invalid template must NOT create .mimir/")
}

@(test)
test_default_template_path :: proc(t: ^testing.T) {
	alloc := context.allocator
	path, ok := default_template_path(alloc)
	defer if ok {
		delete(path, alloc)
	}
	if ok {
		testing.expect(t, strings.has_suffix(path, "mimir.toml"))
		testing.expect(t, strings.contains(path, "mimir"))
	}
}

@(test)
test_write_schema :: proc(t: ^testing.T) {
	alloc := context.allocator

	// Registry lookup & diagnostic code range guard.
	ws_spec, ws_found := find_section_spec("workspace")
	testing.expect(t, ws_found && ws_spec != nil && ws_spec.required && !ws_spec.allow_in_override)
	chk_spec, chk_found := find_section_spec("check")
	testing.expect(t, chk_found && chk_spec != nil && !chk_spec.required && chk_spec.allow_in_override)
	fmt_spec, fmt_found := find_section_spec("fmt")
	testing.expect(t, fmt_found && fmt_spec != nil && !fmt_spec.required && fmt_spec.allow_in_override)
	_, missing_found := find_section_spec("nonexistent")
	testing.expect(t, !missing_found)
	testing.expect(t, is_config_diag_code(DIAG_X_CFG_NOT_FOUND))
	testing.expect(t, !is_config_diag_code(diag.DIAG_X_ENGINE_OOM))

	// Full schema output.
	sb_all: strings.Builder
	strings.builder_init(&sb_all, alloc)
	defer strings.builder_destroy(&sb_all)
	ok_all, err_all := write_schema(strings.to_writer(&sb_all))
	testing.expect(t, ok_all)
	testing.expect(t, err_all == .None)
	all_text := strings.to_string(sb_all)
	testing.expect(t, strings.contains(all_text, "[workspace]"))
	testing.expect(t, strings.contains(all_text, "[check]"))
	testing.expect(t, strings.contains(all_text, "[fmt]"))
	testing.expect(t, strings.contains(all_text, "[[overrides]]"))
	testing.expect(t, strings.contains(all_text, "fmt: table (optional) - override fields from [fmt]"))
	testing.expect(t, len(all_text) < 2200, "full schema must remain compact (< 600 tokens)")

	// Single section "workspace".
	sb_ws: strings.Builder
	strings.builder_init(&sb_ws, alloc)
	defer strings.builder_destroy(&sb_ws)
	ok_ws, err_ws := write_schema(strings.to_writer(&sb_ws), "workspace")
	testing.expect(t, ok_ws)
	testing.expect(t, err_ws == .None)
	ws_text := strings.to_string(sb_ws)
	testing.expect(t, strings.contains(ws_text, "[workspace]"))
	testing.expect(t, !strings.contains(ws_text, "[check]"))
	testing.expect(t, !strings.contains(ws_text, "[fmt]"))

	// Single section "check".
	sb_chk: strings.Builder
	strings.builder_init(&sb_chk, alloc)
	defer strings.builder_destroy(&sb_chk)
	ok_chk, err_chk := write_schema(strings.to_writer(&sb_chk), "check")
	testing.expect(t, ok_chk)
	testing.expect(t, err_chk == .None)
	chk_text := strings.to_string(sb_chk)
	testing.expect(t, strings.contains(chk_text, "[check]"))
	testing.expect(t, !strings.contains(chk_text, "[workspace]"))
	testing.expect(t, !strings.contains(chk_text, "[fmt]"))

	// Single section "fmt".
	sb_fmt: strings.Builder
	strings.builder_init(&sb_fmt, alloc)
	defer strings.builder_destroy(&sb_fmt)
	ok_fmt, err_fmt := write_schema(strings.to_writer(&sb_fmt), "fmt")
	testing.expect(t, ok_fmt)
	testing.expect(t, err_fmt == .None)
	fmt_text := strings.to_string(sb_fmt)
	testing.expect(t, strings.contains(fmt_text, "[fmt] (optional, overridable) - Multi-language code formatter"))
	testing.expect(t, strings.contains(fmt_text, "line_width: int[40..200] (required, override) - maximum line width before wrapping"))
	testing.expect(t, strings.contains(fmt_text, `indent_style: "space"|"tab" (required, override) - indentation character style`))
	testing.expect(t, strings.contains(fmt_text, "indent_width: int[1..8] (required, override) - spaces per indent level (or tab display width)"))
	testing.expect(t, strings.contains(fmt_text, `quotes: "double"|"single" (required, override) - preferred string quote style`))
	testing.expect(t, strings.contains(fmt_text, `semicolons: "always"|"as_needed" (required, override) - JS/TS statement semicolon policy`))
	testing.expect(t, strings.contains(fmt_text, `trailing_commas: "all"|"none" (required, override) - multi-line trailing comma policy`))
	testing.expect(t, strings.contains(fmt_text, `html_whitespace: "css"|"strict"|"ignore" (required, override) - HTML/Svelte/Astro whitespace sensitivity mode`))
	testing.expect(t, !strings.contains(fmt_text, "[workspace]"))
	testing.expect(t, !strings.contains(fmt_text, "[check]"))

	// Single section "overrides".
	sb_ovr: strings.Builder
	strings.builder_init(&sb_ovr, alloc)
	defer strings.builder_destroy(&sb_ovr)
	ok_ovr, err_ovr := write_schema(strings.to_writer(&sb_ovr), "overrides")
	testing.expect(t, ok_ovr)
	testing.expect(t, err_ovr == .None)
	ovr_text := strings.to_string(sb_ovr)
	testing.expect(t, strings.contains(ovr_text, "[[overrides]]"))
	testing.expect(t, strings.contains(ovr_text, "check: table (optional) - override fields from [check]"))
	testing.expect(t, strings.contains(ovr_text, "fmt: table (optional) - override fields from [fmt]"))

	// Unknown section returns ok = false and writes nothing.
	sb_unk: strings.Builder
	strings.builder_init(&sb_unk, alloc)
	defer strings.builder_destroy(&sb_unk)
	ok_unk, err_unk := write_schema(strings.to_writer(&sb_unk), "unknown_section")
	testing.expect(t, !ok_unk)
	testing.expect(t, err_unk == .None)
	testing.expect_value(t, len(strings.to_string(sb_unk)), 0)
}

@(test)
test_fmt_opt_in_with_and_without_check :: proc(t: ^testing.T) {
	alloc := context.allocator

	// 1. [workspace] + [fmt] without [check] (min boundaries + alternate enum variants).
	src_no_check := `[workspace]
include = ["src/**"]
ignore = [".git/**"]
respect_gitignore = true
threads = 0

[fmt]
line_width = 40
indent_style = "tab"
indent_width = 1
quotes = "single"
semicolons = "as_needed"
trailing_commas = "none"
html_whitespace = "strict"
`
	cfg1, st1 := parse_and_validate_bytes("mimir.toml", transmute([]u8)src_no_check, alloc)
	defer config_destroy(&cfg1)
	testing.expect_value(t, st1, Load_Status.Ok)
	testing.expect(t, cfg1.valid)
	testing.expect(t, cfg1.has_workspace)
	testing.expect(t, !cfg1.has_check)
	testing.expect(t, cfg1.has_fmt)
	testing.expect_value(t, cfg1.fmt.line_width, 40)
	testing.expect_value(t, cfg1.fmt.indent_style, Fmt_Indent_Style.Tab)
	testing.expect_value(t, cfg1.fmt.indent_width, 1)
	testing.expect_value(t, cfg1.fmt.quotes, Fmt_Quote_Style.Single)
	testing.expect_value(t, cfg1.fmt.semicolons, Fmt_Semicolon_Style.As_Needed)
	testing.expect_value(t, cfg1.fmt.trailing_commas, Fmt_Trailing_Comma_Style.None)
	testing.expect_value(t, cfg1.fmt.html_whitespace, Fmt_Html_Whitespace.Strict)

	// 2. [workspace] + [check] + [fmt] (max boundaries + html_whitespace = "ignore").
	src_with_check := `[workspace]
include = ["src/**"]
ignore = []
respect_gitignore = false
threads = 4

[check]
tsconfig = "tsconfig.json"
svelte = false
astro = false
jsx = true
skip_lib_check = true
warnings_as_errors = false

[fmt]
line_width = 200
indent_style = "space"
indent_width = 8
quotes = "double"
semicolons = "always"
trailing_commas = "all"
html_whitespace = "ignore"
`
	cfg2, st2 := parse_and_validate_bytes("mimir.toml", transmute([]u8)src_with_check, alloc)
	defer config_destroy(&cfg2)
	testing.expect_value(t, st2, Load_Status.Ok)
	testing.expect(t, cfg2.valid)
	testing.expect(t, cfg2.has_workspace)
	testing.expect(t, cfg2.has_check)
	testing.expect(t, cfg2.has_fmt)
	testing.expect_value(t, cfg2.fmt.line_width, 200)
	testing.expect_value(t, cfg2.fmt.indent_style, Fmt_Indent_Style.Space)
	testing.expect_value(t, cfg2.fmt.indent_width, 8)
	testing.expect_value(t, cfg2.fmt.quotes, Fmt_Quote_Style.Double)
	testing.expect_value(t, cfg2.fmt.semicolons, Fmt_Semicolon_Style.Always)
	testing.expect_value(t, cfg2.fmt.trailing_commas, Fmt_Trailing_Comma_Style.All)
	testing.expect_value(t, cfg2.fmt.html_whitespace, Fmt_Html_Whitespace.Ignore)
}

@(test)
test_fmt_missing_keys_and_type_mismatches :: proc(t: ^testing.T) {
	alloc := context.allocator

	// 1. Empty [fmt] must report all 7 required keys missing.
	empty_fmt := VALID_WORKSPACE_ONLY + "\n[fmt]\n"
	cfg_missing, st_missing := parse_and_validate_bytes("mimir.toml", transmute([]u8)empty_fmt, alloc)
	defer config_destroy(&cfg_missing)
	testing.expect_value(t, st_missing, Load_Status.Invalid)
	testing.expect(t, !cfg_missing.valid)
	testing.expect_value(t, cfg_missing.diags.error_count, u32(7))

	expected_keys := [7]string{
		"line_width",
		"indent_style",
		"indent_width",
		"quotes",
		"semicolons",
		"trailing_commas",
		"html_whitespace",
	}
	seen_missing := [7]bool{}
	for d in cfg_missing.diags.items {
		testing.expect_value(t, d.code, DIAG_X_CFG_MISSING_KEY)
		for key, idx in expected_keys {
			if d.expected == key {
				seen_missing[idx] = true
			}
		}
	}
	for ok_key, idx in seen_missing {
		testing.expectf(t, ok_key, "expected missing key diagnostic for fmt.%s", expected_keys[idx])
	}

	// 2. Non-table top-level [fmt] -> DIAG_X_CFG_TYPE_MISMATCH.
	non_table := "fmt = true\n\n" + VALID_WORKSPACE_ONLY
	cfg_nt, st_nt := parse_and_validate_bytes("mimir.toml", transmute([]u8)non_table, alloc)
	defer config_destroy(&cfg_nt)
	testing.expect_value(t, st_nt, Load_Status.Invalid)
	testing.expect_value(t, cfg_nt.diags.error_count, u32(1))
	if len(cfg_nt.diags.items) == 1 {
		testing.expect_value(t, cfg_nt.diags.items[0].code, DIAG_X_CFG_TYPE_MISMATCH)
	}

	// 3. Wrong types on all 7 [fmt] keys -> 7 DIAG_X_CFG_TYPE_MISMATCH.
	bad_types := VALID_WORKSPACE_ONLY + `
[fmt]
line_width = "100"
indent_style = 2
indent_width = true
quotes = 1
semicolons = false
trailing_commas = []
html_whitespace = 0
`
	cfg_bt, st_bt := parse_and_validate_bytes("mimir.toml", transmute([]u8)bad_types, alloc)
	defer config_destroy(&cfg_bt)
	testing.expect_value(t, st_bt, Load_Status.Invalid)
	testing.expect_value(t, cfg_bt.diags.error_count, u32(7))
	for d in cfg_bt.diags.items {
		testing.expect_value(t, d.code, DIAG_X_CFG_TYPE_MISMATCH)
	}
}

@(test)
test_fmt_bounds_unknown_keys_and_enum_levenshtein :: proc(t: ^testing.T) {
	alloc := context.allocator

	// 1. Out-of-range numeric bounds (below min & above max).
	low_src := VALID_WORKSPACE_ONLY + `
[fmt]
line_width = 39
indent_style = "space"
indent_width = 0
quotes = "double"
semicolons = "always"
trailing_commas = "all"
html_whitespace = "css"
`
	cfg_low, st_low := parse_and_validate_bytes("mimir.toml", transmute([]u8)low_src, alloc)
	defer config_destroy(&cfg_low)
	testing.expect_value(t, st_low, Load_Status.Invalid)
	testing.expect_value(t, cfg_low.diags.error_count, u32(2))
	for d in cfg_low.diags.items {
		testing.expect_value(t, d.code, DIAG_X_CFG_VALUE_OUT_OF_RANGE)
	}

	hi_src := VALID_WORKSPACE_ONLY + `
[fmt]
line_width = 201
indent_style = "space"
indent_width = 9
quotes = "double"
semicolons = "always"
trailing_commas = "all"
html_whitespace = "css"
`
	cfg_hi, st_hi := parse_and_validate_bytes("mimir.toml", transmute([]u8)hi_src, alloc)
	defer config_destroy(&cfg_hi)
	testing.expect_value(t, st_hi, Load_Status.Invalid)
	testing.expect_value(t, cfg_hi.diags.error_count, u32(2))
	for d in cfg_hi.diags.items {
		testing.expect_value(t, d.code, DIAG_X_CFG_VALUE_OUT_OF_RANGE)
	}

	// 2. Unknown section typo [fnt], unknown [fmt] key typo + unrelated key, and invalid enums with/without Levenshtein fixes.
	typo_src := VALID_WORKSPACE_ONLY + `
[fnt]
line_width = 80

[fmt]
line_width = 100
line_widht = 80
completely_unknown_key = 1
indent_style = "spce"
indent_width = 2
quotes = "singel"
semicolons = "alwayz"
trailing_commas = "non"
html_whitespace = "stric"
`
	cfg_typo, st_typo := parse_and_validate_bytes("mimir.toml", transmute([]u8)typo_src, alloc)
	defer config_destroy(&cfg_typo)
	testing.expect_value(t, st_typo, Load_Status.Invalid)
	// 1 unknown section + 2 unknown keys + 5 invalid enums = 8 errors
	testing.expect_value(t, cfg_typo.diags.error_count, u32(8))

	saw_section := false
	saw_key_fix := false
	saw_key_nofix := false
	saw_space_fix := false
	saw_single_fix := false
	saw_always_fix := false
	saw_none_fix := false
	saw_strict_fix := false

	for &d in cfg_typo.diags.items {
		sliced, slice_ok := source.slice(&cfg_typo.sf, d.span)
		testing.expect(t, slice_ok)

		switch d.found {
		case "fnt":
			saw_section = true
			testing.expect_value(t, d.code, DIAG_X_CFG_UNKNOWN_SECTION)
			testing.expect_value(t, diag.diag_fix_count(&d), 1)
			testing.expect_value(t, diag.diag_fix_edits(&d)[0].replacement, "fmt")

		case "line_widht":
			saw_key_fix = true
			testing.expect_value(t, d.code, DIAG_X_CFG_UNKNOWN_KEY)
			testing.expect_value(t, sliced, "line_widht")
			testing.expect_value(t, diag.diag_fix_count(&d), 1)
			testing.expect_value(t, diag.diag_fix_edits(&d)[0].replacement, "line_width")

		case "completely_unknown_key":
			saw_key_nofix = true
			testing.expect_value(t, d.code, DIAG_X_CFG_UNKNOWN_KEY)
			testing.expect_value(t, diag.diag_fix_count(&d), 0)

		case "spce":
			saw_space_fix = true
			testing.expect_value(t, d.code, DIAG_X_CFG_VALUE_OUT_OF_RANGE)
			testing.expect_value(t, d.expected, `"space"|"tab"`)
			testing.expect_value(t, sliced, `"spce"`)
			testing.expect_value(t, diag.diag_fix_count(&d), 1)
			edits := diag.diag_fix_edits(&d)
			testing.expect_value(t, edits[0].span, d.span)
			testing.expect_value(t, edits[0].replacement, `"space"`)

		case "singel":
			saw_single_fix = true
			testing.expect_value(t, d.code, DIAG_X_CFG_VALUE_OUT_OF_RANGE)
			testing.expect_value(t, d.expected, `"double"|"single"`)
			testing.expect_value(t, sliced, `"singel"`)
			testing.expect_value(t, diag.diag_fix_count(&d), 1)
			testing.expect_value(t, diag.diag_fix_edits(&d)[0].replacement, `"single"`)

		case "alwayz":
			saw_always_fix = true
			testing.expect_value(t, d.code, DIAG_X_CFG_VALUE_OUT_OF_RANGE)
			testing.expect_value(t, d.expected, `"always"|"as_needed"`)
			testing.expect_value(t, sliced, `"alwayz"`)
			testing.expect_value(t, diag.diag_fix_count(&d), 1)
			testing.expect_value(t, diag.diag_fix_edits(&d)[0].replacement, `"always"`)

		case "non":
			saw_none_fix = true
			testing.expect_value(t, d.code, DIAG_X_CFG_VALUE_OUT_OF_RANGE)
			testing.expect_value(t, d.expected, `"all"|"none"`)
			testing.expect_value(t, sliced, `"non"`)
			testing.expect_value(t, diag.diag_fix_count(&d), 1)
			testing.expect_value(t, diag.diag_fix_edits(&d)[0].replacement, `"none"`)

		case "stric":
			saw_strict_fix = true
			testing.expect_value(t, d.code, DIAG_X_CFG_VALUE_OUT_OF_RANGE)
			testing.expect_value(t, d.expected, `"css"|"strict"|"ignore"`)
			testing.expect_value(t, sliced, `"stric"`)
			testing.expect_value(t, diag.diag_fix_count(&d), 1)
			testing.expect_value(t, diag.diag_fix_edits(&d)[0].replacement, `"strict"`)
		}
	}

	testing.expect(t, saw_section)
	testing.expect(t, saw_key_fix)
	testing.expect(t, saw_key_nofix)
	testing.expect(t, saw_space_fix)
	testing.expect(t, saw_single_fix)
	testing.expect(t, saw_always_fix)
	testing.expect(t, saw_none_fix)
	testing.expect(t, saw_strict_fix)

	// 3. Invalid enum far from valid values -> no Fix_Edit emitted.
	far_src := VALID_WORKSPACE_ONLY + `
[fmt]
line_width = 100
indent_style = "completely_unrelated"
indent_width = 2
quotes = "double"
semicolons = "always"
trailing_commas = "all"
html_whitespace = "css"
`
	cfg_far, st_far := parse_and_validate_bytes("mimir.toml", transmute([]u8)far_src, alloc)
	defer config_destroy(&cfg_far)
	testing.expect_value(t, st_far, Load_Status.Invalid)
	testing.expect_value(t, cfg_far.diags.error_count, u32(1))
	if len(cfg_far.diags.items) == 1 {
		d := &cfg_far.diags.items[0]
		testing.expect_value(t, d.code, DIAG_X_CFG_VALUE_OUT_OF_RANGE)
		testing.expect_value(t, d.expected, `"space"|"tab"`)
		testing.expect_value(t, d.found, "completely_unrelated")
		testing.expect_value(t, diag.diag_fix_count(d), 0)
	}
}

@(test)
test_overrides_fmt_validation :: proc(t: ^testing.T) {
	alloc := context.allocator

	// 1. Valid partial [overrides.fmt] rules (including combined with [overrides.check]).
	valid_src := VALID_WORKSPACE_ONLY + `
[[overrides]]
files = ["src/**/*.svelte"]
[overrides.check]
svelte = true
[overrides.fmt]
line_width = 120
indent_style = "tab"
quotes = "single"

[[overrides]]
files = ["src/generated/**"]
[overrides.fmt]
indent_width = 4
semicolons = "as_needed"
trailing_commas = "none"
html_whitespace = "ignore"
`
	cfg_ok, st_ok := parse_and_validate_bytes("mimir.toml", transmute([]u8)valid_src, alloc)
	defer config_destroy(&cfg_ok)
	testing.expect_value(t, st_ok, Load_Status.Ok)
	testing.expect(t, cfg_ok.valid)
	testing.expect_value(t, len(cfg_ok.overrides), 2)
	if len(cfg_ok.overrides) == 2 {
		r0 := cfg_ok.overrides[0]
		testing.expect(t, r0.has_check)
		testing.expect(t, r0.has_fmt)
		testing.expect(t, r0.fmt.has_line_width)
		testing.expect_value(t, r0.fmt.line_width, 120)
		testing.expect(t, r0.fmt.has_indent_style)
		testing.expect_value(t, r0.fmt.indent_style, Fmt_Indent_Style.Tab)
		testing.expect(t, !r0.fmt.has_indent_width)
		testing.expect(t, r0.fmt.has_quotes)
		testing.expect_value(t, r0.fmt.quotes, Fmt_Quote_Style.Single)
		testing.expect(t, !r0.fmt.has_semicolons)
		testing.expect(t, !r0.fmt.has_trailing_commas)
		testing.expect(t, !r0.fmt.has_html_whitespace)

		r1 := cfg_ok.overrides[1]
		testing.expect(t, !r1.has_check)
		testing.expect(t, r1.has_fmt)
		testing.expect(t, !r1.fmt.has_line_width)
		testing.expect(t, !r1.fmt.has_indent_style)
		testing.expect(t, r1.fmt.has_indent_width)
		testing.expect_value(t, r1.fmt.indent_width, 4)
		testing.expect(t, !r1.fmt.has_quotes)
		testing.expect(t, r1.fmt.has_semicolons)
		testing.expect_value(t, r1.fmt.semicolons, Fmt_Semicolon_Style.As_Needed)
		testing.expect(t, r1.fmt.has_trailing_commas)
		testing.expect_value(t, r1.fmt.trailing_commas, Fmt_Trailing_Comma_Style.None)
		testing.expect(t, r1.fmt.has_html_whitespace)
		testing.expect_value(t, r1.fmt.html_whitespace, Fmt_Html_Whitespace.Ignore)
	}

	// 2. Invalid [overrides.fmt]: non-table, unknown override key typo, bad range, invalid enum with fix.
	invalid_src := VALID_WORKSPACE_ONLY + `
[[overrides]]
files = ["src/a/**"]
fmt = "nope"

[[overrides]]
files = ["src/b/**"]
fnt = {}
[overrides.fmt]
quots = "single"
line_width = 300
indent_width = 0
html_whitespace = "ignroe"
`
	cfg_bad, st_bad := parse_and_validate_bytes("mimir.toml", transmute([]u8)invalid_src, alloc)
	defer config_destroy(&cfg_bad)
	testing.expect_value(t, st_bad, Load_Status.Invalid)
	testing.expect_value(t, cfg_bad.diags.error_count, u32(6))

	saw_non_table := false
	saw_fnt_fix := false
	saw_quots_fix := false
	saw_lw_oob := false
	saw_iw_oob := false
	saw_ignore_fix := false

	for &d in cfg_bad.diags.items {
		if d.code == DIAG_X_CFG_TYPE_MISMATCH && d.found == "string" {
			saw_non_table = true
		} else if d.code == DIAG_X_CFG_UNKNOWN_KEY && d.found == "fnt" {
			saw_fnt_fix = true
			testing.expect_value(t, diag.diag_fix_count(&d), 1)
			testing.expect_value(t, diag.diag_fix_edits(&d)[0].replacement, "fmt")
		} else if d.code == DIAG_X_CFG_UNKNOWN_KEY && d.found == "quots" {
			saw_quots_fix = true
			testing.expect_value(t, diag.diag_fix_count(&d), 1)
			testing.expect_value(t, diag.diag_fix_edits(&d)[0].replacement, "quotes")
		} else if d.code == DIAG_X_CFG_VALUE_OUT_OF_RANGE && d.found == "300" {
			saw_lw_oob = true
		} else if d.code == DIAG_X_CFG_VALUE_OUT_OF_RANGE && d.found == "0" {
			saw_iw_oob = true
		} else if d.code == DIAG_X_CFG_VALUE_OUT_OF_RANGE && d.found == "ignroe" {
			saw_ignore_fix = true
			testing.expect_value(t, d.expected, `"css"|"strict"|"ignore"`)
			testing.expect_value(t, diag.diag_fix_count(&d), 1)
			testing.expect_value(t, diag.diag_fix_edits(&d)[0].replacement, `"ignore"`)
		}
	}

	testing.expect(t, saw_non_table)
	testing.expect(t, saw_fnt_fix)
	testing.expect(t, saw_quots_fix)
	testing.expect(t, saw_lw_oob)
	testing.expect(t, saw_iw_oob)
	testing.expect(t, saw_ignore_fix)
}
