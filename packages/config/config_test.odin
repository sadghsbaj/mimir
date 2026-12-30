#+vet explicit-allocators
package mimir_config

import "base:runtime"
import "core:io"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import toml "../toml"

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
	testing.expect(t, cfg.has_lint, "template must include [lint]")
	testing.expect(t, cfg.has_map, "template must include explicit [map] defaults")
	testing.expect_value(t, cfg.workspace.cache_dir, DEFAULT_WORKSPACE_CACHE_DIR)
	testing.expect_value(t, cfg.map_cfg.include_locals, false)
	testing.expect_value(t, cfg.map_cfg.max_file_size, DEFAULT_MAP_MAX_FILE_SIZE)
	testing.expect_value(t, len(cfg.map_cfg.test_patterns), 3)
	testing.expect_value(t, len(cfg.map_cfg.entry_points), 0)
	testing.expect(t, cfg.has_test, "template must include explicit [test] defaults")
	def_test := default_test_config()
	testing.expect_value(t, cfg.test.runner, def_test.runner)
	testing.expect_value(t, len(cfg.test.runner_cmd), len(def_test.runner_cmd))
	testing.expect_value(t, len(cfg.test.test_patterns), len(def_test.test_patterns))
	for i in 0 ..< len(def_test.test_patterns) {
		testing.expect_value(t, cfg.test.test_patterns[i], def_test.test_patterns[i])
	}
	testing.expect_value(t, cfg.test.timeout_ms, def_test.timeout_ms)
	testing.expect_value(t, cfg.test.coverage_provider, Test_Coverage_Provider.Mimir_V8)
	testing.expect_value(t, cfg.test.coverage_provider, def_test.coverage_provider)
	testing.expect_value(t, len(cfg.test.setup_files), len(def_test.setup_files))

	testing.expect(t, cfg.test.has_mutate, "template must include explicit [test.mutate] defaults")
	testing.expect_value(t, len(cfg.test.mutate.include), len(def_test.mutate.include))
	for i in 0 ..< len(def_test.mutate.include) {
		testing.expect_value(t, cfg.test.mutate.include[i], def_test.mutate.include[i])
	}
	testing.expect_value(t, len(cfg.test.mutate.exclude), len(def_test.mutate.exclude))
	for i in 0 ..< len(def_test.mutate.exclude) {
		testing.expect_value(t, cfg.test.mutate.exclude[i], def_test.mutate.exclude[i])
	}
	testing.expect_value(t, len(cfg.test.mutate.mutators), len(def_test.mutate.mutators))
	for i in 0 ..< len(def_test.mutate.mutators) {
		testing.expect_value(t, cfg.test.mutate.mutators[i], def_test.mutate.mutators[i])
	}
	testing.expect_value(t, cfg.test.mutate.budget, def_test.mutate.budget)
	testing.expect_value(t, cfg.test.mutate.timeout_ms, def_test.mutate.timeout_ms)
	testing.expect_value(t, cfg.test.mutate.timeout_factor, def_test.mutate.timeout_factor)
	testing.expect_value(t, cfg.test.mutate.workers, def_test.mutate.workers)
	testing.expect_value(t, cfg.test.mutate.type_check, def_test.mutate.type_check)
	testing.expect_value(t, cfg.test.mutate.cache, def_test.mutate.cache)
	testing.expect_value(t, cfg.test.mutate.dry_run_timeout_ms, def_test.mutate.dry_run_timeout_ms)

	testing.expect(t, cfg.test.has_fuzz, "template must include explicit [test.fuzz] defaults")
	testing.expect_value(t, len(cfg.test.fuzz.patterns), len(def_test.fuzz.patterns))
	for i in 0 ..< len(def_test.fuzz.patterns) {
		testing.expect_value(t, cfg.test.fuzz.patterns[i], def_test.fuzz.patterns[i])
	}
	testing.expect_value(t, cfg.test.fuzz.default_time_ms, def_test.fuzz.default_time_ms)
	testing.expect_value(t, cfg.test.fuzz.default_runs, def_test.fuzz.default_runs)
	testing.expect_value(t, cfg.test.fuzz.timeout_ms, def_test.fuzz.timeout_ms)
	testing.expect_value(t, cfg.test.fuzz.allow_throws, def_test.fuzz.allow_throws)
	testing.expect_value(t, cfg.test.fuzz.loader, def_test.fuzz.loader)
	testing.expect_value(t, cfg.test.fuzz.stub_assets, def_test.fuzz.stub_assets)

	testing.expect(t, cfg.test.has_e2e, "template must include explicit [test.e2e] defaults")
	testing.expect_value(t, cfg.test.e2e.dir, def_test.e2e.dir)
	testing.expect_value(t, len(cfg.test.e2e.pattern), len(def_test.e2e.pattern))
	for i in 0 ..< len(def_test.e2e.pattern) {
		testing.expect_value(t, cfg.test.e2e.pattern[i], def_test.e2e.pattern[i])
	}
	testing.expect_value(t, cfg.test.e2e.url, def_test.e2e.url)
	testing.expect_value(t, len(cfg.test.e2e.start_command), len(def_test.e2e.start_command))
	testing.expect_value(t, cfg.test.e2e.cwd, def_test.e2e.cwd)
	testing.expect_value(t, cfg.test.e2e.ready_path, def_test.e2e.ready_path)
	testing.expect_value(t, cfg.test.e2e.ready_contains, def_test.e2e.ready_contains)
	testing.expect_value(t, cfg.test.e2e.ready_url_pattern, def_test.e2e.ready_url_pattern)
	testing.expect_value(t, cfg.test.e2e.ready_timeout_ms, def_test.e2e.ready_timeout_ms)
	testing.expect_value(t, cfg.test.e2e.reuse_existing_server, false)
	testing.expect_value(t, cfg.test.e2e.reuse_existing_server, def_test.e2e.reuse_existing_server)
	testing.expect_value(t, cfg.test.e2e.browser, def_test.e2e.browser)
	testing.expect_value(t, cfg.test.e2e.headless, def_test.e2e.headless)
	testing.expect_value(t, cfg.test.e2e.no_sandbox, def_test.e2e.no_sandbox)
	testing.expect_value(t, cfg.test.e2e.viewport, def_test.e2e.viewport)
	testing.expect_value(t, cfg.test.e2e.testid_attr, def_test.e2e.testid_attr)
	testing.expect_value(t, cfg.test.e2e.action_timeout_ms, def_test.e2e.action_timeout_ms)
	testing.expect_value(t, cfg.test.e2e.expect_timeout_ms, def_test.e2e.expect_timeout_ms)
	testing.expect_value(t, cfg.test.e2e.navigation_timeout_ms, def_test.e2e.navigation_timeout_ms)
	testing.expect_value(t, cfg.test.e2e.launch_timeout_ms, def_test.e2e.launch_timeout_ms)
	testing.expect_value(t, cfg.test.e2e.fail_on_console_error, def_test.e2e.fail_on_console_error)
	testing.expect_value(t, cfg.test.e2e.fail_on_network_error, def_test.e2e.fail_on_network_error)
	testing.expect_value(t, len(cfg.test.e2e.ignore_console_errors), len(def_test.e2e.ignore_console_errors))
	testing.expect_value(t, len(cfg.test.e2e.ignore_network_urls), len(def_test.e2e.ignore_network_urls))
	testing.expect_value(t, cfg.test.e2e.screenshot_on_failure, def_test.e2e.screenshot_on_failure)
	testing.expect_value(t, cfg.test.e2e.max_runs, def_test.e2e.max_runs)
	testing.expect_value(t, cfg.test.e2e.idle_timeout_s, def_test.e2e.idle_timeout_s)

	// Template must have 0 diff against itself and no-op under merge_config_with_template.
	{
		emb := default_mimir_config_template()
		d_self := compute_config_diff(emb, emb, {}, alloc)
		defer config_diff_destroy(&d_self)
		testing.expect_value(t, d_self.template_status, Managed_Template_Status.Up_To_Date)
		testing.expect_value(t, len(d_self.items), 0)
		testing.expect(t, !config_diff_has_actionable(&d_self))

		m_self := merge_config_with_template("mimir.toml", emb, emb, {}, alloc)
		defer config_merge_result_destroy(&m_self)
		testing.expect_value(t, m_self.status, Config_Merge_Status.No_Changes)
		testing.expect(t, m_self.validated_cfg.valid)
	}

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
	testing.expect_value(t, cfg.fmt.import_order, ".mimir/fmt/import-order.toml")
	testing.expect_value(t, cfg.fmt.css_order, ".mimir/fmt/css-order.toml")

	testing.expect_value(t, cfg.lint.type_aware, true)
	testing.expect_value(t, cfg.lint.typos, true)
	testing.expect_value(t, cfg.lint.unused, true)
	testing.expect_value(t, len(cfg.lint.entry_points), 0)
	testing.expect_value(t, len(cfg.lint.ignore_words), 0)
	testing.expect_value(t, len(cfg.lint.plugins), 0)
	testing.expect_value(t, cfg.lint.warnings_as_errors, false)
	testing.expect_value(t, len(cfg.lint.rules), 0)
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
	testing.expect(t, !cfg.has_lint, "[lint] must be optional opt-in")
	testing.expect(t, !cfg.has_map, "[map] must be optional opt-in")
	testing.expect_value(t, cfg.workspace.cache_dir, DEFAULT_WORKSPACE_CACHE_DIR)
	testing.expect_value(t, cfg.map_cfg.include_locals, false)
	testing.expect_value(t, cfg.map_cfg.max_file_size, DEFAULT_MAP_MAX_FILE_SIZE)
	testing.expect_value(t, len(cfg.map_cfg.test_patterns), 3)
	testing.expect_value(t, len(cfg.map_cfg.entry_points), 0)
	testing.expect(t, !cfg.has_test, "[test] must be optional opt-in")
	testing.expect(t, !cfg.test.has_mutate && !cfg.test.has_fuzz && !cfg.test.has_e2e, "[test.*] subtables must remain optional")
	testing.expect_value(t, cfg.test.runner, Test_Runner.Auto)
	testing.expect_value(t, cfg.test.coverage_provider, Test_Coverage_Provider.Mimir_V8)
	testing.expect_value(t, cfg.test.timeout_ms, DEFAULT_TEST_TIMEOUT_MS)
	testing.expect_value(t, cfg.test.e2e.viewport, DEFAULT_TEST_E2E_VIEWPORT)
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

	// 1. Fresh init writes SHA-256 stamped template and creates .mimir/ with NO .gitignore inside.
	r1 := init_project(proj_ok, tpl_v1, force = false, allocator = alloc)
	defer init_result_destroy(&r1)
	testing.expect_value(t, r1.status, Init_Status.Ok)
	testing.expect(t, os.is_file(r1.config_path))
	testing.expect(t, os.is_directory(r1.mimir_dir))

	copied_bytes, read_err := os.read_entire_file(r1.config_path, alloc)
	testing.expect_value(t, read_err, nil)
	defer delete(copied_bytes, alloc)
	{
		_, body, has_hdr := strip_managed_template_header(string(copied_bytes))
		testing.expect(t, has_hdr, "init_project must stamp mimir.toml with SHA-256 header")
		testing.expect_value(t, body, tpl_v1_content)
		testing.expect_value(t, inspect_managed_template(string(copied_bytes), tpl_v1_content), Managed_Template_Status.Up_To_Date)
	}

	mimir_gitignore, _ := os.join_path({r1.mimir_dir, ".gitignore"}, alloc)
	defer delete(mimir_gitignore, alloc)
	testing.expect(t, !os.exists(mimir_gitignore), ".mimir/ MUST NOT contain a .gitignore")

	// 2. Re-init without force fails fast with .Config_Already_Exists and leaves file untouched.
	r2 := init_project(proj_ok, tpl_v2, force = false, allocator = alloc)
	defer init_result_destroy(&r2)
	testing.expect_value(t, r2.status, Init_Status.Config_Already_Exists)
	after_r2, _ := os.read_entire_file(r1.config_path, alloc)
	defer delete(after_r2, alloc)
	testing.expect_value(t, string(after_r2), string(copied_bytes))

	// 3. Re-init with force=true overwrites with newly stamped template.
	r3 := init_project(proj_ok, tpl_v2, force = true, allocator = alloc)
	defer init_result_destroy(&r3)
	testing.expect_value(t, r3.status, Init_Status.Ok)
	after_r3, _ := os.read_entire_file(r3.config_path, alloc)
	defer delete(after_r3, alloc)
	{
		_, body, has_hdr := strip_managed_template_header(string(after_r3))
		testing.expect(t, has_hdr)
		testing.expect_value(t, body, VALID_FULL_CONFIG)
		testing.expect_value(t, inspect_managed_template(string(after_r3), VALID_FULL_CONFIG), Managed_Template_Status.Up_To_Date)
	}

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
	lint_spec, lint_found := find_section_spec("lint")
	testing.expect(t, lint_found && lint_spec != nil && !lint_spec.required && lint_spec.allow_in_override)
	map_spec, map_found := find_section_spec("map")
	testing.expect(t, map_found && map_spec != nil && !map_spec.required && !map_spec.allow_in_override)
	test_spec, test_found := find_section_spec("test")
	testing.expect(t, test_found && test_spec != nil && !test_spec.required && !test_spec.allow_in_override)
	mut_spec, mut_found := find_subtable_spec("test.mutate")
	testing.expect(t, mut_found && mut_spec != nil && mut_spec.sub_section == "test.mutate")
	fuzz_spec, fuzz_found := find_subtable_spec("test.fuzz")
	testing.expect(t, fuzz_found && fuzz_spec != nil && fuzz_spec.sub_section == "test.fuzz")
	e2e_spec, e2e_found := find_subtable_spec("test.e2e")
	testing.expect(t, e2e_found && e2e_spec != nil && e2e_spec.sub_section == "test.e2e")
	_, missing_sub := find_subtable_spec("test.bogus")
	testing.expect(t, !missing_sub)
	_, missing_found := find_section_spec("nonexistent")
	testing.expect(t, !missing_found)
	testing.expect(t, is_config_diag_code(DIAG_X_CFG_NOT_FOUND))
	testing.expect(t, is_config_diag_code(DIAG_X_CFG_INVALID_PATH))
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
	testing.expect(t, strings.contains(all_text, "[lint]"))
	testing.expect(t, strings.contains(all_text, "[map]"))
	testing.expect(t, strings.contains(all_text, "[test]"))
	testing.expect(t, strings.contains(all_text, "[test.mutate]"))
	testing.expect(t, strings.contains(all_text, "[test.fuzz]"))
	testing.expect(t, strings.contains(all_text, "[test.e2e]"))
	testing.expect(t, strings.contains(all_text, "[[overrides]]"))
	testing.expect(t, strings.contains(all_text, "[[boundaries]]"))
	testing.expect(t, strings.contains(all_text, "fmt: table (optional) - override fields from [fmt]"))
	testing.expect(t, strings.contains(all_text, "lint: table (optional) - override fields from [lint]"))
	testing.expect(t, !strings.contains(all_text, "map: table (optional) - override fields from [map]"))
	testing.expect(t, !strings.contains(all_text, "test: table (optional) - override fields from [test]"))
	testing.expect(t, len(all_text) < 8000, "full schema must remain compact (< 2000 tokens)")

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
	testing.expect(t, !strings.contains(ws_text, "[lint]"))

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
	testing.expect(t, !strings.contains(chk_text, "[lint]"))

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
	testing.expect(t, strings.contains(fmt_text, `import_order: string (required, override) - relative .toml path or "" to disable`))
	testing.expect(t, strings.contains(fmt_text, `css_order: string (required, override) - relative .toml path or "" to disable`))
	testing.expect(t, !strings.contains(fmt_text, "[workspace]"))
	testing.expect(t, !strings.contains(fmt_text, "[check]"))
	testing.expect(t, !strings.contains(fmt_text, "[lint]"))

	// Single section "lint".
	sb_lint: strings.Builder
	strings.builder_init(&sb_lint, alloc)
	defer strings.builder_destroy(&sb_lint)
	ok_lint, err_lint := write_schema(strings.to_writer(&sb_lint), "lint")
	testing.expect(t, ok_lint)
	testing.expect(t, err_lint == .None)
	lint_text := strings.to_string(sb_lint)
	testing.expect(t, strings.contains(lint_text, "[lint] (optional, overridable) - Strict-by-default multi-language linter"))
	testing.expect(t, strings.contains(lint_text, "type_aware: bool (required, override)"))
	testing.expect(t, strings.contains(lint_text, "typos: bool (required, override)"))
	testing.expect(t, strings.contains(lint_text, "unused: bool (required)"))
	testing.expect(t, strings.contains(lint_text, "entry_points: glob[] (required)"))
	testing.expect(t, strings.contains(lint_text, "ignore_words: string[] (required)"))
	testing.expect(t, strings.contains(lint_text, "plugins: string[] (required)"))
	testing.expect(t, strings.contains(lint_text, "warnings_as_errors: bool (required, override)"))
	testing.expect(t, strings.contains(lint_text, `rules: table<string, "off"|"warn"|"error"> (optional, override)`))
	testing.expect(t, !strings.contains(lint_text, "[workspace]"))
	testing.expect(t, !strings.contains(lint_text, "[check]"))
	testing.expect(t, !strings.contains(lint_text, "[fmt]"))
	testing.expect(t, !strings.contains(lint_text, "[map]"))

	// Single section "map".
	sb_map: strings.Builder
	strings.builder_init(&sb_map, alloc)
	defer strings.builder_destroy(&sb_map)
	ok_map, err_map := write_schema(strings.to_writer(&sb_map), "map")
	testing.expect(t, ok_map)
	testing.expect(t, err_map == .None)
	map_text := strings.to_string(sb_map)
	testing.expect(t, strings.contains(map_text, "[map] (optional) - Codebase symbol and dependency map index"))
	testing.expect(t, !strings.contains(map_text, "overridable"))
	testing.expect(t, !strings.contains(map_text, "cache_dir"))
	testing.expect(t, strings.contains(map_text, "include_locals: bool (optional)"))
	testing.expect(t, strings.contains(map_text, "max_file_size: int[1024..67108864] (optional)"))
	testing.expect(t, strings.contains(map_text, "test_patterns: glob[] (optional)"))
	testing.expect(t, strings.contains(map_text, "entry_points: glob[] (optional)"))
	testing.expect(t, !strings.contains(map_text, "[workspace]"))
	testing.expect(t, !strings.contains(map_text, "[lint]"))

	// Single section "test" (renders [test] + nested [test.mutate], [test.fuzz], [test.e2e]).
	sb_test: strings.Builder
	strings.builder_init(&sb_test, alloc)
	defer strings.builder_destroy(&sb_test)
	ok_test, err_test := write_schema(strings.to_writer(&sb_test), "test")
	testing.expect(t, ok_test)
	testing.expect(t, err_test == .None)
	test_text := strings.to_string(sb_test)
	testing.expect(t, strings.contains(test_text, "[test] (optional)"))
	testing.expect(t, strings.contains(test_text, `runner: "auto"|"vitest"|"node"|"custom" (optional)`))
	testing.expect(t, strings.contains(test_text, `coverage provider (default "mimir-v8")`))
	testing.expect(t, strings.contains(test_text, "[test.mutate] (optional)"))
	testing.expect(t, strings.contains(test_text, "regex|arrow|unary|bitwise"))
	testing.expect(t, strings.contains(test_text, "[test.fuzz] (optional)"))
	testing.expect(t, strings.contains(test_text, "[test.e2e] (optional)"))
	testing.expect(t, !strings.contains(test_text, "[workspace]"))
	testing.expect(t, !strings.contains(test_text, "[map]"))

	// Dotted subtable filters: "test.mutate", "test.fuzz", "test.e2e".
	for sub in ([?]struct{ filter, header, field, excluded: string }{
		{"test.mutate", "[test.mutate] (optional)", "dry_run_timeout_ms: int[5000..600000]", "[test.e2e]"},
		{"test.fuzz", "[test.fuzz] (optional)", `loader: "auto"|"native"|"tsx"|"esbuild"`, "[test.mutate]"},
		{"test.e2e", "[test.e2e] (optional)", `no_sandbox: "auto"|"always"|"never"`, "[test.fuzz]"},
	}) {
		sb_sub: strings.Builder
		strings.builder_init(&sb_sub, alloc)
		defer strings.builder_destroy(&sb_sub)
		ok_s, err_s := write_schema(strings.to_writer(&sb_sub), sub.filter)
		testing.expect(t, ok_s)
		testing.expect(t, err_s == .None)
		sub_text := strings.to_string(sb_sub)
		testing.expect(t, strings.contains(sub_text, sub.header))
		testing.expect(t, strings.contains(sub_text, sub.field))
		testing.expect(t, !strings.contains(sub_text, sub.excluded))
		testing.expect(t, !strings.contains(sub_text, "[test] (optional)"))
	}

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
	testing.expect(t, strings.contains(ovr_text, "lint: table (optional) - override fields from [lint]"))
	testing.expect(t, !strings.contains(ovr_text, "map: table"))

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

	// 1. [workspace] + [fmt] without [check] (min boundaries + alternate enum variants + disabled order configs).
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
import_order = ""
css_order = ""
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
	testing.expect_value(t, cfg1.fmt.import_order, "")
	testing.expect_value(t, cfg1.fmt.css_order, "")

	// 2. [workspace] + [check] + [fmt] (max boundaries + html_whitespace = "ignore" + relative .toml order configs).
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
import_order = ".mimir/fmt/import-order.toml"
css_order = ".mimir/fmt/css-order.toml"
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
	testing.expect_value(t, cfg2.fmt.import_order, ".mimir/fmt/import-order.toml")
	testing.expect_value(t, cfg2.fmt.css_order, ".mimir/fmt/css-order.toml")
}

@(test)
test_fmt_missing_keys_and_type_mismatches :: proc(t: ^testing.T) {
	alloc := context.allocator

	// 1. Empty [fmt] must report all 9 required keys missing.
	empty_fmt := VALID_WORKSPACE_ONLY + "\n[fmt]\n"
	cfg_missing, st_missing := parse_and_validate_bytes("mimir.toml", transmute([]u8)empty_fmt, alloc)
	defer config_destroy(&cfg_missing)
	testing.expect_value(t, st_missing, Load_Status.Invalid)
	testing.expect(t, !cfg_missing.valid)
	testing.expect_value(t, cfg_missing.diags.error_count, u32(9))

	expected_keys := [9]string{
		"line_width",
		"indent_style",
		"indent_width",
		"quotes",
		"semicolons",
		"trailing_commas",
		"html_whitespace",
		"import_order",
		"css_order",
	}
	seen_missing := [9]bool{}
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

	// 3. Wrong types on all 9 [fmt] keys -> 9 DIAG_X_CFG_TYPE_MISMATCH.
	bad_types := VALID_WORKSPACE_ONLY + `
[fmt]
line_width = "100"
indent_style = 2
indent_width = true
quotes = 1
semicolons = false
trailing_commas = []
html_whitespace = 0
import_order = 123
css_order = false
`
	cfg_bt, st_bt := parse_and_validate_bytes("mimir.toml", transmute([]u8)bad_types, alloc)
	defer config_destroy(&cfg_bt)
	testing.expect_value(t, st_bt, Load_Status.Invalid)
	testing.expect_value(t, cfg_bt.diags.error_count, u32(9))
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
import_order = ""
css_order = ""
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
import_order = ""
css_order = ""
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
import_order = ""
css_order = ""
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
import_order = ""
css_order = ""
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

@(test)
test_lint_valid_with_rules_and_spans :: proc(t: ^testing.T) {
	alloc := context.allocator

	src := VALID_WORKSPACE_ONLY + `
[lint]
type_aware = true
typos = true
unused = false
entry_points = ["src/index.ts", "src/routes/**/*.svelte"]
ignore_words = ["mimir", "sveltekit"]
plugins = [".mimir/plugins/no_console.odin", "scripts/foo..bar.odin"]
warnings_as_errors = true

[lint.rules]
"no-explicit-any" = "off"
"ts/no-floating-promises" = "warn"
"perf/no-delete" = "error"
`
	cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)src, alloc)
	defer config_destroy(&cfg)

	testing.expect_value(t, st, Load_Status.Ok)
	testing.expect(t, cfg.valid)
	testing.expect_value(t, cfg.diags.error_count, u32(0))
	testing.expect(t, cfg.has_workspace)
	testing.expect(t, !cfg.has_check)
	testing.expect(t, !cfg.has_fmt)
	testing.expect(t, cfg.has_lint)

	testing.expect_value(t, cfg.lint.type_aware, true)
	testing.expect_value(t, cfg.lint.typos, true)
	testing.expect_value(t, cfg.lint.unused, false)
	testing.expect_value(t, cfg.lint.warnings_as_errors, true)

	testing.expect_value(t, len(cfg.lint.entry_points), 2)
	if len(cfg.lint.entry_points) == 2 {
		testing.expect_value(t, cfg.lint.entry_points[0], "src/index.ts")
		testing.expect_value(t, cfg.lint.entry_points[1], "src/routes/**/*.svelte")
	}

	testing.expect_value(t, len(cfg.lint.ignore_words), 2)
	if len(cfg.lint.ignore_words) == 2 {
		testing.expect_value(t, cfg.lint.ignore_words[0], "mimir")
		testing.expect_value(t, cfg.lint.ignore_words[1], "sveltekit")
	}

	testing.expect_value(t, len(cfg.lint.plugins), 2)
	if len(cfg.lint.plugins) == 2 {
		testing.expect_value(t, cfg.lint.plugins[0], ".mimir/plugins/no_console.odin")
		testing.expect_value(t, cfg.lint.plugins[1], "scripts/foo..bar.odin")
	}

	testing.expect_value(t, len(cfg.lint.rules), 3)
	if len(cfg.lint.rules) == 3 {
		r0 := cfg.lint.rules[0]
		testing.expect_value(t, r0.name, "no-explicit-any")
		testing.expect_value(t, r0.severity, Lint_Rule_Severity.Off)
		k0, k0_ok := source.slice(&cfg.sf, r0.name_span)
		v0, v0_ok := source.slice(&cfg.sf, r0.value_span)
		testing.expect(t, k0_ok && v0_ok)
		testing.expect_value(t, k0, `"no-explicit-any"`)
		testing.expect_value(t, v0, `"off"`)

		r1 := cfg.lint.rules[1]
		testing.expect_value(t, r1.name, "ts/no-floating-promises")
		testing.expect_value(t, r1.severity, Lint_Rule_Severity.Warn)
		k1, k1_ok := source.slice(&cfg.sf, r1.name_span)
		v1, v1_ok := source.slice(&cfg.sf, r1.value_span)
		testing.expect(t, k1_ok && v1_ok)
		testing.expect_value(t, k1, `"ts/no-floating-promises"`)
		testing.expect_value(t, v1, `"warn"`)

		r2 := cfg.lint.rules[2]
		testing.expect_value(t, r2.name, "perf/no-delete")
		testing.expect_value(t, r2.severity, Lint_Rule_Severity.Error)
		k2, k2_ok := source.slice(&cfg.sf, r2.name_span)
		v2, v2_ok := source.slice(&cfg.sf, r2.value_span)
		testing.expect(t, k2_ok && v2_ok)
		testing.expect_value(t, k2, `"perf/no-delete"`)
		testing.expect_value(t, v2, `"error"`)
	}

	// Empty [lint.rules] and inline rules table both validate cleanly.
	inline_src := VALID_WORKSPACE_ONLY + `
[lint]
type_aware = false
typos = false
unused = true
entry_points = []
ignore_words = []
plugins = []
warnings_as_errors = false
rules = { "no-eval" = "error" }
`
	cfg_in, st_in := parse_and_validate_bytes("mimir.toml", transmute([]u8)inline_src, alloc)
	defer config_destroy(&cfg_in)
	testing.expect_value(t, st_in, Load_Status.Ok)
	testing.expect(t, cfg_in.valid)
	testing.expect_value(t, len(cfg_in.lint.rules), 1)
	if len(cfg_in.lint.rules) == 1 {
		testing.expect_value(t, cfg_in.lint.rules[0].name, "no-eval")
		testing.expect_value(t, cfg_in.lint.rules[0].severity, Lint_Rule_Severity.Error)
	}
}

@(test)
test_lint_missing_keys_and_type_mismatches :: proc(t: ^testing.T) {
	alloc := context.allocator

	// 1. Empty [lint] must report all 7 required keys missing (rules is optional).
	empty_lint := VALID_WORKSPACE_ONLY + "\n[lint]\n"
	cfg_missing, st_missing := parse_and_validate_bytes("mimir.toml", transmute([]u8)empty_lint, alloc)
	defer config_destroy(&cfg_missing)
	testing.expect_value(t, st_missing, Load_Status.Invalid)
	testing.expect(t, !cfg_missing.valid)
	testing.expect_value(t, cfg_missing.diags.error_count, u32(7))

	expected_keys := [7]string{
		"type_aware",
		"typos",
		"unused",
		"entry_points",
		"ignore_words",
		"plugins",
		"warnings_as_errors",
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
		testing.expectf(t, ok_key, "expected missing key diagnostic for lint.%s", expected_keys[idx])
	}

	// 2. Non-table top-level [lint] -> DIAG_X_CFG_TYPE_MISMATCH.
	non_table := "lint = true\n\n" + VALID_WORKSPACE_ONLY
	cfg_nt, st_nt := parse_and_validate_bytes("mimir.toml", transmute([]u8)non_table, alloc)
	defer config_destroy(&cfg_nt)
	testing.expect_value(t, st_nt, Load_Status.Invalid)
	testing.expect_value(t, cfg_nt.diags.error_count, u32(1))
	if len(cfg_nt.diags.items) == 1 {
		testing.expect_value(t, cfg_nt.diags.items[0].code, DIAG_X_CFG_TYPE_MISMATCH)
	}

	// 3. Wrong types on all 7 required [lint] keys + non-table rules -> 8 DIAG_X_CFG_TYPE_MISMATCH.
	bad_types := VALID_WORKSPACE_ONLY + `
[lint]
type_aware = "yes"
typos = 1
unused = []
entry_points = "src/index.ts"
ignore_words = "mimir"
plugins = "plugin.odin"
warnings_as_errors = 0
rules = "off"
`
	cfg_bt, st_bt := parse_and_validate_bytes("mimir.toml", transmute([]u8)bad_types, alloc)
	defer config_destroy(&cfg_bt)
	testing.expect_value(t, st_bt, Load_Status.Invalid)
	testing.expect_value(t, cfg_bt.diags.error_count, u32(8))
	for d in cfg_bt.diags.items {
		testing.expect_value(t, d.code, DIAG_X_CFG_TYPE_MISMATCH)
	}

	// 4. Wrong element types inside arrays and [lint.rules].
	bad_elems := VALID_WORKSPACE_ONLY + `
[lint]
type_aware = true
typos = true
unused = true
entry_points = [123]
ignore_words = [false]
plugins = [456]
warnings_as_errors = false

[lint.rules]
"no-eval" = 2
"no-alert" = true
`
	cfg_be, st_be := parse_and_validate_bytes("mimir.toml", transmute([]u8)bad_elems, alloc)
	defer config_destroy(&cfg_be)
	testing.expect_value(t, st_be, Load_Status.Invalid)
	testing.expect_value(t, cfg_be.diags.error_count, u32(5))
	for d in cfg_be.diags.items {
		testing.expect_value(t, d.code, DIAG_X_CFG_TYPE_MISMATCH)
	}
}

