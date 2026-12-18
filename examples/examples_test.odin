package examples

import "base:runtime"
import "core:io"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:ast"
import "mimir:diag"
import "mimir:parser"
import "mimir:semantic"
import "mimir:source"
import sp "mimir:span"
import "mimir:syntax"
import css_ast "mimir_css:ast"
import css_parser "mimir_css:parser"
import css_semantic "mimir_css:semantic"
import css_syntax "mimir_css:syntax"

// =============================================================================
// 1. Mini Linter Tests (Rules X9001/X9002/X9003, Autofix Re-Parse, Ast_Kind_Set Skip)
// =============================================================================

@(test)
test_mini_linter_rules_autofix_reparse_and_formatting :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	src := `function compute(x) {
	debugger;
	var total = x + 1;
	const unusedLocal = 99;
	const _ignored = 0;
	return total;
}
`
	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "app.js", src, source.descriptor_js(.Script))
	testing.expect(t, sf_err == nil, "from_string should succeed")

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&a)), runtime.Allocator_Error.None)

	stats: Lint_Stats
	fixed: string
	edit_err: source.Edit_Error
	compact: string
	jsonl: string
	fmt_err: io.Error
	{
		prev := context.allocator
		context.allocator = runtime.panic_allocator()
		defer context.allocator = prev

		fixed, edit_err = lint_source(&a, &sf, &bag, {}, &stats)
		compact, jsonl, fmt_err = format_compact_and_jsonl(&a, &bag, &sf)
	}

	testing.expect(t, edit_err == nil, "apply_edits must succeed")
	testing.expect_value(t, fmt_err, io.Error.None)
	testing.expect_value(t, stats.ast_walk_skipped, false)
	testing.expect_value(t, stats.edits_applied, 2)

	// Expect exactly 3 lint findings: X9001 (no_debugger), X9002 (no_var), X9003 (no_unused_vars for unusedLocal; _ignored skipped).
	testing.expect_value(t, len(bag.items), 3)
	if len(bag.items) == 3 {
		testing.expect_value(t, bag.items[0].code, RULE_NO_DEBUGGER)
		testing.expect_value(t, bag.items[0].tag, "no_debugger")
		s0, ok0 := diag.diag_fix_safety(&bag.items[0])
		testing.expect(t, ok0 && s0 == .Safe, "X9001 must carry Safe inline fix")

		testing.expect_value(t, bag.items[1].code, RULE_NO_VAR)
		testing.expect_value(t, bag.items[1].tag, "no_var")
		s1, ok1 := diag.diag_fix_safety(&bag.items[1])
		testing.expect(t, ok1 && s1 == .Suggestion, "X9002 must carry Suggestion inline fix")

		testing.expect_value(t, bag.items[2].code, RULE_NO_UNUSED_VARS)
		testing.expect_value(t, bag.items[2].tag, "no_unused_vars")
		testing.expect_value(t, bag.items[2].found, "unusedLocal")
	}

	// Verify compact 1-line and JSONL formats include stable codes and inline fixes.
	testing.expect(t, strings.contains(compact, "E[X9001] no_debugger"), "compact must include X9001")
	testing.expect(t, strings.contains(compact, "fix="), "compact must render safe fix=")
	testing.expect(t, strings.contains(compact, "W[X9002] no_var"), "compact must include X9002")
	testing.expect(t, strings.contains(compact, "fix?="), "compact must render suggestion fix?=")
	testing.expect(t, strings.contains(compact, "W[X9003] no_unused_vars"), "compact must include X9003")
	testing.expect(t, !strings.contains(compact, "_ignored"), "_-prefixed locals must not be flagged")

	testing.expect(t, strings.contains(jsonl, `"c":"X9001"`), "jsonl must include X9001")
	testing.expect(t, strings.contains(jsonl, `"c":"X9002"`), "jsonl must include X9002")
	testing.expect(t, strings.contains(jsonl, `"c":"X9003"`), "jsonl must include X9003")
	testing.expect(t, strings.contains(jsonl, `"k":"safe"`), "jsonl must encode safe fix safety")
	testing.expect(t, strings.contains(jsonl, `"k":"sug"`), "jsonl must encode suggestion fix safety")

	// Fixed source must have debugger removed and `var` rewritten to `let`.
	testing.expect(t, !strings.contains(fixed, "debugger"), "fixed source must remove debugger")
	testing.expect(t, strings.contains(fixed, "let total = x + 1;"), "fixed source must rewrite var -> let")

	// Verify `safe_fixes_only = true` applies X9001 (Safe) while skipping X9002 (Suggestion).
	{
		a_safe: arena.Arena
		testing.expect_value(t, arena.init(&a_safe), runtime.Allocator_Error.None)
		defer arena.destroy(&a_safe)

		bag_safe: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag_safe, {}, arena.allocator(&a_safe)), runtime.Allocator_Error.None)

		safe_stats: Lint_Stats
		prev := context.allocator
		context.allocator = runtime.panic_allocator()
		safe_fixed, safe_err := lint_source(&a_safe, &sf, &bag_safe, {safe_fixes_only = true}, &safe_stats)
		context.allocator = prev

		testing.expect(t, safe_err == nil, "safe_fixes_only apply_edits ok")
		testing.expect_value(t, safe_stats.edits_applied, 1)
		testing.expect(t, !strings.contains(safe_fixed, "debugger"), "safe fix removes debugger")
		testing.expect(t, strings.contains(safe_fixed, "var total = x + 1;"), "suggestion fix skipped in safe_fixes_only mode")
	}

	// Re-parse and re-lint the autofixed output in a second arena: 0 parse errors, 0 X9001/X9002!
	a2: arena.Arena
	testing.expect_value(t, arena.init(&a2), runtime.Allocator_Error.None)
	defer arena.destroy(&a2)

	sf2, sf2_err := source.from_string(sp.SOURCE_ID_FIRST, "app.fixed.js", fixed, source.descriptor_js(.Script))
	testing.expect(t, sf2_err == nil, "from_string(fixed) ok")

	bag2: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag2, {}, arena.allocator(&a2)), runtime.Allocator_Error.None)

	stats2: Lint_Stats
	{
		prev := context.allocator
		context.allocator = runtime.panic_allocator()
		defer context.allocator = prev

		_, edit_err2 := lint_source(&a2, &sf2, &bag2, {}, &stats2)
		testing.expect(t, edit_err2 == nil, "re-lint apply_edits ok")
	}

	testing.expect_value(t, bag2.error_count, u32(0))
	testing.expect_value(t, stats2.edits_applied, 0)
	testing.expect_value(t, len(bag2.items), 1)
	if len(bag2.items) == 1 {
		testing.expect_value(t, bag2.items[0].code, RULE_NO_UNUSED_VARS)
	}
}

