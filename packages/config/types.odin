#+vet explicit-allocators
package mimir_config

import "core:mem"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"

// Canonical configuration filename and version-controlled project asset directory.
CONFIG_FILENAME :: "mimir.toml"
MIMIR_DIRNAME   :: ".mimir"

// Source_Id assigned to the loaded mimir.toml Source_File and its diagnostics.
CONFIG_SOURCE_ID :: sp.Source_Id(1)

// Hard upper bounds to prevent unbounded memory consumption or oversubscription.
MAX_CONFIG_FILE_BYTES :: 1024 * 1024 // 1 MiB DoS guard
MAX_THREADS           :: 256

// Workspace unified cache directory default (strictly relative inside project_root).
DEFAULT_WORKSPACE_CACHE_DIR :: ".mimir/cache"

// Formatter numeric bounds.
FMT_LINE_WIDTH_MIN   :: 40
FMT_LINE_WIDTH_MAX   :: 200
FMT_INDENT_WIDTH_MIN :: 1
FMT_INDENT_WIDTH_MAX :: 8

// Complexity lint defaults and numeric bounds ([lint.complexity]).
DEFAULT_LINT_COMPLEXITY_COGNITIVE_WARN  :: 15
DEFAULT_LINT_COMPLEXITY_COGNITIVE_ERROR :: 25
MIN_LINT_COMPLEXITY_COGNITIVE           :: 1
MAX_LINT_COMPLEXITY_COGNITIVE           :: 1000
DEFAULT_LINT_COMPLEXITY_NESTING_WARN    :: 4
DEFAULT_LINT_COMPLEXITY_NESTING_ERROR   :: 6
MIN_LINT_COMPLEXITY_NESTING             :: 1
MAX_LINT_COMPLEXITY_NESTING             :: 100

// Map index configuration defaults and numeric bounds.
DEFAULT_MAP_MAX_FILE_SIZE :: i64(4 * 1024 * 1024) // 4 MiB
MIN_MAP_MAX_FILE_SIZE     :: i64(1024)
MAX_MAP_MAX_FILE_SIZE     :: i64(64 * 1024 * 1024) // 64 MiB

@(rodata)
DEFAULT_MAP_TEST_PATTERNS := [3]string{
	"**/*.test.*",
	"**/*.spec.*",
	"**/__tests__/**",
}

// Test runner, mutation, fuzzing, and native CDP E2E configuration defaults and numeric bounds.
DEFAULT_TEST_TIMEOUT_MS :: 30000
MIN_TEST_TIMEOUT_MS     :: 1000
MAX_TEST_TIMEOUT_MS     :: 3600000

@(rodata)
DEFAULT_TEST_PATTERNS := [3]string{
	"**/*.test.*",
	"**/*.spec.*",
	"**/__tests__/**",
}

DEFAULT_TEST_MUTATE_BUDGET             :: 0
MIN_TEST_MUTATE_BUDGET                 :: 0
MAX_TEST_MUTATE_BUDGET                 :: 100000
DEFAULT_TEST_MUTATE_TIMEOUT_MS         :: 5000
MIN_TEST_MUTATE_TIMEOUT_MS             :: 500
MAX_TEST_MUTATE_TIMEOUT_MS             :: 600000
DEFAULT_TEST_MUTATE_TIMEOUT_FACTOR     :: 3
MIN_TEST_MUTATE_TIMEOUT_FACTOR         :: 1
MAX_TEST_MUTATE_TIMEOUT_FACTOR         :: 20
DEFAULT_TEST_MUTATE_WORKERS            :: 0
MIN_TEST_MUTATE_WORKERS                :: 0
MAX_TEST_MUTATE_WORKERS                :: 64
DEFAULT_TEST_MUTATE_DRY_RUN_TIMEOUT_MS :: 60000
MIN_TEST_MUTATE_DRY_RUN_TIMEOUT_MS     :: 5000
MAX_TEST_MUTATE_DRY_RUN_TIMEOUT_MS     :: 600000

@(rodata)
DEFAULT_TEST_MUTATE_INCLUDE := [1]string{
	"src/**",
}

