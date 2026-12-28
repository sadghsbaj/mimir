#+vet explicit-allocators
package lint

import "core:hash/xxhash"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:unicode/utf8"
import "mimir:arena"
import "mimir:ast"
import "mimir:diag"
import "mimir:lexer"
import "mimir:parser"
import "mimir:semantic"
import "mimir:source"
import sp "mimir:span"
import "mimir:syntax"
import astro_check "mimir_check:astro"
import libs "mimir_check:libs"
import program "mimir_check:program"
import resolver "mimir_check:resolver"
import svelte_check "mimir_check:svelte"
import tsconfig "mimir_check:tsconfig"
import css_parser "mimir_css:parser"
import lint_arch "mimir_lint:arch"
import lint_core "mimir_lint:core"
import lint_js "mimir_lint:js"
import lint_plugin "mimir_lint:plugin"
import lint_react "mimir_lint:react"
import lint_type_aware "mimir_lint:type_aware"
import lint_typos "mimir_lint:typos"
import lint_unused "mimir_lint:unused"
import lint_web "mimir_lint:web"
import astro "../astro"
import config "../config"
import html "../html"
import json "../json"
import md "../md"
import svelte "../svelte"
import toml "../toml"
import workspace "../workspace"
import xml "../xml"
import yaml "../yaml"

// =============================================================================
// Dialect Classification & Helpers
// =============================================================================

// Unified file dialect dispatched by the lint orchestrator.
File_Dialect :: enum u8 {
	Unknown = 0,
	JS,
	TS,
	D_TS,
	JSX,
	TSX,
	HTML,
	CSS,
	Svelte,
	Astro,
	JSON,
	JSONC,
	TOML,
	YAML,
	XML,
	Markdown,
}

MAX_PLUGIN_RULE_OVERRIDES :: 32

// Fixed-capacity value buffer of plugin rule overrides (`*`, `plugin/*`, `plugin/<name>`).
// Zero heap allocations; string slices borrow directly from `config.Config`.
Plugin_Rule_Overrides :: struct {
	items: [MAX_PLUGIN_RULE_OVERRIDES]lint_core.Rule_Override,
	count: u8,
}

// Per-file lint configuration resolved from [lint] + matching [[overrides]] + CLI flags.
File_Lint_Options :: struct {
	rules:              lint_core.Rule_Config,
	complexity:         config.Lint_Complexity_Config,
	plugin_rules:       Plugin_Rule_Overrides,
	ignore_words:       []string,
	parts:              lint_core.Lint_Domain_Mask,
	warnings_as_errors: bool,
	defer_suppressions: bool,
}

// Target file descriptor passed into `lint_workspace`.
Workspace_Target :: struct {
	abs_path: string,
	rel_path: string,
	dialect:  File_Dialect,
	opts:     File_Lint_Options,
}

// Whole-workspace multi-file parallel lint configuration.
Workspace_Lint_Options :: struct {
	targets:            []Workspace_Target,
	project_root:       string,
	tsconfig_path:      string,
	lib_dir:            string,
	entry_points:       []string,
	ignore:             []string,
	boundaries:         []config.Boundary_Rule,
	base_rules:         lint_core.Rule_Config,
	parts:              lint_core.Lint_Domain_Mask,
	fix_mode:           lint_core.Fix_Mode,
	threads:            int,
	plugin_host:        ^lint_plugin.Plugin_Host,
	respect_gitignore:        bool,
	write_fixes:              bool,
	warnings_as_errors:       bool,
	filter_unused_to_targets: bool,
	use_svelte:               bool,
	use_astro:          bool,
	use_jsx:            bool,
	skip_lib_check:     bool,
}

// Per-file lint outcome owned by `Workspace_Lint_Result`.
Workspace_File_Result :: struct {
	abs_path:      string,
	rel_path:      string,
	source_text:   string,
	diags:         diag.Diag_Bag,
	read_err:      string,
	write_err:     string,
	syntax_errors: int,
	edits_applied: int,
	source_id:     sp.Source_Id,
	fixed:            bool,
	has_io_error:     bool,
	_owns_paths:      bool,
	_source_released: bool,
}

// Aggregated workspace lint results; release via `workspace_lint_result_destroy`.
Workspace_Lint_Result :: struct {
	files:          []Workspace_File_Result,
	extra_files:    []Workspace_File_Result,
	total_errors:   int,
	total_warnings: int,
	files_linted:   int,
	files_fixed:    int,
	edits_applied:  int,
	io_errors:      int,
	_alloc:         mem.Allocator,
}

@(private = "file", rodata)
SVELTE_EXTRA_GLOBALS := [10]string{
	"$state",
	"$derived",
	"$effect",
	"$props",
	"$bindable",
	"$inspect",
	"$host",
	"$$props",
	"$$restProps",
	"$$slots",
}

@(private = "file", rodata)
ASTRO_FRONTMATTER_GLOBALS := [1]string{
	"Astro",
}

@(private = "file")
_LINT_AUTO_MAX_WORKERS :: 8

@(private = "file")
_LINT_FALLBACK_CORES :: 4

// Return strict default File_Lint_Options (all 113 built-in rules at default severity, all parts active).
@(require_results)
default_file_lint_options :: proc "contextless" () -> File_Lint_Options {
	return File_Lint_Options{
		rules      = lint_core.default_rule_config(),
		complexity = config.default_lint_complexity_config(),
		parts      = lint_core.LINT_PARTS_ALL,
	}
}

// Detect lint File_Dialect from a file path (supports all JS/TS/Web/Data formats plus `.svg` -> `.XML`).
@(require_results)
detect_dialect :: proc "contextless" (file_path: string) -> File_Dialect {
	kind := workspace.classify_path(file_path)
	if d := dialect_from_file_kind(kind); d != .Unknown {
		return d
	}
	if _has_svg_extension(file_path) {
		return .XML
	}
	return .Unknown
}

// Convert workspace.File_Kind to lint File_Dialect.
@(require_results)
dialect_from_file_kind :: proc "contextless" (kind: workspace.File_Kind) -> File_Dialect {
	switch kind {
	case .Unknown:
		return .Unknown
	case .JS, .MJS, .CJS:
		return .JS
	case .TS, .MTS, .CTS:
		return .TS
	case .D_TS:
		return .D_TS
	case .JSX:
		return .JSX
	case .TSX:
		return .TSX
	case .HTML:
		return .HTML
	case .CSS:
		return .CSS
	case .Svelte:
		return .Svelte
	case .Astro:
		return .Astro
	case .JSON:
		return .JSON
	case .JSONC:
		return .JSONC
	case .TOML:
		return .TOML
	case .YAML:
		return .YAML
	case .XML:
		return .XML
	case .MD:
		return .Markdown
	}
	return .Unknown
}

// Return true iff `d` is a recognized lintable dialect.
@(require_results)
is_lintable_dialect :: #force_inline proc "contextless" (d: File_Dialect) -> bool {
	return d != .Unknown
}

// Return true iff `d` participates in whole-program type-aware (`ts/*`) linting.
@(require_results)
dialect_is_type_aware_eligible :: #force_inline proc "contextless" (d: File_Dialect) -> bool {
	#partial switch d {
	case .JS, .TS, .JSX, .TSX, .Svelte, .Astro:
		return true
	}
	return false
}

// Map lint File_Dialect to lint_typos.Source_Dialect.
@(require_results)
dialect_to_typos :: proc "contextless" (d: File_Dialect) -> lint_typos.Source_Dialect {
	switch d {
	case .JS:
		return .JS
	case .TS, .D_TS:
		return .TS
	case .JSX:
		return .JSX
	case .TSX:
		return .TSX
	case .HTML:
		return .HTML
	case .CSS:
		return .CSS
	case .Svelte:
		return .Svelte
	case .Astro:
		return .Astro
	case .JSON, .JSONC:
		return .JSON
	case .TOML:
		return .TOML
	case .YAML:
		return .YAML
	case .XML:
		return .XML
	case .Markdown:
		return .Markdown
	case .Unknown:
		return .Plain
	}
	return .Plain
}

// Map lint File_Dialect to C-ABI plugin dialect ID (`lint_plugin.MIMIR_DIALECT_*`).
@(require_results)
dialect_to_plugin_id :: proc "contextless" (d: File_Dialect) -> u8 {
	switch d {
	case .JS:
		return lint_plugin.MIMIR_DIALECT_JS
	case .TS, .D_TS:
		return lint_plugin.MIMIR_DIALECT_TS
	case .JSX:
		return lint_plugin.MIMIR_DIALECT_JSX
	case .TSX:
		return lint_plugin.MIMIR_DIALECT_TSX
	case .HTML:
		return lint_plugin.MIMIR_DIALECT_HTML
	case .CSS:
		return lint_plugin.MIMIR_DIALECT_CSS
	case .Svelte:
		return lint_plugin.MIMIR_DIALECT_SVELTE
	case .Astro:
		return lint_plugin.MIMIR_DIALECT_ASTRO
	case .JSON, .JSONC:
		return lint_plugin.MIMIR_DIALECT_JSON
	case .TOML:
		return lint_plugin.MIMIR_DIALECT_TOML
	case .YAML:
		return lint_plugin.MIMIR_DIALECT_YAML
	case .XML:
		return lint_plugin.MIMIR_DIALECT_XML
	case .Markdown:
		return lint_plugin.MIMIR_DIALECT_MARKDOWN
	case .Unknown:
		return 0
	}
	return 0
}

// =============================================================================
// Config Rule Validation & Per-File Override Resolution
// =============================================================================

// Validate all rule keys in `[lint.rules]` and every `[overrides.lint.rules]` against the
// built-in rule registry & supported domain/plugin globs. Emits crisp diagnostics with
// Levenshtein `Fix_Edit` suggestions into `bag` for any unknown rule name.
// Returns true iff every configured rule key is valid.
@(require_results)
validate_config_rules :: proc(
	cfg: ^config.Config,
	bag: ^diag.Diag_Bag,
) -> bool {
	if cfg == nil {
		return true
	}
	all_ok := true
	if cfg.has_lint && len(cfg.lint.rules) > 0 {
		if !_validate_rule_override_slice(cfg.lint.rules, bag, &cfg.sf) {
			all_ok = false
		}
	}
	for ov in cfg.overrides {
		if ov.has_lint && len(ov.lint.rules) > 0 {
			if !_validate_rule_override_slice(ov.lint.rules, bag, &cfg.sf) {
				all_ok = false
			}
		}
	}
	return all_ok
}

// Apply a slice of config.Lint_Rule_Override entries onto `dst`.
apply_config_rule_overrides :: proc(
	dst: ^lint_core.Rule_Config,
	entries: []config.Lint_Rule_Override,
) {
	if dst == nil || len(entries) == 0 {
		return
	}
	for entry in entries {
		sev := _config_to_rule_severity(entry.severity)
		if entry.name == "*" {
			for id in lint_core.Rule_Id {
				dst.severities[id] = sev
				dst.explicit_overrides[id] = true
			}
			continue
		}
		if id, ok := lint_core.find_rule_by_name(entry.name); ok {
			dst.severities[id] = sev
			dst.explicit_overrides[id] = true
			continue
		}
		if len(entry.name) >= 2 && entry.name[len(entry.name) - 1] == '*' && entry.name[len(entry.name) - 2] == '/' {
			prefix := entry.name[:len(entry.name) - 1]
			for id in lint_core.Rule_Id {
				if strings.has_prefix(lint_core.ALL_RULES[id].name, prefix) {
					dst.severities[id] = sev
					dst.explicit_overrides[id] = true
				}
			}
		}
	}
}

// Compute the base Rule_Config from `[lint.rules]` starting from strict defaults.
@(require_results)
base_rule_config_from_config :: proc(cfg: ^config.Config) -> lint_core.Rule_Config {
	rules := lint_core.default_rule_config()
	if cfg != nil && cfg.has_lint {
		apply_config_rule_overrides(&rules, cfg.lint.rules)
	}
	return rules
}

@(private = "file")
_append_plugin_rule_overrides :: proc(dst: ^Plugin_Rule_Overrides, entries: []config.Lint_Rule_Override) {
	if dst == nil || len(entries) == 0 {
		return
	}
	for entry in entries {
		if entry.name != "*" && entry.name != "plugin/*" && !strings.has_prefix(entry.name, "plugin/") {
			continue
		}
		sev := _config_to_rule_severity(entry.severity)
		// Update existing matching pattern in-place if present so later overrides cleanly replace earlier ones
		// while preserving exact precedence order when a broader glob precedes a specific rule.
		if int(dst.count) < MAX_PLUGIN_RULE_OVERRIDES {
			dst.items[dst.count] = lint_core.Rule_Override{
				pattern  = entry.name,
				span     = entry.name_span,
				severity = sev,
			}
			dst.count += 1
		}
	}
}

// Resolve effective per-file lint options by layering `[lint]`, matching `[[overrides]]`
// `[overrides.lint]`, and CLI domain mask (`cli_parts`).
@(require_results)
resolve_file_options :: proc(
	cfg: ^config.Config,
	base_rules: ^lint_core.Rule_Config,
	rel_path: string,
	cli_parts: lint_core.Lint_Domain_Mask,
) -> File_Lint_Options {
	rules := base_rules^ if base_rules != nil else lint_core.default_rule_config()
	plugin_rules: Plugin_Rule_Overrides

	parts := lint_core.Lint_Domain_Mask{.Rules, .Arch, .Plugins}
	if cfg == nil || !cfg.has_lint {
		parts = lint_core.LINT_PARTS_ALL
	} else {
		if cfg.lint.type_aware {
			parts += {.Type_Aware}
		}
		if cfg.lint.typos {
			parts += {.Typos}
		}
		if cfg.lint.unused {
			parts += {.Unused}
		}
		if len(cfg.lint.rules) > 0 {
			_append_plugin_rule_overrides(&plugin_rules, cfg.lint.rules)
		}
	}

	wae := cfg.lint.warnings_as_errors if (cfg != nil && cfg.has_lint) else false
	ignore_words := cfg.lint.ignore_words if (cfg != nil && cfg.has_lint) else nil
	comp := cfg.lint.complexity if (cfg != nil && cfg.has_lint && cfg.lint.complexity.cognitive_warn > 0) else config.default_lint_complexity_config()

	if cfg != nil && len(cfg.overrides) > 0 && len(rel_path) > 0 {
		for ov in cfg.overrides {
			if !ov.has_lint {
				continue
			}
			if !_override_matches_path(ov.files, rel_path) {
				continue
			}
			if ov.lint.has_type_aware {
				if ov.lint.type_aware {
					parts += {.Type_Aware}
				} else {
					parts -= {.Type_Aware}
				}
			}
			if ov.lint.has_typos {
				if ov.lint.typos {
					parts += {.Typos}
				} else {
					parts -= {.Typos}
				}
			}
			if ov.lint.has_warnings_as_errors {
				wae = ov.lint.warnings_as_errors
			}
			if ov.lint.has_complexity {
				c := ov.lint.complexity
				if c.has_cognitive_warn {
					comp.cognitive_warn = c.cognitive_warn
				}
				if c.has_cognitive_error {
					comp.cognitive_error = c.cognitive_error
				}
				if c.has_nesting_warn {
					comp.nesting_warn = c.nesting_warn
				}
				if c.has_nesting_error {
					comp.nesting_error = c.nesting_error
				}
			}
			if len(ov.lint.rules) > 0 {
				apply_config_rule_overrides(&rules, ov.lint.rules)
				_append_plugin_rule_overrides(&plugin_rules, ov.lint.rules)
			}
		}
	}

	// Defensive clamp for layered partial overrides so warn <= error always holds.
	if comp.cognitive_error < comp.cognitive_warn {
		comp.cognitive_error = comp.cognitive_warn
	}
	if comp.nesting_error < comp.nesting_warn {
		comp.nesting_error = comp.nesting_warn
	}

	// CLI flags (--only / --no-*) always restrict active parts.
	parts &= cli_parts

	return File_Lint_Options{
		rules              = rules,
		complexity         = comp,
		plugin_rules       = plugin_rules,
		ignore_words       = ignore_words,
		parts              = parts,
		warnings_as_errors = wae,
	}
}

// =============================================================================
// Single-File Lint Entry Point (Single Parse, P11 Scratch Arena Reuse)
// =============================================================================

// Lint a single in-memory source buffer for `dialect` using a single parse pass.
// Reuses `scratch_arena` (P11) via temp_begin/temp_end with aliasing guards.
// Returns the number of syntax errors produced during parsing (for auto-fix regression guarding).
lint_file_source :: proc(
	src: string,
	file_path: string,
	dialect: File_Dialect,
	opts: File_Lint_Options,
	plugin_host: ^lint_plugin.Plugin_Host,
	bag: ^diag.Diag_Bag,
	scratch_arena: ^arena.Arena = nil,
	alloc := context.allocator,
	source_id: sp.Source_Id = sp.SOURCE_ID_FIRST,
) -> (syntax_errors: int) {
	if bag == nil || dialect == .Unknown {
		return 0
	}
	if uint(len(src)) > uint(sp.MAX_SOURCE_LEN) {
		return 0
	}
	if bag.allocator.procedure == nil && cap(bag.items) == 0 {
		bag.truncated = true
		return 0
	}

	// P11 aliasing guard: borrow scratch_arena only when it does not alias bag or caller alloc.
	use_ext_scratch :=
		scratch_arena != nil &&
		bag.allocator.data != rawptr(scratch_arena) &&
		alloc.data != rawptr(scratch_arena)

	if use_ext_scratch {
		tmp := arena.temp_begin(scratch_arena)
		defer arena.temp_end(tmp)
		return _lint_file_source_with_arena(src, file_path, dialect, opts, plugin_host, bag, scratch_arena, alloc, source_id)
	}

	local_arena: arena.Arena
	if a_err := arena.init(&local_arena, {mode = .Growing_VM}); a_err != nil {
		bag.truncated = true
		return 0
	}
	defer arena.destroy(&local_arena)
	return _lint_file_source_with_arena(src, file_path, dialect, opts, plugin_host, bag, &local_arena, alloc, source_id)
}