@(test)
test_mini_linter_ast_kind_set_whole_file_skip :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	// Contains neither Debugger_Stmt nor Variable_Declaration -> O(1) whole-file AST skip!
	src := "export function add(a, b) { return a + b; }\n"
	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "clean.mjs", src, source.descriptor_js(.Module))
	testing.expect(t, sf_err == nil, "from_string ok")

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&a)), runtime.Allocator_Error.None)

	stats: Lint_Stats
	fixed: string
	edit_err: source.Edit_Error
	{
		prev := context.allocator
		context.allocator = runtime.panic_allocator()
		defer context.allocator = prev

		fixed, edit_err = lint_source(&a, &sf, &bag, {}, &stats)
	}

	testing.expect(t, edit_err == nil, "apply_edits ok")
	testing.expect_value(t, stats.ast_walk_skipped, true)
	testing.expect_value(t, len(bag.items), 0)
	testing.expect_value(t, fixed, src)
}

// =============================================================================
// 2. Zero-Codegen TypeScript Stripper Tests
// =============================================================================

@(test)
test_ts_stripper_erasable_to_valid_pure_js :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	ts_src := `import type { Config, Token } from "./types";
import { helper, type InlineType } from "./helper";
export type { Token };
export type Id = string | number;
export interface Runner<T extends object = Record<string, unknown>> {
	readonly id: T;
	exec(input?: number): Promise<T>;
}
declare const BUILD_SHA: string;
declare function ambientLog(msg: string): void;
export class Engine<T> implements Runner<Record<string, T>> {
	public readonly id!: Record<string, T>;
	label?: string;
	async exec(this: Engine<T>, input?: number): Promise<Record<string, T>> {
		const n: number = (input! as number) satisfies number;
		return helper<T>(n);
	}
}
const identity = <U,>(v: U): U => v;
`
	ts_desc, desc_ok := source.descriptor_from_path("engine.ts")
	testing.expect(t, desc_ok && source.descriptor_is_ts(ts_desc), "engine.ts descriptor ok")
	sf_ts, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "engine.ts", ts_src, ts_desc)
	testing.expect(t, sf_err == nil, "from_string ok")

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&a)), runtime.Allocator_Error.None)

	strip_res: Strip_Result
	{
		prev := context.allocator
		context.allocator = runtime.panic_allocator()
		defer context.allocator = prev

		strip_res = strip_typescript(&a, &sf_ts, &bag)
	}

	testing.expect_value(t, strip_res.has_parse_errors, false)
	testing.expect_value(t, strip_res.has_non_erasable_ts, false)
	testing.expect(t, strip_res.edit_err == nil, "strip edit_err must be nil")
	testing.expectf(t, strip_res.edits_applied >= 12, "expected >= 12 TS deletions, got %d", strip_res.edits_applied)

	// Re-parse stripped output as PURE JavaScript (.mjs) with 0 errors!
	a_js: arena.Arena
	testing.expect_value(t, arena.init(&a_js), runtime.Allocator_Error.None)
	defer arena.destroy(&a_js)

	js_desc, js_ok := source.descriptor_from_path("engine.mjs")
	testing.expect(t, js_ok && !source.descriptor_is_ts(js_desc), "engine.mjs must be pure JS")
	sf_js, sf_js_err := source.from_string(sp.SOURCE_ID_FIRST, "engine.mjs", strip_res.js_source, js_desc)
	testing.expect(t, sf_js_err == nil, "from_string(js) ok")

	bag_js: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag_js, {}, arena.allocator(&a_js)), runtime.Allocator_Error.None)

	res_js: parser.Parse_Result
	{
		prev := context.allocator
		context.allocator = runtime.panic_allocator()
		defer context.allocator = prev

		res_js = parser.parse(&a_js, &sf_js, &bag_js)
	}

	testing.expectf(
		t,
		!res_js.has_errors && !res_js.has_fatal_error && len(bag_js.items) == 0,
		"stripped pure JS failed to parse (diags=%d):\n%s",
		len(bag_js.items),
		strip_res.js_source,
	)
	// Remaining runtime statements: `import { helper }`, `export class Engine`, `const identity = ...`.
	testing.expect_value(t, len(res_js.program.body), 3)
}