@(rodata)
DEFAULT_TEST_MUTATE_EXCLUDE := [5]string{
	"**/*.test.*",
	"**/*.spec.*",
	"**/__tests__/**",
	"**/*.d.ts",
	"**/*.config.*",
}

@(rodata)
DEFAULT_TEST_MUTATE_MUTATORS := [1]string{
	"all",
}

DEFAULT_TEST_FUZZ_TIME_MS      :: 5000
MIN_TEST_FUZZ_TIME_MS          :: 100
MAX_TEST_FUZZ_TIME_MS          :: 3600000
DEFAULT_TEST_FUZZ_RUNS         :: 5000
MIN_TEST_FUZZ_RUNS             :: 0
MAX_TEST_FUZZ_RUNS             :: 10000000
DEFAULT_TEST_FUZZ_TIMEOUT_MS   :: 250
MIN_TEST_FUZZ_TIMEOUT_MS       :: 50
MAX_TEST_FUZZ_TIMEOUT_MS       :: 60000
DEFAULT_TEST_FUZZ_ALLOW_THROWS :: "custom"

@(rodata)
DEFAULT_TEST_FUZZ_PATTERNS := [2]string{
	"**/*.fuzz.*",
	"**/*.prop.*",
}

DEFAULT_TEST_E2E_DIR                   :: "tests/e2e"
DEFAULT_TEST_E2E_URL                   :: "http://127.0.0.1:5173"
DEFAULT_TEST_E2E_READY_PATH            :: "/"
DEFAULT_TEST_E2E_READY_TIMEOUT_MS      :: 30000
MIN_TEST_E2E_READY_TIMEOUT_MS          :: 500
MAX_TEST_E2E_READY_TIMEOUT_MS          :: 300000
DEFAULT_TEST_E2E_VIEWPORT              :: "1280x720"
DEFAULT_TEST_E2E_TESTID_ATTR           :: "data-testid"
DEFAULT_TEST_E2E_ACTION_TIMEOUT_MS     :: 5000
MIN_TEST_E2E_ACTION_TIMEOUT_MS         :: 100
MAX_TEST_E2E_ACTION_TIMEOUT_MS         :: 120000
DEFAULT_TEST_E2E_EXPECT_TIMEOUT_MS     :: 5000
MIN_TEST_E2E_EXPECT_TIMEOUT_MS         :: 100
MAX_TEST_E2E_EXPECT_TIMEOUT_MS         :: 120000
DEFAULT_TEST_E2E_NAVIGATION_TIMEOUT_MS :: 30000
MIN_TEST_E2E_NAVIGATION_TIMEOUT_MS     :: 500
MAX_TEST_E2E_NAVIGATION_TIMEOUT_MS     :: 300000
DEFAULT_TEST_E2E_LAUNCH_TIMEOUT_MS     :: 15000
MIN_TEST_E2E_LAUNCH_TIMEOUT_MS         :: 1000
MAX_TEST_E2E_LAUNCH_TIMEOUT_MS         :: 120000
DEFAULT_TEST_E2E_MAX_RUNS              :: 20
MIN_TEST_E2E_MAX_RUNS                  :: 1
MAX_TEST_E2E_MAX_RUNS                  :: 500
DEFAULT_TEST_E2E_IDLE_TIMEOUT_S        :: 900
MIN_TEST_E2E_IDLE_TIMEOUT_S            :: 30
MAX_TEST_E2E_IDLE_TIMEOUT_S            :: 86400
MAX_TEST_E2E_READY_PATTERN_BYTES       :: 4096

@(rodata)
DEFAULT_TEST_E2E_PATTERN := [1]string{
	"**/*.e2e.toml",
}