@(private = "file")
_lint_file_source_with_arena :: proc(
	src: string,
	file_path: string,
	dialect: File_Dialect,
	opts: File_Lint_Options,
	plugin_host: ^lint_plugin.Plugin_Host,
	bag: ^diag.Diag_Bag,
	work_arena: ^arena.Arena,
	alloc: mem.Allocator,
	source_id: sp.Source_Id,
) -> (syntax_errors: int) {
	// Collect all diagnostics into a temporary bag backed by `work_arena` (zero heap alloc on
	// clean files) and deep-clone all surviving items into `bag` before unwinding `work_arena`.
	work_bag: diag.Diag_Bag
	if init_err := diag.bag_init(&work_bag, diag.Bag_Options{
		max_diagnostics = bag.max_diagnostics,
		unlimited       = bag.unlimited,
	}, arena.allocator(work_arena)); init_err != .None {
		bag.truncated = true
		return 0
	}
	work_bag.owns_cloned_strings = true

	desc := _source_descriptor_for_dialect(dialect, file_path)
	sf, sf_err := source.from_string(source_id, file_path, src, desc)
	if sf_err != nil {
		return 0
	}

	rules_local := opts.rules
	run_rules := .Rules in opts.parts
	run_typos := (.Typos in opts.parts) && lint_core.rule_enabled(&rules_local, .Typos_No_Misspelling)
	run_plugins := (.Plugins in opts.parts) && plugin_host != nil && _plugin_host_matches_dialect(plugin_host, dialect)

	plugin_tokens: []lint_plugin.Mimir_Plugin_Token

	js_complexity := lint_js.Complexity_Thresholds{
		cognitive_warn  = opts.complexity.cognitive_warn,
		cognitive_error = opts.complexity.cognitive_error,
		nesting_warn    = opts.complexity.nesting_warn,
		nesting_error   = opts.complexity.nesting_error,
	}

	switch dialect {
	case .Unknown:
		return 0

	case .JS, .TS, .JSX, .TSX:
		parse_res := parser.parse(
			work_arena,
			&sf,
			&work_bag,
			parser.Parse_Options{
				skip_module_record = true,
				retain_tokens      = run_plugins,
				recovery_mode      = .Sync_Statements,
			},
		)
		syntax_errors = int(work_bag.error_count)

		if run_rules && parse_res.program != nil {
			is_ts := dialect == .TS || dialect == .TSX
			is_jsx := dialect == .JSX || dialect == .TSX
			is_svelte_mod := _is_svelte_module_path(file_path)

			js_opts := lint_js.JS_Lint_Options{
				rules      = &rules_local,
				complexity = js_complexity,
				is_ts      = is_ts,
				is_jsx     = is_jsx,
			}
			if is_svelte_mod {
				js_opts.extra_globals = SVELTE_EXTRA_GLOBALS[:]
			}

			run_react := !is_svelte_mod && lint_react.classify_program(parse_res.program, is_jsx, &rules_local) != {}
			need_sem :=
				lint_js.needs_semantic(&rules_local, false) ||
				(run_react && lint_react.needs_semantic(parse_res.program, is_jsx, &rules_local))

			shared_sem: semantic.Semantic
			shared_sem_ptr: ^semantic.Semantic
			if need_sem {
				sem_res := semantic.analyze(
					work_arena,
					parse_res.program,
					nil,
					{
						skip_syntax_checks = true,
						skip_class_table   = true,
					},
				)
				shared_sem = sem_res.semantic
				shared_sem_ptr = &shared_sem
			}

			lint_js.lint_program(parse_res.program, shared_sem_ptr, src, &sf, js_opts, &work_bag, work_arena, alloc)

			if run_react {
				react_opts := lint_react.React_Lint_Options{
					rules  = &rules_local,
					is_ts  = is_ts,
					is_jsx = is_jsx,
				}
				lint_react.lint_program(parse_res.program, shared_sem_ptr, src, &sf, react_opts, &work_bag, work_arena, alloc)
			}
		}

		if run_plugins && len(parse_res.tokens) > 0 {
			plugin_tokens = _build_plugin_tokens(work_arena, parse_res.tokens)
		}

	case .D_TS:
		// Skip JS/Web/Type-Aware lint rules on .d.ts declaration files to avoid noise.
		// Still allow typos and plugins when enabled.

	case .Svelte:
		parse_res := svelte.parse(work_arena, &sf, &work_bag, svelte.SVELTE_OPTIONS_DEFAULT)
		syntax_errors = int(work_bag.error_count)

		if run_rules && parse_res.doc != nil {
			lint_web.lint_svelte(parse_res.doc, src, &sf, lint_web.Web_Lint_Options{rules = &rules_local}, &work_bag, work_arena, alloc)

			// Lint embedded instance, module, and any extra <script> blocks using the already-parsed ASTs.
			// Note: svelte.parse parses scripts via parser.parse_section, so AST node spans are ALREADY
			// in host coordinates (prog.source_desc.base_offset == body_span.start) -> pass base_offset = 0.
			_lint_svelte_scripts(parse_res.doc, src, &sf, &rules_local, js_complexity, &work_bag, work_arena, alloc)
		}

	case .Astro:
		parse_res := astro.parse(work_arena, &sf, &work_bag, astro.ASTRO_OPTIONS_DEFAULT)
		syntax_errors = int(work_bag.error_count)

		if run_rules && parse_res.doc != nil {
			lint_web.lint_astro(parse_res.doc, src, &sf, lint_web.Web_Lint_Options{rules = &rules_local}, &work_bag, work_arena, alloc)

			// Lint frontmatter TS program (already in host coordinates from parse_section -> base_offset = 0).
			if parse_res.doc.frontmatter != nil && parse_res.doc.frontmatter.program != nil {
				fm := parse_res.doc.frontmatter
				fm_used_names: []string
				if lint_core.rule_enabled(&rules_local, .No_Unused_Vars) {
					fm_used_names = _collect_astro_template_used_names(parse_res.doc, work_arena)
				}
				lint_js.lint_program(
					fm.program,
					nil,
					fm.raw,
					&sf,
					lint_js.JS_Lint_Options{
						rules                = &rules_local,
						complexity           = js_complexity,
						extra_globals        = ASTRO_FRONTMATTER_GLOBALS[:],
						template_used_names  = fm_used_names,
						base_offset          = 0,
						is_embedded          = false,
						is_astro_frontmatter = true,
						is_ts                = true,
					},
					&work_bag,
					work_arena,
					alloc,
				)
			}

			// Lint inline/processed <script> blocks (injecting any define:vars names as extra_globals).
			// Bundled modules (`Processed_Module`), `<script type="module">` (`Module_JS`), and IIFE-wrapped
			// `<script define:vars>` are isolated scopes with no template access, so top-level unused vars
			// are flagged (`is_embedded = false`). Classic global `<script is:inline>` without `define:vars`
			// stays `is_embedded = true` so global handlers (e.g. `onclick="..."`) do not false-positive.
			for sc in parse_res.doc.scripts {
				if sc == nil || sc.program == nil {
					continue
				}
				dv_globals := _extract_astro_define_vars_names(work_arena, sc.attrs)
				is_ts := source.descriptor_is_ts(sc.program.source_desc)
				is_classic_inline := sc.script_kind == .Inline_JS && !sc.has_define_vars
				lint_js.lint_program(
					sc.program,
					nil,
					sc.raw,
					&sf,
					lint_js.JS_Lint_Options{
						rules         = &rules_local,
						complexity    = js_complexity,
						extra_globals = dv_globals,
						base_offset   = 0,
						is_embedded   = is_classic_inline,
						is_ts         = is_ts,
					},
					&work_bag,
					work_arena,
					alloc,
				)
			}
		}

	case .HTML:
		// `work_bag` is local and deep-cloned into `bag` before `work_arena` is rewound/destroyed.
		html_scratch := (^arena.Arena)(rawptr(work_arena))
		parse_res := html.parse(html_scratch, &sf, &work_bag, html.HTML_OPTIONS_DEFAULT)
		syntax_errors = int(work_bag.error_count)
		if run_rules && parse_res.doc != nil {
			lint_web.lint_html(parse_res.doc, src, &sf, lint_web.Web_Lint_Options{rules = &rules_local}, &work_bag, work_arena, alloc)
		}

	case .CSS:
		parse_res := css_parser.parse(work_arena, &sf, &work_bag)
		syntax_errors = int(work_bag.error_count)
		if run_rules && parse_res.sheet != nil {
			lint_web.lint_css(parse_res.sheet, src, &sf, lint_web.Web_Lint_Options{rules = &rules_local}, &work_bag, work_arena, alloc)
		}

	case .JSON, .JSONC:
		jopts := json.JSON_OPTIONS_JSONC if dialect == .JSONC else json.JSON_OPTIONS_STRICT
		jopts.reject_duplicate_keys = true
		_ = json.parse(work_arena, &sf, &work_bag, jopts)
		syntax_errors = int(work_bag.error_count)
		if run_rules {
			lint_js.lint_hardcoded_secrets(src, &sf, &rules_local, &work_bag, 0, alloc)
		}

	case .TOML:
		_ = toml.parse(work_arena, &sf, &work_bag)
		syntax_errors = int(work_bag.error_count)
		if run_rules {
			lint_js.lint_hardcoded_secrets(src, &sf, &rules_local, &work_bag, 0, alloc)
		}

	case .YAML:
		_ = yaml.parse(work_arena, &sf, &work_bag)
		syntax_errors = int(work_bag.error_count)
		if run_rules {
			lint_js.lint_hardcoded_secrets(src, &sf, &rules_local, &work_bag, 0, alloc)
		}

	case .XML:
		_ = xml.parse(work_arena, &sf, &work_bag, xml.XML_OPTIONS_DEFAULT)
		syntax_errors = int(work_bag.error_count)
		if run_rules {
			lint_js.lint_hardcoded_secrets(src, &sf, &rules_local, &work_bag, 0, alloc)
		}

	case .Markdown:
		_ = md.parse(work_arena, &sf, &work_bag)
		syntax_errors = int(work_bag.error_count)
		if run_rules {
			lint_js.lint_hardcoded_secrets(src, &sf, &rules_local, &work_bag, 0, alloc)
		}
	}

	// Typos check (dialect-aware, zero-FP).
	if run_typos {
		if typos_sev, ok := lint_core.to_diag_severity(lint_core.rule_severity(&rules_local, .Typos_No_Misspelling)); ok {
			lint_typos.lint_typos(
				src,
				dialect_to_typos(dialect),
				&sf,
				lint_typos.Typos_Options{
					severity     = typos_sev,
					ignore_words = opts.ignore_words,
				},
				&work_bag,
				work_arena,
				alloc,
			)
		}
	}

	// Native Odin plugins (C-ABI v1).
	if run_plugins {
		plug_rules_local := opts.plugin_rules
		plug_ovs := plug_rules_local.items[:plug_rules_local.count]
		lint_plugin.plugin_host_run_file(
			plugin_host,
			file_path,
			src,
			dialect_to_plugin_id(dialect),
			plugin_tokens,
			&sf,
			&rules_local,
			&work_bag,
			alloc,
			plug_ovs,
		)
	}

	// Apply inline suppressions unless deferred by `lint_workspace` until after Step B/C merge.
	if !opts.defer_suppressions {
		_ = lint_core.apply_suppressions(
			src,
			&sf,
			&work_bag,
			opts.parts,
			&rules_local,
			work_arena,
			alloc,
			_dialect_to_suppression_mode(dialect),
		)
	}

	// Deep-clone all surviving diagnostics into caller's bag before unwinding `work_arena`.
	if len(work_bag.items) > 0 {
		if merge_err := diag.bag_merge_cloned(bag, &work_bag); merge_err != .None {
			bag.truncated = true
		}
	}
	if work_bag.truncated {
		bag.truncated = true
	}

	return syntax_errors
}

// =============================================================================
// Single-File Auto-Fix Entry Point
// =============================================================================

@(private = "file")
_Fix_Cb_Ctx :: struct {
	file_path:     string,
	dialect:       File_Dialect,
	opts:          File_Lint_Options,
	plugin_host:   ^lint_plugin.Plugin_Host,
	scratch_arena: ^arena.Arena,
	alloc:         mem.Allocator,
}

@(private = "file")
_fix_loop_cb :: proc(src: string, user_data: rawptr, bag: ^diag.Diag_Bag) -> (syntax_errors: int) {
	ctx := (^_Fix_Cb_Ctx)(user_data)
	return lint_file_source(
		src,
		ctx.file_path,
		ctx.dialect,
		ctx.opts,
		ctx.plugin_host,
		bag,
		ctx.scratch_arena,
		ctx.alloc,
	)
}

// Run multi-pass auto-fix convergence on a single file using `lint_core.run_fix_loop`.
// Automatically strips `.Type_Aware` and `.Unused` from suppression checks during the per-file
// fix loop so cross-domain suppression comments are never falsely deleted.
@(require_results)
lint_and_fix_file :: proc(
	src: string,
	file_path: string,
	dialect: File_Dialect,
	opts: File_Lint_Options,
	fix_mode: lint_core.Fix_Mode,
	plugin_host: ^lint_plugin.Plugin_Host,
	scratch_arena: ^arena.Arena = nil,
	alloc := context.allocator,
) -> lint_core.Fix_Pass_Result {
	if fix_mode == .None || dialect == .Unknown {
		return lint_core.Fix_Pass_Result{output = src}
	}

	fix_opts := opts
	fix_opts.defer_suppressions = false
	fix_opts.parts -= {.Type_Aware, .Unused, .Arch}

	cb_ctx := _Fix_Cb_Ctx{
		file_path     = file_path,
		dialect       = dialect,
		opts          = fix_opts,
		plugin_host   = plugin_host,
		scratch_arena = scratch_arena,
		alloc         = alloc,
	}

	// Pass `nil` as `run_fix_loop`'s scratch_arena so its internal `bag` allocates on `alloc`
	// instead of aliasing `cb_ctx.scratch_arena` — letting `lint_file_source` reuse `scratch_arena`
	// via P11 temp_begin/temp_end on every fix iteration without per-pass mmap/munmap.
	return lint_core.run_fix_loop(src, fix_mode, _fix_loop_cb, &cb_ctx, alloc, nil)
}

// =============================================================================
// Workspace Multi-File Parallel Orchestrator
// =============================================================================

@(private = "file")
_Lint_Pool_Shared :: struct {
	targets:     []Workspace_Target,
	results:     []Workspace_File_Result,
	fix_mode:    lint_core.Fix_Mode,
	write_fixes: bool,
	plugin_host: ^lint_plugin.Plugin_Host,
	alloc:       mem.Allocator,
	next_idx:    int, // atomic work cursor across workers
}

@(private = "file")
_Lint_Worker :: struct #align(64) {
	shared: ^_Lint_Pool_Shared,
}

#assert(align_of(_Lint_Worker) == 64)

// Release all memory owned by `res` and zero `res^`.
workspace_lint_result_destroy :: proc(res: ^Workspace_Lint_Result) {
	if res == nil {
		return
	}
	alloc := res._alloc
	for &f in res.files {
		_destroy_file_result(&f, alloc)
	}
	if res.files != nil {
		delete(res.files, alloc)
	}
	for &f in res.extra_files {
		_destroy_file_result(&f, alloc)
	}
	if res.extra_files != nil {
		delete(res.extra_files, alloc)
	}
	res^ = {}
}