@(test)
test_ts_stripper_detects_non_erasable_constructs :: proc(t: ^testing.T) {
	cases := [?]string{
		"enum Color { Red, Blue }\n",
		"class Box { constructor(public readonly size: number) {} }\n",
	}

	for src in cases {
		a: arena.Arena
		testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
		defer arena.destroy(&a)

		sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "non_erasable.ts", src, source.descriptor_ts(.Module))
		testing.expect(t, sf_err == nil, "from_string ok")

		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&a)), runtime.Allocator_Error.None)

		res: Strip_Result
		{
			prev := context.allocator
			context.allocator = runtime.panic_allocator()
			defer context.allocator = prev

			res = strip_typescript(&a, &sf, &bag)
		}

		testing.expect_value(t, res.has_parse_errors, false)
		testing.expect_value(t, res.has_non_erasable_ts, true)
		testing.expect_value(t, len(bag.items), 1)
		if len(bag.items) == 1 {
			testing.expect_value(t, bag.items[0].code, diag.DIAG_T_NON_ERASABLE_SYNTAX)
		}
	}
}

// =============================================================================
// 3. Mini Formatter Tests (Comments, Blank Lines, Paren Preservation, Literal Flags)
// =============================================================================

@(test)
test_mini_formatter_preserves_comments_blank_lines_parens_and_literals :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	src := `// Leading file comment
const greeting = 'hello'; // trailing greeting
const quoted = 'say "hi"';


// Separated by blank line
const mask = 0XFF_00;
const calc = (1 + 2) * 3;
function empty() {
/* dangling comment */
}
`
	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "fmt.js", src, source.descriptor_js(.Module))
	testing.expect(t, sf_err == nil, "from_string ok")

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&a)), runtime.Allocator_Error.None)

	formatted: string
	ok: bool
	{
		prev := context.allocator
		context.allocator = runtime.panic_allocator()
		defer context.allocator = prev

		formatted, ok = format_source(&a, &sf, &bag)
	}

	testing.expect(t, ok, "format_source must succeed")
	expected := `// Leading file comment
const greeting = "hello"; // trailing greeting
const quoted = 'say "hi"';

// Separated by blank line
const mask = 0xFF_00;
const calc = (1 + 2) * 3;
function empty() {
  /* dangling comment */
}
`
	testing.expect_value(t, formatted, expected)

	// Re-parse formatted output to guarantee syntactic validity.
	a2: arena.Arena
	testing.expect_value(t, arena.init(&a2), runtime.Allocator_Error.None)
	defer arena.destroy(&a2)

	sf2, _ := source.from_string(sp.SOURCE_ID_FIRST, "fmt.out.js", formatted, source.descriptor_js(.Module))
	bag2: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag2, {}, arena.allocator(&a2)), runtime.Allocator_Error.None)

	res2: parser.Parse_Result
	{
		prev := context.allocator
		context.allocator = runtime.panic_allocator()
		defer context.allocator = prev

		res2 = parser.parse(&a2, &sf2, &bag2)
	}
	testing.expect(t, !res2.has_errors && !res2.has_fatal_error, "formatted output must re-parse cleanly")
}

// =============================================================================
// 4. Svelte 5 Embedded-Host Adapter Tests
// =============================================================================

@(test)
test_svelte_adapter_runes_template_resolution_and_host_offsets :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	svelte_src := `<script lang="ts">
  let count = $state(0);
  const doubled = $derived(count * 2);
</script>
<button>{doubled + 1}</button>
`
	host_desc, desc_ok := source.descriptor_from_path("Counter.svelte")
	testing.expect(t, desc_ok && host_desc.host == .Svelte, "Counter.svelte descriptor ok")

	host_sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "Counter.svelte", svelte_src, host_desc)
	testing.expect(t, sf_err == nil, "from_string ok")

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&a)), runtime.Allocator_Error.None)

	res: Svelte_Analysis
	{
		prev := context.allocator
		context.allocator = runtime.panic_allocator()
		defer context.allocator = prev

		res = analyze_svelte_component(&a, &host_sf, &bag)
	}

	testing.expect_value(t, res.has_errors, false)
	testing.expect_value(t, len(bag.items), 0)
	testing.expect_value(t, len(res.template_exprs), 1)

	// Template expression `{doubled + 1}` must be anchored in exact `.svelte` host byte offsets!
	tpl_span := ast.expr_span(res.template_exprs[0])
	tpl_slice, slice_ok := source.slice(&host_sf, tpl_span)
	testing.expect(t, slice_ok, "template expr span must slice host_sf directly")
	testing.expect_value(t, tpl_slice, "doubled + 1")

	// Semantic verification: 0 unresolved references; `$state`, `$derived`, `count`, `doubled` all resolved!
	sc := &res.sem.semantic.scoping
	testing.expect_value(t, len(sc.root_unresolved_refs), 0)
	testing.expect_value(t, len(semantic.scoping_symbol_resolved_references(sc, res.state_sym)), 1)
	testing.expect_value(t, len(semantic.scoping_symbol_resolved_references(sc, res.derived_sym)), 1)

	count_sym, ok_count := semantic.find_binding_str(sc, syntax.SCOPE_ID_ROOT, "count")
	testing.expect(t, ok_count, "count binding must exist in script root scope")
	testing.expect_value(t, len(semantic.scoping_symbol_resolved_references(sc, count_sym)), 1)

	doubled_sym, ok_doubled := semantic.find_binding_str(sc, syntax.SCOPE_ID_ROOT, "doubled")
	testing.expect(t, ok_doubled, "doubled binding must exist in script root scope")
	testing.expect_value(t, len(semantic.scoping_symbol_resolved_references(sc, doubled_sym)), 1)
	testing.expect(t, .Template_Scope in semantic.scoping_scope_flags(sc, res.template_scope))
}