@(test)
test_lint_unknown_keys_preset_and_rule_severity_levenshtein :: proc(t: ^testing.T) {
	alloc := context.allocator

	src := VALID_WORKSPACE_ONLY + `
[lnt]
type_aware = true

[lint]
preset = "recommended"
type_awar = true
type_aware = true
typos = true
unused = true
entry_points = []
ignore_words = []
plugins = []
warnings_as_errors = false

[lint.rules]
"r1" = "err"
"r2" = "wrn"
"r3" = "of"
"r4" = "WARN"
"r5" = "warning"
"r6" = "disabled"
"" = "off"
`
	cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)src, alloc)
	defer config_destroy(&cfg)
	testing.expect_value(t, st, Load_Status.Invalid)
	// 1 unknown section [lnt] + 2 unknown keys (preset, type_awar) + 6 bad severities + 1 empty rule name = 10 errors.
	testing.expect_value(t, cfg.diags.error_count, u32(10))

	saw_lnt := false
	saw_preset := false
	saw_type_awar := false
	saw_err_fix := false
	saw_wrn_fix := false
	saw_of_fix := false
	saw_upper_warn_fix := false
	saw_warning_nofix := false
	saw_disabled_nofix := false
	saw_empty_name := false

	for &d in cfg.diags.items {
		sliced, slice_ok := source.slice(&cfg.sf, d.span)
		testing.expect(t, slice_ok)

		switch d.found {
		case "lnt":
			saw_lnt = true
			testing.expect_value(t, d.code, DIAG_X_CFG_UNKNOWN_SECTION)
			testing.expect_value(t, diag.diag_fix_count(&d), 1)
			testing.expect_value(t, diag.diag_fix_edits(&d)[0].replacement, "lint")

		case "preset":
			saw_preset = true
			testing.expect_value(t, d.code, DIAG_X_CFG_UNKNOWN_KEY)
			testing.expect_value(t, diag.diag_fix_count(&d), 0)

		case "type_awar":
			saw_type_awar = true
			testing.expect_value(t, d.code, DIAG_X_CFG_UNKNOWN_KEY)
			testing.expect_value(t, diag.diag_fix_count(&d), 1)
			testing.expect_value(t, diag.diag_fix_edits(&d)[0].replacement, "type_aware")

		case "err":
			saw_err_fix = true
			testing.expect_value(t, d.code, DIAG_X_CFG_VALUE_OUT_OF_RANGE)
			testing.expect_value(t, d.expected, `"off"|"warn"|"error"`)
			testing.expect_value(t, sliced, `"err"`)
			testing.expect_value(t, diag.diag_fix_count(&d), 1)
			edits := diag.diag_fix_edits(&d)
			testing.expect_value(t, edits[0].span, d.span)
			testing.expect_value(t, edits[0].replacement, `"error"`)

		case "wrn":
			saw_wrn_fix = true
			testing.expect_value(t, d.code, DIAG_X_CFG_VALUE_OUT_OF_RANGE)
			testing.expect_value(t, sliced, `"wrn"`)
			testing.expect_value(t, diag.diag_fix_count(&d), 1)
			testing.expect_value(t, diag.diag_fix_edits(&d)[0].replacement, `"warn"`)

		case "of":
			saw_of_fix = true
			testing.expect_value(t, d.code, DIAG_X_CFG_VALUE_OUT_OF_RANGE)
			testing.expect_value(t, sliced, `"of"`)
			testing.expect_value(t, diag.diag_fix_count(&d), 1)
			testing.expect_value(t, diag.diag_fix_edits(&d)[0].replacement, `"off"`)

		case "WARN":
			saw_upper_warn_fix = true
			testing.expect_value(t, d.code, DIAG_X_CFG_VALUE_OUT_OF_RANGE)
			testing.expect_value(t, sliced, `"WARN"`)
			testing.expect_value(t, diag.diag_fix_count(&d), 1)
			testing.expect_value(t, diag.diag_fix_edits(&d)[0].replacement, `"warn"`)

		case "warning":
			saw_warning_nofix = true
			testing.expect_value(t, d.code, DIAG_X_CFG_VALUE_OUT_OF_RANGE)
			testing.expect_value(t, diag.diag_fix_count(&d), 0)

		case "disabled":
			saw_disabled_nofix = true
			testing.expect_value(t, d.code, DIAG_X_CFG_VALUE_OUT_OF_RANGE)
			testing.expect_value(t, diag.diag_fix_count(&d), 0)

		case "":
			saw_empty_name = true
			testing.expect_value(t, d.code, DIAG_X_CFG_VALUE_OUT_OF_RANGE)
			testing.expect_value(t, d.expected, "non-empty rule name")
		}
	}

	testing.expect(t, saw_lnt)
	testing.expect(t, saw_preset)
	testing.expect(t, saw_type_awar)
	testing.expect(t, saw_err_fix)
	testing.expect(t, saw_wrn_fix)
	testing.expect(t, saw_of_fix)
	testing.expect(t, saw_upper_warn_fix)
	testing.expect(t, saw_warning_nofix)
	testing.expect(t, saw_disabled_nofix)
	testing.expect(t, saw_empty_name)
}

@(test)
test_lint_plugin_paths_globs_and_ignore_words_validation :: proc(t: ^testing.T) {
	alloc := context.allocator

	// 1. Direct plugin path validator edge cases.
	valid_paths := [?]string{
		"plugin.odin",
		".mimir/plugins/no_console.odin",
		"scripts/lint/my_rule.odin",
		"a/foo..bar.odin",
		"./local_rule.odin",
	}
	for p in valid_paths {
		ok, reason := _validate_plugin_path(p)
		testing.expectf(t, ok, "expected plugin path %q to be valid, got: %s", p, reason)
	}

	invalid_paths := [?]string{
		"",
		"/etc/x.odin",
		`\etc\x.odin`,
		`C:\plugins\x.odin`,
		"c:x.odin",
		"../x.odin",
		".mimir/../../x.odin",
		`a\..\x.odin`,
		"a/b/..",
		"plugin.so",
		"plugin.js",
		"plugin.ODIN",
		".odin",
		"dir/.odin",
		"a\x00b.odin",
	}
	for p in invalid_paths {
		ok, _ := _validate_plugin_path(p)
		testing.expectf(t, !ok, "expected plugin path %q to be rejected", p)
	}

	// 2. End-to-end rejection in mimir.toml.
	src := VALID_WORKSPACE_ONLY + `
[lint]
type_aware = true
typos = true
unused = true
entry_points = ["", "[unclosed"]
ignore_words = [""]
plugins = ["/etc/x.odin", "../x.odin", ".mimir/../../x.odin", "plugin.so", "plugin.js", ""]
warnings_as_errors = false
`
	cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)src, alloc)
	defer config_destroy(&cfg)

	testing.expect_value(t, st, Load_Status.Invalid)
	// 2 invalid globs + 1 empty ignore_word + 6 invalid plugin paths = 9 errors.
	testing.expect_value(t, cfg.diags.error_count, u32(9))

	glob_errs := 0
	word_errs := 0
	path_errs := 0
	for d in cfg.diags.items {
		switch d.code {
		case DIAG_X_CFG_INVALID_GLOB:
			glob_errs += 1
		case DIAG_X_CFG_VALUE_OUT_OF_RANGE:
			word_errs += 1
		case DIAG_X_CFG_INVALID_PATH:
			path_errs += 1
		}
	}
	testing.expect_value(t, glob_errs, 2)
	testing.expect_value(t, word_errs, 1)
	testing.expect_value(t, path_errs, 6)
}

@(test)
test_overrides_lint_validation :: proc(t: ^testing.T) {
	alloc := context.allocator

	// 1. Valid partial [overrides.lint] + [overrides.lint.rules] (combined with check & fmt).
	valid_src := VALID_WORKSPACE_ONLY + `
[[overrides]]
files = ["src/legacy/**"]
[overrides.check]
svelte = false
[overrides.fmt]
line_width = 120
[overrides.lint]
type_aware = false
typos = false
warnings_as_errors = true
[overrides.lint.rules]
"no-explicit-any" = "off"
"perf/no-await-in-loop" = "warn"

[[overrides]]
files = ["tests/**"]
[overrides.lint]
[overrides.lint.rules]
"no-console" = "off"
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
		testing.expect(t, r0.has_lint)
		testing.expect(t, r0.lint.has_type_aware)
		testing.expect_value(t, r0.lint.type_aware, false)
		testing.expect(t, r0.lint.has_typos)
		testing.expect_value(t, r0.lint.typos, false)
		testing.expect(t, r0.lint.has_warnings_as_errors)
		testing.expect_value(t, r0.lint.warnings_as_errors, true)
		testing.expect_value(t, len(r0.lint.rules), 2)
		if len(r0.lint.rules) == 2 {
			testing.expect_value(t, r0.lint.rules[0].name, "no-explicit-any")
			testing.expect_value(t, r0.lint.rules[0].severity, Lint_Rule_Severity.Off)
			testing.expect_value(t, r0.lint.rules[1].name, "perf/no-await-in-loop")
			testing.expect_value(t, r0.lint.rules[1].severity, Lint_Rule_Severity.Warn)
			k1, k1_ok := source.slice(&cfg_ok.sf, r0.lint.rules[1].name_span)
			v1, v1_ok := source.slice(&cfg_ok.sf, r0.lint.rules[1].value_span)
			testing.expect(t, k1_ok && v1_ok)
			testing.expect_value(t, k1, `"perf/no-await-in-loop"`)
			testing.expect_value(t, v1, `"warn"`)
		}

		r1 := cfg_ok.overrides[1]
		testing.expect(t, !r1.has_check)
		testing.expect(t, !r1.has_fmt)
		testing.expect(t, r1.has_lint)
		testing.expect(t, !r1.lint.has_type_aware)
		testing.expect(t, !r1.lint.has_typos)
		testing.expect(t, !r1.lint.has_warnings_as_errors)
		testing.expect_value(t, len(r1.lint.rules), 1)
		if len(r1.lint.rules) == 1 {
			testing.expect_value(t, r1.lint.rules[0].name, "no-console")
			testing.expect_value(t, r1.lint.rules[0].severity, Lint_Rule_Severity.Off)
		}
	}

	// 2. Invalid [overrides.lint]: non-table, project-only keys (unused, plugins, entry_points, ignore_words),
	//    unknown keys (typso, preset), unknown override section typo (lnt), invalid rule severity.
	invalid_src := VALID_WORKSPACE_ONLY + `
[[overrides]]
files = ["src/a/**"]
lint = "nope"

[[overrides]]
files = ["src/b/**"]
lnt = {}
[overrides.lint]
unused = false
plugins = []
entry_points = []
ignore_words = []
typso = false
preset = "recommended"
[overrides.lint.rules]
"no-eval" = "err"
`
	cfg_bad, st_bad := parse_and_validate_bytes("mimir.toml", transmute([]u8)invalid_src, alloc)
	defer config_destroy(&cfg_bad)
	testing.expect_value(t, st_bad, Load_Status.Invalid)
	// 1 non-table + 1 lnt typo + 4 project-only keys + 2 unknown keys + 1 bad rule severity = 9 errors.
	testing.expect_value(t, cfg_bad.diags.error_count, u32(9))

	saw_non_table := false
	saw_lnt_fix := false
	saw_unused_rej := false
	saw_plugins_rej := false
	saw_entry_points_rej := false
	saw_ignore_words_rej := false
	saw_typso_fix := false
	saw_preset_nofix := false
	saw_err_fix := false

	for &d in cfg_bad.diags.items {
		if d.code == DIAG_X_CFG_TYPE_MISMATCH && d.found == "string" {
			saw_non_table = true
		} else if d.code == DIAG_X_CFG_UNKNOWN_KEY && d.found == "lnt" {
			saw_lnt_fix = true
			testing.expect_value(t, diag.diag_fix_count(&d), 1)
			testing.expect_value(t, diag.diag_fix_edits(&d)[0].replacement, "lint")
		} else if d.code == DIAG_X_CFG_INVALID_OVERRIDE && d.found == "unused" {
			saw_unused_rej = true
		} else if d.code == DIAG_X_CFG_INVALID_OVERRIDE && d.found == "plugins" {
			saw_plugins_rej = true
		} else if d.code == DIAG_X_CFG_INVALID_OVERRIDE && d.found == "entry_points" {
			saw_entry_points_rej = true
		} else if d.code == DIAG_X_CFG_INVALID_OVERRIDE && d.found == "ignore_words" {
			saw_ignore_words_rej = true
		} else if d.code == DIAG_X_CFG_UNKNOWN_KEY && d.found == "typso" {
			saw_typso_fix = true
			testing.expect_value(t, diag.diag_fix_count(&d), 1)
			testing.expect_value(t, diag.diag_fix_edits(&d)[0].replacement, "typos")
		} else if d.code == DIAG_X_CFG_UNKNOWN_KEY && d.found == "preset" {
			saw_preset_nofix = true
			testing.expect_value(t, diag.diag_fix_count(&d), 0)
		} else if d.code == DIAG_X_CFG_VALUE_OUT_OF_RANGE && d.found == "err" {
			saw_err_fix = true
			testing.expect_value(t, diag.diag_fix_count(&d), 1)
			testing.expect_value(t, diag.diag_fix_edits(&d)[0].replacement, `"error"`)
		}
	}

	testing.expect(t, saw_non_table)
	testing.expect(t, saw_lnt_fix)
	testing.expect(t, saw_unused_rej)
	testing.expect(t, saw_plugins_rej)
	testing.expect(t, saw_entry_points_rej)
	testing.expect(t, saw_ignore_words_rej)
	testing.expect(t, saw_typso_fix)
	testing.expect(t, saw_preset_nofix)
	testing.expect(t, saw_err_fix)
}

@(test)
test_fmt_order_paths_and_overrides_validation :: proc(t: ^testing.T) {
	alloc := context.allocator

	// Diagnostic code constant check.
	testing.expect_value(t, DIAG_X_FMT_CSS_ORDER_OUTDATED, diag.Diag_Code(9201))

	// 1. Direct path validator edge cases.
	valid_paths := [?]string{
		"",
		"order.toml",
		".mimir/fmt/import-order.toml",
		".mimir/fmt/css-order.toml",
		"./local/foo..bar.toml",
	}
	for p in valid_paths {
		ok, reason := _validate_toml_order_path(p)
		testing.expectf(t, ok, "expected order path %q to be valid, got: %s", p, reason)
	}

	invalid_paths := [?]string{
		"../escape.toml",
		".mimir/../../escape.toml",
		`a\..\escape.toml`,
		"a/b/..",
		"/abs/order.toml",
		`\abs\order.toml`,
		`C:\order.toml`,
		"c:order.toml",
		"foo.json",
		"foo.TOML",
		".toml",
		"dir/.toml",
		`dir\.toml`,
		"a\x00b.toml",
	}
	for p in invalid_paths {
		ok, _ := _validate_toml_order_path(p)
		testing.expectf(t, !ok, "expected order path %q to be rejected", p)
	}

	// 2. Missing import_order & css_order fails fast (zero silent defaults).
	missing_src := VALID_WORKSPACE_ONLY + `
[fmt]
line_width = 100
indent_style = "space"
indent_width = 2
quotes = "double"
semicolons = "always"
trailing_commas = "all"
html_whitespace = "css"
`
	cfg_miss, st_miss := parse_and_validate_bytes("mimir.toml", transmute([]u8)missing_src, alloc)
	defer config_destroy(&cfg_miss)
	testing.expect_value(t, st_miss, Load_Status.Invalid)
	testing.expect_value(t, cfg_miss.diags.error_count, u32(2))
	saw_miss_imp := false
	saw_miss_css := false
	for d in cfg_miss.diags.items {
		testing.expect_value(t, d.code, DIAG_X_CFG_MISSING_KEY)
		if d.expected == "import_order" {
			saw_miss_imp = true
		} else if d.expected == "css_order" {
			saw_miss_css = true
		}
	}
	testing.expect(t, saw_miss_imp)
	testing.expect(t, saw_miss_css)

	// 3. Valid relative .toml paths and "" (disabled) in [fmt] and [overrides.fmt].
	valid_src := VALID_WORKSPACE_ONLY + `
[fmt]
line_width = 100
indent_style = "space"
indent_width = 2
quotes = "double"
semicolons = "always"
trailing_commas = "all"
html_whitespace = "css"
import_order = ".mimir/fmt/import-order.toml"
css_order = ".mimir/fmt/css-order.toml"

[[overrides]]
files = ["src/legacy/**"]
[overrides.fmt]
import_order = ""
css_order = ""

[[overrides]]
files = ["src/custom/**"]
[overrides.fmt]
import_order = ".mimir/fmt/custom-imports.toml"
css_order = ".mimir/fmt/custom-css.toml"
`
	cfg_ok, st_ok := parse_and_validate_bytes("mimir.toml", transmute([]u8)valid_src, alloc)
	defer config_destroy(&cfg_ok)
	testing.expect_value(t, st_ok, Load_Status.Ok)
	testing.expect(t, cfg_ok.valid)
	testing.expect_value(t, cfg_ok.fmt.import_order, ".mimir/fmt/import-order.toml")
	testing.expect_value(t, cfg_ok.fmt.css_order, ".mimir/fmt/css-order.toml")
	testing.expect_value(t, len(cfg_ok.overrides), 2)
	if len(cfg_ok.overrides) == 2 {
		r0 := cfg_ok.overrides[0]
		testing.expect(t, r0.has_fmt)
		testing.expect(t, r0.fmt.has_import_order)
		testing.expect_value(t, r0.fmt.import_order, "")
		testing.expect(t, r0.fmt.has_css_order)
		testing.expect_value(t, r0.fmt.css_order, "")

		r1 := cfg_ok.overrides[1]
		testing.expect(t, r1.has_fmt)
		testing.expect(t, r1.fmt.has_import_order)
		testing.expect_value(t, r1.fmt.import_order, ".mimir/fmt/custom-imports.toml")
		testing.expect(t, r1.fmt.has_css_order)
		testing.expect_value(t, r1.fmt.css_order, ".mimir/fmt/custom-css.toml")
	}

	// 4. Invalid paths in [fmt] and [overrides.fmt] rejected with DIAG_X_CFG_INVALID_PATH (X9114).
	bad_paths_src := VALID_WORKSPACE_ONLY + `
[fmt]
line_width = 100
indent_style = "space"
indent_width = 2
quotes = "double"
semicolons = "always"
trailing_commas = "all"
html_whitespace = "css"
import_order = "../escape.toml"
css_order = "/abs/order.toml"

[[overrides]]
files = ["src/a/**"]
[overrides.fmt]
import_order = 'C:\order.toml'
css_order = "foo.json"

[[overrides]]
files = ["src/b/**"]
[overrides.fmt]
import_order = ".toml"
css_order = "dir/.toml"
`
	cfg_bad, st_bad := parse_and_validate_bytes("mimir.toml", transmute([]u8)bad_paths_src, alloc)
	defer config_destroy(&cfg_bad)
	testing.expect_value(t, st_bad, Load_Status.Invalid)
	testing.expect_value(t, cfg_bad.diags.error_count, u32(6))
	for d in cfg_bad.diags.items {
		testing.expect_value(t, d.code, DIAG_X_CFG_INVALID_PATH)
	}

	// 5. Key typos for import_order / css_order emit Levenshtein Fix_Edits.
	typo_src := VALID_WORKSPACE_ONLY + `
[fmt]
line_width = 100
indent_style = "space"
indent_width = 2
quotes = "double"
semicolons = "always"
trailing_commas = "all"
html_whitespace = "css"
import_ordr = ""
css_ordr = ""
import_order = ""
css_order = ""
`
	cfg_typo, st_typo := parse_and_validate_bytes("mimir.toml", transmute([]u8)typo_src, alloc)
	defer config_destroy(&cfg_typo)
	testing.expect_value(t, st_typo, Load_Status.Invalid)
	testing.expect_value(t, cfg_typo.diags.error_count, u32(2))
	saw_imp_fix := false
	saw_css_fix := false
	for &d in cfg_typo.diags.items {
		testing.expect_value(t, d.code, DIAG_X_CFG_UNKNOWN_KEY)
		if d.found == "import_ordr" {
			saw_imp_fix = true
			testing.expect_value(t, diag.diag_fix_count(&d), 1)
			testing.expect_value(t, diag.diag_fix_edits(&d)[0].replacement, "import_order")
		} else if d.found == "css_ordr" {
			saw_css_fix = true
			testing.expect_value(t, diag.diag_fix_count(&d), 1)
			testing.expect_value(t, diag.diag_fix_edits(&d)[0].replacement, "css_order")
		}
	}
	testing.expect(t, saw_imp_fix)
	testing.expect(t, saw_css_fix)
}

@(test)
test_managed_template_sha256_helpers :: proc(t: ^testing.T) {
	alloc := context.allocator

	// 1. Known SHA-256 vectors + CRLF normalization invariance + zero-allocation proof.
	{
		prev_alloc := context.allocator
		context.allocator = runtime.panic_allocator()
		defer context.allocator = prev_alloc

		buf_empty: [64]u8 = ---
		testing.expect_value(
			t,
			compute_template_body_sha256("", &buf_empty),
			"e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
		)

		buf_abc: [64]u8 = ---
		testing.expect_value(
			t,
			compute_template_body_sha256("abc", &buf_abc),
			"ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
		)

		buf_lf: [64]u8 = ---
		buf_crlf: [64]u8 = ---
		h_lf := compute_template_body_sha256("line1\nline2\n\nline4\n", &buf_lf)
		h_crlf := compute_template_body_sha256("line1\r\nline2\r\n\r\nline4\r\n", &buf_crlf)
		testing.expect_value(t, h_crlf, h_lf)

		// Standalone '\r' (not part of "\r\n") is preserved and hashes differently.
		buf_cr: [64]u8 = ---
		h_cr := compute_template_body_sha256("line1\rline2\n", &buf_cr)
		testing.expect(t, h_cr != h_lf)
	}

	// 2. strip_managed_template_header edge cases (LF, CRLF, empty body, malformed headers).
	{
		VALID_HEX :: "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

		rec_lf, body_lf, ok_lf := strip_managed_template_header(
			MANAGED_TEMPLATE_HASH_PREFIX + VALID_HEX + "\nbody = 1\n",
		)
		testing.expect(t, ok_lf)
		testing.expect_value(t, rec_lf, VALID_HEX)
		testing.expect_value(t, body_lf, "body = 1\n")

		rec_crlf, body_crlf, ok_crlf := strip_managed_template_header(
			MANAGED_TEMPLATE_HASH_PREFIX + VALID_HEX + "\r\nbody = 1\r\n",
		)
		testing.expect(t, ok_crlf)
		testing.expect_value(t, rec_crlf, VALID_HEX)
		testing.expect_value(t, body_crlf, "body = 1\r\n")

		rec_empty, body_empty, ok_empty := strip_managed_template_header(
			MANAGED_TEMPLATE_HASH_PREFIX + VALID_HEX + "\n",
		)
		testing.expect(t, ok_empty)
		testing.expect_value(t, rec_empty, VALID_HEX)
		testing.expect_value(t, body_empty, "")

		// Uppercase hex, missing trailing newline, short hex, trailing space -> all rejected.
		bad_headers := [?]string{
			MANAGED_TEMPLATE_HASH_PREFIX + "0123456789ABCDEF0123456789abcdef0123456789abcdef0123456789abcdef\nbody\n",
			MANAGED_TEMPLATE_HASH_PREFIX + VALID_HEX,
			MANAGED_TEMPLATE_HASH_PREFIX + "0123456789abcdef\nbody\n",
			MANAGED_TEMPLATE_HASH_PREFIX + VALID_HEX + " \nbody\n",
			"# some other comment\nbody = 1\n",
			"",
		}
		for sample in bad_headers {
			rec, body, ok := strip_managed_template_header(sample)
			testing.expectf(t, !ok, "expected header %q to be rejected", sample)
			testing.expect_value(t, rec, "")
			testing.expect_value(t, body, sample)
		}
	}

	// 3. stamp_managed_template idempotency + inspect_managed_template covering all 4 states.
	TPL_V1 :: "version = 1\ngroups = [\"layout\", \"box\"]\n"
	TPL_V2 :: "version = 2\ngroups = [\"layout\", \"box\", \"typography\"]\n"
	TPL_V2_CRLF :: "version = 2\r\ngroups = [\"layout\", \"box\", \"typography\"]\r\n"

	stamped_v1, err1 := stamp_managed_template(TPL_V1, alloc)
	testing.expect_value(t, err1, mem.Allocator_Error.None)
	defer delete(stamped_v1, alloc)

	stamped_v2, err2 := stamp_managed_template(TPL_V2, alloc)
	testing.expect_value(t, err2, mem.Allocator_Error.None)
	defer delete(stamped_v2, alloc)

	// Double-stamping is strictly idempotent.
	double_stamped_v2, err2b := stamp_managed_template(stamped_v2, alloc)
	testing.expect_value(t, err2b, mem.Allocator_Error.None)
	defer delete(double_stamped_v2, alloc)
	testing.expect_value(t, double_stamped_v2, stamped_v2)

	// Re-stamping a file with a stale header replaces the header cleanly.
	stale_header_v2 := MANAGED_TEMPLATE_HASH_PREFIX +
		"0000000000000000000000000000000000000000000000000000000000000000\n" + TPL_V2
	restamped_v2, err2c := stamp_managed_template(stale_header_v2, alloc)
	testing.expect_value(t, err2c, mem.Allocator_Error.None)
	defer delete(restamped_v2, alloc)
	testing.expect_value(t, restamped_v2, stamped_v2)

	// Build CRLF-stamped v1 and user-modified variants.
	stamped_v1_crlf, alloc_crlf := strings.replace_all(stamped_v1, "\n", "\r\n", alloc)
	testing.expect(t, alloc_crlf)
	defer if alloc_crlf {
		delete(stamped_v1_crlf, alloc)
	}

	stamped_v2_crlf, alloc_crlf2 := strings.replace_all(stamped_v2, "\n", "\r\n", alloc)
	testing.expect(t, alloc_crlf2)
	defer if alloc_crlf2 {
		delete(stamped_v2_crlf, alloc)
	}

	modified_v1, err_mod1 := strings.concatenate({stamped_v1, "# user tweak\n"}, alloc)
	testing.expect_value(t, err_mod1, mem.Allocator_Error.None)
	defer delete(modified_v1, alloc)

	modified_v2, err_mod2 := strings.concatenate({stamped_v2, "# user tweak\n"}, alloc)
	testing.expect_value(t, err_mod2, mem.Allocator_Error.None)
	defer delete(modified_v2, alloc)

	// Prove inspect_managed_template allocates ZERO heap memory across all 4 states!
	{
		prev_alloc := context.allocator
		context.allocator = runtime.panic_allocator()
		defer context.allocator = prev_alloc

		// .Up_To_Date: stamped matches raw latest, stamped matches stamped latest, CRLF invariant, headerless exact match.
		testing.expect_value(t, inspect_managed_template(stamped_v2, TPL_V2), Managed_Template_Status.Up_To_Date)
		testing.expect_value(t, inspect_managed_template(stamped_v2, stamped_v2), Managed_Template_Status.Up_To_Date)
		testing.expect_value(t, inspect_managed_template(stamped_v2_crlf, TPL_V2), Managed_Template_Status.Up_To_Date)
		testing.expect_value(t, inspect_managed_template(TPL_V2_CRLF, stamped_v2), Managed_Template_Status.Up_To_Date)
		testing.expect_value(t, inspect_managed_template(TPL_V2, TPL_V2), Managed_Template_Status.Up_To_Date)

		// .Clean_Outdated: unmodified older v1 template (LF and CRLF) compared against v2 (raw or stamped).
		testing.expect_value(t, inspect_managed_template(stamped_v1, TPL_V2), Managed_Template_Status.Clean_Outdated)
		testing.expect_value(t, inspect_managed_template(stamped_v1, stamped_v2), Managed_Template_Status.Clean_Outdated)
		testing.expect_value(t, inspect_managed_template(stamped_v1_crlf, TPL_V2), Managed_Template_Status.Clean_Outdated)

		// .Modified_By_User: stamped template whose body was edited by user (whether based on v1 or v2).
		testing.expect_value(t, inspect_managed_template(modified_v1, TPL_V2), Managed_Template_Status.Modified_By_User)
		testing.expect_value(t, inspect_managed_template(modified_v2, TPL_V2), Managed_Template_Status.Modified_By_User)

		// .Unmanaged: user-authored file with no valid header and content != latest.
		testing.expect_value(t, inspect_managed_template(TPL_V1, TPL_V2), Managed_Template_Status.Unmanaged)
		testing.expect_value(
			t,
			inspect_managed_template("# custom user config\nversion = 99\n", TPL_V2),
			Managed_Template_Status.Unmanaged,
		)
	}
}

@(test)
test_map_defaults_empty_and_partial :: proc(t: ^testing.T) {
	alloc := context.allocator

	// 1. default_map_config() is strictly zero-allocation and returns exact canonical defaults.
	{
		prev_alloc := context.allocator
		context.allocator = runtime.panic_allocator()
		defer context.allocator = prev_alloc

		def := default_map_config()
		testing.expect_value(t, def.include_locals, false)
		testing.expect_value(t, def.max_file_size, i64(4 * 1024 * 1024))
		testing.expect_value(t, len(def.test_patterns), 3)
		testing.expect_value(t, def.test_patterns[0], "**/*.test.*")
		testing.expect_value(t, def.test_patterns[1], "**/*.spec.*")
		testing.expect_value(t, def.test_patterns[2], "**/__tests__/**")
		testing.expect_value(t, len(def.entry_points), 0)
	}

	// 2. Config without [map] stays valid with has_map == false and canonical defaults.
	{
		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)string(VALID_WORKSPACE_ONLY), alloc)
		defer config_destroy(&cfg)
		testing.expect_value(t, st, Load_Status.Ok)
		testing.expect(t, cfg.valid)
		testing.expect(t, !cfg.has_map)
		testing.expect_value(t, cfg.workspace.cache_dir, DEFAULT_WORKSPACE_CACHE_DIR)
		testing.expect_value(t, cfg.map_cfg.include_locals, false)
		testing.expect_value(t, cfg.map_cfg.max_file_size, DEFAULT_MAP_MAX_FILE_SIZE)
		testing.expect_value(t, len(cfg.map_cfg.test_patterns), 3)
		testing.expect_value(t, cfg.map_cfg.test_patterns[0], "**/*.test.*")
		testing.expect_value(t, cfg.map_cfg.test_patterns[1], "**/*.spec.*")
		testing.expect_value(t, cfg.map_cfg.test_patterns[2], "**/__tests__/**")
		testing.expect_value(t, len(cfg.map_cfg.entry_points), 0)
	}

	// 3. Empty [map] table is valid and populates every field with canonical defaults.
	{
		empty_map := VALID_WORKSPACE_ONLY + "\n[map]\n"
		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)empty_map, alloc)
		defer config_destroy(&cfg)
		testing.expect_value(t, st, Load_Status.Ok)
		testing.expect(t, cfg.valid)
		testing.expect(t, cfg.has_map)
		testing.expect_value(t, cfg.workspace.cache_dir, DEFAULT_WORKSPACE_CACHE_DIR)
		testing.expect_value(t, cfg.map_cfg.include_locals, false)
		testing.expect_value(t, cfg.map_cfg.max_file_size, DEFAULT_MAP_MAX_FILE_SIZE)
		testing.expect_value(t, len(cfg.map_cfg.test_patterns), 3)
		testing.expect_value(t, len(cfg.map_cfg.entry_points), 0)
	}

	// 4. Partial [map] overrides only provided keys while omitted keys retain defaults.
	{
		partial_map := VALID_WORKSPACE_ONLY + `
[map]
max_file_size = 1048576
`
		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)partial_map, alloc)
		defer config_destroy(&cfg)
		testing.expect_value(t, st, Load_Status.Ok)
		testing.expect(t, cfg.valid)
		testing.expect(t, cfg.has_map)
		testing.expect_value(t, cfg.workspace.cache_dir, DEFAULT_WORKSPACE_CACHE_DIR)
		testing.expect_value(t, cfg.map_cfg.include_locals, false)
		testing.expect_value(t, cfg.map_cfg.max_file_size, i64(1048576))
		testing.expect_value(t, len(cfg.map_cfg.test_patterns), 3)
		testing.expect_value(t, len(cfg.map_cfg.entry_points), 0)
	}

	// 5. Explicitly setting test_patterns = [] clears the default test patterns.
	{
		clear_tests := VALID_WORKSPACE_ONLY + `
[map]
test_patterns = []
`
		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)clear_tests, alloc)
		defer config_destroy(&cfg)
		testing.expect_value(t, st, Load_Status.Ok)
		testing.expect(t, cfg.valid)
		testing.expect(t, cfg.has_map)
		testing.expect_value(t, len(cfg.map_cfg.test_patterns), 0)
	}
}

@(test)
test_map_full_config_normalization_and_bounds :: proc(t: ^testing.T) {
	alloc := context.allocator

	// 1. Full [workspace].cache_dir + [map] with all 4 keys, min boundary max_file_size = 1024, and cache_dir normalization.
	{
		src := `[workspace]
include = ["src/**"]
ignore = [".git/**", "node_modules/**"]
cache_dir = "./.mimir/map-cache/"
respect_gitignore = true
threads = 0

[map]
include_locals = true
max_file_size = 1024
test_patterns = ["tests/**", "**/*.unit.ts"]
entry_points = ["src/main.ts", "src/routes/**/+page.svelte"]
`
		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)src, alloc)
		defer config_destroy(&cfg)
		testing.expect_value(t, st, Load_Status.Ok)
		testing.expect(t, cfg.valid)
		testing.expect(t, cfg.has_map)
		testing.expect_value(t, cfg.workspace.cache_dir, ".mimir/map-cache")
		testing.expect_value(t, cfg.map_cfg.include_locals, true)
		testing.expect_value(t, cfg.map_cfg.max_file_size, MIN_MAP_MAX_FILE_SIZE)
		testing.expect_value(t, len(cfg.map_cfg.test_patterns), 2)
		if len(cfg.map_cfg.test_patterns) == 2 {
			testing.expect_value(t, cfg.map_cfg.test_patterns[0], "tests/**")
			testing.expect_value(t, cfg.map_cfg.test_patterns[1], "**/*.unit.ts")
		}
		testing.expect_value(t, len(cfg.map_cfg.entry_points), 2)
		if len(cfg.map_cfg.entry_points) == 2 {
			testing.expect_value(t, cfg.map_cfg.entry_points[0], "src/main.ts")
			testing.expect_value(t, cfg.map_cfg.entry_points[1], "src/routes/**/+page.svelte")
		}
	}

	// 2. Max boundary max_file_size = 64 MiB and nested/backslash/redundant-slash [workspace].cache_dir normalization.
	{
		src := `[workspace]
include = ["src/**"]
ignore = [".git/**", "node_modules/**"]
cache_dir = '././.cache//sub/./idx\\v1///'
respect_gitignore = true
threads = 0

[map]
max_file_size = 67108864
`
		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)src, alloc)
		defer config_destroy(&cfg)
		testing.expect_value(t, st, Load_Status.Ok)
		testing.expect(t, cfg.valid)
		testing.expect_value(t, cfg.workspace.cache_dir, ".cache/sub/idx/v1")
		testing.expect_value(t, cfg.map_cfg.max_file_size, MAX_MAP_MAX_FILE_SIZE)
	}

	// 3. Valid names containing ".git" as prefix (not ".git" itself) or ".." inside segment are allowed.
	{
		src := `[workspace]
include = ["src/**"]
ignore = [".git/**", "node_modules/**"]
cache_dir = ".github/foo..bar/cache"
respect_gitignore = true
threads = 0
`
		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)src, alloc)
		defer config_destroy(&cfg)
		testing.expect_value(t, st, Load_Status.Ok)
		testing.expect(t, cfg.valid)
		testing.expect_value(t, cfg.workspace.cache_dir, ".github/foo..bar/cache")
	}
}

@(test)
test_map_negative_validation :: proc(t: ^testing.T) {
	alloc := context.allocator

	// 1. Non-table top-level map -> X9108.
	{
		src := "map = true\n\n" + VALID_WORKSPACE_ONLY
		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)src, alloc)
		defer config_destroy(&cfg)
		testing.expect_value(t, st, Load_Status.Invalid)
		testing.expect_value(t, cfg.diags.error_count, u32(1))
		if len(cfg.diags.items) == 1 {
			testing.expect_value(t, cfg.diags.items[0].code, DIAG_X_CFG_TYPE_MISMATCH)
		}
	}

	// 2. Unknown section typo [mpa] (X9104), moved [map].cache_dir (X9105 with migration hint), and unknown keys inside [map]/[workspace].
	{
		src := `[workspace]
include = ["src/**"]
ignore = [".git/**"]
cach_dir = ".mimir/cache"
respect_gitignore = true
threads = 0

[mpa]
include_locals = true

[map]
cache_dir = ".mimir/cache"
includ_locals = true
completely_unknown_opt = 1
`
		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)src, alloc)
		defer config_destroy(&cfg)
		testing.expect_value(t, st, Load_Status.Invalid)
		testing.expect_value(t, cfg.diags.error_count, u32(5))

		saw_mpa := false
		saw_ws_cach_dir := false
		saw_map_cache_dir := false
		saw_includ_locals := false
		saw_unknown := false
		for &d in cfg.diags.items {
			switch d.found {
			case "mpa":
				saw_mpa = true
				testing.expect_value(t, d.code, DIAG_X_CFG_UNKNOWN_SECTION)
				testing.expect_value(t, diag.diag_fix_count(&d), 1)
				testing.expect_value(t, diag.diag_fix_edits(&d)[0].replacement, "map")
			case "cach_dir":
				saw_ws_cach_dir = true
				testing.expect_value(t, d.code, DIAG_X_CFG_UNKNOWN_KEY)
				testing.expect_value(t, diag.diag_fix_count(&d), 1)
				testing.expect_value(t, diag.diag_fix_edits(&d)[0].replacement, "cache_dir")
			case "cache_dir":
				saw_map_cache_dir = true
				testing.expect_value(t, d.code, DIAG_X_CFG_UNKNOWN_KEY)
				testing.expect_value(
					t,
					d.hint,
					"cache_dir moved from [map] to [workspace]; move it under [workspace] or run 'mimir config sync --merge'",
				)
			case "includ_locals":
				saw_includ_locals = true
				testing.expect_value(t, d.code, DIAG_X_CFG_UNKNOWN_KEY)
				testing.expect_value(t, diag.diag_fix_count(&d), 1)
				testing.expect_value(t, diag.diag_fix_edits(&d)[0].replacement, "include_locals")
			case "completely_unknown_opt":
				saw_unknown = true
				testing.expect_value(t, d.code, DIAG_X_CFG_UNKNOWN_KEY)
				testing.expect_value(t, diag.diag_fix_count(&d), 0)
			}
		}
		testing.expect(t, saw_mpa)
		testing.expect(t, saw_ws_cach_dir)
		testing.expect(t, saw_map_cache_dir)
		testing.expect(t, saw_includ_locals)
		testing.expect(t, saw_unknown)
	}

	// 3. Wrong types on [workspace].cache_dir and all 4 [map] keys -> 5 DIAG_X_CFG_TYPE_MISMATCH (X9108).
	{
		src := `[workspace]
include = ["src/**"]
ignore = [".git/**"]
cache_dir = 123
respect_gitignore = true
threads = 0

[map]
include_locals = "yes"
max_file_size = "4096"
test_patterns = "**/*.test.*"
entry_points = "src/index.ts"
`
		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)src, alloc)
		defer config_destroy(&cfg)
		testing.expect_value(t, st, Load_Status.Invalid)
		testing.expect_value(t, cfg.diags.error_count, u32(5))
		for d in cfg.diags.items {
			testing.expect_value(t, d.code, DIAG_X_CFG_TYPE_MISMATCH)
		}
	}

	// 4. Out-of-range max_file_size (100, 1023, -1, 67108865, 999999999) -> X9109.
	oob_sizes := [?]string{"100", "1023", "-1", "67108865", "999999999"}
	for sz in oob_sizes {
		src, err := strings.concatenate({VALID_WORKSPACE_ONLY, "\n[map]\nmax_file_size = ", sz, "\n"}, alloc)
		testing.expect_value(t, err, mem.Allocator_Error.None)
		defer delete(src, alloc)

		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)src, alloc)
		defer config_destroy(&cfg)
		testing.expect_value(t, st, Load_Status.Invalid)
		testing.expect_value(t, cfg.diags.error_count, u32(1))
		if len(cfg.diags.items) == 1 {
			testing.expect_value(t, cfg.diags.items[0].code, DIAG_X_CFG_VALUE_OUT_OF_RANGE)
			testing.expect_value(t, cfg.diags.items[0].found, sz)
		}
	}

	// 5. Invalid globs in test_patterns and entry_points -> X9110.
	{
		src := VALID_WORKSPACE_ONLY + `
[map]
test_patterns = ["[unclosed", ""]
entry_points = ["{a,b", "[z-a]"]
`
		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)src, alloc)
		defer config_destroy(&cfg)
		testing.expect_value(t, st, Load_Status.Invalid)
		testing.expect_value(t, cfg.diags.error_count, u32(4))
		for d in cfg.diags.items {
			testing.expect_value(t, d.code, DIAG_X_CFG_INVALID_GLOB)
		}
	}

	// 6. Forbidden cache_dir values -> direct validator + end-to-end X9114.
	forbidden_dirs := [?]string{
		"",
		".",
		"./",
		"./.",
		"././.",
		`.\`,
		"..",
		"../escape",
		"/abs",
		"/abs/cache",
		`\abs\cache`,
		`C:\cache`,
		"c:cache",
		".git",
		".git/",
		".git/cache",
		"./.git",
		"./.git/cache",
		".GIT/cache",
		`\.git`,
		"a/../b",
		"a/b/..",
		`a\..\b`,
		"a\x00b",
		"a\nb",
		"a\x01b",
		"a\x7fb",
	}
	for bad in forbidden_dirs {
		_, _, ok, _ := _validate_cache_dir(bad)
		testing.expectf(t, !ok, "expected cache_dir %q to be rejected", bad)
	}

	toml_forbidden_dirs := [?]string{
		`""`,
		`"."`,
		`"./"`,
		`"../escape"`,
		`"/abs"`,
		`".git"`,
		`".git/cache"`,
		`"./.git/cache"`,
		`"a/../b"`,
		`'C:\cache'`,
		`"a\nb"`,
		`"a\u0000b"`,
		`"a\u001fb"`,
	}
	for lit in toml_forbidden_dirs {
		src, err := strings.concatenate({
			"[workspace]\ninclude = [\"src/**\"]\nignore = [\".git/**\"]\ncache_dir = ",
			lit,
			"\nrespect_gitignore = true\nthreads = 0\n",
		}, alloc)
		testing.expect_value(t, err, mem.Allocator_Error.None)
		defer delete(src, alloc)

		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)src, alloc)
		defer config_destroy(&cfg)
		testing.expect_value(t, st, Load_Status.Invalid)
		testing.expect_value(t, cfg.diags.error_count, u32(1))
		if len(cfg.diags.items) == 1 {
			testing.expect_value(t, cfg.diags.items[0].code, DIAG_X_CFG_INVALID_PATH)
		}
	}

	// 7. [map] inside [[overrides]] is strictly rejected with DIAG_X_CFG_INVALID_OVERRIDE (X9111).
	{
		src := VALID_WORKSPACE_ONLY + `
[[overrides]]
files = ["src/**"]
[overrides.map]
include_locals = true
`
		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)src, alloc)
		defer config_destroy(&cfg)
		testing.expect_value(t, st, Load_Status.Invalid)
		testing.expect_value(t, cfg.diags.error_count, u32(1))
		if len(cfg.diags.items) == 1 {
			testing.expect_value(t, cfg.diags.items[0].code, DIAG_X_CFG_INVALID_OVERRIDE)
			testing.expect_value(t, cfg.diags.items[0].found, "map")
		}
	}
}

@(test)
test_config_template_resolve_and_four_states :: proc(t: ^testing.T) {
	alloc := context.allocator

	// 1. Embedded canonical template is non-empty and passes strict validation.
	emb := default_mimir_config_template()
	testing.expect(t, len(emb) > 0)
	{
		cfg, st := parse_and_validate_bytes("templates/mimir.toml", transmute([]u8)emb, alloc)
		defer config_destroy(&cfg)
		testing.expect_value(t, st, Load_Status.Ok)
		testing.expect(t, cfg.valid)
	}

	// 2. resolve_mimir_config_template with empty path succeeds (central or embedded fallback) with real source_label.
	{
		rt := resolve_mimir_config_template("", alloc)
		defer resolved_template_destroy(&rt)
		testing.expect_value(t, rt.status, Template_Load_Status.Ok)
		testing.expect(t, len(rt.content) > 0)
		testing.expect(t, len(rt.source_label) > 0)
	}

	// 3. resolve_mimir_config_template with explicit path, missing path, and directory.
	tmp_root, tmp_err := os.make_directory_temp("", "mimir-cfg-tpl-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	custom_tpl, _ := os.join_path({tmp_root, "custom.toml"}, alloc)
	defer delete(custom_tpl, alloc)
	testing.expect_value(t, os.write_entire_file(custom_tpl, VALID_WORKSPACE_ONLY), nil)

	{
		rt := resolve_mimir_config_template(custom_tpl, alloc)
		defer resolved_template_destroy(&rt)
		testing.expect_value(t, rt.status, Template_Load_Status.Ok)
		testing.expect(t, rt.content_owned)
		testing.expect_value(t, rt.content, VALID_WORKSPACE_ONLY)
		testing.expect_value(t, rt.source_label, custom_tpl)
	}
	{
		missing_p, _ := os.join_path({tmp_root, "does-not-exist.toml"}, alloc)
		defer delete(missing_p, alloc)
		rt := resolve_mimir_config_template(missing_p, alloc)
		defer resolved_template_destroy(&rt)
		testing.expect(t, !rt.content_owned)
		testing.expect_value(t, rt.status, Template_Load_Status.Not_Found)
	}
	{
		rt := resolve_mimir_config_template(tmp_root, alloc)
		defer resolved_template_destroy(&rt)
		testing.expect(t, !rt.content_owned)
		testing.expect_value(t, rt.status, Template_Load_Status.IO_Error)
	}

	// 4. All 4 template sync states including legacy files without hash header.
	tpl_v1 := VALID_WORKSPACE_ONLY
	tpl_v2 := emb

	stamped_v1, err1 := stamp_managed_template(tpl_v1, alloc)
	testing.expect_value(t, err1, mem.Allocator_Error.None)
	defer delete(stamped_v1, alloc)

	stamped_v2, err2 := stamp_managed_template(tpl_v2, alloc)
	testing.expect_value(t, err2, mem.Allocator_Error.None)
	defer delete(stamped_v2, alloc)

	modified_v2, err3 := strings.concatenate({stamped_v2, "\n# user edit\n"}, alloc)
	testing.expect_value(t, err3, mem.Allocator_Error.None)
	defer delete(modified_v2, alloc)

	testing.expect_value(t, inspect_managed_template(stamped_v2, tpl_v2), Managed_Template_Status.Up_To_Date)
	testing.expect_value(t, inspect_managed_template(tpl_v2, tpl_v2), Managed_Template_Status.Up_To_Date)
	testing.expect_value(t, inspect_managed_template(stamped_v1, tpl_v2), Managed_Template_Status.Clean_Outdated)
	testing.expect_value(t, inspect_managed_template(modified_v2, tpl_v2), Managed_Template_Status.Modified_By_User)
	testing.expect_value(t, inspect_managed_template(tpl_v1, tpl_v2), Managed_Template_Status.Unmanaged)

	testing.expect_value(t, managed_template_status_name(.Up_To_Date), "up_to_date")
	testing.expect_value(t, managed_template_status_name(.Clean_Outdated), "clean_outdated")
	testing.expect_value(t, managed_template_status_name(.Modified_By_User), "modified_by_user")
	testing.expect_value(t, managed_template_status_name(.Unmanaged), "unmanaged")
}

@(test)
test_config_diff_all_four_categories :: proc(t: ^testing.T) {
	alloc := context.allocator

	// 1. Canonical template vs itself (stamped) -> 0 diffs in all 4 categories!
	emb := default_mimir_config_template()
	stamped_emb, s_err := stamp_managed_template(emb, alloc)
	testing.expect_value(t, s_err, mem.Allocator_Error.None)
	defer delete(stamped_emb, alloc)
	{
		d := compute_config_diff(stamped_emb, emb, {}, alloc)
		defer config_diff_destroy(&d)
		testing.expect_value(t, d.template_status, Managed_Template_Status.Up_To_Date)
		testing.expect_value(t, d.missing_required_count, 0)
		testing.expect_value(t, d.missing_optional_count, 0)
		testing.expect_value(t, d.unknown_count, 0)
		testing.expect_value(t, d.customized_count, 0)
		testing.expect(t, !config_diff_has_actionable(&d))
		testing.expect_value(t, len(d.items), 0)
	}

	// 2. Rich diff exercising all 4 categories + [[overrides]] + custom lint rule validator.
	// Canonical `templates/mimir.toml` already includes `[map]`.
	tpl_with_map := emb

	proj := `
[workspace]
include = ["src/**", "packages/**"]
ignore = [".git/**", "node_modules/**", "dist/**", "build/**"]
respect_gitignore = true

[fmt]
line_width = 120
indent_style = "space"
indent_width = 2
quotes = "single"
semicolons = "always"
trailing_commas = "all"
html_whitespace = "css"
import_order = ".mimir/fmt/import-order.toml"
old_removed_opt = 42

[lint]
type_aware = true
typos = true
unused = true
entry_points = []
ignore_words = []
plugins = []
warnings_as_errors = false

[lint.rules]
"no-explicit-any" = "off"
"bogus/nonexistent-rule" = "error"

[[overrides]]
files = ["**/*.test.ts"]
[overrides.fmt]
line_width = 80

[legacy_section]
foo = "bar"
`

	rule_checker :: proc "contextless" (name: string) -> bool {
		return name == "no-explicit-any"
	}

	d := compute_config_diff(proj, tpl_with_map, Config_Diff_Options{is_known_lint_rule = rule_checker}, alloc)
	defer config_diff_destroy(&d)

	testing.expect(t, !d.project_parse_error)
	testing.expect(t, !d.template_parse_error)
	testing.expect_value(t, d.template_status, Managed_Template_Status.Unmanaged)
	testing.expect(t, config_diff_has_actionable(&d))

	// Missing_Required: workspace.threads, fmt.css_order (2)
	testing.expect_value(t, d.missing_required_count, 2)
	// Missing_Optional: workspace.cache_dir, [check], [lint.complexity], [map], [test], [skill] (6)
	testing.expect_value(t, d.missing_optional_count, 6)
	// Unknown_Or_Deprecated: fmt.old_removed_opt, lint.rules.bogus/nonexistent-rule, [legacy_section] (3)
	testing.expect_value(t, d.unknown_count, 3)
	// Customized: workspace.include, fmt.line_width, fmt.quotes, lint.rules.no-explicit-any, overrides[0] (5)
	testing.expect_value(t, d.customized_count, 5)

	// Verify deterministic ordering: workspace -> check -> fmt -> lint -> map -> test -> skill -> overrides -> legacy_section.
	saw_ws_threads := false
	saw_fmt_css_order := false
	saw_missing_check := false
	saw_missing_map := false
	saw_missing_test := false
	saw_missing_skill := false
	saw_unknown_fmt := false
	saw_unknown_rule := false
	saw_unknown_sec := false
	saw_custom_override := false
	last_order := -1
	for it in d.items {
		sec_rank := 99
		switch it.section {
		case "workspace":
			sec_rank = 0
		case "check":
			sec_rank = 1
		case "fmt":
			sec_rank = 2
		case "lint", "lint.rules", "lint.complexity":
			sec_rank = 3
		case "map":
			sec_rank = 4
		case "test", "test.mutate", "test.fuzz", "test.e2e", "test.e2e.chaos":
			sec_rank = 5
		case "skill":
			sec_rank = 6
		case "overrides":
			sec_rank = 7
		case "legacy_section":
			sec_rank = 8
		}
		testing.expectf(t, sec_rank >= last_order, "expected deterministic schema section ordering, got %s after rank %d", it.section, last_order)
		last_order = sec_rank

		if it.category == .Missing_Required && it.section == "workspace" && it.key == "threads" {
			saw_ws_threads = true
			testing.expect_value(t, it.default_val, "0")
		}
		if it.category == .Missing_Required && it.section == "fmt" && it.key == "css_order" {
			saw_fmt_css_order = true
			testing.expect_value(t, it.default_val, `".mimir/fmt/css-order.toml"`)
		}
		if it.category == .Missing_Optional && it.section == "check" && it.is_section {
			saw_missing_check = true
		}
		if it.category == .Missing_Optional && it.section == "map" && it.is_section {
			saw_missing_map = true
		}
		if it.category == .Missing_Optional && it.section == "test" && it.is_section {
			saw_missing_test = true
			testing.expect(t, strings.contains(it.default_val, "[test]"))
			testing.expect(t, strings.contains(it.default_val, "[test.mutate]"))
			testing.expect(t, strings.contains(it.default_val, "[test.fuzz]"))
			testing.expect(t, strings.contains(it.default_val, "[test.e2e]"))
		}
		if it.category == .Missing_Optional && it.section == "skill" && it.is_section {
			saw_missing_skill = true
			testing.expect(t, strings.contains(it.default_val, "[skill]"))
		}
		if it.category == .Unknown_Or_Deprecated && it.section == "fmt" && it.key == "old_removed_opt" {
			saw_unknown_fmt = true
		}
		if it.category == .Unknown_Or_Deprecated && it.section == "lint.rules" && it.key == "bogus/nonexistent-rule" {
			saw_unknown_rule = true
		}
		if it.category == .Unknown_Or_Deprecated && it.section == "legacy_section" && it.is_section {
			saw_unknown_sec = true
		}
		if it.category == .Customized && it.section == "overrides" && it.key == "[0]" {
			saw_custom_override = true
			testing.expect_value(t, it.current_val, `["**/*.test.ts"]`)
		}
	}
	testing.expect(t, saw_ws_threads)
	testing.expect(t, saw_fmt_css_order)
	testing.expect(t, saw_missing_check)
	testing.expect(t, saw_missing_map)
	testing.expect(t, saw_missing_test)
	testing.expect(t, saw_missing_skill)
	testing.expect(t, saw_unknown_fmt)
	testing.expect(t, saw_unknown_rule)
	testing.expect(t, saw_unknown_sec)
	testing.expect(t, saw_custom_override)
}

@(test)
test_config_merge_preserves_comments_values_and_overrides :: proc(t: ^testing.T) {
	alloc := context.allocator

	emb := default_mimir_config_template()
	// Canonical `templates/mimir.toml` already includes `[map]`.
	tpl_with_map := emb

	// User-modified file with stale SHA-256 header, comments, inline comments, [lint.rules], and [[overrides]].
	user_cfg := "# mimir-template-sha256: 0000000000000000000000000000000000000000000000000000000000000000\n" +
		"# Top project header comment\n" +
		"[workspace]\n" +
		"include = [\"src/**\", \"app/**\"] # keep app!\n" +
		"ignore = [\".git/**\", \"node_modules/**\"]\n" +
		"respect_gitignore = true # gitignore enabled\n" +
		"\n" +
		"# Formatter preferences\n" +
		"[fmt]\n" +
		"line_width = 120 # custom wide lines\n" +
		"indent_style = \"space\"\n" +
		"indent_width = 4\n" +
		"quotes = \"single\"\n" +
		"semicolons = \"as_needed\"\n" +
		"trailing_commas = \"none\"\n" +
		"html_whitespace = \"strict\"\n" +
		"import_order = \"\" # disabled intentionally\n" +
		"\n" +
		"[lint]\n" +
		"type_aware = true\n" +
		"typos = false\n" +
		"unused = true\n" +
		"entry_points = [\"src/main.ts\"]\n" +
		"ignore_words = [\"sveltekit\"]\n" +
		"plugins = []\n" +
		"# comment right before lint.rules\n" +
		"\n" +
		"[lint.rules]\n" +
		"\"no-explicit-any\" = \"warn\"\n" +
		"\n" +
		"# Custom test overrides (must stay attached to overrides!)\n" +
		"[[overrides]]\n" +
		"files = [\"**/*.test.ts\"]\n" +
		"[overrides.fmt]\n" +
		"line_width = 80\n"

	// 1. `--required-only` merge: ONLY inserts missing required keys (`workspace.threads`, `fmt.css_order`, `lint.warnings_as_errors`).
	//    NEVER inserts optional `[check]` or `[map]`, and preserves ALL comments, values, and `[[overrides]]`.
	{
		mres := merge_config_with_template("mimir.toml", user_cfg, tpl_with_map, Config_Merge_Options{required_only = true}, alloc)
		defer config_merge_result_destroy(&mres)

		testing.expect_value(t, mres.status, Config_Merge_Status.Ok)
		testing.expect_value(t, mres.added_keys, 3)
		testing.expect_value(t, mres.added_sections, 0)
		testing.expect(t, mres.validated_cfg.valid)
		testing.expect_value(t, mres.validated_cfg.fmt.line_width, 120)
		testing.expect_value(t, mres.validated_cfg.fmt.indent_width, 4)
		testing.expect_value(t, mres.validated_cfg.fmt.quotes, Fmt_Quote_Style.Single)
		testing.expect_value(t, mres.validated_cfg.fmt.import_order, "")
		testing.expect_value(t, mres.validated_cfg.fmt.css_order, ".mimir/fmt/css-order.toml")
		testing.expect_value(t, mres.validated_cfg.workspace.threads, 0)
		testing.expect_value(t, mres.validated_cfg.lint.warnings_as_errors, false)
		testing.expect(t, !mres.validated_cfg.has_check, "--required-only must NOT add optional [check]")
		testing.expect(t, !mres.validated_cfg.has_map, "--required-only must NOT add optional [map]")
		testing.expect(t, !mres.validated_cfg.has_test, "--required-only must NOT add optional [test]")
		testing.expect(t, !mres.validated_cfg.has_skill, "--required-only must NOT add optional [skill]")

		// Verify comments, inline comments, and overrides preserved verbatim.
		testing.expect(t, strings.contains(mres.merged, "# Top project header comment"))
		testing.expect(t, strings.contains(mres.merged, `include = ["src/**", "app/**"] # keep app!`))
		testing.expect(t, strings.contains(mres.merged, "line_width = 120 # custom wide lines"))
		testing.expect(t, strings.contains(mres.merged, "# comment right before lint.rules"))
		testing.expect(t, strings.contains(mres.merged, "# Custom test overrides (must stay attached to overrides!)"))

		// Verify `warnings_as_errors = false` was inserted BEFORE `[lint.rules]`.
		wae_idx := strings.index(mres.merged, "warnings_as_errors = false")
		rules_idx := strings.index(mres.merged, "[lint.rules]")
		testing.expect(t, wae_idx >= 0 && rules_idx > wae_idx, "lint.warnings_as_errors must be inserted before [lint.rules]")

		// Header must NOT be forged to look clean.
		testing.expect_value(t, inspect_managed_template(mres.merged, tpl_with_map), Managed_Template_Status.Modified_By_User)

		// Idempotency: second --required-only merge is a strict no-op!
		mres2 := merge_config_with_template("mimir.toml", mres.merged, tpl_with_map, Config_Merge_Options{required_only = true}, alloc)
		defer config_merge_result_destroy(&mres2)
		testing.expect_value(t, mres2.status, Config_Merge_Status.No_Changes)
		testing.expect_value(t, mres2.added_keys, 0)
		testing.expect_value(t, mres2.added_sections, 0)
	}

	// 2. Full additive merge: inserts missing keys AND missing `[check]` + `[lint.complexity]` + `[map]` + `[test]` + `[skill]` BEFORE `# Custom test overrides` + `[[overrides]]`.
	{
		mres := merge_config_with_template("mimir.toml", user_cfg, tpl_with_map, Config_Merge_Options{required_only = false}, alloc)
		defer config_merge_result_destroy(&mres)

		testing.expect_value(t, mres.status, Config_Merge_Status.Ok)
		testing.expect_value(t, mres.added_keys, 4)
		testing.expect_value(t, mres.added_sections, 5)
		testing.expect(t, mres.validated_cfg.valid)
		testing.expect(t, mres.validated_cfg.has_check)
		testing.expect(t, mres.validated_cfg.has_map)
		testing.expect(t, mres.validated_cfg.has_test)
		testing.expect(t, mres.validated_cfg.has_skill)
		testing.expect(t, mres.validated_cfg.test.has_mutate)
		testing.expect(t, mres.validated_cfg.test.has_fuzz)
		testing.expect(t, mres.validated_cfg.test.has_e2e)
		testing.expect_value(t, mres.validated_cfg.test.coverage_provider, Test_Coverage_Provider.Mimir_V8)
		testing.expect_value(t, len(mres.validated_cfg.overrides), 1)
		testing.expect_value(t, mres.validated_cfg.fmt.line_width, 120)

		// Verify inserted sections (including [test.mutate], [test.fuzz], [test.e2e], [skill]) appear BEFORE `# Custom test overrides` and `[[overrides]]`.
		check_idx := strings.index(mres.merged, "[check]")
		map_idx := strings.index(mres.merged, "[map]")
		test_idx := strings.index(mres.merged, "[test]")
		mut_idx := strings.index(mres.merged, "[test.mutate]")
		fuzz_idx := strings.index(mres.merged, "[test.fuzz]")
		e2e_idx := strings.index(mres.merged, "[test.e2e]")
		skill_idx := strings.index(mres.merged, "[skill]")
		ov_comment_idx := strings.index(mres.merged, "# Custom test overrides")
		ov_idx := strings.index(mres.merged, "[[overrides]]")
		testing.expect(t, check_idx >= 0 && map_idx > check_idx && test_idx > map_idx && mut_idx > test_idx && fuzz_idx > mut_idx && e2e_idx > fuzz_idx && skill_idx > e2e_idx && ov_comment_idx > skill_idx && ov_idx > ov_comment_idx)

		// Idempotency: second full merge is a strict no-op!
		mres2 := merge_config_with_template("mimir.toml", mres.merged, tpl_with_map, Config_Merge_Options{required_only = false}, alloc)
		defer config_merge_result_destroy(&mres2)
		testing.expect_value(t, mres2.status, Config_Merge_Status.No_Changes)
		testing.expect_value(t, mres2.added_keys, 0)
		testing.expect_value(t, mres2.added_sections, 0)
	}
}

