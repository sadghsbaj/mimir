#+vet explicit-allocators
package mimir_config

import "core:io"
import "core:strconv"

// Schema value kind for declarative mimir.toml field validation and documentation.
Field_Type :: enum u8 {
	Bool         = 0,
	Int          = 1,
	String       = 2,
	String_Array = 3,
	Glob_Array   = 4,
	Enum         = 5,
	Table        = 6,
}

// Declarative schema specification for a single field inside a mimir.toml section.
Field_Spec :: struct {
	name:              string,
	desc:              string,
	allowed:           []string,
	sub_fields:        []Field_Spec, // non-empty for fixed-schema nested tables (e.g. [test.mutate])
	sub_section:       string,       // canonical dotted section path (e.g. "test.mutate")
	min_val:           i64,
	max_val:           i64,
	kind:              Field_Type,
	required:          bool,
	allow_in_override: bool,
	has_range:         bool,
	non_empty:         bool,
}

// Declarative schema specification for a top-level mimir.toml section.
Section_Spec :: struct {
	name:              string,
	desc:              string,
	fields:            []Field_Spec,
	required:          bool,
	allow_in_override: bool,
}

@(private = "file")
@(rodata)
WORKSPACE_FIELDS := [5]Field_Spec{
	{
		name     = "include",
		kind     = .Glob_Array,
		required = true,
		desc     = "glob patterns of workspace files to include",
	},
	{
		name     = "ignore",
		kind     = .Glob_Array,
		required = true,
		desc     = "glob patterns of paths to exclude",
	},
	{
		name     = "cache_dir",
		kind     = .String,
		required = false,
		desc     = `cache dir (def ".mimir/cache")`,
	},
	{
		name     = "respect_gitignore",
		kind     = .Bool,
		required = true,
		desc     = "honor .gitignore rules during discovery",
	},
	{
		name      = "threads",
		kind      = .Int,
		required  = true,
		has_range = true,
		min_val   = 0,
		max_val   = MAX_THREADS,
		desc      = "worker threads (0 = auto)",
	},
}

@(private = "file")
@(rodata)
CHECK_FIELDS := [7]Field_Spec{
	{
		name     = "tsconfig",
		kind     = .String,
		required = true,
		desc     = "path to tsconfig.json relative to project root",
	},
	{
		name     = "lib_dir",
		kind     = .String,
		required = false,
		desc     = "optional custom TS lib.*.d.ts directory",
	},
	{
		name              = "svelte",
		kind              = .Bool,
		required          = true,
		allow_in_override = true,
		desc              = "enable Svelte component checking",
	},
	{
		name              = "astro",
		kind              = .Bool,
		required          = true,
		allow_in_override = true,
		desc              = "enable Astro component checking",
	},
	{
		name              = "jsx",
		kind              = .Bool,
		required          = true,
		allow_in_override = true,
		desc              = "enable JSX/TSX checking",
	},
	{
		name              = "skip_lib_check",
		kind              = .Bool,
		required          = true,
		allow_in_override = true,
		desc              = "skip type checking of .d.ts declaration files",
	},
	{
		name              = "warnings_as_errors",
		kind              = .Bool,
		required          = true,
		allow_in_override = true,
		desc              = "treat warnings as hard errors",
	},
}

@(private = "package")
@(rodata)
FMT_INDENT_STYLE_VALUES := [2]string{"space", "tab"}

@(private = "package")
@(rodata)
FMT_QUOTES_VALUES := [2]string{"double", "single"}

@(private = "package")
@(rodata)
FMT_SEMICOLONS_VALUES := [2]string{"always", "as_needed"}

@(private = "package")
@(rodata)
FMT_TRAILING_COMMAS_VALUES := [2]string{"all", "none"}

@(private = "package")
@(rodata)
FMT_HTML_WHITESPACE_VALUES := [3]string{"css", "strict", "ignore"}

