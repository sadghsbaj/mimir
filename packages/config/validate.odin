#+vet explicit-allocators
package mimir_config

import "core:mem"
import "core:strconv"
import "mimir:arena"
import "mimir:diag"
import "mimir:regex"
import "mimir:source"
import sp "mimir:span"
import toml "../toml"

@(private = "file")
MAX_GLOB_BRACE_DEPTH :: 4

@(private = "file")
MAX_SUGGESTION_DIST :: 2

@(private = "file")
MAX_SUGGESTION_KEY_LEN :: 64

@(private = "file")
@(rodata)
TOP_LEVEL_KEYS := [9]string{"workspace", "check", "fmt", "lint", "map", "test", "skill", "overrides", "boundaries"}

@(private = "file")
@(rodata)
WORKSPACE_KEYS := [5]string{"include", "ignore", "cache_dir", "respect_gitignore", "threads"}

@(private = "file")
@(rodata)
CHECK_KEYS := [7]string{
	"tsconfig",
	"lib_dir",
	"svelte",
	"astro",
	"jsx",
	"skip_lib_check",
	"warnings_as_errors",
}

@(private = "file")
@(rodata)
CHECK_OVERRIDE_KEYS := [5]string{
	"svelte",
	"astro",
	"jsx",
	"skip_lib_check",
	"warnings_as_errors",
}

@(private = "file")
@(rodata)
FMT_KEYS := [9]string{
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

@(private = "file")
@(rodata)
LINT_KEYS := [9]string{
	"type_aware",
	"typos",
	"unused",
	"entry_points",
	"ignore_words",
	"plugins",
	"warnings_as_errors",
	"rules",
	"complexity",
}

@(private = "file")
@(rodata)
LINT_OVERRIDE_KEYS := [5]string{
	"type_aware",
	"typos",
	"warnings_as_errors",
	"rules",
	"complexity",
}

@(private = "file")
@(rodata)
LINT_COMPLEXITY_KEYS := [4]string{
	"cognitive_warn",
	"cognitive_error",
	"nesting_warn",
	"nesting_error",
}

@(private = "file")
@(rodata)
MAP_KEYS := [4]string{
	"include_locals",
	"max_file_size",
	"test_patterns",
	"entry_points",
}

@(private = "file")
@(rodata)
TEST_KEYS := [9]string{
	"runner",
	"runner_cmd",
	"test_patterns",
	"timeout_ms",
	"coverage_provider",
	"setup_files",
	"mutate",
	"fuzz",
	"e2e",
}

@(private = "file")
@(rodata)
TEST_MUTATE_KEYS := [10]string{
	"include",
	"exclude",
	"mutators",
	"budget",
	"timeout_ms",
	"timeout_factor",
	"workers",
	"type_check",
	"cache",
	"dry_run_timeout_ms",
}

@(private = "file")
@(rodata)
TEST_FUZZ_KEYS := [7]string{
	"patterns",
	"default_time_ms",
	"default_runs",
	"timeout_ms",
	"allow_throws",
	"loader",
	"stub_assets",
}

@(private = "file")
@(rodata)
TEST_E2E_KEYS := [28]string{
	"dir",
	"pattern",
	"url",
	"start_command",
	"cwd",
	"ready_path",
	"ready_contains",
	"ready_url_pattern",
	"ready_timeout_ms",
	"reuse_existing_server",
	"browser",
	"chrome_args",
	"headless",
	"no_sandbox",
	"viewport",
	"testid_attr",
	"action_timeout_ms",
	"expect_timeout_ms",
	"navigation_timeout_ms",
	"launch_timeout_ms",
	"fail_on_console_error",
	"fail_on_network_error",
	"ignore_console_errors",
	"ignore_network_urls",
	"screenshot_on_failure",
	"max_runs",
	"idle_timeout_s",
	"chaos",
}

@(private = "file")
@(rodata)
TEST_E2E_CHAOS_KEYS := [7]string{
	"profiles",
	"steps",
	"hold_ms",
	"duplicate_post",
	"duplicate_post_window_ms",
	"ignore_selectors",
	"ignore_duplicate_post_urls",
}

@(private = "file")
@(rodata)
SKILL_KEYS := [2]string{
	"dir",
	"packs",
}

@(private = "file")
@(rodata)
OVERRIDE_ENTRY_KEYS := [4]string{"files", "check", "fmt", "lint"}

@(private = "file")
@(rodata)
BOUNDARY_ENTRY_KEYS := [5]string{"name", "from", "deny", "allow", "ignore_type_only"}

// Compile-time guarantee that enum ordinals match FMT_*_VALUES and LINT_*_VALUES array indices.
#assert(int(Fmt_Indent_Style.Space) == 0 && int(Fmt_Indent_Style.Tab) == 1)
#assert(int(Fmt_Quote_Style.Double) == 0 && int(Fmt_Quote_Style.Single) == 1)
#assert(int(Fmt_Semicolon_Style.Always) == 0 && int(Fmt_Semicolon_Style.As_Needed) == 1)
#assert(int(Fmt_Trailing_Comma_Style.All) == 0 && int(Fmt_Trailing_Comma_Style.None) == 1)
#assert(int(Fmt_Html_Whitespace.Css) == 0 && int(Fmt_Html_Whitespace.Strict) == 1 && int(Fmt_Html_Whitespace.Ignore) == 2)
#assert(int(Lint_Rule_Severity.Off) == 0 && int(Lint_Rule_Severity.Warn) == 1 && int(Lint_Rule_Severity.Error) == 2)
#assert(int(Test_Runner.Auto) == 0 && int(Test_Runner.Vitest) == 1 && int(Test_Runner.Node) == 2 && int(Test_Runner.Custom) == 3)
#assert(int(Test_Coverage_Provider.Auto) == 0 && int(Test_Coverage_Provider.V8) == 1 && int(Test_Coverage_Provider.Istanbul) == 2 && int(Test_Coverage_Provider.Mimir_V8) == 3)
#assert(int(Test_Fuzz_Loader.Auto) == 0 && int(Test_Fuzz_Loader.Native) == 1 && int(Test_Fuzz_Loader.Tsx) == 2 && int(Test_Fuzz_Loader.Esbuild) == 3)
#assert(int(Test_E2E_No_Sandbox.Auto) == 0 && int(Test_E2E_No_Sandbox.Always) == 1 && int(Test_E2E_No_Sandbox.Never) == 2)

// Parse and strictly validate raw mimir.toml bytes.
// Owns a copy of path and raw inside cfg.arena; caller must destroy cfg via config_destroy.
@(require_results)
parse_and_validate_bytes :: proc(
	path: string,
	raw: []u8,
	allocator: mem.Allocator = context.allocator,
) -> (
	Config,
	Load_Status,
) {
	cfg: Config
	cfg.allocator = allocator
	cfg.workspace.cache_dir = DEFAULT_WORKSPACE_CACHE_DIR
	cfg.map_cfg = default_map_config()
	cfg.test = default_test_config()
	cfg.skill = default_skill_config()
	cfg.lint.complexity = default_lint_complexity_config()

	if bag_err := diag.bag_init(&cfg.diags, {}, allocator); bag_err != .None {
		return cfg, .IO_Error
	}

	if len(raw) > MAX_CONFIG_FILE_BYTES {
		_emit_error(
			&cfg,
			DIAG_X_CFG_TOO_LARGE,
			sp.SPAN_EMPTY,
			"config.too_large",
			"<= 1048576 bytes",
			"file too large",
			"mimir.toml exceeds 1 MiB size limit",
			{.Fatal},
		)
		return cfg, .Too_Large
	}

	arena_opts := arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 256 * mem.Kilobyte,
		commit_size  = 64 * mem.Kilobyte,
	}
	if a_err := arena.init(&cfg.arena, arena_opts); a_err != nil {
		_emit_error(
			&cfg,
			diag.DIAG_X_ENGINE_OOM,
			sp.SPAN_EMPTY,
			"config.oom",
			"",
			"",
			"failed to allocate config arena",
			{.Fatal},
		)
		return cfg, .IO_Error
	}

	cloned_path, path_err := arena.alloc_string(&cfg.arena, path)
	if path_err != nil {
		_emit_oom(&cfg)
		return cfg, .IO_Error
	}
	cloned_text, text_err := arena.alloc_string(&cfg.arena, string(raw))
	if text_err != nil {
		_emit_oom(&cfg)
		return cfg, .IO_Error
	}

	cfg.config_path = cloned_path
	sf, sf_err := source.from_string(CONFIG_SOURCE_ID, cloned_path, cloned_text, {})
	if sf_err != nil {
		_emit_error(
			&cfg,
			DIAG_X_CFG_TOO_LARGE,
			sp.SPAN_EMPTY,
			"config.too_large",
			"<= 1048576 bytes",
			"file too large",
			"source text exceeds span limits",
			{.Fatal},
		)
		return cfg, .Too_Large
	}
	cfg.sf = sf

	parse_res := toml.parse(&cfg.arena, &cfg.sf, &cfg.diags)
	if parse_res.oom_hit {
		cfg.valid = false
		return cfg, .IO_Error
	}
	if parse_res.has_errors || parse_res.doc == nil || parse_res.doc.root == nil {
		cfg.valid = false
		return cfg, .Invalid
	}

	_validate_root(&cfg, parse_res.doc.root)
	_validate_override_complexity_ranges(&cfg)

	cfg.valid = cfg.diags.error_count == 0
	if cfg.valid {
		return cfg, .Ok
	}
	return cfg, .Invalid
}

// --- Root & Section Validators ---

@(private = "file")
_validate_root :: proc(cfg: ^Config, root: ^toml.Table) {
	saw_workspace := false

	for &entry in root.entries {
		switch entry.key {
		case "workspace":
			saw_workspace = true
			if entry.value.kind != .Table || entry.value.table == nil {
				_emit_error(
					cfg,
					DIAG_X_CFG_TYPE_MISMATCH,
					entry.value.span,
					"config.type_mismatch",
					"table [workspace]",
					_toml_kind_name(entry.value.kind),
					"[workspace] must be a TOML table",
				)
				continue
			}
			cfg.has_workspace = true
			_validate_workspace(cfg, entry.value.table)

		case "check":
			if entry.value.kind != .Table || entry.value.table == nil {
				_emit_error(
					cfg,
					DIAG_X_CFG_TYPE_MISMATCH,
					entry.value.span,
					"config.type_mismatch",
					"table [check]",
					_toml_kind_name(entry.value.kind),
					"[check] must be a TOML table",
				)
				continue
			}
			cfg.has_check = true
			_validate_check(cfg, entry.value.table)

		case "fmt":
			if entry.value.kind != .Table || entry.value.table == nil {
				_emit_error(
					cfg,
					DIAG_X_CFG_TYPE_MISMATCH,
					entry.value.span,
					"config.type_mismatch",
					"table [fmt]",
					_toml_kind_name(entry.value.kind),
					"[fmt] must be a TOML table",
				)
				continue
			}
			cfg.has_fmt = true
			_validate_fmt(cfg, entry.value.table)

		case "lint":
			if entry.value.kind != .Table || entry.value.table == nil {
				_emit_error(
					cfg,
					DIAG_X_CFG_TYPE_MISMATCH,
					entry.value.span,
					"config.type_mismatch",
					"table [lint]",
					_toml_kind_name(entry.value.kind),
					"[lint] must be a TOML table",
				)
				continue
			}
			cfg.has_lint = true
			_validate_lint(cfg, entry.value.table)

		case "map":
			if entry.value.kind != .Table || entry.value.table == nil {
				_emit_error(
					cfg,
					DIAG_X_CFG_TYPE_MISMATCH,
					entry.value.span,
					"config.type_mismatch",
					"table [map]",
					_toml_kind_name(entry.value.kind),
					"[map] must be a TOML table",
				)
				continue
			}
			cfg.has_map = true
			_validate_map(cfg, entry.value.table)

		case "test":
			if entry.value.kind != .Table || entry.value.table == nil {
				_emit_error(
					cfg,
					DIAG_X_CFG_TYPE_MISMATCH,
					entry.value.span,
					"config.type_mismatch",
					"table [test]",
					_toml_kind_name(entry.value.kind),
					"[test] must be a TOML table",
				)
				continue
			}
			cfg.has_test = true
			_validate_test(cfg, entry.value.table)

		case "skill":
			if entry.value.kind != .Table || entry.value.table == nil {
				_emit_error(
					cfg,
					DIAG_X_CFG_TYPE_MISMATCH,
					entry.value.span,
					"config.type_mismatch",
					"table [skill]",
					_toml_kind_name(entry.value.kind),
					"[skill] must be a TOML table",
				)
				continue
			}
			cfg.has_skill = true
			_validate_skill(cfg, entry.value.table)

		case "overrides":
			if entry.value.kind != .Array {
				_emit_error(
					cfg,
					DIAG_X_CFG_TYPE_MISMATCH,
					entry.value.span,
					"config.type_mismatch",
					"array of tables [[overrides]]",
					_toml_kind_name(entry.value.kind),
					"overrides must be an array of tables ([[overrides]])",
				)
				continue
			}
			_validate_overrides(cfg, &entry)

		case "boundaries":
			if entry.value.kind != .Array {
				_emit_error(
					cfg,
					DIAG_X_CFG_TYPE_MISMATCH,
					entry.value.span,
					"config.type_mismatch",
					"array of tables [[boundaries]]",
					_toml_kind_name(entry.value.kind),
					"boundaries must be an array of tables ([[boundaries]])",
				)
				continue
			}
			_validate_boundaries(cfg, &entry)

		case:
			_emit_unknown_key(
				cfg,
				DIAG_X_CFG_UNKNOWN_SECTION,
				entry.key_span,
				"config.unknown_section",
				"workspace | check | fmt | lint | map | test | skill | overrides | boundaries",
				entry.key,
				TOP_LEVEL_KEYS[:],
			)
		}
	}

	if !saw_workspace {
		_emit_error(
			cfg,
			DIAG_X_CFG_MISSING_SECTION,
			sp.SPAN_EMPTY,
			"config.missing_section",
			"[workspace]",
			"missing",
			"add required [workspace] section to mimir.toml",
		)
	}
}

@(private = "file")
_validate_workspace :: proc(cfg: ^Config, tbl: ^toml.Table) {
	seen_include := false
	seen_ignore := false
	seen_respect_gitignore := false
	seen_threads := false

	for &entry in tbl.entries {
		switch entry.key {
		case "include":
			seen_include = true
			if globs, ok := _validate_glob_array(cfg, &entry.value, non_empty = false); ok {
				cfg.workspace.include = globs
			}

		case "ignore":
			seen_ignore = true
			if globs, ok := _validate_glob_array(cfg, &entry.value, non_empty = false); ok {
				cfg.workspace.ignore = globs
			}

		case "cache_dir":
			if dir, ok := _expect_cache_dir(cfg, &entry.value); ok {
				cfg.workspace.cache_dir = dir
			}

		case "respect_gitignore":
			seen_respect_gitignore = true
			if entry.value.kind != .Bool {
				_emit_error(
					cfg,
					DIAG_X_CFG_TYPE_MISMATCH,
					entry.value.span,
					"config.type_mismatch",
					"bool",
					_toml_kind_name(entry.value.kind),
					"workspace.respect_gitignore must be a boolean",
				)
			} else {
				cfg.workspace.respect_gitignore = entry.value.bool_val
			}

		case "threads":
			seen_threads = true
			if entry.value.kind != .Integer {
				_emit_error(
					cfg,
					DIAG_X_CFG_TYPE_MISMATCH,
					entry.value.span,
					"config.type_mismatch",
					"int[0..256]",
					_toml_kind_name(entry.value.kind),
					"workspace.threads must be an integer in 0..=256",
				)
			} else {
				v := entry.value.int_val
				if v < 0 || v > MAX_THREADS {
					found_s := _format_i64_arena(cfg, v)
					_emit_error(
						cfg,
						DIAG_X_CFG_VALUE_OUT_OF_RANGE,
						entry.value.span,
						"config.value_out_of_range",
						"0..=256",
						found_s,
						"workspace.threads must be between 0 (auto) and 256",
					)
				} else {
					cfg.workspace.threads = int(v)
				}
			}

		case:
			_emit_unknown_key(
				cfg,
				DIAG_X_CFG_UNKNOWN_KEY,
				entry.key_span,
				"config.unknown_key",
				"include | ignore | cache_dir | respect_gitignore | threads",
				entry.key,
				WORKSPACE_KEYS[:],
			)
		}
	}

	section_span := _table_anchor_span(tbl)
	if !seen_include {
		_emit_missing_key(cfg, section_span, "include", "workspace")
	}
	if !seen_ignore {
		_emit_missing_key(cfg, section_span, "ignore", "workspace")
	}
	if !seen_respect_gitignore {
		_emit_missing_key(cfg, section_span, "respect_gitignore", "workspace")
	}
	if !seen_threads {
		_emit_missing_key(cfg, section_span, "threads", "workspace")
	}
}