@(test)
test_config_merge_prewrite_validation_and_unified_diff :: proc(t: ^testing.T) {
	alloc := context.allocator
	emb := default_mimir_config_template()

	// 1. Config with an unknown key fails strict pre-write validation with X9105.
	{
		bad_cfg := `[workspace]
include = ["src/**"]
ignore = [".git/**"]
respect_gitignore = true
unknown_legacy_flag = true
`
		mres := merge_config_with_template("mimir.toml", bad_cfg, emb, Config_Merge_Options{required_only = true}, alloc)
		defer config_merge_result_destroy(&mres)
		testing.expect_value(t, mres.status, Config_Merge_Status.Validation_Failed)
		testing.expect(t, !mres.validated_cfg.valid)
		testing.expect(t, mres.validated_cfg.diags.error_count > 0)
		saw_unknown := false
		for d in mres.validated_cfg.diags.items {
			if d.code == DIAG_X_CFG_UNKNOWN_KEY {
				saw_unknown = true
			}
		}
		testing.expect(t, saw_unknown)
	}

	// 2. Broken TOML syntax returns .Project_Parse_Error cleanly.
	{
		broken := "[workspace\ninclude = [\n"
		mres := merge_config_with_template("mimir.toml", broken, emb, {}, alloc)
		defer config_merge_result_destroy(&mres)
		testing.expect_value(t, mres.status, Config_Merge_Status.Project_Parse_Error)
		testing.expect(t, mres.validated_cfg.diags.error_count > 0)
	}

	// 3. Missing required [workspace] is synthesized/inserted even under --required-only.
	{
		no_ws := `[[overrides]]
files = ["**/*.test.ts"]
[overrides.fmt]
line_width = 80
`
		mres := merge_config_with_template("mimir.toml", no_ws, emb, Config_Merge_Options{required_only = true}, alloc)
		defer config_merge_result_destroy(&mres)
		testing.expect_value(t, mres.status, Config_Merge_Status.Ok)
		testing.expect_value(t, mres.added_sections, 1)
		testing.expect(t, mres.validated_cfg.valid)
		testing.expect(t, mres.validated_cfg.has_workspace)
		testing.expect_value(t, len(mres.validated_cfg.overrides), 1)
		testing.expect(t, strings.index(mres.merged, "[workspace]") < strings.index(mres.merged, "[[overrides]]"))
	}

	// 4. Unified diff preview helper: empty on equal strings, standard hunks on diff.
	{
		sb: strings.Builder
		strings.builder_init(&sb, alloc)
		defer strings.builder_destroy(&sb)

		err_eq := write_config_unified_diff(strings.to_writer(&sb), "mimir.toml", VALID_WORKSPACE_ONLY, VALID_WORKSPACE_ONLY, alloc)
		testing.expect_value(t, err_eq, io.Error.None)
		testing.expect_value(t, strings.to_string(sb), "")

		old_s := "[workspace]\ninclude = [\"src/**\"]\nignore = [\".git/**\"]\nrespect_gitignore = true\n"
		new_s := "[workspace]\ninclude = [\"src/**\"]\nignore = [\".git/**\"]\nrespect_gitignore = true\nthreads = 0\n"
		err_diff := write_config_unified_diff(strings.to_writer(&sb), "mimir.toml", old_s, new_s, alloc)
		testing.expect_value(t, err_diff, io.Error.None)
		out := strings.to_string(sb)
		testing.expect(t, strings.contains(out, "--- a/mimir.toml\n"))
		testing.expect(t, strings.contains(out, "+++ b/mimir.toml\n"))
		testing.expect(t, strings.contains(out, "@@ "))
		testing.expect(t, strings.contains(out, "+threads = 0\n"))
	}

	// 5. CRLF-only diff produces empty unified diff (no stray headers).
	{
		sb: strings.Builder
		strings.builder_init(&sb, alloc)
		defer strings.builder_destroy(&sb)
		err_crlf := write_config_unified_diff(strings.to_writer(&sb), "mimir.toml", "a = 1\r\nb = 2\r\n", "a = 1\nb = 2\n", alloc)
		testing.expect_value(t, err_crlf, io.Error.None)
		testing.expect_value(t, strings.to_string(sb), "")
	}
}