DEFAULT_TEST_E2E_CHAOS_STEPS              :: 40
MIN_TEST_E2E_CHAOS_STEPS                  :: 1
MAX_TEST_E2E_CHAOS_STEPS                  :: 500
DEFAULT_TEST_E2E_CHAOS_HOLD_MS            :: 600
MIN_TEST_E2E_CHAOS_HOLD_MS                :: 50
MAX_TEST_E2E_CHAOS_HOLD_MS                :: 10000
DEFAULT_TEST_E2E_CHAOS_DUPLICATE_POST     :: "error"
DEFAULT_TEST_E2E_CHAOS_DUP_POST_WINDOW_MS :: 1000
MIN_TEST_E2E_CHAOS_DUP_POST_WINDOW_MS     :: 10
MAX_TEST_E2E_CHAOS_DUP_POST_WINDOW_MS     :: 5000

@(rodata)
DEFAULT_TEST_E2E_CHAOS_PROFILES := [4]string{
	"double-click",
	"network-race",
	"interrupt",
	"input-edge",
}

// Embedded agent skill sync configuration defaults and allowed pack names ([skill]).
DEFAULT_SKILL_DIR :: ".agents/skills"

@(rodata)
DEFAULT_SKILL_PACKS := [2]string{"mimir", "odin-modern"}

@(rodata)
ALLOWED_SKILL_PACKS := [2]string{"mimir", "odin-modern"}

// Configuration diagnostic codes partitioned in mimir:diag bucket X9100..=X9199.
CONFIG_DIAG_CODE_MIN :: diag.Diag_Code(9100)
CONFIG_DIAG_CODE_MAX :: diag.Diag_Code(9199)

DIAG_X_CFG_NOT_FOUND          :: diag.Diag_Code(9101)
DIAG_X_CFG_IO_ERROR           :: diag.Diag_Code(9102)
DIAG_X_CFG_TOO_LARGE          :: diag.Diag_Code(9103)
DIAG_X_CFG_UNKNOWN_SECTION    :: diag.Diag_Code(9104)
DIAG_X_CFG_UNKNOWN_KEY        :: diag.Diag_Code(9105)
DIAG_X_CFG_MISSING_SECTION    :: diag.Diag_Code(9106)
DIAG_X_CFG_MISSING_KEY        :: diag.Diag_Code(9107)
DIAG_X_CFG_TYPE_MISMATCH      :: diag.Diag_Code(9108)
DIAG_X_CFG_VALUE_OUT_OF_RANGE :: diag.Diag_Code(9109)
DIAG_X_CFG_INVALID_GLOB       :: diag.Diag_Code(9110)
DIAG_X_CFG_INVALID_OVERRIDE   :: diag.Diag_Code(9111)
DIAG_X_CFG_TEMPLATE_ERROR     :: diag.Diag_Code(9112)
DIAG_X_CFG_ALREADY_EXISTS     :: diag.Diag_Code(9113)
DIAG_X_CFG_INVALID_PATH       :: diag.Diag_Code(9114)