@(private = "file")
_validate_check :: proc(cfg: ^Config, tbl: ^toml.Table) {
	seen_tsconfig := false
	seen_svelte := false
	seen_astro := false
	seen_jsx := false
	seen_skip_lib_check := false
	seen_warnings_as_errors := false

	for &entry in tbl.entries {
		switch entry.key {
		case "tsconfig":
			seen_tsconfig = true
			if entry.value.kind != .String {
				_emit_error(
					cfg,
					DIAG_X_CFG_TYPE_MISMATCH,
					entry.value.span,
					"config.type_mismatch",
					"string",
					_toml_kind_name(entry.value.kind),
					"check.tsconfig must be a string",
				)
			} else {
				cfg.check.tsconfig = entry.value.str_val
			}

		case "lib_dir":
			if entry.value.kind != .String {
				_emit_error(
					cfg,
					DIAG_X_CFG_TYPE_MISMATCH,
					entry.value.span,
					"config.type_mismatch",
					"string",
					_toml_kind_name(entry.value.kind),
					"check.lib_dir must be a string",
				)
			} else {
				cfg.check.lib_dir = entry.value.str_val
			}

		case "svelte":
			seen_svelte = true
			if v, ok := _expect_bool(cfg, &entry.value, "check.svelte"); ok {
				cfg.check.svelte = v
			}

		case "astro":
			seen_astro = true
			if v, ok := _expect_bool(cfg, &entry.value, "check.astro"); ok {
				cfg.check.astro = v
			}

		case "jsx":
			seen_jsx = true
			if v, ok := _expect_bool(cfg, &entry.value, "check.jsx"); ok {
				cfg.check.jsx = v
			}

		case "skip_lib_check":
			seen_skip_lib_check = true
			if v, ok := _expect_bool(cfg, &entry.value, "check.skip_lib_check"); ok {
				cfg.check.skip_lib_check = v
			}

		case "warnings_as_errors":
			seen_warnings_as_errors = true
			if v, ok := _expect_bool(cfg, &entry.value, "check.warnings_as_errors"); ok {
				cfg.check.warnings_as_errors = v
			}

		case:
			_emit_unknown_key(
				cfg,
				DIAG_X_CFG_UNKNOWN_KEY,
				entry.key_span,
				"config.unknown_key",
				"tsconfig | lib_dir | svelte | astro | jsx | skip_lib_check | warnings_as_errors",
				entry.key,
				CHECK_KEYS[:],
			)
		}
	}

	section_span := _table_anchor_span(tbl)
	if !seen_tsconfig {
		_emit_missing_key(cfg, section_span, "tsconfig", "check")
	}
	if !seen_svelte {
		_emit_missing_key(cfg, section_span, "svelte", "check")
	}
	if !seen_astro {
		_emit_missing_key(cfg, section_span, "astro", "check")
	}
	if !seen_jsx {
		_emit_missing_key(cfg, section_span, "jsx", "check")
	}
	if !seen_skip_lib_check {
		_emit_missing_key(cfg, section_span, "skip_lib_check", "check")
	}
	if !seen_warnings_as_errors {
		_emit_missing_key(cfg, section_span, "warnings_as_errors", "check")
	}
}

@(private = "file")
_validate_fmt :: proc(cfg: ^Config, tbl: ^toml.Table) {
	seen_line_width := false
	seen_indent_style := false
	seen_indent_width := false
	seen_quotes := false
	seen_semicolons := false
	seen_trailing_commas := false
	seen_html_whitespace := false
	seen_import_order := false
	seen_css_order := false

	for &entry in tbl.entries {
		switch entry.key {
		case "line_width":
			seen_line_width = true
			if v, ok := _expect_int_range(
				cfg,
				&entry.value,
				FMT_LINE_WIDTH_MIN,
				FMT_LINE_WIDTH_MAX,
				"fmt.line_width",
				"int[40..200]",
				"40..=200",
				"fmt.line_width must be between 40 and 200",
			); ok {
				cfg.fmt.line_width = v
			}

		case "indent_style":
			seen_indent_style = true
			if idx, ok := _expect_enum(
				cfg,
				&entry.value,
				"fmt.indent_style",
				`"space"|"tab"`,
				FMT_INDENT_STYLE_VALUES[:],
			); ok {
				cfg.fmt.indent_style = Fmt_Indent_Style(idx)
			}

		case "indent_width":
			seen_indent_width = true
			if v, ok := _expect_int_range(
				cfg,
				&entry.value,
				FMT_INDENT_WIDTH_MIN,
				FMT_INDENT_WIDTH_MAX,
				"fmt.indent_width",
				"int[1..8]",
				"1..=8",
				"fmt.indent_width must be between 1 and 8",
			); ok {
				cfg.fmt.indent_width = v
			}

		case "quotes":
			seen_quotes = true
			if idx, ok := _expect_enum(
				cfg,
				&entry.value,
				"fmt.quotes",
				`"double"|"single"`,
				FMT_QUOTES_VALUES[:],
			); ok {
				cfg.fmt.quotes = Fmt_Quote_Style(idx)
			}

		case "semicolons":
			seen_semicolons = true
			if idx, ok := _expect_enum(
				cfg,
				&entry.value,
				"fmt.semicolons",
				`"always"|"as_needed"`,
				FMT_SEMICOLONS_VALUES[:],
			); ok {
				cfg.fmt.semicolons = Fmt_Semicolon_Style(idx)
			}

		case "trailing_commas":
			seen_trailing_commas = true
			if idx, ok := _expect_enum(
				cfg,
				&entry.value,
				"fmt.trailing_commas",
				`"all"|"none"`,
				FMT_TRAILING_COMMAS_VALUES[:],
			); ok {
				cfg.fmt.trailing_commas = Fmt_Trailing_Comma_Style(idx)
			}

		case "html_whitespace":
			seen_html_whitespace = true
			if idx, ok := _expect_enum(
				cfg,
				&entry.value,
				"fmt.html_whitespace",
				`"css"|"strict"|"ignore"`,
				FMT_HTML_WHITESPACE_VALUES[:],
			); ok {
				cfg.fmt.html_whitespace = Fmt_Html_Whitespace(idx)
			}

		case "import_order":
			seen_import_order = true
			if p, ok := _expect_optional_toml_path(cfg, &entry.value, "fmt.import_order"); ok {
				cfg.fmt.import_order = p
			}

		case "css_order":
			seen_css_order = true
			if p, ok := _expect_optional_toml_path(cfg, &entry.value, "fmt.css_order"); ok {
				cfg.fmt.css_order = p
			}

		case:
			_emit_unknown_key(
				cfg,
				DIAG_X_CFG_UNKNOWN_KEY,
				entry.key_span,
				"config.unknown_key",
				"line_width | indent_style | indent_width | quotes | semicolons | trailing_commas | html_whitespace | import_order | css_order",
				entry.key,
				FMT_KEYS[:],
			)
		}
	}

	section_span := _table_anchor_span(tbl)
	if !seen_line_width {
		_emit_missing_key(cfg, section_span, "line_width", "fmt")
	}
	if !seen_indent_style {
		_emit_missing_key(cfg, section_span, "indent_style", "fmt")
	}
	if !seen_indent_width {
		_emit_missing_key(cfg, section_span, "indent_width", "fmt")
	}
	if !seen_quotes {
		_emit_missing_key(cfg, section_span, "quotes", "fmt")
	}
	if !seen_semicolons {
		_emit_missing_key(cfg, section_span, "semicolons", "fmt")
	}
	if !seen_trailing_commas {
		_emit_missing_key(cfg, section_span, "trailing_commas", "fmt")
	}
	if !seen_html_whitespace {
		_emit_missing_key(cfg, section_span, "html_whitespace", "fmt")
	}
	if !seen_import_order {
		_emit_missing_key(cfg, section_span, "import_order", "fmt")
	}
	if !seen_css_order {
		_emit_missing_key(cfg, section_span, "css_order", "fmt")
	}
}

@(private = "file")
_validate_lint :: proc(cfg: ^Config, tbl: ^toml.Table) {
	seen_type_aware := false
	seen_typos := false
	seen_unused := false
	seen_entry_points := false
	seen_ignore_words := false
	seen_plugins := false
	seen_warnings_as_errors := false

	for &entry in tbl.entries {
		switch entry.key {
		case "type_aware":
			seen_type_aware = true
			if v, ok := _expect_bool(cfg, &entry.value, "lint.type_aware"); ok {
				cfg.lint.type_aware = v
			}

		case "typos":
			seen_typos = true
			if v, ok := _expect_bool(cfg, &entry.value, "lint.typos"); ok {
				cfg.lint.typos = v
			}

		case "unused":
			seen_unused = true
			if v, ok := _expect_bool(cfg, &entry.value, "lint.unused"); ok {
				cfg.lint.unused = v
			}

		case "entry_points":
			seen_entry_points = true
			if globs, ok := _validate_glob_array(cfg, &entry.value, non_empty = false); ok {
				cfg.lint.entry_points = globs
			}

		case "ignore_words":
			seen_ignore_words = true
			if words, ok := _validate_non_empty_string_array(cfg, &entry.value, "lint.ignore_words"); ok {
				cfg.lint.ignore_words = words
			}

		case "plugins":
			seen_plugins = true
			if plugins, ok := _validate_plugin_path_array(cfg, &entry.value, "lint.plugins"); ok {
				cfg.lint.plugins = plugins
			}

		case "warnings_as_errors":
			seen_warnings_as_errors = true
			if v, ok := _expect_bool(cfg, &entry.value, "lint.warnings_as_errors"); ok {
				cfg.lint.warnings_as_errors = v
			}

		case "rules":
			if entry.value.kind != .Table || entry.value.table == nil {
				_emit_error(
					cfg,
					DIAG_X_CFG_TYPE_MISMATCH,
					entry.value.span,
					"config.type_mismatch",
					"table [lint.rules]",
					_toml_kind_name(entry.value.kind),
					"[lint.rules] must be a TOML table",
				)
				continue
			}
			if rules, ok := _validate_lint_rules(cfg, entry.value.table, "lint.rules"); ok {
				cfg.lint.rules = rules
			}

		case "complexity":
			if entry.value.kind != .Table || entry.value.table == nil {
				_emit_error(
					cfg,
					DIAG_X_CFG_TYPE_MISMATCH,
					entry.value.span,
					"config.type_mismatch",
					"table [lint.complexity]",
					_toml_kind_name(entry.value.kind),
					"[lint.complexity] must be a TOML table",
				)
				continue
			}
			cfg.lint.has_complexity = true
			_validate_lint_complexity(cfg, entry.value.table)

		case:
			_emit_unknown_key(
				cfg,
				DIAG_X_CFG_UNKNOWN_KEY,
				entry.key_span,
				"config.unknown_key",
				"type_aware | typos | unused | entry_points | ignore_words | plugins | warnings_as_errors | rules | complexity",
				entry.key,
				LINT_KEYS[:],
			)
		}
	}

	section_span := _table_anchor_span(tbl)
	if !seen_type_aware {
		_emit_missing_key(cfg, section_span, "type_aware", "lint")
	}
	if !seen_typos {
		_emit_missing_key(cfg, section_span, "typos", "lint")
	}
	if !seen_unused {
		_emit_missing_key(cfg, section_span, "unused", "lint")
	}
	if !seen_entry_points {
		_emit_missing_key(cfg, section_span, "entry_points", "lint")
	}
	if !seen_ignore_words {
		_emit_missing_key(cfg, section_span, "ignore_words", "lint")
	}
	if !seen_plugins {
		_emit_missing_key(cfg, section_span, "plugins", "lint")
	}
	if !seen_warnings_as_errors {
		_emit_missing_key(cfg, section_span, "warnings_as_errors", "lint")
	}
}

@(private = "file")
_validate_map :: proc(cfg: ^Config, tbl: ^toml.Table) {
	for &entry in tbl.entries {
		switch entry.key {
		case "cache_dir":
			_emit_error(
				cfg,
				DIAG_X_CFG_UNKNOWN_KEY,
				entry.key_span,
				"config.unknown_key",
				"include_locals | max_file_size | test_patterns | entry_points",
				entry.key,
				"cache_dir moved from [map] to [workspace]; move it under [workspace] or run 'mimir config sync --merge'",
			)

		case "include_locals":
			if v, ok := _expect_bool(cfg, &entry.value, "map.include_locals"); ok {
				cfg.map_cfg.include_locals = v
			}

		case "max_file_size":
			if v, ok := _expect_int_range(
				cfg,
				&entry.value,
				MIN_MAP_MAX_FILE_SIZE,
				MAX_MAP_MAX_FILE_SIZE,
				"map.max_file_size",
				"int[1024..67108864]",
				"1024..=67108864",
				"map.max_file_size must be between 1024 and 67108864 bytes",
			); ok {
				cfg.map_cfg.max_file_size = i64(v)
			}

		case "test_patterns":
			if globs, ok := _validate_glob_array(cfg, &entry.value, non_empty = false); ok {
				cfg.map_cfg.test_patterns = globs
			}

		case "entry_points":
			if globs, ok := _validate_glob_array(cfg, &entry.value, non_empty = false); ok {
				cfg.map_cfg.entry_points = globs
			}

		case:
			_emit_unknown_key(
				cfg,
				DIAG_X_CFG_UNKNOWN_KEY,
				entry.key_span,
				"config.unknown_key",
				"include_locals | max_file_size | test_patterns | entry_points",
				entry.key,
				MAP_KEYS[:],
			)
		}
	}
}

@(private = "file")
_validate_test :: proc(cfg: ^Config, tbl: ^toml.Table) {
	seen_runner_cmd := false
	runner_cmd_ok := true
	runner_cmd_span := _table_anchor_span(tbl)

	for &entry in tbl.entries {
		switch entry.key {
		case "runner":
			if idx, ok := _expect_enum(
				cfg,
				&entry.value,
				"test.runner",
				`"auto"|"vitest"|"node"|"custom"`,
				TEST_RUNNER_VALUES[:],
			); ok {
				cfg.test.runner = Test_Runner(idx)
			}

		case "runner_cmd":
			seen_runner_cmd = true
			runner_cmd_span = entry.value.span
			if cmd, ok := _validate_non_empty_string_array(cfg, &entry.value, "test.runner_cmd"); ok {
				cfg.test.runner_cmd = cmd
			} else {
				runner_cmd_ok = false
			}

		case "test_patterns":
			if globs, ok := _validate_glob_array(cfg, &entry.value, non_empty = false); ok {
				cfg.test.test_patterns = globs
			}

		case "timeout_ms":
			if v, ok := _expect_int_range(
				cfg,
				&entry.value,
				MIN_TEST_TIMEOUT_MS,
				MAX_TEST_TIMEOUT_MS,
				"test.timeout_ms",
				"int[1000..3600000]",
				"1000..=3600000",
				"test.timeout_ms must be between 1000 and 3600000 ms",
			); ok {
				cfg.test.timeout_ms = v
			}

		case "coverage_provider":
			if idx, ok := _expect_enum(
				cfg,
				&entry.value,
				"test.coverage_provider",
				`"auto"|"v8"|"istanbul"|"mimir-v8"`,
				TEST_COVERAGE_PROVIDER_VALUES[:],
			); ok {
				cfg.test.coverage_provider = Test_Coverage_Provider(idx)
			}

		case "setup_files":
			if files, ok := _validate_relative_file_path_array(cfg, &entry.value, "test.setup_files"); ok {
				cfg.test.setup_files = files
			}

		case "mutate":
			if entry.value.kind != .Table || entry.value.table == nil {
				_emit_error(
					cfg,
					DIAG_X_CFG_TYPE_MISMATCH,
					entry.value.span,
					"config.type_mismatch",
					"table [test.mutate]",
					_toml_kind_name(entry.value.kind),
					"[test.mutate] must be a TOML table",
				)
				continue
			}
			cfg.test.has_mutate = true
			_validate_test_mutate(cfg, entry.value.table)

		case "fuzz":
			if entry.value.kind != .Table || entry.value.table == nil {
				_emit_error(
					cfg,
					DIAG_X_CFG_TYPE_MISMATCH,
					entry.value.span,
					"config.type_mismatch",
					"table [test.fuzz]",
					_toml_kind_name(entry.value.kind),
					"[test.fuzz] must be a TOML table",
				)
				continue
			}
			cfg.test.has_fuzz = true
			_validate_test_fuzz(cfg, entry.value.table)

		case "e2e":
			if entry.value.kind != .Table || entry.value.table == nil {
				_emit_error(
					cfg,
					DIAG_X_CFG_TYPE_MISMATCH,
					entry.value.span,
					"config.type_mismatch",
					"table [test.e2e]",
					_toml_kind_name(entry.value.kind),
					"[test.e2e] must be a TOML table",
				)
				continue
			}
			cfg.test.has_e2e = true
			_validate_test_e2e(cfg, entry.value.table)

		case:
			_emit_unknown_key(
				cfg,
				DIAG_X_CFG_UNKNOWN_KEY,
				entry.key_span,
				"config.unknown_key",
				"runner | runner_cmd | test_patterns | timeout_ms | coverage_provider | setup_files | mutate | fuzz | e2e",
				entry.key,
				TEST_KEYS[:],
			)
		}
	}

	if cfg.test.runner == .Custom && (!seen_runner_cmd || (runner_cmd_ok && len(cfg.test.runner_cmd) == 0)) {
		_emit_error(
			cfg,
			DIAG_X_CFG_MISSING_KEY,
			runner_cmd_span,
			"config.missing_key",
			"non-empty runner_cmd",
			"empty or missing in [test]" if seen_runner_cmd else "missing in [test]",
			`test.runner = "custom" requires a non-empty test.runner_cmd argv array`,
		)
	}
}

@(private = "file")
_validate_test_mutate :: proc(cfg: ^Config, tbl: ^toml.Table) {
	for &entry in tbl.entries {
		switch entry.key {
		case "include":
			if globs, ok := _validate_glob_array(cfg, &entry.value, non_empty = false); ok {
				cfg.test.mutate.include = globs
			}

		case "exclude":
			if globs, ok := _validate_glob_array(cfg, &entry.value, non_empty = false); ok {
				cfg.test.mutate.exclude = globs
			}

		case "mutators":
			if groups, ok := _validate_mutators_array(cfg, &entry.value); ok {
				cfg.test.mutate.mutators = groups
			}

		case "budget":
			if v, ok := _expect_int_range(
				cfg,
				&entry.value,
				MIN_TEST_MUTATE_BUDGET,
				MAX_TEST_MUTATE_BUDGET,
				"test.mutate.budget",
				"int[0..100000]",
				"0..=100000",
				"test.mutate.budget must be between 0 (unlimited) and 100000",
			); ok {
				cfg.test.mutate.budget = v
			}

		case "timeout_ms":
			if v, ok := _expect_int_range(
				cfg,
				&entry.value,
				MIN_TEST_MUTATE_TIMEOUT_MS,
				MAX_TEST_MUTATE_TIMEOUT_MS,
				"test.mutate.timeout_ms",
				"int[500..600000]",
				"500..=600000",
				"test.mutate.timeout_ms must be between 500 and 600000 ms",
			); ok {
				cfg.test.mutate.timeout_ms = v
			}

		case "timeout_factor":
			if v, ok := _expect_int_range(
				cfg,
				&entry.value,
				MIN_TEST_MUTATE_TIMEOUT_FACTOR,
				MAX_TEST_MUTATE_TIMEOUT_FACTOR,
				"test.mutate.timeout_factor",
				"int[1..20]",
				"1..=20",
				"test.mutate.timeout_factor must be between 1 and 20",
			); ok {
				cfg.test.mutate.timeout_factor = v
			}

		case "workers":
			if v, ok := _expect_int_range(
				cfg,
				&entry.value,
				MIN_TEST_MUTATE_WORKERS,
				MAX_TEST_MUTATE_WORKERS,
				"test.mutate.workers",
				"int[0..64]",
				"0..=64",
				"test.mutate.workers must be between 0 (auto) and 64",
			); ok {
				cfg.test.mutate.workers = v
			}

		case "type_check":
			if v, ok := _expect_bool(cfg, &entry.value, "test.mutate.type_check"); ok {
				cfg.test.mutate.type_check = v
			}

		case "cache":
			if v, ok := _expect_bool(cfg, &entry.value, "test.mutate.cache"); ok {
				cfg.test.mutate.cache = v
			}

		case "dry_run_timeout_ms":
			if v, ok := _expect_int_range(
				cfg,
				&entry.value,
				MIN_TEST_MUTATE_DRY_RUN_TIMEOUT_MS,
				MAX_TEST_MUTATE_DRY_RUN_TIMEOUT_MS,
				"test.mutate.dry_run_timeout_ms",
				"int[5000..600000]",
				"5000..=600000",
				"test.mutate.dry_run_timeout_ms must be between 5000 and 600000 ms",
			); ok {
				cfg.test.mutate.dry_run_timeout_ms = v
			}

		case:
			_emit_unknown_key(
				cfg,
				DIAG_X_CFG_UNKNOWN_KEY,
				entry.key_span,
				"config.unknown_key",
				"include | exclude | mutators | budget | timeout_ms | timeout_factor | workers | type_check | cache | dry_run_timeout_ms",
				entry.key,
				TEST_MUTATE_KEYS[:],
			)
		}
	}
}