@(test)
test_svelte_adapter_host_file_line_col_error_reporting :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	// Line 1: comment
	// Line 2: <script lang="ts">
	// Line 3:   let count = $state(0);
	// Line 4:   const broken = ;
	// Line 5: </script>
	svelte_src := `<!-- Counter component -->
<script lang="ts">
  let count = $state(0);
  const broken = ;
</script>
<button>{count}</button>
`
	host_desc, _ := source.descriptor_from_path("Counter.svelte")
	host_sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "Counter.svelte", svelte_src, host_desc)
	testing.expect(t, sf_err == nil, "from_string ok")

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&a)), runtime.Allocator_Error.None)

	res: Svelte_Analysis
	rendered: string
	fmt_err: io.Error
	{
		prev := context.allocator
		context.allocator = runtime.panic_allocator()
		defer context.allocator = prev

		res = analyze_svelte_component(&a, &host_sf, &bag)
		rendered, fmt_err = format_svelte_diagnostics(&a, &bag, &host_sf)
	}

	testing.expect_value(t, res.has_errors, true)
	testing.expect_value(t, fmt_err, io.Error.None)
	testing.expect(t, len(bag.items) > 0, "expected syntax diagnostic inside <script>")
	// Diagnostic must report exact `.svelte` host line 4 (1-based), column 18 (`;`), NOT script-local line 3!
	testing.expectf(
		t,
		strings.contains(rendered, "Counter.svelte:4:18"),
		"expected host-file location Counter.svelte:4:18, got:\n%s",
		rendered,
	)
}

// =============================================================================
// 5. CSS Linter Tests (5 Semantic + Value Rules, Exact Spans, Synthetic Props)
// =============================================================================