// Compile-time guarantee that every config diagnostic code stays strictly inside X9100..=X9199.
#assert(DIAG_X_CFG_NOT_FOUND          >= CONFIG_DIAG_CODE_MIN && DIAG_X_CFG_NOT_FOUND          <= CONFIG_DIAG_CODE_MAX)
#assert(DIAG_X_CFG_IO_ERROR           >= CONFIG_DIAG_CODE_MIN && DIAG_X_CFG_IO_ERROR           <= CONFIG_DIAG_CODE_MAX)
#assert(DIAG_X_CFG_TOO_LARGE          >= CONFIG_DIAG_CODE_MIN && DIAG_X_CFG_TOO_LARGE          <= CONFIG_DIAG_CODE_MAX)
#assert(DIAG_X_CFG_UNKNOWN_SECTION    >= CONFIG_DIAG_CODE_MIN && DIAG_X_CFG_UNKNOWN_SECTION    <= CONFIG_DIAG_CODE_MAX)
#assert(DIAG_X_CFG_UNKNOWN_KEY        >= CONFIG_DIAG_CODE_MIN && DIAG_X_CFG_UNKNOWN_KEY        <= CONFIG_DIAG_CODE_MAX)
#assert(DIAG_X_CFG_MISSING_SECTION    >= CONFIG_DIAG_CODE_MIN && DIAG_X_CFG_MISSING_SECTION    <= CONFIG_DIAG_CODE_MAX)
#assert(DIAG_X_CFG_MISSING_KEY        >= CONFIG_DIAG_CODE_MIN && DIAG_X_CFG_MISSING_KEY        <= CONFIG_DIAG_CODE_MAX)
#assert(DIAG_X_CFG_TYPE_MISMATCH      >= CONFIG_DIAG_CODE_MIN && DIAG_X_CFG_TYPE_MISMATCH      <= CONFIG_DIAG_CODE_MAX)
#assert(DIAG_X_CFG_VALUE_OUT_OF_RANGE >= CONFIG_DIAG_CODE_MIN && DIAG_X_CFG_VALUE_OUT_OF_RANGE <= CONFIG_DIAG_CODE_MAX)
#assert(DIAG_X_CFG_INVALID_GLOB       >= CONFIG_DIAG_CODE_MIN && DIAG_X_CFG_INVALID_GLOB       <= CONFIG_DIAG_CODE_MAX)
#assert(DIAG_X_CFG_INVALID_OVERRIDE   >= CONFIG_DIAG_CODE_MIN && DIAG_X_CFG_INVALID_OVERRIDE   <= CONFIG_DIAG_CODE_MAX)
#assert(DIAG_X_CFG_TEMPLATE_ERROR     >= CONFIG_DIAG_CODE_MIN && DIAG_X_CFG_TEMPLATE_ERROR     <= CONFIG_DIAG_CODE_MAX)
#assert(DIAG_X_CFG_ALREADY_EXISTS     >= CONFIG_DIAG_CODE_MIN && DIAG_X_CFG_ALREADY_EXISTS     <= CONFIG_DIAG_CODE_MAX)
#assert(DIAG_X_CFG_INVALID_PATH       >= CONFIG_DIAG_CODE_MIN && DIAG_X_CFG_INVALID_PATH       <= CONFIG_DIAG_CODE_MAX)

// Formatter order template diagnostic codes partitioned in mimir:diag bucket X9200..=X9299.
FMT_ORDER_DIAG_CODE_MIN       :: diag.Diag_Code(9200)
FMT_ORDER_DIAG_CODE_MAX       :: diag.Diag_Code(9299)
DIAG_X_FMT_CSS_ORDER_OUTDATED :: diag.Diag_Code(9201)

#assert(DIAG_X_FMT_CSS_ORDER_OUTDATED >= FMT_ORDER_DIAG_CODE_MIN && DIAG_X_FMT_CSS_ORDER_OUTDATED <= FMT_ORDER_DIAG_CODE_MAX)

// Required [workspace] configuration section.
Workspace_Config :: struct {
	include:           []string,
	ignore:            []string,
	cache_dir:         string, // optional, default ".mimir/cache", strictly relative inside project_root
	threads:           int,
	respect_gitignore: bool,
}

// Optional [check] configuration section (opt-in per project).
Check_Config :: struct {
	tsconfig:           string,
	lib_dir:            string,
	svelte:             bool,
	astro:              bool,
	jsx:                bool,
	skip_lib_check:     bool,
	warnings_as_errors: bool,
}

// Per-file partial overrides for [check] fields inside [[overrides]].
Check_Override :: struct {
	has_svelte:             bool,
	svelte:                 bool,
	has_astro:              bool,
	astro:                  bool,
	has_jsx:                bool,
	jsx:                    bool,
	has_skip_lib_check:     bool,
	skip_lib_check:         bool,
	has_warnings_as_errors: bool,
	warnings_as_errors:     bool,
}

// Formatter indentation character style.
Fmt_Indent_Style :: enum u8 {
	Space = 0,
	Tab   = 1,
}

// Formatter preferred string quote style.
Fmt_Quote_Style :: enum u8 {
	Double = 0,
	Single = 1,
}

// Formatter JS/TS statement semicolon policy.
Fmt_Semicolon_Style :: enum u8 {
	Always    = 0,
	As_Needed = 1,
}

// Formatter multi-line trailing comma policy.
Fmt_Trailing_Comma_Style :: enum u8 {
	All  = 0,
	None = 1,
}