@(test)
test_config_merge_toml_forms_bom_crlf_and_edge_cases :: proc(t: ^testing.T) {
	alloc := context.allocator
	emb := default_mimir_config_template()

	// 1. Dotted-key section (`.Implicit_Dotted`): `fmt.line_width = 80` inserts dotted keys cleanly!
	{
		dotted := `fmt.line_width = 80
[workspace]
include = ["src/**"]
ignore = [".git/**"]
respect_gitignore = true
threads = 0
`
		mres := merge_config_with_template("mimir.toml", dotted, emb, Config_Merge_Options{required_only = true}, alloc)
		defer config_merge_result_destroy(&mres)
		testing.expect_value(t, mres.status, Config_Merge_Status.Ok)
		testing.expect(t, mres.validated_cfg.valid)
		testing.expect(t, mres.validated_cfg.has_fmt)
		testing.expect_value(t, mres.validated_cfg.fmt.line_width, 80)
		testing.expect_value(t, mres.validated_cfg.fmt.indent_style, Fmt_Indent_Style.Space)
		testing.expect(t, strings.contains(mres.merged, "fmt.css_order = "))
		testing.expect(t, !strings.contains(mres.merged, "[fmt]"), "must not emit [fmt] header on dotted-key section")
	}

	// 2. Inline-table section (`.Inline`): `workspace = { ... }` inserts missing key inside `{ ... }`!
	{
		inline_cfg := `workspace = { include = ["src/**"], ignore = [".git/**"], respect_gitignore = true } # inline comment
`
		mres := merge_config_with_template("mimir.toml", inline_cfg, emb, Config_Merge_Options{required_only = true}, alloc)
		defer config_merge_result_destroy(&mres)
		testing.expect_value(t, mres.status, Config_Merge_Status.Ok)
		testing.expect(t, mres.validated_cfg.valid)
		testing.expect_value(t, mres.validated_cfg.workspace.threads, 0)
		testing.expect(t, strings.contains(mres.merged, ", threads = 0 } # inline comment"))
	}

	// 3. `[lint.rules]` BEFORE `[lint]` (`.Implicit_Super`): inserts `[lint]` cleanly and validates!
	{
		rules_first := `[workspace]
include = ["src/**"]
ignore = [".git/**"]
respect_gitignore = true
threads = 0

[lint.rules]
"no-explicit-any" = "warn"
`
		mres := merge_config_with_template("mimir.toml", rules_first, emb, Config_Merge_Options{required_only = true}, alloc)
		defer config_merge_result_destroy(&mres)
		testing.expect_value(t, mres.status, Config_Merge_Status.Ok)
		testing.expect(t, mres.validated_cfg.valid)
		testing.expect(t, mres.validated_cfg.has_lint)
		testing.expect_value(t, len(mres.validated_cfg.lint.rules), 1)
	}

	// 4. UTF-8 BOM + `[[overrides]]` on line 1 -> BOM stays at byte 0, `[workspace]` inserted right AFTER BOM!
	{
		bom_ov := "\xEF\xBB\xBF[[overrides]]\nfiles = [\"**/*.test.ts\"]\n[overrides.fmt]\nline_width = 80\n"
		mres := merge_config_with_template("mimir.toml", bom_ov, emb, Config_Merge_Options{required_only = true}, alloc)
		defer config_merge_result_destroy(&mres)
		testing.expect_value(t, mres.status, Config_Merge_Status.Ok)
		testing.expect(t, mres.validated_cfg.valid)
		testing.expect(t, strings.has_prefix(mres.merged, "\xEF\xBB\xBF[workspace]\n"))
		testing.expect(t, strings.index(mres.merged, "[workspace]") < strings.index(mres.merged, "[[overrides]]"))
	}

	// 5. Line-1 `# mimir-template-sha256:` header immediately before `[[overrides]]` stays on line 1!
	{
		hdr_ov := "# mimir-template-sha256: 0000000000000000000000000000000000000000000000000000000000000000\n" +
			"[[overrides]]\nfiles = [\"**/*.test.ts\"]\n[overrides.fmt]\nline_width = 80\n"
		mres := merge_config_with_template("mimir.toml", hdr_ov, emb, Config_Merge_Options{required_only = true}, alloc)
		defer config_merge_result_destroy(&mres)
		testing.expect_value(t, mres.status, Config_Merge_Status.Ok)
		testing.expect(t, strings.has_prefix(mres.merged, MANAGED_TEMPLATE_HASH_PREFIX))
		testing.expect(t, strings.index(mres.merged, "[workspace]") < strings.index(mres.merged, "[[overrides]]"))
	}

	// 6. CRLF + no trailing newline + empty `[fmt]` + multi-line array with inline comments + non-standard section order:
	//    also verifies M5 (no triple newline when EOF key insert and missing section both land at EOF!).
	{
		tpl_with_map := emb

		no_nl_crlf := "[lint]\r\n" +
			"type_aware = true\r\n" +
			"typos = true\r\n" +
			"unused = true\r\n" +
			"entry_points = [\r\n" +
			"  \"src/index.ts\", # main entry\r\n" +
			"]\r\n" +
			"ignore_words = []\r\n" +
			"plugins = []\r\n" +
			"warnings_as_errors = false\r\n" +
			"\r\n" +
			"[workspace]\r\n" +
			"include = [\"src/**\"]\r\n" +
			"ignore = [\".git/**\"]\r\n" +
			"respect_gitignore = true\r\n" +
			"threads = 0\r\n" +
			"\r\n" +
			"[fmt]" // empty section at EOF with NO trailing newline!

		mres := merge_config_with_template("mimir.toml", no_nl_crlf, tpl_with_map, Config_Merge_Options{required_only = false}, alloc)
		defer config_merge_result_destroy(&mres)
		testing.expect_value(t, mres.status, Config_Merge_Status.Ok)
		testing.expect(t, mres.validated_cfg.valid)
		testing.expect(t, mres.validated_cfg.has_fmt)
		testing.expect(t, mres.validated_cfg.has_check)
		testing.expect(t, mres.validated_cfg.has_map)
		testing.expect(t, strings.contains(mres.merged, "# main entry"))
		testing.expect(t, !strings.contains(mres.merged, "\r\n\r\n\r\n"), "must not emit double blank line at EOF")
	}

	// 7. Non-standard inline template preserves custom template values (M7).
	{
		inline_tpl := `workspace = { include = ["app/**"], ignore = ["tmp/**"], cache_dir = ".mimir/custom-cache", respect_gitignore = false, threads = 4 }
map = { include_locals = true }
`
		mres := merge_config_with_template("mimir.toml", VALID_WORKSPACE_ONLY, inline_tpl, {}, alloc)
		defer config_merge_result_destroy(&mres)
		testing.expect_value(t, mres.status, Config_Merge_Status.Ok)
		testing.expect(t, mres.validated_cfg.valid)
		testing.expect(t, mres.validated_cfg.has_map)
		testing.expect_value(t, mres.validated_cfg.workspace.cache_dir, ".mimir/custom-cache")
		testing.expect_value(t, mres.validated_cfg.map_cfg.include_locals, true)
	}
}

@(test)
test_config_diff_invariance_overrides_and_lint_rules_roundtrip :: proc(t: ^testing.T) {
	alloc := context.allocator
	emb := default_mimir_config_template()

	// 1. Formatting invariance: multi-line arrays, single-quoted literal strings, underscored ints, empty multiline array -> 0 Customized!
	{
		reformatted := `[workspace]
include = [
  'src/**',
]
ignore = [
  '.git/**',
  'node_modules/**',
  'dist/**',
  'build/**',
]
respect_gitignore = true
threads = 0_0

[check]
tsconfig = 'tsconfig.json'
svelte = true
astro = true
jsx = true
skip_lib_check = true
warnings_as_errors = false

[fmt]
line_width = 1_00
indent_style = 'space'
indent_width = 2
quotes = 'double'
semicolons = 'always'
trailing_commas = 'all'
html_whitespace = 'css'
import_order = '.mimir/fmt/import-order.toml'
css_order = '.mimir/fmt/css-order.toml'

[lint]
type_aware = true
typos = true
unused = true
entry_points = [
]
ignore_words = [
]
plugins = [
]
warnings_as_errors = false
`
		d := compute_config_diff(reformatted, emb, {}, alloc)
		defer config_diff_destroy(&d)
		testing.expect_value(t, d.missing_required_count, 0)
		testing.expect_value(t, d.missing_optional_count, 0)
		testing.expect_value(t, d.unknown_count, 0)
		testing.expect_value(t, d.customized_count, 0)
		testing.expect(t, !config_diff_has_actionable(&d))
	}

	// 2. Non-overridable keys inside [[overrides]] (B5) + non-table root section (B1) + M6 empty default_val when absent from template.
	{
		bad_ov := VALID_WORKSPACE_ONLY + `
[map]
include_locals = false

[[overrides]]
files = ["src/**"]
[overrides.check]
tsconfig = "tsconfig.other.json"
lib_dir = "./libs"
[overrides.lint]
unused = false
plugins = [".mimir/plugins/a.odin"]
`
		d := compute_config_diff(bad_ov, VALID_WORKSPACE_ONLY, {}, alloc)
		defer config_diff_destroy(&d)
		// 4 non-overridable keys: check.tsconfig, check.lib_dir, lint.unused, lint.plugins.
		testing.expect_value(t, d.unknown_count, 4)
		for it in d.items {
			if it.category == .Customized && it.section == "map" && it.key == "include_locals" {
				testing.expect_value(t, it.default_val, "")
			}
		}
	}
	{
		non_table := "fmt = \"bad\"\n" + VALID_WORKSPACE_ONLY
		d := compute_config_diff(non_table, VALID_WORKSPACE_ONLY, {}, alloc)
		defer config_diff_destroy(&d)
		testing.expect(t, d.has_schema_errors)
		testing.expect(t, config_diff_has_actionable(&d))
	}

	// 3. Template `[lint.rules]` round-trip (B3): `diff` -> `sync --merge` -> `diff` has 0 missing_optional & is idempotent!
	tpl_with_rules, cat_err := strings.concatenate({
		emb,
		"\n\n[lint.rules]\n\"no-explicit-any\" = \"warn\"\n\"no-var\" = \"error\"\n",
	}, alloc)
	testing.expect_value(t, cat_err, mem.Allocator_Error.None)
	defer delete(tpl_with_rules, alloc)

	// 3a. Project has `[lint]` without `[lint.rules]`.
	{
		d1 := compute_config_diff(emb, tpl_with_rules, {}, alloc)
		defer config_diff_destroy(&d1)
		testing.expect_value(t, d1.missing_optional_count, 2)

		m1 := merge_config_with_template("mimir.toml", emb, tpl_with_rules, {}, alloc)
		defer config_merge_result_destroy(&m1)
		testing.expect_value(t, m1.status, Config_Merge_Status.Ok)
		testing.expect_value(t, m1.added_keys, 2)
		testing.expect(t, m1.validated_cfg.valid)
		testing.expect_value(t, len(m1.validated_cfg.lint.rules), 2)

		d2 := compute_config_diff(m1.merged, tpl_with_rules, {}, alloc)
		defer config_diff_destroy(&d2)
		testing.expect_value(t, d2.missing_optional_count, 0)
		testing.expect(t, !config_diff_has_actionable(&d2))

		m2 := merge_config_with_template("mimir.toml", m1.merged, tpl_with_rules, {}, alloc)
		defer config_merge_result_destroy(&m2)
		testing.expect_value(t, m2.status, Config_Merge_Status.No_Changes)
	}

	// 3b. Project already has `[lint.rules]` with one custom rule; merge inserts ONLY the missing template rules!
	{
		proj_one_rule, p_err := strings.concatenate({
			emb,
			"\n\n[lint.rules]\n\"no-explicit-any\" = \"off\"\n",
		}, alloc)
		testing.expect_value(t, p_err, mem.Allocator_Error.None)
		defer delete(proj_one_rule, alloc)

		m1 := merge_config_with_template("mimir.toml", proj_one_rule, tpl_with_rules, {}, alloc)
		defer config_merge_result_destroy(&m1)
		testing.expect_value(t, m1.status, Config_Merge_Status.Ok)
		testing.expect_value(t, m1.added_keys, 1)
		testing.expect(t, m1.validated_cfg.valid)
		testing.expect(t, strings.contains(m1.merged, `"no-explicit-any" = "off"`))
		testing.expect(t, strings.contains(m1.merged, `"no-var" = "error"`))

		d2 := compute_config_diff(m1.merged, tpl_with_rules, {}, alloc)
		defer config_diff_destroy(&d2)
		testing.expect_value(t, d2.missing_optional_count, 0)
		testing.expect(t, !config_diff_has_actionable(&d2))
	}

	// 3c. Project is missing `[lint]` completely -> full merge inserts BOTH `[lint]` AND `[lint.rules]`!
	{
		m1 := merge_config_with_template("mimir.toml", VALID_WORKSPACE_ONLY, tpl_with_rules, {}, alloc)
		defer config_merge_result_destroy(&m1)
		testing.expect_value(t, m1.status, Config_Merge_Status.Ok)
		testing.expect(t, m1.validated_cfg.valid)
		testing.expect_value(t, len(m1.validated_cfg.lint.rules), 2)

		d2 := compute_config_diff(m1.merged, tpl_with_rules, {}, alloc)
		defer config_diff_destroy(&d2)
		testing.expect_value(t, d2.missing_optional_count, 0)
		testing.expect(t, !config_diff_has_actionable(&d2))
	}
}

@(test)
test_boundaries_validation_schema_diff_and_sync :: proc(t: ^testing.T) {
	alloc := context.allocator

	// 1. Valid [[boundaries]]: deny-only (default ignore_type_only=true), allow-only, both + ignore_type_only=false, unnamed.
	valid_toml := `
[workspace]
include = ["src/**"]
ignore = [".git/**", "node_modules/**"]
respect_gitignore = true
threads = 0

[[boundaries]]
name = "ui-no-db"
from = ["src/ui/**"]
deny = ["src/db/**"]

[[boundaries]]
name = "domain-allow"
from = ["src/domain/**"]
allow = ["src/shared/**"]
deny = ["src/domain/internal/**"]
ignore_type_only = false

[[boundaries]]
from = ["src/api/**"]
allow = ["src/domain/**", "src/shared/**"]
`
	{
		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)valid_toml, alloc)
		defer config_destroy(&cfg)
		testing.expect_value(t, st, Load_Status.Ok)
		testing.expect(t, cfg.valid)
		testing.expect_value(t, len(cfg.boundaries), 3)

		testing.expect_value(t, cfg.boundaries[0].name, "ui-no-db")
		testing.expect_value(t, len(cfg.boundaries[0].from), 1)
		testing.expect_value(t, cfg.boundaries[0].from[0], "src/ui/**")
		testing.expect_value(t, len(cfg.boundaries[0].deny), 1)
		testing.expect_value(t, cfg.boundaries[0].deny[0], "src/db/**")
		testing.expect_value(t, len(cfg.boundaries[0].allow), 0)
		testing.expect_value(t, cfg.boundaries[0].ignore_type_only, true)

		testing.expect_value(t, cfg.boundaries[1].name, "domain-allow")
		testing.expect_value(t, len(cfg.boundaries[1].allow), 1)
		testing.expect_value(t, len(cfg.boundaries[1].deny), 1)
		testing.expect_value(t, cfg.boundaries[1].ignore_type_only, false)

		testing.expect_value(t, cfg.boundaries[2].name, "")
		testing.expect_value(t, len(cfg.boundaries[2].allow), 2)
		testing.expect_value(t, cfg.boundaries[2].ignore_type_only, true)
	}

	// 2. Invalid [[boundaries]] cases.
	// 2a. Missing `from` -> X9107.
	{
		bad := VALID_WORKSPACE_ONLY + "\n[[boundaries]]\ndeny = [\"src/db/**\"]\n"
		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)bad, alloc)
		defer config_destroy(&cfg)
		testing.expect_value(t, st, Load_Status.Invalid)
		testing.expect(t, len(cfg.diags.items) >= 1)
		testing.expect_value(t, cfg.diags.items[0].code, DIAG_X_CFG_MISSING_KEY)
	}
	// 2b. Empty `from = []` -> X9111 with tag `config.invalid_boundary` (M6).
	{
		bad := VALID_WORKSPACE_ONLY + "\n[[boundaries]]\nfrom = []\ndeny = [\"src/db/**\"]\n"
		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)bad, alloc)
		defer config_destroy(&cfg)
		testing.expect_value(t, st, Load_Status.Invalid)
		testing.expect_value(t, cfg.diags.items[0].code, DIAG_X_CFG_INVALID_OVERRIDE)
		testing.expect_value(t, cfg.diags.items[0].tag, "config.invalid_boundary")
	}
	// 2b2. Empty `name = ""`, empty `deny = []`, empty `allow = []`, non-table element `boundaries = ["bad"]`.
	{
		bad_name := VALID_WORKSPACE_ONLY + "\n[[boundaries]]\nname = \"\"\nfrom = [\"src/ui/**\"]\ndeny = [\"src/db/**\"]\n"
		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)bad_name, alloc)
		defer config_destroy(&cfg)
		testing.expect_value(t, st, Load_Status.Invalid)
		testing.expect_value(t, cfg.diags.items[0].code, DIAG_X_CFG_VALUE_OUT_OF_RANGE)
	}
	{
		bad_deny := VALID_WORKSPACE_ONLY + "\n[[boundaries]]\nfrom = [\"src/ui/**\"]\ndeny = []\n"
		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)bad_deny, alloc)
		defer config_destroy(&cfg)
		testing.expect_value(t, st, Load_Status.Invalid)
		testing.expect_value(t, cfg.diags.items[0].code, DIAG_X_CFG_INVALID_OVERRIDE)
		testing.expect_value(t, cfg.diags.items[0].tag, "config.invalid_boundary")
	}
	{
		bad_allow := VALID_WORKSPACE_ONLY + "\n[[boundaries]]\nfrom = [\"src/ui/**\"]\nallow = []\n"
		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)bad_allow, alloc)
		defer config_destroy(&cfg)
		testing.expect_value(t, st, Load_Status.Invalid)
		testing.expect_value(t, cfg.diags.items[0].code, DIAG_X_CFG_INVALID_OVERRIDE)
		testing.expect_value(t, cfg.diags.items[0].tag, "config.invalid_boundary")
	}
	{
		bad_elem := "boundaries = [\"bad\"]\n" + VALID_WORKSPACE_ONLY
		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)bad_elem, alloc)
		defer config_destroy(&cfg)
		testing.expect_value(t, st, Load_Status.Invalid)
		testing.expect_value(t, cfg.diags.items[0].code, DIAG_X_CFG_INVALID_OVERRIDE)
		testing.expect_value(t, cfg.diags.items[0].tag, "config.invalid_boundary")

		// Also verify `compute_config_diff` flags non-table array element via `has_schema_errors` (M2).
		emb := default_mimir_config_template()
		d_bad := compute_config_diff(bad_elem, emb, {}, alloc)
		defer config_diff_destroy(&d_bad)
		testing.expect(t, d_bad.has_schema_errors, "non-table boundaries element must set has_schema_errors")
		testing.expect(t, config_diff_has_actionable(&d_bad))
	}
	// 2c. Missing BOTH `deny` and `allow` -> X9107.
	{
		bad := VALID_WORKSPACE_ONLY + "\n[[boundaries]]\nname = \"empty-rule\"\nfrom = [\"src/ui/**\"]\n"
		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)bad, alloc)
		defer config_destroy(&cfg)
		testing.expect_value(t, st, Load_Status.Invalid)
		testing.expect_value(t, cfg.diags.items[0].code, DIAG_X_CFG_MISSING_KEY)
	}
	// 2d. Invalid glob in `deny` -> X9110.
	{
		bad := VALID_WORKSPACE_ONLY + "\n[[boundaries]]\nfrom = [\"src/ui/**\"]\ndeny = [\"src/[z-a]/**\"]\n"
		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)bad, alloc)
		defer config_destroy(&cfg)
		testing.expect_value(t, st, Load_Status.Invalid)
		testing.expect_value(t, cfg.diags.items[0].code, DIAG_X_CFG_INVALID_GLOB)
	}
	// 2e. Unknown key inside `[[boundaries]]` -> X9105 with typo suggestion.
	{
		bad := VALID_WORKSPACE_ONLY + "\n[[boundaries]]\nfrom = [\"src/ui/**\"]\ndeny = [\"src/db/**\"]\ndeny_all = true\n"
		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)bad, alloc)
		defer config_destroy(&cfg)
		testing.expect_value(t, st, Load_Status.Invalid)
		testing.expect_value(t, cfg.diags.items[0].code, DIAG_X_CFG_UNKNOWN_KEY)
	}
	// 2f. `boundaries` inside `[[overrides]]` rejected with X9111.
	{
		bad := VALID_WORKSPACE_ONLY + "\n[[overrides]]\nfiles = [\"src/**\"]\n[overrides.boundaries]\nfrom = [\"src/**\"]\n"
		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)bad, alloc)
		defer config_destroy(&cfg)
		testing.expect_value(t, st, Load_Status.Invalid)
		testing.expect_value(t, cfg.diags.items[0].code, DIAG_X_CFG_INVALID_OVERRIDE)
	}
	// 2g. Non-array `boundaries = 123` -> X9108.
	{
		bad := "boundaries = 123\n" + VALID_WORKSPACE_ONLY
		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)bad, alloc)
		defer config_destroy(&cfg)
		testing.expect_value(t, st, Load_Status.Invalid)
		testing.expect_value(t, cfg.diags.items[0].code, DIAG_X_CFG_TYPE_MISMATCH)
	}

	// 3. Schema writer supports `boundaries` filter AND full schema includes `[[boundaries]]`.
	{
		sb: strings.Builder
		strings.builder_init(&sb, alloc)
		defer strings.builder_destroy(&sb)

		ok, err := write_schema(strings.to_writer(&sb), "boundaries")
		testing.expect(t, ok)
		testing.expect_value(t, err, io.Error.None)
		out := strings.to_string(sb)
		testing.expect(t, strings.contains(out, "[[boundaries]]"))
		testing.expect(t, strings.contains(out, "ignore_type_only"))

		sb_all: strings.Builder
		strings.builder_init(&sb_all, alloc)
		defer strings.builder_destroy(&sb_all)
		ok_all, err_all := write_schema(strings.to_writer(&sb_all), "")
		testing.expect(t, ok_all)
		testing.expect_value(t, err_all, io.Error.None)
		testing.expect(t, strings.contains(strings.to_string(sb_all), "[[boundaries]]"))
	}

	// 4. `compute_config_diff` & `merge_config_with_template` treat `[[boundaries]]` as Customized,
	//    insert missing sections strictly BEFORE `[[boundaries]]`, and preserve comments + boundaries verbatim!
	{
		emb := default_mimir_config_template()
		proj_with_boundaries :=
			"[workspace]\n" +
			"include = [\"src/**\"]\n" +
			"ignore = [\".git/**\", \"node_modules/**\", \"dist/**\", \"build/**\"]\n" +
			"respect_gitignore = true\n" +
			"threads = 0\n" +
			"\n" +
			"# Architecture boundary rules (keep intact!)\n" +
			"[[boundaries]]\n" +
			"name = \"ui-no-db\"\n" +
			"from = [\"src/ui/**\"]\n" +
			"deny = [\"src/db/**\"]\n"

		d := compute_config_diff(proj_with_boundaries, emb, {}, alloc)
		defer config_diff_destroy(&d)
		testing.expect_value(t, d.unknown_count, 0)
		testing.expect(t, d.customized_count >= 1)
		saw_bd_custom := false
		for it in d.items {
			if it.category == .Customized && it.section == "boundaries" && it.key == "[0]" {
				saw_bd_custom = true
				testing.expect_value(t, it.current_val, `["src/ui/**"]`)
			}
		}
		testing.expect(t, saw_bd_custom, "[[boundaries]] must be reported under .Customized")

		m := merge_config_with_template("mimir.toml", proj_with_boundaries, emb, {}, alloc)
		defer config_merge_result_destroy(&m)
		testing.expect_value(t, m.status, Config_Merge_Status.Ok)
		testing.expect(t, m.validated_cfg.valid)
		testing.expect_value(t, len(m.validated_cfg.boundaries), 1)
		testing.expect_value(t, m.validated_cfg.boundaries[0].name, "ui-no-db")
		testing.expect(t, strings.contains(m.merged, "# Architecture boundary rules (keep intact!)\n[[boundaries]]"))

		// Inserted `[lint]` and `[map]` sections must appear BEFORE `[[boundaries]]`!
		idx_lint := strings.index(m.merged, "[lint]")
		idx_bd := strings.index(m.merged, "[[boundaries]]")
		testing.expect(t, idx_lint >= 0 && idx_bd >= 0 && idx_lint < idx_bd, "missing sections must be inserted before [[boundaries]]")

		// Second merge is a clean no-op with 0 actionable diffs.
		d2 := compute_config_diff(m.merged, emb, {}, alloc)
		defer config_diff_destroy(&d2)
		testing.expect(t, !config_diff_has_actionable(&d2))
	}

	// 5. `merge_config_with_template` with BOTH `[[boundaries]]` AND `[[overrides]]` (with comments above both):
	//    missing sections are inserted strictly before the EARLIEST array-of-tables block, preserving both verbatim!
	{
		emb := default_mimir_config_template()
		proj_both :=
			"[workspace]\n" +
			"include = [\"src/**\"]\n" +
			"ignore = [\".git/**\", \"node_modules/**\", \"dist/**\", \"build/**\"]\n" +
			"respect_gitignore = true\n" +
			"threads = 0\n" +
			"\n" +
			"# Boundary comment\n" +
			"[[boundaries]]\n" +
			"name = \"ui-no-db\"\n" +
			"from = [\"src/ui/**\"]\n" +
			"deny = [\"src/db/**\"]\n" +
			"\n" +
			"# Overrides comment\n" +
			"[[overrides]]\n" +
			"files = [\"**/*.test.ts\"]\n" +
			"[overrides.fmt]\n" +
			"line_width = 80\n"

		m := merge_config_with_template("mimir.toml", proj_both, emb, {}, alloc)
		defer config_merge_result_destroy(&m)
		testing.expect_value(t, m.status, Config_Merge_Status.Ok)
		testing.expect(t, m.validated_cfg.valid)
		testing.expect_value(t, len(m.validated_cfg.boundaries), 1)
		testing.expect_value(t, len(m.validated_cfg.overrides), 1)
		testing.expect(t, strings.contains(m.merged, "# Boundary comment\n[[boundaries]]"))
		testing.expect(t, strings.contains(m.merged, "# Overrides comment\n[[overrides]]"))

		idx_map := strings.index(m.merged, "[map]")
		idx_bd := strings.index(m.merged, "# Boundary comment\n[[boundaries]]")
		idx_ov := strings.index(m.merged, "# Overrides comment\n[[overrides]]")
		testing.expect(t, idx_map >= 0 && idx_bd > idx_map && idx_ov > idx_bd)
	}
}

@(test)
test_test_defaults_empty_and_partial :: proc(t: ^testing.T) {
	alloc := context.allocator

	// 1. default_test_config() is strictly zero-alloc (proven with panic_allocator!).
	{
		prev := context.allocator
		context.allocator = runtime.panic_allocator()
		defer context.allocator = prev

		def := default_test_config()
		testing.expect_value(t, def.runner, Test_Runner.Auto)
		testing.expect_value(t, len(def.runner_cmd), 0)
		testing.expect_value(t, len(def.test_patterns), 3)
		testing.expect_value(t, def.timeout_ms, DEFAULT_TEST_TIMEOUT_MS)
		testing.expect_value(t, def.coverage_provider, Test_Coverage_Provider.Mimir_V8)
		testing.expect_value(t, len(def.setup_files), 0)
		testing.expect(t, !def.has_mutate && !def.has_fuzz && !def.has_e2e)

		testing.expect_value(t, len(def.mutate.include), 1)
		testing.expect_value(t, def.mutate.include[0], "src/**")
		testing.expect_value(t, len(def.mutate.exclude), 5)
		testing.expect_value(t, len(def.mutate.mutators), 1)
		testing.expect_value(t, def.mutate.mutators[0], "all")
		testing.expect_value(t, def.mutate.budget, 0)
		testing.expect_value(t, def.mutate.timeout_ms, 5000)
		testing.expect_value(t, def.mutate.timeout_factor, 3)
		testing.expect_value(t, def.mutate.workers, 0)
		testing.expect_value(t, def.mutate.type_check, true)
		testing.expect_value(t, def.mutate.cache, true)
		testing.expect_value(t, def.mutate.dry_run_timeout_ms, 60000)

		testing.expect_value(t, len(def.fuzz.patterns), 2)
		testing.expect_value(t, def.fuzz.default_time_ms, 5000)
		testing.expect_value(t, def.fuzz.default_runs, 5000)
		testing.expect_value(t, def.fuzz.timeout_ms, 250)
		testing.expect_value(t, def.fuzz.allow_throws, "custom")
		testing.expect_value(t, def.fuzz.loader, Test_Fuzz_Loader.Auto)
		testing.expect_value(t, def.fuzz.stub_assets, false)

		testing.expect_value(t, def.e2e.dir, "tests/e2e")
		testing.expect_value(t, len(def.e2e.pattern), 1)
		testing.expect_value(t, def.e2e.pattern[0], "**/*.e2e.toml")
		testing.expect_value(t, def.e2e.url, "http://127.0.0.1:5173")
		testing.expect_value(t, len(def.e2e.start_command), 0)
		testing.expect_value(t, def.e2e.ready_path, "/")
		testing.expect_value(t, def.e2e.ready_contains, "")
		testing.expect_value(t, def.e2e.ready_url_pattern, "")
		testing.expect_value(t, def.e2e.ready_timeout_ms, 30000)
		testing.expect_value(t, def.e2e.reuse_existing_server, false)
		testing.expect_value(t, def.e2e.browser, "")
		testing.expect_value(t, def.e2e.headless, true)
		testing.expect_value(t, def.e2e.no_sandbox, Test_E2E_No_Sandbox.Auto)
		testing.expect_value(t, def.e2e.viewport, "1280x720")
		testing.expect_value(t, def.e2e.testid_attr, "data-testid")
		testing.expect_value(t, def.e2e.action_timeout_ms, 5000)
		testing.expect_value(t, def.e2e.expect_timeout_ms, 5000)
		testing.expect_value(t, def.e2e.navigation_timeout_ms, 30000)
		testing.expect_value(t, def.e2e.launch_timeout_ms, 15000)
		testing.expect_value(t, def.e2e.fail_on_console_error, true)
		testing.expect_value(t, def.e2e.fail_on_network_error, false)
		testing.expect_value(t, len(def.e2e.ignore_console_errors), 0)
		testing.expect_value(t, len(def.e2e.ignore_network_urls), 0)
		testing.expect_value(t, def.e2e.screenshot_on_failure, true)
		testing.expect_value(t, def.e2e.max_runs, 20)
		testing.expect_value(t, def.e2e.idle_timeout_s, 900)
	}

	// 2. Setting ONLY `[test.e2e]\nurl = "http://127.0.0.1:4321"` (no `[test]` header, 0 boilerplate) succeeds!
	{
		minimal_e2e := VALID_WORKSPACE_ONLY + "\n[test.e2e]\nurl = \"http://127.0.0.1:4321\"\n"
		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)minimal_e2e, alloc)
		defer config_destroy(&cfg)
		testing.expect_value(t, st, Load_Status.Ok)
		testing.expect(t, cfg.valid)
		testing.expect(t, cfg.has_test)
		testing.expect(t, cfg.test.has_e2e)
		testing.expect(t, !cfg.test.has_mutate)
		testing.expect(t, !cfg.test.has_fuzz)
		testing.expect_value(t, cfg.test.e2e.url, "http://127.0.0.1:4321")
		testing.expect_value(t, cfg.test.e2e.dir, "tests/e2e")
		testing.expect_value(t, cfg.test.e2e.viewport, "1280x720")
		testing.expect_value(t, cfg.test.e2e.headless, true)
		testing.expect_value(t, cfg.test.timeout_ms, 30000)
	}

	// 3. Empty `[test]`, `[test.mutate]`, `[test.fuzz]`, `[test.e2e]` are all valid with canonical defaults.
	{
		empty_all := VALID_WORKSPACE_ONLY + "\n[test]\n[test.mutate]\n[test.fuzz]\n[test.e2e]\n"
		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)empty_all, alloc)
		defer config_destroy(&cfg)
		testing.expect_value(t, st, Load_Status.Ok)
		testing.expect(t, cfg.valid)
		testing.expect(t, cfg.has_test && cfg.test.has_mutate && cfg.test.has_fuzz && cfg.test.has_e2e)
		testing.expect_value(t, cfg.test.coverage_provider, Test_Coverage_Provider.Mimir_V8)
		testing.expect_value(t, cfg.test.mutate.timeout_factor, 3)
		testing.expect_value(t, cfg.test.fuzz.timeout_ms, 250)
		testing.expect_value(t, cfg.test.e2e.max_runs, 20)
	}

	// 4. All 4 coverage_provider enum values ("auto", "v8", "istanbul", "mimir-v8") remain valid.
	for cp in ([?]struct{ raw: string, want: Test_Coverage_Provider }{
		{"auto", .Auto},
		{"v8", .V8},
		{"istanbul", .Istanbul},
		{"mimir-v8", .Mimir_V8},
	}) {
		src, _ := strings.concatenate({VALID_WORKSPACE_ONLY, "\n[test]\ncoverage_provider = \"", cp.raw, "\"\n"}, alloc)
		defer delete(src, alloc)
		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)src, alloc)
		defer config_destroy(&cfg)
		testing.expectf(t, st == .Ok && cfg.valid, "coverage_provider=%s must remain valid", cp.raw)
		testing.expect_value(t, cfg.test.coverage_provider, cp.want)
	}
}