@(private = "file")
_validate_test_fuzz :: proc(cfg: ^Config, tbl: ^toml.Table) {
	for &entry in tbl.entries {
		switch entry.key {
		case "patterns":
			if globs, ok := _validate_glob_array(cfg, &entry.value, non_empty = false); ok {
				cfg.test.fuzz.patterns = globs
			}

		case "default_time_ms":
			if v, ok := _expect_int_range(
				cfg,
				&entry.value,
				MIN_TEST_FUZZ_TIME_MS,
				MAX_TEST_FUZZ_TIME_MS,
				"test.fuzz.default_time_ms",
				"int[100..3600000]",
				"100..=3600000",
				"test.fuzz.default_time_ms must be between 100 and 3600000 ms",
			); ok {
				cfg.test.fuzz.default_time_ms = v
			}

		case "default_runs":
			if v, ok := _expect_int_range(
				cfg,
				&entry.value,
				MIN_TEST_FUZZ_RUNS,
				MAX_TEST_FUZZ_RUNS,
				"test.fuzz.default_runs",
				"int[0..10000000]",
				"0..=10000000",
				"test.fuzz.default_runs must be between 0 and 10000000",
			); ok {
				cfg.test.fuzz.default_runs = v
			}

		case "timeout_ms":
			if v, ok := _expect_int_range(
				cfg,
				&entry.value,
				MIN_TEST_FUZZ_TIMEOUT_MS,
				MAX_TEST_FUZZ_TIMEOUT_MS,
				"test.fuzz.timeout_ms",
				"int[50..60000]",
				"50..=60000",
				"test.fuzz.timeout_ms must be between 50 and 60000 ms",
			); ok {
				cfg.test.fuzz.timeout_ms = v
			}

		case "allow_throws":
			if s, ok := _expect_fuzz_allow_throws(cfg, &entry.value); ok {
				cfg.test.fuzz.allow_throws = s
			}

		case "loader":
			if idx, ok := _expect_enum(
				cfg,
				&entry.value,
				"test.fuzz.loader",
				`"auto"|"native"|"tsx"|"esbuild"`,
				TEST_FUZZ_LOADER_VALUES[:],
			); ok {
				cfg.test.fuzz.loader = Test_Fuzz_Loader(idx)
			}

		case "stub_assets":
			if v, ok := _expect_bool(cfg, &entry.value, "test.fuzz.stub_assets"); ok {
				cfg.test.fuzz.stub_assets = v
			}

		case:
			_emit_unknown_key(
				cfg,
				DIAG_X_CFG_UNKNOWN_KEY,
				entry.key_span,
				"config.unknown_key",
				"patterns | default_time_ms | default_runs | timeout_ms | allow_throws | loader | stub_assets",
				entry.key,
				TEST_FUZZ_KEYS[:],
			)
		}
	}
}

@(private = "file")
_validate_test_e2e :: proc(cfg: ^Config, tbl: ^toml.Table) {
	for &entry in tbl.entries {
		switch entry.key {
		case "dir":
			if dir, ok := _expect_e2e_dir(cfg, &entry.value); ok {
				cfg.test.e2e.dir = dir
			}

		case "pattern":
			if globs, ok := _validate_glob_array(cfg, &entry.value, non_empty = false); ok {
				cfg.test.e2e.pattern = globs
			}

		case "url":
			if u, ok := _expect_e2e_url(cfg, &entry.value); ok {
				cfg.test.e2e.url = u
			}

		case "start_command":
			if cmd, ok := _validate_non_empty_string_array(cfg, &entry.value, "test.e2e.start_command"); ok {
				cfg.test.e2e.start_command = cmd
			}

		case "cwd":
			if cwd, ok := _expect_e2e_cwd(cfg, &entry.value); ok {
				cfg.test.e2e.cwd = cwd
			}

		case "ready_path":
			if rp, ok := _expect_e2e_ready_path(cfg, &entry.value); ok {
				cfg.test.e2e.ready_path = rp
			}

		case "ready_contains":
			if rc, ok := _expect_e2e_ready_contains(cfg, &entry.value); ok {
				cfg.test.e2e.ready_contains = rc
			}

		case "ready_url_pattern":
			if rup, ok := _expect_e2e_ready_url_pattern(cfg, &entry.value); ok {
				cfg.test.e2e.ready_url_pattern = rup
			}

		case "ready_timeout_ms":
			if v, ok := _expect_int_range(
				cfg,
				&entry.value,
				MIN_TEST_E2E_READY_TIMEOUT_MS,
				MAX_TEST_E2E_READY_TIMEOUT_MS,
				"test.e2e.ready_timeout_ms",
				"int[500..300000]",
				"500..=300000",
				"test.e2e.ready_timeout_ms must be between 500 and 300000 ms",
			); ok {
				cfg.test.e2e.ready_timeout_ms = v
			}

		case "reuse_existing_server":
			if v, ok := _expect_bool(cfg, &entry.value, "test.e2e.reuse_existing_server"); ok {
				cfg.test.e2e.reuse_existing_server = v
			}

		case "browser":
			if b, ok := _expect_e2e_browser(cfg, &entry.value); ok {
				cfg.test.e2e.browser = b
			}

		case "chrome_args":
			if args, ok := _validate_e2e_chrome_args(cfg, &entry.value); ok {
				cfg.test.e2e.chrome_args = args
			}

		case "headless":
			if v, ok := _expect_bool(cfg, &entry.value, "test.e2e.headless"); ok {
				cfg.test.e2e.headless = v
			}

		case "no_sandbox":
			if idx, ok := _expect_enum(
				cfg,
				&entry.value,
				"test.e2e.no_sandbox",
				`"auto"|"always"|"never"`,
				TEST_E2E_NO_SANDBOX_VALUES[:],
			); ok {
				cfg.test.e2e.no_sandbox = Test_E2E_No_Sandbox(idx)
			}

		case "viewport":
			if vp, ok := _expect_e2e_viewport(cfg, &entry.value); ok {
				cfg.test.e2e.viewport = vp
			}

		case "testid_attr":
			if attr, ok := _expect_e2e_testid_attr(cfg, &entry.value); ok {
				cfg.test.e2e.testid_attr = attr
			}

		case "action_timeout_ms":
			if v, ok := _expect_int_range(
				cfg,
				&entry.value,
				MIN_TEST_E2E_ACTION_TIMEOUT_MS,
				MAX_TEST_E2E_ACTION_TIMEOUT_MS,
				"test.e2e.action_timeout_ms",
				"int[100..120000]",
				"100..=120000",
				"test.e2e.action_timeout_ms must be between 100 and 120000 ms",
			); ok {
				cfg.test.e2e.action_timeout_ms = v
			}

		case "expect_timeout_ms":
			if v, ok := _expect_int_range(
				cfg,
				&entry.value,
				MIN_TEST_E2E_EXPECT_TIMEOUT_MS,
				MAX_TEST_E2E_EXPECT_TIMEOUT_MS,
				"test.e2e.expect_timeout_ms",
				"int[100..120000]",
				"100..=120000",
				"test.e2e.expect_timeout_ms must be between 100 and 120000 ms",
			); ok {
				cfg.test.e2e.expect_timeout_ms = v
			}

		case "navigation_timeout_ms":
			if v, ok := _expect_int_range(
				cfg,
				&entry.value,
				MIN_TEST_E2E_NAVIGATION_TIMEOUT_MS,
				MAX_TEST_E2E_NAVIGATION_TIMEOUT_MS,
				"test.e2e.navigation_timeout_ms",
				"int[500..300000]",
				"500..=300000",
				"test.e2e.navigation_timeout_ms must be between 500 and 300000 ms",
			); ok {
				cfg.test.e2e.navigation_timeout_ms = v
			}

		case "launch_timeout_ms":
			if v, ok := _expect_int_range(
				cfg,
				&entry.value,
				MIN_TEST_E2E_LAUNCH_TIMEOUT_MS,
				MAX_TEST_E2E_LAUNCH_TIMEOUT_MS,
				"test.e2e.launch_timeout_ms",
				"int[1000..120000]",
				"1000..=120000",
				"test.e2e.launch_timeout_ms must be between 1000 and 120000 ms",
			); ok {
				cfg.test.e2e.launch_timeout_ms = v
			}

		case "fail_on_console_error":
			if v, ok := _expect_bool(cfg, &entry.value, "test.e2e.fail_on_console_error"); ok {
				cfg.test.e2e.fail_on_console_error = v
			}

		case "fail_on_network_error":
			if v, ok := _expect_bool(cfg, &entry.value, "test.e2e.fail_on_network_error"); ok {
				cfg.test.e2e.fail_on_network_error = v
			}

		case "ignore_console_errors":
			if pats, ok := _validate_non_empty_string_array(cfg, &entry.value, "test.e2e.ignore_console_errors"); ok {
				cfg.test.e2e.ignore_console_errors = pats
			}

		case "ignore_network_urls":
			if pats, ok := _validate_non_empty_string_array(cfg, &entry.value, "test.e2e.ignore_network_urls"); ok {
				cfg.test.e2e.ignore_network_urls = pats
			}

		case "screenshot_on_failure":
			if v, ok := _expect_bool(cfg, &entry.value, "test.e2e.screenshot_on_failure"); ok {
				cfg.test.e2e.screenshot_on_failure = v
			}

		case "max_runs":
			if v, ok := _expect_int_range(
				cfg,
				&entry.value,
				MIN_TEST_E2E_MAX_RUNS,
				MAX_TEST_E2E_MAX_RUNS,
				"test.e2e.max_runs",
				"int[1..500]",
				"1..=500",
				"test.e2e.max_runs must be between 1 and 500",
			); ok {
				cfg.test.e2e.max_runs = v
			}

		case "idle_timeout_s":
			if v, ok := _expect_int_range(
				cfg,
				&entry.value,
				MIN_TEST_E2E_IDLE_TIMEOUT_S,
				MAX_TEST_E2E_IDLE_TIMEOUT_S,
				"test.e2e.idle_timeout_s",
				"int[30..86400]",
				"30..=86400",
				"test.e2e.idle_timeout_s must be between 30 and 86400 seconds",
			); ok {
				cfg.test.e2e.idle_timeout_s = v
			}

		case "chaos":
			if entry.value.kind != .Table || entry.value.table == nil {
				_emit_error(
					cfg,
					DIAG_X_CFG_TYPE_MISMATCH,
					entry.value.span,
					"config.type_mismatch",
					"table [test.e2e.chaos]",
					_toml_kind_name(entry.value.kind),
					"[test.e2e.chaos] must be a TOML table",
				)
				continue
			}
			cfg.test.e2e.has_chaos = true
			_validate_test_e2e_chaos(cfg, entry.value.table)

		case:
			_emit_unknown_key(
				cfg,
				DIAG_X_CFG_UNKNOWN_KEY,
				entry.key_span,
				"config.unknown_key",
				"dir | pattern | url | start_command | cwd | ready_path | ready_contains | ready_url_pattern | ready_timeout_ms | reuse_existing_server | browser | chrome_args | headless | no_sandbox | viewport | testid_attr | action_timeout_ms | expect_timeout_ms | navigation_timeout_ms | launch_timeout_ms | fail_on_console_error | fail_on_network_error | ignore_console_errors | ignore_network_urls | screenshot_on_failure | max_runs | idle_timeout_s | chaos",
				entry.key,
				TEST_E2E_KEYS[:],
			)
		}
	}
}

@(private = "file")
_validate_test_e2e_chaos :: proc(cfg: ^Config, tbl: ^toml.Table) {
	for &entry in tbl.entries {
		switch entry.key {
		case "profiles":
			if profs, ok := _validate_e2e_chaos_profiles_array(cfg, &entry.value); ok {
				cfg.test.e2e.chaos.profiles = profs
			}

		case "steps":
			if v, ok := _expect_int_range(
				cfg,
				&entry.value,
				MIN_TEST_E2E_CHAOS_STEPS,
				MAX_TEST_E2E_CHAOS_STEPS,
				"test.e2e.chaos.steps",
				"int[1..500]",
				"1..=500",
				"test.e2e.chaos.steps must be between 1 and 500",
			); ok {
				cfg.test.e2e.chaos.steps = v
			}

		case "hold_ms":
			if v, ok := _expect_int_range(
				cfg,
				&entry.value,
				MIN_TEST_E2E_CHAOS_HOLD_MS,
				MAX_TEST_E2E_CHAOS_HOLD_MS,
				"test.e2e.chaos.hold_ms",
				"int[50..10000]",
				"50..=10000",
				"test.e2e.chaos.hold_ms must be between 50 and 10000 ms",
			); ok {
				cfg.test.e2e.chaos.hold_ms = v
			}

		case "duplicate_post":
			if idx, ok := _expect_enum(
				cfg,
				&entry.value,
				"test.e2e.chaos.duplicate_post",
				`"off"|"warn"|"error"`,
				TEST_E2E_CHAOS_DUP_POST_VALUES[:],
			); ok {
				cfg.test.e2e.chaos.duplicate_post = TEST_E2E_CHAOS_DUP_POST_VALUES[idx]
			}

		case "duplicate_post_window_ms":
			if v, ok := _expect_int_range(
				cfg,
				&entry.value,
				MIN_TEST_E2E_CHAOS_DUP_POST_WINDOW_MS,
				MAX_TEST_E2E_CHAOS_DUP_POST_WINDOW_MS,
				"test.e2e.chaos.duplicate_post_window_ms",
				"int[10..5000]",
				"10..=5000",
				"test.e2e.chaos.duplicate_post_window_ms must be between 10 and 5000 ms",
			); ok {
				cfg.test.e2e.chaos.duplicate_post_window_ms = v
			}

		case "ignore_selectors":
			if sels, ok := _validate_non_empty_string_array(cfg, &entry.value, "test.e2e.chaos.ignore_selectors"); ok {
				cfg.test.e2e.chaos.ignore_selectors = sels
			}

		case "ignore_duplicate_post_urls":
			if urls, ok := _validate_non_empty_string_array(cfg, &entry.value, "test.e2e.chaos.ignore_duplicate_post_urls"); ok {
				cfg.test.e2e.chaos.ignore_duplicate_post_urls = urls
			}

		case:
			_emit_unknown_key(
				cfg,
				DIAG_X_CFG_UNKNOWN_KEY,
				entry.key_span,
				"config.unknown_key",
				"profiles | steps | hold_ms | duplicate_post | duplicate_post_window_ms | ignore_selectors | ignore_duplicate_post_urls",
				entry.key,
				TEST_E2E_CHAOS_KEYS[:],
			)
		}
	}
}

@(private = "file", require_results)
_validate_e2e_chaos_profiles_array :: proc(cfg: ^Config, val: ^toml.Value) -> ([]string, bool) {
	if val.kind != .Array {
		_emit_error(
			cfg,
			DIAG_X_CFG_TYPE_MISMATCH,
			val.span,
			"config.type_mismatch",
			"string[]",
			_toml_kind_name(val.kind),
			"test.e2e.chaos.profiles must be a non-empty array of chaos profile names",
		)
		return nil, false
	}

	if len(val.array) == 0 {
		_emit_error(
			cfg,
			DIAG_X_CFG_VALUE_OUT_OF_RANGE,
			val.span,
			"config.value_out_of_range",
			"non-empty string[]",
			"[]",
			"test.e2e.chaos.profiles must contain at least one chaos profile",
		)
		return nil, false
	}

	out, alloc_err := arena.alloc_slice(&cfg.arena, string, len(val.array))
	if alloc_err != nil {
		_emit_oom(cfg)
		return nil, false
	}

	PROFILE_EXPECTED :: `"double-click"|"network-race"|"network-503"|"interrupt"|"input-edge"`
	all_ok := true
	valid_n := 0
	for &elem in val.array {
		idx, ok := _expect_enum(
			cfg,
			&elem,
			"test.e2e.chaos.profiles",
			PROFILE_EXPECTED,
			TEST_E2E_CHAOS_PROFILE_VALUES[:],
		)
		if !ok {
			all_ok = false
			continue
		}
		out[valid_n] = TEST_E2E_CHAOS_PROFILE_VALUES[idx]
		valid_n += 1
	}

	return out[:valid_n], all_ok
}

@(private = "file")
_validate_skill :: proc(cfg: ^Config, tbl: ^toml.Table) {
	for &entry in tbl.entries {
		switch entry.key {
		case "dir":
			if dir, ok := _expect_skill_dir(cfg, &entry.value); ok {
				cfg.skill.dir = dir
			}

		case "packs":
			if packs, ok := _validate_skill_packs(cfg, &entry.value); ok {
				cfg.skill.packs = packs
			}

		case:
			_emit_unknown_key(
				cfg,
				DIAG_X_CFG_UNKNOWN_KEY,
				entry.key_span,
				"config.unknown_key",
				"dir | packs",
				entry.key,
				SKILL_KEYS[:],
			)
		}
	}
}

