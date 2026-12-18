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