@(private = "file")
FMT_FIELDS := [9]Field_Spec{
	{
		name              = "line_width",
		kind              = .Int,
		required          = true,
		allow_in_override = true,
		has_range         = true,
		min_val           = FMT_LINE_WIDTH_MIN,
		max_val           = FMT_LINE_WIDTH_MAX,
		desc              = "maximum line width before wrapping",
	},
	{
		name              = "indent_style",
		kind              = .Enum,
		required          = true,
		allow_in_override = true,
		allowed           = FMT_INDENT_STYLE_VALUES[:],
		desc              = "indentation character style",
	},
	{
		name              = "indent_width",
		kind              = .Int,
		required          = true,
		allow_in_override = true,
		has_range         = true,
		min_val           = FMT_INDENT_WIDTH_MIN,
		max_val           = FMT_INDENT_WIDTH_MAX,
		desc              = "spaces per indent level (or tab display width)",
	},
	{
		name              = "quotes",
		kind              = .Enum,
		required          = true,
		allow_in_override = true,
		allowed           = FMT_QUOTES_VALUES[:],
		desc              = "preferred string quote style",
	},
	{
		name              = "semicolons",
		kind              = .Enum,
		required          = true,
		allow_in_override = true,
		allowed           = FMT_SEMICOLONS_VALUES[:],
		desc              = "JS/TS statement semicolon policy",
	},
	{
		name              = "trailing_commas",
		kind              = .Enum,
		required          = true,
		allow_in_override = true,
		allowed           = FMT_TRAILING_COMMAS_VALUES[:],
		desc              = "multi-line trailing comma policy",
	},
	{
		name              = "html_whitespace",
		kind              = .Enum,
		required          = true,
		allow_in_override = true,
		allowed           = FMT_HTML_WHITESPACE_VALUES[:],
		desc              = "HTML/Svelte/Astro whitespace sensitivity mode",
	},
	{
		name              = "import_order",
		kind              = .String,
		required          = true,
		allow_in_override = true,
		desc              = `relative .toml path or "" to disable`,
	},
	{
		name              = "css_order",
		kind              = .String,
		required          = true,
		allow_in_override = true,
		desc              = `relative .toml path or "" to disable`,
	},
}

@(private = "package")
@(rodata)
LINT_RULE_SEVERITY_VALUES := [3]string{"off", "warn", "error"}

@(private = "file")
LINT_FIELDS := [8]Field_Spec{
	{
		name              = "type_aware",
		kind              = .Bool,
		required          = true,
		allow_in_override = true,
		desc              = "enable type-aware lint rules",
	},
	{
		name              = "typos",
		kind              = .Bool,
		required          = true,
		allow_in_override = true,
		desc              = "enable identifier/comment typo checking",
	},
	{
		name     = "unused",
		kind     = .Bool,
		required = true,
		desc     = "enable project-wide unused export/file analysis",
	},
	{
		name     = "entry_points",
		kind     = .Glob_Array,
		required = true,
		desc     = "entry-point globs exempt from unused analysis",
	},
	{
		name     = "ignore_words",
		kind     = .String_Array,
		required = true,
		desc     = "words excluded from typo checking",
	},
	{
		name     = "plugins",
		kind     = .String_Array,
		required = true,
		desc     = "relative .odin custom lint plugin paths",
	},
	{
		name              = "warnings_as_errors",
		kind              = .Bool,
		required          = true,
		allow_in_override = true,
		desc              = "treat lint warnings as hard errors",
	},
	{
		name              = "rules",
		kind              = .Table,
		required          = false,
		allow_in_override = true,
		allowed           = LINT_RULE_SEVERITY_VALUES[:],
		desc              = "per-rule severity overrides ([lint.rules])",
	},
}

