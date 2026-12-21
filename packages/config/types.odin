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

// Formatter numeric bounds.
FMT_LINE_WIDTH_MIN   :: 40
FMT_LINE_WIDTH_MAX   :: 200
FMT_INDENT_WIDTH_MIN :: 1
FMT_INDENT_WIDTH_MAX :: 8

// Map index configuration defaults and numeric bounds.
DEFAULT_MAP_CACHE_DIR     :: ".mimir/cache"
DEFAULT_MAP_MAX_FILE_SIZE :: i64(4 * 1024 * 1024) // 4 MiB
MIN_MAP_MAX_FILE_SIZE     :: i64(1024)
MAX_MAP_MAX_FILE_SIZE     :: i64(64 * 1024 * 1024) // 64 MiB

@(rodata)
DEFAULT_MAP_TEST_PATTERNS := [3]string{
	"**/*.test.*",
	"**/*.spec.*",
	"**/__tests__/**",
}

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

// Optional [lint] configuration section (opt-in per project).
Lint_Config :: struct {
	entry_points:       []string,
	ignore_words:       []string,
	plugins:            []string,
	rules:              []Lint_Rule_Override,
	type_aware:         bool,
	typos:              bool,
	unused:             bool,
	warnings_as_errors: bool,
}

// Per-file partial overrides for [lint] fields inside [[overrides]].
Lint_Override :: struct {
	rules:                  []Lint_Rule_Override,
	has_type_aware:         bool,
	type_aware:             bool,
	has_typos:              bool,
	typos:                  bool,
	has_warnings_as_errors: bool,
	warnings_as_errors:     bool,
}

// Optional [map] configuration section (opt-in per project; falls back to canonical defaults when omitted).
Map_Config :: struct {
	cache_dir:      string,   // default ".mimir/cache", strictly relative inside project_root
	include_locals: bool,     // default false (controls non-callable block-local vars; callable/enclosing symbols always indexed)
	max_file_size:  i64,      // default 4 MiB, range [1024..67108864]
	test_patterns:  []string, // default ["**/*.test.*", "**/*.spec.*", "**/__tests__/**"]
	entry_points:   []string, // default []
}

// Return canonical default values for [map] without heap allocations (uses @(rodata) test_patterns slice).
@(require_results)
default_map_config :: proc "contextless" () -> Map_Config {
	return Map_Config{
		cache_dir      = DEFAULT_MAP_CACHE_DIR,
		include_locals = false,
		max_file_size  = DEFAULT_MAP_MAX_FILE_SIZE,
		test_patterns  = DEFAULT_MAP_TEST_PATTERNS[:],
		entry_points   = nil,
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