// Execute the full multi-file parallel lint pipeline:
//   Step A: Parallel worker pool (per-file parse, rules, typos, plugins, optional --fix) with
//           ONE reusable P11 scratch_arena per worker thread.
//   Step B: Whole-program type-aware pass (`ts/*`) when `.Type_Aware` is active.
//   Step C: Whole-project Knip unused-code pass (`unused/*`) when `.Unused` is active.
//   Step D: Unified per-file inline suppressions (zero false X12999 across domains!),
//           `warnings_as_errors` promotion, and deterministic sorting/deduplication.
@(require_results)
lint_workspace :: proc(
	opts: Workspace_Lint_Options,
	alloc := context.allocator,
) -> Workspace_Lint_Result {
	res := Workspace_Lint_Result{
		_alloc = alloc,
	}

	n := len(opts.targets)
	if n > 0 {
		files, f_err := make([]Workspace_File_Result, n, alloc)
		if f_err != .None {
			res.io_errors = 1
			return res
		}
		res.files = files

		for t, idx in opts.targets {
			res.files[idx].abs_path = t.abs_path
			res.files[idx].rel_path = t.rel_path
			res.files[idx].source_id = sp.Source_Id(idx + 1)
		}

		// --- Step A: Per-File Parallel Worker Pool (P11 reusable scratch_arena per worker) ---
		shared := _Lint_Pool_Shared{
			targets     = opts.targets,
			results     = res.files,
			fix_mode    = opts.fix_mode,
			write_fixes = opts.write_fixes,
			plugin_host = opts.plugin_host,
			alloc       = alloc,
		}

		worker_count := _resolve_worker_count(opts.threads, n)
		workers, w_err := make([]_Lint_Worker, worker_count, alloc)
		if w_err != .None {
			// Fallback: run serially on calling thread with stack worker.
			w0 := _Lint_Worker{shared = &shared}
			_lint_worker_entry(&w0)
		} else {
			defer delete(workers, alloc)
			for i in 0 ..< worker_count {
				workers[i].shared = &shared
			}

			if worker_count == 1 {
				_lint_worker_entry(&workers[0])
			} else {
				spawn_count := worker_count - 1
				threads, t_err := make([]^thread.Thread, spawn_count, alloc)
				if t_err != .None {
					_lint_worker_entry(&workers[0])
				} else {
					defer delete(threads, alloc)
					for i in 0 ..< spawn_count {
						threads[i] = thread.create_and_start_with_data(&workers[i + 1], _lint_worker_entry)
					}
					// Worker 0 executes on the calling thread to save one OS thread spawn/join.
					_lint_worker_entry(&workers[0])
					for th in threads {
						if th != nil {
							thread.join(th)
							thread.destroy(th)
						}
					}
				}
			}
		}
	}

	// Single reusable scratch arena for Step B, Step C, and Step D on the coordinator thread.
	coord_scratch: arena.Arena
	has_coord_scratch := arena.init(&coord_scratch, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 4 * mem.Megabyte,
		commit_size  = 64 * mem.Kilobyte,
	}) == nil
	defer if has_coord_scratch {
		arena.destroy(&coord_scratch)
	}
	scratch_ptr := &coord_scratch if has_coord_scratch else nil

	// Build normalized abs_path -> target_idx lookup for routing Step B & Step C diagnostics.
	abs_to_target, m_err := make(map[string]int, max(16, n * 2), alloc)
	if m_err != .None {
		res.io_errors += 1
		return res
	}
	defer delete(abs_to_target)

	norm_paths, np_err := make([]string, n, alloc)
	if np_err != .None {
		res.io_errors += 1
		return res
	}
	defer {
		for p in norm_paths {
			if len(p) > 0 {
				delete(p, alloc)
			}
		}
		delete(norm_paths, alloc)
	}

	for t, idx in opts.targets {
		norm := _normalize_path_slashes_alloc(t.abs_path, scratch_ptr, alloc)
		norm_paths[idx] = norm
		abs_to_target[norm] = idx
	}

	opts_local := opts

	// --- Step B: Whole-Program Type-Aware Pass (`ts/*`) ---
	if .Type_Aware in opts_local.parts {
		_run_type_aware_pass(&opts_local, res.files, abs_to_target, scratch_ptr, alloc)
	}

	// --- Step C: Whole-Project Graph Passes (`unused/*` + `arch/*`, single shared parse) ---
	extra_list, ex_err := make([dynamic]Workspace_File_Result, 0, 4, alloc)
	if ex_err == .None {
		if len(opts_local.project_root) > 0 && ((.Unused in opts_local.parts) || (.Arch in opts_local.parts)) {
			_run_graph_passes(&opts_local, res.files, abs_to_target, &extra_list, scratch_ptr, alloc)
		}
		if len(extra_list) > 1 {
			slice.sort_by(extra_list[:], proc(a, b: Workspace_File_Result) -> bool {
				if a.rel_path != b.rel_path {
					return a.rel_path < b.rel_path
				}
				return a.abs_path < b.abs_path
			})
		}
		for &ef, eidx in extra_list {
			ef.source_id = sp.Source_Id(n + eidx + 1)
			for &d in ef.diags.items {
				d.source_id = ef.source_id
			}
		}
		res.extra_files = extra_list[:]
	}

	// --- Step D: Unified Inline Suppressions, warnings_as_errors & Deterministic Sort/Dedup ---
	for &slot, idx in res.files {
		t := &opts.targets[idx]
		if slot.has_io_error {
			res.io_errors += 1
			continue
		}
		res.files_linted += 1
		if slot.fixed {
			res.files_fixed += 1
			res.edits_applied += slot.edits_applied
		}

		if has_coord_scratch {
			arena.reset(&coord_scratch)
		}
		if slot._source_released && len(slot.diags.items) > 0 {
			_ensure_slot_source_text(&slot, t.abs_path, alloc)
		}
		if !slot._source_released {
			sf, sf_err := source.from_string(slot.source_id, slot.rel_path, slot.source_text, {})
			if sf_err == nil {
				rules_local := t.opts.rules
				_ = lint_core.apply_suppressions(
					slot.source_text,
					&sf,
					&slot.diags,
					t.opts.parts,
					&rules_local,
					scratch_ptr,
					alloc,
					_dialect_to_suppression_mode(t.dialect),
				)
			}
		}

		if t.opts.warnings_as_errors {
			_promote_warnings_to_errors(&slot.diags)
		}
		diag.bag_sort_and_dedup(&slot.diags)

		res.total_errors += int(slot.diags.error_count)
		res.total_warnings += int(slot.diags.warning_count)
	}

	for &ef in res.extra_files {
		if has_coord_scratch {
			arena.reset(&coord_scratch)
		}
		if len(ef.source_text) > 0 {
			sf, sf_err := source.from_string(ef.source_id, ef.rel_path, ef.source_text, {})
			if sf_err == nil {
				rules_local := opts.base_rules
				_ = lint_core.apply_suppressions(
					ef.source_text,
					&sf,
					&ef.diags,
					opts.parts & {.Unused, .Arch},
					&rules_local,
					scratch_ptr,
					alloc,
					_dialect_to_suppression_mode(detect_dialect(ef.rel_path)),
				)
			}
		}
		if opts.warnings_as_errors {
			_promote_warnings_to_errors(&ef.diags)
		}
		diag.bag_sort_and_dedup(&ef.diags)

		res.total_errors += int(ef.diags.error_count)
		res.total_warnings += int(ef.diags.warning_count)
	}

	return res
}

// =============================================================================
// Internal Worker Pool & Pass Orchestration
// =============================================================================

@(private = "file")
_LINT_MAX_WORKERS_CAP :: 32

@(private = "file", require_results)
_resolve_worker_count :: proc(requested_threads: int, file_count: int) -> int {
	if file_count <= 1 {
		return 1
	}
	cores := os.get_processor_core_count()
	if cores <= 0 {
		cores = _LINT_FALLBACK_CORES
	}
	if requested_threads <= 0 {
		return min(file_count, clamp(cores, 1, _LINT_AUTO_MAX_WORKERS))
	}
	hard_cap := min(max(cores * 2, 16), _LINT_MAX_WORKERS_CAP)
	return min(file_count, clamp(requested_threads, 1, hard_cap))
}

@(private = "file", require_results)
_has_suppression_directive :: proc(src: string) -> bool {
	return strings.contains(src, "mimir-lint-disable") || strings.contains(src, "mimir-lint-enable")
}

@(private = "file")
_ensure_slot_source_text :: proc(slot: ^Workspace_File_Result, abs_path: string, alloc: mem.Allocator) {
	if slot == nil || !slot._source_released || slot.has_io_error {
		return
	}
	raw, r_err := source.read_file_bounded(abs_path, MAX_FMT_LINT_FILE_BYTES, alloc)
	if r_err != .None {
		return
	}
	if !utf8.valid_string(string(raw)) {
		if len(raw) > 0 {
			delete(raw, alloc)
		}
		return
	}
	slot.source_text = string(raw)
	slot._source_released = false
}

// Hard cap on input source file size (32 MiB) for `mimir lint` to prevent unbounded RAM allocation.
MAX_FMT_LINT_FILE_BYTES :: 32 * 1024 * 1024

@(private = "file")
_LINT_MAX_SYMLINK_HOPS :: 40

@(private = "file", require_results)
_lint_resolve_symlink_target :: proc(
	path: string,
	allocator: mem.Allocator,
) -> (resolved: string, owned: bool, err: os.Error) {
	cur := path
	cur_owned := false
	for _ in 0 ..< _LINT_MAX_SYMLINK_HOPS {
		fi, st_err := os.stat_do_not_follow_links(cur, allocator)
		if st_err != nil {
			if st_err == .Not_Exist {
				return cur, cur_owned, nil
			}
			if cur_owned {
				delete(cur, allocator)
			}
			return "", false, st_err
		}
		is_link := fi.type == .Symlink
		os.file_info_delete(fi, allocator)
		if !is_link {
			return cur, cur_owned, nil
		}
		target, rl_err := os.read_link(cur, allocator)
		if rl_err != nil {
			if cur_owned {
				delete(cur, allocator)
			}
			return "", false, rl_err
		}
		next := target
		if !os.is_absolute_path(target) {
			parent := os.dir(cur)
			if len(parent) > 0 {
				joined, j_err := os.join_path({parent, target}, allocator)
				delete(target, allocator)
				if j_err != .None {
					if cur_owned {
						delete(cur, allocator)
					}
					return "", false, .Unknown
				}
				next = joined
			}
		}
		if cur_owned {
			delete(cur, allocator)
		}
		cur = next
		cur_owned = true
	}
	if cur_owned {
		delete(cur, allocator)
	}
	return "", false, .Unknown
}

@(private = "file", require_results)
_lint_write_all :: proc(f: ^os.File, data: []u8) -> bool {
	off := 0
	for off < len(data) {
		n, werr := os.write(f, data[off:])
		if werr != nil || n <= 0 {
			return false
		}
		off += n
	}
	return true
}

// Atomically write `content` to `dst_path` via sibling temp file + permission preservation + rename.
// Cleans up the temporary file on any error and NEVER truncates `dst_path` in place.
@(private = "package", require_results)
_lint_atomic_write_file :: proc(
	dst_path: string,
	content: string,
	allocator: mem.Allocator,
) -> os.Error {
	real_dst, dst_owned, link_err := _lint_resolve_symlink_target(dst_path, allocator)
	if link_err != nil {
		return link_err
	}
	defer if dst_owned {
		delete(real_dst, allocator)
	}

	perm := os.Permissions_Read_All + {.Write_User}
	if fi, st_err := os.stat(real_dst, allocator); st_err == nil {
		perm = fi.mode
		os.file_info_delete(fi, allocator)
		// Respect existing file's write permissions: POSIX rename() would otherwise overwrite 0444 files.
		chk_f, chk_err := os.open(real_dst, {.Write})
		if chk_err != nil {
			return chk_err
		}
		_ = os.close(chk_f)
	}

	parent := os.dir(real_dst)
	if len(parent) == 0 {
		parent = "."
	}

	tmp_file, create_err := os.create_temp_file(parent, ".mimir-lint-fix-*.tmp")
	if create_err != nil {
		return create_err
	}

	tmp_path, clone_err := strings.clone(os.name(tmp_file), allocator)
	if clone_err != .None {
		_ = os.remove(os.name(tmp_file))
		_ = os.close(tmp_file)
		return clone_err
	}
	defer delete(tmp_path, allocator)

	write_ok := _lint_write_all(tmp_file, transmute([]u8)content)
	if write_ok {
		_ = os.fchange_mode(tmp_file, perm)
	}
	close_err := os.close(tmp_file)
	if !write_ok || close_err != nil {
		_ = os.remove(tmp_path)
		return close_err if close_err != nil else .Unknown
	}

	if ren_err := os.rename(tmp_path, real_dst); ren_err != nil {
		_ = os.remove(tmp_path)
		return ren_err
	}
	return nil
}

@(private = "file")
_lint_worker_entry :: proc(data: rawptr) {
	w := (^_Lint_Worker)(data)
	shared := w.shared
	alloc := shared.alloc

	// ONE reusable P11 scratch_arena per worker thread (never per-file VM allocation!).
	scratch: arena.Arena
	if a_err := arena.init(&scratch, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 4 * mem.Megabyte,
		commit_size  = 64 * mem.Kilobyte,
	}); a_err != nil {
		for {
			idx := sync.atomic_add(&shared.next_idx, 1)
			if idx >= len(shared.targets) {
				break
			}
			slot := &shared.results[idx]
			slot.has_io_error = true
			slot.read_err, _ = strings.clone("out of memory", alloc)
		}
		return
	}
	defer arena.destroy(&scratch)

	for {
		idx := sync.atomic_add(&shared.next_idx, 1)
		if idx >= len(shared.targets) {
			break
		}

		arena.reset(&scratch)

		target := &shared.targets[idx]
		slot := &shared.results[idx]

		raw_bytes, r_err := source.read_file_bounded(target.abs_path, MAX_FMT_LINT_FILE_BYTES, alloc)
		if r_err != .None {
			slot.has_io_error = true
			if r_err == .Too_Large {
				slot.read_err, _ = strings.clone("file exceeds maximum supported size (32 MiB)", alloc)
			} else {
				slot.read_err, _ = strings.clone(source.bounded_read_error_string(r_err), alloc)
			}
			continue
		}

		src := string(raw_bytes)
		if !utf8.valid_string(src) {
			delete(raw_bytes, alloc)
			slot.has_io_error = true
			slot.read_err, _ = strings.clone("invalid UTF-8 encoding", alloc)
			continue
		}

		if init_err := diag.bag_init(&slot.diags, diag.Bag_Options{unlimited = true}, alloc); init_err != .None {
			delete(raw_bytes, alloc)
			slot.has_io_error = true
			slot.read_err, _ = strings.clone("out of memory", alloc)
			continue
		}
		slot.diags.owns_cloned_strings = true

		// Optional auto-fix pass before final diagnostic collection.
		if shared.fix_mode != .None {
			fix_res := lint_and_fix_file(
				src,
				target.rel_path,
				target.dialect,
				target.opts,
				shared.fix_mode,
				shared.plugin_host,
				&scratch,
				alloc,
			)
			if fix_res.changed {
				if shared.write_fixes {
					if w_err := _lint_atomic_write_file(target.abs_path, fix_res.output, alloc); w_err != nil {
						if len(fix_res.output) > 0 {
							delete(fix_res.output, alloc)
						}
						slot.source_text = src
						slot.has_io_error = true
						slot.write_err, _ = strings.clone(os.error_string(w_err), alloc)
						continue
					}
				}
				delete(raw_bytes, alloc)
				src = fix_res.output
				slot.fixed = true
				slot.edits_applied = fix_res.edits_applied
			}
			arena.reset(&scratch)
		}

		slot.source_text = src

		// Defer inline suppressions to Step D so cross-domain ts/* & unused/* diags never cause false X12999.
		file_opts := target.opts
		file_opts.defer_suppressions = true

		slot.syntax_errors = lint_file_source(
			src,
			target.rel_path,
			target.dialect,
			file_opts,
			shared.plugin_host,
			&slot.diags,
			&scratch,
			alloc,
			slot.source_id,
		)

		// Release source buffer on clean files with no fixes, diagnostics, or suppression directives
		// to keep workspace peak RSS bounded; later passes re-read lazily only if they emit a diag.
		if !slot.fixed && len(slot.diags.items) == 0 && !_has_suppression_directive(src) {
			if len(slot.source_text) > 0 {
				delete(slot.source_text, alloc)
				slot.source_text = ""
			}
			slot._source_released = true
		}
	}
}

@(private = "file")
_MAX_TS_FIX_PASSES :: 3

@(private = "file")
_TA_Overlay_FS :: struct {
	base:          resolver.FS_Hooks,
	files:         []Workspace_File_Result,
	abs_to_target: ^map[string]int,
}

@(private = "file")
_ta_overlay_file_exists :: proc(ud: rawptr, path: string) -> bool {
	ctx := (^_TA_Overlay_FS)(ud)
	return ctx.base.file_exists(ctx.base.user_data, path)
}

@(private = "file")
_ta_overlay_dir_exists :: proc(ud: rawptr, path: string) -> bool {
	ctx := (^_TA_Overlay_FS)(ud)
	return ctx.base.dir_exists(ctx.base.user_data, path)
}

@(private = "file")
_ta_overlay_read_file :: proc(ud: rawptr, path: string, a: ^arena.Arena) -> (string, bool) {
	ctx := (^_TA_Overlay_FS)(ud)
	if a != nil && ctx.abs_to_target != nil {
		tmp := arena.temp_begin(a)
		norm := resolver.normalize_path(a, path)
		tidx, found := ctx.abs_to_target^[norm]
		arena.temp_end(tmp)
		if found && tidx >= 0 && tidx < len(ctx.files) && !ctx.files[tidx].has_io_error && !ctx.files[tidx]._source_released {
			if len(ctx.files[tidx].source_text) == 0 {
				return "", true
			}
			if cloned, err := arena.alloc_string(a, ctx.files[tidx].source_text); err == nil {
				return cloned, true
			}
			return "", false
		}
	}
	return ctx.base.read_file(ctx.base.user_data, path, a)
}

@(private = "file")
_ta_overlay_realpath :: proc(ud: rawptr, path: string, a: ^arena.Arena) -> (string, bool) {
	ctx := (^_TA_Overlay_FS)(ud)
	return ctx.base.realpath(ctx.base.user_data, path, a)
}

@(private = "file")
_Routed_TA_Diag :: struct {
	tidx:     int,
	orig_idx: int,
	d:        diag.Diagnostic,
}