@(private = "file")
@(rodata)
MAP_FIELDS := [4]Field_Spec{
	{
		name     = "include_locals",
		kind     = .Bool,
		required = false,
		desc     = "index block-local vars (default false)",
	},
	{
		name      = "max_file_size",
		kind      = .Int,
		required  = false,
		has_range = true,
		min_val   = MIN_MAP_MAX_FILE_SIZE,
		max_val   = MAX_MAP_MAX_FILE_SIZE,
		desc      = "max file bytes (default 4194304)",
	},
	{
		name     = "test_patterns",
		kind     = .Glob_Array,
		required = false,
		desc     = "test file globs (default test/spec/__tests__)",
	},
	{
		name     = "entry_points",
		kind     = .Glob_Array,
		required = false,
		desc     = "entry-point globs (default [])",
	},
}

@(private = "package")
@(rodata)
TEST_RUNNER_VALUES := [4]string{"auto", "vitest", "node", "custom"}

@(private = "package")
@(rodata)
TEST_COVERAGE_PROVIDER_VALUES := [4]string{"auto", "v8", "istanbul", "mimir-v8"}

@(private = "package")
@(rodata)
TEST_MUTATOR_GROUP_VALUES := [18]string{
	"all",
	"arithmetic",
	"equality",
	"logical",
	"conditional",
	"boolean",
	"block",
	"string",
	"array",
	"object",
	"optional_chain",
	"method_expr",
	"assignment",
	"update",
	"regex",
	"arrow",
	"unary",
	"bitwise",
}

@(private = "package")
@(rodata)
TEST_FUZZ_LOADER_VALUES := [4]string{"auto", "native", "tsx", "esbuild"}

@(private = "package")
@(rodata)
TEST_E2E_NO_SANDBOX_VALUES := [3]string{"auto", "always", "never"}

@(private = "package")
@(rodata)
TEST_E2E_VIEWPORT_PRESETS := [4]string{"desktop", "laptop", "tablet", "mobile"}

@(private = "file")
TEST_MUTATE_FIELDS := [10]Field_Spec{
	{
		name     = "include",
		kind     = .Glob_Array,
		required = false,
		desc     = `source globs to mutate (default ["src/**"])`,
	},
	{
		name     = "exclude",
		kind     = .Glob_Array,
		required = false,
		desc     = "excluded globs (default tests/d.ts/config)",
	},
	{
		name      = "mutators",
		kind      = .String_Array,
		required  = false,
		non_empty = true,
		allowed   = TEST_MUTATOR_GROUP_VALUES[:],
		desc      = `mutator groups: all|arithmetic|equality|logical|conditional|boolean|block|string|array|object|optional_chain|method_expr|assignment|update|regex|arrow|unary|bitwise (prefix '!' to exclude; default ["all"])`,
	},
	{
		name      = "budget",
		kind      = .Int,
		required  = false,
		has_range = true,
		min_val   = MIN_TEST_MUTATE_BUDGET,
		max_val   = MAX_TEST_MUTATE_BUDGET,
		desc      = "max mutants to test (0 = unlimited)",
	},
	{
		name      = "timeout_ms",
		kind      = .Int,
		required  = false,
		has_range = true,
		min_val   = MIN_TEST_MUTATE_TIMEOUT_MS,
		max_val   = MAX_TEST_MUTATE_TIMEOUT_MS,
		desc      = "per-mutant base timeout ms (default 5000)",
	},
	{
		name      = "timeout_factor",
		kind      = .Int,
		required  = false,
		has_range = true,
		min_val   = MIN_TEST_MUTATE_TIMEOUT_FACTOR,
		max_val   = MAX_TEST_MUTATE_TIMEOUT_FACTOR,
		desc      = "timeout multiplier over dry run (default 3)",
	},
	{
		name      = "workers",
		kind      = .Int,
		required  = false,
		has_range = true,
		min_val   = MIN_TEST_MUTATE_WORKERS,
		max_val   = MAX_TEST_MUTATE_WORKERS,
		desc      = "mutation worker count (0 = auto)",
	},
	{
		name     = "type_check",
		kind     = .Bool,
		required = false,
		desc     = "filter type-invalid mutants (default true)",
	},
	{
		name     = "cache",
		kind     = .Bool,
		required = false,
		desc     = "enable incremental mutation cache (default true)",
	},
	{
		name      = "dry_run_timeout_ms",
		kind      = .Int,
		required  = false,
		has_range = true,
		min_val   = MIN_TEST_MUTATE_DRY_RUN_TIMEOUT_MS,
		max_val   = MAX_TEST_MUTATE_DRY_RUN_TIMEOUT_MS,
		desc      = "baseline dry-run timeout ms (default 60000)",
	},
}