// Formatter HTML/Svelte/Astro whitespace sensitivity mode.
Fmt_Html_Whitespace :: enum u8 {
	Css    = 0,
	Strict = 1,
	Ignore = 2,
}

// Optional [fmt] configuration section (opt-in per project).
Fmt_Config :: struct {
	import_order:    string,
	css_order:       string,
	line_width:      int,
	indent_width:    int,
	indent_style:    Fmt_Indent_Style,
	quotes:          Fmt_Quote_Style,
	semicolons:      Fmt_Semicolon_Style,
	trailing_commas: Fmt_Trailing_Comma_Style,
	html_whitespace: Fmt_Html_Whitespace,
}

// Per-file partial overrides for [fmt] fields inside [[overrides]].
Fmt_Override :: struct {
	import_order:        string,
	css_order:           string,
	line_width:          int,
	indent_width:        int,
	indent_style:        Fmt_Indent_Style,
	quotes:              Fmt_Quote_Style,
	semicolons:          Fmt_Semicolon_Style,
	trailing_commas:     Fmt_Trailing_Comma_Style,
	html_whitespace:     Fmt_Html_Whitespace,
	has_line_width:      bool,
	has_indent_width:    bool,
	has_indent_style:    bool,
	has_quotes:          bool,
	has_semicolons:      bool,
	has_trailing_commas: bool,
	has_html_whitespace: bool,
	has_import_order:    bool,
	has_css_order:       bool,
}

// Linter per-rule severity override.
Lint_Rule_Severity :: enum u8 {
	Off   = 0,
	Warn  = 1,
	Error = 2,
}

// Single rule severity override inside [lint.rules] or [overrides.lint.rules].
Lint_Rule_Override :: struct {
	name:       string,
	name_span:  sp.Span,
	value_span: sp.Span,
	severity:   Lint_Rule_Severity,
}

// Optional [lint.complexity] two-tier threshold configuration.
Lint_Complexity_Config :: struct {
	cognitive_warn:  int,
	cognitive_error: int,
	nesting_warn:    int,
	nesting_error:   int,
}

// Return canonical zero-allocation defaults for [lint.complexity].
@(require_results)
default_lint_complexity_config :: proc "contextless" () -> Lint_Complexity_Config {
	return Lint_Complexity_Config{
		cognitive_warn  = DEFAULT_LINT_COMPLEXITY_COGNITIVE_WARN,
		cognitive_error = DEFAULT_LINT_COMPLEXITY_COGNITIVE_ERROR,
		nesting_warn    = DEFAULT_LINT_COMPLEXITY_NESTING_WARN,
		nesting_error   = DEFAULT_LINT_COMPLEXITY_NESTING_ERROR,
	}
}

// Per-file partial overrides for [lint.complexity] inside [[overrides]].
Lint_Complexity_Override :: struct {
	cognitive_warn:      int,
	cognitive_error:     int,
	nesting_warn:        int,
	nesting_error:       int,
	has_cognitive_warn:  bool,
	has_cognitive_error: bool,
	has_nesting_warn:    bool,
	has_nesting_error:   bool,
	table_span:          sp.Span,
}

// Optional [lint] configuration section (opt-in per project).
Lint_Config :: struct {
	entry_points:       []string,
	ignore_words:       []string,
	plugins:            []string,
	rules:              []Lint_Rule_Override,
	complexity:         Lint_Complexity_Config,
	has_complexity:     bool,
	type_aware:         bool,
	typos:              bool,
	unused:             bool,
	warnings_as_errors: bool,
}

// Per-file partial overrides for [lint] fields inside [[overrides]].
Lint_Override :: struct {
	rules:                  []Lint_Rule_Override,
	complexity:             Lint_Complexity_Override,
	has_complexity:         bool,
	has_type_aware:         bool,
	type_aware:             bool,
	has_typos:              bool,
	typos:                  bool,
	has_warnings_as_errors: bool,
	warnings_as_errors:     bool,
}