@(test)
test_css_linter_all_five_rules_and_exact_spans :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	css_src := `@property --good-gap {
	syntax: "<length>";
	inherits: false;
	initial-value: 8px;
}
@property --bad-prop {
	syntax: "<not-a-real-type>";
	inherits: false;
	initial-value: 0px;
}
@keyframes fade-in {
	from { opacity: 0; }
	to { opacity: 1; }
}
:root {
	--accent: #336699;
}
.card {
	color: var(--accent);
	background: var(--host-theme-bg);
	border-color: var(--missing-token);
	animation: fade-in 200ms ease, ghost-spin 1s linear;
	.title {
		font-weight: 600;
	}
}
/* Duplicate resolved selector via CSS Nesting expansion (.card .title == .card { .title }) */
.card .title {
	letter-spacing: 0.02em;
}
/* Separate @media conditional scope must NOT trigger duplicate selector or descending specificity */
@media (min-width: 768px) {
	.card .title {
		font-size: 20px;
	}
}
/* Descending specificity chain: .nav a (0,1,1) followed by a (0,0,1) */
.nav a {
	color: var(--accent);
}
a {
	color: inherit;
}
`
	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "styles.css", css_src, source.Source_Descriptor{})
	testing.expect(t, sf_err == nil, "from_string should succeed")

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&a)), runtime.Allocator_Error.None)

	synthetic := [?]css_semantic.Synthetic_Custom_Property{
		{name = "--host-theme-bg", is_global = true},
	}

	res: Css_Lint_Result
	compact: string
	jsonl: string
	fmt_err: io.Error
	{
		prev := context.allocator
		context.allocator = runtime.panic_allocator()
		defer context.allocator = prev

		res = lint_css_source(
			&a,
			&sf,
			&bag,
			Css_Lint_Options{
				synthetic_custom_properties = synthetic[:],
			},
		)
		compact, jsonl, fmt_err = format_compact_and_jsonl(&a, &bag, &sf)
	}

	testing.expect_value(t, res.parse.has_errors, false)
	testing.expect_value(t, fmt_err, io.Error.None)

	// Verify exact per-rule counts: 1 hit per rule, 0 false positives from @media or synthetic props!
	testing.expect_value(t, res.stats.invalid_properties, 1)
	testing.expect_value(t, res.stats.undefined_vars, 1)
	testing.expect_value(t, res.stats.unknown_keyframes, 1)
	testing.expect_value(t, res.stats.duplicate_selectors, 1)
	testing.expect_value(t, res.stats.descending_specs, 1)
	testing.expect_value(t, res.stats.total_hits, 5)
	testing.expect_value(t, len(bag.items), 5)

	// Verify exact spans slice directly into `sf` for every single rule!
	found_dup := false
	found_desc := false
	found_undef := false
	found_prop := false
	found_kf := false
	for d in bag.items {
		raw, ok := source.slice(&sf, d.span)
		testing.expect(t, ok, "every CSS lint diagnostic span must slice source cleanly")
		switch d.code {
		case CSS_RULE_NO_INVALID_AT_PROPERTY:
			found_prop = true
			testing.expect(t, strings.contains(raw, "@property --bad-prop"), "invalid @property span must cover rule")
		case CSS_RULE_NO_UNDEFINED_CUSTOM_PROP:
			found_undef = true
			testing.expect_value(t, raw, "--missing-token")
			testing.expect_value(t, d.found, "--missing-token")
		case CSS_RULE_NO_UNKNOWN_KEYFRAMES:
			found_kf = true
			testing.expect_value(t, raw, "ghost-spin")
			testing.expect_value(t, d.found, "ghost-spin")
		case CSS_RULE_NO_DUPLICATE_SELECTORS:
			found_dup = true
			testing.expect_value(t, raw, ".card .title")
			testing.expect_value(t, d.found, ".card .title")
		case CSS_RULE_NO_DESCENDING_SPEC:
			found_desc = true
			testing.expect_value(t, raw, "a")
			testing.expect_value(t, d.found, "a")
		}
	}

	testing.expect(t, found_prop && found_undef && found_kf && found_dup && found_desc, "all 5 CSS lint rules must fire")
	testing.expect(t, !strings.contains(compact, "--host-theme-bg"), "synthetic custom prop must not be flagged")
	testing.expect(t, !strings.contains(compact, "fade-in"), "declared @keyframes must not be flagged")
	testing.expect(t, strings.contains(compact, "no_invalid_at_property"), "compact must include no_invalid_at_property")
	testing.expect(t, strings.contains(compact, "no_undefined_custom_property"), "compact must include no_undefined_custom_property")
	testing.expect(t, strings.contains(compact, "no_unknown_keyframes"), "compact must include no_unknown_keyframes")
	testing.expect(t, strings.contains(compact, "no_duplicate_selectors"), "compact must include no_duplicate_selectors")
	testing.expect(t, strings.contains(compact, "no_descending_specificity"), "compact must include no_descending_specificity")
	testing.expect(t, strings.contains(jsonl, `"t":"no_unknown_keyframes"`), "jsonl must serialize CSS lint tags")
}

@(test)
test_css_linter_clean_stylesheet_zero_diagnostics :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	css_src := `@property --radius {
	syntax: "<length>";
	inherits: false;
	initial-value: 4px;
}
@keyframes pulse {
	0% { opacity: 0.5; }
	100% { opacity: 1; }
}
a {
	border-radius: var(--radius);
	animation: pulse 1s infinite;
}
.nav a {
	color: var(--brand-link);
}
`
	sf, _ := source.from_string(sp.SOURCE_ID_FIRST, "clean.css", css_src, source.Source_Descriptor{})
	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&a)), runtime.Allocator_Error.None)

	synthetic := [?]css_semantic.Synthetic_Custom_Property{
		{name = "--brand-link", is_global = true},
	}

	res: Css_Lint_Result
	{
		prev := context.allocator
		context.allocator = runtime.panic_allocator()
		defer context.allocator = prev

		res = lint_css_source(&a, &sf, &bag, Css_Lint_Options{synthetic_custom_properties = synthetic[:]})
	}

	testing.expect_value(t, res.parse.has_errors, false)
	testing.expect_value(t, res.stats.total_hits, 0)
	testing.expect_value(t, len(bag.items), 0)
}

// =============================================================================
// 6. CSS Minifier Tests (calc() Folding, #aabbcc Shortening, Modern At-Rules)
// =============================================================================