@(private = "file")
TEST_FUZZ_FIELDS := [7]Field_Spec{
	{
		name     = "patterns",
		kind     = .Glob_Array,
		required = false,
		desc     = `fuzz/prop file globs (default ["**/*.fuzz.*", "**/*.prop.*"])`,
	},
	{
		name      = "default_time_ms",
		kind      = .Int,
		required  = false,
		has_range = true,
		min_val   = MIN_TEST_FUZZ_TIME_MS,
		max_val   = MAX_TEST_FUZZ_TIME_MS,
		desc      = "default fuzz duration ms (default 5000)",
	},
	{
		name      = "default_runs",
		kind      = .Int,
		required  = false,
		has_range = true,
		min_val   = MIN_TEST_FUZZ_RUNS,
		max_val   = MAX_TEST_FUZZ_RUNS,
		desc      = "default max runs per target (default 5000)",
	},
	{
		name      = "timeout_ms",
		kind      = .Int,
		required  = false,
		has_range = true,
		min_val   = MIN_TEST_FUZZ_TIMEOUT_MS,
		max_val   = MAX_TEST_FUZZ_TIMEOUT_MS,
		desc      = "per-input hang limit ms (default 250)",
	},
	{
		name      = "allow_throws",
		kind      = .String,
		required  = false,
		non_empty = true,
		desc      = `"custom"|"none"|"error"|"all" or CSV error classes (default "custom")`,
	},
	{
		name     = "loader",
		kind     = .Enum,
		required = false,
		allowed  = TEST_FUZZ_LOADER_VALUES[:],
		desc     = `TS/JS module loader (default "auto")`,
	},
	{
		name     = "stub_assets",
		kind     = .Bool,
		required = false,
		desc     = "stub CSS/asset imports during fuzzing (default false)",
	},
}