@(test)
test_test_full_config_all_subtables_and_bounds :: proc(t: ^testing.T) {
	alloc := context.allocator

	full_toml := VALID_WORKSPACE_ONLY + `
[test]
runner = "custom"
runner_cmd = ["bun", "test", "--bail"]
test_patterns = ["src/**/*.test.ts"]
timeout_ms = 3600000
coverage_provider = "mimir-v8"
setup_files = ["tests/setup.ts", "./tests/env.ts"]

[test.mutate]
include = ["src/core/**"]
exclude = ["src/core/generated/**"]
mutators = ["all", "arithmetic", "equality", "logical", "conditional", "boolean", "block", "string", "array", "object", "optional_chain", "method_expr", "assignment", "update", "regex", "arrow", "unary", "bitwise"]
budget = 100000
timeout_ms = 600000
timeout_factor = 20
workers = 64
type_check = false
cache = false
dry_run_timeout_ms = 600000

[test.fuzz]
patterns = ["fuzz/**/*.fuzz.ts"]
default_time_ms = 3600000
default_runs = 10000000
timeout_ms = 60000
allow_throws = "TypeError, RangeError, ValidationError"
loader = "esbuild"
stub_assets = true

[test.e2e]
dir = "e2e/specs"
pattern = ["**/*.e2e.toml"]
url = "https://localhost:8443/app"
start_command = ["pnpm", "dev", "--port", "8443"]
ready_path = "/api/health"
ready_timeout_ms = 300000
reuse_existing_server = false
browser = "/usr/bin/chromium"
headless = false
no_sandbox = "never"
viewport = "mobile"
testid_attr = "data-cy"
action_timeout_ms = 120000
expect_timeout_ms = 120000
navigation_timeout_ms = 300000
launch_timeout_ms = 120000
fail_on_console_error = false
fail_on_network_error = true
ignore_console_errors = ["ResizeObserver*", "NOISY_WARN"]
ignore_network_urls = ["/favicon.ico", "analytics.example.com"]
screenshot_on_failure = false
max_runs = 500
idle_timeout_s = 86400
`
	{
		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)full_toml, alloc)
		defer config_destroy(&cfg)
		testing.expect_value(t, st, Load_Status.Ok)
		testing.expect(t, cfg.valid)

		testing.expect_value(t, cfg.test.runner, Test_Runner.Custom)
		testing.expect_value(t, len(cfg.test.runner_cmd), 3)
		testing.expect_value(t, cfg.test.runner_cmd[0], "bun")
		testing.expect_value(t, cfg.test.timeout_ms, 3600000)
		testing.expect_value(t, cfg.test.coverage_provider, Test_Coverage_Provider.Mimir_V8)
		testing.expect_value(t, len(cfg.test.setup_files), 2)

		testing.expect_value(t, len(cfg.test.mutate.mutators), 18)
		testing.expect_value(t, cfg.test.mutate.budget, 100000)
		testing.expect_value(t, cfg.test.mutate.timeout_ms, 600000)
		testing.expect_value(t, cfg.test.mutate.timeout_factor, 20)
		testing.expect_value(t, cfg.test.mutate.workers, 64)
		testing.expect_value(t, cfg.test.mutate.type_check, false)
		testing.expect_value(t, cfg.test.mutate.cache, false)
		testing.expect_value(t, cfg.test.mutate.dry_run_timeout_ms, 600000)

		testing.expect_value(t, cfg.test.fuzz.default_time_ms, 3600000)
		testing.expect_value(t, cfg.test.fuzz.default_runs, 10000000)
		testing.expect_value(t, cfg.test.fuzz.timeout_ms, 60000)
		testing.expect_value(t, cfg.test.fuzz.allow_throws, "TypeError, RangeError, ValidationError")
		testing.expect_value(t, cfg.test.fuzz.loader, Test_Fuzz_Loader.Esbuild)
		testing.expect_value(t, cfg.test.fuzz.stub_assets, true)

		testing.expect_value(t, cfg.test.e2e.dir, "e2e/specs")
		testing.expect_value(t, cfg.test.e2e.url, "https://localhost:8443/app")
		testing.expect_value(t, len(cfg.test.e2e.start_command), 4)
		testing.expect_value(t, cfg.test.e2e.ready_path, "/api/health")
		testing.expect_value(t, cfg.test.e2e.ready_timeout_ms, 300000)
		testing.expect_value(t, cfg.test.e2e.reuse_existing_server, false)
		testing.expect_value(t, cfg.test.e2e.browser, "/usr/bin/chromium")
		testing.expect_value(t, cfg.test.e2e.headless, false)
		testing.expect_value(t, cfg.test.e2e.no_sandbox, Test_E2E_No_Sandbox.Never)
		testing.expect_value(t, cfg.test.e2e.viewport, "mobile")
		testing.expect_value(t, cfg.test.e2e.testid_attr, "data-cy")
		testing.expect_value(t, cfg.test.e2e.action_timeout_ms, 120000)
		testing.expect_value(t, cfg.test.e2e.expect_timeout_ms, 120000)
		testing.expect_value(t, cfg.test.e2e.navigation_timeout_ms, 300000)
		testing.expect_value(t, cfg.test.e2e.launch_timeout_ms, 120000)
		testing.expect_value(t, cfg.test.e2e.fail_on_console_error, false)
		testing.expect_value(t, cfg.test.e2e.fail_on_network_error, true)
		testing.expect_value(t, len(cfg.test.e2e.ignore_console_errors), 2)
		testing.expect_value(t, cfg.test.e2e.ignore_console_errors[0], "ResizeObserver*")
		testing.expect_value(t, cfg.test.e2e.ignore_console_errors[1], "NOISY_WARN")
		testing.expect_value(t, len(cfg.test.e2e.ignore_network_urls), 2)
		testing.expect_value(t, cfg.test.e2e.ignore_network_urls[0], "/favicon.ico")
		testing.expect_value(t, cfg.test.e2e.ignore_network_urls[1], "analytics.example.com")
		testing.expect_value(t, cfg.test.e2e.screenshot_on_failure, false)
		testing.expect_value(t, cfg.test.e2e.max_runs, 500)
		testing.expect_value(t, cfg.test.e2e.idle_timeout_s, 86400)
	}

	// Minimum boundaries and alternate enums / presets.
	min_toml := VALID_WORKSPACE_ONLY + `
[test]
runner = "vitest"
timeout_ms = 1000
coverage_provider = "istanbul"

[test.mutate]
budget = 0
timeout_ms = 500
timeout_factor = 1
workers = 0
dry_run_timeout_ms = 5000

[test.fuzz]
default_time_ms = 100
default_runs = 0
timeout_ms = 50
allow_throws = "none"
loader = "tsx"

[test.e2e]
ready_timeout_ms = 500
no_sandbox = "always"
viewport = "1920x1080"
action_timeout_ms = 100
expect_timeout_ms = 100
navigation_timeout_ms = 500
launch_timeout_ms = 1000
max_runs = 1
idle_timeout_s = 30
`
	{
		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)min_toml, alloc)
		defer config_destroy(&cfg)
		testing.expect_value(t, st, Load_Status.Ok)
		testing.expect(t, cfg.valid)
		testing.expect_value(t, cfg.test.runner, Test_Runner.Vitest)
		testing.expect_value(t, cfg.test.coverage_provider, Test_Coverage_Provider.Istanbul)
		testing.expect_value(t, cfg.test.fuzz.loader, Test_Fuzz_Loader.Tsx)
		testing.expect_value(t, cfg.test.e2e.no_sandbox, Test_E2E_No_Sandbox.Always)
		testing.expect_value(t, cfg.test.e2e.viewport, "1920x1080")
	}

	// All 4 viewport presets accepted.
	for vp in ([?]string{"desktop", "laptop", "tablet", "mobile", "375x812"}) {
		src, _ := strings.concatenate({VALID_WORKSPACE_ONLY, "\n[test.e2e]\nviewport = \"", vp, "\"\n"}, alloc)
		defer delete(src, alloc)
		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)src, alloc)
		defer config_destroy(&cfg)
		testing.expectf(t, st == .Ok && cfg.valid, "viewport '%s' must be valid", vp)
	}

	// Valid `[test.mutate].mutators` combinations including new families (arrow, unary, bitwise) and leading `!` exclusion.
	for mut_expr in ([?]string{
		`["!block"]`,
		`["!arrow"]`,
		`["!unary"]`,
		`["!bitwise"]`,
		`["!bitwise", "!bitwise"]`,
		`["!bitwise", "bitwise"]`,
		`["all", "!block", "!string", "!arrow", "!unary", "!bitwise"]`,
		`["arithmetic", "equality", "!equality"]`,
		`["optional_chain", "method_expr", "assignment", "object", "regex", "arrow", "unary", "bitwise"]`,
		// Excluding the 14 legacy families still leaves arrow, unary, bitwise active (proves 17-bit ALL_MUTATOR_BITS!).
		`["all", "!arithmetic", "!equality", "!logical", "!conditional", "!boolean", "!block", "!string", "!array", "!object", "!optional_chain", "!method_expr", "!assignment", "!update", "!regex"]`,
	}) {
		src, _ := strings.concatenate({VALID_WORKSPACE_ONLY, "\n[test.mutate]\nmutators = ", mut_expr, "\n"}, alloc)
		defer delete(src, alloc)
		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)src, alloc)
		defer config_destroy(&cfg)
		testing.expectf(t, st == .Ok && cfg.valid, "mutators %s must be valid", mut_expr)
	}
}

@(test)
test_test_negative_validation :: proc(t: ^testing.T) {
	alloc := context.allocator

	// 1. Cross-field rule: runner = "custom" requires non-empty runner_cmd -> X9107.
	for bad_custom in ([?]string{
		VALID_WORKSPACE_ONLY + "\n[test]\nrunner = \"custom\"\n",
		VALID_WORKSPACE_ONLY + "\n[test]\nrunner = \"custom\"\nrunner_cmd = []\n",
	}) {
		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)bad_custom, alloc)
		defer config_destroy(&cfg)
		testing.expect_value(t, st, Load_Status.Invalid)
		testing.expect(t, len(cfg.diags.items) >= 1)
		testing.expect_value(t, cfg.diags.items[0].code, DIAG_X_CFG_MISSING_KEY)
	}

	// 2. Enum typo suggestions + Fix_Edit on runner, coverage_provider, mutators, fuzz.loader, e2e.no_sandbox, e2e.viewport.
	typo_cases := [?]struct{ toml_tail, want_fix: string }{
		{"[test]\nrunner = \"vites\"\n", `"vitest"`},
		{"[test]\ncoverage_provider = \"mimir-v9\"\n", `"mimir-v8"`},
		{"[test.mutate]\nmutators = [\"arithmetc\"]\n", `"arithmetic"`},
		{"[test.mutate]\nmutators = [\"!blck\"]\n", `"!block"`},
		{"[test.mutate]\nmutators = [\"arow\"]\n", `"arrow"`},
		{"[test.mutate]\nmutators = [\"!unry\"]\n", `"!unary"`},
		{"[test.mutate]\nmutators = [\"bitwis\"]\n", `"bitwise"`},
		{"[test.mutate]\nmutators = [\"!bitwse\"]\n", `"!bitwise"`},
		{"[test.mutate]\nmutators = [\"Bitwise\"]\n", `"bitwise"`},
		{"[test.mutate]\nmutators = [\"!Bitwise\"]\n", `"!bitwise"`},
		{"[test.fuzz]\nloader = \"tsxx\"\n", `"tsx"`},
		{"[test.e2e]\nno_sandbox = \"alway\"\n", `"always"`},
		{"[test.e2e]\nviewport = \"desktp\"\n", `"desktop"`},
	}
	for tc in typo_cases {
		src, _ := strings.concatenate({VALID_WORKSPACE_ONLY, "\n", tc.toml_tail}, alloc)
		defer delete(src, alloc)
		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)src, alloc)
		defer config_destroy(&cfg)
		testing.expect_value(t, st, Load_Status.Invalid)
		testing.expect(t, len(cfg.diags.items) >= 1)
		d := cfg.diags.items[0]
		testing.expect_value(t, d.code, DIAG_X_CFG_VALUE_OUT_OF_RANGE)
		edits := diag.diag_fix_edits(&d)
		testing.expectf(t, len(edits) == 1 && edits[0].replacement == tc.want_fix, "expected suggestion %s, got len=%d", tc.want_fix, len(edits))
	}

	// 3. Path traversal / absolute / empty / NUL errors -> X9114.
	bad_paths := [?]string{
		"[test]\nsetup_files = [\"\"]\n",
		"[test]\nsetup_files = [\"/etc/passwd\"]\n",
		"[test]\nsetup_files = [\"../escape.ts\"]\n",
		"[test]\nsetup_files = [\"C:\\\\setup.ts\"]\n",
		"[test]\nsetup_files = [\"tests/\"]\n",
		"[test]\nsetup_files = [\".\"]\n",
		"[test]\nsetup_files = [\"a\\u0000b.ts\"]\n",
		"[test.e2e]\ndir = \"\"\n",
		"[test.e2e]\ndir = \"/tmp/e2e\"\n",
		"[test.e2e]\ndir = \"../e2e\"\n",
		"[test.e2e]\ndir = \"C:\\\\e2e\"\n",
		"[test.e2e]\nbrowser = \"/usr/bin/chrome\\u0000\"\n",
	}
	for bp in bad_paths {
		src, _ := strings.concatenate({VALID_WORKSPACE_ONLY, "\n", bp}, alloc)
		defer delete(src, alloc)
		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)src, alloc)
		defer config_destroy(&cfg)
		testing.expectf(t, st == .Invalid && len(cfg.diags.items) >= 1 && cfg.diags.items[0].code == DIAG_X_CFG_INVALID_PATH,
			"expected X9114 for %s, got st=%v", bp, st)
	}

	// 4. Out-of-range ints, empty mutators, invalid viewport/url/ready_path/testid_attr/allow_throws -> X9109.
	bad_ranges := [?]string{
		"[test]\ntimeout_ms = 999\n",
		"[test]\ntimeout_ms = 3600001\n",
		"[test]\nrunner_cmd = [\"\"]\n",
		"[test.mutate]\nmutators = []\n",
		"[test.mutate]\nmutators = [\"!\"]\n",
		"[test.mutate]\nmutators = [\"!all\"]\n",
		"[test.mutate]\nmutators = [\"!unknown_mutator\"]\n",
		"[test.mutate]\nmutators = [\"comparison\"]\n",
		"[test.mutate]\nmutators = [\"nullish\"]\n",
		"[test.mutate]\nmutators = [\"return\"]\n",
		"[test.mutate]\nmutators = [\"method\"]\n",
		"[test.mutate]\nmutators = [\"arithmetic\", \"!arithmetic\"]\n",
		"[test.mutate]\nmutators = [\"arithmetic\", \"!arithmetic\", \"!equality\"]\n",
		"[test.mutate]\nmutators = [\"arrow\", \"!arrow\"]\n",
		"[test.mutate]\nmutators = [\"unary\", \"!unary\"]\n",
		"[test.mutate]\nmutators = [\"bitwise\", \"!bitwise\"]\n",
		"[test.mutate]\nmutators = [\"bitwise\", \"!bitwise\", \"!bitwise\"]\n",
		"[test.mutate]\nmutators = [\"!ALL\"]\n",
		"[test.mutate]\nmutators = [\"all\", \"!arithmetic\", \"!equality\", \"!logical\", \"!conditional\", \"!boolean\", \"!block\", \"!string\", \"!array\", \"!object\", \"!optional_chain\", \"!method_expr\", \"!assignment\", \"!update\", \"!regex\", \"!arrow\", \"!unary\", \"!bitwise\"]\n",
		"[test.mutate]\nbudget = -1\n",
		"[test.mutate]\nbudget = 100001\n",
		"[test.mutate]\ntimeout_ms = 499\n",
		"[test.mutate]\ntimeout_factor = 0\n",
		"[test.mutate]\ntimeout_factor = 21\n",
		"[test.mutate]\nworkers = 65\n",
		"[test.mutate]\ndry_run_timeout_ms = 4999\n",
		"[test.fuzz]\ndefault_time_ms = 99\n",
		"[test.fuzz]\ndefault_runs = -1\n",
		"[test.fuzz]\ndefault_runs = 10000001\n",
		"[test.fuzz]\ntimeout_ms = 49\n",
		"[test.fuzz]\ntimeout_ms = 60001\n",
		"[test.fuzz]\nallow_throws = \"\"\n",
		"[test.fuzz]\nallow_throws = \"TypeError,\"\n",
		"[test.fuzz]\nallow_throws = \",Error\"\n",
		"[test.fuzz]\nallow_throws = \"a b\"\n",
		"[test.fuzz]\nallow_throws = \"123Error\"\n",
		"[test.e2e]\nstart_command = [\"\"]\n",
		"[test.e2e]\nignore_console_errors = [\"\"]\n",
		"[test.e2e]\nignore_network_urls = [\"\"]\n",
		"[test.e2e]\nignore_console_errors = [\"a\\u0000b\"]\n",
		"[test.e2e]\nignore_network_urls = [\"/fav\\u0000\"]\n",
		"[test.e2e]\nurl = \"\"\n",
		"[test.e2e]\nurl = \"localhost:5173\"\n",
		"[test.e2e]\nurl = \"ftp://127.0.0.1:5173\"\n",
		"[test.e2e]\nurl = \"http://127.0.0.1:5173/bad space\"\n",
		"[test.e2e]\nready_path = \"\"\n",
		"[test.e2e]\nready_path = \"health\"\n",
		"[test.e2e]\nready_path = \"//evil.com\"\n",
		"[test.e2e]\nready_timeout_ms = 499\n",
		"[test.e2e]\nviewport = \"0x720\"\n",
		"[test.e2e]\nviewport = \"1280x0\"\n",
		"[test.e2e]\nviewport = \"1280x\"\n",
		"[test.e2e]\nviewport = \"1280x720x2\"\n",
		"[test.e2e]\nviewport = \"1280X720\"\n",
		"[test.e2e]\nviewport = \"16385x720\"\n",
		"[test.e2e]\nviewport = \"99999x720\"\n",
		"[test.e2e]\ntestid_attr = \"\"\n",
		"[test.e2e]\ntestid_attr = \"bad=attr\"\n",
		"[test.e2e]\ntestid_attr = \"data[x]\"\n",
		"[test.e2e]\ntestid_attr = \"data]x\"\n",
		"[test.e2e]\ntestid_attr = \"data<x\"\n",
		"[test.e2e]\ntestid_attr = \"data\\\\x\"\n",
		"[test.e2e]\naction_timeout_ms = 99\n",
		"[test.e2e]\nexpect_timeout_ms = 120001\n",
		"[test.e2e]\nnavigation_timeout_ms = 499\n",
		"[test.e2e]\nlaunch_timeout_ms = 999\n",
		"[test.e2e]\nmax_runs = 0\n",
		"[test.e2e]\nmax_runs = 501\n",
		"[test.e2e]\nidle_timeout_s = 29\n",
		"[test.e2e]\nidle_timeout_s = 86401\n",
	}
	for br in bad_ranges {
		src, _ := strings.concatenate({VALID_WORKSPACE_ONLY, "\n", br}, alloc)
		defer delete(src, alloc)
		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)src, alloc)
		defer config_destroy(&cfg)
		testing.expectf(t, st == .Invalid && len(cfg.diags.items) >= 1 && cfg.diags.items[0].code == DIAG_X_CFG_VALUE_OUT_OF_RANGE,
			"expected X9109 for %s, got st=%v", br, st)
	}

	// 5. Invalid globs -> X9110.
	for bg in ([?]string{
		"[test]\ntest_patterns = [\"src/[z-a]*.ts\"]\n",
		"[test.mutate]\ninclude = [\"src/{unclosed\"]\n",
		"[test.fuzz]\npatterns = [\"\"]\n",
		"[test.e2e]\npattern = [\"e2e/[\"]\n",
	}) {
		src, _ := strings.concatenate({VALID_WORKSPACE_ONLY, "\n", bg}, alloc)
		defer delete(src, alloc)
		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)src, alloc)
		defer config_destroy(&cfg)
		testing.expect_value(t, st, Load_Status.Invalid)
		testing.expect_value(t, cfg.diags.items[0].code, DIAG_X_CFG_INVALID_GLOB)
	}

	// 6. Non-table [test] or subtables -> X9108.
	{
		bad_root_test := "test = \"bad\"\n" + VALID_WORKSPACE_ONLY
		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)bad_root_test, alloc)
		defer config_destroy(&cfg)
		testing.expect_value(t, st, Load_Status.Invalid)
		testing.expect_value(t, cfg.diags.items[0].code, DIAG_X_CFG_TYPE_MISMATCH)
	}
	for bt in ([?]string{
		"[test]\nmutate = 123\n",
		"[test]\nmutate = \"bad\"\n",
		"[test]\nfuzz = []\n",
		"[test]\ne2e = true\n",
		"[test.e2e]\nignore_console_errors = \"bad\"\n",
		"[test.e2e]\nignore_console_errors = [123]\n",
		"[test.e2e]\nignore_network_urls = \"bad\"\n",
		"[test.e2e]\nignore_network_urls = [false]\n",
	}) {
		src, _ := strings.concatenate({VALID_WORKSPACE_ONLY, "\n", bt}, alloc)
		defer delete(src, alloc)
		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)src, alloc)
		defer config_destroy(&cfg)
		testing.expect_value(t, st, Load_Status.Invalid)
		testing.expect_value(t, cfg.diags.items[0].code, DIAG_X_CFG_TYPE_MISMATCH)
	}

	// 6b. Unknown nested subtables (`[test.unknown_subtable]`, `[test.mutate.nested]`) -> X9105.
	for bad_sub in ([?]string{
		"[test.unknown_subtable]\nfoo = true\n",
		"[test.mutate.nested]\nfoo = true\n",
	}) {
		src, _ := strings.concatenate({VALID_WORKSPACE_ONLY, "\n", bad_sub}, alloc)
		defer delete(src, alloc)
		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)src, alloc)
		defer config_destroy(&cfg)
		testing.expect_value(t, st, Load_Status.Invalid)
		testing.expect_value(t, cfg.diags.items[0].code, DIAG_X_CFG_UNKNOWN_KEY)
	}

	// 7. Unknown keys inside [test], [test.mutate], [test.fuzz], [test.e2e] -> X9105 with typo suggestion.
	for uk in ([?]struct{ tail, want_fix: string }{
		{"[test]\ntimeout_m = 5000\n", "timeout_ms"},
		{"[test.mutate]\nworker = 4\n", "workers"},
		{"[test.fuzz]\nloadr = \"tsx\"\n", "loader"},
		{"[test.e2e]\nheadles = false\n", "headless"},
	}) {
		src, _ := strings.concatenate({VALID_WORKSPACE_ONLY, "\n", uk.tail}, alloc)
		defer delete(src, alloc)
		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)src, alloc)
		defer config_destroy(&cfg)
		testing.expect_value(t, st, Load_Status.Invalid)
		d := cfg.diags.items[0]
		testing.expect_value(t, d.code, DIAG_X_CFG_UNKNOWN_KEY)
		edits := diag.diag_fix_edits(&d)
		testing.expectf(t, len(edits) == 1 && edits[0].replacement == uk.want_fix, "expected key fix %s, got len=%d", uk.want_fix, len(edits))
	}

	// 8. [test] inside [[overrides]] strictly rejected -> X9111.
	{
		bad_ov := VALID_WORKSPACE_ONLY + "\n[[overrides]]\nfiles = [\"src/**\"]\n[overrides.test]\ntimeout_ms = 5000\n"
		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)bad_ov, alloc)
		defer config_destroy(&cfg)
		testing.expect_value(t, st, Load_Status.Invalid)
		testing.expect_value(t, cfg.diags.items[0].code, DIAG_X_CFG_INVALID_OVERRIDE)
	}
}

@(test)
test_test_subtables_diff_and_sync_roundtrip :: proc(t: ^testing.T) {
	alloc := context.allocator
	emb := default_mimir_config_template()

	// Derive a legacy template without [test.mutate]/[test.fuzz]/[test.e2e] for upgrade & custom-template tests.
	mut_pos := strings.index(emb, "\n\n[test.mutate]")
	testing.expect(t, mut_pos > 0, "canonical template must include [test.mutate]")
	emb_base_test := emb[:mut_pos]

	// 0. Upgrading an existing project with legacy `[test]` (coverage_provider = "auto", no [test.*] subtables)
	//    against canonical `templates/mimir.toml` classifies 3 missing_optional subtables + 1 customized coverage_provider,
	//    and `sync --merge` upgrades cleanly while preserving user values!
	{
		legacy_proj, was_alloc := strings.replace_all(emb_base_test, `coverage_provider = "mimir-v8"`, `coverage_provider = "auto"`, alloc)
		testing.expect(t, was_alloc, "legacy template replacement must match coverage_provider = \"mimir-v8\"")
		defer if was_alloc {
			delete(legacy_proj, alloc)
		}

		d := compute_config_diff(legacy_proj, emb, {}, alloc)
		defer config_diff_destroy(&d)
		testing.expect_value(t, d.missing_required_count, 0)
		testing.expect_value(t, d.missing_optional_count, 4)
		testing.expect_value(t, d.unknown_count, 0)
		testing.expect_value(t, d.customized_count, 1)

		m1 := merge_config_with_template("mimir.toml", legacy_proj, emb, {}, alloc)
		defer config_merge_result_destroy(&m1)
		testing.expect_value(t, m1.status, Config_Merge_Status.Ok)
		testing.expect_value(t, m1.added_sections, 4)
		testing.expect(t, m1.validated_cfg.valid)
		testing.expect_value(t, m1.validated_cfg.test.coverage_provider, Test_Coverage_Provider.Auto)
		testing.expect(t, m1.validated_cfg.test.has_mutate && m1.validated_cfg.test.has_fuzz && m1.validated_cfg.test.has_e2e)
		testing.expect(t, m1.validated_cfg.has_skill)

		d_after := compute_config_diff(m1.merged, emb, {}, alloc)
		defer config_diff_destroy(&d_after)
		testing.expect(t, !config_diff_has_actionable(&d_after))
		testing.expect_value(t, d_after.customized_count, 1)

		m2 := merge_config_with_template("mimir.toml", m1.merged, emb, {}, alloc)
		defer config_merge_result_destroy(&m2)
		testing.expect_value(t, m2.status, Config_Merge_Status.No_Changes)
	}

	// 0b. Missing `[test]` diff `default_val` matches the exact `[test]` + `[test.*]` block inserted by `sync --merge`!
	{
		d_no_test := compute_config_diff(VALID_WORKSPACE_ONLY, emb, {}, alloc)
		defer config_diff_destroy(&d_no_test)
		m_no_test := merge_config_with_template("mimir.toml", VALID_WORKSPACE_ONLY, emb, {}, alloc)
		defer config_merge_result_destroy(&m_no_test)
		testing.expect_value(t, m_no_test.status, Config_Merge_Status.Ok)

		test_def_val := ""
		for it in d_no_test.items {
			if it.category == .Missing_Optional && it.section == "test" && it.is_section {
				test_def_val = it.default_val
				break
			}
		}
		testing.expect(t, len(test_def_val) > 0, "diff must report Missing_Optional [test]")
		testing.expect(t, strings.contains(test_def_val, "[test.mutate]"))
		testing.expect(t, strings.contains(test_def_val, "[test.fuzz]"))
		testing.expect(t, strings.contains(test_def_val, "[test.e2e]"))
		testing.expect(t, strings.contains(m_no_test.merged, test_def_val), "diff default_val must match sync --merge inserted [test]+[test.*] block verbatim")
	}

	// 0c. Legacy `[test]` (`coverage_provider = "auto"`, missing `[test.mutate]`/`[test.fuzz]`/`[test.e2e]`)
	//     followed by `[[boundaries]]` AND `[[overrides]]` (with attached comments) under `sync --merge`:
	//     inserts `[test.mutate]`, `[test.fuzz]`, `[test.e2e]` strictly BEFORE `[[boundaries]]` and `[[overrides]]`,
	//     preserves `coverage_provider = "auto"` and all comments/rules verbatim, and is 100% idempotent!
	{
		legacy_base, was_alloc := strings.replace_all(emb_base_test, `coverage_provider = "mimir-v8"`, `coverage_provider = "auto"`, alloc)
		testing.expect(t, was_alloc)
		defer if was_alloc {
			delete(legacy_base, alloc)
		}

		legacy_with_tail, t_err := strings.concatenate({
			legacy_base,
			"\n\n# Keep boundary comment!\n[[boundaries]]\nname = \"ui-no-db\"\nfrom = [\"src/ui/**\"]\ndeny = [\"src/db/**\"]\n\n# Keep override comment!\n[[overrides]]\nfiles = [\"**/*.test.ts\"]\n[overrides.fmt]\nline_width = 80\n",
		}, alloc)
		testing.expect_value(t, t_err, mem.Allocator_Error.None)
		defer delete(legacy_with_tail, alloc)

		m1 := merge_config_with_template("mimir.toml", legacy_with_tail, emb, {}, alloc)
		defer config_merge_result_destroy(&m1)
		testing.expect_value(t, m1.status, Config_Merge_Status.Ok)
		testing.expect_value(t, m1.added_sections, 4)
		testing.expect(t, m1.validated_cfg.valid)
		testing.expect_value(t, m1.validated_cfg.test.coverage_provider, Test_Coverage_Provider.Auto)
		testing.expect(t, m1.validated_cfg.test.has_mutate && m1.validated_cfg.test.has_fuzz && m1.validated_cfg.test.has_e2e)
		testing.expect(t, m1.validated_cfg.has_skill)
		testing.expect_value(t, len(m1.validated_cfg.boundaries), 1)
		testing.expect_value(t, len(m1.validated_cfg.overrides), 1)
		testing.expect(t, strings.contains(m1.merged, "# Keep boundary comment!\n[[boundaries]]"))
		testing.expect(t, strings.contains(m1.merged, "# Keep override comment!\n[[overrides]]"))

		idx_mut := strings.index(m1.merged, "[test.mutate]")
		idx_fuzz := strings.index(m1.merged, "[test.fuzz]")
		idx_e2e := strings.index(m1.merged, "[test.e2e]")
		idx_skill := strings.index(m1.merged, "[skill]")
		idx_bd := strings.index(m1.merged, "# Keep boundary comment!")
		idx_ov := strings.index(m1.merged, "# Keep override comment!")
		testing.expect(t, idx_mut > 0 && idx_fuzz > idx_mut && idx_e2e > idx_fuzz && idx_skill > idx_e2e && idx_bd > idx_skill && idx_ov > idx_bd)

		d_after := compute_config_diff(m1.merged, emb, {}, alloc)
		defer config_diff_destroy(&d_after)
		testing.expect(t, !config_diff_has_actionable(&d_after))

		m2 := merge_config_with_template("mimir.toml", m1.merged, emb, {}, alloc)
		defer config_merge_result_destroy(&m2)
		testing.expect_value(t, m2.status, Config_Merge_Status.No_Changes)
	}

	// Template with only [test.e2e] subset (built on emb_base_test) for focused nested-subtable assertions.
	tpl_with_e2e, cat_err := strings.concatenate({
		emb_base_test,
		"\n\n[test.e2e]\nurl = \"http://127.0.0.1:5173\"\nheadless = true\nviewport = \"1280x720\"\n",
	}, alloc)
	testing.expect_value(t, cat_err, mem.Allocator_Error.None)
	defer delete(tpl_with_e2e, alloc)

	// 1. Project with ONLY `[test.e2e]` (`.Implicit_Super` `[test]`) + custom comment + `[[overrides]]`:
	//    diff classifies missing [test] keys & missing [test.e2e] keys, unknown key in [test.e2e], and Customized url!
	{
		proj := VALID_WORKSPACE_ONLY + `
# E2E config comment
[test.e2e]
url = "http://127.0.0.1:4321"
bogus_e2e_key = true
`
		d := compute_config_diff(proj, tpl_with_e2e, {}, alloc)
		defer config_diff_destroy(&d)
		testing.expect(t, !d.project_parse_error)
		testing.expect_value(t, d.unknown_count, 1)

		saw_custom_url := false
		saw_missing_headless := false
		saw_unknown_e2e := false
		for it in d.items {
			if it.category == .Customized && it.section == "test.e2e" && it.key == "url" {
				saw_custom_url = true
				testing.expect_value(t, it.current_val, `"http://127.0.0.1:4321"`)
				testing.expect_value(t, it.default_val, `"http://127.0.0.1:5173"`)
			}
			if it.category == .Missing_Optional && it.section == "test.e2e" && it.key == "headless" {
				saw_missing_headless = true
			}
			if it.category == .Unknown_Or_Deprecated && it.section == "test.e2e" && it.key == "bogus_e2e_key" {
				saw_unknown_e2e = true
			}
		}
		testing.expect(t, saw_custom_url)
		testing.expect(t, saw_missing_headless)
		testing.expect(t, saw_unknown_e2e)
	}

	// 2. Round-trip merge across all 6 TOML forms (.Standard, .Implicit_Super, .Implicit_Dotted, .Inline)
	//    against the FULL canonical `templates/mimir.toml` (with [test.mutate], [test.fuzz], [test.e2e])
	//    with comments & `[[overrides]]` preserved and 100% idempotency on second merge!
	forms := [?]struct{ label, src: string }{
		{
			"standard",
			VALID_WORKSPACE_ONLY + "\n# keep test comment\n[test]\ntimeout_ms = 60000\n\n[test.e2e]\nurl = \"http://127.0.0.1:4321\"\n\n[[overrides]]\nfiles = [\"**/*.test.ts\"]\n[overrides.fmt]\nline_width = 80\n",
		},
		{
			"implicit_super",
			VALID_WORKSPACE_ONLY + "\n[test.e2e]\nurl = \"http://127.0.0.1:4321\"\n\n[[overrides]]\nfiles = [\"**/*.test.ts\"]\n[overrides.fmt]\nline_width = 80\n",
		},
		{
			"implicit_dotted",
			"test.e2e.url = \"http://127.0.0.1:4321\"\n\n" + VALID_WORKSPACE_ONLY,
		},
		{
			"inline_parent_only",
			"test = { timeout_ms = 60000 }\n\n" + VALID_WORKSPACE_ONLY,
		},
		{
			"inline_nested",
			"test = { timeout_ms = 60000, e2e = { url = \"http://127.0.0.1:4321\" } }\n\n" + VALID_WORKSPACE_ONLY,
		},
		{
			// Blocker 1 regression: inline [test] containing dotted subtable key `e2e.url`!
			"inline_with_dotted_subtable",
			"test = { timeout_ms = 60000, e2e.url = \"http://127.0.0.1:4321\" }\n\n" + VALID_WORKSPACE_ONLY,
		},
	}

	for f in forms {
		m1 := merge_config_with_template("mimir.toml", f.src, emb, {}, alloc)
		defer config_merge_result_destroy(&m1)
		testing.expectf(t, m1.status == .Ok, "form %s: expected .Ok, got %v (diags=%d)", f.label, m1.status, len(m1.validated_cfg.diags.items))
		testing.expectf(t, m1.validated_cfg.valid, "form %s: merged config must be valid", f.label)
		testing.expectf(t, m1.validated_cfg.has_test && m1.validated_cfg.test.has_mutate && m1.validated_cfg.test.has_fuzz && m1.validated_cfg.test.has_e2e,
			"form %s: must have [test], [test.mutate], [test.fuzz], and [test.e2e]", f.label)
		if f.label == "inline_with_dotted_subtable" {
			testing.expect_value(t, m1.validated_cfg.test.timeout_ms, 60000)
			testing.expect_value(t, m1.validated_cfg.test.e2e.url, "http://127.0.0.1:4321")
			testing.expect_value(t, m1.validated_cfg.test.e2e.headless, true)
			testing.expect_value(t, m1.validated_cfg.test.e2e.viewport, "1280x720")
		}

		// After merge, 0 missing_required, 0 missing_optional, 0 unknown!
		d_after := compute_config_diff(m1.merged, emb, {}, alloc)
		defer config_diff_destroy(&d_after)
		testing.expectf(t, !config_diff_has_actionable(&d_after),
			"form %s: expected 0 actionable diffs after merge, got req=%d opt=%d unk=%d schema_err=%v",
			f.label, d_after.missing_required_count, d_after.missing_optional_count, d_after.unknown_count, d_after.has_schema_errors)

		// Second merge MUST be strictly idempotent (.No_Changes)!
		m2 := merge_config_with_template("mimir.toml", m1.merged, emb, {}, alloc)
		defer config_merge_result_destroy(&m2)
		testing.expectf(t, m2.status == .No_Changes, "form %s: second merge must be No_Changes, got %v", f.label, m2.status)
	}

	// 3. Inline and dotted subtables inside standard `[test]` merged against BOTH a base template without
	//    `[test.mutate]` AND a custom template containing `[test.mutate]`.
	tpl_with_mutate, mut_cat_err := strings.concatenate({
		emb_base_test,
		"\n\n[test.mutate]\nbudget = 0\nworkers = 4\ncache = true\n",
	}, alloc)
	testing.expect_value(t, mut_cat_err, mem.Allocator_Error.None)
	defer delete(tpl_with_mutate, alloc)

	for proj_sub in ([?]struct{ label, src: string }{
		{"std_inline_mutate", VALID_WORKSPACE_ONLY + "\n[test]\nmutate = { budget = 10 }\n"},
		{"std_dotted_mutate", VALID_WORKSPACE_ONLY + "\n[test]\nmutate.budget = 10\n"},
	}) {
		// Against base template (no [test.mutate] in template).
		m_def := merge_config_with_template("mimir.toml", proj_sub.src, emb_base_test, {}, alloc)
		defer config_merge_result_destroy(&m_def)
		testing.expectf(t, m_def.status == .Ok && m_def.validated_cfg.valid, "%s vs emb_base_test failed: %v", proj_sub.label, m_def.status)
		testing.expect_value(t, m_def.validated_cfg.test.mutate.budget, 10)
		d_def := compute_config_diff(m_def.merged, emb_base_test, {}, alloc)
		defer config_diff_destroy(&d_def)
		testing.expect(t, !config_diff_has_actionable(&d_def))
		m_def2 := merge_config_with_template("mimir.toml", m_def.merged, emb_base_test, {}, alloc)
		defer config_merge_result_destroy(&m_def2)
		testing.expect_value(t, m_def2.status, Config_Merge_Status.No_Changes)

		// Against custom template with `[test.mutate]`.
		m_cus := merge_config_with_template("mimir.toml", proj_sub.src, tpl_with_mutate, {}, alloc)
		defer config_merge_result_destroy(&m_cus)
		testing.expectf(t, m_cus.status == .Ok && m_cus.validated_cfg.valid, "%s vs tpl_with_mutate failed: %v", proj_sub.label, m_cus.status)
		testing.expect_value(t, m_cus.validated_cfg.test.mutate.budget, 10)
		testing.expect_value(t, m_cus.validated_cfg.test.mutate.workers, 4)
		d_cus := compute_config_diff(m_cus.merged, tpl_with_mutate, {}, alloc)
		defer config_diff_destroy(&d_cus)
		testing.expect(t, !config_diff_has_actionable(&d_cus))
		m_cus2 := merge_config_with_template("mimir.toml", m_cus.merged, tpl_with_mutate, {}, alloc)
		defer config_merge_result_destroy(&m_cus2)
		testing.expect_value(t, m_cus2.status, Config_Merge_Status.No_Changes)
	}

	// 4. Blocker 2 regression: custom template defining subtable inline or dotted inside `[test]` or `[lint]`
	//    merged into a project WITHOUT `[test]` / `[lint]` must NOT emit duplicate subtables (M7204/M7207)!
	for tpl_case in ([?]struct{ label, tpl: string }{
		{
			"tpl_inline_mutate",
			VALID_WORKSPACE_ONLY + "\n[test]\nrunner = \"auto\"\nmutate = { budget = 0 }\n",
		},
		{
			"tpl_dotted_mutate",
			VALID_WORKSPACE_ONLY + "\n[test]\nrunner = \"auto\"\nmutate.budget = 0\n",
		},
		{
			"tpl_inline_lint_rules",
			VALID_WORKSPACE_ONLY + "\n[lint]\ntype_aware = true\ntypos = true\nunused = true\nentry_points = []\nignore_words = []\nplugins = []\nwarnings_as_errors = false\nrules = { \"no-var\" = \"error\" }\n",
		},
		{
			"tpl_dotted_lint_rules",
			VALID_WORKSPACE_ONLY + "\n[lint]\ntype_aware = true\ntypos = true\nunused = true\nentry_points = []\nignore_words = []\nplugins = []\nwarnings_as_errors = false\nrules.no-var = \"error\"\n",
		},
	}) {
		m1 := merge_config_with_template("mimir.toml", VALID_WORKSPACE_ONLY, tpl_case.tpl, {}, alloc)
		defer config_merge_result_destroy(&m1)
		testing.expectf(t, m1.status == .Ok && m1.validated_cfg.valid,
			"%s: expected .Ok & valid, got status=%v diags=%d", tpl_case.label, m1.status, len(m1.validated_cfg.diags.items))

		d_after := compute_config_diff(m1.merged, tpl_case.tpl, {}, alloc)
		defer config_diff_destroy(&d_after)
		testing.expectf(t, !config_diff_has_actionable(&d_after), "%s: expected 0 actionable diffs after merge", tpl_case.label)

		m2 := merge_config_with_template("mimir.toml", m1.merged, tpl_case.tpl, {}, alloc)
		defer config_merge_result_destroy(&m2)
		testing.expectf(t, m2.status == .No_Changes, "%s: second merge must be No_Changes", tpl_case.label)
	}

	// 5. Minor 1 regression: empty `[test.e2e]` in custom template must NOT cause unresolvable diff/sync mismatch.
	{
		tpl_empty_e2e, ee_err := strings.concatenate({emb_base_test, "\n\n[test.e2e]\n"}, alloc)
		testing.expect_value(t, ee_err, mem.Allocator_Error.None)
		defer delete(tpl_empty_e2e, alloc)

		d := compute_config_diff(emb_base_test, tpl_empty_e2e, {}, alloc)
		defer config_diff_destroy(&d)
		testing.expect_value(t, d.missing_optional_count, 0)
		testing.expect(t, !config_diff_has_actionable(&d))

		m := merge_config_with_template("mimir.toml", emb_base_test, tpl_empty_e2e, {}, alloc)
		defer config_merge_result_destroy(&m)
		testing.expect_value(t, m.status, Config_Merge_Status.No_Changes)
	}

	// 6. Minor 4 regression: project ending at EOF with NO trailing newline and BOTH `[test]` & dotted `mutate`
	//    appending at EOF must NOT emit a double leading newline!
	{
		no_nl_eof := VALID_WORKSPACE_ONLY + "\n[test]\nmutate.budget = 10"
		m := merge_config_with_template("mimir.toml", no_nl_eof, tpl_with_mutate, {}, alloc)
		defer config_merge_result_destroy(&m)
		testing.expect_value(t, m.status, Config_Merge_Status.Ok)
		testing.expect(t, m.validated_cfg.valid)
		testing.expect_value(t, m.validated_cfg.test.mutate.budget, 10)
		testing.expect_value(t, m.validated_cfg.test.mutate.workers, 4)
		testing.expect(t, !strings.contains(m.merged, "mutate.budget = 10\n\n"), "must not emit double newline inside [test] at EOF")
	}

	// 7. Partial-override destroy + setup_files normalization under ASan / bad-memory tracking:
	//    override a subset of arena-allocated slices while leaving other @(rodata) defaults untouched.
	{
		partial_slices := VALID_WORKSPACE_ONLY + `
[test]
test_patterns = ["spec/**/*.spec.ts"]
setup_files = ["tests/./setup.ts", "./tests//sub\\env.ts"]

[test.mutate]
include = ["src/domain/**"]

[test.e2e]
start_command = ["pnpm", "preview"]
`
		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)partial_slices, alloc)
		testing.expect_value(t, st, Load_Status.Ok)
		testing.expect(t, cfg.valid)
		testing.expect_value(t, len(cfg.test.setup_files), 2)
		testing.expect_value(t, cfg.test.setup_files[0], "tests/setup.ts")
		testing.expect_value(t, cfg.test.setup_files[1], "tests/sub/env.ts")
		testing.expect_value(t, len(cfg.test.test_patterns), 1)
		testing.expect_value(t, cfg.test.test_patterns[0], "spec/**/*.spec.ts")
		testing.expect_value(t, len(cfg.test.mutate.include), 1)
		// Untouched @(rodata) default slices remain intact and safe across config_destroy(&cfg)!
		testing.expect_value(t, len(cfg.test.mutate.exclude), 5)
		testing.expect_value(t, len(cfg.test.mutate.mutators), 1)
		testing.expect_value(t, cfg.test.mutate.mutators[0], "all")
		testing.expect_value(t, len(cfg.test.fuzz.patterns), 2)
		testing.expect_value(t, len(cfg.test.e2e.pattern), 1)
		testing.expect_value(t, len(cfg.test.e2e.start_command), 2)
		config_destroy(&cfg)
		testing.expect_value(t, cfg.valid, false)
	}

	// 8. Legacy [test.e2e] without ignore_console_errors / ignore_network_urls upgrades cleanly via sync --merge!
	{
		legacy_e2e := VALID_WORKSPACE_ONLY + "\n[test.e2e]\nurl = \"http://127.0.0.1:4321\"\nfail_on_network_error = true\n"
		d1 := compute_config_diff(legacy_e2e, emb, {}, alloc)
		defer config_diff_destroy(&d1)
		saw_ign_con := false
		saw_ign_net := false
		for it in d1.items {
			if it.category == .Missing_Optional && it.section == "test.e2e" && it.key == "ignore_console_errors" {
				saw_ign_con = true
				testing.expect_value(t, it.default_val, "[]")
			}
			if it.category == .Missing_Optional && it.section == "test.e2e" && it.key == "ignore_network_urls" {
				saw_ign_net = true
				testing.expect_value(t, it.default_val, "[]")
			}
		}
		testing.expect(t, saw_ign_con && saw_ign_net)

		m1 := merge_config_with_template("mimir.toml", legacy_e2e, emb, {}, alloc)
		defer config_merge_result_destroy(&m1)
		testing.expect_value(t, m1.status, Config_Merge_Status.Ok)
		testing.expect(t, m1.validated_cfg.valid)
		testing.expect_value(t, m1.validated_cfg.test.e2e.url, "http://127.0.0.1:4321")
		testing.expect_value(t, m1.validated_cfg.test.e2e.fail_on_network_error, true)
		testing.expect(t, strings.contains(m1.merged, "ignore_console_errors = []"))
		testing.expect(t, strings.contains(m1.merged, "ignore_network_urls = []"))

		d2 := compute_config_diff(m1.merged, emb, {}, alloc)
		defer config_diff_destroy(&d2)
		testing.expect(t, !config_diff_has_actionable(&d2))
	}
}