// Optional [map] configuration section (opt-in per project; falls back to canonical defaults when omitted).
Map_Config :: struct {
	include_locals: bool,     // default false (controls non-callable block-local vars; callable/enclosing symbols always indexed)
	max_file_size:  i64,      // default 4 MiB, range [1024..67108864]
	test_patterns:  []string, // default ["**/*.test.*", "**/*.spec.*", "**/__tests__/**"]
	entry_points:   []string, // default []
}

// Return canonical default values for [map] without heap allocations (uses @(rodata) test_patterns slice).
@(require_results)
default_map_config :: proc "contextless" () -> Map_Config {
	return Map_Config{
		include_locals = false,
		max_file_size  = DEFAULT_MAP_MAX_FILE_SIZE,
		test_patterns  = DEFAULT_MAP_TEST_PATTERNS[:],
		entry_points   = nil,
	}
}

// Test runner selection for [test].runner.
Test_Runner :: enum u8 {
	Auto   = 0,
	Vitest = 1,
	Node   = 2,
	Custom = 3,
}

// Test coverage engine selection for [test].coverage_provider.
Test_Coverage_Provider :: enum u8 {
	Auto     = 0,
	V8       = 1,
	Istanbul = 2,
	Mimir_V8 = 3,
}

// Module loader selection for [test.fuzz].loader.
Test_Fuzz_Loader :: enum u8 {
	Auto    = 0,
	Native  = 1,
	Tsx     = 2,
	Esbuild = 3,
}

// Chromium sandbox policy for [test.e2e].no_sandbox.
Test_E2E_No_Sandbox :: enum u8 {
	Auto   = 0,
	Always = 1,
	Never  = 2,
}

// Optional [test.mutate] mutation testing configuration section.
Test_Mutate_Config :: struct {
	include:            []string,
	exclude:            []string,
	mutators:           []string,
	budget:             int,
	timeout_ms:         int,
	timeout_factor:     int,
	workers:            int,
	dry_run_timeout_ms: int,
	type_check:         bool,
	cache:              bool,
}

// Optional [test.fuzz] property and fuzz testing configuration section.
Test_Fuzz_Config :: struct {
	patterns:        []string,
	allow_throws:    string,
	default_time_ms: int,
	default_runs:    int,
	timeout_ms:      int,
	loader:          Test_Fuzz_Loader,
	stub_assets:     bool,
}

// Optional [test.e2e.chaos] UI chaos testing configuration section.
Test_E2E_Chaos_Config :: struct {
	profiles:                   []string,
	steps:                      int,
	hold_ms:                    int,
	duplicate_post:             string,
	duplicate_post_window_ms:   int,
	ignore_selectors:           []string,
	ignore_duplicate_post_urls: []string,
}

// Optional [test.e2e] native Chrome-CDP E2E testing configuration section.
Test_E2E_Config :: struct {
	dir:                   string,
	pattern:               []string,
	url:                   string,
	start_command:         []string,
	cwd:                   string,
	ready_path:            string,
	ready_contains:        string,
	ready_url_pattern:     string,
	browser:               string,
	chrome_args:           []string,
	viewport:              string,
	testid_attr:           string,
	ready_timeout_ms:      int,
	action_timeout_ms:     int,
	expect_timeout_ms:     int,
	navigation_timeout_ms: int,
	launch_timeout_ms:     int,
	max_runs:              int,
	idle_timeout_s:        int,
	no_sandbox:            Test_E2E_No_Sandbox,
	reuse_existing_server: bool,
	headless:              bool,
	fail_on_console_error: bool,
	fail_on_network_error: bool,
	ignore_console_errors: []string,
	ignore_network_urls:   []string,
	screenshot_on_failure: bool,
	chaos:                 Test_E2E_Chaos_Config,
	has_chaos:             bool,
}

// Optional [test] configuration section (opt-in per project; all fields fall back to canonical defaults).
Test_Config :: struct {
	runner_cmd:        []string,
	test_patterns:     []string,
	setup_files:       []string,
	timeout_ms:        int,
	runner:            Test_Runner,
	coverage_provider: Test_Coverage_Provider,
	mutate:            Test_Mutate_Config,
	has_mutate:        bool,
	fuzz:              Test_Fuzz_Config,
	has_fuzz:          bool,
	e2e:               Test_E2E_Config,
	has_e2e:           bool,
}