@(private = "file")
TEST_E2E_FIELDS := [25]Field_Spec{
	{
		name      = "dir",
		kind      = .String,
		required  = false,
		non_empty = true,
		desc      = `E2E spec dir (def "tests/e2e")`,
	},
	{
		name     = "pattern",
		kind     = .Glob_Array,
		required = false,
		desc     = `spec globs (def *.e2e.toml)`,
	},
	{
		name      = "url",
		kind      = .String,
		required  = false,
		non_empty = true,
		desc      = `URL|"auto"|...:{port} (def "http://127.0.0.1:5173")`,
	},
	{
		name     = "start_command",
		kind     = .String_Array,
		required = false,
		desc     = "server argv (def [])",
	},
	{
		name      = "ready_path",
		kind      = .String,
		required  = false,
		non_empty = true,
		desc      = `ready path (def "/")`,
	},
	{
		name     = "ready_contains",
		kind     = .String,
		required = false,
		desc     = `ready body substr (def "")`,
	},
	{
		name     = "ready_url_pattern",
		kind     = .String,
		required = false,
		desc     = `server URL regex (def "")`,
	},
	{
		name      = "ready_timeout_ms",
		kind      = .Int,
		required  = false,
		has_range = true,
		min_val   = MIN_TEST_E2E_READY_TIMEOUT_MS,
		max_val   = MAX_TEST_E2E_READY_TIMEOUT_MS,
		desc      = "ready wait ms (def 30000)",
	},
	{
		name     = "reuse_existing_server",
		kind     = .Bool,
		required = false,
		desc     = "reuse server (def false)",
	},
	{
		name     = "browser",
		kind     = .String,
		required = false,
		desc     = `Chrome path (def ""=auto)`,
	},
	{
		name     = "headless",
		kind     = .Bool,
		required = false,
		desc     = "headless (def true)",
	},
	{
		name     = "no_sandbox",
		kind     = .Enum,
		required = false,
		allowed  = TEST_E2E_NO_SANDBOX_VALUES[:],
		desc     = `sandbox (def "auto")`,
	},
	{
		name      = "viewport",
		kind      = .String,
		required  = false,
		non_empty = true,
		desc      = `preset|WxH (def "1280x720")`,
	},
	{
		name      = "testid_attr",
		kind      = .String,
		required  = false,
		non_empty = true,
		desc      = `test ID attr (def "data-testid")`,
	},
	{
		name      = "action_timeout_ms",
		kind      = .Int,
		required  = false,
		has_range = true,
		min_val   = MIN_TEST_E2E_ACTION_TIMEOUT_MS,
		max_val   = MAX_TEST_E2E_ACTION_TIMEOUT_MS,
		desc      = "action ms (def 5000)",
	},
	{
		name      = "expect_timeout_ms",
		kind      = .Int,
		required  = false,
		has_range = true,
		min_val   = MIN_TEST_E2E_EXPECT_TIMEOUT_MS,
		max_val   = MAX_TEST_E2E_EXPECT_TIMEOUT_MS,
		desc      = "expect ms (def 5000)",
	},
	{
		name      = "navigation_timeout_ms",
		kind      = .Int,
		required  = false,
		has_range = true,
		min_val   = MIN_TEST_E2E_NAVIGATION_TIMEOUT_MS,
		max_val   = MAX_TEST_E2E_NAVIGATION_TIMEOUT_MS,
		desc      = "nav ms (def 30000)",
	},
	{
		name      = "launch_timeout_ms",
		kind      = .Int,
		required  = false,
		has_range = true,
		min_val   = MIN_TEST_E2E_LAUNCH_TIMEOUT_MS,
		max_val   = MAX_TEST_E2E_LAUNCH_TIMEOUT_MS,
		desc      = "launch ms (def 15000)",
	},
	{
		name     = "fail_on_console_error",
		kind     = .Bool,
		required = false,
		desc     = "fail console.error (def true)",
	},
	{
		name     = "fail_on_network_error",
		kind     = .Bool,
		required = false,
		desc     = "fail 4xx/5xx HTTP (def false)",
	},
	{
		name     = "ignore_console_errors",
		kind     = .String_Array,
		required = false,
		desc     = "ignored console pats (def [])",
	},
	{
		name     = "ignore_network_urls",
		kind     = .String_Array,
		required = false,
		desc     = "ignored network pats (def [])",
	},
	{
		name     = "screenshot_on_failure",
		kind     = .Bool,
		required = false,
		desc     = "screenshot on failure (def true)",
	},
	{
		name      = "max_runs",
		kind      = .Int,
		required  = false,
		has_range = true,
		min_val   = MIN_TEST_E2E_MAX_RUNS,
		max_val   = MAX_TEST_E2E_MAX_RUNS,
		desc      = "retained E2E runs (def 20)",
	},
	{
		name      = "idle_timeout_s",
		kind      = .Int,
		required  = false,
		has_range = true,
		min_val   = MIN_TEST_E2E_IDLE_TIMEOUT_S,
		max_val   = MAX_TEST_E2E_IDLE_TIMEOUT_S,
		desc      = "daemon idle timeout s (def 900)",
	},
}