@(test)
test_workspace_cache_dir_migration_diff_and_sync :: proc(t: ^testing.T) {
	alloc := context.allocator
	emb := default_mimir_config_template()

	// 0. Schema output lists cache_dir under [workspace] and NOT under [map].
	{
		sb_ws: strings.Builder
		strings.builder_init(&sb_ws, alloc)
		defer strings.builder_destroy(&sb_ws)
		ok_ws, err_ws := write_schema(strings.to_writer(&sb_ws), "workspace")
		testing.expect(t, ok_ws && err_ws == .None)
		testing.expect(t, strings.contains(strings.to_string(sb_ws), "cache_dir: string (optional)"))
	}

	// 1. Legacy standard mimir.toml with [map].cache_dir = ".custom-cache":
	//    - parse_and_validate_bytes emits X9105 with migration hint.
	//    - compute_config_diff reports Missing_Optional workspace.cache_dir & Unknown_Or_Deprecated map.cache_dir.
	//    - merge_config_with_template migrates value to [workspace].cache_dir, removes [map].cache_dir,
	//      passes strict validation, and is 100% idempotent!
	{
		legacy := `[workspace]
include = ["src/**"]
ignore = [".git/**", "node_modules/**"]
respect_gitignore = true
threads = 0

[map]
cache_dir = ".custom-cache"
include_locals = true
max_file_size = 4194304
test_patterns = ["**/*.test.*"]
entry_points = []
`
		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)legacy, alloc)
		defer config_destroy(&cfg)
		testing.expect_value(t, st, Load_Status.Invalid)
		testing.expect_value(t, cfg.diags.error_count, u32(1))
		if len(cfg.diags.items) == 1 {
			testing.expect_value(t, cfg.diags.items[0].code, DIAG_X_CFG_UNKNOWN_KEY)
			testing.expect_value(t, cfg.diags.items[0].found, "cache_dir")
			testing.expect_value(
				t,
				cfg.diags.items[0].hint,
				"cache_dir moved from [map] to [workspace]; move it under [workspace] or run 'mimir config sync --merge'",
			)
		}

		d1 := compute_config_diff(legacy, emb, {}, alloc)
		defer config_diff_destroy(&d1)
		saw_missing_ws_cd := false
		saw_unknown_map_cd := false
		for it in d1.items {
			if it.category == .Missing_Optional && it.section == "workspace" && it.key == "cache_dir" {
				saw_missing_ws_cd = true
				testing.expect_value(t, it.default_val, `".mimir/cache"`)
			}
			if it.category == .Unknown_Or_Deprecated && it.section == "map" && it.key == "cache_dir" {
				saw_unknown_map_cd = true
				testing.expect_value(t, it.current_val, `".custom-cache"`)
			}
		}
		testing.expect(t, saw_missing_ws_cd, "diff must report [workspace].cache_dir as missing_optional")
		testing.expect(t, saw_unknown_map_cd, "diff must report [map].cache_dir as unknown_or_deprecated")

		m1 := merge_config_with_template("mimir.toml", legacy, emb, {}, alloc)
		defer config_merge_result_destroy(&m1)
		testing.expect_value(t, m1.status, Config_Merge_Status.Ok)
		testing.expect(t, m1.validated_cfg.valid)
		testing.expect_value(t, m1.validated_cfg.workspace.cache_dir, ".custom-cache")
		testing.expect_value(t, m1.validated_cfg.map_cfg.include_locals, true)

		d2 := compute_config_diff(m1.merged, emb, {}, alloc)
		defer config_diff_destroy(&d2)
		testing.expect(t, !config_diff_has_actionable(&d2))

		m2 := merge_config_with_template("mimir.toml", m1.merged, emb, {}, alloc)
		defer config_merge_result_destroy(&m2)
		testing.expect_value(t, m2.status, Config_Merge_Status.No_Changes)
	}

	// 2. Migration across inline, inline-only, dotted, EOF-no-newline, and already-present [workspace].cache_dir forms!
	cases := [?]struct{ label, src, want_cd: string }{
		{
			"inline_map_multi",
			"map = { cache_dir = \".inline-cache\", include_locals = true }\n\n" + VALID_WORKSPACE_ONLY,
			".inline-cache",
		},
		{
			"inline_map_only_key",
			"map = { cache_dir = \".inline-only\" }\n\n" + VALID_WORKSPACE_ONLY,
			".inline-only",
		},
		{
			"dotted_map",
			"map.cache_dir = \".dotted-cache\"\n\n" + VALID_WORKSPACE_ONLY,
			".dotted-cache",
		},
		{
			"eof_no_newline",
			VALID_WORKSPACE_ONLY + "\n[map]\ncache_dir = \".eof-cache\"",
			".eof-cache",
		},
		{
			"ws_already_has_cache_dir",
			"[workspace]\ninclude = [\"src/**\"]\nignore = [\".git/**\"]\ncache_dir = \".ws-wins\"\nrespect_gitignore = true\nthreads = 0\n\n[map]\ncache_dir = \".old-map\"\n",
			".ws-wins",
		},
	}
	for tc in cases {
		m1 := merge_config_with_template("mimir.toml", tc.src, emb, {}, alloc)
		defer config_merge_result_destroy(&m1)
		testing.expectf(t, m1.status == .Ok && m1.validated_cfg.valid, "%s: expected .Ok & valid, got %v", tc.label, m1.status)
		testing.expect_value(t, m1.validated_cfg.workspace.cache_dir, tc.want_cd)

		d_after := compute_config_diff(m1.merged, emb, {}, alloc)
		defer config_diff_destroy(&d_after)
		testing.expectf(t, !config_diff_has_actionable(&d_after), "%s: expected 0 actionable diffs after migration", tc.label)

		m2 := merge_config_with_template("mimir.toml", m1.merged, emb, {}, alloc)
		defer config_merge_result_destroy(&m2)
		testing.expectf(t, m2.status == .No_Changes, "%s: second merge must be No_Changes, got %v", tc.label, m2.status)
	}
}

@(test)
test_e2e_dynamic_port_and_readiness_validation :: proc(t: ^testing.T) {
	alloc := context.allocator

	// 1. Valid dynamic URLs ("auto", "http://127.0.0.1:{port}", "http://localhost:{port}", IPv6 + path),
	//    ready_contains, ready_url_pattern, and reuse_existing_server = false default.
	valid_urls := [?]string{
		"auto",
		"http://127.0.0.1:{port}",
		"http://localhost:{port}",
		"https://localhost:{port}/app?mode=e2e",
		"http://[::1]:{port}",
	}
	for u in valid_urls {
		src, _ := strings.concatenate({VALID_WORKSPACE_ONLY, "\n[test.e2e]\nurl = \"", u, "\"\n"}, alloc)
		defer delete(src, alloc)
		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)src, alloc)
		defer config_destroy(&cfg)
		testing.expectf(t, st == .Ok && cfg.valid, "expected url %q to be valid", u)
		testing.expect_value(t, cfg.test.e2e.url, u)
		testing.expect_value(t, cfg.test.e2e.reuse_existing_server, false)
	}

	// 2. Valid ready_contains + ready_url_pattern regexes (including empty disabled values and 4096-byte boundary).
	{
		src := VALID_WORKSPACE_ONLY + `
[test.e2e]
url = "http://127.0.0.1:{port}"
ready_contains = "<div id=\"app\">"
ready_url_pattern = 'Local:\s+(https?://(?:127\.0\.0\.1|localhost):\d+)'
reuse_existing_server = true
`
		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)src, alloc)
		defer config_destroy(&cfg)
		testing.expect_value(t, st, Load_Status.Ok)
		testing.expect(t, cfg.valid)
		testing.expect_value(t, cfg.test.e2e.ready_contains, `<div id="app">`)
		testing.expect_value(t, cfg.test.e2e.ready_url_pattern, `Local:\s+(https?://(?:127\.0\.0\.1|localhost):\d+)`)
		testing.expect_value(t, cfg.test.e2e.reuse_existing_server, true)
	}

	// 3. Invalid {port} URL templates -> X9109.
	bad_urls := [?]string{
		"http://127.0.0.1:{bad}",
		"http://{port}",
		"http://:{port}",
		"http://127.0.0.1:{port}:80",
		"http://127.0.0.1:5173/{port}",
		"http://127.0.0.1:{port",
		"auto/extra",
	}
	for bu in bad_urls {
		src, _ := strings.concatenate({VALID_WORKSPACE_ONLY, "\n[test.e2e]\nurl = \"", bu, "\"\n"}, alloc)
		defer delete(src, alloc)
		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)src, alloc)
		defer config_destroy(&cfg)
		testing.expectf(t, st == .Invalid && len(cfg.diags.items) >= 1 && cfg.diags.items[0].code == DIAG_X_CFG_VALUE_OUT_OF_RANGE,
			"expected X9109 for bad url %q", bu)
	}

	// 4. Invalid ready_contains (NUL, >4096 bytes -> X9109; wrong type -> X9108).
	{
		long_4097 := strings.repeat("a", 4097, alloc)
		defer delete(long_4097, alloc)
		src_long, _ := strings.concatenate({VALID_WORKSPACE_ONLY, "\n[test.e2e]\nready_contains = \"", long_4097, "\"\n"}, alloc)
		defer delete(src_long, alloc)
		cfg_long, st_long := parse_and_validate_bytes("mimir.toml", transmute([]u8)src_long, alloc)
		defer config_destroy(&cfg_long)
		testing.expect_value(t, st_long, Load_Status.Invalid)
		testing.expect_value(t, cfg_long.diags.items[0].code, DIAG_X_CFG_VALUE_OUT_OF_RANGE)

		src_nul := VALID_WORKSPACE_ONLY + "\n[test.e2e]\nready_contains = \"ok\\u0000bad\"\n"
		cfg_nul, st_nul := parse_and_validate_bytes("mimir.toml", transmute([]u8)src_nul, alloc)
		defer config_destroy(&cfg_nul)
		testing.expect_value(t, st_nul, Load_Status.Invalid)
		testing.expect_value(t, cfg_nul.diags.items[0].code, DIAG_X_CFG_VALUE_OUT_OF_RANGE)

		src_ty := VALID_WORKSPACE_ONLY + "\n[test.e2e]\nready_contains = 42\nready_url_pattern = true\n"
		cfg_ty, st_ty := parse_and_validate_bytes("mimir.toml", transmute([]u8)src_ty, alloc)
		defer config_destroy(&cfg_ty)
		testing.expect_value(t, st_ty, Load_Status.Invalid)
		testing.expect_value(t, cfg_ty.diags.error_count, u32(2))
		for d in cfg_ty.diags.items {
			testing.expect_value(t, d.code, DIAG_X_CFG_TYPE_MISMATCH)
		}
	}

	// 5. Invalid ready_url_pattern regexes (validated via mimir:regex) -> X9109.
	bad_regexes := [?]string{
		`'[unclosed'`,
		`'(unclosed'`,
		`'*invalid'`,
		`'[z-a]'`,
		`"a\u0000b"`,
	}
	for br in bad_regexes {
		src, _ := strings.concatenate({VALID_WORKSPACE_ONLY, "\n[test.e2e]\nready_url_pattern = ", br, "\n"}, alloc)
		defer delete(src, alloc)
		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)src, alloc)
		defer config_destroy(&cfg)
		testing.expectf(t, st == .Invalid && len(cfg.diags.items) >= 1 && cfg.diags.items[0].code == DIAG_X_CFG_VALUE_OUT_OF_RANGE,
			"expected X9109 for invalid ready_url_pattern %s", br)
	}
}

@(test)
test_f1_config_validation_and_migration_hardening :: proc(t: ^testing.T) {
	alloc := context.allocator
	emb := default_mimir_config_template()

	// 1. RT-1 #4: `_validate_cache_dir` rejects `.git` (case-insensitive) at ANY path segment with X9114!
	bad_git_caches := [?]string{
		".git",
		".GIT",
		"sub/.git",
		"sub/.Git/cache",
		".mimir/.git",
		"a/b/.gIt",
	}
	for bc in bad_git_caches {
		src, _ := strings.concatenate({
			"[workspace]\ninclude = [\"src/**\"]\nignore = []\ncache_dir = \"",
			bc,
			"\"\nrespect_gitignore = true\nthreads = 0\n",
		}, alloc)
		defer delete(src, alloc)
		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)src, alloc)
		defer config_destroy(&cfg)
		testing.expectf(
			t,
			st == .Invalid && len(cfg.diags.items) >= 1 && cfg.diags.items[0].code == DIAG_X_CFG_INVALID_PATH,
			"expected X9114 for cache_dir=%q",
			bc,
		)
	}

	// 2. P2 #7: `_expect_e2e_url` rejects double-port & malformed IPv6 host strings while keeping valid IPv6!
	bad_double_port := [?]string{
		"http://127.0.0.1:8080:{port}",
		"https://localhost:443:{port}/app",
		"http://[::1]:8080:{port}",
		"http://[]:{port}",
		"http://[::1]extra:{port}",
		"http://user:pass@127.0.0.1:{port}",
	}
	for bu in bad_double_port {
		src, _ := strings.concatenate({VALID_WORKSPACE_ONLY, "\n[test.e2e]\nurl = \"", bu, "\"\n"}, alloc)
		defer delete(src, alloc)
		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)src, alloc)
		defer config_destroy(&cfg)
		testing.expectf(
			t,
			st == .Invalid && len(cfg.diags.items) >= 1 && cfg.diags.items[0].code == DIAG_X_CFG_VALUE_OUT_OF_RANGE,
			"expected X9109 for malformed :{port} url %q",
			bu,
		)
	}
	{
		ok_v6 := VALID_WORKSPACE_ONLY + "\n[test.e2e]\nurl = \"http://[::1]:{port}/app\"\n"
		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)ok_v6, alloc)
		defer config_destroy(&cfg)
		testing.expect_value(t, st, Load_Status.Ok)
		testing.expect(t, cfg.valid)
	}

	// 3. RT-2 P1-3: `ready_url_pattern` validates in strict `{.Unicode}` mode (matching url_regex.odin),
	//    rejecting Annex-B-only escapes like `\a` and unescaped lone `{`!
	unicode_invalid_patterns := [?]string{
		`'\a'`,
		`'foo{bar'`,
		`'foo]bar'`,
		`'http://127\.0\.0\.1:\e'`,
	}
	for pat in unicode_invalid_patterns {
		src, _ := strings.concatenate({VALID_WORKSPACE_ONLY, "\n[test.e2e]\nready_url_pattern = ", pat, "\n"}, alloc)
		defer delete(src, alloc)
		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)src, alloc)
		defer config_destroy(&cfg)
		testing.expectf(
			t,
			st == .Invalid && len(cfg.diags.items) >= 1 && cfg.diags.items[0].code == DIAG_X_CFG_VALUE_OUT_OF_RANGE,
			"expected strict Unicode regex rejection for %s",
			pat,
		)
	}

	// 4. RT-1 #3: `[map.cache_dir]` table header & non-string `[map].cache_dir` MUST NOT be deleted/corrupted!
	{
		bad_tbl := VALID_WORKSPACE_ONLY + "\n[map]\ninclude_locals = false\n\n[map.cache_dir]\nfoo = \"bar\"\n"
		m := merge_config_with_template("mimir.toml", bad_tbl, emb, {}, alloc)
		defer config_merge_result_destroy(&m)
		testing.expect_value(t, m.status, Config_Merge_Status.Validation_Failed)
		testing.expect_value(t, m.removed_keys, 0)
		testing.expect_value(t, m.migrated_keys, 0)
		testing.expect(t, strings.contains(m.merged, "[map.cache_dir]"), "must not delete [map.cache_dir] table header")
	}
	{
		bad_int := VALID_WORKSPACE_ONLY + "\n[map]\ncache_dir = 123\n"
		m := merge_config_with_template("mimir.toml", bad_int, emb, {}, alloc)
		defer config_merge_result_destroy(&m)
		testing.expect_value(t, m.status, Config_Merge_Status.Validation_Failed)
		testing.expect_value(t, m.removed_keys, 0)
		testing.expect_value(t, m.migrated_keys, 0)
	}

	// 5. RT-1 P2 #6 + QA #9: Inline comment preserved on `[map].cache_dir` migration & accurate counts!
	{
		legacy_comment := `[workspace]
include = ["src/**"]
ignore = [".git/**"]
respect_gitignore = true
threads = 0

[map]
cache_dir = ".legacy-cache" # keep this comment
include_locals = false
max_file_size = 4194304
test_patterns = ["**/*.test.*"]
entry_points = []
`
		m := merge_config_with_template("mimir.toml", legacy_comment, emb, {}, alloc)
		defer config_merge_result_destroy(&m)
		testing.expect_value(t, m.status, Config_Merge_Status.Ok)
		testing.expect(t, m.validated_cfg.valid)
		testing.expect_value(t, m.validated_cfg.workspace.cache_dir, ".legacy-cache")
		testing.expect_value(t, m.migrated_keys, 1)
		testing.expect_value(t, m.removed_keys, 1)
		testing.expect(t, strings.contains(m.merged, `cache_dir = ".legacy-cache" # keep this comment`), "inline comment must be preserved on migration")
	}

	// 6. QA #9: When `[workspace]` already has `cache_dir` and `[map]` has deprecated `cache_dir`:
	//    `added_keys == 0`, `added_sections == 0`, `migrated_keys == 0`, `removed_keys == 1`!
	{
		dup_cd := `[workspace]
include = ["src/**"]
ignore = [".git/**"]
cache_dir = ".ws-wins"
respect_gitignore = true
threads = 0

[map]
cache_dir = ".old-map"
include_locals = false
max_file_size = 4194304
test_patterns = ["**/*.test.*"]
entry_points = []
`
		// Use a template without optional extra sections so ONLY deprecated `[map].cache_dir` removal happens.
		min_tpl := `[workspace]
include = ["src/**"]
ignore = [".git/**"]
cache_dir = ".mimir/cache"
respect_gitignore = true
threads = 0

[map]
include_locals = false
max_file_size = 4194304
test_patterns = ["**/*.test.*"]
entry_points = []
`
		m := merge_config_with_template("mimir.toml", dup_cd, min_tpl, {}, alloc)
		defer config_merge_result_destroy(&m)
		testing.expect_value(t, m.status, Config_Merge_Status.Ok)
		testing.expect(t, m.validated_cfg.valid)
		testing.expect_value(t, m.added_keys, 0)
		testing.expect_value(t, m.added_sections, 0)
		testing.expect_value(t, m.migrated_keys, 0)
		testing.expect_value(t, m.removed_keys, 1)
		testing.expect_value(t, m.validated_cfg.workspace.cache_dir, ".ws-wins")
	}
}

@(test)
test_lint_complexity_config_overrides_schema_and_diff :: proc(t: ^testing.T) {
	alloc := context.allocator

	// 1. Default values when [lint.complexity] is omitted.
	{
		raw := `[workspace]
include = ["src/**"]
ignore = [".git/**"]
respect_gitignore = true
threads = 0

[lint]
type_aware = true
typos = true
unused = true
entry_points = []
ignore_words = []
plugins = []
warnings_as_errors = false
`
		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)raw, alloc)
		defer config_destroy(&cfg)
		testing.expect_value(t, st, Load_Status.Ok)
		testing.expect(t, !cfg.lint.has_complexity)
		testing.expect_value(t, cfg.lint.complexity.cognitive_warn, DEFAULT_LINT_COMPLEXITY_COGNITIVE_WARN)
		testing.expect_value(t, cfg.lint.complexity.cognitive_error, DEFAULT_LINT_COMPLEXITY_COGNITIVE_ERROR)
		testing.expect_value(t, cfg.lint.complexity.nesting_warn, DEFAULT_LINT_COMPLEXITY_NESTING_WARN)
		testing.expect_value(t, cfg.lint.complexity.nesting_error, DEFAULT_LINT_COMPLEXITY_NESTING_ERROR)
	}

	// 2. Valid [lint.complexity] + valid partial [overrides.lint.complexity].
	{
		raw := `[workspace]
include = ["src/**"]
ignore = [".git/**"]
respect_gitignore = true
threads = 0

[lint]
type_aware = true
typos = true
unused = true
entry_points = []
ignore_words = []
plugins = []
warnings_as_errors = false

[lint.complexity]
cognitive_warn = 10
cognitive_error = 20
nesting_warn = 3
nesting_error = 5

[[overrides]]
files = ["src/legacy/**"]
[overrides.lint.complexity]
cognitive_warn = 18
nesting_error = 8
`
		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)raw, alloc)
		defer config_destroy(&cfg)
		testing.expect_value(t, st, Load_Status.Ok)
		testing.expect(t, cfg.lint.has_complexity)
		testing.expect_value(t, cfg.lint.complexity.cognitive_warn, 10)
		testing.expect_value(t, cfg.lint.complexity.cognitive_error, 20)
		testing.expect_value(t, cfg.lint.complexity.nesting_warn, 3)
		testing.expect_value(t, cfg.lint.complexity.nesting_error, 5)
		testing.expect_value(t, len(cfg.overrides), 1)
		testing.expect(t, cfg.overrides[0].lint.has_complexity)
		testing.expect(t, cfg.overrides[0].lint.complexity.has_cognitive_warn)
		testing.expect_value(t, cfg.overrides[0].lint.complexity.cognitive_warn, 18)
		testing.expect(t, !cfg.overrides[0].lint.complexity.has_cognitive_error)
		testing.expect(t, cfg.overrides[0].lint.complexity.has_nesting_error)
		testing.expect_value(t, cfg.overrides[0].lint.complexity.nesting_error, 8)
	}

	// 3. Reject warn > error in [lint.complexity] and partial [overrides.lint.complexity].
	{
		bad_base := `[workspace]
include = ["src/**"]
ignore = [".git/**"]
respect_gitignore = true
threads = 0

[lint]
type_aware = true
typos = true
unused = true
entry_points = []
ignore_words = []
plugins = []
warnings_as_errors = false

[lint.complexity]
cognitive_warn = 30
cognitive_error = 20
nesting_warn = 7
nesting_error = 5
`
		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)bad_base, alloc)
		defer config_destroy(&cfg)
		testing.expect_value(t, st, Load_Status.Invalid)
		range_errs := 0
		for d in cfg.diags.items {
			if d.code == DIAG_X_CFG_VALUE_OUT_OF_RANGE {
				range_errs += 1
			}
		}
		testing.expect_value(t, range_errs, 2)

		bad_ov := `[workspace]
include = ["src/**"]
ignore = [".git/**"]
respect_gitignore = true
threads = 0

[lint]
type_aware = true
typos = true
unused = true
entry_points = []
ignore_words = []
plugins = []
warnings_as_errors = false

[[overrides]]
files = ["src/a.ts"]
[overrides.lint.complexity]
cognitive_warn = 40
`
		cfg2, st2 := parse_and_validate_bytes("mimir.toml", transmute([]u8)bad_ov, alloc)
		defer config_destroy(&cfg2)
		testing.expect_value(t, st2, Load_Status.Invalid)
		testing.expect(t, len(cfg2.diags.items) >= 1 && cfg2.diags.items[0].code == DIAG_X_CFG_VALUE_OUT_OF_RANGE)
	}

	// 4. Schema output: full write_schema() stays < 7900 bytes, and lint.complexity section renders overridable header.
	{
		sb_all: strings.Builder
		strings.builder_init(&sb_all, alloc)
		defer strings.builder_destroy(&sb_all)
		ok_all, err_all := write_schema(strings.to_writer(&sb_all))
		testing.expect(t, ok_all && err_all == .None)
		all_str := strings.to_string(sb_all)
		testing.expectf(t, len(all_str) < 7900, "expected full schema < 7900 bytes, got %d", len(all_str))
		testing.expect(t, strings.contains(all_str, "[lint.complexity] (optional, overridable)"))

		sb_sub: strings.Builder
		strings.builder_init(&sb_sub, alloc)
		defer strings.builder_destroy(&sb_sub)
		ok_sub, err_sub := write_schema(strings.to_writer(&sb_sub), "lint.complexity")
		testing.expect(t, ok_sub && err_sub == .None)
		sub_str := strings.to_string(sb_sub)
		testing.expect(t, strings.contains(sub_str, "[lint.complexity] (optional, overridable)"))
		testing.expect(t, strings.contains(sub_str, "cognitive_warn: int[1..1000] (optional, override)"))
		testing.expect(t, strings.contains(sub_str, "nesting_error: int[1..100] (optional, override)"))
	}

	// 5. config_diff catches unknown keys inside [overrides.lint.complexity].
	{
		user_toml := `[workspace]
include = ["src/**"]
ignore = [".git/**"]
respect_gitignore = true
threads = 0

[[overrides]]
files = ["src/**"]
[overrides.lint.complexity]
bogus_threshold = 99
`
		diff := compute_config_diff(user_toml, default_mimir_config_template(), {}, alloc)
		defer config_diff_destroy(&diff)
		found_unk := false
		for item in diff.items {
			if item.category == .Unknown_Or_Deprecated && item.section == "overrides.lint.complexity" && item.key == "bogus_threshold" {
				found_unk = true
			}
		}
		testing.expect(t, found_unk, "diff must report unknown keys under overrides.lint.complexity")
	}
}