@(test)
test_css_minifier_calc_folding_hex_shortening_and_roundtrip :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	css_src := `/* File header comment */
@layer reset, components;

@property --accent {
	syntax: "<color>";
	inherits: true;
	initial-value: #aabbcc;
}

@keyframes slide {
	from { opacity: 0; }
	50% { opacity: 0.5; }
	100% { opacity: 1; }
}

@layer components {
	.card {
		/* Constant-foldable calc & hex shortening */
		width: calc(40px + 60px);
		z-index: calc(100px / 10px);
		gap: min(12px, 24px);
		height: calc(100% - 16px);
		color: #AABBCC;
		background: #FF00AAFF;
		border: 1px solid #123456;
		outline-color: #11223344;

		& > .title {
			color: #ffffff;
			font-weight: 700 !important;
		}
		padding: 8px 16px;
	}
}

@media screen and (min-width: 768px) {
	.card {
		max-width: calc(20rem * 2);
	}
}

@container sidebar (inline-size >= 300px) and style(--compact: true) {
	.card {
		display: grid;
	}
}

@scope (.card) to (.footer) {
	p {
		margin: 0;
	}
}

@starting-style {
	.card {
		opacity: 0;
	}
}

@supports (display: grid) and selector(:has(> .title)) {
	.card {
		display: grid;
	}
}
`
	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "modern.css", css_src, source.Source_Descriptor{})
	testing.expect(t, sf_err == nil, "from_string should succeed")

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&a)), runtime.Allocator_Error.None)

	minified: string
	ok: bool
	stats: Css_Minify_Stats
	{
		prev := context.allocator
		context.allocator = runtime.panic_allocator()
		defer context.allocator = prev

		minified, ok = minify_css_source(&a, &sf, &bag, {}, &stats)
	}

	testing.expect(t, ok, "minify_css_source must succeed")
	testing.expect_value(t, len(bag.items), 0)
	testing.expect(t, len(minified) < len(css_src), "minified CSS must be strictly smaller")

	// Comments stripped.
	testing.expect(t, !strings.contains(minified, "/*"), "comments must be stripped")
	testing.expect(t, !strings.contains(minified, "\n"), "newlines must be stripped")

	// Constant-folded `calc(...)` and `min(...)` values via `css_values.parse_math_expr` + `simplify_math_expr`.
	testing.expect(t, strings.contains(minified, "width:100px;"), "calc(40px + 60px) must fold to 100px")
	testing.expect(t, strings.contains(minified, "z-index:10;"), "calc(100px / 10px) must fold to 10")
	testing.expect(t, strings.contains(minified, "gap:12px;"), "min(12px, 24px) must fold to 12px")
	testing.expect(t, strings.contains(minified, "max-width:40rem"), "calc(20rem * 2) must fold to 40rem")
	testing.expect(t, strings.contains(minified, "height:calc(100% - 16px);"), "non-constant calc must preserve operator whitespace")
	testing.expect_value(t, stats.calc_folded, 4)

	// Shortened hex colors via `css_values.parse_color`.
	testing.expect(t, strings.contains(minified, "initial-value:#abc}"), "#aabbcc in @property must shorten to #abc")
	testing.expect(t, strings.contains(minified, "color:#abc;"), "#AABBCC must shorten to #abc")
	testing.expect(t, strings.contains(minified, "background:#f0a;"), "#FF00AAFF must shorten to #f0a")
	testing.expect(t, strings.contains(minified, "border:1px solid #123456;"), "non-shortenable #123456 must stay intact")
	testing.expect(t, strings.contains(minified, "outline-color:#1234;"), "#11223344 must shorten to #1234")
	testing.expect(t, strings.contains(minified, "color:#fff;"), "#ffffff must shorten to #fff")
	testing.expect_value(t, stats.hex_shortened, 5)

	// Preserved CSS Nesting & all modern at-rules.
	testing.expect(t, strings.contains(minified, "@layer reset,components;"), "@layer statement preserved")
	testing.expect(t, strings.contains(minified, "@property --accent{"), "@property preserved")
	testing.expect(t, strings.contains(minified, "@keyframes slide{0%{opacity:0}50%{opacity:0.5}to{opacity:1}}"), "@keyframes preserved")
	testing.expect(t, strings.contains(minified, "&>.title{color:#fff;font-weight:700!important}padding:8px 16px}"), "CSS Nesting & trailing decl preserved")
	testing.expect(t, strings.contains(minified, "@media screen and (min-width:768px){"), "@media preserved")
	testing.expect(t, strings.contains(minified, "@container sidebar (inline-size >= 300px) and style(--compact:true){"), "@container preserved")
	testing.expect(t, strings.contains(minified, "@scope(.card) to (.footer){"), "@scope preserved")
	testing.expect(t, strings.contains(minified, "@starting-style{.card{opacity:0}}"), "@starting-style preserved")
	testing.expect(t, strings.contains(minified, "@supports(display:grid) and selector(:has(>.title)){"), "@supports preserved")

	// Round-trip re-parse minified CSS in a second arena: 0 parse errors!
	a2: arena.Arena
	testing.expect_value(t, arena.init(&a2), runtime.Allocator_Error.None)
	defer arena.destroy(&a2)

	sf2, sf2_err := source.from_string(sp.SOURCE_ID_FIRST, "modern.min.css", minified, source.Source_Descriptor{})
	testing.expect(t, sf2_err == nil, "from_string(minified) ok")

	bag2: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag2, {}, arena.allocator(&a2)), runtime.Allocator_Error.None)

	reparse: css_parser.Parse_Result
	{
		prev := context.allocator
		context.allocator = runtime.panic_allocator()
		defer context.allocator = prev

		reparse = css_parser.parse(&a2, &sf2, &bag2)
	}
	testing.expectf(
		t,
		!reparse.has_errors && !reparse.has_fatal_error && len(bag2.items) == 0,
		"minified CSS failed to re-parse (diags=%d):\n%s",
		len(bag2.items),
		minified,
	)
	testing.expect_value(t, len(reparse.sheet.items), 9)
}

// =============================================================================
// 7. Full-Stack Svelte 5 Adapter Tests (<script> + <style> + Inline style="")
// =============================================================================