@(private = "file", require_results)
_validate_skill_dir :: proc "contextless" (
	raw: string,
) -> (
	out_len: int,
	needs_rewrite: bool,
	ok: bool,
	reason: string,
) {
	n := len(raw)
	if n == 0 {
		return 0, false, false, "skill.dir must not be empty"
	}
	for i in 0 ..< n {
		c := raw[i]
		if c == 0 {
			return 0, false, false, "NUL byte in skill.dir"
		}
		if c < 0x20 || c == 0x7F {
			return 0, false, false, "control character in skill.dir"
		}
		if c == '\\' {
			return 0, false, false, "skill.dir must use '/' separators, not '\\'"
		}
	}
	if raw[0] == '/' {
		return 0, false, false, "skill.dir must be relative, not absolute"
	}
	if n >= 2 && ((raw[0] >= 'A' && raw[0] <= 'Z') || (raw[0] >= 'a' && raw[0] <= 'z')) && raw[1] == ':' {
		return 0, false, false, "skill.dir must be relative, not drive-qualified"
	}

	seg_count := 0
	seg_start := 0
	for i := 0; i <= n; i += 1 {
		if i == n || raw[i] == '/' {
			seg := raw[seg_start:i]
			seg_start = i + 1
			if len(seg) == 0 {
				needs_rewrite = true
				continue
			}
			if seg == "." {
				return 0, false, false, "skill.dir must not contain '.' segment"
			}
			if seg == ".." {
				return 0, false, false, "skill.dir must not contain '..' traversal segment"
			}
			if _eq_ascii_ci(seg, ".git") {
				return 0, false, false, "skill.dir must not contain '.git' segment"
			}
			if seg_count > 0 {
				out_len += 1
			}
			out_len += len(seg)
			seg_count += 1
		}
	}

	if seg_count == 0 {
		return 0, false, false, "skill.dir must be a non-empty relative path inside project root"
	}
	if out_len != n {
		needs_rewrite = true
	}
	return out_len, needs_rewrite, true, ""
}

@(private = "file", require_results)
_expect_skill_dir :: proc(cfg: ^Config, val: ^toml.Value) -> (string, bool) {
	if val.kind != .String {
		_emit_error(
			cfg,
			DIAG_X_CFG_TYPE_MISMATCH,
			val.span,
			"config.type_mismatch",
			"string (relative directory path)",
			_toml_kind_name(val.kind),
			"skill.dir must be a relative directory path inside project root",
		)
		return "", false
	}

	raw := val.str_val
	out_len, needs_rewrite, valid, reason := _validate_skill_dir(raw)
	if !valid {
		_emit_error(
			cfg,
			DIAG_X_CFG_INVALID_PATH,
			val.span,
			"config.invalid_path",
			"relative directory path inside project root",
			raw,
			reason,
		)
		return "", false
	}
	if !needs_rewrite {
		return raw, true
	}

	buf, alloc_err := arena.alloc_slice(&cfg.arena, u8, out_len)
	if alloc_err != nil {
		_emit_oom(cfg)
		return "", false
	}

	pos := 0
	seg_count := 0
	seg_start := 0
	n := len(raw)
	for i := 0; i <= n; i += 1 {
		if i == n || raw[i] == '/' {
			seg := raw[seg_start:i]
			seg_start = i + 1
			if len(seg) == 0 {
				continue
			}
			if seg_count > 0 {
				buf[pos] = '/'
				pos += 1
			}
			copy(buf[pos:], seg)
			pos += len(seg)
			seg_count += 1
		}
	}

	return string(buf[:pos]), true
}

@(private = "file", require_results)
_validate_skill_packs :: proc(cfg: ^Config, val: ^toml.Value) -> ([]string, bool) {
	if val.kind != .Array {
		_emit_error(
			cfg,
			DIAG_X_CFG_TYPE_MISMATCH,
			val.span,
			"config.type_mismatch",
			"string[]",
			_toml_kind_name(val.kind),
			"skill.packs must be an array of skill pack names",
		)
		return nil, false
	}

	if len(val.array) == 0 {
		return nil, true
	}

	out, alloc_err := arena.alloc_slice(&cfg.arena, string, len(val.array))
	if alloc_err != nil {
		_emit_oom(cfg)
		return nil, false
	}

	PACK_EXPECTED :: `"mimir" | "odin-modern"`
	all_ok := true
	valid_n := 0
	for &elem in val.array {
		idx, ok := _expect_enum(
			cfg,
			&elem,
			"skill.packs",
			PACK_EXPECTED,
			ALLOWED_SKILL_PACKS[:],
		)
		if !ok {
			all_ok = false
			continue
		}
		pack := ALLOWED_SKILL_PACKS[idx]
		is_dup := false
		for prev in out[:valid_n] {
			if prev == pack {
				is_dup = true
				break
			}
		}
		if is_dup {
			_emit_error(
				cfg,
				DIAG_X_CFG_VALUE_OUT_OF_RANGE,
				elem.span,
				"config.value_out_of_range",
				"unique pack name",
				elem.str_val,
				"duplicate pack in skill.packs",
			)
			all_ok = false
			continue
		}
		out[valid_n] = pack
		valid_n += 1
	}

	return out[:valid_n], all_ok
}

@(private = "file")
_validate_overrides :: proc(cfg: ^Config, root_entry: ^toml.Entry) {
	items := root_entry.value.array
	if len(items) == 0 {
		return
	}

	rules, alloc_err := arena.alloc_slice(&cfg.arena, Override_Rule, len(items))
	if alloc_err != nil {
		_emit_oom(cfg)
		return
	}

	for &elem, i in items {
		if elem.kind != .Table || elem.table == nil {
			_emit_error(
				cfg,
				DIAG_X_CFG_INVALID_OVERRIDE,
				elem.span,
				"config.invalid_override",
				"table",
				_toml_kind_name(elem.kind),
				"each [[overrides]] element must be a table",
			)
			continue
		}

		tbl := elem.table
		rule := &rules[i]
		seen_files := false

		for &sub in tbl.entries {
			switch sub.key {
			case "files":
				seen_files = true
				if globs, ok := _validate_glob_array(cfg, &sub.value, non_empty = true); ok {
					rule.files = globs
				}

			case "check":
				if sub.value.kind != .Table || sub.value.table == nil {
					_emit_error(
						cfg,
						DIAG_X_CFG_TYPE_MISMATCH,
						sub.value.span,
						"config.type_mismatch",
						"table",
						_toml_kind_name(sub.value.kind),
						"overrides.check must be a table",
					)
					continue
				}
				rule.has_check = true
				_validate_check_override(cfg, sub.value.table, &rule.check)

			case "fmt":
				if sub.value.kind != .Table || sub.value.table == nil {
					_emit_error(
						cfg,
						DIAG_X_CFG_TYPE_MISMATCH,
						sub.value.span,
						"config.type_mismatch",
						"table",
						_toml_kind_name(sub.value.kind),
						"overrides.fmt must be a table",
					)
					continue
				}
				rule.has_fmt = true
				_validate_fmt_override(cfg, sub.value.table, &rule.fmt)

			case "lint":
				if sub.value.kind != .Table || sub.value.table == nil {
					_emit_error(
						cfg,
						DIAG_X_CFG_TYPE_MISMATCH,
						sub.value.span,
						"config.type_mismatch",
						"table",
						_toml_kind_name(sub.value.kind),
						"overrides.lint must be a table",
					)
					continue
				}
				rule.has_lint = true
				_validate_lint_override(cfg, sub.value.table, &rule.lint)

			case "map":
				_emit_error(
					cfg,
					DIAG_X_CFG_INVALID_OVERRIDE,
					sub.key_span,
					"config.invalid_override",
					"files | check | fmt | lint",
					sub.key,
					"section [map] is project-wide and cannot be overridden per file",
				)

			case "test":
				_emit_error(
					cfg,
					DIAG_X_CFG_INVALID_OVERRIDE,
					sub.key_span,
					"config.invalid_override",
					"files | check | fmt | lint",
					sub.key,
					"section [test] is project-wide and cannot be overridden per file",
				)

			case "skill":
				_emit_error(
					cfg,
					DIAG_X_CFG_INVALID_OVERRIDE,
					sub.key_span,
					"config.invalid_override",
					"files | check | fmt | lint",
					sub.key,
					"section [skill] is project-wide and cannot be overridden per file",
				)

			case "boundaries":
				_emit_error(
					cfg,
					DIAG_X_CFG_INVALID_OVERRIDE,
					sub.key_span,
					"config.invalid_override",
					"files | check | fmt | lint",
					sub.key,
					"[[boundaries]] is project-wide and cannot be overridden per file",
				)

			case:
				_emit_unknown_key(
					cfg,
					DIAG_X_CFG_UNKNOWN_KEY,
					sub.key_span,
					"config.unknown_key",
					"files | check | fmt | lint",
					sub.key,
					OVERRIDE_ENTRY_KEYS[:],
				)
			}
		}

		if !seen_files {
			_emit_missing_key(cfg, _table_anchor_span(tbl), "files", "overrides")
		}
	}

	cfg.overrides = rules
}

@(private = "file")
_validate_boundaries :: proc(cfg: ^Config, root_entry: ^toml.Entry) {
	items := root_entry.value.array
	if len(items) == 0 {
		return
	}

	rules, alloc_err := arena.alloc_slice(&cfg.arena, Boundary_Rule, len(items))
	if alloc_err != nil {
		_emit_oom(cfg)
		return
	}

	for &elem, i in items {
		if elem.kind != .Table || elem.table == nil {
			_emit_error(
				cfg,
				DIAG_X_CFG_INVALID_OVERRIDE,
				elem.span,
				"config.invalid_boundary",
				"table",
				_toml_kind_name(elem.kind),
				"each [[boundaries]] element must be a table",
			)
			continue
		}

		tbl := elem.table
		rule := &rules[i]
		rule.ignore_type_only = true
		seen_from := false
		seen_deny := false
		seen_allow := false

		for &sub in tbl.entries {
			switch sub.key {
			case "name":
				if sub.value.kind != .String {
					_emit_error(
						cfg,
						DIAG_X_CFG_TYPE_MISMATCH,
						sub.value.span,
						"config.type_mismatch",
						"string",
						_toml_kind_name(sub.value.kind),
						"boundaries.name must be a non-empty string",
					)
				} else if len(sub.value.str_val) == 0 {
					_emit_error(
						cfg,
						DIAG_X_CFG_VALUE_OUT_OF_RANGE,
						sub.value.span,
						"config.value_out_of_range",
						"non-empty string",
						"",
						"boundaries.name must be non-empty",
					)
				} else if _has_nul_byte(sub.value.str_val) {
					_emit_error(
						cfg,
						DIAG_X_CFG_VALUE_OUT_OF_RANGE,
						sub.value.span,
						"config.value_out_of_range",
						"string without NUL",
						sub.value.str_val,
						"boundaries.name must not contain NUL bytes",
					)
				} else {
					rule.name = sub.value.str_val
				}

			case "from":
				seen_from = true
				if globs, ok := _validate_glob_array(
					cfg,
					&sub.value,
					non_empty = true,
					empty_hint = "boundaries.from requires at least one glob pattern",
					empty_tag = "config.invalid_boundary",
				); ok {
					rule.from = globs
				}

			case "deny":
				seen_deny = true
				if globs, ok := _validate_glob_array(
					cfg,
					&sub.value,
					non_empty = true,
					empty_hint = "boundaries.deny must contain at least one glob pattern",
					empty_tag = "config.invalid_boundary",
				); ok {
					rule.deny = globs
				}

			case "allow":
				seen_allow = true
				if globs, ok := _validate_glob_array(
					cfg,
					&sub.value,
					non_empty = true,
					empty_hint = "boundaries.allow must contain at least one glob pattern",
					empty_tag = "config.invalid_boundary",
				); ok {
					rule.allow = globs
				}

			case "ignore_type_only":
				if v, ok := _expect_bool(cfg, &sub.value, "boundaries.ignore_type_only"); ok {
					rule.ignore_type_only = v
				}

			case:
				_emit_unknown_key(
					cfg,
					DIAG_X_CFG_UNKNOWN_KEY,
					sub.key_span,
					"config.unknown_key",
					"name | from | deny | allow | ignore_type_only",
					sub.key,
					BOUNDARY_ENTRY_KEYS[:],
				)
			}
		}

		anchor := _table_anchor_span(tbl)
		if !seen_from {
			_emit_missing_key(cfg, anchor, "from", "boundaries")
		}
		if !seen_deny && !seen_allow {
			_emit_error(
				cfg,
				DIAG_X_CFG_MISSING_KEY,
				anchor,
				"config.missing_key",
				"deny | allow",
				"missing in [boundaries]",
				"specify at least one of 'deny' or 'allow' in [[boundaries]]",
			)
		}
	}

	cfg.boundaries = rules
}

@(private = "file")
_validate_check_override :: proc(cfg: ^Config, tbl: ^toml.Table, dst: ^Check_Override) {
	for &entry in tbl.entries {
		switch entry.key {
		case "svelte":
			if v, ok := _expect_bool(cfg, &entry.value, "overrides.check.svelte"); ok {
				dst.has_svelte = true
				dst.svelte = v
			}

		case "astro":
			if v, ok := _expect_bool(cfg, &entry.value, "overrides.check.astro"); ok {
				dst.has_astro = true
				dst.astro = v
			}

		case "jsx":
			if v, ok := _expect_bool(cfg, &entry.value, "overrides.check.jsx"); ok {
				dst.has_jsx = true
				dst.jsx = v
			}

		case "skip_lib_check":
			if v, ok := _expect_bool(cfg, &entry.value, "overrides.check.skip_lib_check"); ok {
				dst.has_skip_lib_check = true
				dst.skip_lib_check = v
			}

		case "warnings_as_errors":
			if v, ok := _expect_bool(cfg, &entry.value, "overrides.check.warnings_as_errors"); ok {
				dst.has_warnings_as_errors = true
				dst.warnings_as_errors = v
			}

		case "tsconfig", "lib_dir":
			_emit_error(
				cfg,
				DIAG_X_CFG_INVALID_OVERRIDE,
				entry.key_span,
				"config.invalid_override",
				"svelte | astro | jsx | skip_lib_check | warnings_as_errors",
				entry.key,
				"key is project-wide and cannot be overridden per file",
			)

		case:
			_emit_unknown_key(
				cfg,
				DIAG_X_CFG_UNKNOWN_KEY,
				entry.key_span,
				"config.unknown_key",
				"svelte | astro | jsx | skip_lib_check | warnings_as_errors",
				entry.key,
				CHECK_OVERRIDE_KEYS[:],
			)
		}
	}
}

@(private = "file")
_validate_fmt_override :: proc(cfg: ^Config, tbl: ^toml.Table, dst: ^Fmt_Override) {
	for &entry in tbl.entries {
		switch entry.key {
		case "line_width":
			if v, ok := _expect_int_range(
				cfg,
				&entry.value,
				FMT_LINE_WIDTH_MIN,
				FMT_LINE_WIDTH_MAX,
				"overrides.fmt.line_width",
				"int[40..200]",
				"40..=200",
				"overrides.fmt.line_width must be between 40 and 200",
			); ok {
				dst.has_line_width = true
				dst.line_width = v
			}

		case "indent_style":
			if idx, ok := _expect_enum(
				cfg,
				&entry.value,
				"overrides.fmt.indent_style",
				`"space"|"tab"`,
				FMT_INDENT_STYLE_VALUES[:],
			); ok {
				dst.has_indent_style = true
				dst.indent_style = Fmt_Indent_Style(idx)
			}

		case "indent_width":
			if v, ok := _expect_int_range(
				cfg,
				&entry.value,
				FMT_INDENT_WIDTH_MIN,
				FMT_INDENT_WIDTH_MAX,
				"overrides.fmt.indent_width",
				"int[1..8]",
				"1..=8",
				"overrides.fmt.indent_width must be between 1 and 8",
			); ok {
				dst.has_indent_width = true
				dst.indent_width = v
			}

		case "quotes":
			if idx, ok := _expect_enum(
				cfg,
				&entry.value,
				"overrides.fmt.quotes",
				`"double"|"single"`,
				FMT_QUOTES_VALUES[:],
			); ok {
				dst.has_quotes = true
				dst.quotes = Fmt_Quote_Style(idx)
			}

		case "semicolons":
			if idx, ok := _expect_enum(
				cfg,
				&entry.value,
				"overrides.fmt.semicolons",
				`"always"|"as_needed"`,
				FMT_SEMICOLONS_VALUES[:],
			); ok {
				dst.has_semicolons = true
				dst.semicolons = Fmt_Semicolon_Style(idx)
			}

		case "trailing_commas":
			if idx, ok := _expect_enum(
				cfg,
				&entry.value,
				"overrides.fmt.trailing_commas",
				`"all"|"none"`,
				FMT_TRAILING_COMMAS_VALUES[:],
			); ok {
				dst.has_trailing_commas = true
				dst.trailing_commas = Fmt_Trailing_Comma_Style(idx)
			}

		case "html_whitespace":
			if idx, ok := _expect_enum(
				cfg,
				&entry.value,
				"overrides.fmt.html_whitespace",
				`"css"|"strict"|"ignore"`,
				FMT_HTML_WHITESPACE_VALUES[:],
			); ok {
				dst.has_html_whitespace = true
				dst.html_whitespace = Fmt_Html_Whitespace(idx)
			}

		case "import_order":
			if p, ok := _expect_optional_toml_path(cfg, &entry.value, "overrides.fmt.import_order"); ok {
				dst.has_import_order = true
				dst.import_order = p
			}

		case "css_order":
			if p, ok := _expect_optional_toml_path(cfg, &entry.value, "overrides.fmt.css_order"); ok {
				dst.has_css_order = true
				dst.css_order = p
			}

		case:
			_emit_unknown_key(
				cfg,
				DIAG_X_CFG_UNKNOWN_KEY,
				entry.key_span,
				"config.unknown_key",
				"line_width | indent_style | indent_width | quotes | semicolons | trailing_commas | html_whitespace | import_order | css_order",
				entry.key,
				FMT_KEYS[:],
			)
		}
	}
}