@(private = "file", require_results)
_has_constant_cond_diag_at :: proc "contextless" (bag: ^diag.Diag_Bag, span: sp.Span) -> bool {
	if bag == nil {
		return false
	}
	for &item in bag.items {
		if item.code == lint_core.DIAG_X_LINT_NO_CONSTANT_CONDITION && item.span == span {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_resolve_tsconfig_ref_path :: proc(a: ^arena.Arena, cfg_dir: string, ref: string) -> (string, bool) {
	if len(ref) == 0 {
		return "", false
	}
	cand := ref if (ref[0] == '/' || ref[0] == '\\') else resolver.join_path(a, cfg_dir, ref)
	if os.is_directory(cand) {
		sub := resolver.join_path(a, cand, "tsconfig.json")
		if os.is_file(sub) {
			return sub, true
		}
		return "", false
	}
	if os.is_file(cand) {
		return cand, true
	}
	if !strings.has_suffix(cand, ".json") {
		if with_json, err := arena.alloc_concat(a, cand, ".json"); err == nil && os.is_file(with_json) {
			return with_json, true
		}
	}
	return "", false
}

@(private = "file")
_TA_File_Fix_State :: struct {
	seen_hashes: [_MAX_TS_FIX_PASSES + 1]u64,
	seen_count:  int,
	dirty:       bool,
}

@(private = "file")
_TA_Lib_Cache_Pool :: struct {
	caches:      map[string]^libs.Lib_Cache,
	allocator:   mem.Allocator,
	initialized: bool,
}

@(private = "file", require_results)
_ta_lib_cache_pool_init :: proc(pool: ^_TA_Lib_Cache_Pool, alloc: mem.Allocator) -> bool {
	m, err := make(map[string]^libs.Lib_Cache, 4, alloc)
	if err != .None {
		return false
	}
	pool.caches = m
	pool.allocator = alloc
	pool.initialized = true
	return true
}

@(private = "file")
_ta_lib_cache_pool_destroy :: proc(pool: ^_TA_Lib_Cache_Pool) {
	if pool == nil || !pool.initialized {
		return
	}
	for k, c in pool.caches {
		if c != nil {
			libs.cache_destroy(c)
			free(c, pool.allocator)
		}
		if len(k) > 0 {
			delete(k, pool.allocator)
		}
	}
	delete(pool.caches)
	pool^ = {}
}

@(private = "file", require_results)
_ta_lib_cache_pool_get :: proc(
	pool: ^_TA_Lib_Cache_Pool,
	lib_dir: string,
	use_embedded_libs: bool,
) -> ^libs.Lib_Cache {
	if pool == nil || !pool.initialized {
		return nil
	}
	if len(lib_dir) == 0 && !use_embedded_libs {
		return nil
	}
	if existing, ok := pool.caches[lib_dir]; ok {
		return existing
	}
	c, n_err := new(libs.Lib_Cache, pool.allocator)
	if n_err != .None || c == nil {
		return nil
	}
	if libs.cache_init(c, libs.Lib_Cache_Options{
		lib_dir           = lib_dir,
		use_embedded_libs = use_embedded_libs,
	}, pool.allocator) != nil {
		free(c, pool.allocator)
		return nil
	}
	key := ""
	if len(lib_dir) > 0 {
		cloned, c_err := strings.clone(lib_dir, pool.allocator)
		if c_err != .None {
			libs.cache_destroy(c)
			free(c, pool.allocator)
			return nil
		}
		key = cloned
	}
	pool.caches[key] = c
	return c
}

@(private = "file", require_results)
_ta_resolve_group_lib_dir :: proc(
	explicit_lib_dir: string,
	group_dir: string,
	project_root: string,
	alloc: mem.Allocator,
) -> (
	eff_lib_dir: string,
	owned: bool,
) {
	if len(explicit_lib_dir) > 0 {
		return explicit_lib_dir, false
	}
	if len(group_dir) > 0 {
		if nm_lib, ok := libs.detect_node_modules_lib_dir(group_dir, alloc); ok {
			return nm_lib, true
		}
	}
	if len(project_root) > 0 && project_root != group_dir {
		if nm_lib, ok := libs.detect_node_modules_lib_dir(project_root, alloc); ok {
			return nm_lib, true
		}
	}
	return "", false
}

@(private = "file", require_results)
_ta_files_have_jsx :: proc "contextless" (group_files: []string) -> bool {
	for f in group_files {
		d := detect_dialect(f)
		if d == .JSX || d == .TSX {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_ta_files_have_astro :: proc "contextless" (group_files: []string) -> bool {
	for f in group_files {
		if detect_dialect(f) == .Astro {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_ta_collect_fallback_ambient_dts :: proc(
	opts: ^Workspace_Lint_Options,
	files: []Workspace_File_Result,
	ts_arena: ^arena.Arena,
	extra_ambient_owned: ^[dynamic]string,
	alloc: mem.Allocator,
) -> []string {
	discovered: []string
	if ts_arena != nil && len(opts.project_root) > 0 && os.is_directory(opts.project_root) {
		discovered = program.program_discover_ambient_dts_in_dir(
			ts_arena,
			opts.project_root,
			alloc,
		)
	}
	// Include any explicit `.d.ts` targets not already discovered (e.g. when project_root == "").
	for &t, idx in opts.targets {
		if files[idx].has_io_error {
			continue
		}
		if t.dialect != .D_TS && !program.is_declaration_file_path(t.abs_path) {
			continue
		}
		already := false
		for existing in discovered {
			if existing == t.abs_path {
				already = true
				break
			}
		}
		if !already {
			if extra_ambient_owned.allocator.procedure == nil {
				extra_ambient_owned^ = make([dynamic]string, 0, len(discovered) + 4, alloc)
				for existing in discovered {
					_, _ = append(extra_ambient_owned, existing)
				}
			}
			dup := false
			for existing in extra_ambient_owned^ {
				if existing == t.abs_path {
					dup = true
					break
				}
			}
			if !dup {
				_, _ = append(extra_ambient_owned, t.abs_path)
			}
		}
	}
	if len(extra_ambient_owned^) > 0 {
		return extra_ambient_owned[:]
	}
	return discovered
}

@(private = "file")
_ta_prepare_group_astro_ambient :: proc(
	has_astro: bool,
	group_dir: string,
	project_root: string,
	group_files: []string,
	base_ambients: []program.Memory_File,
	out_buf: ^[4]program.Memory_File,
	alloc: mem.Allocator,
) -> []program.Memory_File {
	n := copy(out_buf[:], base_ambients)
	if !has_astro || n >= len(out_buf) {
		return out_buf[:n]
	}
	uses_astro := _ta_files_have_astro(group_files)
	if !uses_astro && len(group_dir) > 0 {
		uses_astro = astro_check.workspace_uses_astro(group_dir, group_files, alloc)
	}
	if !uses_astro && len(project_root) > 0 && project_root != group_dir {
		uses_astro = astro_check.workspace_uses_astro(project_root, group_files, alloc)
	}
	if uses_astro {
		out_buf[n] = program.Memory_File{
			path    = astro_check.ASTRO_PRELUDE_PATH,
			content = astro_check.ASTRO_PRELUDE_DTS,
		}
		n += 1
	}
	return out_buf[:n]
}

@(private = "file")
_run_type_aware_group :: proc(
	group_files: []string,
	load_cfg: program.Load_Config,
	union_rules: ^lint_core.Rule_Config,
	opts: ^Workspace_Lint_Options,
	files: []Workspace_File_Result,
	abs_to_target: map[string]int,
	fix_states: []_TA_File_Fix_State,
	scratch: ^arena.Arena,
	alloc: mem.Allocator,
) {
	if len(group_files) == 0 {
		return
	}

	// Scope routed diagnostics & fixes strictly to target indices owned by this group so
	// cross-package imports (e.g. monorepo `apps/web` importing `packages/shared`) are never
	// linted or auto-fixed under the wrong package's tsconfig.
	group_targets, gt_err := make(map[int]struct{}, max(8, len(group_files) * 2), alloc)
	if gt_err != .None {
		return
	}
	defer delete(group_targets)
	for gf in group_files {
		norm_gf := _normalize_path_slashes_alloc(gf, scratch, alloc)
		if tidx, found := abs_to_target[norm_gf]; found {
			group_targets[tidx] = {}
		}
		if len(norm_gf) > 0 {
			delete(norm_gf, alloc)
		}
	}

	max_passes := _MAX_TS_FIX_PASSES if opts.fix_mode != .None else 1

	for pass in 0 ..< max_passes {
		prog, _ := program.program_load_files(group_files, load_cfg, alloc)
		if prog == nil {
			return
		}
		defer program.program_destroy(prog)

		ta_bag: diag.Diag_Bag
		if diag.bag_init(&ta_bag, diag.Bag_Options{unlimited = true}, alloc) != .None {
			return
		}
		defer diag.bag_destroy(&ta_bag)
		ta_bag.owns_cloned_strings = true

		lint_type_aware.lint_checked_program(
			prog,
			lint_type_aware.Type_Aware_Options{rules = union_rules},
			&ta_bag,
			scratch,
			alloc,
		)

		if len(ta_bag.items) == 0 {
			return
		}

		// Map program Source_Id -> target index via normalized file path.
		sid_to_target, st_err := make(map[sp.Source_Id]int, max(16, len(prog.files)), alloc)
		if st_err != .None {
			return
		}
		defer delete(sid_to_target)

		for meta in prog.files {
			if meta.sf == nil || meta.sf.id == sp.SOURCE_ID_NONE {
				continue
			}
			norm_p := _normalize_path_slashes_alloc(meta.path, scratch, alloc)
			if tidx, found := abs_to_target[norm_p]; found {
				sid_to_target[meta.sf.id] = tidx
			}
			if len(norm_p) > 0 {
				delete(norm_p, alloc)
			}
		}

		// Route each type-aware diagnostic to its target file, applying per-file rule overrides.
		routed, r_err := make([dynamic]_Routed_TA_Diag, 0, len(ta_bag.items), alloc)
		if r_err != .None {
			return
		}
		defer delete(routed)

		for d, didx in ta_bag.items {
			tidx, found := sid_to_target[d.source_id]
			if !found || tidx not_in group_targets || files[tidx].has_io_error {
				continue
			}
			target := &opts.targets[tidx]
			if .Type_Aware not_in target.opts.parts {
				continue
			}
			cur := d
			if rule_id, ok := lint_core.find_rule_by_code(u16(cur.code)); ok {
				sev, enabled := lint_core.to_diag_severity(lint_core.rule_severity(&target.opts.rules, rule_id))
				if !enabled {
					continue
				}
				cur.severity = sev
			}
			// Mixed per-file dedup: skip X15004 when X10003 (`no-constant-condition`) already
			// reported the exact same condition span on this target file.
			if cur.code == lint_core.DIAG_X_LINT_TS_NO_UNNECESSARY_CONDITION &&
			   (.Rules in target.opts.parts) &&
			   lint_core.rule_enabled(&target.opts.rules, .No_Constant_Condition) &&
			   _has_constant_cond_diag_at(&files[tidx].diags, cur.span) {
				continue
			}
			cur.source_id = files[tidx].source_id
			_, _ = append(&routed, _Routed_TA_Diag{
				tidx     = tidx,
				orig_idx = didx,
				d        = cur,
			})
		}

		if len(routed) == 0 {
			return
		}

		// When auto-fix is enabled (and not on the final convergence pass), filter suppressed
		// `ts/*` diagnostics per target and apply applicable `ts/*` edits with syntax guarding.
		any_fixed := false
		if opts.fix_mode != .None && pass + 1 < max_passes {
			if len(routed) > 1 {
				slice.sort_by(routed[:], proc(a, b: _Routed_TA_Diag) -> bool {
					if a.tidx != b.tidx {
						return a.tidx < b.tidx
					}
					return a.orig_idx < b.orig_idx
				})
			}

			// Shallow temporary bag (strings remain owned by `ta_bag`) reused across targets.
			check_bag: diag.Diag_Bag
			if diag.bag_init(&check_bag, diag.Bag_Options{unlimited = true}, alloc) == .None {
				defer diag.bag_destroy(&check_bag)

				i := 0
				for i < len(routed) {
					tidx := routed[i].tidx
					run_end := i + 1
					for run_end < len(routed) && routed[run_end].tidx == tidx {
						run_end += 1
					}

					slot := &files[tidx]
					target := &opts.targets[tidx]
					_ensure_slot_source_text(slot, target.abs_path, alloc)

					diag.bag_reset(&check_bag)
					for j in i ..< run_end {
						diag.bag_push(&check_bag, routed[j].d)
					}

					// Filter suppressed `ts/*` diagnostics before collecting fixes (without emitting
					// X12998/X12999 here — Step D performs unified cross-domain suppression reporting).
					if sf, sf_err := source.from_string(slot.source_id, slot.rel_path, slot.source_text, {}); sf_err == nil {
						sup_rules := target.opts.rules
						sup_rules.severities[.Lint_Unknown_Suppression] = .Off
						sup_rules.severities[.Lint_Unused_Suppression] = .Off
						if scratch != nil {
							arena.reset(scratch)
						}
						_ = lint_core.apply_suppressions(
							slot.source_text,
							&sf,
							&check_bag,
							{.Type_Aware},
							&sup_rules,
							scratch,
							alloc,
							_dialect_to_suppression_mode(target.dialect),
						)
					}

					edits := lint_core.collect_applicable_edits(
						check_bag.items[:],
						opts.fix_mode,
						alloc,
						u32(len(slot.source_text)),
						0,
						slot.source_text,
					)
					if len(edits) > 0 {
						edit_count := len(edits)
						next_src, edit_err := source.apply_edits(slot.source_text, edits, alloc)
						delete(edits, alloc)

						if edit_err == nil && next_src != slot.source_text {
							is_cycle := false
							next_hash: u64 = 0
							if fix_states != nil {
								st := &fix_states[tidx]
								if st.seen_count == 0 {
									st.seen_hashes[0] = _hash_src_ta(slot.source_text)
									st.seen_count = 1
								}
								next_hash = _hash_src_ta(next_src)
								for h in st.seen_hashes[:st.seen_count] {
									if h == next_hash {
										is_cycle = true
										break
									}
								}
							}

							if is_cycle {
								if len(next_src) > 0 {
									delete(next_src, alloc)
								}
							} else {
								recheck_bag: diag.Diag_Bag
								if diag.bag_init(&recheck_bag, diag.Bag_Options{unlimited = true}, alloc) == .None {
									recheck_bag.owns_cloned_strings = true

									file_opts := target.opts
									file_opts.defer_suppressions = true
									if scratch != nil {
										arena.reset(scratch)
									}
									new_syntax_errors := lint_file_source(
										next_src,
										target.rel_path,
										target.dialect,
										file_opts,
										opts.plugin_host,
										&recheck_bag,
										scratch,
										alloc,
										slot.source_id,
									)

									if new_syntax_errors > slot.syntax_errors {
										// Rollback on syntax regression.
										diag.bag_destroy(&recheck_bag)
										if len(next_src) > 0 {
											delete(next_src, alloc)
										}
									} else {
										if len(slot.source_text) > 0 {
											delete(slot.source_text, alloc)
										}
										slot.source_text = next_src
										diag.bag_destroy(&slot.diags)
										slot.diags = recheck_bag
										slot.syntax_errors = new_syntax_errors
										slot.fixed = true
										slot.edits_applied += edit_count
										if fix_states != nil {
											st := &fix_states[tidx]
											if st.seen_count < len(st.seen_hashes) {
												st.seen_hashes[st.seen_count] = next_hash
												st.seen_count += 1
											}
											st.dirty = true
										}
										any_fixed = true
									}
								} else if len(next_src) > 0 {
									delete(next_src, alloc)
								}
							}
						} else if edit_err == nil && len(next_src) > 0 {
							delete(next_src, alloc)
						}
					}

					i = run_end
				}
			}
		}

		if any_fixed {
			// Re-run type-aware check on updated files so remaining diagnostics have exact spans
			// and any chained `ts/*` fixes converge cleanly.
			continue
		}

		// Finalize: push unfiltered routed `ts/*` diagnostics so Step D's unified suppression pass
		// marks cross-domain suppression comments as used (zero false X12999).
		for r in routed {
			if files[r.tidx].has_io_error {
				continue
			}
			diag.bag_push(&files[r.tidx].diags, r.d)
		}
		return
	}
}

@(private = "file")
_run_type_aware_pass :: proc(
	opts: ^Workspace_Lint_Options,
	files: []Workspace_File_Result,
	abs_to_target: map[string]int,
	scratch: ^arena.Arena,
	alloc: mem.Allocator,
) {
	// Collect eligible target files that have `.Type_Aware` enabled and at least one `ts/*` rule active.
	root_files, rf_err := make([dynamic]string, 0, len(opts.targets), alloc)
	if rf_err != .None {
		return
	}
	defer delete(root_files)

	// Build union Rule_Config so any `ts/*` rule enabled in base or any target override runs once.
	union_rules: lint_core.Rule_Config
	any_ts_rule := false
	has_svelte := opts.use_svelte
	has_astro := opts.use_astro
	has_jsx := opts.use_jsx

	// Track whether EVERY target running `ts/no-unnecessary-condition` also runs `no-constant-condition`.
	any_unnecessary_cond := false
	all_unnecessary_cond_have_const_cond := true

	for &t, idx in opts.targets {
		if files[idx].has_io_error {
			continue
		}
		if !dialect_is_type_aware_eligible(t.dialect) {
			continue
		}
		if .Type_Aware not_in t.opts.parts {
			continue
		}
		file_has_ts_rule := false
		for id in _TS_RULE_IDS {
			if lint_core.rule_enabled(&t.opts.rules, id) {
				union_rules.severities[id] = .Error
				file_has_ts_rule = true
				any_ts_rule = true
			}
		}
		if !file_has_ts_rule {
			continue
		}
		if lint_core.rule_enabled(&t.opts.rules, .Ts_No_Unnecessary_Condition) {
			any_unnecessary_cond = true
			if (.Rules not_in t.opts.parts) || !lint_core.rule_enabled(&t.opts.rules, .No_Constant_Condition) {
				all_unnecessary_cond_have_const_cond = false
			}
		}
		if t.dialect == .Svelte {
			has_svelte = true
		} else if t.dialect == .Astro {
			has_astro = true
		} else if t.dialect == .JSX || t.dialect == .TSX {
			has_jsx = true
		}
		_, _ = append(&root_files, t.abs_path)
	}

	if !any_ts_rule || len(root_files) == 0 {
		return
	}

	if any_unnecessary_cond && all_unnecessary_cond_have_const_cond {
		union_rules.severities[.No_Constant_Condition] = .Error
	}

	svelte_ctx := svelte_check.Svelte_Preprocess_Context{
		check_svelte_runes = false,
		check_unused_css   = false,
		scratch_alloc      = alloc,
	}
	astro_ctx := astro_check.Astro_Preprocess_Context{
		check_astro_directives = false,
		check_unused_css       = false,
		scratch_alloc          = alloc,
	}

	extra_exts_buf: [4]string
	extra_exts_len := 0
	base_ambient_buf: [4]program.Memory_File
	base_ambient_len := 0
	hooks_buf: [4]program.Preprocess_Hook
	hooks_len := 0

	if has_svelte {
		extra_exts_buf[extra_exts_len] = ".svelte"
		extra_exts_len += 1
		hooks_buf[hooks_len] = svelte_check.svelte_preprocess_hook(&svelte_ctx)
		hooks_len += 1
		base_ambient_buf[base_ambient_len] = program.Memory_File{
			path    = svelte_check.SVELTE5_PRELUDE_PATH,
			content = svelte_check.SVELTE5_PRELUDE_DTS,
		}
		base_ambient_len += 1
	}
	if has_astro {
		extra_exts_buf[extra_exts_len] = ".astro"
		extra_exts_len += 1
		hooks_buf[hooks_len] = astro_check.astro_preprocess_hook(&astro_ctx)
		hooks_len += 1
	}

	abs_map_local := abs_to_target
	overlay_fs := _TA_Overlay_FS{
		base          = resolver.os_fs_hooks(),
		files         = files,
		abs_to_target = &abs_map_local,
	}

	base_load_cfg := program.Load_Config{
		base_dir                     = opts.project_root,
		fs                           = resolver.FS_Hooks{
			user_data   = &overlay_fs,
			file_exists = _ta_overlay_file_exists,
			dir_exists  = _ta_overlay_dir_exists,
			read_file   = _ta_overlay_read_file,
			realpath    = _ta_overlay_realpath,
		},
		use_builtin_prelude          = false,
		emit_unresolved_module_diags = false,
		extra_source_extensions      = extra_exts_buf[:extra_exts_len],
		extra_ambient_sources        = base_ambient_buf[:base_ambient_len],
		preprocessors                = hooks_buf[:hooks_len],
	}

	// Per-file cycle detection and single-flush tracking across multi-pass `ts/*` fixes and groups.
	fix_states: []_TA_File_Fix_State
	if opts.fix_mode != .None && len(files) > 0 {
		if fs, fs_err := make([]_TA_File_Fix_State, len(files), alloc); fs_err == .None {
			fix_states = fs
		}
	}
	defer if fix_states != nil {
		delete(fix_states, alloc)
	}
	// Flush every modified file to disk ONCE after multi-pass convergence (on all exit paths).
	defer if opts.write_fixes && fix_states != nil {
		for &st, tidx in fix_states {
			if !st.dirty || files[tidx].has_io_error {
				continue
			}
			if w_err := _lint_atomic_write_file(opts.targets[tidx].abs_path, files[tidx].source_text, alloc); w_err != nil {
				files[tidx].has_io_error = true
				files[tidx].write_err, _ = strings.clone(os.error_string(w_err), alloc)
			}
		}
	}

	// Share parsed TS stdlib AST caches across tsconfig groups and multi-pass `--fix` iterations.
	lib_pool: _TA_Lib_Cache_Pool
	lib_pool_ptr: ^_TA_Lib_Cache_Pool = nil
	if _ta_lib_cache_pool_init(&lib_pool, alloc) {
		lib_pool_ptr = &lib_pool
	}
	defer _ta_lib_cache_pool_destroy(lib_pool_ptr)

	// Explicit single-tsconfig mode (`opts.tsconfig_path != ""`): preserve exact single-tsconfig
	// behavior while using `detect_node_modules_lib_dir` + `use_embedded_libs` fallback.
	if len(opts.tsconfig_path) > 0 {
		ts_arena: arena.Arena
		ts_arena_inited := false
		defer if ts_arena_inited {
			arena.destroy(&ts_arena)
		}

		extra_ambient_owned: [dynamic]string
		defer delete(extra_ambient_owned)

		load_cfg := base_load_cfg
		loaded_ts := false
		if os.is_file(opts.tsconfig_path) {
			if arena.init(&ts_arena, arena.Arena_Options{
				mode         = .Growing_VM,
				reserve_size = 256 * mem.Kilobyte,
			}) == nil {
				ts_arena_inited = true
				ts_res := tsconfig.load_tsconfig(&ts_arena, opts.tsconfig_path)
				load_cfg.options = ts_res.config.options
				if len(ts_res.config.config_dir) > 0 {
					load_cfg.base_dir = ts_res.config.config_dir
				}
				// Solution-style tsconfig (e.g. `create-vite` `{ "files": [], "references": [...] }`
				// with no root compilerOptions): inherit compilerOptions from the first referenced config.
				if ts_res.config.has_files && len(ts_res.config.files) == 0 && len(ts_res.config.references) > 0 && ts_res.config.options.present == {} {
					cfg_dir := ts_res.config.config_dir if len(ts_res.config.config_dir) > 0 else opts.project_root
					for ref in ts_res.config.references {
						if ref_path, ok := _resolve_tsconfig_ref_path(&ts_arena, cfg_dir, ref); ok {
							ref_res := tsconfig.load_tsconfig(&ts_arena, ref_path)
							if ref_res.config.options.present != {} {
								load_cfg.options = ref_res.config.options
								if len(ref_res.config.config_dir) > 0 {
									load_cfg.base_dir = ref_res.config.config_dir
								}
								break
							}
						}
					}
				}
				abs_ts_path, abs_ts_err := os.get_absolute_path(opts.tsconfig_path, alloc)
				if abs_ts_err == nil {
					load_cfg.extra_ambient_paths = program.program_discover_ambient_dts_from_tsconfig(
						&ts_arena,
						abs_ts_path,
						{},
						alloc,
					)
					delete(abs_ts_path, alloc)
				} else {
					load_cfg.extra_ambient_paths = program.program_discover_ambient_dts_from_tsconfig(
						&ts_arena,
						opts.tsconfig_path,
						{},
						alloc,
					)
				}
				loaded_ts = true
			}
		}
		if !loaded_ts {
			load_cfg.options = tsconfig.default_compiler_options()
			if len(opts.project_root) > 0 && os.is_directory(opts.project_root) {
				if !ts_arena_inited && arena.init(&ts_arena, arena.Arena_Options{
					mode         = .Growing_VM,
					reserve_size = 256 * mem.Kilobyte,
				}) == nil {
					ts_arena_inited = true
				}
			}
			ts_arena_ptr := &ts_arena if ts_arena_inited else nil
			load_cfg.extra_ambient_paths = _ta_collect_fallback_ambient_dts(opts, files, ts_arena_ptr, &extra_ambient_owned, alloc)
		}

		if has_jsx && .Jsx not_in load_cfg.options.present {
			load_cfg.options.jsx = .Preserve
			load_cfg.options.present += {.Jsx}
		}
		load_cfg.options.skip_lib_check = opts.skip_lib_check
		load_cfg.options.present += {.Skip_Lib_Check}

		group_dir := load_cfg.base_dir if len(load_cfg.base_dir) > 0 else opts.project_root
		eff_lib_dir, eff_lib_owned := _ta_resolve_group_lib_dir(opts.lib_dir, group_dir, opts.project_root, alloc)
		defer if eff_lib_owned {
			delete(eff_lib_dir, alloc)
		}
		load_cfg.lib_dir = eff_lib_dir
		load_cfg.use_embedded_libs = len(eff_lib_dir) == 0
		if cache_ptr := _ta_lib_cache_pool_get(lib_pool_ptr, eff_lib_dir, load_cfg.use_embedded_libs); cache_ptr != nil {
			load_cfg.lib_cache = cache_ptr
		}

		group_ambient_buf: [4]program.Memory_File
		load_cfg.extra_ambient_sources = _ta_prepare_group_astro_ambient(
			has_astro,
			group_dir,
			opts.project_root,
			root_files[:],
			base_ambient_buf[:base_ambient_len],
			&group_ambient_buf,
			alloc,
		)

		_run_type_aware_group(root_files[:], load_cfg, &union_rules, opts, files, abs_to_target, fix_states, scratch, alloc)
		return
	}

	// Auto-discovery mode (`opts.tsconfig_path == ""`): partition eligible target files by
	// their owning ancestor `tsconfig.json` (bounded to `opts.project_root`), handling root
	// tsconfigs, solution-style references, single-frontend polyglot sub-packages, and
	// multi-tsconfig monorepos cleanly.
	disc_cache: tsconfig.Tsconfig_Discovery_Cache
	if tsconfig.tsconfig_discovery_cache_init(&disc_cache, opts.project_root, alloc, extra_exts_buf[:extra_exts_len]) {
		defer tsconfig.tsconfig_discovery_cache_destroy(&disc_cache)

		if groups, grp_ok := tsconfig.partition_files_by_tsconfig_cached(&disc_cache, root_files[:], alloc); grp_ok {
			defer tsconfig.tsconfig_file_groups_destroy(groups, alloc)

			for &group in groups {
				if len(group.files) == 0 {
					continue
				}

				group_load_cfg := base_load_cfg
				group_dir := opts.project_root
				extra_ambient_owned: [dynamic]string
				defer delete(extra_ambient_owned)

				if len(group.tsconfig_path) > 0 {
					if ts_cfg := tsconfig.tsconfig_discovery_cache_get(&disc_cache, group.tsconfig_path); ts_cfg != nil {
						group_load_cfg.options = ts_cfg.options
						if len(ts_cfg.config_dir) > 0 {
							group_load_cfg.base_dir = ts_cfg.config_dir
							group_dir = ts_cfg.config_dir
						}
						group_load_cfg.extra_ambient_paths = program.program_discover_ambient_dts_from_tsconfig(
							&disc_cache.ts_arena,
							group.tsconfig_path,
							{},
							alloc,
						)
					} else {
						group_load_cfg.options = tsconfig.default_compiler_options()
					}
				} else {
					group_load_cfg.options = tsconfig.default_compiler_options()
					group_load_cfg.extra_ambient_paths = _ta_collect_fallback_ambient_dts(opts, files, &disc_cache.ts_arena, &extra_ambient_owned, alloc)
				}

				if (opts.use_jsx || _ta_files_have_jsx(group.files[:])) && .Jsx not_in group_load_cfg.options.present {
					group_load_cfg.options.jsx = .Preserve
					group_load_cfg.options.present += {.Jsx}
				}
				group_load_cfg.options.skip_lib_check = opts.skip_lib_check
				group_load_cfg.options.present += {.Skip_Lib_Check}

				eff_lib_dir, eff_lib_owned := _ta_resolve_group_lib_dir(opts.lib_dir, group_dir, opts.project_root, alloc)
				defer if eff_lib_owned {
					delete(eff_lib_dir, alloc)
				}
				group_load_cfg.lib_dir = eff_lib_dir
				group_load_cfg.use_embedded_libs = len(eff_lib_dir) == 0
				if cache_ptr := _ta_lib_cache_pool_get(lib_pool_ptr, eff_lib_dir, group_load_cfg.use_embedded_libs); cache_ptr != nil {
					group_load_cfg.lib_cache = cache_ptr
				}

				group_ambient_buf: [4]program.Memory_File
				group_load_cfg.extra_ambient_sources = _ta_prepare_group_astro_ambient(
					has_astro,
					group_dir,
					opts.project_root,
					group.files[:],
					base_ambient_buf[:base_ambient_len],
					&group_ambient_buf,
					alloc,
				)

				_run_type_aware_group(group.files[:], group_load_cfg, &union_rules, opts, files, abs_to_target, fix_states, scratch, alloc)
			}
			return
		}
	}

	// Fallback when `opts.project_root` is empty or discovery cache init fails: single ungrouped pass.
	fallback_cfg := base_load_cfg
	fallback_cfg.options = tsconfig.default_compiler_options()
	extra_ambient_owned: [dynamic]string
	defer delete(extra_ambient_owned)
	fallback_cfg.extra_ambient_paths = _ta_collect_fallback_ambient_dts(opts, files, nil, &extra_ambient_owned, alloc)
	if has_jsx && .Jsx not_in fallback_cfg.options.present {
		fallback_cfg.options.jsx = .Preserve
		fallback_cfg.options.present += {.Jsx}
	}
	fallback_cfg.options.skip_lib_check = opts.skip_lib_check
	fallback_cfg.options.present += {.Skip_Lib_Check}

	eff_lib_dir, eff_lib_owned := _ta_resolve_group_lib_dir(opts.lib_dir, opts.project_root, opts.project_root, alloc)
	defer if eff_lib_owned {
		delete(eff_lib_dir, alloc)
	}
	fallback_cfg.lib_dir = eff_lib_dir
	fallback_cfg.use_embedded_libs = len(eff_lib_dir) == 0
	if cache_ptr := _ta_lib_cache_pool_get(lib_pool_ptr, eff_lib_dir, fallback_cfg.use_embedded_libs); cache_ptr != nil {
		fallback_cfg.lib_cache = cache_ptr
	}

	group_ambient_buf: [4]program.Memory_File
	fallback_cfg.extra_ambient_sources = _ta_prepare_group_astro_ambient(
		has_astro,
		opts.project_root,
		opts.project_root,
		root_files[:],
		base_ambient_buf[:base_ambient_len],
		&group_ambient_buf,
		alloc,
	)

	_run_type_aware_group(root_files[:], fallback_cfg, &union_rules, opts, files, abs_to_target, fix_states, scratch, alloc)
}

@(private = "file", require_results)
_any_unused_rule_active :: proc "contextless" (opts: ^Workspace_Lint_Options) -> bool {
	if _has_unused_rule_enabled(&opts.base_rules) {
		return true
	}
	for &t in opts.targets {
		if (.Unused in t.opts.parts) && _has_unused_rule_enabled(&t.opts.rules) {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_has_unused_rule_enabled :: proc "contextless" (rules: ^lint_core.Rule_Config) -> bool {
	return lint_core.rule_enabled(rules, .Unused_Files) ||
		lint_core.rule_enabled(rules, .Unused_Exports) ||
		lint_core.rule_enabled(rules, .Unused_Types) ||
		lint_core.rule_enabled(rules, .Unused_Dependencies) ||
		lint_core.rule_enabled(rules, .Unused_Unlisted_Dependencies) ||
		lint_core.rule_enabled(rules, .Unused_Binaries) ||
		lint_core.rule_enabled(rules, .Unused_Duplicate_Exports) ||
		lint_core.rule_enabled(rules, .Unused_Unresolved_Imports)
}

@(private = "file", require_results)
_build_arch_union_rules :: proc "contextless" (opts: ^Workspace_Lint_Options) -> (rules: lint_core.Rule_Config, active: bool) {
	has_boundaries := len(opts.boundaries) > 0
	if lint_core.rule_enabled(&opts.base_rules, .Arch_No_Cycles) {
		rules.severities[.Arch_No_Cycles] = opts.base_rules.severities[.Arch_No_Cycles]
		active = true
	}
	if has_boundaries && lint_core.rule_enabled(&opts.base_rules, .Arch_No_Boundary_Violation) {
		rules.severities[.Arch_No_Boundary_Violation] = opts.base_rules.severities[.Arch_No_Boundary_Violation]
		active = true
	}
	for &t in opts.targets {
		if .Arch not_in t.opts.parts {
			continue
		}
		if lint_core.rule_enabled(&t.opts.rules, .Arch_No_Cycles) {
			if rules.severities[.Arch_No_Cycles] == .Off {
				rules.severities[.Arch_No_Cycles] = t.opts.rules.severities[.Arch_No_Cycles]
			}
			active = true
		}
		if has_boundaries && lint_core.rule_enabled(&t.opts.rules, .Arch_No_Boundary_Violation) {
			if rules.severities[.Arch_No_Boundary_Violation] == .Off {
				rules.severities[.Arch_No_Boundary_Violation] = t.opts.rules.severities[.Arch_No_Boundary_Violation]
			}
			active = true
		}
	}
	return rules, active
}

@(private = "file")
_route_project_diag :: proc(
	file_path: string,
	d: diag.Diagnostic,
	required_part: lint_core.Lint_Part,
	opts: ^Workspace_Lint_Options,
	files: []Workspace_File_Result,
	abs_to_target: map[string]int,
	extra_list: ^[dynamic]Workspace_File_Result,
	extra_by_abs: ^map[string]int,
	norm_root: string,
	scratch: ^arena.Arena,
	alloc: mem.Allocator,
) {
	norm_p := _normalize_path_slashes_alloc(file_path, scratch, alloc)
	defer if len(norm_p) > 0 {
		delete(norm_p, alloc)
	}

	if tidx, found := abs_to_target[norm_p]; found {
		target := &opts.targets[tidx]
		if required_part not_in target.opts.parts || files[tidx].has_io_error {
			return
		}
		cur := d
		if rule_id, ok := lint_core.find_rule_by_code(u16(cur.code)); ok {
			sev, enabled := lint_core.to_diag_severity(lint_core.rule_severity(&target.opts.rules, rule_id))
			if !enabled {
				return
			}
			cur.severity = sev
		}
		cur.source_id = files[tidx].source_id
		diag.bag_push(&files[tidx].diags, cur)
		return
	}

	// When the caller passed explicit file/dir filters, keep whole-project graph accuracy
	// but report diagnostics ONLY for files inside `opts.targets`.
	if opts.filter_unused_to_targets {
		return
	}

	// For extra files outside `opts.targets`, still honor base rule severity.
	cur := d
	if rule_id, ok := lint_core.find_rule_by_code(u16(cur.code)); ok {
		sev, enabled := lint_core.to_diag_severity(lint_core.rule_severity(&opts.base_rules, rule_id))
		if !enabled {
			return
		}
		cur.severity = sev
	}

	eidx, has_extra := extra_by_abs^[norm_p]
	if !has_extra {
		owned_abs, _ := strings.clone(norm_p, alloc)
		rel := _rel_or_orig_path(norm_root, owned_abs)
		owned_rel, _ := strings.clone(rel, alloc)

		src_text := ""
		if raw, r_err := source.read_file_bounded(owned_abs, MAX_FMT_LINT_FILE_BYTES, alloc); r_err == .None {
			if utf8.valid_string(string(raw)) {
				src_text = string(raw)
			} else if len(raw) > 0 {
				delete(raw, alloc)
			}
		}

		ef := Workspace_File_Result{
			abs_path    = owned_abs,
			rel_path    = owned_rel,
			source_text = src_text,
			_owns_paths = true,
		}
		if diag.bag_init(&ef.diags, diag.Bag_Options{unlimited = true}, alloc) != .None {
			_destroy_file_result(&ef, alloc)
			return
		}
		ef.diags.owns_cloned_strings = true

		eidx = len(extra_list^)
		if _, a_err := append(extra_list, ef); a_err != .None {
			_destroy_file_result(&ef, alloc)
			return
		}
		extra_by_abs^[owned_abs] = eidx
	}

	diag.bag_push(&extra_list[eidx].diags, cur)
}

@(private = "file")
_run_graph_passes :: proc(
	opts: ^Workspace_Lint_Options,
	files: []Workspace_File_Result,
	abs_to_target: map[string]int,
	extra_list: ^[dynamic]Workspace_File_Result,
	scratch: ^arena.Arena,
	alloc: mem.Allocator,
) {
	run_unused := (.Unused in opts.parts) && _any_unused_rule_active(opts)
	arch_union_rules, arch_rules_active := _build_arch_union_rules(opts)
	run_arch := (.Arch in opts.parts) && arch_rules_active

	if !run_unused && !run_arch {
		return
	}

	// Pass already-read source buffers from Step A so graph extraction skips re-reading target files.
	preparsed, pp_err := make([dynamic]lint_unused.Preparsed_File, 0, len(files), alloc)
	if pp_err == .None {
		for &f in files {
			if f.has_io_error || f._source_released || len(f.source_text) == 0 {
				continue
			}
			_, _ = append(&preparsed, lint_unused.Preparsed_File{
				path = f.abs_path,
				text = f.source_text,
			})
		}
	}
	defer delete(preparsed)

	rules_local := opts.base_rules
	uopts := lint_unused.Unused_Options{
		root_dir          = opts.project_root,
		rules             = &rules_local,
		entry_points      = opts.entry_points,
		ignore            = opts.ignore,
		preparsed_files   = preparsed[:],
		respect_gitignore = opts.respect_gitignore,
	}

	proj_graph: lint_unused.Project_Graph
	defer lint_unused.project_graph_destroy(&proj_graph)

	ures: lint_unused.Unused_Result
	defer lint_unused.unused_result_destroy(&ures)

	if run_unused {
		graph_ptr := &proj_graph if run_arch else nil
		ures = lint_unused.analyze_unused(uopts, scratch, graph_ptr)
	} else if run_arch {
		proj_graph = lint_unused.build_project_graph(uopts, scratch)
	}

	ares: lint_arch.Arch_Result
	defer lint_arch.arch_result_destroy(&ares)

	if run_arch && len(proj_graph.files) > 0 {
		ares = lint_arch.analyze_arch(
			&proj_graph,
			lint_arch.Arch_Options{
				rules      = &arch_union_rules,
				boundaries = opts.boundaries,
			},
			scratch,
		)
	}

	if len(ures.diagnostics) == 0 && len(ares.diagnostics) == 0 {
		return
	}

	norm_root := _normalize_dir_slashes_alloc(opts.project_root, scratch, alloc)
	defer if len(norm_root) > 0 {
		delete(norm_root, alloc)
	}

	extra_by_abs, eb_err := make(map[string]int, 8, alloc)
	if eb_err != .None {
		return
	}
	defer delete(extra_by_abs)

	for ud in ures.diagnostics {
		_route_project_diag(
			ud.file_path,
			ud.diag,
			.Unused,
			opts,
			files,
			abs_to_target,
			extra_list,
			&extra_by_abs,
			norm_root,
			scratch,
			alloc,
		)
	}

	for ad in ares.diagnostics {
		_route_project_diag(
			ad.file_path,
			ad.diag,
			.Arch,
			opts,
			files,
			abs_to_target,
			extra_list,
			&extra_by_abs,
			norm_root,
			scratch,
			alloc,
		)
	}
}

// =============================================================================
// Internal Helpers
// =============================================================================

// All type-aware lint rules (`ts/*` + type-aware `react/*` rules) executed in Step B.
@(private = "file", rodata)
_TS_RULE_IDS := [9]lint_core.Rule_Id{
	.Ts_No_Floating_Promises,
	.Ts_No_Misused_Promises,
	.Ts_Await_Thenable,
	.Ts_No_Unnecessary_Condition,
	.Ts_Switch_Exhaustiveness,
	.Ts_No_Base_To_String,
	.Ts_Return_Await,
	.Ts_No_Unnecessary_Type_Assertion,
	.React_No_Leaked_Conditional_Rendering,
}

@(private = "file")
_Svelte_Lint_Sem_Hook :: struct {
	mod_blk:    ^svelte.Script_Block,
	inst_blk:   ^svelte.Script_Block,
	inst_prog:  ^ast.Program,
	inst_scope: syntax.Scope_Id,
}

@(private = "file")
_svelte_lint_sem_on_enter_root :: proc(ctx: ^semantic.Dialect_Ctx, _: ^ast.Program) {
	st := (^_Svelte_Lint_Sem_Hook)(ctx.user_data)
	if st != nil && st.mod_blk != nil && st.mod_blk.generics != nil {
		semantic.dialect_visit_extra_params(ctx, nil, st.mod_blk.generics)
	}
}

@(private = "file")
_svelte_lint_sem_on_exit_root :: proc(ctx: ^semantic.Dialect_Ctx, _: ^ast.Program) {
	st := (^_Svelte_Lint_Sem_Hook)(ctx.user_data)
	if st == nil || st.inst_prog == nil {
		return
	}
	// Include .Top so `var` inside <script> hoists to instance scope rather than leaking into module Scope_Id(0).
	inst_scope := semantic.dialect_push_scope(ctx, st.inst_prog.id, {.Top, .Script_Setup, .Strict_Mode})
	st.inst_scope = inst_scope
	st.inst_prog.scope_id = inst_scope
	if st.inst_blk != nil && st.inst_blk.generics != nil {
		semantic.dialect_visit_extra_params(ctx, nil, st.inst_blk.generics)
	}
	semantic.dialect_visit_extra_stmts(ctx, st.inst_prog.body)
	semantic.dialect_pop_scope(ctx)
}

@(private = "file")
_lint_svelte_scripts :: proc(
	doc: ^svelte.Document,
	host_src: string,
	sf: ^source.Source_File,
	rules: ^lint_core.Rule_Config,
	js_complexity: lint_js.Complexity_Thresholds,
	bag: ^diag.Diag_Bag,
	work_arena: ^arena.Arena,
	alloc: mem.Allocator,
) {
	mod_blk := doc.module_script
	inst_blk := doc.instance_script
	has_mod := mod_blk != nil && mod_blk.parsed && mod_blk.parse.program != nil
	has_inst := inst_blk != nil && inst_blk.parsed && inst_blk.parse.program != nil

	mutated_names: []string
	if len(doc.children) > 0 && lint_core.rule_enabled(rules, .Prefer_Const) {
		mutated_names = _collect_svelte_template_mutated_names(doc, work_arena)
	}
	used_names: []string
	if len(doc.children) > 0 && lint_core.rule_enabled(rules, .No_Unused_Vars) {
		used_names = _collect_svelte_template_used_names(doc, work_arena)
	}

	if has_mod && has_inst && lint_js.needs_semantic(rules, true) {
		mod_prog := mod_blk.parse.program
		inst_prog := inst_blk.parse.program

		// Ensure TypeScript semantic analysis is enabled when <script lang="ts"> pairs with a JS <script module>.
		saved_mod_desc := mod_prog.source_desc
		if inst_blk.is_ts && !mod_blk.is_ts {
			mod_prog.source_desc.language = .TypeScript
			mod_prog.source_desc.features += {.TypeScript}
		}

		hook_state := _Svelte_Lint_Sem_Hook{
			mod_blk    = mod_blk,
			inst_blk   = inst_blk,
			inst_prog  = inst_prog,
			inst_scope = syntax.SCOPE_ID_NONE,
		}
		hooks := semantic.Dialect_Hooks{
			user_data     = &hook_state,
			on_enter_root = _svelte_lint_sem_on_enter_root,
			on_exit_root  = _svelte_lint_sem_on_exit_root,
		}
		sem_res := semantic.analyze(
			work_arena,
			mod_prog,
			nil,
			semantic.Semantic_Options{
				skip_syntax_checks = true,
				skip_class_table   = true,
				dialect_hooks      = &hooks,
			},
		)
		mod_prog.source_desc = saved_mod_desc

		if !syntax.scope_id_is_none(hook_state.inst_scope) && hook_state.inst_scope > syntax.SCOPE_ID_ROOT {
			total_scopes := syntax.Scope_Id(semantic.scoping_scope_count(&sem_res.semantic.scoping))
			inst_globals := _svelte_instance_extra_globals(work_arena, mod_prog)
			_lint_svelte_script_block(
				inst_blk,
				host_src,
				sf,
				rules,
				js_complexity,
				bag,
				work_arena,
				alloc,
				sem                    = &sem_res.semantic,
				extra_globals          = inst_globals,
				template_used_names    = used_names,
				template_mutated_names = mutated_names,
				scope_start            = hook_state.inst_scope,
				scope_end              = total_scopes,
			)
			_lint_svelte_script_block(
				mod_blk,
				host_src,
				sf,
				rules,
				js_complexity,
				bag,
				work_arena,
				alloc,
				sem                    = &sem_res.semantic,
				extra_globals          = SVELTE_EXTRA_GLOBALS[:],
				template_used_names    = used_names,
				template_mutated_names = mutated_names,
				scope_start            = syntax.SCOPE_ID_ROOT,
				scope_end              = hook_state.inst_scope,
			)
		} else {
			_lint_svelte_script_block(inst_blk, host_src, sf, rules, js_complexity, bag, work_arena, alloc, template_used_names = used_names, template_mutated_names = mutated_names)
			_lint_svelte_script_block(mod_blk, host_src, sf, rules, js_complexity, bag, work_arena, alloc, template_used_names = used_names, template_mutated_names = mutated_names)
		}
	} else {
		_lint_svelte_script_block(inst_blk, host_src, sf, rules, js_complexity, bag, work_arena, alloc, template_used_names = used_names, template_mutated_names = mutated_names)
		_lint_svelte_script_block(mod_blk, host_src, sf, rules, js_complexity, bag, work_arena, alloc, template_used_names = used_names, template_mutated_names = mutated_names)
	}

	for extra in doc.extra_scripts {
		_lint_svelte_script_block(extra, host_src, sf, rules, js_complexity, bag, work_arena, alloc, template_used_names = used_names, template_mutated_names = mutated_names)
	}
}

@(private = "file")
_Svelte_Mutated_Ctx :: struct {
	names:      [dynamic]string,
	work_alloc: mem.Allocator,
}

@(private = "file")
_record_mutated_name :: proc(ctx: ^_Svelte_Mutated_Ctx, name: string) {
	if len(name) == 0 {
		return
	}
	for existing in ctx.names {
		if existing == name {
			return
		}
	}
	_, _ = append(&ctx.names, name)
}

@(private = "file")
_collect_assign_target_mutated_names :: proc(ctx: ^_Svelte_Mutated_Ctx, target: ast.Assign_Target) {
	#partial switch t in target {
	case ^ast.Ident_Ref:
		if t != nil {
			_record_mutated_name(ctx, t.name)
		}
	case ^ast.Ts_As_Expr:
		if t != nil {
			if id, ok := _unwrap_svelte_bind_expr(t.expression).(^ast.Ident_Ref); ok && id != nil {
				_record_mutated_name(ctx, id.name)
			}
		}
	case ^ast.Ts_Non_Null_Expr:
		if t != nil {
			if id, ok := _unwrap_svelte_bind_expr(t.expression).(^ast.Ident_Ref); ok && id != nil {
				_record_mutated_name(ctx, id.name)
			}
		}
	case ^ast.Ts_Satisfies_Expr:
		if t != nil {
			if id, ok := _unwrap_svelte_bind_expr(t.expression).(^ast.Ident_Ref); ok && id != nil {
				_record_mutated_name(ctx, id.name)
			}
		}
	case ^ast.Ts_Type_Assertion:
		if t != nil {
			if id, ok := _unwrap_svelte_bind_expr(t.expression).(^ast.Ident_Ref); ok && id != nil {
				_record_mutated_name(ctx, id.name)
			}
		}
	case ^ast.Array_Assign_Target:
		if t != nil {
			for elem in t.elements {
				switch el in elem {
				case ^ast.Elision:
				case ^ast.Assign_Target_With_Default:
					if el != nil {
						_collect_assign_target_mutated_names(ctx, el.binding)
					}
				case ast.Assign_Target:
					_collect_assign_target_mutated_names(ctx, el)
				}
			}
			if t.rest != nil {
				_collect_assign_target_mutated_names(ctx, t.rest.target)
			}
		}
	case ^ast.Object_Assign_Target:
		if t != nil {
			for prop in t.properties {
				switch p in prop {
				case ^ast.Assign_Target_Property_Ident:
					if p != nil && p.binding != nil {
						_record_mutated_name(ctx, p.binding.name)
					}
				case ^ast.Assign_Target_Property_Property:
					if p != nil {
						switch b in p.binding {
						case ^ast.Assign_Target_With_Default:
							if b != nil {
								_collect_assign_target_mutated_names(ctx, b.binding)
							}
						case ast.Assign_Target:
							_collect_assign_target_mutated_names(ctx, b)
						}
					}
				}
			}
			if t.rest != nil {
				_collect_assign_target_mutated_names(ctx, t.rest.target)
			}
		}
	}
}

@(private = "file")
_collect_js_expr_mutated_names :: proc(ctx: ^_Svelte_Mutated_Ctx, expr: ast.Expr) {
	if expr == nil {
		return
	}
	wctx: ast.Walk_Ctx
	ast.walk_ctx_init(&wctx, ctx.work_alloc, ctx)
	defer ast.walk_ctx_destroy(&wctx)

	v := ast.Visitor{
		enter_node = proc(wctx: ^ast.Walk_Ctx, node: ast.Ast_Node) -> ast.Walk_Control {
			c := (^_Svelte_Mutated_Ctx)(wctx.user_data)
			#partial switch n in node {
			case ^ast.Assignment_Expr:
				if n != nil {
					_collect_assign_target_mutated_names(c, n.left)
				}
			case ^ast.Update_Expr:
				if n != nil {
					_collect_simple_assign_target_mutated_name(c, n.argument)
				}
			case ^ast.For_In_Stmt:
				if n != nil {
					if target, ok := n.left.(ast.Assign_Target); ok {
						_collect_assign_target_mutated_names(c, target)
					}
				}
			case ^ast.For_Of_Stmt:
				if n != nil {
					if target, ok := n.left.(ast.Assign_Target); ok {
						_collect_assign_target_mutated_names(c, target)
					}
				}
			}
			return .Continue
		},
	}
	ast.walk_expr(expr, &v, &wctx)
}

@(private = "file")
_collect_simple_assign_target_mutated_name :: proc(ctx: ^_Svelte_Mutated_Ctx, target: ast.Simple_Assign_Target) {
	#partial switch t in target {
	case ^ast.Ident_Ref:
		if t != nil {
			_record_mutated_name(ctx, t.name)
		}
	case ^ast.Ts_As_Expr:
		if t != nil {
			if id, ok := _unwrap_svelte_bind_expr(t.expression).(^ast.Ident_Ref); ok && id != nil {
				_record_mutated_name(ctx, id.name)
			}
		}
	case ^ast.Ts_Non_Null_Expr:
		if t != nil {
			if id, ok := _unwrap_svelte_bind_expr(t.expression).(^ast.Ident_Ref); ok && id != nil {
				_record_mutated_name(ctx, id.name)
			}
		}
	case ^ast.Ts_Satisfies_Expr:
		if t != nil {
			if id, ok := _unwrap_svelte_bind_expr(t.expression).(^ast.Ident_Ref); ok && id != nil {
				_record_mutated_name(ctx, id.name)
			}
		}
	case ^ast.Ts_Type_Assertion:
		if t != nil {
			if id, ok := _unwrap_svelte_bind_expr(t.expression).(^ast.Ident_Ref); ok && id != nil {
				_record_mutated_name(ctx, id.name)
			}
		}
	}
}

@(private = "file", require_results)
_unwrap_svelte_bind_expr :: proc "contextless" (expr: ast.Expr) -> ast.Expr {
	e := expr
	for e != nil {
		#partial switch v in e {
		case ^ast.Paren_Expr:
			e = v.expression if v != nil else nil
		case ^ast.Ts_As_Expr:
			e = v.expression if v != nil else nil
		case ^ast.Ts_Satisfies_Expr:
			e = v.expression if v != nil else nil
		case ^ast.Ts_Type_Assertion:
			e = v.expression if v != nil else nil
		case ^ast.Ts_Non_Null_Expr:
			e = v.expression if v != nil else nil
		case:
			return e
		}
	}
	return nil
}

@(private = "file")
_collect_svelte_attrs_mutated_names :: proc(ctx: ^_Svelte_Mutated_Ctx, attrs: []svelte.Attr_Item) {
	for item in attrs {
		switch it in item {
		case ^svelte.Directive:
			if it == nil {
				continue
			}
			if it.kind == .Bind {
				if it.is_shorthand || !it.has_value {
					_record_mutated_name(ctx, it.name)
				} else if it.expr != nil {
					if id, ok := _unwrap_svelte_bind_expr(it.expr).(^ast.Ident_Ref); ok && id != nil {
						_record_mutated_name(ctx, id.name)
					}
					_collect_js_expr_mutated_names(ctx, it.expr)
				}
			} else if it.expr != nil {
				_collect_js_expr_mutated_names(ctx, it.expr)
			}
			for part in it.parts {
				if et, ok := part.(^svelte.Expression_Tag); ok && et != nil && et.expr != nil {
					_collect_js_expr_mutated_names(ctx, et.expr)
				}
			}
		case ^svelte.Attribute:
			if it == nil {
				continue
			}
			for part in it.parts {
				if et, ok := part.(^svelte.Expression_Tag); ok && et != nil && et.expr != nil {
					_collect_js_expr_mutated_names(ctx, et.expr)
				}
			}
		case ^svelte.Spread_Attr:
			if it != nil && it.expr != nil {
				_collect_js_expr_mutated_names(ctx, it.expr)
			}
		case ^svelte.Attach_Tag:
			// Walked once via `svelte.walk_node` -> `case ^svelte.Attach_Tag:` below (avoid double-walk).
		}
	}
}

@(private = "file", require_results)
_collect_svelte_template_mutated_names :: proc(
	doc: ^svelte.Document,
	work_arena: ^arena.Arena,
) -> []string {
	if doc == nil || len(doc.children) == 0 {
		return nil
	}
	work_alloc := arena.allocator(work_arena)
	mctx := _Svelte_Mutated_Ctx{
		names      = make([dynamic]string, 0, 0, work_alloc),
		work_alloc = work_alloc,
	}

	v := svelte.Visitor{
		user_data = &mctx,
		enter = proc(v: ^svelte.Visitor, node: svelte.Node, depth: u32) -> svelte.Walk_Action {
			_ = depth
			c := (^_Svelte_Mutated_Ctx)(v.user_data)
			#partial switch n in node {
			case ^svelte.Element:
				if n != nil {
					_collect_svelte_attrs_mutated_names(c, n.attrs)
				}
			case ^svelte.Component:
				if n != nil {
					_collect_svelte_attrs_mutated_names(c, n.attrs)
				}
			case ^svelte.Svelte_Element:
				if n != nil {
					_collect_svelte_attrs_mutated_names(c, n.attrs)
					if n.tag_expr != nil {
						_collect_js_expr_mutated_names(c, n.tag_expr)
					}
				}
			case ^svelte.Slot_Element:
				if n != nil {
					_collect_svelte_attrs_mutated_names(c, n.attrs)
				}
			case ^svelte.Expression_Tag:
				if n != nil && n.expr != nil {
					_collect_js_expr_mutated_names(c, n.expr)
				}
			case ^svelte.Html_Tag:
				if n != nil && n.expr != nil {
					_collect_js_expr_mutated_names(c, n.expr)
				}
			case ^svelte.Render_Tag:
				if n != nil && n.expr != nil {
					_collect_js_expr_mutated_names(c, n.expr)
				}
			case ^svelte.Attach_Tag:
				if n != nil && n.expr != nil {
					_collect_js_expr_mutated_names(c, n.expr)
				}
			case ^svelte.If_Block:
				if n != nil && n.test != nil {
					_collect_js_expr_mutated_names(c, n.test)
				}
			case ^svelte.Each_Block:
				if n != nil {
					if n.expr != nil {
						_collect_js_expr_mutated_names(c, n.expr)
					}
					if n.key_expr != nil {
						_collect_js_expr_mutated_names(c, n.key_expr)
					}
				}
			case ^svelte.Await_Block:
				if n != nil && n.expr != nil {
					_collect_js_expr_mutated_names(c, n.expr)
				}
			case ^svelte.Key_Block:
				if n != nil && n.expr != nil {
					_collect_js_expr_mutated_names(c, n.expr)
				}
			case ^svelte.Const_Tag:
				if n != nil && n.decl != nil {
					for &vd in n.decl.declarations {
						if vd.init != nil {
							_collect_js_expr_mutated_names(c, vd.init)
						}
					}
				}
			case ^svelte.Let_Tag:
				if n != nil && n.decl != nil {
					for &vd in n.decl.declarations {
						if vd.init != nil {
							_collect_js_expr_mutated_names(c, vd.init)
						}
					}
				}
			}
			return .Continue
		},
	}

	for child in doc.children {
		_ = svelte.walk_node(child, &v, 0)
	}
	return mctx.names[:]
}

@(private = "file", require_results)
_svelte_instance_extra_globals :: proc(
	work_arena: ^arena.Arena,
	mod_prog: ^ast.Program,
) -> []string {
	if mod_prog == nil || (.Ts_Module_Declaration not_in mod_prog.present_kinds) {
		return SVELTE_EXTRA_GLOBALS[:]
	}
	has_global_block := false
	for stmt in mod_prog.body {
		if m, ok := stmt.(^ast.Ts_Module_Declaration); ok && m != nil && m.kind == .Global {
			has_global_block = true
			break
		}
	}
	if !has_global_block {
		return SVELTE_EXTRA_GLOBALS[:]
	}

	names, err := make([dynamic]string, 0, len(SVELTE_EXTRA_GLOBALS) + 4, arena.allocator(work_arena))
	if err != .None {
		return SVELTE_EXTRA_GLOBALS[:]
	}
	_, _ = append(&names, ..SVELTE_EXTRA_GLOBALS[:])
	lint_js.collect_declare_global_names(mod_prog, &names)
	return names[:]
}

@(private = "file")
_Template_Used_Ctx :: struct {
	names:      [dynamic]string,
	seen:       map[string]struct{},
	work_alloc: mem.Allocator,
	is_svelte:  bool,
}

@(private = "file")
_record_used_name :: proc(ctx: ^_Template_Used_Ctx, name: string) {
	if len(name) == 0 {
		return
	}
	if name not_in ctx.seen {
		ctx.seen[name] = {}
		_, _ = append(&ctx.names, name)
	}
	// Svelte `$store` auto-subscription: `$count` references `count`.
	if ctx.is_svelte && len(name) > 1 && name[0] == '$' && name[1] != '$' {
		sub := name[1:]
		if sub not_in ctx.seen {
			ctx.seen[sub] = {}
			_, _ = append(&ctx.names, sub)
		}
	}
}

@(private = "file")
_record_root_ident :: proc(ctx: ^_Template_Used_Ctx, dotted: string) {
	if len(dotted) == 0 {
		return
	}
	dot := strings.index_byte(dotted, '.')
	root := dotted[:dot] if dot > 0 else dotted
	_record_used_name(ctx, root)
}

@(private = "file")
_collect_js_node_used_names :: proc(ctx: ^_Template_Used_Ctx, expr: ast.Expr) {
	if expr == nil {
		return
	}
	wctx: ast.Walk_Ctx
	ast.walk_ctx_init(&wctx, ctx.work_alloc, ctx)
	defer ast.walk_ctx_destroy(&wctx)

	v := ast.Visitor{
		enter_node = _collect_js_used_enter,
	}
	ast.walk_expr(expr, &v, &wctx)
}

@(private = "file")
_collect_js_type_used_names :: proc(ctx: ^_Template_Used_Ctx, tn: ast.Ts_Type) {
	if tn == nil {
		return
	}
	wctx: ast.Walk_Ctx
	ast.walk_ctx_init(&wctx, ctx.work_alloc, ctx)
	defer ast.walk_ctx_destroy(&wctx)

	v := ast.Visitor{
		enter_node = _collect_js_used_enter,
	}
	ast.walk_ts_type(tn, &v, &wctx)
}

@(private = "file")
_collect_js_stmt_used_names :: proc(ctx: ^_Template_Used_Ctx, stmt: ast.Stmt) {
	if stmt == nil {
		return
	}
	wctx: ast.Walk_Ctx
	ast.walk_ctx_init(&wctx, ctx.work_alloc, ctx)
	defer ast.walk_ctx_destroy(&wctx)

	v := ast.Visitor{
		enter_node = _collect_js_used_enter,
	}
	ast.walk_stmt(stmt, &v, &wctx)
}

@(private = "file")
_collect_js_used_enter :: proc(wctx: ^ast.Walk_Ctx, node: ast.Ast_Node) -> ast.Walk_Control {
	c := (^_Template_Used_Ctx)(wctx.user_data)
	#partial switch n in node {
	case ^ast.Ident_Ref:
		if n != nil {
			_record_used_name(c, n.name)
		}
	case ^ast.Ts_Type_Reference:
		if n != nil {
			if n.qualified != nil {
				_collect_ts_type_name_root(c, n.qualified)
			} else if len(n.ident.name) > 0 {
				_record_used_name(c, n.ident.name)
			}
		}
	case ^ast.Ts_Type_Query:
		if n != nil {
			#partial switch en in n.expr_name {
			case ^ast.Ident_Ref:
				if en != nil {
					_record_used_name(c, en.name)
				}
			case ^ast.Ts_Qualified_Name:
				if en != nil {
					_collect_ts_type_name_root(c, en)
				}
			}
		}
	case ^ast.Host_Expr:
		if !c.is_svelte && n != nil {
			if child, ok := astro.host_expr_to_node(n); ok {
				_walk_astro_used_single_node(c, child, 0)
			}
		}
	}
	return .Continue
}

@(private = "file")
_collect_ts_type_name_root :: proc(ctx: ^_Template_Used_Ctx, tn: ast.Ts_Type_Name, depth: int = 0) {
	if tn == nil || depth >= 16 {
		return
	}
	switch t in tn {
	case ^ast.Ident_Ref:
		if t != nil {
			_record_used_name(ctx, t.name)
		}
	case ^ast.Ts_Qualified_Name:
		if t != nil {
			_collect_ts_type_name_root(ctx, t.left, depth + 1)
		}
	case ^ast.This_Expr:
	}
}

@(private = "file")
_collect_svelte_attrs_used_names :: proc(ctx: ^_Template_Used_Ctx, attrs: []svelte.Attr_Item) {
	for item in attrs {
		switch it in item {
		case ^svelte.Attribute:
			if it == nil {
				continue
			}
			if it.is_shorthand {
				_record_used_name(ctx, it.name)
			}
			for part in it.parts {
				if et, ok := part.(^svelte.Expression_Tag); ok && et != nil && et.expr != nil {
					_collect_js_node_used_names(ctx, et.expr)
				}
			}
		case ^svelte.Directive:
			if it == nil {
				continue
			}
			#partial switch it.kind {
			case .Use, .Transition, .In, .Out, .Animate:
				// Directive name itself references a JS action/transition/animation function (or member root).
				_record_root_ident(ctx, it.name)
			case .Bind, .Class, .Style:
				if it.is_shorthand || !it.has_value {
					_record_used_name(ctx, it.name)
				}
			}
			if it.expr != nil {
				_collect_js_node_used_names(ctx, it.expr)
			}
			for part in it.parts {
				if et, ok := part.(^svelte.Expression_Tag); ok && et != nil && et.expr != nil {
					_collect_js_node_used_names(ctx, et.expr)
				}
			}
		case ^svelte.Spread_Attr:
			if it != nil && it.expr != nil {
				_collect_js_node_used_names(ctx, it.expr)
			}
		case ^svelte.Attach_Tag:
			// Walked once via `svelte.walk_node` -> `case ^svelte.Attach_Tag:`.
		}
	}
}

@(private = "file")
_collect_svelte_binding_pattern_exprs :: proc(ctx: ^_Template_Used_Ctx, pat: ast.Binding_Pattern) {
	if pat == nil {
		return
	}
	switch p in pat {
	case ^ast.Binding_Ident, ^ast.Invalid_Binding:
	case ^ast.Object_Pattern:
		if p != nil {
			for &prop in p.properties {
				if prop.computed {
					if k_expr, ok := ast.property_key_as_expr(ast.binding_property_key(&prop)); ok {
						_collect_js_node_used_names(ctx, k_expr)
					}
				}
				_collect_svelte_binding_pattern_exprs(ctx, prop.value)
			}
			if p.rest != nil {
				_collect_svelte_binding_pattern_exprs(ctx, p.rest.argument)
			}
		}
	case ^ast.Array_Pattern:
		if p != nil {
			for elem in p.elements {
				if bp, ok := elem.(ast.Binding_Pattern); ok {
					_collect_svelte_binding_pattern_exprs(ctx, bp)
				}
			}
			if p.rest != nil {
				_collect_svelte_binding_pattern_exprs(ctx, p.rest.argument)
			}
		}
	case ^ast.Assignment_Pattern:
		if p != nil {
			_collect_svelte_binding_pattern_exprs(ctx, p.left)
			if p.right != nil {
				_collect_js_node_used_names(ctx, p.right)
			}
		}
	}
}

@(private = "file", require_results)
_collect_svelte_template_used_names :: proc(
	doc: ^svelte.Document,
	work_arena: ^arena.Arena,
) -> []string {
	if doc == nil || len(doc.children) == 0 {
		return nil
	}
	work_alloc := arena.allocator(work_arena)
	uctx := _Template_Used_Ctx{
		names      = make([dynamic]string, 0, 16, work_alloc),
		seen       = make(map[string]struct{}, 32, work_alloc),
		work_alloc = work_alloc,
		is_svelte  = true,
	}

	v := svelte.Visitor{
		user_data = &uctx,
		enter = proc(v: ^svelte.Visitor, node: svelte.Node, depth: u32) -> svelte.Walk_Action {
			_ = depth
			c := (^_Template_Used_Ctx)(v.user_data)
			#partial switch n in node {
			case ^svelte.Element:
				if n != nil {
					_collect_svelte_attrs_used_names(c, n.attrs)
				}
			case ^svelte.Component:
				if n != nil {
					if len(n.name_parts) > 0 {
						_record_used_name(c, n.name_parts[0])
					} else {
						_record_root_ident(c, n.name)
					}
					_collect_svelte_attrs_used_names(c, n.attrs)
				}
			case ^svelte.Svelte_Element:
				if n != nil {
					_collect_svelte_attrs_used_names(c, n.attrs)
					if n.tag_expr != nil {
						_collect_js_node_used_names(c, n.tag_expr)
					}
				}
			case ^svelte.Slot_Element:
				if n != nil {
					_collect_svelte_attrs_used_names(c, n.attrs)
				}
			case ^svelte.Expression_Tag:
				if n != nil && n.expr != nil {
					_collect_js_node_used_names(c, n.expr)
				}
			case ^svelte.Html_Tag:
				if n != nil && n.expr != nil {
					_collect_js_node_used_names(c, n.expr)
				}
			case ^svelte.Render_Tag:
				if n != nil && n.expr != nil {
					_collect_js_node_used_names(c, n.expr)
				}
			case ^svelte.Attach_Tag:
				if n != nil && n.expr != nil {
					_collect_js_node_used_names(c, n.expr)
				}
			case ^svelte.Debug_Tag:
				if n != nil {
					for id in n.identifiers {
						_record_used_name(c, id.name)
					}
				}
			case ^svelte.If_Block:
				if n != nil && n.test != nil {
					_collect_js_node_used_names(c, n.test)
				}
			case ^svelte.Each_Block:
				if n != nil {
					if n.expr != nil {
						_collect_js_node_used_names(c, n.expr)
					}
					if n.binding != nil {
						_collect_svelte_binding_pattern_exprs(c, n.binding)
					}
					if n.binding_type != nil {
						_collect_js_type_used_names(c, n.binding_type)
					}
					if n.key_expr != nil {
						_collect_js_node_used_names(c, n.key_expr)
					}
				}
			case ^svelte.Await_Block:
				if n != nil {
					if n.expr != nil {
						_collect_js_node_used_names(c, n.expr)
					}
					if n.value_pattern != nil {
						_collect_svelte_binding_pattern_exprs(c, n.value_pattern)
					}
					if n.value_type != nil {
						_collect_js_type_used_names(c, n.value_type)
					}
					if n.error_pattern != nil {
						_collect_svelte_binding_pattern_exprs(c, n.error_pattern)
					}
					if n.error_type != nil {
						_collect_js_type_used_names(c, n.error_type)
					}
				}
			case ^svelte.Key_Block:
				if n != nil && n.expr != nil {
					_collect_js_node_used_names(c, n.expr)
				}
			case ^svelte.Snippet_Block:
				if n != nil && n.params != nil {
					for &item in n.params.items {
						_collect_svelte_binding_pattern_exprs(c, item.pattern)
						if item.type_annotation != nil {
							_collect_js_type_used_names(c, item.type_annotation)
						}
						if item.initializer != nil {
							_collect_js_node_used_names(c, item.initializer)
						}
					}
					if n.params.rest != nil && n.params.rest.type_annotation != nil {
						_collect_js_type_used_names(c, n.params.rest.type_annotation)
					}
				}
			case ^svelte.Const_Tag:
				if n != nil && n.decl != nil {
					_collect_js_stmt_used_names(c, n.decl)
				}
			case ^svelte.Let_Tag:
				if n != nil && n.decl != nil {
					_collect_js_stmt_used_names(c, n.decl)
				}
			}
			return .Continue
		},
	}

	for child in doc.children {
		_ = svelte.walk_node(child, &v, 0)
	}
	return uctx.names[:]
}

@(private = "file")
_collect_astro_attrs_used_names :: proc(ctx: ^_Template_Used_Ctx, attrs: []astro.Attr_Item) {
	for item in attrs {
		switch it in item {
		case ^astro.Attribute:
			if it != nil && it.expr != nil {
				_collect_js_node_used_names(ctx, it.expr)
			}
		case ^astro.Directive:
			if it != nil && it.expr != nil {
				_collect_js_node_used_names(ctx, it.expr)
			}
		case ^astro.Spread_Attribute:
			if it != nil && it.expr != nil {
				_collect_js_node_used_names(ctx, it.expr)
			}
		case ^astro.Shorthand_Attribute:
			if it != nil {
				_record_used_name(ctx, it.name)
				if it.expr != nil {
					_collect_js_node_used_names(ctx, it.expr)
				}
			}
		case ^astro.Tag_Comment:
		}
	}
}

@(private = "file")
_walk_astro_used_nodes :: proc(ctx: ^_Template_Used_Ctx, nodes: []astro.Node, depth: int) {
	if depth > 512 {
		return
	}
	for node in nodes {
		_walk_astro_used_single_node(ctx, node, depth)
	}
}

@(private = "file")
_walk_astro_used_single_node :: proc(ctx: ^_Template_Used_Ctx, node: astro.Node, depth: int) {
	if depth > 512 {
		return
	}
	#partial switch n in node {
	case ^astro.Element:
		if n != nil {
			_collect_astro_attrs_used_names(ctx, n.attrs)
			if len(n.children) > 0 {
				_walk_astro_used_nodes(ctx, n.children, depth + 1)
			}
		}
	case ^astro.Component:
		if n != nil {
			_record_root_ident(ctx, n.name)
			_collect_astro_attrs_used_names(ctx, n.attrs)
			if len(n.children) > 0 {
				_walk_astro_used_nodes(ctx, n.children, depth + 1)
			}
		}
	case ^astro.Fragment:
		if n != nil && len(n.children) > 0 {
			_walk_astro_used_nodes(ctx, n.children, depth + 1)
		}
	case ^astro.Slot:
		if n != nil {
			_collect_astro_attrs_used_names(ctx, n.attrs)
			if len(n.children) > 0 {
				_walk_astro_used_nodes(ctx, n.children, depth + 1)
			}
		}
	case ^astro.Script_Block:
		// Collect ONLY attributes (e.g. `define:vars={{ ... }}`, `set:html={...}`), NEVER client script body!
		if n != nil {
			_collect_astro_attrs_used_names(ctx, n.attrs)
		}
	case ^astro.Style_Block:
		// Collect ONLY attributes (e.g. `define:vars={{ ... }}`), NEVER CSS body.
		if n != nil {
			_collect_astro_attrs_used_names(ctx, n.attrs)
		}
	case ^astro.Expression:
		if n != nil {
			if len(n.implicit_children) > 0 {
				_walk_astro_used_nodes(ctx, n.implicit_children, depth + 1)
			}
			if n.expr != nil {
				_collect_js_node_used_names(ctx, n.expr)
			}
		}
	}
}

@(private = "file", require_results)
_collect_astro_template_used_names :: proc(
	doc: ^astro.Document,
	work_arena: ^arena.Arena,
) -> []string {
	if doc == nil {
		return nil
	}
	work_alloc := arena.allocator(work_arena)
	uctx := _Template_Used_Ctx{
		names      = make([dynamic]string, 0, 16, work_alloc),
		seen       = make(map[string]struct{}, 32, work_alloc),
		work_alloc = work_alloc,
		is_svelte  = false,
	}
	_walk_astro_used_nodes(&uctx, doc.children, 0)
	// Also walk `doc.scripts` / `doc.styles` attributes (e.g. `define:vars`) in case any are hoisted outside children.
	for sc in doc.scripts {
		if sc != nil {
			_collect_astro_attrs_used_names(&uctx, sc.attrs)
		}
	}
	for st in doc.styles {
		if st != nil {
			_collect_astro_attrs_used_names(&uctx, st.attrs)
		}
	}
	return uctx.names[:]
}

@(private = "file")
_lint_svelte_script_block :: proc(
	blk: ^svelte.Script_Block,
	host_src: string,
	sf: ^source.Source_File,
	rules: ^lint_core.Rule_Config,
	js_complexity: lint_js.Complexity_Thresholds,
	bag: ^diag.Diag_Bag,
	work_arena: ^arena.Arena,
	alloc: mem.Allocator,
	sem: ^semantic.Semantic = nil,
	extra_globals: []string = nil,
	template_used_names: []string = nil,
	template_mutated_names: []string = nil,
	scope_start: syntax.Scope_Id = syntax.SCOPE_ID_ROOT,
	scope_end: syntax.Scope_Id = syntax.Scope_Id(0),
) {
	if blk == nil || !blk.parsed || blk.parse.program == nil {
		return
	}
	eff_globals := extra_globals if extra_globals != nil else SVELTE_EXTRA_GLOBALS[:]
	body_src := _slice_span_safe(host_src, blk.body_span, sf.desc.base_offset)
	lint_js.lint_program(
		blk.parse.program,
		sem,
		body_src,
		sf,
		lint_js.JS_Lint_Options{
			rules                  = rules,
			complexity             = js_complexity,
			extra_globals          = eff_globals,
			template_used_names    = template_used_names,
			template_mutated_names = template_mutated_names,
			base_offset            = 0,
			scope_start            = scope_start,
			scope_end              = scope_end,
			is_embedded            = false,
			is_svelte_component    = true,
			is_ts                  = blk.is_ts,
		},
		bag,
		work_arena,
		alloc,
	)
}

@(private = "file", require_results)
_dialect_to_suppression_mode :: proc "contextless" (d: File_Dialect) -> lint_core.Suppression_Scan_Mode {
	switch d {
	case .JS, .TS, .D_TS, .JSON, .JSONC:
		return .JS_TS
	case .JSX, .TSX:
		return .JSX
	case .CSS:
		return .CSS
	case .HTML, .TOML, .YAML, .XML, .Markdown:
		return .Markup
	case .Svelte:
		return .Svelte
	case .Astro:
		return .Astro
	case .Unknown:
		return .Auto
	}
	return .Auto
}

@(private = "file", require_results)
_hash_src_ta :: #force_inline proc(s: string) -> u64 {
	if len(s) == 0 {
		empty: [1]u8
		return xxhash.XXH3_64(empty[:0])
	}
	return xxhash.XXH3_64(transmute([]u8)s)
}

@(private = "file", require_results)
_extract_astro_define_vars_names :: proc(
	work_arena: ^arena.Arena,
	attrs: []astro.Attr_Item,
) -> []string {
	dv: ^astro.Directive = nil
	for item in attrs {
		if dir, is_dir := item.(^astro.Directive); is_dir && dir != nil && dir.prefix == .Define_Vars {
			dv = dir
			break
		}
	}
	if dv == nil || dv.expr == nil {
		return nil
	}
	obj, is_obj := ast.expr_without_parens(dv.expr).(^ast.Object_Expr)
	if !is_obj || obj == nil || len(obj.properties) == 0 {
		return nil
	}

	names, err := make([dynamic]string, 0, len(obj.properties), arena.allocator(work_arena))
	if err != .None {
		return nil
	}
	for prop in obj.properties {
		p, is_p := prop.(^ast.Object_Property)
		if !is_p || p == nil || (.Computed in p.flags) {
			continue
		}
		#partial switch k in ast.object_property_key(p) {
		case ^ast.Ident_Name:
			if k != nil && len(k.name) > 0 {
				_, _ = append(&names, k.name)
			}
		case ^ast.String_Literal:
			if k != nil && len(k.value) > 0 {
				_, _ = append(&names, string(k.value))
			}
		}
	}
	return names[:]
}