@(test)
test_e2e_chaos_config_validation_schema_diff_and_sync :: proc(t: ^testing.T) {
	alloc := context.allocator

	// 1. Defaults when [test.e2e.chaos] is omitted.
	{
		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)string(VALID_WORKSPACE_ONLY), alloc)
		defer config_destroy(&cfg)
		testing.expect_value(t, st, Load_Status.Ok)
		testing.expect(t, cfg.valid)
		testing.expect(t, !cfg.test.e2e.has_chaos)
		testing.expect_value(t, len(cfg.test.e2e.chaos.profiles), 4)
		testing.expect_value(t, cfg.test.e2e.chaos.profiles[0], "double-click")
		testing.expect_value(t, cfg.test.e2e.chaos.profiles[1], "network-race")
		testing.expect_value(t, cfg.test.e2e.chaos.profiles[2], "interrupt")
		testing.expect_value(t, cfg.test.e2e.chaos.profiles[3], "input-edge")
		testing.expect_value(t, cfg.test.e2e.chaos.steps, DEFAULT_TEST_E2E_CHAOS_STEPS)
		testing.expect_value(t, cfg.test.e2e.chaos.hold_ms, DEFAULT_TEST_E2E_CHAOS_HOLD_MS)
		testing.expect_value(t, cfg.test.e2e.chaos.duplicate_post, DEFAULT_TEST_E2E_CHAOS_DUPLICATE_POST)
		testing.expect_value(t, cfg.test.e2e.chaos.duplicate_post_window_ms, DEFAULT_TEST_E2E_CHAOS_DUP_POST_WINDOW_MS)
		testing.expect_value(t, len(cfg.test.e2e.chaos.ignore_selectors), 0)
		testing.expect_value(t, len(cfg.test.e2e.chaos.ignore_duplicate_post_urls), 0)
	}

	// 2. Valid [test.e2e.chaos] with all 7 fields parsed cleanly (and zero leaks on config_destroy).
	{
		raw := VALID_WORKSPACE_ONLY + `
[test.e2e]
url = "http://127.0.0.1:4173"

[test.e2e.chaos]
profiles = ["double-click", "network-race", "network-503", "interrupt", "input-edge"]
steps = 120
hold_ms = 750
duplicate_post = "error"
duplicate_post_window_ms = 250
ignore_selectors = ["[data-danger]", ".skip-chaos"]
ignore_duplicate_post_urls = ["/api/analytics", "/api/heartbeat"]
`
		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)raw, alloc)
		defer config_destroy(&cfg)
		testing.expect_value(t, st, Load_Status.Ok)
		testing.expect(t, cfg.valid)
		testing.expect(t, cfg.test.has_e2e)
		testing.expect(t, cfg.test.e2e.has_chaos)
		testing.expect_value(t, len(cfg.test.e2e.chaos.profiles), 5)
		testing.expect_value(t, cfg.test.e2e.chaos.profiles[0], "double-click")
		testing.expect_value(t, cfg.test.e2e.chaos.profiles[2], "network-503")
		testing.expect_value(t, cfg.test.e2e.chaos.profiles[4], "input-edge")
		testing.expect_value(t, cfg.test.e2e.chaos.steps, 120)
		testing.expect_value(t, cfg.test.e2e.chaos.hold_ms, 750)
		testing.expect_value(t, cfg.test.e2e.chaos.duplicate_post, "error")
		testing.expect_value(t, cfg.test.e2e.chaos.duplicate_post_window_ms, 250)
		testing.expect_value(t, len(cfg.test.e2e.chaos.ignore_selectors), 2)
		testing.expect_value(t, cfg.test.e2e.chaos.ignore_selectors[0], "[data-danger]")
		testing.expect_value(t, cfg.test.e2e.chaos.ignore_selectors[1], ".skip-chaos")
		testing.expect_value(t, len(cfg.test.e2e.chaos.ignore_duplicate_post_urls), 2)
		testing.expect_value(t, cfg.test.e2e.chaos.ignore_duplicate_post_urls[0], "/api/analytics")
		testing.expect_value(t, cfg.test.e2e.chaos.ignore_duplicate_post_urls[1], "/api/heartbeat")
	}

	// 3. Reject invalid profiles (empty array, unknown profile name, non-array),
	//    out-of-range steps/hold_ms/duplicate_post_window_ms, invalid duplicate_post,
	//    empty strings in ignore_selectors / ignore_duplicate_post_urls, non-table chaos, and unknown keys.
	{
		bad_cases := [?]struct {
			label: string,
			body:  string,
			code:  diag.Diag_Code,
		}{
			{"empty_profiles", "[test.e2e.chaos]\nprofiles = []\n", DIAG_X_CFG_VALUE_OUT_OF_RANGE},
			{"unknown_profile", "[test.e2e.chaos]\nprofiles = [\"double-click\", \"bogus\"]\n", DIAG_X_CFG_VALUE_OUT_OF_RANGE},
			{"profiles_wrong_type", "[test.e2e.chaos]\nprofiles = \"double-click\"\n", DIAG_X_CFG_TYPE_MISMATCH},
			{"steps_too_low", "[test.e2e.chaos]\nsteps = 0\n", DIAG_X_CFG_VALUE_OUT_OF_RANGE},
			{"steps_too_high", "[test.e2e.chaos]\nsteps = 501\n", DIAG_X_CFG_VALUE_OUT_OF_RANGE},
			{"hold_ms_too_low", "[test.e2e.chaos]\nhold_ms = 49\n", DIAG_X_CFG_VALUE_OUT_OF_RANGE},
			{"hold_ms_too_high", "[test.e2e.chaos]\nhold_ms = 10001\n", DIAG_X_CFG_VALUE_OUT_OF_RANGE},
			{"dup_post_invalid", "[test.e2e.chaos]\nduplicate_post = \"strict\"\n", DIAG_X_CFG_VALUE_OUT_OF_RANGE},
			{"dup_window_too_low", "[test.e2e.chaos]\nduplicate_post_window_ms = 9\n", DIAG_X_CFG_VALUE_OUT_OF_RANGE},
			{"dup_window_too_high", "[test.e2e.chaos]\nduplicate_post_window_ms = 5001\n", DIAG_X_CFG_VALUE_OUT_OF_RANGE},
			{"empty_ignore_selector", "[test.e2e.chaos]\nignore_selectors = [\"\"]\n", DIAG_X_CFG_VALUE_OUT_OF_RANGE},
			{"empty_ignore_dup_url", "[test.e2e.chaos]\nignore_duplicate_post_urls = [\"\"]\n", DIAG_X_CFG_VALUE_OUT_OF_RANGE},
			{"chaos_not_table", "[test.e2e]\nchaos = true\n", DIAG_X_CFG_TYPE_MISMATCH},
			{"unknown_key", "[test.e2e.chaos]\nbogus_opt = 1\n", DIAG_X_CFG_UNKNOWN_KEY},
		}
		for tc in bad_cases {
			src, _ := strings.concatenate({VALID_WORKSPACE_ONLY, "\n", tc.body}, alloc)
			defer delete(src, alloc)
			cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)src, alloc)
			defer config_destroy(&cfg)
			testing.expectf(
				t,
				st == .Invalid && !cfg.valid && len(cfg.diags.items) >= 1 && cfg.diags.items[0].code == tc.code,
				"%s: expected status=Invalid and code=%v, got st=%v diags=%d",
				tc.label,
				tc.code,
				st,
				len(cfg.diags.items),
			)
		}
	}

	// 4. Schema output contains [test.e2e.chaos], resolves via find_subtable_spec, and stays < 7900 bytes (< 8000 budget).
	{
		chaos_spec, chaos_found := find_subtable_spec("test.e2e.chaos")
		testing.expect(t, chaos_found && chaos_spec != nil && chaos_spec.sub_section == "test.e2e.chaos")

		sb_all: strings.Builder
		strings.builder_init(&sb_all, alloc)
		defer strings.builder_destroy(&sb_all)
		ok_all, err_all := write_schema(strings.to_writer(&sb_all))
		testing.expect(t, ok_all && err_all == .None)
		all_str := strings.to_string(sb_all)
		testing.expect(t, strings.contains(all_str, "[test.e2e.chaos]"))
		testing.expectf(t, len(all_str) < 7900, "expected full schema < 7900 bytes, got %d", len(all_str))

		sb_sub: strings.Builder
		strings.builder_init(&sb_sub, alloc)
		defer strings.builder_destroy(&sb_sub)
		ok_sub, err_sub := write_schema(strings.to_writer(&sb_sub), "test.e2e.chaos")
		testing.expect(t, ok_sub && err_sub == .None)
		sub_str := strings.to_string(sb_sub)
		testing.expect(t, strings.contains(sub_str, "[test.e2e.chaos]"))
		testing.expect(t, strings.contains(sub_str, "profiles: string[]"))
		testing.expect(t, strings.contains(sub_str, "steps: int[1..500]"))
		testing.expect(t, strings.contains(sub_str, "hold_ms: int[50..10000]"))
		testing.expect(t, strings.contains(sub_str, `duplicate_post: "off"|"warn"|"error"`))
		testing.expect(t, strings.contains(sub_str, "duplicate_post_window_ms: int[10..5000]"))
		testing.expect(t, strings.contains(sub_str, "ignore_selectors: string[]"))
		testing.expect(t, strings.contains(sub_str, "ignore_duplicate_post_urls: string[]"))
	}

	// 5. config_diff & config sync --merge recognize [test.e2e.chaos] with zero unknown keys.
	{
		emb := default_mimir_config_template()
		USER_TOML :: VALID_WORKSPACE_ONLY + `
[test.e2e]
url = "http://127.0.0.1:5173"

[test.e2e.chaos]
profiles = ["double-click", "interrupt"]
steps = 25
hold_ms = 300
duplicate_post = "off"
duplicate_post_window_ms = 100
ignore_selectors = [".danger"]
ignore_duplicate_post_urls = ["/api/ping"]
`
		diff := compute_config_diff(USER_TOML, emb, {}, alloc)
		defer config_diff_destroy(&diff)
		testing.expect_value(t, diff.unknown_count, 0)
		testing.expect(t, !diff.has_schema_errors)

		// Unknown key inside [test.e2e.chaos] is still caught by diff.
		USER_BAD :: USER_TOML + "bogus_chaos_key = 42\n"
		diff_bad := compute_config_diff(USER_BAD, emb, {}, alloc)
		defer config_diff_destroy(&diff_bad)
		found_unk := false
		for item in diff_bad.items {
			if item.category == .Unknown_Or_Deprecated && item.section == "test.e2e.chaos" && item.key == "bogus_chaos_key" {
				found_unk = true
			}
		}
		testing.expect(t, found_unk, "diff must report unknown key under test.e2e.chaos")

		// Merge preserves [test.e2e.chaos] cleanly and passes strict validation.
		m := merge_config_with_template("mimir.toml", USER_TOML, emb, {}, alloc)
		defer config_merge_result_destroy(&m)
		testing.expect(t, m.status == .Ok || m.status == .No_Changes)
		testing.expect(t, m.validated_cfg.valid)
		testing.expect(t, m.validated_cfg.test.e2e.has_chaos)
		testing.expect_value(t, m.validated_cfg.test.e2e.chaos.steps, 25)
		testing.expect_value(t, m.validated_cfg.test.e2e.chaos.duplicate_post, "off")
	}
}

@(test)
test_lint_complexity_multi_override_disjoint_range_validation :: proc(t: ^testing.T) {
	alloc := context.allocator

	// Regression test: an earlier override touching nesting_warn must NOT disable
	// base-vs-override validation for a subsequent override setting cognitive_warn > base cognitive_error.
	src_bad := VALID_WORKSPACE_ONLY + `
[[overrides]]
files = ["src/a/**"]
[overrides.lint.complexity]
nesting_warn = 3

[[overrides]]
files = ["src/b/**"]
[overrides.lint.complexity]
cognitive_warn = 40
`
	cfg_bad, st_bad := parse_and_validate_bytes("mimir.toml", transmute([]u8)src_bad, alloc)
	defer config_destroy(&cfg_bad)
	testing.expect_value(t, st_bad, Load_Status.Invalid)
	testing.expect(t, cfg_bad.diags.error_count >= 1, "expected value_out_of_range on second override cognitive_warn > base cognitive_error")

	// Valid chained override: first override raises cognitive_error to 50, second sets cognitive_warn = 40.
	src_ok := VALID_WORKSPACE_ONLY + `
[[overrides]]
files = ["src/**"]
[overrides.lint.complexity]
cognitive_error = 50

[[overrides]]
files = ["src/b/**"]
[overrides.lint.complexity]
cognitive_warn = 40
`
	cfg_ok, st_ok := parse_and_validate_bytes("mimir.toml", transmute([]u8)src_ok, alloc)
	defer config_destroy(&cfg_ok)
	testing.expect_value(t, st_ok, Load_Status.Ok)
	testing.expect_value(t, cfg_ok.diags.error_count, u32(0))
}

@(test)
test_init_project_resolved_embedded_and_central_precedence :: proc(t: ^testing.T) {
	alloc := context.allocator

	tmp_root, tmp_err := os.make_directory_temp("", "mimir-cfg-init-resolved-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_root)
		delete(tmp_root, alloc)
	}

	// 1. Missing central template -> falls back cleanly to embedded templates/mimir.toml.
	proj_emb, _ := os.join_path({tmp_root, "proj_emb"}, alloc)
	defer delete(proj_emb, alloc)
	testing.expect_value(t, os.make_directory(proj_emb), nil)
	missing_central, _ := os.join_path({tmp_root, "no-such-xdg", "mimir.toml"}, alloc)
	defer delete(missing_central, alloc)
	{
		r := _init_project_resolved_with_central(proj_emb, "", missing_central, false, alloc)
		defer init_result_destroy(&r)
		testing.expect_value(t, r.status, Init_Status.Ok)
		testing.expect_value(t, r.template_path, "<embedded:templates/mimir.toml>")

		written, werr := os.read_entire_file(r.config_path, alloc)
		testing.expect_value(t, werr, nil)
		defer delete(written, alloc)
		_, body, has_hdr := strip_managed_template_header(string(written))
		testing.expect(t, has_hdr)
		testing.expect_value(t, body, default_mimir_config_template())
		testing.expect_value(t, inspect_managed_template(string(written), default_mimir_config_template()), Managed_Template_Status.Up_To_Date)
	}

	// 2. Existing valid central user template takes precedence over embedded fallback.
	proj_central, _ := os.join_path({tmp_root, "proj_central"}, alloc)
	defer delete(proj_central, alloc)
	testing.expect_value(t, os.make_directory(proj_central), nil)
	central_valid, _ := os.join_path({tmp_root, "central_valid.toml"}, alloc)
	defer delete(central_valid, alloc)
	custom_central := "# user central override\n[workspace]\ninclude = [\"app/**\"]\nignore = [\".git/**\"]\nrespect_gitignore = true\nthreads = 4\n"
	testing.expect_value(t, os.write_entire_file(central_valid, custom_central), nil)
	{
		r := _init_project_resolved_with_central(proj_central, "", central_valid, false, alloc)
		defer init_result_destroy(&r)
		testing.expect_value(t, r.status, Init_Status.Ok)
		testing.expect_value(t, r.template_path, central_valid)

		written, werr := os.read_entire_file(r.config_path, alloc)
		testing.expect_value(t, werr, nil)
		defer delete(written, alloc)
		_, body, has_hdr := strip_managed_template_header(string(written))
		testing.expect(t, has_hdr)
		testing.expect_value(t, body, custom_central)
	}

	// 3. Existing INVALID central user template fails fast (MUST NOT silently fall back to embedded!).
	proj_bad, _ := os.join_path({tmp_root, "proj_bad"}, alloc)
	defer delete(proj_bad, alloc)
	testing.expect_value(t, os.make_directory(proj_bad), nil)
	central_invalid, _ := os.join_path({tmp_root, "central_invalid.toml"}, alloc)
	defer delete(central_invalid, alloc)
	testing.expect_value(t, os.write_entire_file(central_invalid, "[workspace]\nbogus_key = 1\n"), nil)
	{
		r := _init_project_resolved_with_central(proj_bad, "", central_invalid, false, alloc)
		defer init_result_destroy(&r)
		testing.expect_value(t, r.status, Init_Status.Template_Invalid)
		testing.expect_value(t, r.template_path, central_invalid)
		testing.expect(t, !os.exists(r.config_path), "invalid central template must not write mimir.toml")
	}

	// 4. Explicit --template overrides both central and embedded.
	proj_exp, _ := os.join_path({tmp_root, "proj_exp"}, alloc)
	defer delete(proj_exp, alloc)
	testing.expect_value(t, os.make_directory(proj_exp), nil)
	explicit_tpl, _ := os.join_path({tmp_root, "explicit.toml"}, alloc)
	defer delete(explicit_tpl, alloc)
	explicit_body := "# explicit\n[workspace]\ninclude = [\"lib/**\"]\nignore = []\nrespect_gitignore = true\nthreads = 1\n"
	testing.expect_value(t, os.write_entire_file(explicit_tpl, explicit_body), nil)
	{
		r := _init_project_resolved_with_central(proj_exp, explicit_tpl, central_valid, false, alloc)
		defer init_result_destroy(&r)
		testing.expect_value(t, r.status, Init_Status.Ok)
		testing.expect_value(t, r.template_path, explicit_tpl)
	}
}

@(private = "file")
_assert_template_covers_fields :: proc(
	t: ^testing.T,
	section_path: string,
	tbl: ^toml.Table,
	fields: []Field_Spec,
) {
	for f in fields {
		if f.kind == .Table && len(f.sub_fields) == 0 {
			// Dynamic key-value map tables (e.g. [lint.rules]) are intentionally omitted from templates/mimir.toml.
			continue
		}
		if f.kind == .Table && len(f.sub_fields) > 0 {
			sub_val, sub_found := _find_toml_entry(tbl, f.name)
			testing.expectf(
				t,
				sub_found && sub_val != nil && sub_val.kind == .Table,
				"AGENTS.md invariant: fixed-schema subtable [%s] MUST be explicitly present with canonical defaults in templates/mimir.toml",
				f.sub_section,
			)
			if sub_found && sub_val != nil && sub_val.kind == .Table {
				_assert_template_covers_fields(t, f.sub_section, sub_val.table, f.sub_fields)
			}
			continue
		}
		if section_path == "check" && f.name == "lib_dir" {
			// Optional path override intentionally omitted from canonical template.
			continue
		}
		_, found := _find_toml_entry(tbl, f.name)
		testing.expectf(
			t,
			found,
			"AGENTS.md invariant: field '%s' in [%s] MUST be explicitly listed with its canonical default in templates/mimir.toml",
			f.name,
			section_path,
		)
	}
}

@(private = "file", require_results)
_find_toml_entry :: proc(tbl: ^toml.Table, key: string) -> (^toml.Value, bool) {
	if tbl == nil {
		return nil, false
	}
	for &e in tbl.entries {
		if e.key == key {
			return &e.value, true
		}
	}
	return nil, false
}

@(test)
test_canonical_template_includes_all_schema_sections_and_subtables :: proc(t: ^testing.T) {
	alloc := context.allocator
	tpl := default_mimir_config_template()

	// 1. Canonical template must strictly validate with 0 errors and explicit flags set.
	cfg, st := parse_and_validate_bytes("templates/mimir.toml", transmute([]u8)tpl, alloc)
	defer config_destroy(&cfg)
	testing.expect_value(t, st, Load_Status.Ok)
	testing.expect(t, cfg.valid)
	testing.expect(t, cfg.lint.has_complexity, "templates/mimir.toml must include [lint.complexity]")
	testing.expect(t, cfg.test.e2e.has_chaos, "templates/mimir.toml must include [test.e2e.chaos]")
	testing.expect(t, cfg.has_skill, "templates/mimir.toml must include [skill]")

	// 2. Every registered section & fixed-schema subtable (and every non-map key inside)
	//    must be explicitly present in templates/mimir.toml (enforces AGENTS.md discoverability rule).
	parse_arena: arena.Arena
	testing.expect_value(t, arena.init(&parse_arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 256 * mem.Kilobyte,
		commit_size  = 16 * mem.Kilobyte,
	}), nil)
	defer arena.destroy(&parse_arena)

	parsed := toml.parse_string(&parse_arena, tpl)
	testing.expect(t, !parsed.has_errors && parsed.doc != nil && parsed.doc.root != nil)

	for sec in REGISTERED_SECTIONS {
		sec_val, sec_found := _find_toml_entry(parsed.doc.root, sec.name)
		testing.expectf(
			t,
			sec_found && sec_val != nil && sec_val.kind == .Table,
			"AGENTS.md invariant: section [%s] MUST be explicitly present in templates/mimir.toml",
			sec.name,
		)
		if sec_found && sec_val != nil && sec_val.kind == .Table {
			_assert_template_covers_fields(t, sec.name, sec_val.table, sec.fields)
		}
	}

	// 3. Existing project mimir.toml without [lint.complexity] or [test.e2e.chaos] upgrades cleanly via config sync --merge.
	legacy_user := `[workspace]
include = ["src/**"]
ignore = [".git/**"]
cache_dir = ".mimir/cache"
respect_gitignore = true
threads = 0

[lint]
type_aware = true
typos = true
unused = true
entry_points = []
ignore_words = []
plugins = []
warnings_as_errors = false

[test.e2e]
url = "http://127.0.0.1:4173"
`
	m := merge_config_with_template("mimir.toml", legacy_user, tpl, {}, alloc)
	defer config_merge_result_destroy(&m)
	testing.expect_value(t, m.status, Config_Merge_Status.Ok)
	testing.expect(t, m.validated_cfg.valid)
	testing.expect(t, m.validated_cfg.lint.has_complexity, "merge must add [lint.complexity] from canonical template")
	testing.expect(t, m.validated_cfg.test.e2e.has_chaos, "merge must add [test.e2e.chaos] from canonical template")
	testing.expect_value(t, m.validated_cfg.test.e2e.url, "http://127.0.0.1:4173")
}

@(test)
test_config_merge_logical_section_and_subtable_insertion :: proc(t: ^testing.T) {
	alloc := context.allocator
	tpl := default_mimir_config_template()

	// Helper assertion: verify clean merge, strict validation, zero actionable diff, zero triple newlines,
	// and strict 100% idempotency on second merge.
	assert_clean_idempotent :: proc(t: ^testing.T, label: string, m: ^Config_Merge_Result, tpl_src: string, nl: string, alloc: mem.Allocator) {
		testing.expectf(t, m.status == .Ok, "%s: expected .Ok, got %v", label, m.status)
		testing.expectf(t, m.validated_cfg.valid, "%s: merged config must validate cleanly", label)
		triple_nl := "\r\n\r\n\r\n" if nl == "\r\n" else "\n\n\n"
		testing.expectf(t, !strings.contains(m.merged, triple_nl), "%s: must not introduce double blank lines", label)
		if nl == "\r\n" {
			// Every LF in a CRLF file must be preceded by CR.
			for i in 0 ..< len(m.merged) {
				if m.merged[i] == '\n' {
					testing.expectf(t, i > 0 && m.merged[i - 1] == '\r', "%s: stray bare LF in CRLF config at byte %d", label, i)
				}
			}
		}

		d := compute_config_diff(m.merged, tpl_src, {}, alloc)
		defer config_diff_destroy(&d)
		testing.expectf(t, !config_diff_has_actionable(&d), "%s: expected 0 actionable diff items after merge", label)

		m2 := merge_config_with_template("mimir.toml", m.merged, tpl_src, {}, alloc)
		defer config_merge_result_destroy(&m2)
		testing.expectf(t, m2.status == .No_Changes, "%s: second merge must be No_Changes, got %v", label, m2.status)
		testing.expect_value(t, m2.added_keys, 0)
		testing.expect_value(t, m2.added_sections, 0)
	}

	// 1a. Missing `[test.e2e.chaos]` when `[test.e2e]` is followed by `# Overrides comment\n[[overrides]]`:
	//     `[test.e2e.chaos]` lands immediately after `[test.e2e]` and BEFORE `# Overrides comment\n[[overrides]]`.
	{
		chaos_pos := strings.index(tpl, "\n\n[test.e2e.chaos]")
		testing.expect(t, chaos_pos > 0, "canonical template must include [test.e2e.chaos]")
		proj_ov, cat_err := strings.concatenate({
			tpl[:chaos_pos],
			"\n\n# Overrides comment\n[[overrides]]\nfiles = [\"**/*.test.ts\"]\n[overrides.fmt]\nline_width = 80\n",
		}, alloc)
		testing.expect_value(t, cat_err, mem.Allocator_Error.None)
		defer delete(proj_ov, alloc)

		m := merge_config_with_template("mimir.toml", proj_ov, tpl, {}, alloc)
		defer config_merge_result_destroy(&m)
		assert_clean_idempotent(t, "chaos_before_overrides", &m, tpl, "\n", alloc)

		idx_e2e := strings.index(m.merged, "[test.e2e]\n")
		idx_chaos := strings.index(m.merged, "[test.e2e.chaos]\n")
		idx_ov_cmt := strings.index(m.merged, "# Overrides comment\n[[overrides]]")
		testing.expect(t, idx_e2e > 0 && idx_chaos > idx_e2e && idx_ov_cmt > idx_chaos,
			"[test.e2e.chaos] must land immediately after [test.e2e] and before # Overrides comment")
	}

	// 1b. Missing `[test.e2e.chaos]` when `[test.e2e]` is followed by another section `[map]` in custom user order:
	//     `[test.e2e.chaos]` lands immediately after `[test.e2e]` and BEFORE `# Custom map section\n[map]`!
	{
		proj := `[workspace]
include = ["src/**"]
ignore = [".git/**"]
cache_dir = ".mimir/cache"
respect_gitignore = true
threads = 0

[check]
tsconfig = "tsconfig.json"
svelte = true
astro = true
jsx = true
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
import_order = ".mimir/fmt/import-order.toml"
css_order = ".mimir/fmt/css-order.toml"

[lint]
type_aware = true
typos = true
unused = true
entry_points = []
ignore_words = []
plugins = []
warnings_as_errors = false

[lint.complexity]
cognitive_warn = 15
cognitive_error = 25
nesting_warn = 4
nesting_error = 6

[test]
runner = "auto"
runner_cmd = []
test_patterns = ["**/*.test.*"]
timeout_ms = 30000
coverage_provider = "mimir-v8"
setup_files = []

[test.mutate]
include = ["src/**"]
exclude = ["**/*.test.*"]
mutators = ["all"]
budget = 0
timeout_ms = 5000
timeout_factor = 3
workers = 0
type_check = true
cache = true
dry_run_timeout_ms = 60000

[test.fuzz]
patterns = ["**/*.fuzz.*"]
default_time_ms = 5000
default_runs = 5000
timeout_ms = 250
allow_throws = "custom"
loader = "auto"
stub_assets = false

[test.e2e]
url = "http://127.0.0.1:4173"

# Custom map section
[map]
include_locals = false
max_file_size = 4194304
test_patterns = ["**/*.test.*"]
entry_points = []
`
		m := merge_config_with_template("mimir.toml", proj, tpl, {}, alloc)
		defer config_merge_result_destroy(&m)
		assert_clean_idempotent(t, "chaos_after_e2e_before_map", &m, tpl, "\n", alloc)

		idx_e2e := strings.index(m.merged, "[test.e2e]\n")
		idx_chaos := strings.index(m.merged, "[test.e2e.chaos]\n")
		idx_map_cmt := strings.index(m.merged, "# Custom map section\n[map]")
		testing.expect(t, idx_e2e > 0 && idx_chaos > idx_e2e && idx_map_cmt > idx_chaos,
			"[test.e2e.chaos] must land immediately after [test.e2e] and before # Custom map section")
	}

	// 2a. Missing `[lint.complexity]` with `[lint]`, `[map]`, `[test]` present:
	//     `[lint.complexity]` lands immediately after `[lint]` and BEFORE `# Map section\n[map]`, NOT at bottom!
	{
		proj := `[workspace]
include = ["src/**"]
ignore = [".git/**"]
cache_dir = ".mimir/cache"
respect_gitignore = true
threads = 0

[lint]
type_aware = true
typos = true
unused = true
entry_points = []
ignore_words = []
plugins = []
warnings_as_errors = false

# Map section
[map]
include_locals = false
max_file_size = 4194304
test_patterns = ["**/*.test.*"]
entry_points = []

[test]
runner = "auto"
runner_cmd = []
test_patterns = ["**/*.test.*"]
timeout_ms = 30000
coverage_provider = "mimir-v8"
setup_files = []
`
		m := merge_config_with_template("mimir.toml", proj, tpl, {}, alloc)
		defer config_merge_result_destroy(&m)
		assert_clean_idempotent(t, "lint_complexity_after_lint", &m, tpl, "\n", alloc)

		idx_ws := strings.index(m.merged, "[workspace]")
		idx_chk := strings.index(m.merged, "[check]")
		idx_fmt := strings.index(m.merged, "[fmt]")
		idx_lint := strings.index(m.merged, "[lint]\n")
		idx_cplx := strings.index(m.merged, "[lint.complexity]")
		idx_map_cmt := strings.index(m.merged, "# Map section\n[map]")
		idx_test := strings.index(m.merged, "[test]\n")
		idx_mut := strings.index(m.merged, "[test.mutate]")
		testing.expect(t,
			idx_ws == 0 && idx_chk > idx_ws && idx_fmt > idx_chk && idx_lint > idx_fmt &&
				idx_cplx > idx_lint && idx_map_cmt > idx_cplx && idx_test > idx_map_cmt && idx_mut > idx_test,
			"[lint.complexity] must land directly after [lint] and before # Map section")
	}

	// 2b. Missing `[lint.complexity]` when `[lint.rules]` directly follows `[lint]`:
	//     `[lint.complexity]` lands right after `[lint.rules]` and before `[map]`!
	{
		proj := `[workspace]
include = ["src/**"]
ignore = [".git/**"]
cache_dir = ".mimir/cache"
respect_gitignore = true
threads = 0

[lint]
type_aware = true
typos = true
unused = true
entry_points = []
ignore_words = []
plugins = []
warnings_as_errors = false

[lint.rules]
"no-explicit-any" = "warn"

[map]
include_locals = false
max_file_size = 4194304
test_patterns = ["**/*.test.*"]
entry_points = []
`
		m := merge_config_with_template("mimir.toml", proj, tpl, {}, alloc)
		defer config_merge_result_destroy(&m)
		assert_clean_idempotent(t, "lint_complexity_after_lint_rules", &m, tpl, "\n", alloc)

		idx_lint := strings.index(m.merged, "[lint]\n")
		idx_rules := strings.index(m.merged, "[lint.rules]\n")
		idx_cplx := strings.index(m.merged, "[lint.complexity]\n")
		idx_map := strings.index(m.merged, "[map]\n")
		testing.expect(t, idx_lint > 0 && idx_rules > idx_lint && idx_cplx > idx_rules && idx_map > idx_cplx,
			"[lint.complexity] must land after [lint.rules] and before [map]")
	}

	// 3. Missing `[map]` with `[workspace]`, `[lint]`, `# My test block\n[test]`:
	//    `[map]` lands after `[lint]` (and `[lint.complexity]`) and strictly BEFORE `# My test block`!
	{
		proj := `[workspace]
include = ["src/**"]
ignore = [".git/**"]
cache_dir = ".mimir/cache"
respect_gitignore = true
threads = 0

[lint]
type_aware = true
typos = true
unused = true
entry_points = []
ignore_words = []
plugins = []
warnings_as_errors = false

# My test block
# Second comment line for test
[test]
runner = "auto"
runner_cmd = []
test_patterns = ["**/*.test.*"]
timeout_ms = 30000
coverage_provider = "mimir-v8"
setup_files = []
`
		m := merge_config_with_template("mimir.toml", proj, tpl, {}, alloc)
		defer config_merge_result_destroy(&m)
		assert_clean_idempotent(t, "map_before_commented_test", &m, tpl, "\n", alloc)

		idx_lint := strings.index(m.merged, "[lint]\n")
		idx_cplx := strings.index(m.merged, "[lint.complexity]\n")
		idx_map := strings.index(m.merged, "[map]\n")
		idx_test_cmt := strings.index(m.merged, "# My test block\n# Second comment line for test\n[test]\n")
		testing.expect(t, idx_lint > 0 && idx_cplx > idx_lint && idx_map > idx_cplx && idx_test_cmt > idx_map,
			"[map] must land after [lint.complexity] and before # My test block (keeping both comment lines attached to [test])")
	}

	// 4. Missing `[test.fuzz]` when `[test]`, `[test.mutate]`, `# E2E block\n[test.e2e]` exist:
	//    `[test.fuzz]` lands cleanly between `[test.mutate]` and `# E2E block\n[test.e2e]`!
	{
		proj := `[workspace]
include = ["src/**"]
ignore = [".git/**"]
cache_dir = ".mimir/cache"
respect_gitignore = true
threads = 0

[test]
runner = "auto"
runner_cmd = []
test_patterns = ["**/*.test.*"]
timeout_ms = 30000
coverage_provider = "mimir-v8"
setup_files = []

[test.mutate]
include = ["src/**"]
exclude = ["**/*.test.*"]
mutators = ["all"]
budget = 0
timeout_ms = 5000
timeout_factor = 3
workers = 0
type_check = true
cache = true
dry_run_timeout_ms = 60000

# E2E block
[test.e2e]
url = "http://127.0.0.1:4173"
`
		m := merge_config_with_template("mimir.toml", proj, tpl, {}, alloc)
		defer config_merge_result_destroy(&m)
		assert_clean_idempotent(t, "test_fuzz_between_mutate_and_e2e", &m, tpl, "\n", alloc)

		idx_test := strings.index(m.merged, "[test]\n")
		idx_mut := strings.index(m.merged, "[test.mutate]\n")
		idx_fuzz := strings.index(m.merged, "[test.fuzz]\n")
		idx_e2e_cmt := strings.index(m.merged, "# E2E block\n[test.e2e]\n")
		idx_chaos := strings.index(m.merged, "[test.e2e.chaos]\n")
		testing.expect(t,
			idx_test > 0 && idx_mut > idx_test && idx_fuzz > idx_mut &&
				idx_e2e_cmt > idx_fuzz && idx_chaos > idx_e2e_cmt,
			"[test.fuzz] must land between [test.mutate] and # E2E block\\n[test.e2e], followed by [test.e2e.chaos]")
	}

	// 5. User-reordered config (`[test]` + `[test.e2e]` BEFORE `[lint]`):
	//    existing `[test]`, `[test.e2e]`, and `[lint]` are NEVER reordered;
	//    missing `[test.e2e.chaos]` lands right after `[test.e2e]` (before `[lint]`),
	//    missing `[lint.complexity]` lands right after `[lint]`!
	{
		proj := `[workspace]
include = ["src/**"]
ignore = [".git/**"]
cache_dir = ".mimir/cache"
respect_gitignore = true
threads = 0

[test]
runner = "auto"
runner_cmd = []
test_patterns = ["**/*.test.*"]
timeout_ms = 30000
coverage_provider = "mimir-v8"
setup_files = []

[test.e2e]
url = "http://127.0.0.1:4173"

# User lint section placed last
[lint]
type_aware = true
typos = true
unused = true
entry_points = []
ignore_words = []
plugins = []
warnings_as_errors = false
`
		m := merge_config_with_template("mimir.toml", proj, tpl, {}, alloc)
		defer config_merge_result_destroy(&m)
		assert_clean_idempotent(t, "user_reordered_test_before_lint", &m, tpl, "\n", alloc)

		idx_ws := strings.index(m.merged, "[workspace]\n")
		idx_test := strings.index(m.merged, "[test]\n")
		idx_mut := strings.index(m.merged, "[test.mutate]\n")
		idx_fuzz := strings.index(m.merged, "[test.fuzz]\n")
		idx_e2e := strings.index(m.merged, "[test.e2e]\n")
		idx_chaos := strings.index(m.merged, "[test.e2e.chaos]\n")
		idx_lint_cmt := strings.index(m.merged, "# User lint section placed last\n[lint]\n")
		idx_cplx := strings.index(m.merged, "[lint.complexity]\n")
		testing.expect(t,
			idx_ws == 0 && idx_test > idx_ws && idx_mut > idx_test && idx_fuzz > idx_mut &&
				idx_e2e > idx_fuzz && idx_chaos > idx_e2e && idx_lint_cmt > idx_chaos && idx_cplx > idx_lint_cmt,
			"reordered [test] before [lint] must stay in user order with [test.e2e.chaos] after [test.e2e] and [lint.complexity] after [lint]")
	}

	// 6. CRLF + adjacent key insert & section insert at the EXACT SAME byte offset (no blank line between sections!):
	//    verifies key insert stays inside `[lint]`, `[lint.complexity]` + `[map]` follow cleanly with CRLF and no mashed lines!
	{
		proj_crlf := "[workspace]\r\n" +
			"include = [\"src/**\"]\r\n" +
			"ignore = [\".git/**\"]\r\n" +
			"cache_dir = \".mimir/cache\"\r\n" +
			"respect_gitignore = true\r\n" +
			"threads = 0\r\n" +
			"\r\n" +
			"[lint]\r\n" +
			"type_aware = true\r\n" +
			"typos = true\r\n" +
			"unused = true\r\n" +
			"entry_points = []\r\n" +
			"ignore_words = []\r\n" +
			"plugins = []\r\n" +
			"# Tightly adjacent test section\r\n" +
			"[test]\r\n" +
			"runner = \"auto\"\r\n"

		m := merge_config_with_template("mimir.toml", proj_crlf, tpl, {}, alloc)
		defer config_merge_result_destroy(&m)
		assert_clean_idempotent(t, "crlf_same_offset_key_and_section", &m, tpl, "\r\n", alloc)

		idx_wae := strings.index(m.merged, "warnings_as_errors = false\r\n\r\n[lint.complexity]\r\n")
		idx_map := strings.index(m.merged, "[map]\r\n")
		idx_test_cmt := strings.index(m.merged, "# Tightly adjacent test section\r\n[test]\r\n")
		testing.expect(t, idx_wae > 0 && idx_map > idx_wae && idx_test_cmt > idx_map,
			"same-offset key insert must precede [lint.complexity] and [map], all before # Tightly adjacent test section with clean CRLF")
	}
}