@(private = "file")
_validate_lint_override :: proc(cfg: ^Config, tbl: ^toml.Table, dst: ^Lint_Override) {
	for &entry in tbl.entries {
		switch entry.key {
		case "type_aware":
			if v, ok := _expect_bool(cfg, &entry.value, "overrides.lint.type_aware"); ok {
				dst.has_type_aware = true
				dst.type_aware = v
			}

		case "typos":
			if v, ok := _expect_bool(cfg, &entry.value, "overrides.lint.typos"); ok {
				dst.has_typos = true
				dst.typos = v
			}

		case "warnings_as_errors":
			if v, ok := _expect_bool(cfg, &entry.value, "overrides.lint.warnings_as_errors"); ok {
				dst.has_warnings_as_errors = true
				dst.warnings_as_errors = v
			}

		case "rules":
			if entry.value.kind != .Table || entry.value.table == nil {
				_emit_error(
					cfg,
					DIAG_X_CFG_TYPE_MISMATCH,
					entry.value.span,
					"config.type_mismatch",
					"table [overrides.lint.rules]",
					_toml_kind_name(entry.value.kind),
					"[overrides.lint.rules] must be a TOML table",
				)
				continue
			}
			if rules, ok := _validate_lint_rules(cfg, entry.value.table, "overrides.lint.rules"); ok {
				dst.rules = rules
			}

		case "complexity":
			if entry.value.kind != .Table || entry.value.table == nil {
				_emit_error(
					cfg,
					DIAG_X_CFG_TYPE_MISMATCH,
					entry.value.span,
					"config.type_mismatch",
					"table [overrides.lint.complexity]",
					_toml_kind_name(entry.value.kind),
					"[overrides.lint.complexity] must be a TOML table",
				)
				continue
			}
			dst.has_complexity = true
			_validate_lint_complexity_override(cfg, entry.value.table, &dst.complexity)

		case "unused", "plugins", "entry_points", "ignore_words":
			_emit_error(
				cfg,
				DIAG_X_CFG_INVALID_OVERRIDE,
				entry.key_span,
				"config.invalid_override",
				"type_aware | typos | warnings_as_errors | rules | complexity",
				entry.key,
				"key is project-wide and cannot be overridden per file",
			)

		case:
			_emit_unknown_key(
				cfg,
				DIAG_X_CFG_UNKNOWN_KEY,
				entry.key_span,
				"config.unknown_key",
				"type_aware | typos | warnings_as_errors | rules | complexity",
				entry.key,
				LINT_OVERRIDE_KEYS[:],
			)
		}
	}
}

@(private = "file")
_validate_lint_complexity :: proc(cfg: ^Config, tbl: ^toml.Table) {
	cw_span := _table_anchor_span(tbl)
	nw_span := cw_span
	for &entry in tbl.entries {
		switch entry.key {
		case "cognitive_warn":
			cw_span = entry.value.span
			if v, ok := _expect_int_range(
				cfg, &entry.value,
				MIN_LINT_COMPLEXITY_COGNITIVE, MAX_LINT_COMPLEXITY_COGNITIVE,
				"lint.complexity.cognitive_warn", "integer", "1..=1000",
				"lint.complexity.cognitive_warn must be between 1 and 1000",
			); ok {
				cfg.lint.complexity.cognitive_warn = v
			}
		case "cognitive_error":
			if v, ok := _expect_int_range(
				cfg, &entry.value,
				MIN_LINT_COMPLEXITY_COGNITIVE, MAX_LINT_COMPLEXITY_COGNITIVE,
				"lint.complexity.cognitive_error", "integer", "1..=1000",
				"lint.complexity.cognitive_error must be between 1 and 1000",
			); ok {
				cfg.lint.complexity.cognitive_error = v
			}
		case "nesting_warn":
			nw_span = entry.value.span
			if v, ok := _expect_int_range(
				cfg, &entry.value,
				MIN_LINT_COMPLEXITY_NESTING, MAX_LINT_COMPLEXITY_NESTING,
				"lint.complexity.nesting_warn", "integer", "1..=100",
				"lint.complexity.nesting_warn must be between 1 and 100",
			); ok {
				cfg.lint.complexity.nesting_warn = v
			}
		case "nesting_error":
			if v, ok := _expect_int_range(
				cfg, &entry.value,
				MIN_LINT_COMPLEXITY_NESTING, MAX_LINT_COMPLEXITY_NESTING,
				"lint.complexity.nesting_error", "integer", "1..=100",
				"lint.complexity.nesting_error must be between 1 and 100",
			); ok {
				cfg.lint.complexity.nesting_error = v
			}
		case:
			_emit_unknown_key(
				cfg,
				DIAG_X_CFG_UNKNOWN_KEY,
				entry.key_span,
				"config.unknown_key",
				"cognitive_warn | cognitive_error | nesting_warn | nesting_error",
				entry.key,
				LINT_COMPLEXITY_KEYS[:],
			)
		}
	}
	if cfg.lint.complexity.cognitive_warn > cfg.lint.complexity.cognitive_error {
		_emit_error(
			cfg,
			DIAG_X_CFG_VALUE_OUT_OF_RANGE,
			cw_span,
			"config.value_out_of_range",
			"cognitive_warn <= cognitive_error",
			"cognitive_warn > cognitive_error",
			"lint.complexity.cognitive_warn must be <= cognitive_error",
		)
	}
	if cfg.lint.complexity.nesting_warn > cfg.lint.complexity.nesting_error {
		_emit_error(
			cfg,
			DIAG_X_CFG_VALUE_OUT_OF_RANGE,
			nw_span,
			"config.value_out_of_range",
			"nesting_warn <= nesting_error",
			"nesting_warn > nesting_error",
			"lint.complexity.nesting_warn must be <= nesting_error",
		)
	}
}

@(private = "file")
_validate_lint_complexity_override :: proc(cfg: ^Config, tbl: ^toml.Table, dst: ^Lint_Complexity_Override) {
	dst.table_span = _table_anchor_span(tbl)
	cw_span := dst.table_span
	nw_span := dst.table_span
	for &entry in tbl.entries {
		switch entry.key {
		case "cognitive_warn":
			cw_span = entry.value.span
			if v, ok := _expect_int_range(
				cfg, &entry.value,
				MIN_LINT_COMPLEXITY_COGNITIVE, MAX_LINT_COMPLEXITY_COGNITIVE,
				"overrides.lint.complexity.cognitive_warn", "integer", "1..=1000",
				"overrides.lint.complexity.cognitive_warn must be between 1 and 1000",
			); ok {
				dst.has_cognitive_warn = true
				dst.cognitive_warn = v
			}
		case "cognitive_error":
			if v, ok := _expect_int_range(
				cfg, &entry.value,
				MIN_LINT_COMPLEXITY_COGNITIVE, MAX_LINT_COMPLEXITY_COGNITIVE,
				"overrides.lint.complexity.cognitive_error", "integer", "1..=1000",
				"overrides.lint.complexity.cognitive_error must be between 1 and 1000",
			); ok {
				dst.has_cognitive_error = true
				dst.cognitive_error = v
			}
		case "nesting_warn":
			nw_span = entry.value.span
			if v, ok := _expect_int_range(
				cfg, &entry.value,
				MIN_LINT_COMPLEXITY_NESTING, MAX_LINT_COMPLEXITY_NESTING,
				"overrides.lint.complexity.nesting_warn", "integer", "1..=100",
				"overrides.lint.complexity.nesting_warn must be between 1 and 100",
			); ok {
				dst.has_nesting_warn = true
				dst.nesting_warn = v
			}
		case "nesting_error":
			if v, ok := _expect_int_range(
				cfg, &entry.value,
				MIN_LINT_COMPLEXITY_NESTING, MAX_LINT_COMPLEXITY_NESTING,
				"overrides.lint.complexity.nesting_error", "integer", "1..=100",
				"overrides.lint.complexity.nesting_error must be between 1 and 100",
			); ok {
				dst.has_nesting_error = true
				dst.nesting_error = v
			}
		case:
			_emit_unknown_key(
				cfg,
				DIAG_X_CFG_UNKNOWN_KEY,
				entry.key_span,
				"config.unknown_key",
				"cognitive_warn | cognitive_error | nesting_warn | nesting_error",
				entry.key,
				LINT_COMPLEXITY_KEYS[:],
			)
		}
	}
	if dst.has_cognitive_warn && dst.has_cognitive_error && dst.cognitive_warn > dst.cognitive_error {
		_emit_error(
			cfg,
			DIAG_X_CFG_VALUE_OUT_OF_RANGE,
			cw_span,
			"config.value_out_of_range",
			"cognitive_warn <= cognitive_error",
			"cognitive_warn > cognitive_error",
			"overrides.lint.complexity.cognitive_warn must be <= cognitive_error",
		)
	}
	if dst.has_nesting_warn && dst.has_nesting_error && dst.nesting_warn > dst.nesting_error {
		_emit_error(
			cfg,
			DIAG_X_CFG_VALUE_OUT_OF_RANGE,
			nw_span,
			"config.value_out_of_range",
			"nesting_warn <= nesting_error",
			"nesting_warn > nesting_error",
			"overrides.lint.complexity.nesting_warn must be <= nesting_error",
		)
	}
}

@(private = "file")
_validate_override_complexity_ranges :: proc(cfg: ^Config) {
	base := cfg.lint.complexity
	max_possible_cog_err := base.cognitive_error
	min_possible_cog_warn := base.cognitive_warn
	max_possible_nest_err := base.nesting_error
	min_possible_nest_warn := base.nesting_warn
	for &rule in cfg.overrides {
		if !rule.has_lint || !rule.lint.has_complexity {
			continue
		}
		ov := &rule.lint.complexity
		if ov.has_cognitive_warn && !ov.has_cognitive_error && ov.cognitive_warn > max_possible_cog_err {
			_emit_error(
				cfg,
				DIAG_X_CFG_VALUE_OUT_OF_RANGE,
				ov.table_span,
				"config.value_out_of_range",
				"cognitive_warn <= base cognitive_error",
				"cognitive_warn > cognitive_error",
				"overrides.lint.complexity.cognitive_warn exceeds resolved cognitive_error; also override cognitive_error",
			)
		}
		if !ov.has_cognitive_warn && ov.has_cognitive_error && min_possible_cog_warn > ov.cognitive_error {
			_emit_error(
				cfg,
				DIAG_X_CFG_VALUE_OUT_OF_RANGE,
				ov.table_span,
				"config.value_out_of_range",
				"base cognitive_warn <= cognitive_error",
				"cognitive_warn > cognitive_error",
				"overrides.lint.complexity.cognitive_error is below resolved cognitive_warn; also override cognitive_warn",
			)
		}
		if ov.has_nesting_warn && !ov.has_nesting_error && ov.nesting_warn > max_possible_nest_err {
			_emit_error(
				cfg,
				DIAG_X_CFG_VALUE_OUT_OF_RANGE,
				ov.table_span,
				"config.value_out_of_range",
				"nesting_warn <= base nesting_error",
				"nesting_warn > nesting_error",
				"overrides.lint.complexity.nesting_warn exceeds resolved nesting_error; also override nesting_error",
			)
		}
		if !ov.has_nesting_warn && ov.has_nesting_error && min_possible_nest_warn > ov.nesting_error {
			_emit_error(
				cfg,
				DIAG_X_CFG_VALUE_OUT_OF_RANGE,
				ov.table_span,
				"config.value_out_of_range",
				"base nesting_warn <= nesting_error",
				"nesting_warn > nesting_error",
				"overrides.lint.complexity.nesting_error is below resolved nesting_warn; also override nesting_warn",
			)
		}
		if ov.has_cognitive_error && ov.cognitive_error > max_possible_cog_err {
			max_possible_cog_err = ov.cognitive_error
		}
		if ov.has_cognitive_warn && ov.cognitive_warn < min_possible_cog_warn {
			min_possible_cog_warn = ov.cognitive_warn
		}
		if ov.has_nesting_error && ov.nesting_error > max_possible_nest_err {
			max_possible_nest_err = ov.nesting_error
		}
		if ov.has_nesting_warn && ov.nesting_warn < min_possible_nest_warn {
			min_possible_nest_warn = ov.nesting_warn
		}
	}
}

@(private = "file", require_results)
_validate_lint_rules :: proc(
	cfg: ^Config,
	tbl: ^toml.Table,
	table_label: string,
) -> (
	[]Lint_Rule_Override,
	bool,
) {
	if len(tbl.entries) == 0 {
		return nil, true
	}

	out, alloc_err := arena.alloc_slice(&cfg.arena, Lint_Rule_Override, len(tbl.entries))
	if alloc_err != nil {
		_emit_oom(cfg)
		return nil, false
	}

	all_ok := true
	valid_n := 0
	for &entry in tbl.entries {
		name_ok := true
		if len(entry.key) == 0 {
			name_ok = false
			all_ok = false
			_emit_error(
				cfg,
				DIAG_X_CFG_VALUE_OUT_OF_RANGE,
				entry.key_span,
				"config.value_out_of_range",
				"non-empty rule name",
				"",
				"lint rule name must be non-empty",
			)
		} else if _has_nul_byte(entry.key) {
			name_ok = false
			all_ok = false
			_emit_error(
				cfg,
				DIAG_X_CFG_VALUE_OUT_OF_RANGE,
				entry.key_span,
				"config.value_out_of_range",
				"valid rule name",
				entry.key,
				"NUL byte in lint rule name",
			)
		}

		idx, sev_ok := _expect_enum(
			cfg,
			&entry.value,
			table_label,
			`"off"|"warn"|"error"`,
			LINT_RULE_SEVERITY_VALUES[:],
		)
		if !sev_ok {
			all_ok = false
			continue
		}
		if !name_ok {
			continue
		}

		out[valid_n] = Lint_Rule_Override{
			name       = entry.key,
			name_span  = entry.key_span,
			value_span = entry.value.span,
			severity   = Lint_Rule_Severity(idx),
		}
		valid_n += 1
	}

	return out[:valid_n], all_ok
}

@(private = "file", require_results)
_validate_non_empty_string_array :: proc(
	cfg: ^Config,
	val: ^toml.Value,
	field_label: string,
) -> (
	[]string,
	bool,
) {
	if val.kind != .Array {
		hint, _ := arena.alloc_concat(&cfg.arena, field_label, " must be an array of non-empty strings")
		_emit_error(
			cfg,
			DIAG_X_CFG_TYPE_MISMATCH,
			val.span,
			"config.type_mismatch",
			"string[]",
			_toml_kind_name(val.kind),
			hint,
		)
		return nil, false
	}

	if len(val.array) == 0 {
		return nil, true
	}

	out, alloc_err := arena.alloc_slice(&cfg.arena, string, len(val.array))
	if alloc_err != nil {
		_emit_oom(cfg)
		return nil, false
	}

	all_ok := true
	valid_n := 0
	for &elem in val.array {
		if elem.kind != .String {
			all_ok = false
			hint, _ := arena.alloc_concat(&cfg.arena, field_label, " elements must be strings")
			_emit_error(
				cfg,
				DIAG_X_CFG_TYPE_MISMATCH,
				elem.span,
				"config.type_mismatch",
				"string",
				_toml_kind_name(elem.kind),
				hint,
			)
			continue
		}
		if len(elem.str_val) == 0 {
			all_ok = false
			hint, _ := arena.alloc_concat(&cfg.arena, field_label, " elements must be non-empty strings")
			_emit_error(
				cfg,
				DIAG_X_CFG_VALUE_OUT_OF_RANGE,
				elem.span,
				"config.value_out_of_range",
				"non-empty string",
				"",
				hint,
			)
			continue
		}
		if _has_nul_byte(elem.str_val) {
			all_ok = false
			hint, _ := arena.alloc_concat(&cfg.arena, field_label, " elements must not contain NUL bytes")
			_emit_error(
				cfg,
				DIAG_X_CFG_VALUE_OUT_OF_RANGE,
				elem.span,
				"config.value_out_of_range",
				"string without NUL",
				elem.str_val,
				hint,
			)
			continue
		}
		out[valid_n] = elem.str_val
		valid_n += 1
	}

	return out[:valid_n], all_ok
}

@(private = "file", require_results)
_validate_plugin_path_array :: proc(
	cfg: ^Config,
	val: ^toml.Value,
	field_label: string,
) -> (
	[]string,
	bool,
) {
	if val.kind != .Array {
		hint, _ := arena.alloc_concat(&cfg.arena, field_label, " must be an array of relative .odin paths")
		_emit_error(
			cfg,
			DIAG_X_CFG_TYPE_MISMATCH,
			val.span,
			"config.type_mismatch",
			"string[]",
			_toml_kind_name(val.kind),
			hint,
		)
		return nil, false
	}

	if len(val.array) == 0 {
		return nil, true
	}

	out, alloc_err := arena.alloc_slice(&cfg.arena, string, len(val.array))
	if alloc_err != nil {
		_emit_oom(cfg)
		return nil, false
	}

	all_ok := true
	valid_n := 0
	for &elem in val.array {
		if elem.kind != .String {
			all_ok = false
			hint, _ := arena.alloc_concat(&cfg.arena, field_label, " elements must be strings")
			_emit_error(
				cfg,
				DIAG_X_CFG_TYPE_MISMATCH,
				elem.span,
				"config.type_mismatch",
				"string (relative .odin path)",
				_toml_kind_name(elem.kind),
				hint,
			)
			continue
		}
		if path_ok, reason := _validate_plugin_path(elem.str_val); !path_ok {
			all_ok = false
			_emit_error(
				cfg,
				DIAG_X_CFG_INVALID_PATH,
				elem.span,
				"config.invalid_path",
				"relative .odin path",
				elem.str_val,
				reason,
			)
			continue
		}
		out[valid_n] = elem.str_val
		valid_n += 1
	}

	return out[:valid_n], all_ok
}

@(private = "file", require_results)
_has_nul_byte :: proc "contextless" (s: string) -> bool {
	for i in 0 ..< len(s) {
		if s[i] == 0 {
			return true
		}
	}
	return false
}