@(test)
test_svelte_adapter_full_stack_script_style_and_inline_styles :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	svelte_src := `<script lang="ts">
  let count = $state(0);
  const doubled = $derived(count * 2);
</script>

<button style="color: #aabbcc; font-family: &quot;Inter&quot;, sans-serif">
  {doubled + 1}
</button>
<span style='padding: 4px 8px'>ok</span>

<style>
  :global(:root) {
    --btn-bg: #112233;
  }
  @keyframes pop {
    from { opacity: 0; }
    to { opacity: 1; }
  }
  button {
    background: var(--btn-bg);
    animation: pop 150ms ease;
    &:hover {
      opacity: 0.9;
    }
  }
</style>
`
	host_desc, desc_ok := source.descriptor_from_path("Card.svelte")
	testing.expect(t, desc_ok && host_desc.host == .Svelte, "Card.svelte descriptor ok")

	host_sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "Card.svelte", svelte_src, host_desc)
	testing.expect(t, sf_err == nil, "from_string ok")

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&a)), runtime.Allocator_Error.None)

	res: Svelte_Analysis
	{
		prev := context.allocator
		context.allocator = runtime.panic_allocator()
		defer context.allocator = prev

		res = analyze_svelte_component(&a, &host_sf, &bag, Svelte_Analyze_Options{
			css_semantic_opts = {check_diagnostics = true},
		})
	}

	testing.expect_value(t, res.has_errors, false)
	testing.expect_value(t, len(bag.items), 0)

	// 1. JS/TS <script> + template {expr} resolution still intact and anchored in host_sf.
	testing.expect_value(t, len(res.template_exprs), 1)
	tpl_slice, tpl_ok := source.slice(&host_sf, ast.expr_span(res.template_exprs[0]))
	testing.expect(t, tpl_ok && tpl_slice == "doubled + 1", "template expr anchored in host_sf")
	testing.expect_value(t, len(res.sem.semantic.scoping.root_unresolved_refs), 0)

	// 2. <style> block parsed with .Embedded_Style + .Svelte_Compat + CSS semantic analysis.
	testing.expect_value(t, len(res.style_blocks), 1)
	if len(res.style_blocks) == 1 {
		sb := res.style_blocks[0]
		testing.expect_value(t, sb.parse.has_errors, false)
		testing.expect_value(t, sb.parse.sheet.embedding, css_syntax.Css_Embedding_Kind.Embedded_Style)
		testing.expect(t, sb.sem.sem != nil, "CSS semantic model must be built")

		// Verify AST spans inside <style> map directly into host_sf!
		style_text, style_ok := source.slice(&host_sf, sb.parse.sheet.span)
		testing.expect(t, style_ok && strings.contains(style_text, ":global(:root)"), "<style> sheet span must slice host_sf")

		// Verify semantic custom prop, var ref, and keyframes resolution inside <style>!
		testing.expect_value(t, css_semantic.var_ref_count(sb.sem.sem), u32(1))
		testing.expect_value(t, sb.sem.sem.var_refs.is_resolved[0], true)
		var_slice, var_ok := source.slice(&host_sf, css_semantic.var_ref_span(sb.sem.sem, css_syntax.Var_Ref_Id(0)))
		testing.expect(t, var_ok && var_slice == "--btn-bg", "CSS var() ref span must slice host_sf directly")

		_, kf_found := css_semantic.lookup_keyframes(sb.sem.sem, "pop")
		testing.expect(t, kf_found, "@keyframes pop must be registered in <style> semantic model")
	}

	// 3. Inline style="..." attributes parsed with .Inline_Declarations + .Html_Quote_Entities.
	testing.expect_value(t, len(res.inline_styles), 2)
	if len(res.inline_styles) == 2 {
		s0 := res.inline_styles[0]
		testing.expect_value(t, s0.parse.has_errors, false)
		testing.expect_value(t, s0.parse.sheet.embedding, css_syntax.Css_Embedding_Kind.Inline_Declarations)
		testing.expect_value(t, len(s0.parse.sheet.items), 2)
		if len(s0.parse.sheet.items) == 2 {
			d0, ok0 := s0.parse.sheet.items[0].(^css_ast.Declaration)
			d1, ok1 := s0.parse.sheet.items[1].(^css_ast.Declaration)
			testing.expect(t, ok0 && ok1, "inline style items must be Declarations")
			if ok0 && ok1 {
				testing.expect_value(t, d0.name, "color")
				testing.expect_value(t, d1.name, "font-family")
				d0_raw, d0_ok := source.slice(&host_sf, d0.span)
				d1_raw, d1_ok := source.slice(&host_sf, d1.name_span)
				testing.expect(t, d0_ok && strings.has_prefix(d0_raw, "color: #aabbcc"), "inline decl 0 span must slice host_sf")
				testing.expect(t, d1_ok && d1_raw == "font-family", "inline decl 1 name_span must slice host_sf")
			}
		}

		s1 := res.inline_styles[1]
		testing.expect_value(t, s1.parse.has_errors, false)
		testing.expect_value(t, len(s1.parse.sheet.items), 1)
		s1_raw, s1_ok := source.slice(&host_sf, s1.range)
		testing.expect(t, s1_ok && s1_raw == "padding: 4px 8px", "single-quoted inline style span must slice host_sf")
	}
}