@(private = "file", require_results)
_build_plugin_tokens :: proc(
	work_arena: ^arena.Arena,
	tokens: []lexer.Token,
) -> []lint_plugin.Mimir_Plugin_Token {
	if len(tokens) == 0 {
		return nil
	}
	out, err := arena.alloc_slice(work_arena, lint_plugin.Mimir_Plugin_Token, len(tokens))
	if err != nil {
		return nil
	}
	for tok, i in tokens {
		s := lexer.token_span(tok)
		out[i] = lint_plugin.Mimir_Plugin_Token{
			kind  = u16(tok.kind),
			start = s.start,
			end   = s.end,
		}
	}
	return out
}

@(private = "file", require_results)
_plugin_host_matches_dialect :: proc "contextless" (
	host: ^lint_plugin.Plugin_Host,
	dialect: File_Dialect,
) -> bool {
	if host == nil || len(host.plugins) == 0 {
		return false
	}
	dmask := lint_plugin.dialect_to_mask(dialect_to_plugin_id(dialect))
	if dmask == 0 {
		return false
	}
	for p in host.plugins {
		if p.dialect_mask == lint_plugin.MIMIR_DIALECT_MASK_ALL || (p.dialect_mask & dmask) != 0 {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_validate_rule_override_slice :: proc(
	entries: []config.Lint_Rule_Override,
	bag: ^diag.Diag_Bag,
	sf: ^source.Source_File,
) -> bool {
	all_ok := true
	source_id := sf.id if sf != nil else sp.SOURCE_ID_NONE
	for entry in entries {
		if lint_core.is_valid_rule_pattern(entry.name) {
			continue
		}
		all_ok = false
		if bag != nil {
			_, suggestion, _ := lint_core.validate_rule_name(entry.name)
			has_sugg := len(suggestion) > 0
			d := diag.Diagnostic{
				span      = entry.name_span,
				source_id = source_id,
				code      = lint_core.DIAG_X_LINT_UNKNOWN_SUPPRESSION,
				severity  = .Error,
				tag       = "lint/unknown-rule",
				found     = entry.name,
				expected  = suggestion if has_sugg else "valid rule name or domain/*",
				hint      = "replace with closest rule name" if has_sugg else "run 'mimir lint --list-rules' to view valid rules",
			}
			if has_sugg && sp.is_valid(entry.name_span) {
				diag.diag_set_fix(&d, diag.Fix_Edit{span = entry.name_span, replacement = suggestion}, .Suggestion)
			}
			diag.bag_push(bag, d)
		}
	}
	return all_ok
}

@(private = "file", require_results)
_config_to_rule_severity :: #force_inline proc "contextless" (s: config.Lint_Rule_Severity) -> lint_core.Rule_Severity {
	switch s {
	case .Off:
		return .Off
	case .Warn:
		return .Warning
	case .Error:
		return .Error
	}
	return .Off
}

@(private = "file", require_results)
_source_descriptor_for_dialect :: proc "contextless" (
	dialect: File_Dialect,
	file_path: string,
) -> source.Source_Descriptor {
	if detected, ok := source.descriptor_from_path(file_path); ok {
		return detected
	}
	#partial switch dialect {
	case .JS:
		return source.descriptor_js(.Unambiguous)
	case .TS:
		return source.descriptor_ts(.Unambiguous)
	case .D_TS:
		return source.descriptor_dts()
	case .JSX:
		d := source.descriptor_js(.Unambiguous)
		d.host = .JSX
		d.features += {.JSX}
		return d
	case .TSX:
		d := source.descriptor_ts(.Unambiguous)
		d.host = .JSX
		d.features += {.JSX}
		return d
	case .Svelte:
		d := source.descriptor_js(.Module)
		d.host = .Svelte
		return d
	case .Astro:
		d := source.descriptor_ts(.Module)
		d.host = .Astro
		return d
	}
	return {}
}

@(private = "file", require_results)
_slice_span_safe :: proc "contextless" (src: string, s: sp.Span, base_offset: u32) -> string {
	if !sp.is_valid(s) {
		return ""
	}
	local, ok := sp.unshift(s, base_offset)
	if !ok {
		return ""
	}
	out, slice_ok := sp.slice(local, src)
	return out if slice_ok else ""
}

@(private = "file", require_results)
_has_svg_extension :: proc "contextless" (path: string) -> bool {
	if len(path) < 5 {
		return false
	}
	n := len(path)
	if path[n - 4] != '.' {
		return false
	}
	// Reject stemless ".svg".
	if n == 4 || path[n - 5] == '/' || path[n - 5] == '\\' {
		return false
	}
	a := _ascii_lower(path[n - 3])
	b := _ascii_lower(path[n - 2])
	c := _ascii_lower(path[n - 1])
	return a == 's' && b == 'v' && c == 'g'
}

@(private = "file", require_results)
_is_svelte_module_path :: proc "contextless" (path: string) -> bool {
	return _has_suffix_ci(path, ".svelte.ts") || _has_suffix_ci(path, ".svelte.js")
}

@(private = "file", require_results)
_has_suffix_ci :: proc "contextless" (s, lower_suffix: string) -> bool {
	if len(s) < len(lower_suffix) {
		return false
	}
	off := len(s) - len(lower_suffix)
	for i in 0 ..< len(lower_suffix) {
		if _ascii_lower(s[off + i]) != lower_suffix[i] {
			return false
		}
	}
	return true
}

@(private = "file", require_results)
_ascii_lower :: #force_inline proc "contextless" (b: u8) -> u8 {
	if b >= 'A' && b <= 'Z' {
		return b + ('a' - 'A')
	}
	return b
}