// Validate a relative path confined to the project root with an exact required suffix (e.g. ".odin", ".toml").
// Rejects: empty paths, NUL bytes, absolute paths (/, \, C:), '..' traversal segments,
// missing/mismatched suffix, and bare suffix filenames (".ext" or "dir/.ext").
@(private = "file", require_results)
_validate_confined_relative_path :: proc "contextless" (
	path: string,
	suffix: string,
) -> (
	ok: bool,
	reason: string,
) {
	n := len(path)
	if n == 0 {
		return false, "empty path"
	}
	if _has_nul_byte(path) {
		return false, "NUL byte in path"
	}
	if path[0] == '/' || path[0] == '\\' {
		return false, "path must be relative, not absolute"
	}
	if n >= 2 && ((path[0] >= 'A' && path[0] <= 'Z') || (path[0] >= 'a' && path[0] <= 'z')) && path[1] == ':' {
		return false, "path must be relative, not drive-qualified"
	}

	// Reject any '..' path traversal segment across both '/' and '\\' separators.
	seg_start := 0
	for i := 0; i <= n; i += 1 {
		if i == n || path[i] == '/' || path[i] == '\\' {
			seg_len := i - seg_start
			if seg_len == 2 && path[seg_start] == '.' && path[seg_start + 1] == '.' {
				return false, "path must not contain '..' traversal segment"
			}
			seg_start = i + 1
		}
	}

	if n < len(suffix) || path[n - len(suffix):] != suffix {
		return false, "path has invalid extension"
	}
	if n == len(suffix) || path[n - len(suffix) - 1] == '/' || path[n - len(suffix) - 1] == '\\' {
		return false, "path must include a filename before extension"
	}

	return true, ""
}

// Validate a relative .odin custom lint plugin path.
// Rejects: empty paths, NUL bytes, absolute paths (/, \, C:), '..' traversal segments, and non-.odin extensions.
@(private, require_results)
_validate_plugin_path :: proc "contextless" (path: string) -> (ok: bool, reason: string) {
	if len(path) == 0 {
		return false, "empty plugin path"
	}
	ok, reason = _validate_confined_relative_path(path, ".odin")
	if !ok {
		if reason == "path has invalid extension" {
			return false, "plugin path must end with '.odin'"
		}
		if reason == "path must include a filename before extension" {
			return false, "plugin path must include a filename before '.odin'"
		}
		return false, reason
	}
	return true, ""
}

// Validate an optional relative .toml path (used by fmt.import_order and fmt.css_order).
// Allows "" (disabled); otherwise requires a confined relative .toml path with a non-empty stem.
@(private, require_results)
_validate_toml_order_path :: proc "contextless" (path: string) -> (ok: bool, reason: string) {
	if len(path) == 0 {
		return true, ""
	}
	ok, reason = _validate_confined_relative_path(path, ".toml")
	if !ok {
		if reason == "path has invalid extension" {
			return false, "order config path must end with '.toml'"
		}
		if reason == "path must include a filename before extension" {
			return false, "order config path must include a filename before '.toml'"
		}
		return false, reason
	}
	return true, ""
}

@(private = "file", require_results)
_expect_optional_toml_path :: proc(
	cfg: ^Config,
	val: ^toml.Value,
	field_label: string,
) -> (
	string,
	bool,
) {
	if val.kind != .String {
		hint, _ := arena.alloc_concat(&cfg.arena, field_label, ` must be a relative .toml path or "" to disable`)
		_emit_error(
			cfg,
			DIAG_X_CFG_TYPE_MISMATCH,
			val.span,
			"config.type_mismatch",
			`string (relative .toml path or "")`,
			_toml_kind_name(val.kind),
			hint,
		)
		return "", false
	}
	if path_ok, reason := _validate_toml_order_path(val.str_val); !path_ok {
		_emit_error(
			cfg,
			DIAG_X_CFG_INVALID_PATH,
			val.span,
			"config.invalid_path",
			`relative .toml path or ""`,
			val.str_val,
			reason,
		)
		return "", false
	}
	return val.str_val, true
}

// Validate a relative cache directory confined inside the project root.
// Rejects: empty paths, NUL bytes, absolute paths (/, \, C:), '..' traversal segments,
// project root ('.' / './'), and '.git' or '.git/...' (case-insensitive).
// Returns normalized POSIX byte length and whether rewriting is required.
@(private, require_results)
_validate_cache_dir :: proc "contextless" (
	raw: string,
) -> (
	out_len: int,
	needs_rewrite: bool,
	ok: bool,
	reason: string,
) {
	n := len(raw)
	if n == 0 {
		return 0, false, false, "cache_dir must not be empty"
	}
	for i in 0 ..< n {
		c := raw[i]
		if c == 0 {
			return 0, false, false, "NUL byte in cache_dir"
		}
		if c < 0x20 || c == 0x7F {
			return 0, false, false, "control character in cache_dir"
		}
	}
	if raw[0] == '/' || raw[0] == '\\' {
		return 0, false, false, "cache_dir must be relative, not absolute"
	}
	if n >= 2 && ((raw[0] >= 'A' && raw[0] <= 'Z') || (raw[0] >= 'a' && raw[0] <= 'z')) && raw[1] == ':' {
		return 0, false, false, "cache_dir must be relative, not drive-qualified"
	}

	seg_count := 0
	seg_start := 0
	for i := 0; i <= n; i += 1 {
		if i < n && raw[i] == '\\' {
			needs_rewrite = true
		}
		if i == n || raw[i] == '/' || raw[i] == '\\' {
			seg := raw[seg_start:i]
			seg_start = i + 1
			if len(seg) == 0 {
				needs_rewrite = true
				continue
			}
			if seg == "." {
				needs_rewrite = true
				continue
			}
			if seg == ".." {
				return 0, false, false, "cache_dir must not contain '..' traversal segment"
			}
			if _eq_ascii_ci(seg, ".git") {
				return 0, false, false, "cache_dir must not contain '.git' segment"
			}
			if seg_count > 0 {
				out_len += 1
			}
			out_len += len(seg)
			seg_count += 1
		}
	}

	if seg_count == 0 {
		return 0, false, false, "cache_dir must not be project root '.'"
	}
	if out_len != n {
		needs_rewrite = true
	}
	return out_len, needs_rewrite, true, ""
}

@(private = "file", require_results)
_eq_ascii_ci :: proc "contextless" (a, b: string) -> bool {
	if len(a) != len(b) {
		return false
	}
	for i in 0 ..< len(a) {
		if _ascii_lower(a[i]) != _ascii_lower(b[i]) {
			return false
		}
	}
	return true
}

@(private = "file", require_results)
_expect_cache_dir :: proc(cfg: ^Config, val: ^toml.Value) -> (string, bool) {
	if val.kind != .String {
		_emit_error(
			cfg,
			DIAG_X_CFG_TYPE_MISMATCH,
			val.span,
			"config.type_mismatch",
			"string (relative directory path)",
			_toml_kind_name(val.kind),
			"workspace.cache_dir must be a relative directory path inside project root",
		)
		return "", false
	}

	raw := val.str_val
	out_len, needs_rewrite, valid, reason := _validate_cache_dir(raw)
	if !valid {
		_emit_error(
			cfg,
			DIAG_X_CFG_INVALID_PATH,
			val.span,
			"config.invalid_path",
			"relative directory path inside project root",
			raw,
			reason,
		)
		return "", false
	}
	if !needs_rewrite {
		return raw, true
	}

	buf, alloc_err := arena.alloc_slice(&cfg.arena, u8, out_len)
	if alloc_err != nil {
		_emit_oom(cfg)
		return "", false
	}

	pos := 0
	seg_count := 0
	seg_start := 0
	n := len(raw)
	for i := 0; i <= n; i += 1 {
		if i == n || raw[i] == '/' || raw[i] == '\\' {
			seg := raw[seg_start:i]
			seg_start = i + 1
			if len(seg) == 0 || seg == "." {
				continue
			}
			if seg_count > 0 {
				buf[pos] = '/'
				pos += 1
			}
			copy(buf[pos:], seg)
			pos += len(seg)
			seg_count += 1
		}
	}

	return string(buf[:pos]), true
}

// Validate a project-relative file path (used by test.setup_files).
// Rejects: empty, NUL, absolute (/, \, C:), '..' traversal segments, bare '.', and trailing slash.
// Returns normalized POSIX byte length and whether rewriting (stripping `./`, `//`, `\`) is required.
@(private = "file", require_results)
_validate_relative_file_path :: proc "contextless" (
	path: string,
) -> (
	out_len: int,
	needs_rewrite: bool,
	ok: bool,
	reason: string,
) {
	n := len(path)
	if n == 0 {
		return 0, false, false, "path must not be empty"
	}
	if _has_nul_byte(path) {
		return 0, false, false, "NUL byte in path"
	}
	if path[0] == '/' || path[0] == '\\' {
		return 0, false, false, "path must be relative, not absolute"
	}
	if n >= 2 && ((path[0] >= 'A' && path[0] <= 'Z') || (path[0] >= 'a' && path[0] <= 'z')) && path[1] == ':' {
		return 0, false, false, "path must be relative, not drive-qualified"
	}
	if path[n - 1] == '/' || path[n - 1] == '\\' {
		return 0, false, false, "file path must not end with a directory separator"
	}

	seg_count := 0
	seg_start := 0
	for i := 0; i <= n; i += 1 {
		if i < n && path[i] == '\\' {
			needs_rewrite = true
		}
		if i == n || path[i] == '/' || path[i] == '\\' {
			seg := path[seg_start:i]
			seg_start = i + 1
			if len(seg) == 0 || seg == "." {
				needs_rewrite = true
				continue
			}
			if seg == ".." {
				return 0, false, false, "path must not contain '..' traversal segment"
			}
			if seg_count > 0 {
				out_len += 1
			}
			out_len += len(seg)
			seg_count += 1
		}
	}
	if seg_count == 0 {
		return 0, false, false, "path must point to a file, not '.'"
	}
	if out_len != n {
		needs_rewrite = true
	}
	return out_len, needs_rewrite, true, ""
}

@(private = "file", require_results)
_normalize_relative_file_path_arena :: proc(
	cfg: ^Config,
	raw: string,
	out_len: int,
	needs_rewrite: bool,
) -> (
	string,
	bool,
) {
	if !needs_rewrite {
		return raw, true
	}
	buf, alloc_err := arena.alloc_slice(&cfg.arena, u8, out_len)
	if alloc_err != nil {
		_emit_oom(cfg)
		return "", false
	}
	pos := 0
	seg_count := 0
	seg_start := 0
	n := len(raw)
	for i := 0; i <= n; i += 1 {
		if i == n || raw[i] == '/' || raw[i] == '\\' {
			seg := raw[seg_start:i]
			seg_start = i + 1
			if len(seg) == 0 || seg == "." {
				continue
			}
			if seg_count > 0 {
				buf[pos] = '/'
				pos += 1
			}
			copy(buf[pos:], seg)
			pos += len(seg)
			seg_count += 1
		}
	}
	return string(buf[:pos]), true
}

@(private = "file", require_results)
_validate_relative_file_path_array :: proc(
	cfg: ^Config,
	val: ^toml.Value,
	field_label: string,
) -> (
	[]string,
	bool,
) {
	if val.kind != .Array {
		hint, _ := arena.alloc_concat(&cfg.arena, field_label, " must be an array of project-relative file paths")
		_emit_error(
			cfg,
			DIAG_X_CFG_TYPE_MISMATCH,
			val.span,
			"config.type_mismatch",
			"string[]",
			_toml_kind_name(val.kind),
			hint,
		)
		return nil, false
	}

	if len(val.array) == 0 {
		return nil, true
	}

	out, alloc_err := arena.alloc_slice(&cfg.arena, string, len(val.array))
	if alloc_err != nil {
		_emit_oom(cfg)
		return nil, false
	}

	all_ok := true
	valid_n := 0
	for &elem in val.array {
		if elem.kind != .String {
			all_ok = false
			hint, _ := arena.alloc_concat(&cfg.arena, field_label, " elements must be strings")
			_emit_error(
				cfg,
				DIAG_X_CFG_TYPE_MISMATCH,
				elem.span,
				"config.type_mismatch",
				"string (relative path)",
				_toml_kind_name(elem.kind),
				hint,
			)
			continue
		}
		out_len, needs_rewrite, path_ok, reason := _validate_relative_file_path(elem.str_val)
		if !path_ok {
			all_ok = false
			_emit_error(
				cfg,
				DIAG_X_CFG_INVALID_PATH,
				elem.span,
				"config.invalid_path",
				"project-relative file path",
				elem.str_val,
				reason,
			)
			continue
		}
		norm_path, norm_ok := _normalize_relative_file_path_arena(cfg, elem.str_val, out_len, needs_rewrite)
		if !norm_ok {
			return nil, false
		}
		out[valid_n] = norm_path
		valid_n += 1
	}

	return out[:valid_n], all_ok
}

@(private = "file", require_results)
_validate_mutators_array :: proc(cfg: ^Config, val: ^toml.Value) -> ([]string, bool) {
	if val.kind != .Array {
		_emit_error(
			cfg,
			DIAG_X_CFG_TYPE_MISMATCH,
			val.span,
			"config.type_mismatch",
			"string[]",
			_toml_kind_name(val.kind),
			"test.mutate.mutators must be a non-empty array of mutator group names",
		)
		return nil, false
	}

	if len(val.array) == 0 {
		_emit_error(
			cfg,
			DIAG_X_CFG_VALUE_OUT_OF_RANGE,
			val.span,
			"config.value_out_of_range",
			"non-empty string[]",
			"[]",
			"test.mutate.mutators must contain at least one mutator group",
		)
		return nil, false
	}

	out, alloc_err := arena.alloc_slice(&cfg.arena, string, len(val.array))
	if alloc_err != nil {
		_emit_oom(cfg)
		return nil, false
	}

	#assert(len(TEST_MUTATOR_GROUP_VALUES) == 18)
	MUTATOR_FAMILY_COUNT :: len(TEST_MUTATOR_GROUP_VALUES) - 1
	MUTATOR_EXPECTED :: `"all"|"arithmetic"|"equality"|"logical"|"conditional"|"boolean"|"block"|"string"|"array"|"object"|"optional_chain"|"method_expr"|"assignment"|"update"|"regex"|"arrow"|"unary"|"bitwise"`
	ALL_MUTATOR_BITS :: u32((u32(1) << u32(MUTATOR_FAMILY_COUNT)) - 1)
	all_ok := true
	valid_n := 0
	selected_bits: u32 = 0
	initialized := false
	for &elem in val.array {
		if elem.kind != .String {
			_emit_error(
				cfg,
				DIAG_X_CFG_TYPE_MISMATCH,
				elem.span,
				"config.type_mismatch",
				MUTATOR_EXPECTED,
				_toml_kind_name(elem.kind),
				"test.mutate.mutators elements must be mutator group names (optional leading '!' to exclude)",
			)
			all_ok = false
			continue
		}

		raw := elem.str_val
		if len(raw) > 0 && raw[0] == '!' {
			inner := raw[1:]
			if len(inner) == 0 {
				_emit_error(
					cfg,
					DIAG_X_CFG_VALUE_OUT_OF_RANGE,
					elem.span,
					"config.value_out_of_range",
					MUTATOR_EXPECTED,
					raw,
					"negated mutator must specify a family name after '!' (e.g. '!block')",
				)
				all_ok = false
				continue
			}
			if inner == "all" {
				_emit_error(
					cfg,
					DIAG_X_CFG_VALUE_OUT_OF_RANGE,
					elem.span,
					"config.value_out_of_range",
					MUTATOR_EXPECTED,
					raw,
					"'!all' is not allowed; exclude individual mutator families (e.g. '!block')",
				)
				all_ok = false
				continue
			}

			fam_idx := -1
			for cand, i in TEST_MUTATOR_GROUP_VALUES[1:] {
				if inner == cand {
					fam_idx = i
					break
				}
			}
			if fam_idx < 0 {
				d := diag.Diagnostic{
					span      = elem.span,
					source_id = CONFIG_SOURCE_ID,
					code      = DIAG_X_CFG_VALUE_OUT_OF_RANGE,
					severity  = .Error,
					tag       = "config.value_out_of_range",
					expected  = MUTATOR_EXPECTED,
					found     = raw,
				}
				if suggestion, sok := _closest_key(inner, TEST_MUTATOR_GROUP_VALUES[1:]); sok {
					quoted, _ := arena.alloc_concat(&cfg.arena, `"!`, suggestion, `"`)
					hint, _ := arena.alloc_concat(&cfg.arena, "Did you mean ", quoted, "?")
					d.hint = hint
					diag.diag_set_fix(&d, diag.Fix_Edit{
						span        = elem.span,
						replacement = quoted,
					}, .Suggestion)
				} else {
					d.hint = "negated mutator must reference one of the 17 mutator families (e.g. '!block')"
				}
				diag.bag_push(&cfg.diags, d)
				all_ok = false
				continue
			}

			if !initialized {
				selected_bits = ALL_MUTATOR_BITS
				initialized = true
			}
			selected_bits &~= u32(1) << u32(fam_idx)
			out[valid_n] = raw
			valid_n += 1
			continue
		}

		idx, ok := _expect_enum(
			cfg,
			&elem,
			"test.mutate.mutators",
			MUTATOR_EXPECTED,
			TEST_MUTATOR_GROUP_VALUES[:],
		)
		if !ok {
			all_ok = false
			continue
		}
		if idx == 0 {
			selected_bits = ALL_MUTATOR_BITS
		} else {
			selected_bits |= u32(1) << u32(idx - 1)
		}
		initialized = true
		out[valid_n] = raw
		valid_n += 1
	}

	if all_ok && selected_bits == 0 {
		_emit_error(
			cfg,
			DIAG_X_CFG_VALUE_OUT_OF_RANGE,
			val.span,
			"config.value_out_of_range",
			"non-empty resolved mutator set",
			"empty",
			"test.mutate.mutators excludes all selected mutator families; keep at least one active family",
		)
		return nil, false
	}

	return out[:valid_n], all_ok
}

@(private = "file", require_results)
_is_js_ident_start :: #force_inline proc "contextless" (c: u8) -> bool {
	return (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || c == '_' || c == '$'
}

@(private = "file", require_results)
_is_js_ident_cont :: #force_inline proc "contextless" (c: u8) -> bool {
	return _is_js_ident_start(c) || (c >= '0' && c <= '9')
}

@(private = "file", require_results)
_validate_fuzz_allow_throws :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 || _has_nul_byte(s) {
		return false
	}
	if s == "custom" || s == "none" || s == "error" || s == "all" {
		return true
	}

	n := len(s)
	seg_start := 0
	seg_count := 0
	for i := 0; i <= n; i += 1 {
		if i == n || s[i] == ',' {
			a := seg_start
			b := i
			for a < b && (s[a] == ' ' || s[a] == '\t') {
				a += 1
			}
			for b > a && (s[b - 1] == ' ' || s[b - 1] == '\t') {
				b -= 1
			}
			if a >= b {
				return false
			}
			if !_is_js_ident_start(s[a]) {
				return false
			}
			for k := a + 1; k < b; k += 1 {
				if !_is_js_ident_cont(s[k]) {
					return false
				}
			}
			seg_count += 1
			seg_start = i + 1
		}
	}
	return seg_count > 0
}