@(private = "file")
TEST_FIELDS := [9]Field_Spec{
	{
		name     = "runner",
		kind     = .Enum,
		required = false,
		allowed  = TEST_RUNNER_VALUES[:],
		desc     = `test runner (default "auto")`,
	},
	{
		name     = "runner_cmd",
		kind     = .String_Array,
		required = false,
		desc     = `custom runner argv (required non-empty if runner="custom")`,
	},
	{
		name     = "test_patterns",
		kind     = .Glob_Array,
		required = false,
		desc     = "test file globs (default test/spec/__tests__)",
	},
	{
		name      = "timeout_ms",
		kind      = .Int,
		required  = false,
		has_range = true,
		min_val   = MIN_TEST_TIMEOUT_MS,
		max_val   = MAX_TEST_TIMEOUT_MS,
		desc      = "test execution timeout ms (default 30000)",
	},
	{
		name     = "coverage_provider",
		kind     = .Enum,
		required = false,
		allowed  = TEST_COVERAGE_PROVIDER_VALUES[:],
		desc     = `coverage provider (default "mimir-v8")`,
	},
	{
		name     = "setup_files",
		kind     = .String_Array,
		required = false,
		desc     = "relative test setup file paths (default [])",
	},
	{
		name        = "mutate",
		kind        = .Table,
		required    = false,
		sub_fields  = TEST_MUTATE_FIELDS[:],
		sub_section = "test.mutate",
		desc        = "AST mutation testing",
	},
	{
		name        = "fuzz",
		kind        = .Table,
		required    = false,
		sub_fields  = TEST_FUZZ_FIELDS[:],
		sub_section = "test.fuzz",
		desc        = "Property and fuzz testing",
	},
	{
		name        = "e2e",
		kind        = .Table,
		required    = false,
		sub_fields  = TEST_E2E_FIELDS[:],
		sub_section = "test.e2e",
		desc        = "Native Chrome-CDP E2E testing",
	},
}

// Single Source of Truth for registered mimir.toml sections.
// Future tool sections (e.g. "build") register here.
REGISTERED_SECTIONS := [6]Section_Spec{
	{
		name              = "workspace",
		required          = true,
		allow_in_override = false,
		desc              = "Workspace discovery and execution",
		fields            = WORKSPACE_FIELDS[:],
	},
	{
		name              = "check",
		required          = false,
		allow_in_override = true,
		desc              = "TypeScript and framework typechecker",
		fields            = CHECK_FIELDS[:],
	},
	{
		name              = "fmt",
		required          = false,
		allow_in_override = true,
		desc              = "Multi-language code formatter",
		fields            = FMT_FIELDS[:],
	},
	{
		name              = "lint",
		required          = false,
		allow_in_override = true,
		desc              = "Strict-by-default multi-language linter",
		fields            = LINT_FIELDS[:],
	},
	{
		name              = "map",
		required          = false,
		allow_in_override = false,
		desc              = "Codebase symbol and dependency map index",
		fields            = MAP_FIELDS[:],
	},
	{
		name              = "test",
		required          = false,
		allow_in_override = false,
		desc              = "Test runner, coverage, mutation, fuzzing, and native CDP E2E",
		fields            = TEST_FIELDS[:],
	},
}

// Look up a registered section specification by exact name.
@(require_results)
find_section_spec :: proc "contextless" (name: string) -> (^Section_Spec, bool) {
	for i in 0 ..< len(REGISTERED_SECTIONS) {
		if REGISTERED_SECTIONS[i].name == name {
			return &REGISTERED_SECTIONS[i], true
		}
	}
	return nil, false
}

// Look up a fixed-schema nested subtable field by exact dotted section path (e.g. "test.e2e").
@(require_results)
find_subtable_spec :: proc "contextless" (dotted_name: string) -> (^Field_Spec, bool) {
	for i in 0 ..< len(REGISTERED_SECTIONS) {
		if found_field, ok := _find_subtable_in_fields(REGISTERED_SECTIONS[i].fields, dotted_name); ok {
			return found_field, true
		}
	}
	return nil, false
}