@(private = "file", require_results)
_override_matches_path :: proc "contextless" (globs: []string, rel_path: string) -> bool {
	for pat in globs {
		if workspace.glob_match(pat, rel_path) {
			return true
		}
	}
	return false
}

@(private = "file")
_promote_warnings_to_errors :: proc "contextless" (bag: ^diag.Diag_Bag) {
	if bag == nil {
		return
	}
	err_count: u32 = 0
	warn_count: u32 = 0
	for &d in bag.items {
		if d.severity == .Warning {
			d.severity = .Error
		}
		#partial switch d.severity {
		case .Error:
			err_count += 1
		case .Warning:
			warn_count += 1
		}
	}
	bag.error_count = err_count
	bag.warning_count = warn_count
}

@(private = "file")
_destroy_file_result :: proc(f: ^Workspace_File_Result, alloc: mem.Allocator) {
	if f == nil {
		return
	}
	diag.bag_destroy(&f.diags)
	if len(f.source_text) > 0 {
		delete(f.source_text, alloc)
	}
	if len(f.read_err) > 0 {
		delete(f.read_err, alloc)
	}
	if len(f.write_err) > 0 {
		delete(f.write_err, alloc)
	}
	if f._owns_paths {
		if len(f.abs_path) > 0 {
			delete(f.abs_path, alloc)
		}
		if len(f.rel_path) > 0 {
			delete(f.rel_path, alloc)
		}
	}
	f^ = {}
}