// Return canonical zero-allocation defaults for [test.mutate].
@(require_results)
default_test_mutate_config :: proc "contextless" () -> Test_Mutate_Config {
	return Test_Mutate_Config{
		include            = DEFAULT_TEST_MUTATE_INCLUDE[:],
		exclude            = DEFAULT_TEST_MUTATE_EXCLUDE[:],
		mutators           = DEFAULT_TEST_MUTATE_MUTATORS[:],
		budget             = DEFAULT_TEST_MUTATE_BUDGET,
		timeout_ms         = DEFAULT_TEST_MUTATE_TIMEOUT_MS,
		timeout_factor     = DEFAULT_TEST_MUTATE_TIMEOUT_FACTOR,
		workers            = DEFAULT_TEST_MUTATE_WORKERS,
		type_check         = true,
		cache              = true,
		dry_run_timeout_ms = DEFAULT_TEST_MUTATE_DRY_RUN_TIMEOUT_MS,
	}
}

// Return canonical zero-allocation defaults for [test.fuzz].
@(require_results)
default_test_fuzz_config :: proc "contextless" () -> Test_Fuzz_Config {
	return Test_Fuzz_Config{
		patterns        = DEFAULT_TEST_FUZZ_PATTERNS[:],
		default_time_ms = DEFAULT_TEST_FUZZ_TIME_MS,
		default_runs    = DEFAULT_TEST_FUZZ_RUNS,
		timeout_ms      = DEFAULT_TEST_FUZZ_TIMEOUT_MS,
		allow_throws    = DEFAULT_TEST_FUZZ_ALLOW_THROWS,
		loader          = .Auto,
		stub_assets     = false,
	}
}

// Return canonical zero-allocation defaults for [test.e2e.chaos].
@(require_results)
default_test_e2e_chaos_config :: proc "contextless" () -> Test_E2E_Chaos_Config {
	return Test_E2E_Chaos_Config{
		profiles                   = DEFAULT_TEST_E2E_CHAOS_PROFILES[:],
		steps                      = DEFAULT_TEST_E2E_CHAOS_STEPS,
		hold_ms                    = DEFAULT_TEST_E2E_CHAOS_HOLD_MS,
		duplicate_post             = DEFAULT_TEST_E2E_CHAOS_DUPLICATE_POST,
		duplicate_post_window_ms   = DEFAULT_TEST_E2E_CHAOS_DUP_POST_WINDOW_MS,
		ignore_selectors           = nil,
		ignore_duplicate_post_urls = nil,
	}
}

// Return canonical zero-allocation defaults for [test.e2e].
@(require_results)
default_test_e2e_config :: proc "contextless" () -> Test_E2E_Config {
	return Test_E2E_Config{
		dir                   = DEFAULT_TEST_E2E_DIR,
		pattern               = DEFAULT_TEST_E2E_PATTERN[:],
		url                   = DEFAULT_TEST_E2E_URL,
		start_command         = nil,
		cwd                   = "",
		ready_path            = DEFAULT_TEST_E2E_READY_PATH,
		ready_contains        = "",
		ready_url_pattern     = "",
		ready_timeout_ms      = DEFAULT_TEST_E2E_READY_TIMEOUT_MS,
		reuse_existing_server = false,
		browser               = "",
		chrome_args           = nil,
		headless              = true,
		no_sandbox            = .Auto,
		viewport              = DEFAULT_TEST_E2E_VIEWPORT,
		testid_attr           = DEFAULT_TEST_E2E_TESTID_ATTR,
		action_timeout_ms     = DEFAULT_TEST_E2E_ACTION_TIMEOUT_MS,
		expect_timeout_ms     = DEFAULT_TEST_E2E_EXPECT_TIMEOUT_MS,
		navigation_timeout_ms = DEFAULT_TEST_E2E_NAVIGATION_TIMEOUT_MS,
		launch_timeout_ms     = DEFAULT_TEST_E2E_LAUNCH_TIMEOUT_MS,
		fail_on_console_error = true,
		fail_on_network_error = false,
		ignore_console_errors = nil,
		ignore_network_urls   = nil,
		screenshot_on_failure = true,
		max_runs              = DEFAULT_TEST_E2E_MAX_RUNS,
		idle_timeout_s        = DEFAULT_TEST_E2E_IDLE_TIMEOUT_S,
		chaos                 = default_test_e2e_chaos_config(),
		has_chaos             = false,
	}
}