@(private = "file", require_results)
_find_subtable_in_fields :: proc "contextless" (fields: []Field_Spec, dotted_name: string) -> (^Field_Spec, bool) {
	for i in 0 ..< len(fields) {
		f := &fields[i]
		if f.kind != .Table || len(f.sub_fields) == 0 {
			continue
		}
		if f.sub_section == dotted_name {
			return f, true
		}
		if nested, ok := _find_subtable_in_fields(f.sub_fields, dotted_name); ok {
			return nested, true
		}
	}
	return nil, false
}

// Return the canonical compact type name for a Field_Type.
@(require_results)
field_type_name :: proc "contextless" (kind: Field_Type) -> string {
	switch kind {
	case .Bool:
		return "bool"
	case .Int:
		return "int"
	case .String:
		return "string"
	case .String_Array:
		return "string[]"
	case .Glob_Array:
		return "glob[]"
	case .Enum:
		return "enum"
	case .Table:
		return "table"
	}
	return "unknown"
}

// Write compact, deterministic AI-first mimir.toml schema to w.
// If section_filter != "" and does not match a registered section, fixed subtable (e.g. "test.e2e"),
// "overrides", or "boundaries", writes nothing and returns (false, .None).
@(require_results)
write_schema :: proc(w: io.Writer, section_filter: string = "") -> (ok: bool, io_err: io.Error) {
	if section_filter != "" {
		if section_filter == "overrides" {
			err := _write_overrides_schema(w)
			return true, err
		}
		if section_filter == "boundaries" {
			err := _write_boundaries_schema(w)
			return true, err
		}
		if spec, found := find_section_spec(section_filter); found {
			err := _write_section_schema(w, spec)
			return true, err
		}
		if sub_spec, sub_found := find_subtable_spec(section_filter); sub_found {
			err := _write_subtable_schema(w, sub_spec)
			return true, err
		}
		return false, .None
	}

	if err := _write_str(w, "# mimir.toml schema (strict; no runtime defaults)\n"); err != .None {
		return true, err
	}

	for i in 0 ..< len(REGISTERED_SECTIONS) {
		if i > 0 {
			if err := _write_str(w, "\n"); err != .None {
				return true, err
			}
		}
		if err := _write_section_schema(w, &REGISTERED_SECTIONS[i]); err != .None {
			return true, err
		}
	}

	if err := _write_str(w, "\n"); err != .None {
		return true, err
	}
	if err := _write_overrides_schema(w); err != .None {
		return true, err
	}
	if err := _write_str(w, "\n"); err != .None {
		return true, err
	}
	if err := _write_boundaries_schema(w); err != .None {
		return true, err
	}
	return true, .None
}

// --- Internal schema writers (zero heap allocations) ---

@(private = "file", require_results)
_write_str :: #force_inline proc(w: io.Writer, s: string) -> io.Error {
	_, err := io.write_string(w, s)
	return err
}

@(private = "file", require_results)
_write_i64 :: proc(w: io.Writer, v: i64) -> io.Error {
	buf: [24]u8 = ---
	s := strconv.write_int(buf[:], v, 10)
	return _write_str(w, s)
}

@(private = "file", require_results)
_write_field_schema :: proc(w: io.Writer, f: ^Field_Spec) -> io.Error {
	_write_str(w, "  ") or_return
	_write_str(w, f.name) or_return
	_write_str(w, ": ") or_return
	if f.kind == .Enum && len(f.allowed) > 0 {
		for val, idx in f.allowed {
			if idx > 0 {
				_write_str(w, "|") or_return
			}
			_write_str(w, "\"") or_return
			_write_str(w, val) or_return
			_write_str(w, "\"") or_return
		}
	} else if f.kind == .Table && len(f.allowed) > 0 {
		_write_str(w, "table<string, ") or_return
		for val, idx in f.allowed {
			if idx > 0 {
				_write_str(w, "|") or_return
			}
			_write_str(w, "\"") or_return
			_write_str(w, val) or_return
			_write_str(w, "\"") or_return
		}
		_write_str(w, ">") or_return
	} else {
		_write_str(w, field_type_name(f.kind)) or_return
		if f.has_range {
			_write_str(w, "[") or_return
			_write_i64(w, f.min_val) or_return
			_write_str(w, "..") or_return
			_write_i64(w, f.max_val) or_return
			_write_str(w, "]") or_return
		}
	}
	_write_str(w, " (") or_return
	_write_str(w, "required" if f.required else "optional") or_return
	if f.non_empty {
		_write_str(w, ", non-empty") or_return
	}
	if f.allow_in_override {
		_write_str(w, ", override") or_return
	}
	_write_str(w, ") - ") or_return
	_write_str(w, f.desc) or_return
	_write_str(w, "\n") or_return
	return .None
}