@(private = "file", require_results)
_expect_fuzz_allow_throws :: proc(cfg: ^Config, val: ^toml.Value) -> (string, bool) {
	if val.kind != .String {
		_emit_error(
			cfg,
			DIAG_X_CFG_TYPE_MISMATCH,
			val.span,
			"config.type_mismatch",
			`string ("custom"|"none"|"error"|"all" or CSV error classes)`,
			_toml_kind_name(val.kind),
			`test.fuzz.allow_throws must be "custom", "none", "error", "all", or comma-separated error class names`,
		)
		return "", false
	}
	if !_validate_fuzz_allow_throws(val.str_val) {
		_emit_error(
			cfg,
			DIAG_X_CFG_VALUE_OUT_OF_RANGE,
			val.span,
			"config.value_out_of_range",
			`"custom"|"none"|"error"|"all" or CSV error class names`,
			val.str_val,
			`test.fuzz.allow_throws must be non-empty ("custom", "none", "error", "all", or comma-separated Error class identifiers)`,
		)
		return "", false
	}
	return val.str_val, true
}

@(private = "file", require_results)
_expect_e2e_dir :: proc(cfg: ^Config, val: ^toml.Value) -> (string, bool) {
	if val.kind != .String {
		_emit_error(
			cfg,
			DIAG_X_CFG_TYPE_MISMATCH,
			val.span,
			"config.type_mismatch",
			"string (relative directory path)",
			_toml_kind_name(val.kind),
			"test.e2e.dir must be a project-relative directory path",
		)
		return "", false
	}

	raw := val.str_val
	n := len(raw)
	if n == 0 {
		_emit_error(
			cfg,
			DIAG_X_CFG_INVALID_PATH,
			val.span,
			"config.invalid_path",
			"project-relative directory path",
			raw,
			"test.e2e.dir must not be empty",
		)
		return "", false
	}
	if _has_nul_byte(raw) {
		_emit_error(
			cfg,
			DIAG_X_CFG_INVALID_PATH,
			val.span,
			"config.invalid_path",
			"project-relative directory path",
			raw,
			"NUL byte in test.e2e.dir",
		)
		return "", false
	}
	if raw[0] == '/' || raw[0] == '\\' {
		_emit_error(
			cfg,
			DIAG_X_CFG_INVALID_PATH,
			val.span,
			"config.invalid_path",
			"project-relative directory path",
			raw,
			"test.e2e.dir must be relative, not absolute",
		)
		return "", false
	}
	if n >= 2 && ((raw[0] >= 'A' && raw[0] <= 'Z') || (raw[0] >= 'a' && raw[0] <= 'z')) && raw[1] == ':' {
		_emit_error(
			cfg,
			DIAG_X_CFG_INVALID_PATH,
			val.span,
			"config.invalid_path",
			"project-relative directory path",
			raw,
			"test.e2e.dir must be relative, not drive-qualified",
		)
		return "", false
	}

	seg_start := 0
	for i := 0; i <= n; i += 1 {
		if i == n || raw[i] == '/' || raw[i] == '\\' {
			seg := raw[seg_start:i]
			seg_start = i + 1
			if seg == ".." {
				_emit_error(
					cfg,
					DIAG_X_CFG_INVALID_PATH,
					val.span,
					"config.invalid_path",
					"project-relative directory path",
					raw,
					"test.e2e.dir must not contain '..' traversal segment",
				)
				return "", false
			}
		}
	}

	return raw, true
}

@(private = "file", require_results)
_expect_e2e_cwd :: proc(cfg: ^Config, val: ^toml.Value) -> (string, bool) {
	if val.kind != .String {
		_emit_error(
			cfg,
			DIAG_X_CFG_TYPE_MISMATCH,
			val.span,
			"config.type_mismatch",
			`string (relative directory path or "")`,
			_toml_kind_name(val.kind),
			`test.e2e.cwd must be a project-relative directory path or "" for workspace root`,
		)
		return "", false
	}

	raw := val.str_val
	n := len(raw)
	if n == 0 {
		return "", true
	}
	for i in 0 ..< n {
		c := raw[i]
		if c == 0 {
			_emit_error(
				cfg,
				DIAG_X_CFG_INVALID_PATH,
				val.span,
				"config.invalid_path",
				`project-relative directory path or ""`,
				raw,
				"NUL byte in test.e2e.cwd",
			)
			return "", false
		}
		if c < 0x20 || c == 0x7F {
			_emit_error(
				cfg,
				DIAG_X_CFG_INVALID_PATH,
				val.span,
				"config.invalid_path",
				`project-relative directory path or ""`,
				raw,
				"control character in test.e2e.cwd",
			)
			return "", false
		}
	}
	if raw[0] == '/' || raw[0] == '\\' {
		_emit_error(
			cfg,
			DIAG_X_CFG_INVALID_PATH,
			val.span,
			"config.invalid_path",
			`project-relative directory path or ""`,
			raw,
			"test.e2e.cwd must be relative, not absolute",
		)
		return "", false
	}
	if n >= 2 && ((raw[0] >= 'A' && raw[0] <= 'Z') || (raw[0] >= 'a' && raw[0] <= 'z')) && raw[1] == ':' {
		_emit_error(
			cfg,
			DIAG_X_CFG_INVALID_PATH,
			val.span,
			"config.invalid_path",
			`project-relative directory path or ""`,
			raw,
			"test.e2e.cwd must be relative, not drive-qualified",
		)
		return "", false
	}

	seg_start := 0
	for i := 0; i <= n; i += 1 {
		if i == n || raw[i] == '/' || raw[i] == '\\' {
			seg := raw[seg_start:i]
			seg_start = i + 1
			if seg == ".." {
				_emit_error(
					cfg,
					DIAG_X_CFG_INVALID_PATH,
					val.span,
					"config.invalid_path",
					`project-relative directory path or ""`,
					raw,
					"test.e2e.cwd must not contain '..' traversal segment",
				)
				return "", false
			}
		}
	}

	return raw, true
}

@(private = "file", require_results)
_expect_e2e_url :: proc(cfg: ^Config, val: ^toml.Value) -> (string, bool) {
	if val.kind != .String {
		_emit_error(
			cfg,
			DIAG_X_CFG_TYPE_MISMATCH,
			val.span,
			"config.type_mismatch",
			`http(s):// URL string or "auto"`,
			_toml_kind_name(val.kind),
			`test.e2e.url must be "auto" or an http:// / https:// URL (optionally with :{port})`,
		)
		return "", false
	}

	s := val.str_val
	if s == "auto" {
		return s, true
	}

	host_start := 0
	if len(s) >= 7 && s[:7] == "http://" {
		host_start = 7
	} else if len(s) >= 8 && s[:8] == "https://" {
		host_start = 8
	}

	valid := host_start > 0 && host_start < len(s)
	if valid {
		first := s[host_start]
		if first == '/' || first == ':' || first == '?' || first == '#' || first == '{' || first == '}' {
			valid = false
		}
	}
	if valid {
		for i in 0 ..< len(s) {
			c := s[i]
			if c <= 0x20 || c == 0x7F {
				valid = false
				break
			}
		}
	}
	if valid {
		has_brace := false
		for i in 0 ..< len(s) {
			if s[i] == '{' || s[i] == '}' {
				has_brace = true
				break
			}
		}
		if has_brace {
			auth_end := len(s)
			for i in host_start ..< len(s) {
				c := s[i]
				if c == '/' || c == '?' || c == '#' {
					auth_end = i
					break
				}
			}
			for i in auth_end ..< len(s) {
				if s[i] == '{' || s[i] == '}' {
					valid = false
					break
				}
			}
			if valid {
				PORT_PLACEHOLDER :: ":{port}"
				auth := s[host_start:auth_end]
				if len(auth) <= len(PORT_PLACEHOLDER) || auth[len(auth) - len(PORT_PLACEHOLDER):] != PORT_PLACEHOLDER {
					valid = false
				} else {
					host_part := auth[:len(auth) - len(PORT_PLACEHOLDER)]
					if len(host_part) == 0 {
						valid = false
					} else if host_part[0] == '[' {
						if len(host_part) <= 2 || host_part[len(host_part) - 1] != ']' {
							valid = false
						} else {
							for i in 1 ..< len(host_part) - 1 {
								c := host_part[i]
								if c == '[' || c == ']' || c == '{' || c == '}' {
									valid = false
									break
								}
							}
						}
					} else {
						for i in 0 ..< len(host_part) {
							c := host_part[i]
							if c == ':' || c == '[' || c == ']' || c == '{' || c == '}' {
								valid = false
								break
							}
						}
					}
				}
			}
		}
	}

	if !valid {
		_emit_error(
			cfg,
			DIAG_X_CFG_VALUE_OUT_OF_RANGE,
			val.span,
			"config.value_out_of_range",
			`"auto" or http(s):// URL (optionally with :{port})`,
			s,
			`test.e2e.url must be "auto" or a valid http:// or https:// URL (e.g. "http://127.0.0.1:5173", "http://127.0.0.1:{port}")`,
		)
		return "", false
	}
	return s, true
}

@(private = "file", require_results)
_expect_e2e_ready_contains :: proc(cfg: ^Config, val: ^toml.Value) -> (string, bool) {
	if val.kind != .String {
		_emit_error(
			cfg,
			DIAG_X_CFG_TYPE_MISMATCH,
			val.span,
			"config.type_mismatch",
			"string (substring in ready_path body, max 4096 bytes)",
			_toml_kind_name(val.kind),
			"test.e2e.ready_contains must be a string",
		)
		return "", false
	}
	s := val.str_val
	if _has_nul_byte(s) {
		_emit_error(
			cfg,
			DIAG_X_CFG_VALUE_OUT_OF_RANGE,
			val.span,
			"config.value_out_of_range",
			"non-NUL string (<= 4096 bytes)",
			s,
			"test.e2e.ready_contains must not contain NUL bytes",
		)
		return "", false
	}
	if len(s) > MAX_TEST_E2E_READY_PATTERN_BYTES {
		_emit_error(
			cfg,
			DIAG_X_CFG_VALUE_OUT_OF_RANGE,
			val.span,
			"config.value_out_of_range",
			"<= 4096 bytes",
			"string too long",
			"test.e2e.ready_contains must be at most 4096 bytes",
		)
		return "", false
	}
	return s, true
}

@(private = "file", require_results)
_expect_e2e_ready_url_pattern :: proc(cfg: ^Config, val: ^toml.Value) -> (string, bool) {
	if val.kind != .String {
		_emit_error(
			cfg,
			DIAG_X_CFG_TYPE_MISMATCH,
			val.span,
			"config.type_mismatch",
			`string (regex pattern or "" to disable)`,
			_toml_kind_name(val.kind),
			"test.e2e.ready_url_pattern must be a regex pattern string",
		)
		return "", false
	}
	s := val.str_val
	if len(s) == 0 {
		return "", true
	}
	if _has_nul_byte(s) {
		_emit_error(
			cfg,
			DIAG_X_CFG_VALUE_OUT_OF_RANGE,
			val.span,
			"config.value_out_of_range",
			"valid regex pattern without NUL bytes",
			s,
			"test.e2e.ready_url_pattern must not contain NUL bytes",
		)
		return "", false
	}
	if len(s) > MAX_TEST_E2E_READY_PATTERN_BYTES {
		_emit_error(
			cfg,
			DIAG_X_CFG_VALUE_OUT_OF_RANGE,
			val.span,
			"config.value_out_of_range",
			"<= 4096 bytes",
			"pattern too long",
			"test.e2e.ready_url_pattern must be at most 4096 bytes",
		)
		return "", false
	}
	if !regex.validate_pattern(&cfg.arena, s, {.Unicode}) {
		_emit_error(
			cfg,
			DIAG_X_CFG_VALUE_OUT_OF_RANGE,
			val.span,
			"config.value_out_of_range",
			"valid regex pattern",
			s,
			"test.e2e.ready_url_pattern must be a valid regular expression",
		)
		return "", false
	}
	return s, true
}

@(private = "file", require_results)
_expect_e2e_ready_path :: proc(cfg: ^Config, val: ^toml.Value) -> (string, bool) {
	if val.kind != .String {
		_emit_error(
			cfg,
			DIAG_X_CFG_TYPE_MISMATCH,
			val.span,
			"config.type_mismatch",
			`string starting with "/"`,
			_toml_kind_name(val.kind),
			`test.e2e.ready_path must be a URL path starting with "/"`,
		)
		return "", false
	}

	s := val.str_val
	valid := len(s) > 0 && s[0] == '/' && !(len(s) >= 2 && s[1] == '/')
	if valid {
		for i in 0 ..< len(s) {
			c := s[i]
			if c <= 0x20 || c == 0x7F {
				valid = false
				break
			}
		}
	}

	if !valid {
		_emit_error(
			cfg,
			DIAG_X_CFG_VALUE_OUT_OF_RANGE,
			val.span,
			"config.value_out_of_range",
			`path starting with "/"`,
			s,
			`test.e2e.ready_path must start with a single "/" (not "//") and contain no whitespace or control characters`,
		)
		return "", false
	}
	return s, true
}

@(private = "file", require_results)
_expect_e2e_browser :: proc(cfg: ^Config, val: ^toml.Value) -> (string, bool) {
	if val.kind != .String {
		_emit_error(
			cfg,
			DIAG_X_CFG_TYPE_MISMATCH,
			val.span,
			"config.type_mismatch",
			`string (binary path or "" for auto)`,
			_toml_kind_name(val.kind),
			`test.e2e.browser must be a browser executable path or "" for auto-detect`,
		)
		return "", false
	}
	if _has_nul_byte(val.str_val) {
		_emit_error(
			cfg,
			DIAG_X_CFG_INVALID_PATH,
			val.span,
			"config.invalid_path",
			"path without NUL",
			val.str_val,
			"NUL byte in test.e2e.browser",
		)
		return "", false
	}
	return val.str_val, true
}

@(private = "file", require_results)
_ascii_eq_lower :: proc "contextless" (s: string, lower_lit: string) -> bool {
	if len(s) != len(lower_lit) {
		return false
	}
	for i in 0 ..< len(s) {
		c := s[i]
		if c >= 'A' && c <= 'Z' {
			c += 32
		}
		if c != lower_lit[i] {
			return false
		}
	}
	return true
}

@(private = "file", require_results)
_validate_single_chrome_arg :: proc "contextless" (arg: string) -> (expected: string, hint: string, ok: bool) {
	if len(arg) == 0 {
		return "Chrome CLI flag starting with '-'", "test.e2e.chrome_args elements must be non-empty Chrome flags starting with '-'", false
	}
	for i in 0 ..< len(arg) {
		c := arg[i]
		if c == 0 || c == '\r' || c == '\n' {
			return "Chrome CLI flag without control chars", "test.e2e.chrome_args elements must not contain NUL or newline characters", false
		}
	}
	if arg[0] != '-' {
		return "Chrome CLI flag starting with '-'", "test.e2e.chrome_args elements must start with '-' (e.g. \"--use-gl=angle\"); positional URLs/paths are not allowed", false
	}
	rest := arg[2:] if (len(arg) >= 2 && arg[1] == '-') else arg[1:]
	if len(rest) == 0 {
		return "Chrome CLI flag starting with '-'", "test.e2e.chrome_args elements must include a flag name after '-'", false
	}
	eq_idx := -1
	for i in 0 ..< len(rest) {
		if rest[i] == '=' {
			eq_idx = i
			break
		}
	}
	name := rest[:eq_idx] if eq_idx >= 0 else rest
	if len(name) == 0 {
		return "Chrome CLI flag starting with '-'", "test.e2e.chrome_args elements must include a flag name before '='", false
	}
	for i in 0 ..< len(name) {
		if name[i] == ' ' || name[i] == '\t' {
			return "single Chrome CLI flag token", "test.e2e.chrome_args flag names must not contain spaces; split separate flags into separate array items", false
		}
	}
	if _ascii_eq_lower(name, "remote-debugging-port") {
		return "non-reserved Chrome flag", "flag '--remote-debugging-port' is managed by Mimir for CDP isolation", false
	}
	if _ascii_eq_lower(name, "remote-debugging-pipe") {
		return "non-reserved Chrome flag", "flag '--remote-debugging-pipe' is managed by Mimir (CDP uses loopback WebSocket)", false
	}
	if _ascii_eq_lower(name, "remote-debugging-address") {
		return "non-reserved Chrome flag", "flag '--remote-debugging-address' is managed by Mimir (loopback 127.0.0.1 only)", false
	}
	if _ascii_eq_lower(name, "user-data-dir") {
		return "non-reserved Chrome flag", "flag '--user-data-dir' is managed by Mimir for isolated temporary profiles", false
	}
	if _ascii_eq_lower(name, "headless") {
		return "non-reserved Chrome flag", "flag '--headless' is managed by Mimir; configure [test.e2e].headless or pass --headed/--headless", false
	}
	return "", "", true
}

@(private = "file", require_results)
_validate_e2e_chrome_args :: proc(cfg: ^Config, val: ^toml.Value) -> ([]string, bool) {
	if val.kind != .Array {
		_emit_error(
			cfg,
			DIAG_X_CFG_TYPE_MISMATCH,
			val.span,
			"config.type_mismatch",
			"string[]",
			_toml_kind_name(val.kind),
			"test.e2e.chrome_args must be an array of Chrome CLI flags (e.g. [\"--use-gl=angle\", \"--use-angle=swiftshader\"])",
		)
		return nil, false
	}

	if len(val.array) == 0 {
		return nil, true
	}

	out, alloc_err := arena.alloc_slice(&cfg.arena, string, len(val.array))
	if alloc_err != nil {
		_emit_oom(cfg)
		return nil, false
	}

	all_ok := true
	valid_n := 0
	for &elem in val.array {
		if elem.kind != .String {
			all_ok = false
			_emit_error(
				cfg,
				DIAG_X_CFG_TYPE_MISMATCH,
				elem.span,
				"config.type_mismatch",
				"string",
				_toml_kind_name(elem.kind),
				"test.e2e.chrome_args elements must be strings",
			)
			continue
		}
		if expected, hint, ok := _validate_single_chrome_arg(elem.str_val); !ok {
			all_ok = false
			_emit_error(
				cfg,
				DIAG_X_CFG_VALUE_OUT_OF_RANGE,
				elem.span,
				"config.value_out_of_range",
				expected,
				elem.str_val,
				hint,
			)
			continue
		}
		out[valid_n] = elem.str_val
		valid_n += 1
	}

	if !all_ok {
		return nil, false
	}
	return out[:valid_n], true
}