// Return canonical zero-allocation defaults for [test] and all subtables ([test.mutate], [test.fuzz], [test.e2e]).
@(require_results)
default_test_config :: proc "contextless" () -> Test_Config {
	return Test_Config{
		runner            = .Auto,
		runner_cmd        = nil,
		test_patterns     = DEFAULT_TEST_PATTERNS[:],
		timeout_ms        = DEFAULT_TEST_TIMEOUT_MS,
		coverage_provider = .Mimir_V8,
		setup_files       = nil,
		mutate            = default_test_mutate_config(),
		has_mutate        = false,
		fuzz              = default_test_fuzz_config(),
		has_fuzz          = false,
		e2e               = default_test_e2e_config(),
		has_e2e           = false,
	}
}

// Optional [skill] configuration section controlling embedded agent skill sync.
Skill_Config :: struct {
	dir:   string,
	packs: []string,
}

// Return canonical zero-allocation defaults for [skill].
@(require_results)
default_skill_config :: proc "contextless" () -> Skill_Config {
	return Skill_Config{
		dir   = DEFAULT_SKILL_DIR,
		packs = DEFAULT_SKILL_PACKS[:],
	}
}

// Single [[overrides]] rule matching file globs with optional tool override tables.
Override_Rule :: struct {
	files:     []string,
	check:     Check_Override,
	has_check: bool,
	fmt:       Fmt_Override,
	has_fmt:   bool,
	lint:      Lint_Override,
	has_lint:  bool,
}

// Single [[boundaries]] architecture rule enforcing declarative module import constraints.
Boundary_Rule :: struct {
	name:             string,
	from:             []string,
	deny:             []string,
	allow:            []string,
	ignore_type_only: bool,
}

// Outcome of loading and validating a mimir.toml configuration.
Load_Status :: enum u8 {
	Ok        = 0,
	Not_Found = 1,
	IO_Error  = 2,
	Too_Large = 3,
	Invalid   = 4,
}

// Self-contained parsed & validated Mimir configuration owning its arena, source text, and diagnostics.
Config :: struct {
	config_path:   string,
	project_root:  string,
	workspace:     Workspace_Config,
	has_workspace: bool,
	check:         Check_Config,
	has_check:     bool,
	fmt:           Fmt_Config,
	has_fmt:       bool,
	lint:          Lint_Config,
	has_lint:      bool,
	map_cfg:       Map_Config,
	has_map:       bool,
	test:          Test_Config,
	has_test:      bool,
	skill:         Skill_Config,
	has_skill:     bool,
	overrides:     []Override_Rule,
	boundaries:    []Boundary_Rule,
	sf:            source.Source_File,
	diags:         diag.Diag_Bag,
	arena:         arena.Arena,
	allocator:     mem.Allocator,
	valid:         bool,
}

// Return true iff code lies within the config diagnostic code bucket (X9100..=X9199).
@(require_results)
is_config_diag_code :: #force_inline proc "contextless" (code: diag.Diag_Code) -> bool {
	return code >= CONFIG_DIAG_CODE_MIN && code <= CONFIG_DIAG_CODE_MAX
}

// Release all memory owned by cfg (source file, diag bag, arena) and zero cfg.
config_destroy :: proc(cfg: ^Config) {
	if cfg == nil {
		return
	}
	source.destroy(&cfg.sf)
	diag.bag_destroy(&cfg.diags)
	arena.destroy(&cfg.arena)
	cfg^ = {}
}