@(private = "file", require_results)
_write_subtable_schema :: proc(w: io.Writer, f: ^Field_Spec) -> io.Error {
	_write_str(w, "[") or_return
	_write_str(w, f.sub_section) or_return
	_write_str(w, "] (") or_return
	_write_str(w, "required" if f.required else "optional") or_return
	_write_str(w, ") - ") or_return
	_write_str(w, f.desc) or_return
	_write_str(w, "\n") or_return

	for &sf in f.sub_fields {
		if sf.kind == .Table && len(sf.sub_fields) > 0 {
			continue
		}
		_write_field_schema(w, &sf) or_return
	}
	for &sf in f.sub_fields {
		if sf.kind == .Table && len(sf.sub_fields) > 0 {
			_write_str(w, "\n") or_return
			_write_subtable_schema(w, &sf) or_return
		}
	}
	return .None
}

@(private = "file", require_results)
_write_section_schema :: proc(w: io.Writer, spec: ^Section_Spec) -> io.Error {
	_write_str(w, "[") or_return
	_write_str(w, spec.name) or_return
	_write_str(w, "] (") or_return
	_write_str(w, "required" if spec.required else "optional") or_return
	if spec.allow_in_override {
		_write_str(w, ", overridable") or_return
	}
	_write_str(w, ") - ") or_return
	_write_str(w, spec.desc) or_return
	_write_str(w, "\n") or_return

	for &f in spec.fields {
		if f.kind == .Table && len(f.sub_fields) > 0 {
			continue
		}
		_write_field_schema(w, &f) or_return
	}
	for &f in spec.fields {
		if f.kind == .Table && len(f.sub_fields) > 0 {
			_write_str(w, "\n") or_return
			_write_subtable_schema(w, &f) or_return
		}
	}
	return .None
}

@(private = "file", require_results)
_write_overrides_schema :: proc(w: io.Writer) -> io.Error {
	_write_str(w, "[[overrides]] (optional) - Per-glob tool overrides\n") or_return
	_write_str(w, "  files: glob[] (required, non-empty) - target file globs\n") or_return
	for i in 0 ..< len(REGISTERED_SECTIONS) {
		spec := &REGISTERED_SECTIONS[i]
		if !spec.allow_in_override {
			continue
		}
		_write_str(w, "  ") or_return
		_write_str(w, spec.name) or_return
		_write_str(w, ": table (optional) - override fields from [") or_return
		_write_str(w, spec.name) or_return
		_write_str(w, "]\n") or_return
	}
	return .None
}

@(private = "file", require_results)
_write_boundaries_schema :: proc(w: io.Writer) -> io.Error {
	_write_str(w, "[[boundaries]] (optional) - Module import boundaries\n") or_return
	_write_str(w, "  name: string (optional, non-empty) - diagnostic label\n") or_return
	_write_str(w, "  from: glob[] (required, non-empty) - source file globs\n") or_return
	_write_str(w, "  deny: glob[] (optional, non-empty) - denied targets (need deny|allow)\n") or_return
	_write_str(w, "  allow: glob[] (optional, non-empty) - allowed targets (from allowed)\n") or_return
	_write_str(w, "  ignore_type_only: bool (optional) - skip import type (default true)\n") or_return
	return .None
}