@(test)
test_svelte_adapter_host_file_diagnostics_across_script_inline_and_style :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	// Line 1: <script lang="ts">
	// Line 2:   const broken = ;
	// Line 3: </script>
	// Line 4: <div style="color: ; :bad">ok</div>
	// Line 5: <style>
	// Line 6:   .box {
	// Line 7:     color: var(--undefined-color);
	// Line 8:   }
	// Line 9: </style>
	svelte_src := `<script lang="ts">
  const broken = ;
</script>
<div style="color: ; :bad">ok</div>
<style>
  .box {
    color: var(--undefined-color);
  }
</style>
`
	host_desc, _ := source.descriptor_from_path("Broken.svelte")
	host_sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "Broken.svelte", svelte_src, host_desc)
	testing.expect(t, sf_err == nil, "from_string ok")

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&a)), runtime.Allocator_Error.None)

	res: Svelte_Analysis
	rendered: string
	fmt_err: io.Error
	{
		prev := context.allocator
		context.allocator = runtime.panic_allocator()
		defer context.allocator = prev

		res = analyze_svelte_component(&a, &host_sf, &bag, Svelte_Analyze_Options{
			css_semantic_opts = {check_diagnostics = true},
		})
		rendered, fmt_err = format_svelte_diagnostics(&a, &bag, &host_sf)
	}

	testing.expect_value(t, res.has_errors, true)
	testing.expect_value(t, fmt_err, io.Error.None)

	// Every diagnostic from <script> (line 2), inline style="" (line 4), and <style> (line 7)
	// must resolve directly to exact Broken.svelte host file coordinates!
	testing.expectf(t, strings.contains(rendered, "Broken.svelte:2:18"), "expected <script> error at line 2:18, got:\n%s", rendered)
	testing.expectf(t, strings.contains(rendered, "Broken.svelte:4:22"), "expected inline style error at line 4:22, got:\n%s", rendered)
	testing.expectf(t, strings.contains(rendered, "Broken.svelte:7:16"), "expected <style> CSS var error at line 7:16, got:\n%s", rendered)
	testing.expectf(t, strings.contains(rendered, "--undefined-color"), "expected --undefined-color in diagnostics, got:\n%s", rendered)
}

@(test)
test_css_linter_edge_cases_cycles_pseudo_elements_and_open_props :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	css_src := `@property --bad-init {
	syntax: "<color>";
	inherits: true;
	initial-value: 12px;
}
.btn::before {
	content: "";
}
.btn {
	--loop: var(--loop);
	color: var(--external-only, #000);
}
a:hover {
	color: red;
}
a {
	color: blue;
}
`
	sf, _ := source.from_string(sp.SOURCE_ID_FIRST, "edges.css", css_src, source.Source_Descriptor{})
	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&a)), runtime.Allocator_Error.None)

	// With `custom_properties_open = true`, external `--external-only` is allowed, while cyclic `--loop` is still flagged!
	res: Css_Lint_Result
	{
		prev := context.allocator
		context.allocator = runtime.panic_allocator()
		defer context.allocator = prev

		res = lint_css_source(&a, &sf, &bag, Css_Lint_Options{custom_properties_open = true})
	}

	testing.expect_value(t, res.parse.has_errors, false)
	testing.expect_value(t, res.stats.invalid_properties, 1)
	testing.expect_value(t, res.stats.undefined_vars, 1) // cyclic `--loop` only
	testing.expect_value(t, res.stats.descending_specs, 1) // `a:hover` -> `a` only (`.btn::before` -> `.btn` ignored!)
	testing.expect_value(t, res.stats.duplicate_selectors, 0)
	testing.expect_value(t, res.stats.unknown_keyframes, 0)

	// Verify `--bad-init` diagnostic points at the invalid `initial-value` (`12px`) and `--loop` is Error.
	saw_bad_init := false
	saw_cycle := false
	for d in bag.items {
		raw, ok := source.slice(&sf, d.span)
		testing.expect(t, ok, "edge-case span must slice cleanly")
		if d.code == CSS_RULE_NO_INVALID_AT_PROPERTY {
			saw_bad_init = true
			testing.expect_value(t, raw, "12px")
		} else if d.code == CSS_RULE_NO_UNDEFINED_CUSTOM_PROP {
			saw_cycle = true
			testing.expect_value(t, raw, "--loop")
			testing.expect_value(t, d.severity, diag.Severity.Error)
		}
	}
	testing.expect(t, saw_bad_init && saw_cycle, "expected invalid initial-value and cyclic custom property findings")
}

@(test)
test_css_minifier_direct_buffer_and_option_toggles :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	css_src := `.box { width: calc(10px + 20px); color: #aabbcc; }`
	sf, _ := source.from_string(sp.SOURCE_ID_FIRST, "opts.css", css_src, source.Source_Descriptor{})
	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&a)), runtime.Allocator_Error.None)

	out_no_opt: string
	ok: bool
	stats: Css_Minify_Stats
	{
		prev := context.allocator
		context.allocator = runtime.panic_allocator()
		defer context.allocator = prev

		out_no_opt, ok = minify_css_source(
			&a,
			&sf,
			&bag,
			Css_Minify_Options{
				disable_calc_folding   = true,
				disable_hex_shortening = true,
			},
			&stats,
		)
	}

	testing.expect(t, ok, "minify with disabled optimizations ok")
	testing.expect_value(t, out_no_opt, ".box{width:calc(10px + 20px);color:#aabbcc}")
	testing.expect_value(t, stats.calc_folded, 0)
	testing.expect_value(t, stats.hex_shortened, 0)
}