@(private = "file", require_results)
_parse_viewport_dim :: proc "contextless" (s: string) -> (val: int, ok: bool) {
	if len(s) == 0 || len(s) > 5 || s[0] == '0' {
		return 0, false
	}
	v := 0
	for i in 0 ..< len(s) {
		c := s[i]
		if c < '0' || c > '9' {
			return 0, false
		}
		v = v * 10 + int(c - '0')
	}
	if v < 1 || v > 16384 {
		return 0, false
	}
	return v, true
}

@(private = "file", require_results)
_validate_viewport_spec :: proc "contextless" (s: string) -> bool {
	for preset in TEST_E2E_VIEWPORT_PRESETS {
		if s == preset {
			return true
		}
	}
	x_pos := -1
	for i in 0 ..< len(s) {
		if s[i] == 'x' {
			if x_pos >= 0 {
				return false
			}
			x_pos = i
		}
	}
	if x_pos <= 0 || x_pos + 1 >= len(s) {
		return false
	}
	_, w_ok := _parse_viewport_dim(s[:x_pos])
	_, h_ok := _parse_viewport_dim(s[x_pos + 1:])
	return w_ok && h_ok
}

@(private = "file", require_results)
_expect_e2e_viewport :: proc(cfg: ^Config, val: ^toml.Value) -> (string, bool) {
	VIEWPORT_EXPECTED :: `"desktop"|"laptop"|"tablet"|"mobile"|"<W>x<H>"`
	if val.kind != .String {
		_emit_error(
			cfg,
			DIAG_X_CFG_TYPE_MISMATCH,
			val.span,
			"config.type_mismatch",
			VIEWPORT_EXPECTED,
			_toml_kind_name(val.kind),
			`test.e2e.viewport must be a preset ("desktop", "laptop", "tablet", "mobile") or "<W>x<H>" (e.g. "1280x720")`,
		)
		return "", false
	}
	if _validate_viewport_spec(val.str_val) {
		return val.str_val, true
	}

	d := diag.Diagnostic{
		span      = val.span,
		source_id = CONFIG_SOURCE_ID,
		code      = DIAG_X_CFG_VALUE_OUT_OF_RANGE,
		severity  = .Error,
		tag       = "config.value_out_of_range",
		expected  = VIEWPORT_EXPECTED,
		found     = val.str_val,
	}
	if suggestion, ok := _closest_key(val.str_val, TEST_E2E_VIEWPORT_PRESETS[:]); ok {
		quoted, _ := arena.alloc_concat(&cfg.arena, `"`, suggestion, `"`)
		hint, _ := arena.alloc_concat(&cfg.arena, "Did you mean ", quoted, "?")
		d.hint = hint
		diag.diag_set_fix(&d, diag.Fix_Edit{
			span        = val.span,
			replacement = quoted,
		}, .Suggestion)
	} else {
		d.hint = `test.e2e.viewport must be "desktop", "laptop", "tablet", "mobile", or "<W>x<H>" (1..=16384)`
	}
	diag.bag_push(&cfg.diags, d)
	return "", false
}

@(private = "file", require_results)
_expect_e2e_testid_attr :: proc(cfg: ^Config, val: ^toml.Value) -> (string, bool) {
	if val.kind != .String {
		_emit_error(
			cfg,
			DIAG_X_CFG_TYPE_MISMATCH,
			val.span,
			"config.type_mismatch",
			"non-empty HTML attribute string",
			_toml_kind_name(val.kind),
			`test.e2e.testid_attr must be a non-empty HTML attribute name (e.g. "data-testid")`,
		)
		return "", false
	}
	s := val.str_val
	valid := len(s) > 0
	if valid {
		for i in 0 ..< len(s) {
			c := s[i]
			if c <= 0x20 || c == 0x7F || c == '/' || c == '\\' || c == '<' || c == '>' || c == '=' || c == '"' || c == '\'' || c == '[' || c == ']' {
				valid = false
				break
			}
		}
	}
	if !valid {
		_emit_error(
			cfg,
			DIAG_X_CFG_VALUE_OUT_OF_RANGE,
			val.span,
			"config.value_out_of_range",
			"non-empty HTML attribute name",
			s,
			`test.e2e.testid_attr must be a non-empty HTML attribute name without spaces, quotes, brackets, slashes, '<', '>', or '='`,
		)
		return "", false
	}
	return s, true
}

// --- Value & Glob Helpers ---

@(private = "file", require_results)
_expect_int_range :: proc(
	cfg: ^Config,
	val: ^toml.Value,
	min_v: i64,
	max_v: i64,
	field_label: string,
	type_expected: string,
	range_expected: string,
	range_hint: string,
) -> (
	int,
	bool,
) {
	if val.kind != .Integer {
		hint, _ := arena.alloc_concat(&cfg.arena, field_label, " must be an integer in ", range_expected)
		_emit_error(
			cfg,
			DIAG_X_CFG_TYPE_MISMATCH,
			val.span,
			"config.type_mismatch",
			type_expected,
			_toml_kind_name(val.kind),
			hint,
		)
		return 0, false
	}
	v := val.int_val
	if v < min_v || v > max_v {
		found_s := _format_i64_arena(cfg, v)
		_emit_error(
			cfg,
			DIAG_X_CFG_VALUE_OUT_OF_RANGE,
			val.span,
			"config.value_out_of_range",
			range_expected,
			found_s,
			range_hint,
		)
		return 0, false
	}
	return int(v), true
}

@(private = "file", require_results)
_expect_enum :: proc(
	cfg: ^Config,
	val: ^toml.Value,
	field_label: string,
	expected_union: string,
	candidates: []string,
) -> (
	int,
	bool,
) {
	if val.kind != .String {
		hint, _ := arena.alloc_concat(&cfg.arena, field_label, " must be one of ", expected_union)
		_emit_error(
			cfg,
			DIAG_X_CFG_TYPE_MISMATCH,
			val.span,
			"config.type_mismatch",
			expected_union,
			_toml_kind_name(val.kind),
			hint,
		)
		return -1, false
	}
	for cand, i in candidates {
		if val.str_val == cand {
			return i, true
		}
	}

	d := diag.Diagnostic{
		span      = val.span,
		source_id = CONFIG_SOURCE_ID,
		code      = DIAG_X_CFG_VALUE_OUT_OF_RANGE,
		severity  = .Error,
		tag       = "config.value_out_of_range",
		expected  = expected_union,
		found     = val.str_val,
	}

	if suggestion, ok := _closest_key(val.str_val, candidates); ok {
		quoted, _ := arena.alloc_concat(&cfg.arena, `"`, suggestion, `"`)
		hint, _ := arena.alloc_concat(&cfg.arena, "Did you mean ", quoted, "?")
		d.hint = hint
		diag.diag_set_fix(&d, diag.Fix_Edit{
			span        = val.span,
			replacement = quoted,
		}, .Suggestion)
	} else {
		hint, _ := arena.alloc_concat(&cfg.arena, field_label, " must be one of ", expected_union)
		d.hint = hint
	}

	diag.bag_push(&cfg.diags, d)
	return -1, false
}

@(private = "file", require_results)
_expect_bool :: proc(cfg: ^Config, val: ^toml.Value, field_label: string) -> (bool, bool) {
	if val.kind != .Bool {
		hint, _ := arena.alloc_concat(&cfg.arena, field_label, " must be a boolean")
		_emit_error(
			cfg,
			DIAG_X_CFG_TYPE_MISMATCH,
			val.span,
			"config.type_mismatch",
			"bool",
			_toml_kind_name(val.kind),
			hint,
		)
		return false, false
	}
	return val.bool_val, true
}

@(private = "file", require_results)
_validate_glob_array :: proc(
	cfg: ^Config,
	val: ^toml.Value,
	non_empty: bool,
	empty_hint: string = "override rule requires at least one file glob",
	empty_tag: string = "config.invalid_override",
) -> (
	[]string,
	bool,
) {
	if val.kind != .Array {
		_emit_error(
			cfg,
			DIAG_X_CFG_TYPE_MISMATCH,
			val.span,
			"config.type_mismatch",
			"glob[]",
			_toml_kind_name(val.kind),
			"expected array of glob strings",
		)
		return nil, false
	}

	if non_empty && len(val.array) == 0 {
		_emit_error(
			cfg,
			DIAG_X_CFG_INVALID_OVERRIDE,
			val.span,
			empty_tag,
			"non-empty glob[]",
			"[]",
			empty_hint,
		)
		return nil, false
	}

	if len(val.array) == 0 {
		return nil, true
	}

	out, alloc_err := arena.alloc_slice(&cfg.arena, string, len(val.array))
	if alloc_err != nil {
		_emit_oom(cfg)
		return nil, false
	}

	all_ok := true
	for &elem, i in val.array {
		if elem.kind != .String {
			all_ok = false
			_emit_error(
				cfg,
				DIAG_X_CFG_TYPE_MISMATCH,
				elem.span,
				"config.type_mismatch",
				"string (glob)",
				_toml_kind_name(elem.kind),
				"glob array elements must be strings",
			)
			continue
		}
		if glob_ok, reason := _validate_glob_syntax(elem.str_val); !glob_ok {
			all_ok = false
			_emit_error(
				cfg,
				DIAG_X_CFG_INVALID_GLOB,
				elem.span,
				"config.invalid_glob",
				"valid glob pattern",
				elem.str_val,
				reason,
			)
			continue
		}
		out[i] = elem.str_val
	}

	return out, all_ok
}

// Self-contained lightweight glob syntax validator (keeps packages/config decoupled from packages/workspace).
// Checks: non-empty, no NUL bytes, no dangling escape, balanced [...], valid char ranges (a-z, not z-a),
// balanced {...} with max brace nesting depth 4.
@(private, require_results)
_validate_glob_syntax :: proc "contextless" (pattern: string) -> (ok: bool, reason: string) {
	n := len(pattern)
	if n == 0 {
		return false, "empty glob pattern"
	}

	brace_depth := 0
	in_class := false
	class_count := 0
	has_prev := false
	expect_range_end := false
	prev_char: u8 = 0

	i := 0
	for i < n {
		c := pattern[i]
		if c == 0 {
			return false, "NUL byte in glob pattern"
		}

		if in_class {
			if c == ']' && class_count == 0 {
				return false, "empty character class '[]'"
			}
			if c == ']' {
				in_class = false
				class_count = 0
				has_prev = false
				expect_range_end = false
				i += 1
				continue
			}
			if class_count == 0 && !has_prev && (c == '!' || c == '^') {
				// Leading negation inside character class does not count as a member char.
				i += 1
				continue
			}

			ch := c
			is_escaped := false
			if c == '\\' {
				if i + 1 >= n {
					return false, "dangling escape '\\'"
				}
				i += 1
				ch = pattern[i]
				if ch == 0 {
					return false, "NUL byte in glob pattern"
				}
				is_escaped = true
			}

			if !is_escaped && ch == '-' && has_prev && !expect_range_end {
				expect_range_end = true
				i += 1
				continue
			}

			if expect_range_end {
				if prev_char > ch {
					return false, "invalid character range in '[...]'"
				}
				expect_range_end = false
				has_prev = false
				class_count += 1
				i += 1
				continue
			}

			prev_char = ch
			has_prev = true
			class_count += 1
			i += 1
			continue
		}

		switch c {
		case '\\':
			if i + 1 >= n {
				return false, "dangling escape '\\'"
			}
			i += 1
			if pattern[i] == 0 {
				return false, "NUL byte in glob pattern"
			}
		case '[':
			in_class = true
			class_count = 0
			has_prev = false
			expect_range_end = false
		case ']':
			return false, "unmatched ']'"
		case '{':
			brace_depth += 1
			if brace_depth > MAX_GLOB_BRACE_DEPTH {
				return false, "brace nesting exceeds max depth 4"
			}
		case '}':
			if brace_depth == 0 {
				return false, "unmatched '}'"
			}
			brace_depth -= 1
		}
		i += 1
	}

	if in_class {
		return false, "unclosed character class '['"
	}
	if brace_depth != 0 {
		return false, "unclosed brace '{'"
	}
	return true, ""
}

// --- Bounded Levenshtein Key Suggestion (0-alloc stack DP) ---

@(private = "file", require_results)
_ascii_lower :: #force_inline proc "contextless" (b: u8) -> u8 {
	if b >= 'A' && b <= 'Z' {
		return b + ('a' - 'A')
	}
	return b
}

@(private = "file", require_results)
_levenshtein :: proc "contextless" (a, b: string, case_insensitive: bool) -> int {
	na := len(a)
	nb := len(b)
	if na > MAX_SUGGESTION_KEY_LEN || nb > MAX_SUGGESTION_KEY_LEN {
		return MAX_SUGGESTION_DIST + 1
	}

	prev: [MAX_SUGGESTION_KEY_LEN + 1]u8 = ---
	curr: [MAX_SUGGESTION_KEY_LEN + 1]u8 = ---

	for j in 0 ..= nb {
		prev[j] = u8(j)
	}

	for i in 1 ..= na {
		curr[0] = u8(i)
		ca := _ascii_lower(a[i - 1]) if case_insensitive else a[i - 1]
		for j in 1 ..= nb {
			cb := _ascii_lower(b[j - 1]) if case_insensitive else b[j - 1]
			cost: u8 = 0 if ca == cb else 1
			del_cost := prev[j] + 1
			ins_cost := curr[j - 1] + 1
			sub_cost := prev[j - 1] + cost
			m := del_cost
			if ins_cost < m {
				m = ins_cost
			}
			if sub_cost < m {
				m = sub_cost
			}
			curr[j] = m
		}
		for j in 0 ..= nb {
			prev[j] = curr[j]
		}
	}

	return int(prev[nb])
}

// Find closest valid key within Levenshtein distance <= 2 (case-insensitive primary, exact-case tiebreak).
@(private, require_results)
_closest_key :: proc "contextless" (needle: string, candidates: []string) -> (best: string, ok: bool) {
	if len(needle) == 0 || len(needle) > MAX_SUGGESTION_KEY_LEN {
		return "", false
	}

	best_ci := MAX_SUGGESTION_DIST + 1
	best_cs := MAX_SUGGESTION_KEY_LEN + 1

	for cand in candidates {
		if len(cand) == 0 || len(cand) > MAX_SUGGESTION_KEY_LEN {
			continue
		}
		diff := len(needle) - len(cand)
		if diff < 0 {
			diff = -diff
		}
		if diff > MAX_SUGGESTION_DIST {
			continue
		}

		ci := _levenshtein(needle, cand, case_insensitive = true)
		if ci > MAX_SUGGESTION_DIST {
			continue
		}
		cs := _levenshtein(needle, cand, case_insensitive = false)
		if ci < best_ci || (ci == best_ci && cs < best_cs) {
			best_ci = ci
			best_cs = cs
			best = cand
			ok = true
		}
	}
	return best, ok
}

// --- Diagnostic Emission Helpers ---

@(private = "file", require_results)
_table_anchor_span :: #force_inline proc "contextless" (tbl: ^toml.Table) -> sp.Span {
	if !sp.is_none(tbl.header_span) {
		return tbl.header_span
	}
	return tbl.span
}

@(private = "file", require_results)
_toml_kind_name :: proc "contextless" (kind: toml.Value_Kind) -> string {
	switch kind {
	case .String:
		return "string"
	case .Integer:
		return "int"
	case .Float:
		return "float"
	case .Bool:
		return "bool"
	case .Offset_Date_Time, .Local_Date_Time, .Local_Date, .Local_Time:
		return "datetime"
	case .Array:
		return "array"
	case .Table:
		return "table"
	}
	return "unknown"
}

@(private = "file", require_results)
_format_i64_arena :: proc(cfg: ^Config, v: i64) -> string {
	buf: [24]u8 = ---
	s := strconv.write_int(buf[:], v, 10)
	cloned, err := arena.alloc_string(&cfg.arena, s)
	if err != nil {
		return ""
	}
	return cloned
}

@(private = "file")
_emit_error :: proc(
	cfg: ^Config,
	code: diag.Diag_Code,
	span: sp.Span,
	tag: string,
	expected: string,
	found: string,
	hint: string,
	flags: diag.Diag_Flags = {},
) {
	diag.bag_push(&cfg.diags, diag.Diagnostic{
		span      = span,
		source_id = CONFIG_SOURCE_ID,
		code      = code,
		severity  = .Error,
		flags     = flags,
		tag       = tag,
		expected  = expected,
		found     = found,
		hint      = hint,
	})
}

@(private = "file")
_emit_missing_key :: proc(cfg: ^Config, span: sp.Span, key: string, section: string) {
	found, _ := arena.alloc_concat(&cfg.arena, "missing in [", section, "]")
	hint, _ := arena.alloc_concat(&cfg.arena, "add required key '", key, "' to [", section, "]")
	_emit_error(cfg, DIAG_X_CFG_MISSING_KEY, span, "config.missing_key", key, found, hint)
}

@(private = "file")
_emit_unknown_key :: proc(
	cfg: ^Config,
	code: diag.Diag_Code,
	key_span: sp.Span,
	tag: string,
	expected: string,
	found: string,
	candidates: []string,
) {
	d := diag.Diagnostic{
		span      = key_span,
		source_id = CONFIG_SOURCE_ID,
		code      = code,
		severity  = .Error,
		tag       = tag,
		expected  = expected,
		found     = found,
	}

	if suggestion, ok := _closest_key(found, candidates); ok {
		hint, _ := arena.alloc_concat(&cfg.arena, "Did you mean \"", suggestion, "\"?")
		d.hint = hint
		diag.diag_set_fix(&d, diag.Fix_Edit{
			span        = key_span,
			replacement = suggestion,
		}, .Suggestion)
	}

	diag.bag_push(&cfg.diags, d)
}

@(private = "file")
_emit_oom :: proc(cfg: ^Config) {
	_emit_error(
		cfg,
		diag.DIAG_X_ENGINE_OOM,
		sp.SPAN_EMPTY,
		"config.oom",
		"",
		"",
		"out of memory while parsing mimir.toml",
		{.Fatal},
	)
}