@(private = "file", require_results)
_normalize_path_slashes_alloc :: proc(path: string, scratch: ^arena.Arena, alloc: mem.Allocator) -> string {
	if len(path) == 0 {
		return ""
	}
	if scratch != nil && alloc.data != rawptr(scratch) {
		tmp := arena.temp_begin(scratch)
		defer arena.temp_end(tmp)
		norm := resolver.normalize_path(scratch, path)
		cloned, _ := strings.clone(norm, alloc)
		return cloned
	}
	buf, err := make([]u8, len(path), alloc)
	if err != .None {
		return ""
	}
	for i in 0 ..< len(path) {
		buf[i] = '/' if path[i] == '\\' else path[i]
	}
	return string(buf)
}

@(private = "file", require_results)
_normalize_dir_slashes_alloc :: proc(dir: string, scratch: ^arena.Arena, alloc: mem.Allocator) -> string {
	s := _normalize_path_slashes_alloc(dir, scratch, alloc)
	end := len(s)
	for end > 1 && s[end - 1] == '/' {
		end -= 1
	}
	if end == len(s) {
		return s
	}
	trimmed, _ := strings.clone(s[:end], alloc)
	delete(s, alloc)
	return trimmed
}

@(private = "file", require_results)
_rel_or_orig_path :: proc "contextless" (norm_root: string, path: string) -> string {
	if len(norm_root) > 0 && norm_root != "/" && len(path) > len(norm_root) + 1 {
		if path[:len(norm_root)] == norm_root && path[len(norm_root)] == '/' {
			return path[len(norm_root) + 1:]
		}
	}
	return path
}