@(test)
test_e2e_chrome_args_validation_schema_diff_and_sync :: proc(t: ^testing.T) {
	alloc := context.allocator

	// 1. Canonical defaults have empty chrome_args.
	def := default_test_e2e_config()
	testing.expect_value(t, len(def.chrome_args), 0)

	// 2. Omitted or explicit empty chrome_args parses cleanly.
	{
		empty_src := VALID_WORKSPACE_ONLY + "[test.e2e]\nchrome_args = []\n"
		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)string(empty_src), alloc)
		defer config_destroy(&cfg)
		testing.expect_value(t, st, Load_Status.Ok)
		testing.expect_value(t, len(cfg.test.e2e.chrome_args), 0)
	}

	// 3. Valid Chrome CLI flags (including WebGL/SwiftShader + single-dash flags) preserve exact order.
	{
		raw := VALID_WORKSPACE_ONLY + `
[test.e2e]
chrome_args = [
  "--use-gl=angle",
  "--use-angle=swiftshader",
  "--enable-unsafe-swiftshader",
  "--lang=de-DE",
  "-v",
]
`
		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)raw, alloc)
		defer config_destroy(&cfg)
		testing.expect_value(t, st, Load_Status.Ok)
		testing.expect_value(t, len(cfg.test.e2e.chrome_args), 5)
		testing.expect_value(t, cfg.test.e2e.chrome_args[0], "--use-gl=angle")
		testing.expect_value(t, cfg.test.e2e.chrome_args[1], "--use-angle=swiftshader")
		testing.expect_value(t, cfg.test.e2e.chrome_args[2], "--enable-unsafe-swiftshader")
		testing.expect_value(t, cfg.test.e2e.chrome_args[3], "--lang=de-DE")
		testing.expect_value(t, cfg.test.e2e.chrome_args[4], "-v")
	}

	// 4. Reject invalid types, empty/whitespace/positional values, and all reserved Mimir-managed flags.
	{
		Bad_Case :: struct {
			name: string,
			toml: string,
			code: diag.Diag_Code,
		}
		bad_cases := [?]Bad_Case{
			{"not_array", "[test.e2e]\nchrome_args = \"--use-gl=angle\"\n", DIAG_X_CFG_TYPE_MISMATCH},
			{"non_string_elem", "[test.e2e]\nchrome_args = [42]\n", DIAG_X_CFG_TYPE_MISMATCH},
			{"empty_elem", "[test.e2e]\nchrome_args = [\"\"]\n", DIAG_X_CFG_VALUE_OUT_OF_RANGE},
			{"whitespace_only", "[test.e2e]\nchrome_args = [\"   \"]\n", DIAG_X_CFG_VALUE_OUT_OF_RANGE},
			{"leading_space", "[test.e2e]\nchrome_args = [\" --use-gl=angle\"]\n", DIAG_X_CFG_VALUE_OUT_OF_RANGE},
			{"positional_url", "[test.e2e]\nchrome_args = [\"https://example.com\"]\n", DIAG_X_CFG_VALUE_OUT_OF_RANGE},
			{"bare_single_dash", "[test.e2e]\nchrome_args = [\"-\"]\n", DIAG_X_CFG_VALUE_OUT_OF_RANGE},
			{"bare_double_dash", "[test.e2e]\nchrome_args = [\"--\"]\n", DIAG_X_CFG_VALUE_OUT_OF_RANGE},
			{"empty_name_before_eq", "[test.e2e]\nchrome_args = [\"--=foo\"]\n", DIAG_X_CFG_VALUE_OUT_OF_RANGE},
			{"space_in_flag_name", "[test.e2e]\nchrome_args = [\"--use-gl angle\"]\n", DIAG_X_CFG_VALUE_OUT_OF_RANGE},
			{"newline_in_flag", "[test.e2e]\nchrome_args = [\"--foo\\n--bar\"]\n", DIAG_X_CFG_VALUE_OUT_OF_RANGE},
			{"reserved_rdp_eq", "[test.e2e]\nchrome_args = [\"--remote-debugging-port=9222\"]\n", DIAG_X_CFG_VALUE_OUT_OF_RANGE},
			{"reserved_rdp_bare", "[test.e2e]\nchrome_args = [\"--remote-debugging-port\"]\n", DIAG_X_CFG_VALUE_OUT_OF_RANGE},
			{"reserved_rdp_single_dash_upper", "[test.e2e]\nchrome_args = [\"-REMOTE-DEBUGGING-PORT=0\"]\n", DIAG_X_CFG_VALUE_OUT_OF_RANGE},
			{"reserved_rd_pipe", "[test.e2e]\nchrome_args = [\"--remote-debugging-pipe\"]\n", DIAG_X_CFG_VALUE_OUT_OF_RANGE},
			{"reserved_rd_addr", "[test.e2e]\nchrome_args = [\"--remote-debugging-address=0.0.0.0\"]\n", DIAG_X_CFG_VALUE_OUT_OF_RANGE},
			{"reserved_udd_eq", "[test.e2e]\nchrome_args = [\"--user-data-dir=/tmp/x\"]\n", DIAG_X_CFG_VALUE_OUT_OF_RANGE},
			{"reserved_udd_bare", "[test.e2e]\nchrome_args = [\"--user-data-dir\"]\n", DIAG_X_CFG_VALUE_OUT_OF_RANGE},
			{"reserved_headless_eq", "[test.e2e]\nchrome_args = [\"--headless=new\"]\n", DIAG_X_CFG_VALUE_OUT_OF_RANGE},
			{"reserved_headless_bare", "[test.e2e]\nchrome_args = [\"--headless\"]\n", DIAG_X_CFG_VALUE_OUT_OF_RANGE},
			{"reserved_headless_single_upper", "[test.e2e]\nchrome_args = [\"-HEADLESS=old\"]\n", DIAG_X_CFG_VALUE_OUT_OF_RANGE},
		}
		for tc in bad_cases {
			src, _ := strings.concatenate({VALID_WORKSPACE_ONLY, tc.toml}, alloc)
			defer delete(src, alloc)
			cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)src, alloc)
			defer config_destroy(&cfg)
			testing.expectf(
				t,
				st == .Invalid && len(cfg.diags.items) >= 1 && cfg.diags.items[0].code == tc.code,
				"chrome_args case '%s': expected %v, got status=%v diags=%d",
				tc.name,
				tc.code,
				st,
				len(cfg.diags.items),
			)
		}
	}

	// 5. Schema output includes chrome_args under [test.e2e] and stays within < 7900 byte budget.
	{
		sb_sub: strings.Builder
		strings.builder_init(&sb_sub, alloc)
		defer strings.builder_destroy(&sb_sub)
		ok_sub, err_sub := write_schema(strings.to_writer(&sb_sub), "test.e2e")
		testing.expect(t, ok_sub && err_sub == .None)
		testing.expect(t, strings.contains(strings.to_string(sb_sub), "chrome_args: string[]"))

		sb_all: strings.Builder
		strings.builder_init(&sb_all, alloc)
		defer strings.builder_destroy(&sb_all)
		ok_all, err_all := write_schema(strings.to_writer(&sb_all))
		testing.expect(t, ok_all && err_all == .None)
		testing.expectf(t, len(strings.to_string(sb_all)) < 7900, "full schema must stay < 7900 bytes, got %d", len(strings.to_string(sb_all)))
	}

	// 6. Diff & sync --merge detect missing chrome_args and preserve customized chrome_args.
	{
		emb := default_mimir_config_template()
		USER_MISSING :: VALID_WORKSPACE_ONLY + "[test.e2e]\nurl = \"http://127.0.0.1:5173\"\n"
		diff_missing := compute_config_diff(USER_MISSING, emb, {}, alloc)
		defer config_diff_destroy(&diff_missing)
		saw_missing := false
		for item in diff_missing.items {
			if item.category == .Missing_Optional && item.section == "test.e2e" && item.key == "chrome_args" {
				saw_missing = true
			}
		}
		testing.expect(t, saw_missing, "diff must report missing optional chrome_args")

		m_add := merge_config_with_template("mimir.toml", USER_MISSING, emb, {}, alloc)
		defer config_merge_result_destroy(&m_add)
		testing.expect_value(t, m_add.status, Config_Merge_Status.Ok)
		testing.expect(t, m_add.validated_cfg.valid)
		testing.expect(t, strings.contains(m_add.merged, "chrome_args = []"))

		USER_CUSTOM :: VALID_WORKSPACE_ONLY + "[test.e2e]\nchrome_args = [\"--use-gl=angle\", \"--use-angle=swiftshader\"]\n"
		diff_custom := compute_config_diff(USER_CUSTOM, emb, {}, alloc)
		defer config_diff_destroy(&diff_custom)
		testing.expect_value(t, diff_custom.unknown_count, 0)
		testing.expect(t, !diff_custom.has_schema_errors)

		m_keep := merge_config_with_template("mimir.toml", USER_CUSTOM, emb, {}, alloc)
		defer config_merge_result_destroy(&m_keep)
		testing.expect(t, m_keep.status == .Ok || m_keep.status == .No_Changes)
		testing.expect(t, m_keep.validated_cfg.valid)
		testing.expect_value(t, len(m_keep.validated_cfg.test.e2e.chrome_args), 2)
		testing.expect_value(t, m_keep.validated_cfg.test.e2e.chrome_args[0], "--use-gl=angle")
		testing.expect_value(t, m_keep.validated_cfg.test.e2e.chrome_args[1], "--use-angle=swiftshader")
	}
}

@(test)
test_e2e_cwd_validation_and_defaults :: proc(t: ^testing.T) {
	alloc := context.allocator

	// 1. Default is "" (workspace root).
	def := default_test_e2e_config()
	testing.expect_value(t, def.cwd, "")

	// 2. Omitting cwd keeps default "".
	{
		src := VALID_WORKSPACE_ONLY + "[test.e2e]\nstart_command = [\"pnpm\", \"dev\"]\n"
		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)src, alloc)
		defer config_destroy(&cfg)
		testing.expect_value(t, st, Load_Status.Ok)
		testing.expect(t, cfg.valid)
		testing.expect_value(t, cfg.test.e2e.cwd, "")
	}

	// 3. Valid empty and relative paths.
	for valid_cwd in ([]string{"", "apps/desktop/frontend", "./apps/web", "frontend"}) {
		src, _ := strings.concatenate({
			VALID_WORKSPACE_ONLY,
			"[test.e2e]\nstart_command = [\"pnpm\", \"dev\"]\ncwd = \"",
			valid_cwd,
			"\"\n",
		}, alloc)
		defer delete(src, alloc)
		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)src, alloc)
		defer config_destroy(&cfg)
		testing.expectf(t, st == .Ok && cfg.valid, "expected valid cwd %q", valid_cwd)
		testing.expect_value(t, cfg.test.e2e.cwd, valid_cwd)
	}

	// 4. Invalid values rejected: non-string, absolute, drive-qualified, `..` traversal, NUL byte.
	Bad_Case :: struct {
		name: string,
		toml: string,
		code: diag.Diag_Code,
	}
	bad_cases := []Bad_Case{
		{"non_string", "[test.e2e]\ncwd = 123\n", DIAG_X_CFG_TYPE_MISMATCH},
		{"abs_posix", "[test.e2e]\ncwd = \"/etc\"\n", DIAG_X_CFG_INVALID_PATH},
		{"abs_win", "[test.e2e]\ncwd = \"\\\\etc\"\n", DIAG_X_CFG_INVALID_PATH},
		{"drive_qualified", "[test.e2e]\ncwd = \"C:/apps/web\"\n", DIAG_X_CFG_INVALID_PATH},
		{"dotdot_root", "[test.e2e]\ncwd = \"..\"\n", DIAG_X_CFG_INVALID_PATH},
		{"dotdot_nested", "[test.e2e]\ncwd = \"apps/../secret\"\n", DIAG_X_CFG_INVALID_PATH},
		{"dotdot_backslash", "[test.e2e]\ncwd = \"apps\\\\..\\\\secret\"\n", DIAG_X_CFG_INVALID_PATH},
		{"nul_byte", "[test.e2e]\ncwd = \"apps/\\u0000web\"\n", DIAG_X_CFG_INVALID_PATH},
	}
	for tc in bad_cases {
		src, _ := strings.concatenate({VALID_WORKSPACE_ONLY, tc.toml}, alloc)
		defer delete(src, alloc)
		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)src, alloc)
		defer config_destroy(&cfg)
		testing.expectf(
			t,
			st == .Invalid && len(cfg.diags.items) >= 1 && cfg.diags.items[0].code == tc.code,
			"cwd case '%s': expected %v, got status=%v diags=%d",
			tc.name,
			tc.code,
			st,
			len(cfg.diags.items),
		)
	}
}

@(test)
test_skill_config_validation_schema_diff_and_sync :: proc(t: ^testing.T) {
	alloc := context.allocator

	// 1. Omitted [skill] -> valid == true, has_skill == false, canonical defaults.
	{
		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)string(VALID_WORKSPACE_ONLY), alloc)
		defer config_destroy(&cfg)
		testing.expect_value(t, st, Load_Status.Ok)
		testing.expect(t, cfg.valid)
		testing.expect(t, !cfg.has_skill)
		testing.expect_value(t, cfg.skill.dir, DEFAULT_SKILL_DIR)
		testing.expect_value(t, len(cfg.skill.packs), 2)
		testing.expect_value(t, cfg.skill.packs[0], "mimir")
		testing.expect_value(t, cfg.skill.packs[1], "odin-modern")
	}

	// 2. Empty [skill] table -> valid == true, has_skill == true, canonical defaults preserved.
	{
		src := VALID_WORKSPACE_ONLY + "\n[skill]\n"
		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)src, alloc)
		defer config_destroy(&cfg)
		testing.expect_value(t, st, Load_Status.Ok)
		testing.expect(t, cfg.valid)
		testing.expect(t, cfg.has_skill)
		testing.expect_value(t, cfg.skill.dir, DEFAULT_SKILL_DIR)
		testing.expect_value(t, len(cfg.skill.packs), 2)
		testing.expect_value(t, cfg.skill.packs[0], "mimir")
		testing.expect_value(t, cfg.skill.packs[1], "odin-modern")
	}

	// 3. Custom [skill] with custom relative dir & single pack (plus trailing slash normalization).
	{
		src := VALID_WORKSPACE_ONLY + "\n[skill]\ndir = \"specs/skills\"\npacks = [\"mimir\"]\n"
		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)src, alloc)
		defer config_destroy(&cfg)
		testing.expect_value(t, st, Load_Status.Ok)
		testing.expect(t, cfg.valid)
		testing.expect(t, cfg.has_skill)
		testing.expect_value(t, cfg.skill.dir, "specs/skills")
		testing.expect_value(t, len(cfg.skill.packs), 1)
		testing.expect_value(t, cfg.skill.packs[0], "mimir")
	}
	{
		src := VALID_WORKSPACE_ONLY + "\n[skill]\ndir = \"specs/skills/\"\npacks = [\"odin-modern\", \"mimir\"]\n"
		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)src, alloc)
		defer config_destroy(&cfg)
		testing.expect_value(t, st, Load_Status.Ok)
		testing.expect(t, cfg.valid)
		testing.expect_value(t, cfg.skill.dir, "specs/skills")
		testing.expect_value(t, len(cfg.skill.packs), 2)
		testing.expect_value(t, cfg.skill.packs[0], "odin-modern")
		testing.expect_value(t, cfg.skill.packs[1], "mimir")
	}

	// 4. Empty packs = [] accepted cleanly (explicitly disables all embedded packs).
	{
		src := VALID_WORKSPACE_ONLY + "\n[skill]\npacks = []\n"
		cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)src, alloc)
		defer config_destroy(&cfg)
		testing.expect_value(t, st, Load_Status.Ok)
		testing.expect(t, cfg.valid)
		testing.expect(t, cfg.has_skill)
		testing.expect_value(t, cfg.skill.dir, DEFAULT_SKILL_DIR)
		testing.expect_value(t, len(cfg.skill.packs), 0)
	}

	// 5. Invalid dir, unknown/duplicate packs, wrong types, unknown keys, and overrides rejection.
	{
		Bad_Case :: struct {
			name: string,
			body: string,
			code: diag.Diag_Code,
		}
		bad_cases := []Bad_Case{
			{"empty_dir", "[skill]\ndir = \"\"\n", DIAG_X_CFG_INVALID_PATH},
			{"abs_posix_dir", "[skill]\ndir = \"/abs/path\"\n", DIAG_X_CFG_INVALID_PATH},
			{"abs_win_dir", "[skill]\ndir = \"\\\\abs\\\\path\"\n", DIAG_X_CFG_INVALID_PATH},
			{"drive_dir", "[skill]\ndir = \"C:skills\"\n", DIAG_X_CFG_INVALID_PATH},
			{"drive_slash_dir", "[skill]\ndir = \"C:/skills\"\n", DIAG_X_CFG_INVALID_PATH},
			{"dotdot_escape", "[skill]\ndir = \"../escape\"\n", DIAG_X_CFG_INVALID_PATH},
			{"dotdot_nested", "[skill]\ndir = \"a/../b\"\n", DIAG_X_CFG_INVALID_PATH},
			{"dot_root", "[skill]\ndir = \".\"\n", DIAG_X_CFG_INVALID_PATH},
			{"dot_leading", "[skill]\ndir = \"./skills\"\n", DIAG_X_CFG_INVALID_PATH},
			{"dot_nested", "[skill]\ndir = \"a/./b\"\n", DIAG_X_CFG_INVALID_PATH},
			{"backslash_sep", "[skill]\ndir = \"bad\\\\slash\"\n", DIAG_X_CFG_INVALID_PATH},
			{"nul_byte_dir", "[skill]\ndir = \"skills/\\u0000bad\"\n", DIAG_X_CFG_INVALID_PATH},
			{"git_dir", "[skill]\ndir = \".git/skills\"\n", DIAG_X_CFG_INVALID_PATH},
			{"dir_not_string", "[skill]\ndir = 42\n", DIAG_X_CFG_TYPE_MISMATCH},
			{"packs_not_array", "[skill]\npacks = \"mimir\"\n", DIAG_X_CFG_TYPE_MISMATCH},
			{"pack_not_string", "[skill]\npacks = [123]\n", DIAG_X_CFG_TYPE_MISMATCH},
			{"unknown_pack", "[skill]\npacks = [\"unknown\"]\n", DIAG_X_CFG_VALUE_OUT_OF_RANGE},
			{"duplicate_pack", "[skill]\npacks = [\"mimir\", \"mimir\"]\n", DIAG_X_CFG_VALUE_OUT_OF_RANGE},
			{"unknown_key", "[skill]\nextra = true\n", DIAG_X_CFG_UNKNOWN_KEY},
			{"override_skill", "[[overrides]]\nfiles = [\"src/**\"]\n[overrides.skill]\ndir = \"other\"\n", DIAG_X_CFG_INVALID_OVERRIDE},
		}
		for tc in bad_cases {
			src, _ := strings.concatenate({VALID_WORKSPACE_ONLY, "\n", tc.body}, alloc)
			defer delete(src, alloc)
			cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)src, alloc)
			defer config_destroy(&cfg)
			testing.expectf(
				t,
				st == .Invalid && !cfg.valid && len(cfg.diags.items) >= 1 && cfg.diags.items[0].code == tc.code,
				"skill case '%s': expected %v, got status=%v diags=%d",
				tc.name,
				tc.code,
				st,
				len(cfg.diags.items),
			)
			if tc.name == "unknown_pack" && len(cfg.diags.items) >= 1 {
				testing.expect_value(t, cfg.diags.items[0].expected, `"mimir" | "odin-modern"`)
			}
		}

		// Top-level non-table `skill = true` (must precede [workspace] to sit in root table).
		{
			src := "skill = true\n" + VALID_WORKSPACE_ONLY
			cfg, st := parse_and_validate_bytes("mimir.toml", transmute([]u8)src, alloc)
			defer config_destroy(&cfg)
			testing.expect_value(t, st, Load_Status.Invalid)
			testing.expect(t, !cfg.valid && len(cfg.diags.items) >= 1 && cfg.diags.items[0].code == DIAG_X_CFG_TYPE_MISMATCH)
		}
	}

	// 6. Schema lookup and write_schema(..., "skill").
	{
		skill_spec, skill_found := find_section_spec("skill")
		testing.expect(t, skill_found && skill_spec != nil && !skill_spec.required && !skill_spec.allow_in_override)

		sb_skill: strings.Builder
		strings.builder_init(&sb_skill, alloc)
		defer strings.builder_destroy(&sb_skill)
		ok_s, err_s := write_schema(strings.to_writer(&sb_skill), "skill")
		testing.expect(t, ok_s && err_s == .None)
		s_text := strings.to_string(sb_skill)
		testing.expect(t, strings.contains(s_text, "[skill] (optional) - Embedded agent skill sync settings"))
		testing.expect(t, strings.contains(s_text, `dir: string (optional, non-empty) - skills dir (def ".agents/skills")`))
		testing.expect(t, strings.contains(s_text, "packs: string[] (optional) - packs: mimir, odin-modern"))
		testing.expect(t, !strings.contains(s_text, "[workspace]"))

		sb_all: strings.Builder
		strings.builder_init(&sb_all, alloc)
		defer strings.builder_destroy(&sb_all)
		ok_all, err_all := write_schema(strings.to_writer(&sb_all))
		testing.expect(t, ok_all && err_all == .None)
		all_text := strings.to_string(sb_all)
		testing.expect(t, strings.contains(all_text, "[skill] (optional)"))
		testing.expect(t, !strings.contains(all_text, "skill: table (optional) - override fields from [skill]"))
		testing.expectf(t, len(all_text) < 7900, "full schema must stay < 7900 bytes, got %d", len(all_text))
	}

	// 7. Diff & sync --merge add missing [skill] cleanly and preserve custom [skill].
	{
		emb := default_mimir_config_template()

		// 7a. Missing [skill] detected as Missing_Optional and inserted by sync --merge.
		d_missing := compute_config_diff(VALID_WORKSPACE_ONLY, emb, {}, alloc)
		defer config_diff_destroy(&d_missing)
		saw_missing_skill := false
		for it in d_missing.items {
			if it.category == .Missing_Optional && it.section == "skill" && it.is_section {
				saw_missing_skill = true
				testing.expect(t, strings.contains(it.default_val, `dir = ".agents/skills"`))
				testing.expect(t, strings.contains(it.default_val, `packs = ["mimir", "odin-modern"]`))
			}
		}
		testing.expect(t, saw_missing_skill, "diff must report missing optional [skill]")

		m_add := merge_config_with_template("mimir.toml", VALID_WORKSPACE_ONLY, emb, {}, alloc)
		defer config_merge_result_destroy(&m_add)
		testing.expect_value(t, m_add.status, Config_Merge_Status.Ok)
		testing.expect(t, m_add.validated_cfg.valid)
		testing.expect(t, m_add.validated_cfg.has_skill)
		testing.expect_value(t, m_add.validated_cfg.skill.dir, DEFAULT_SKILL_DIR)
		testing.expect_value(t, len(m_add.validated_cfg.skill.packs), 2)

		// Second merge is strictly idempotent.
		m_add2 := merge_config_with_template("mimir.toml", m_add.merged, emb, {}, alloc)
		defer config_merge_result_destroy(&m_add2)
		testing.expect_value(t, m_add2.status, Config_Merge_Status.No_Changes)

		// 7b. Custom [skill] (dir + packs = []) preserved across sync --merge and classified as Customized.
		custom_proj := VALID_WORKSPACE_ONLY + "\n[skill]\ndir = \"specs/skills\"\npacks = []\n"
		d_custom := compute_config_diff(custom_proj, emb, {}, alloc)
		defer config_diff_destroy(&d_custom)
		testing.expect_value(t, d_custom.unknown_count, 0)
		testing.expect(t, !d_custom.has_schema_errors)
		saw_custom_dir := false
		saw_custom_packs := false
		for it in d_custom.items {
			if it.category == .Customized && it.section == "skill" && it.key == "dir" {
				saw_custom_dir = true
				testing.expect_value(t, it.current_val, `"specs/skills"`)
			}
			if it.category == .Customized && it.section == "skill" && it.key == "packs" {
				saw_custom_packs = true
				testing.expect_value(t, it.current_val, "[]")
			}
		}
		testing.expect(t, saw_custom_dir && saw_custom_packs, "diff must report customized skill.dir and skill.packs")

		m_keep := merge_config_with_template("mimir.toml", custom_proj, emb, {}, alloc)
		defer config_merge_result_destroy(&m_keep)
		testing.expect_value(t, m_keep.status, Config_Merge_Status.Ok)
		testing.expect(t, m_keep.validated_cfg.valid)
		testing.expect(t, m_keep.validated_cfg.has_skill)
		testing.expect_value(t, m_keep.validated_cfg.skill.dir, "specs/skills")
		testing.expect_value(t, len(m_keep.validated_cfg.skill.packs), 0)

		// 7c. Partial [skill] (only dir set) merges missing packs key cleanly without overwriting dir.
		partial_proj := VALID_WORKSPACE_ONLY + "\n[skill]\ndir = \"custom/skills\"\n"
		m_partial := merge_config_with_template("mimir.toml", partial_proj, emb, {}, alloc)
		defer config_merge_result_destroy(&m_partial)
		testing.expect_value(t, m_partial.status, Config_Merge_Status.Ok)
		testing.expect(t, m_partial.validated_cfg.valid)
		testing.expect_value(t, m_partial.validated_cfg.skill.dir, "custom/skills")
		testing.expect_value(t, len(m_partial.validated_cfg.skill.packs), 2)
		testing.expect_value(t, m_partial.validated_cfg.skill.packs[0], "mimir")
		testing.expect_value(t, m_partial.validated_cfg.skill.packs[1], "odin-modern")
	}
}
