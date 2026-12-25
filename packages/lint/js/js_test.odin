#+vet explicit-allocators
package lint_js

import "core:testing"
import "mimir:arena"
import "mimir:ast"
import "mimir:diag"
import "mimir:parser"
import "mimir:semantic"
import "mimir:source"
import sp "mimir:span"
import "mimir:syntax"
import lint_core "mimir_lint:core"

// =============================================================================
// Test Helpers
// =============================================================================

@(private = "file")
_run_lint :: proc(
	t: ^testing.T,
	src: string,
	desc: source.Source_Descriptor,
	opts: JS_Lint_Options = {},
	scratch: ^arena.Arena = nil,
	path: string = "test.ts",
) -> diag.Diag_Bag {
	bag: diag.Diag_Bag
	err := diag.bag_init(&bag, {unlimited = true}, context.allocator)
	testing.expect_value(t, err, nil)

	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, path, src, desc)
	testing.expect_value(t, sf_err, nil)

	lint_source(src, desc, &sf, opts, &bag, scratch, context.allocator)
	return bag
}

@(private = "file")
_only_rule_cfg :: proc(id: lint_core.Rule_Id) -> lint_core.Rule_Config {
	cfg: lint_core.Rule_Config
	cfg.severities[id] = lint_core.ALL_RULES[id].default_severity
	return cfg
}

@(private = "file")
_has_code :: proc(bag: ^diag.Diag_Bag, code: diag.Diag_Code) -> bool {
	for &d in bag.items {
		if d.code == code {
			return true
		}
	}
	return false
}

@(private = "file")
_count_code :: proc(bag: ^diag.Diag_Bag, code: diag.Diag_Code) -> int {
	n := 0
	for &d in bag.items {
		if d.code == code {
			n += 1
		}
	}
	return n
}

@(private = "file")
_apply_fixes :: proc(
	t: ^testing.T,
	src: string,
	bag: ^diag.Diag_Bag,
	mode: lint_core.Fix_Mode,
	base_offset: u32 = 0,
) -> string {
	edits := lint_core.collect_applicable_edits(bag.items[:], mode, context.allocator, u32(len(src)), base_offset)
	defer if edits != nil {
		delete(edits, context.allocator)
	}
	out, err := source.apply_edits(src, edits, context.allocator, base_offset)
	testing.expect_value(t, err, nil)
	return out
}

// =============================================================================
// Table Invariants
// =============================================================================

@(test)
test_sorted_tables :: proc(t: ^testing.T) {
	for i in 1 ..< len(BUILTIN_GLOBALS) {
		testing.expectf(
			t,
			BUILTIN_GLOBALS[i - 1] < BUILTIN_GLOBALS[i],
			"BUILTIN_GLOBALS not strictly sorted at %d: %q >= %q",
			i,
			BUILTIN_GLOBALS[i - 1],
			BUILTIN_GLOBALS[i],
		)
	}
	for i in 1 ..< len(SYNC_FS_METHODS) {
		testing.expectf(
			t,
			SYNC_FS_METHODS[i - 1] < SYNC_FS_METHODS[i],
			"SYNC_FS_METHODS not strictly sorted at %d: %q >= %q",
			i,
			SYNC_FS_METHODS[i - 1],
			SYNC_FS_METHODS[i],
		)
	}
	for i in 1 ..< len(NODE_BUILTIN_MODULES) {
		testing.expectf(
			t,
			NODE_BUILTIN_MODULES[i - 1] < NODE_BUILTIN_MODULES[i],
			"NODE_BUILTIN_MODULES not strictly sorted at %d: %q >= %q",
			i,
			NODE_BUILTIN_MODULES[i - 1],
			NODE_BUILTIN_MODULES[i],
		)
	}
	for g in BUILTIN_GLOBALS {
		testing.expectf(t, is_builtin_global(g), "is_builtin_global(%q) returned false (index mismatch)", g)
	}
	testing.expect(t, is_builtin_global("globalThis"))
	testing.expect(t, is_builtin_global("fetch"))
	testing.expect(t, is_builtin_global("$state"))
	testing.expect(t, is_builtin_global("Astro"))
	testing.expect(t, is_builtin_global("AudioContext"))
	testing.expect(t, is_builtin_global("OfflineAudioContext"))
	testing.expect(t, is_builtin_global("WebGL2RenderingContext"))
	testing.expect(t, is_builtin_global("GPUDevice"))
	testing.expect(t, is_builtin_global("SVGSVGElement"))
	testing.expect(t, is_builtin_global("HTMLCanvasElement"))
	testing.expect(t, is_builtin_global("ResizeObserver"))
	testing.expect(t, is_builtin_global("Temporal"))
	testing.expect(t, !is_builtin_global("totallyUnknownIdentifier"))
	testing.expect(t, !is_builtin_global("definitelyNotDeclared"))

	testing.expect(t, is_bare_node_builtin("fs"))
	testing.expect(t, is_bare_node_builtin("fs/promises"))
	testing.expect(t, is_bare_node_builtin("path/posix"))
	testing.expect(t, is_bare_node_builtin("util/types"))
	testing.expect(t, !is_bare_node_builtin("node:fs"))
	testing.expect(t, !is_bare_node_builtin("test"))
	testing.expect(t, !is_bare_node_builtin("sqlite"))
	testing.expect(t, !is_bare_node_builtin("punycode"))
	testing.expect(t, !is_bare_node_builtin("lodash"))

	testing.expect(t, is_builtin_error_ctor("Error"))
	testing.expect(t, is_builtin_error_ctor("AggregateError"))
	testing.expect(t, !is_builtin_error_ctor("AppError"))
}

// =============================================================================
// A. Correctness Rules (1..16, X10001..=X10016)
// =============================================================================

@(test)
test_rule_01_no_undef :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.No_Undef)

	// Positive: undeclared variable read.
	bag := _run_lint(t, "const a = unknownVar + 1;\n", source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_UNDEF), 1)
	testing.expect_value(t, bag.items[0].tag, "no-undef")

	// Negative / FP guards: standard globals, typeof undeclared, TS types, declare global, JSX intrinsic + React, extra_globals.
	clean_ts := `
declare global {
	var MY_INJECTED_GLOBAL: number;
}
interface Foo extends SomeExternalBase {
	x: CustomType;
}
const t = typeof totallyUndeclared;
const u = typeof (anotherUndeclared);
const ok = console.log(globalThis, fetch, Promise, Map, Set, MY_INJECTED_GLOBAL, customExtra, t, u);
export type Alias = Foo;
export { ok };
`
	bag2 := _run_lint(
		t,
		clean_ts,
		source.descriptor_ts(.Module),
		{rules = &cfg, extra_globals = {"customExtra"}},
	)
	defer diag.bag_destroy(&bag2)
	testing.expect_value(t, _count_code(&bag2, lint_core.DIAG_X_LINT_NO_UNDEF), 0)

	// JSX: lowercase intrinsic <div> allowed, React allowed, undeclared <UnknownComp /> flagged.
	jsx_src := `const el = <div><span>hi</span><UnknownComp /></div>; console.log(React, el);`
	bag3 := _run_lint(t, jsx_src, source.descriptor_jsx(), {rules = &cfg, is_jsx = true})
	defer diag.bag_destroy(&bag3)
	testing.expect_value(t, _count_code(&bag3, lint_core.DIAG_X_LINT_NO_UNDEF), 1)
	testing.expect_value(t, bag3.items[0].found, "UnknownComp")
}

@(test)
test_rule_02_no_unreachable :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.No_Unreachable)

	// Positive: statement after return.
	bag := _run_lint(t, "function f() { return 1; const x = 2; return x; }\n", source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_UNREACHABLE), 1)

	// Negative / FP guards: hoisted function, uninitialized var, TS type & interface after return.
	clean := `
function f(): number {
	return helper();
	function helper() { return 42; }
	var hoisted;
	type Local = string;
	interface Shape { a: number }
}
`
	bag2 := _run_lint(t, clean, source.descriptor_ts(), {rules = &cfg})
	defer diag.bag_destroy(&bag2)
	testing.expect_value(t, _count_code(&bag2, lint_core.DIAG_X_LINT_NO_UNREACHABLE), 0)
}

@(test)
test_rule_03_no_constant_condition :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.No_Constant_Condition)

	// Positive: constant if, constant falsy while, constant infinite while without exit, constant ternary.
	bad := `
if (true) { console.log(1); }
while (false) { console.log(2); }
while (true) { console.log(3); }
const x = 1 ? "a" : "b";
`
	bag := _run_lint(t, bad, source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_CONSTANT_CONDITION), 4)

	// Negative / FP guards: while (true) with break/return/throw/yield, for (;;), dynamic if.
	clean := `
function* gen(cond: boolean) {
	if (cond) { return 1; }
	while (true) { if (cond) break; }
	for (; true; ) { return 2; }
	for (;;) { throw new Error("x"); }
	while (true) { yield 1; }
}
`
	bag2 := _run_lint(t, clean, source.descriptor_ts(), {rules = &cfg})
	defer diag.bag_destroy(&bag2)
	testing.expect_value(t, _count_code(&bag2, lint_core.DIAG_X_LINT_NO_CONSTANT_CONDITION), 0)
}

@(test)
test_rule_04_no_compare_neg_zero :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.No_Compare_Neg_Zero)

	src := "const r = x === -0;\n"
	bag := _run_lint(t, src, source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_COMPARE_NEG_ZERO), 1)

	// Suggestion autofix -> Object.is(x, -0).
	fixed := _apply_fixes(t, src, &bag, .Include_Suggestions)
	defer delete(fixed, context.allocator)
	testing.expect_value(t, fixed, "const r = Object.is(x, -0);\n")

	// Safe-only mode must NOT apply Suggestion fix.
	safe_out := _apply_fixes(t, src, &bag, .Safe_Only)
	defer delete(safe_out, context.allocator)
	testing.expect_value(t, safe_out, src)

	// Negative: Object.is(x, -0) and x === 0.
	bag2 := _run_lint(t, "const a = Object.is(x, -0); const b = x === 0;\n", source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag2)
	testing.expect_value(t, _count_code(&bag2, lint_core.DIAG_X_LINT_NO_COMPARE_NEG_ZERO), 0)
}

@(test)
test_rule_05_use_isnan :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.Use_Isnan)

	src := "if (x === NaN || y !== NaN) {}\nswitch (NaN) { case NaN: break; }\n"
	bag := _run_lint(t, src, source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_USE_ISNAN), 4)

	// Suggestion autofix (NOT .Safe!) for === NaN and !== NaN.
	fix_src := "const a = x === NaN;\nconst b = y !== NaN;\n"
	bag_fix := _run_lint(t, fix_src, source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag_fix)
	safe_only := _apply_fixes(t, fix_src, &bag_fix, .Safe_Only)
	defer delete(safe_only, context.allocator)
	testing.expect_value(t, safe_only, fix_src)
	fixed := _apply_fixes(t, fix_src, &bag_fix, .Include_Suggestions)
	defer delete(fixed, context.allocator)
	testing.expect_value(t, fixed, "const a = Number.isNaN(x);\nconst b = !Number.isNaN(y);\n")

	// Negative: Number.isNaN(x).
	bag2 := _run_lint(t, "const ok = Number.isNaN(x);\n", source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag2)
	testing.expect_value(t, _count_code(&bag2, lint_core.DIAG_X_LINT_USE_ISNAN), 0)
}

@(test)
test_rule_06_valid_typeof :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.Valid_Typeof)

	bag := _run_lint(t, `const bad = typeof x === "strnig";`, source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_VALID_TYPEOF), 1)

	clean := `
const a = typeof x === "undefined";
const b = typeof x === "object";
const c = typeof x === "boolean";
const d = typeof x === "number";
const e = typeof x === "string";
const f = typeof x === "function";
const g = typeof x === "symbol";
const h = typeof x === "bigint";
`
	bag2 := _run_lint(t, clean, source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag2)
	testing.expect_value(t, _count_code(&bag2, lint_core.DIAG_X_LINT_VALID_TYPEOF), 0)
}

@(test)
test_rule_07_no_self_assign :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.No_Self_Assign)

	bad := "a = a; obj.x = obj.x; [p, q] = [p, q];\n"
	bag := _run_lint(t, bad, source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_SELF_ASSIGN), 4)

	// Negative: distinct assignment, swap, computed side-effect index.
	clean := "a = b; [a, b] = [b, a]; arr[i++] = arr[i++]; a += a;\n"
	bag2 := _run_lint(t, clean, source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag2)
	testing.expect_value(t, _count_code(&bag2, lint_core.DIAG_X_LINT_NO_SELF_ASSIGN), 0)
}

@(test)
test_rule_08_no_self_compare :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.No_Self_Compare)

	bag := _run_lint(t, "const a = x === x; const b = x !== x; const c = obj.v < obj.v;\n", source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_SELF_COMPARE), 3)

	// Negative: distinct operands and impure function calls.
	bag2 := _run_lint(t, "const a = x === y; const b = next() === next();\n", source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag2)
	testing.expect_value(t, _count_code(&bag2, lint_core.DIAG_X_LINT_NO_SELF_COMPARE), 0)
}

@(test)
test_rule_09_no_dupe_keys :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.No_Dupe_Keys)

	bag := _run_lint(t, "const o = { a: 1, b: 2, a: 3 };\n", source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_DUPE_KEYS), 1)

	// Negative / FP guard: matching getter + setter pair is valid.
	bag2 := _run_lint(t, "const o = { get x() { return 1; }, set x(v) { console.log(v); }, y: 2 };\n", source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag2)
	testing.expect_value(t, _count_code(&bag2, lint_core.DIAG_X_LINT_NO_DUPE_KEYS), 0)
}

@(test)
test_rule_10_no_dupe_case :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.No_Dupe_Case)

	bag := _run_lint(t, "switch (x) { case 1: break; case 2: break; case 1: break; }\n", source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_DUPE_CASE), 1)

	bag2 := _run_lint(t, "switch (x) { case 1: break; case 2: break; default: break; }\n", source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag2)
	testing.expect_value(t, _count_code(&bag2, lint_core.DIAG_X_LINT_NO_DUPE_CASE), 0)
}

@(test)
test_rule_11_no_fallthrough :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.No_Fallthrough)

	bag := _run_lint(t, "switch (x) { case 1: foo(); case 2: bar(); break; }\n", source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_FALLTHROUGH), 1)

	// Negative / FP guards: empty stacked cases + explicit `// falls through` / `/* fallthrough */`.
	clean := `
switch (x) {
	case 1:
	case 2:
		foo();
		// falls through
	case 3:
		bar();
		/* fallthrough */
	default:
		baz();
}
`
	bag2 := _run_lint(t, clean, source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag2)
	testing.expect_value(t, _count_code(&bag2, lint_core.DIAG_X_LINT_NO_FALLTHROUGH), 0)
}

@(test)
test_rule_12_no_unsafe_finally :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.No_Unsafe_Finally)

	bad := `
function f() {
	try { return 1; } finally { return 2; }
}
function g() {
	try { foo(); } finally { throw new Error("boom"); }
}
`
	bag := _run_lint(t, bad, source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_UNSAFE_FINALLY), 2)

	// Negative / FP guards: break inside loop inside finally, return inside nested arrow inside finally.
	clean := `
function f(items) {
	try {
		return 1;
	} finally {
		for (const x of items) {
			if (x) break;
		}
		const helper = () => { return 42; };
		helper();
	}
}
`
	bag2 := _run_lint(t, clean, source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag2)
	testing.expect_value(t, _count_code(&bag2, lint_core.DIAG_X_LINT_NO_UNSAFE_FINALLY), 0)
}

@(test)
test_rule_13_no_unsafe_negation :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.No_Unsafe_Negation)

	src := "const r = !a in obj;\n"
	bag := _run_lint(t, src, source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_UNSAFE_NEGATION), 1)

	fixed := _apply_fixes(t, src, &bag, .Include_Suggestions)
	defer delete(fixed, context.allocator)
	testing.expect_value(t, fixed, "const r = !(a in obj);\n")

	// Negative / FP guard: explicitly parenthesized `(!a) in obj` and `!(a in obj)`.
	bag2 := _run_lint(t, "const x = (!a) in obj; const y = !(a instanceof Date);\n", source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag2)
	testing.expect_value(t, _count_code(&bag2, lint_core.DIAG_X_LINT_NO_UNSAFE_NEGATION), 0)
}

@(test)
test_rule_14_no_async_promise_executor :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.No_Async_Promise_Executor)

	bag := _run_lint(t, "const p = new Promise(async (resolve) => { resolve(1); });\n", source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_ASYNC_PROMISE_EXECUTOR), 1)

	bag2 := _run_lint(t, "const p = new Promise((resolve) => { resolve(1); });\n", source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag2)
	testing.expect_value(t, _count_code(&bag2, lint_core.DIAG_X_LINT_NO_ASYNC_PROMISE_EXECUTOR), 0)
}

@(test)
test_rule_15_no_cond_assign :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.No_Cond_Assign)

	bad := "if (a = b) {} while (a = b) {} for (; a = b; ) {} const t = (a = b) ? 1 : 2;\n"
	bag := _run_lint(t, bad, source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_COND_ASSIGN), 4)

	// Negative / FP guard: double-parenthesized `while ((m = re.exec(s)))` and `if ((x = next()))`.
	clean := "let m; while ((m = re.exec(s))) { console.log(m); } if ((a = b)) {} const t = ((a = b)) ? 1 : 2;\n"
	bag2 := _run_lint(t, clean, source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag2)
	testing.expect_value(t, _count_code(&bag2, lint_core.DIAG_X_LINT_NO_COND_ASSIGN), 0)
}

@(test)
test_rule_16_no_empty_character_class :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.No_Empty_Character_Class)

	bag := _run_lint(t, "const re = /^abc[]/;\n", source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_EMPTY_CHARACTER_CLASS), 1)

	// Negative / FP guards: escaped `\[`, negated `[^]`, non-empty `[a-z]`.
	bag2 := _run_lint(t, `const a = /\[\]/; const b = /[^]/; const c = /[a-z]/;`, source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag2)
	testing.expect_value(t, _count_code(&bag2, lint_core.DIAG_X_LINT_NO_EMPTY_CHARACTER_CLASS), 0)
}

// =============================================================================
// B. Security Rules (17..24, X11001..=X11008)
// =============================================================================

@(test)
test_rule_17_security_no_eval :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.Security_No_Eval)

	bad := `
eval("1 + 1");
(0, eval)("2 + 2");
new Function("a", "return a");
Function("return 1")();
setTimeout("alert(1)", 100);
setInterval("tick()", 100);
execScript("x");
`
	bag := _run_lint(t, bad, source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SECURITY_NO_EVAL), 7)

	// Negative: function callback to setTimeout/setInterval.
	clean := "setTimeout(() => console.log(1), 100); setInterval(tick, 100);\n"
	bag2 := _run_lint(t, clean, source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag2)
	testing.expect_value(t, _count_code(&bag2, lint_core.DIAG_X_LINT_SECURITY_NO_EVAL), 0)
}

@(test)
test_rule_18_security_no_redos :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.Security_No_Redos)

	bad := `
const r1 = /(a+)+$/;
const r2 = /(a*)*/;
const r3 = /(\w+\s?)+/;
const r4 = /(a|a)+/;
const r5 = /(\w|\d)+/;
const r6 = /(.*|a)+/;
const r7 = new RegExp("(a{1,})+");
`
	bag := _run_lint(t, bad, source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SECURITY_NO_REDOS), 7)

	// Negative / FP guards: disjoint separator `([a-z]+\.)+`, disjoint alternation `(a|b)+`, linear regex.
	clean := `
const ok1 = /^([a-z0-9]+\.)+[a-z]{2,}$/;
const ok2 = /^(foo|bar)+$/;
const ok3 = /^\d{4}-\d{2}-\d{2}$/;
`
	bag2 := _run_lint(t, clean, source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag2)
	testing.expect_value(t, _count_code(&bag2, lint_core.DIAG_X_LINT_SECURITY_NO_REDOS), 0)
}

@(test)
test_rule_19_security_no_hardcoded_secret :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.Security_No_Hardcoded_Secret)

	// Construct test tokens via split strings in Odin so this test file never holds a real secret.
	js_bad :=
		"const s1 = \"sk_" + "live_9a8b7c6d5e4f3a2b1c0d\";\n" +
		"const s2 = \"gh" + "p_1234567890abcdefghij1234567890abcdef\";\n" +
		"const s3 = \"AK" + "IAIOSFODNN7EXAMPLE\";\n" +
		"const s4 = \"-----BEGIN RSA " + "PRIVATE KEY-----\";\n" +
		"const apiKey = \"q9X7mK2pL8vR4wN6bT3yJ5cH1zF0dG\";\n"
	bag := _run_lint(t, js_bad, source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SECURITY_NO_HARDCODED_SECRET), 5)

	// Negative / FP guards: sk_test_, placeholders, short strings, env vars.
	js_clean :=
		"const s1 = \"sk_" + "test_9a8b7c6d5e4f3a2b1c0d\";\n" +
		"const apiKey = \"your_example_api_key_placeholder\";\n" +
		"const secret = \"test-dummy-secret-value-1234\";\n" +
		"const password = \"short\";\n" +
		"const token = process.env.API_TOKEN;\n"
	bag2 := _run_lint(t, js_clean, source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag2)
	testing.expect_value(t, _count_code(&bag2, lint_core.DIAG_X_LINT_SECURITY_NO_HARDCODED_SECRET), 0)
}

@(test)
test_standalone_lint_hardcoded_secrets :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.Security_No_Hardcoded_Secret)

	// JSON, TOML, YAML snippets with real-looking secrets + base_offset shifting.
	json_src := "{\"api_key\": \"q9X7mK2pL8vR4wN6bT3yJ5cH1zF0dG\", \"safe\": \"example_placeholder_value_999\"}\n"
	bag_json: diag.Diag_Bag
	_ = diag.bag_init(&bag_json, {unlimited = true}, context.allocator)
	defer diag.bag_destroy(&bag_json)
	lint_hardcoded_secrets(json_src, nil, &cfg, &bag_json, base_offset = 100, alloc = context.allocator)
	testing.expect_value(t, _count_code(&bag_json, lint_core.DIAG_X_LINT_SECURITY_NO_HARDCODED_SECRET), 1)
	testing.expect(t, bag_json.items[0].span.start >= 100)

	toml_src := "client_secret = \"xox" + "b-123456789012-abcdefghij\"\ndummy_password = \"changeme_test_password_1234\"\n"
	bag_toml: diag.Diag_Bag
	_ = diag.bag_init(&bag_toml, {unlimited = true}, context.allocator)
	defer diag.bag_destroy(&bag_toml)
	lint_hardcoded_secrets(toml_src, nil, &cfg, &bag_toml, 0, context.allocator)
	testing.expect_value(t, _count_code(&bag_toml, lint_core.DIAG_X_LINT_SECURITY_NO_HARDCODED_SECRET), 1)

	yaml_src := "auth_token: q9X7mK2pL8vR4wN6bT3yJ5cH1zF0dG\nexample_key: test_placeholder_secret_value\n"
	bag_yaml: diag.Diag_Bag
	_ = diag.bag_init(&bag_yaml, {unlimited = true}, context.allocator)
	defer diag.bag_destroy(&bag_yaml)
	lint_hardcoded_secrets(yaml_src, nil, &cfg, &bag_yaml, 0, context.allocator)
	testing.expect_value(t, _count_code(&bag_yaml, lint_core.DIAG_X_LINT_SECURITY_NO_HARDCODED_SECRET), 1)
}

@(test)
test_rule_20_security_no_inner_html :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.Security_No_Inner_Html)

	bad := `
el.innerHTML = userHtml;
el.outerHTML = "<div>x</div>";
document.write(data);
document.writeln(data);
el.insertAdjacentHTML("beforeend", html);
const view = <div dangerouslySetInnerHTML={{ __html: html }} />;
`
	bag := _run_lint(t, bad, source.descriptor_jsx(), {rules = &cfg, is_jsx = true})
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SECURITY_NO_INNER_HTML), 6)

	// Negative / FP guard: clearing with empty string `el.innerHTML = ""` and `textContent`.
	clean := `el.innerHTML = ""; el.textContent = userInput;`
	bag2 := _run_lint(t, clean, source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag2)
	testing.expect_value(t, _count_code(&bag2, lint_core.DIAG_X_LINT_SECURITY_NO_INNER_HTML), 0)
}

@(test)
test_rule_21_security_no_unsafe_href :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.Security_No_Unsafe_Href)

	bad := `
const a = <a href="javascript:alert(1)">click</a>;
const b = <a href="  JAVASCRIPT:void(0)">click</a>;
const c = <a href="vbscript:msgbox(1)">click</a>;
const d = <a href="data:text/html,<script>alert(1)</script>">click</a>;
location.href = "javascript:evil()";
`
	bag := _run_lint(t, bad, source.descriptor_jsx(), {rules = &cfg, is_jsx = true})
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SECURITY_NO_UNSAFE_HREF), 5)

	clean := `const ok = <a href="https://example.com">safe</a>; location.href = "/home";`
	bag2 := _run_lint(t, clean, source.descriptor_jsx(), {rules = &cfg, is_jsx = true})
	defer diag.bag_destroy(&bag2)
	testing.expect_value(t, _count_code(&bag2, lint_core.DIAG_X_LINT_SECURITY_NO_UNSAFE_HREF), 0)
}

@(test)
test_rule_22_security_no_proto_pollution :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.Security_No_Proto_Pollution)

	bad := `
obj.__proto__ = evil;
obj["__proto__"] = evil;
obj.constructor.prototype.polluted = true;
Object.prototype[dynamicKey] = 1;
`
	bag := _run_lint(t, bad, source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SECURITY_NO_PROTO_POLLUTION), 4)

	// Negative / FP guard: normal class/function prototype and regular property assignment.
	clean := "function Foo() {} Foo.prototype.bar = 1; obj[key] = val;\n"
	bag2 := _run_lint(t, clean, source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag2)
	testing.expect_value(t, _count_code(&bag2, lint_core.DIAG_X_LINT_SECURITY_NO_PROTO_POLLUTION), 0)
}

@(test)
test_rule_23_security_no_shell_injection :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.Security_No_Shell_Injection)

	bad := "import { exec, execSync, spawn } from \"node:child_process\";\n" +
		"exec(`ls ${userDir}`);\n" +
		"execSync(\"git log \" + branch);\n" +
		"child_process.exec(cmd);\n" +
		"spawn(cmd, [arg], { shell: true });\n"
	bag := _run_lint(t, bad, source.descriptor_js(.Module), {rules = &cfg})
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SECURITY_NO_SHELL_INJECTION), 4)

	// Negative / FP guards: static literal command, RegExp.prototype.exec, spawn without shell: true.
	clean := `
execSync("git status");
const m = re.exec(userInput);
const m2 = /foo/.exec(userInput);
spawn(cmd, [arg], { shell: false });
spawn(cmd, [arg]);
`
	bag2 := _run_lint(t, clean, source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag2)
	testing.expect_value(t, _count_code(&bag2, lint_core.DIAG_X_LINT_SECURITY_NO_SHELL_INJECTION), 0)
}

@(test)
test_rule_24_security_no_target_blank :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.Security_No_Target_Blank)

	src := `const link = <a href="https://example.com" target="_blank">go</a>;`
	bag := _run_lint(t, src, source.descriptor_jsx(), {rules = &cfg, is_jsx = true})
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SECURITY_NO_TARGET_BLANK), 1)

	// Safe autofix adds ` rel="noopener noreferrer"`.
	fixed := _apply_fixes(t, src, &bag, .Safe_Only)
	defer delete(fixed, context.allocator)
	testing.expect_value(t, fixed, `const link = <a href="https://example.com" target="_blank" rel="noopener noreferrer">go</a>;`)

	// Negative / FP guards: has rel="noopener", has rel="noreferrer", or no href.
	clean := `
const a = <a href="https://example.com" target="_blank" rel="noopener">ok</a>;
const b = <a href="https://example.com" target="_blank" rel="noreferrer">ok</a>;
const c = <a target="_blank">no href</a>;
`
	bag2 := _run_lint(t, clean, source.descriptor_jsx(), {rules = &cfg, is_jsx = true})
	defer diag.bag_destroy(&bag2)
	testing.expect_value(t, _count_code(&bag2, lint_core.DIAG_X_LINT_SECURITY_NO_TARGET_BLANK), 0)
}

// =============================================================================
// C. Suspicious Rules (25..33, X12001..=X12009)
// =============================================================================

@(test)
test_rule_25_no_unused_vars :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.No_Unused_Vars)

	bag := _run_lint(t, "const unused = 1; const used = 2; console.log(used);\n", source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_UNUSED_VARS), 1)
	testing.expect_value(t, bag.items[0].found, "unused")

	// Negative / FP guards: _-prefixed, exported, declare, rest siblings, interface/overload params, type refs.
	clean := `
const _ignored = 1;
export const exportedVal = 2;
export function exportedFn(_param: number) { return 3; }
declare const ambientVar: string;
interface Service {
	run(input: string): void;
}
function overload(a: string): void;
function overload(a: string): void {
	console.log(a);
}
type LocalType = { id: number };
const obj: LocalType = { id: 1 };
const user = { password: "x", name: "alice" };
const { password, ...safeUser } = user;
console.log(obj, safeUser, overload);
export type { Service };
`
	bag2 := _run_lint(t, clean, source.descriptor_ts(.Module), {rules = &cfg})
	defer diag.bag_destroy(&bag2)
	testing.expect_value(t, _count_code(&bag2, lint_core.DIAG_X_LINT_NO_UNUSED_VARS), 0)
}

@(test)
test_rule_26_no_debugger :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.No_Debugger)

	src := "function f() { debugger; return 1; }\n"
	bag := _run_lint(t, src, source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_DEBUGGER), 1)

	fixed := _apply_fixes(t, src, &bag, .Safe_Only)
	defer delete(fixed, context.allocator)
	testing.expect_value(t, fixed, "function f() {  return 1; }\n")

	bag2 := _run_lint(t, "function f() { return 1; }\n", source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag2)
	testing.expect_value(t, _count_code(&bag2, lint_core.DIAG_X_LINT_NO_DEBUGGER), 0)
}

@(test)
test_rule_27_eqeqeq :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.Eqeqeq)

	// Suggestion fix on general `a == b`.
	src := "const r = a == b;\n"
	bag := _run_lint(t, src, source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_EQEQEQ), 1)
	fixed := _apply_fixes(t, src, &bag, .Include_Suggestions)
	defer delete(fixed, context.allocator)
	testing.expect_value(t, fixed, "const r = a === b;\n")

	// Safe fix on `typeof x == "string"`.
	src_safe := `const r = typeof x == "string";`
	bag_safe := _run_lint(t, src_safe, source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag_safe)
	fixed_safe := _apply_fixes(t, src_safe, &bag_safe, .Safe_Only)
	defer delete(fixed_safe, context.allocator)
	testing.expect_value(t, fixed_safe, `const r = typeof x === "string";`)

	// Negative / FP guard: `x == null`, `x != null`, `null == x`, `===`, `!==`.
	clean := "const a = x == null; const b = x != null; const c = null == x; const d = x === y;\n"
	bag2 := _run_lint(t, clean, source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag2)
	testing.expect_value(t, _count_code(&bag2, lint_core.DIAG_X_LINT_EQEQEQ), 0)
}

@(test)
test_rule_28_no_var :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.No_Var)

	src := "var x = 1;\n"
	bag := _run_lint(t, src, source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_VAR), 1)

	fixed := _apply_fixes(t, src, &bag, .Include_Suggestions)
	defer delete(fixed, context.allocator)
	testing.expect_value(t, fixed, "let x = 1;\n")

	// Negative / FP guard: `let`, `const`, and ambient `declare var`.
	bag2 := _run_lint(t, "let a = 1; const b = 2; declare var g: number;\n", source.descriptor_ts(), {rules = &cfg})
	defer diag.bag_destroy(&bag2)
	testing.expect_value(t, _count_code(&bag2, lint_core.DIAG_X_LINT_NO_VAR), 0)
}

@(test)
test_rule_29_no_empty :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.No_Empty)

	bag := _run_lint(t, "if (a) {} try { f(); } catch (e) {} switch (x) {}\n", source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_EMPTY), 3)

	// Negative / FP guards: empty block with comment, empty function/arrow/class/interface bodies.
	clean := `
try { f(); } catch (e) { /* ignore */ }
if (a) { // intentionally empty
}
const noop = () => {};
function emptyFn() {}
class EmptyClass {}
interface EmptyInterface {}
`
	bag2 := _run_lint(t, clean, source.descriptor_ts(), {rules = &cfg})
	defer diag.bag_destroy(&bag2)
	testing.expect_value(t, _count_code(&bag2, lint_core.DIAG_X_LINT_NO_EMPTY), 0)
}

@(test)
test_rule_30_no_explicit_any :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.No_Explicit_Any)

	src := "const x: any = 1;\n"
	bag := _run_lint(t, src, source.descriptor_ts(), {rules = &cfg})
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_EXPLICIT_ANY), 1)

	fixed := _apply_fixes(t, src, &bag, .Include_Suggestions)
	defer delete(fixed, context.allocator)
	testing.expect_value(t, fixed, "const x: unknown = 1;\n")

	bag2 := _run_lint(t, "const x: unknown = 1;\n", source.descriptor_ts(), {rules = &cfg})
	defer diag.bag_destroy(&bag2)
	testing.expect_value(t, _count_code(&bag2, lint_core.DIAG_X_LINT_NO_EXPLICIT_ANY), 0)
}

@(test)
test_rule_31_no_unused_labels :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.No_Unused_Labels)

	bag := _run_lint(t, "unusedLabel: for (let i = 0; i < 3; i++) { console.log(i); }\n", source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_UNUSED_LABELS), 1)

	// Negative: label referenced by break, and Svelte `$:` label in embedded script.
	bag2 := _run_lint(t, "outer: for (let i = 0; i < 3; i++) { break outer; }\n", source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag2)
	testing.expect_value(t, _count_code(&bag2, lint_core.DIAG_X_LINT_NO_UNUSED_LABELS), 0)

	bag3 := _run_lint(t, "$: doubled = count * 2;\n", source.descriptor_js(), {rules = &cfg, is_embedded = true})
	defer diag.bag_destroy(&bag3)
	testing.expect_value(t, _count_code(&bag3, lint_core.DIAG_X_LINT_NO_UNUSED_LABELS), 0)
}

@(test)
test_rule_32_no_shadow_restricted_names :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.No_Shadow_Restricted_Names)

	bad := "const undefined = 1; function eval() {} try {} catch (NaN) {}\n"
	bag := _run_lint(t, bad, source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_SHADOW_RESTRICTED_NAMES), 3)

	bag2 := _run_lint(t, "const value = undefined; declare var Infinity: number;\n", source.descriptor_ts(), {rules = &cfg})
	defer diag.bag_destroy(&bag2)
	testing.expect_value(t, _count_code(&bag2, lint_core.DIAG_X_LINT_NO_SHADOW_RESTRICTED_NAMES), 0)
}

@(test)
test_rule_33_no_duplicate_imports :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.No_Duplicate_Imports)

	bad := `
import { a } from "pkg";
import { b } from "pkg";
`
	bag := _run_lint(t, bad, source.descriptor_ts(.Module), {rules = &cfg})
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_DUPLICATE_IMPORTS), 1)

	// Negative / FP guard: one `import type` + one value `import` from same module.
	clean := `
import type { Foo } from "pkg";
import { bar } from "pkg";
`
	bag2 := _run_lint(t, clean, source.descriptor_ts(.Module), {rules = &cfg})
	defer diag.bag_destroy(&bag2)
	testing.expect_value(t, _count_code(&bag2, lint_core.DIAG_X_LINT_NO_DUPLICATE_IMPORTS), 0)
}

// =============================================================================
// D. Performance Rules (34..38, X13001..=X13005)
// =============================================================================

@(test)
test_rule_34_perf_no_await_in_loop :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.Perf_No_Await_In_Loop)

	bad := "async function f(items) { for (const x of items) { await fetch(x); } }\n"
	bag := _run_lint(t, bad, source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_PERF_NO_AWAIT_IN_LOOP), 1)

	// Negative / FP guard: await inside nested async function inside loop, or Promise.all outside loop.
	clean := `
async function f(items) {
	const tasks = [];
	for (const x of items) {
		tasks.push(async () => await fetch(x));
	}
	await Promise.all(tasks.map((t) => t()));
}
`
	bag2 := _run_lint(t, clean, source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag2)
	testing.expect_value(t, _count_code(&bag2, lint_core.DIAG_X_LINT_PERF_NO_AWAIT_IN_LOOP), 0)
}

@(test)
test_rule_35_perf_no_accumulating_spread :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.Perf_No_Accumulating_Spread)

	bad := `
const map = items.reduce((acc, item) => ({ ...acc, [item.id]: item }), {});
const list = items.reduce((acc, item) => [...acc, item], []);
let out = [];
for (const x of items) { out = [...out, x]; }
let obj = {};
for (const x of items) { obj = { ...obj, [x.k]: x.v }; }
`
	bag := _run_lint(t, bad, source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_PERF_NO_ACCUMULATING_SPREAD), 4)

	// Negative: in-place mutation in reduce, spread outside loop.
	clean := `
const map = items.reduce((acc, item) => { acc[item.id] = item; return acc; }, {});
const clone = { ...base, extra: 1 };
`
	bag2 := _run_lint(t, clean, source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag2)
	testing.expect_value(t, _count_code(&bag2, lint_core.DIAG_X_LINT_PERF_NO_ACCUMULATING_SPREAD), 0)
}

@(test)
test_rule_36_perf_no_regex_in_loop :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.Perf_No_Regex_In_Loop)

	bad := `for (const s of list) { const r = new RegExp("^foo\\d+$", "i"); r.test(s); }`
	bag := _run_lint(t, bad, source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_PERF_NO_REGEX_IN_LOOP), 1)

	// Negative / FP guard: dynamic pattern inside loop, or static RegExp outside loop.
	clean := `
const r = new RegExp("^foo\\d+$", "i");
for (const item of list) {
	const dyn = new RegExp(item.pattern);
	r.test(item.text);
	dyn.test(item.text);
}
`
	bag2 := _run_lint(t, clean, source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag2)
	testing.expect_value(t, _count_code(&bag2, lint_core.DIAG_X_LINT_PERF_NO_REGEX_IN_LOOP), 0)
}

@(test)
test_rule_37_perf_no_delete :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.Perf_No_Delete)

	src := "delete obj.prop;\n"
	bag := _run_lint(t, src, source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_PERF_NO_DELETE), 1)

	fixed := _apply_fixes(t, src, &bag, .Include_Suggestions)
	defer delete(fixed, context.allocator)
	testing.expect_value(t, fixed, "obj.prop = undefined;\n")

	bag2 := _run_lint(t, "map.delete(key); obj.prop = undefined;\n", source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag2)
	testing.expect_value(t, _count_code(&bag2, lint_core.DIAG_X_LINT_PERF_NO_DELETE), 0)
}

@(test)
test_rule_38_perf_no_sync_fs_in_async :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.Perf_No_Sync_Fs_In_Async)

	bad := `
async function load(p) {
	const data = fs.readFileSync(p, "utf8");
	writeFileSync(p, data);
	crypto.pbkdf2Sync(data, "s", 1000, 32, "sha256");
}
`
	bag := _run_lint(t, bad, source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_PERF_NO_SYNC_FS_IN_ASYNC), 3)

	// Negative / FP guards: sync function, async fs/promises, nested sync function inside async.
	clean := `
function loadSync(p) {
	return fs.readFileSync(p, "utf8");
}
async function loadAsync(p) {
	const helper = () => fs.existsSync(p);
	return await fs.promises.readFile(p, "utf8") + String(helper());
}
`
	bag2 := _run_lint(t, clean, source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag2)
	testing.expect_value(t, _count_code(&bag2, lint_core.DIAG_X_LINT_PERF_NO_SYNC_FS_IN_ASYNC), 0)
}

// =============================================================================
// Embedded Scripts, Rule Config Fast-Skip, and P11 Reusable Scratch Arena
// =============================================================================

@(test)
test_embedded_base_offset_and_globals :: proc(t: ^testing.T) {
	src := "const count = $state(0);\nconst title = defineTitle;\ndebugger;\n"
	base :: u32(42)
	bag := _run_lint(
		t,
		src,
		source.descriptor_ts(.Module),
		{
			base_offset         = base,
			is_embedded         = true,
			extra_globals       = {"defineTitle"},
			template_used_names = {"count", "title"},
		},
	)
	defer diag.bag_destroy(&bag)

	// Top-level `count` and `title` must NOT trigger `no-unused-vars`; `$state` and `defineTitle` must NOT trigger `no-undef`.
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_UNUSED_VARS), 0)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_UNDEF), 0)
	// `debugger;` MUST be caught with span shifted by base_offset = 42.
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_DEBUGGER), 1)
	for &d in bag.items {
		if d.code == lint_core.DIAG_X_LINT_NO_DEBUGGER {
			expected_start := base + u32(len("const count = $state(0);\nconst title = defineTitle;\n"))
			testing.expect_value(t, d.span.start, expected_start)
			edits := diag.diag_fix_edits(&d)
			testing.expect_value(t, len(edits), 1)
			testing.expect_value(t, edits[0].span.start, expected_start)
		}
	}
}

@(test)
test_disabled_rules_fast_skip :: proc(t: ^testing.T) {
	all_off: lint_core.Rule_Config // zero value = all .Off
	bad := "var x = unknownVar; debugger; eval('1'); delete obj.a;\n"
	bag := _run_lint(t, bad, source.descriptor_js(), {rules = &all_off})
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, len(bag.items), 0)
}

@(test)
test_reusable_scratch_arena_multi_file :: proc(t: ^testing.T) {
	scratch: arena.Arena
	init_err := arena.init(&scratch, {mode = .Growing_VM})
	testing.expect_value(t, init_err, nil)
	defer arena.destroy(&scratch)

	files := [?]string{
		"const x = 1; debugger;\n",
		"const a: any = x === NaN;\n",
		"async function f() { for (const i of [1]) { await fetch(i); fs.readFileSync(i); } }\n",
		"const ok = 1; console.log(ok);\n",
	}

	for src, idx in files {
		bag_fresh := _run_lint(t, src, source.descriptor_ts(), {}, nil)
		defer diag.bag_destroy(&bag_fresh)

		bag_reused := _run_lint(t, src, source.descriptor_ts(), {}, &scratch)
		defer diag.bag_destroy(&bag_reused)

		testing.expectf(
			t,
			len(bag_reused.items) == len(bag_fresh.items),
			"file %d diag count mismatch: reused=%d fresh=%d",
			idx,
			len(bag_reused.items),
			len(bag_fresh.items),
		)
		for i in 0 ..< min(len(bag_reused.items), len(bag_fresh.items)) {
			testing.expect_value(t, bag_reused.items[i].code, bag_fresh.items[i].code)
			testing.expect_value(t, bag_reused.items[i].span, bag_fresh.items[i].span)
			testing.expect_value(t, bag_reused.items[i].tag, bag_fresh.items[i].tag)
		}

		// Reset between files just like a multi-file CLI worker.
		arena.reset(&scratch)
	}
}

@(test)
test_scratch_arena_aliasing_guard :: proc(t: ^testing.T) {
	// Pass a bag backed by the SAME arena as scratch_arena: aliasing guard must prevent temp_end
	// from clobbering the bag's diagnostics!
	a: arena.Arena
	init_err := arena.init(&a, {mode = .Growing_VM})
	testing.expect_value(t, init_err, nil)
	defer arena.destroy(&a)

	bag: diag.Diag_Bag
	bag_err := diag.bag_init(&bag, {unlimited = true}, arena.allocator(&a))
	testing.expect_value(t, bag_err, nil)

	src := "const r = x === NaN; debugger;\n"
	sf, _ := source.from_string(sp.SOURCE_ID_FIRST, "alias.js", src, source.descriptor_js())
	lint_source(src, source.descriptor_js(), &sf, {}, &bag, &a, arena.allocator(&a))

	testing.expect(t, _has_code(&bag, lint_core.DIAG_X_LINT_USE_ISNAN))
	testing.expect(t, _has_code(&bag, lint_core.DIAG_X_LINT_NO_DEBUGGER))
	// Verify cloned replacement strings remain valid and readable (ASan would catch UAF/poisoning!).
	for &d in bag.items {
		if d.code == lint_core.DIAG_X_LINT_USE_ISNAN {
			edits := diag.diag_fix_edits(&d)
			testing.expect_value(t, len(edits), 1)
			testing.expect_value(t, edits[0].replacement, "Number.isNaN(x)")
		}
	}
}

@(test)
test_lint_program_with_prebuilt_semantic :: proc(t: ^testing.T) {
	a: arena.Arena
	init_err := arena.init(&a, {mode = .Growing_VM})
	testing.expect_value(t, init_err, nil)
	defer arena.destroy(&a)

	src := "const unused = missingGlobal + 1;\n"
	desc := source.descriptor_ts(.Module)
	sf, _ := source.from_string(sp.SOURCE_ID_FIRST, "prebuilt.ts", src, desc)

	parse_res := parser.parse(&a, &sf, nil, {skip_module_record = true})
	testing.expect(t, parse_res.program != nil)

	sem_res := semantic.analyze(&a, parse_res.program, nil, {skip_syntax_checks = true, skip_class_table = true})

	bag: diag.Diag_Bag
	_ = diag.bag_init(&bag, {unlimited = true}, context.allocator)
	defer diag.bag_destroy(&bag)

	lint_program(parse_res.program, &sem_res.semantic, src, &sf, {}, &bag, &a, context.allocator)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_UNDEF), 1)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_UNUSED_VARS), 1)
}

// =============================================================================
// Red-Team Corpus Regression Tests
// =============================================================================

@(test)
test_redteam_redos_linear_regex_fp_guards :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.Security_No_Redos)

	// Real-world linear-time regexes from TypeScript, Svelte, and Knip that must NOT false-positive:
	// 1. Semver prerelease with mandatory disjoint dot separator `\.` before inner quantified group.
	// 2. Unicode `\p{ID_Continue}` separated by disjoint `\.`.
	// 3. Disjoint multi-character keyword alternation `(?:declare|abstract|async)` inside quantifier.
	// 4. Escaped string literal lexer with mandatory `\\` prefix before different-length alternation.
	clean := `
const semver = /^(?:0|[1-9]\d*|[a-z-][a-z0-9-]*)(?:\.(?:0|[1-9]\d*|[a-z-][a-z0-9-]*))*$/i;
const compName = /^(?:\p{Lu}[$\u200c\u200d\p{ID_Continue}.]*|\p{ID_Start}[$\u200c\u200d\p{ID_Continue}]*(?:\.[$\u200c\u200d\p{ID_Continue}]+)+)$/u;
const modifiers = /^(?:(?:declare|abstract|async)[ \t]+)*function\b/;
const dblQuote = /"(?:\\(?:\r\n|[\s\S]|$)|[^"\\\r\n\f])*(?:"|[\r\n\f]|$)/;
`
	bag := _run_lint(t, clean, source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SECURITY_NO_REDOS), 0)

	// True positives must still fire.
	bad := `
const bad1 = /(a|aa)+/;
const bad2 = /(?:x(a|a))+/;
const bad3 = /(?:a(a|aa))+/;
`
	bag_bad := _run_lint(t, bad, source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag_bad)
	testing.expect_value(t, _count_code(&bag_bad, lint_core.DIAG_X_LINT_SECURITY_NO_REDOS), 3)
}

@(test)
test_redteam_shell_injection_local_and_aliased_spawn :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.Security_No_Shell_Injection)

	// Non-child_process `exec` helper import, local `exec` function, and aliased `spawn` without shell: true.
	clean := `
import { exec } from "../helpers/exec.ts";
import { spawn as runProc } from "node:child_process";
exec(` + "`knip --config ${cfg}`" + `);
exec(["--flag", arg]);
runProc(cmd, [arg]);
`
	bag := _run_lint(t, clean, source.descriptor_ts(.Module), {rules = &cfg})
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SECURITY_NO_SHELL_INJECTION), 0)

	// Aliased `exec` from child_process and aliased `spawn` WITH `{ shell: true }` must still fire.
	bad := `
import { exec as runShell, spawn as runSpawn } from "node:child_process";
runShell(userCmd);
runSpawn(userCmd, [], { shell: true });
`
	bag_bad := _run_lint(t, bad, source.descriptor_ts(.Module), {rules = &cfg})
	defer diag.bag_destroy(&bag_bad)
	testing.expect_value(t, _count_code(&bag_bad, lint_core.DIAG_X_LINT_SECURITY_NO_SHELL_INJECTION), 2)
}

@(test)
test_redteam_duplicate_imports_namespace_and_named :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.No_Duplicate_Imports)

	// `import * as ts` + `import { Foo }` cannot be merged in JS/TS syntax and must NOT be flagged.
	clean := `
import * as ts from "./_namespaces/ts.js";
import { Node, Symbol } from "./_namespaces/ts.js";
export { ts, Node, Symbol };
`
	bag := _run_lint(t, clean, source.descriptor_ts(.Module), {rules = &cfg})
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_DUPLICATE_IMPORTS), 0)

	// Two named imports or two namespace imports from the same module still fire.
	bad := `
import { a } from "./m.js";
import { b } from "./m.js";
import * as n1 from "./n.js";
import * as n2 from "./n.js";
`
	bag_bad := _run_lint(t, bad, source.descriptor_ts(.Module), {rules = &cfg})
	defer diag.bag_destroy(&bag_bad)
	testing.expect_value(t, _count_code(&bag_bad, lint_core.DIAG_X_LINT_NO_DUPLICATE_IMPORTS), 2)
}

@(test)
test_redteam_no_debugger_single_stmt_fix_safety :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.No_Debugger)

	// `if (debug) debugger; run();` MUST report no-debugger, but MUST NOT emit a deletion fix
	// that would silently swallow `run()` into the `if` body or cause `if (debug) else ...` syntax error!
	src := "if (debug) debugger;\nrun();\n"
	bag := _run_lint(t, src, source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_DEBUGGER), 1)
	_, has_fix := diag.diag_fix_safety(&bag.items[0])
	testing.expect(t, !has_fix)

	// Inside a block statement list, deletion fix remains safe.
	blk_src := "if (debug) { debugger; }\nrun();\n"
	bag2 := _run_lint(t, blk_src, source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag2)
	testing.expect_value(t, _count_code(&bag2, lint_core.DIAG_X_LINT_NO_DEBUGGER), 1)
	safety2, has_fix2 := diag.diag_fix_safety(&bag2.items[0])
	testing.expect(t, has_fix2 && safety2 == .Safe)
}

@(test)
test_redteam_fallthrough_block_comment_and_const_binary :: proc(t: ^testing.T) {
	// 1. Fallthrough comment inside block-wrapped switch case must be recognized.
	ft_cfg := _only_rule_cfg(.No_Fallthrough)
	ft_src := `
switch (x) {
	case 1: {
		doA();
		// falls through
	}
	case 2:
		doB();
		break;
}
`
	bag := _run_lint(t, ft_src, source.descriptor_js(), {rules = &ft_cfg})
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_FALLTHROUGH), 0)

	// 2. `while (1 === 0) { break; }` must NOT be treated as `while (true)` and `if (1 === 2)` must be always-falsy.
	cc_cfg := _only_rule_cfg(.No_Constant_Condition)
	cc_src := "if (1 === 2) {}\nwhile (1 === 0) { break; }\n"
	bag2 := _run_lint(t, cc_src, source.descriptor_js(), {rules = &cc_cfg})
	defer diag.bag_destroy(&bag2)
	testing.expect_value(t, _count_code(&bag2, lint_core.DIAG_X_LINT_NO_CONSTANT_CONDITION), 2)
	testing.expect_value(t, bag2.items[0].found, "always-falsy constant")
	testing.expect_value(t, bag2.items[1].found, "always-falsy constant")
}

@(test)
test_redteam_js_registry_fixable_metadata :: proc(t: ^testing.T) {
	testing.expect_value(t, lint_core.ALL_RULES[.Use_Isnan].fixable, lint_core.Fix_Capability.Suggestion)
	testing.expect_value(t, lint_core.ALL_RULES[.No_Self_Assign].fixable, lint_core.Fix_Capability.None)
	testing.expect_value(t, lint_core.ALL_RULES[.No_Invalid_Remove_Event_Listener].fixable, lint_core.Fix_Capability.None)
	testing.expect_value(t, lint_core.ALL_RULES[.Throw_New_Error].fixable, lint_core.Fix_Capability.Safe)
	testing.expect_value(t, lint_core.ALL_RULES[.Eqeqeq].fixable, lint_core.Fix_Capability.Safe)
	testing.expect_value(t, lint_core.ALL_RULES[.No_Explicit_Any].fixable, lint_core.Fix_Capability.Suggestion)
	testing.expect_value(t, lint_core.ALL_RULES[.No_Debugger].fixable, lint_core.Fix_Capability.Safe)
	testing.expect_value(t, lint_core.ALL_RULES[.No_Non_Null_Assertion].fixable, lint_core.Fix_Capability.None)
	testing.expect_value(t, lint_core.ALL_RULES[.Prefer_Const].fixable, lint_core.Fix_Capability.Safe)
	testing.expect_value(t, lint_core.ALL_RULES[.No_Console].fixable, lint_core.Fix_Capability.None)
	testing.expect_value(t, lint_core.ALL_RULES[.Explicit_Function_Return_Type].fixable, lint_core.Fix_Capability.None)
	testing.expect_value(t, lint_core.ALL_RULES[.Prefer_Node_Protocol].fixable, lint_core.Fix_Capability.Safe)
	testing.expect_value(t, lint_core.ALL_RULES[.No_Useless_Promise_Resolve_Reject].fixable, lint_core.Fix_Capability.None)
	testing.expect_value(t, lint_core.ALL_RULES[.Security_No_Target_Blank].fixable, lint_core.Fix_Capability.Safe)
}

// =============================================================================
// E. New Built-In JS/TS Rules (X10017..=X10018, X12010..=X12015)
// =============================================================================

@(test)
test_rule_39_no_invalid_remove_event_listener :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.No_Invalid_Remove_Event_Listener)

	bad := `
el.removeEventListener("click", () => handle());
el.removeEventListener("click", function() { handle(); });
el.removeEventListener("click", onClick.bind(this));
window["removeEventListener"]("resize", () => {});
removeEventListener("scroll", onScroll.bind(null));
`
	bag := _run_lint(t, bad, source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_INVALID_REMOVE_EVENT_LISTENER), 5)

	// Negative / FP guards: stored function reference, addEventListener with inline arrow.
	clean := `
const onClick = () => handle();
el.addEventListener("click", () => handle());
el.removeEventListener("click", onClick);
el.removeEventListener("click", this.onClick);
`
	bag2 := _run_lint(t, clean, source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag2)
	testing.expect_value(t, _count_code(&bag2, lint_core.DIAG_X_LINT_NO_INVALID_REMOVE_EVENT_LISTENER), 0)
}

@(test)
test_rule_40_throw_new_error :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.Throw_New_Error)

	bad := `
function f(k: number) {
	if (k === 0) throw Error("e");
	if (k === 1) throw TypeError("t");
	if (k === 2) throw RangeError("r");
	if (k === 3) throw SyntaxError("s");
	if (k === 4) throw ReferenceError("ref");
	if (k === 5) throw URIError("u");
	if (k === 6) throw EvalError("ev");
	if (k === 7) throw AggregateError([], "a");
	throw globalThis.TypeError("gt");
}
`
	bag := _run_lint(t, bad, source.descriptor_ts(), {rules = &cfg})
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_THROW_NEW_ERROR), 9)

	// Safe autofix inserts "new " before callee span.
	fix_src := "throw Error(\"boom\");\nthrow globalThis.TypeError(\"bad\");\n"
	bag_fix := _run_lint(t, fix_src, source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag_fix)
	fixed := _apply_fixes(t, fix_src, &bag_fix, .Safe_Only)
	defer delete(fixed, context.allocator)
	testing.expect_value(t, fixed, "throw new Error(\"boom\");\nthrow new globalThis.TypeError(\"bad\");\n")

	// Negative / FP guards: already uses `new`, custom error factories, custom classes, locally shadowed Error.
	clean := `
throw new Error("ok");
throw new TypeError("ok");
throw createError("factory");
throw AppError("custom");
throw factory.Error("member");
function localScope() {
	function Error(msg: string) { return { msg }; }
	throw Error("shadowed");
}
`
	bag2 := _run_lint(t, clean, source.descriptor_ts(), {rules = &cfg})
	defer diag.bag_destroy(&bag2)
	testing.expect_value(t, _count_code(&bag2, lint_core.DIAG_X_LINT_THROW_NEW_ERROR), 0)
}

@(test)
test_rule_41_no_non_null_assertion :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.No_Non_Null_Assertion)

	bad := `
const a = value!;
const b = obj.prop!.name;
const c = a?.b!;
arr[0]! = 1;
counter!++;
`
	bag := _run_lint(t, bad, source.descriptor_ts(), {rules = &cfg})
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_NON_NULL_ASSERTION), 5)

	clean := `
const ok = !flag;
const safe = obj?.prop?.name;
if (value != null) { console.warn(value); }
`
	bag2 := _run_lint(t, clean, source.descriptor_ts(), {rules = &cfg})
	defer diag.bag_destroy(&bag2)
	testing.expect_value(t, _count_code(&bag2, lint_core.DIAG_X_LINT_NO_NON_NULL_ASSERTION), 0)
}

@(test)
test_rule_42_prefer_const :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.Prefer_Const)

	// Positive: never-reassigned let, destructuring, object mutation, for-of, for-in, exported TS let.
	bad := `
let x = 1;
let { a, b } = obj;
let mutObj = { k: 1 };
mutObj.k = 2;
for (let item of items) { use(item); }
for (let key in obj) { use(key); }
export let exportedVal = 42;
use(x, a, b, mutObj);
`
	bag := _run_lint(t, bad, source.descriptor_ts(.Module), {rules = &cfg})
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_PREFER_CONST), 6)

	// Safe autofix replaces "let" -> "const".
	fix_src := "let x = 1;\nfor (let item of items) { use(item); }\n"
	bag_fix := _run_lint(t, fix_src, source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag_fix)
	fixed := _apply_fixes(t, fix_src, &bag_fix, .Safe_Only)
	defer delete(fixed, context.allocator)
	testing.expect_value(t, fixed, "const x = 1;\nfor (const item of items) { use(item); }\n")

	// Negative / FP guards: uninitialized let, reassigned, partial destructuring reassignment,
	// Svelte 5 runes ($state, $state.raw, $props, $bindable, $derived, $derived.by),
	// for loop counter, reassigned for-of/for-in, ambient declare let.
	clean := `
let uninit;
uninit = 1;
let uninitSecond = 1, missingInit;
let reassigned = 1;
reassigned = 2;
let { p, q } = obj;
p = 10;
let m = 1, n = 2;
n += 1;
for (let i = 0; i < 10; i++) { use(i); }
for (let item of items) { item = next(item); }
for (let k in obj) { k = String(k); }
declare let ambientVar: number;
let count = $state(0);
let rawList = $state.raw<number[]>([]);
let { title, active = false } = $props();
let boundVal = $bindable("");
let doubled = $derived(count * 2);
let computed = $derived.by(() => count + 1);
use(uninit, uninitSecond, missingInit, reassigned, p, q, m, n, count, rawList, title, active, boundVal, doubled, computed);
`
	bag2 := _run_lint(t, clean, source.descriptor_ts(.Module), {rules = &cfg})
	defer diag.bag_destroy(&bag2)
	testing.expect_value(t, _count_code(&bag2, lint_core.DIAG_X_LINT_PREFER_CONST), 0)

	// Embedded Svelte 4 `export let prop = 1;` must NOT be flagged.
	bag_emb := _run_lint(t, "export let count = 0;\n", source.descriptor_ts(.Module), {rules = &cfg, is_embedded = true})
	defer diag.bag_destroy(&bag_emb)
	testing.expect_value(t, _count_code(&bag_emb, lint_core.DIAG_X_LINT_PREFER_CONST), 0)
}

@(test)
test_rule_43_no_console :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.No_Console)

	bad := `
console.log("a");
console.debug("b");
console.info("c");
console.trace("d");
console.dir(obj);
console.table(rows);
console.time("t");
console.timeEnd("t");
console["log"]("computed");
globalThis.console.log("global");
`
	bag := _run_lint(t, bad, source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_CONSOLE), 10)

	// Negative / FP guards: console.warn and console.error allowed, locally shadowed console allowed.
	clean := `
console.warn("warning is ok");
console.error("error is ok");
function custom() {
	const console = myLogger;
	console.log("shadowed logger is ok");
}
myObj.log("not console");
`
	bag2 := _run_lint(t, clean, source.descriptor_js(), {rules = &cfg})
	defer diag.bag_destroy(&bag2)
	testing.expect_value(t, _count_code(&bag2, lint_core.DIAG_X_LINT_NO_CONSOLE), 0)
}

@(test)
test_rule_44_explicit_function_return_type :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.Explicit_Function_Return_Type)

	// Positive in TypeScript: named Function_Decl, class method/getter, untyped top-level/exported arrow & function expr.
	bad_ts := `
function add(a: number, b: number) { return a + b; }
export function greet(name: string) { return "hi " + name; }
class Calc {
	double(x: number) { return x * 2; }
	get version() { return 1; }
}
const sub = (a: number, b: number) => a - b;
export const mul = function(a: number, b: number) { return a * b; };
`
	bag := _run_lint(t, bad_ts, source.descriptor_ts(.Module), {rules = &cfg, is_ts = true})
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_EXPLICIT_FUNCTION_RETURN_TYPE), 6)

	// Negative / FP guard 1: completely inactive in JS/JSX (`is_ts == false`).
	bag_js := _run_lint(t, "function add(a, b) { return a + b; }\nconst f = (x) => x + 1;\n", source.descriptor_js(.Module), {rules = &cfg})
	defer diag.bag_destroy(&bag_js)
	testing.expect_value(t, _count_code(&bag_js, lint_core.DIAG_X_LINT_EXPLICIT_FUNCTION_RETURN_TYPE), 0)

	// Negative / FP guard 2: all pragmatic typescript-eslint exemptions in TSX.
	clean_tsx := `
type MyFn = (x: number) => number;
function explicit(x: number): number {
	const localHelper = (y: number) => y + 1;
	return localHelper(x);
}
class Service {
	constructor(private readonly id: string) {}
	set label(v: string) { this.id = v; }
	get label(): string { return this.id; }
	run(): void {}
	abstract execute(): void;
}
declare function ambientFn(x: number): void;
const typedVar: MyFn = (x) => x + 1;
const hof = (x: number) => (y: number): number => x + y;
function hofDecl(x: number) {
	return (y: number): number => x + y;
}
const asConstArrow = () => ({ a: 1, b: 2 } as const);
function asConstDecl() {
	return [1, 2] as const;
}
const satisfiedFn = ((x: number) => x + 1) satisfies MyFn;
const mapped = [1, 2, 3].map((x) => x * 2);
addEventListener("click", () => {});
const objCallbacks = { onClick: () => {}, handle() { return 1; } };
const iifeVal = (() => { return 42; })();
const btn = <button onClick={() => console.warn("clicked")}>Go</button>;
`
	bag_clean := _run_lint(t, clean_tsx, source.descriptor_tsx(.Module), {rules = &cfg, is_ts = true, is_jsx = true})
	defer diag.bag_destroy(&bag_clean)
	testing.expect_value(t, _count_code(&bag_clean, lint_core.DIAG_X_LINT_EXPLICIT_FUNCTION_RETURN_TYPE), 0)
}

@(test)
test_rule_45_prefer_node_protocol :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.Prefer_Node_Protocol)

	bad := `
import fs from "fs";
import { readFile } from 'fs/promises';
export { join } from "path";
export * from "crypto";
const osMod = await import("os");
const types = require("util/types");
import cp = require("child_process");
`
	bag := _run_lint(t, bad, source.descriptor_ts(.Module), {rules = &cfg})
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_PREFER_NODE_PROTOCOL), 7)

	// Safe autofix inserts "node:" right after opening quote.
	fix_src := "import fs from \"fs\";\nimport { join } from 'path/posix';\nconst u = require(\"url\");\nexport * from \"zlib\";\n"
	bag_fix := _run_lint(t, fix_src, source.descriptor_ts(.Module), {rules = &cfg})
	defer diag.bag_destroy(&bag_fix)
	fixed := _apply_fixes(t, fix_src, &bag_fix, .Safe_Only)
	defer delete(fixed, context.allocator)
	testing.expect_value(
		t,
		fixed,
		"import fs from \"node:fs\";\nimport { join } from 'node:path/posix';\nconst u = require(\"node:url\");\nexport * from \"node:zlib\";\n",
	)

	// Negative / FP guards: already prefixed node:*, excluded bare "test"/"sqlite"/"punycode", npm & relative paths.
	clean := `
import fs from "node:fs";
import { readFile } from "node:fs/promises";
import test from "test";
import sqlite from "sqlite";
import punycode from "punycode";
import lodash from "lodash";
import localFs from "./fs";
`
	bag2 := _run_lint(t, clean, source.descriptor_ts(.Module), {rules = &cfg})
	defer diag.bag_destroy(&bag2)
	testing.expect_value(t, _count_code(&bag2, lint_core.DIAG_X_LINT_PREFER_NODE_PROTOCOL), 0)
}

@(test)
test_rule_46_no_useless_promise_resolve_reject :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.No_Useless_Promise_Resolve_Reject)

	bad := `
async function f() { return Promise.resolve(1); }
async function g() { return Promise.reject(new Error("fail")); }
const a = async () => Promise.resolve(42);
const b = async () => Promise.reject(err);
class Repo {
	async load() { return Promise.resolve("ok"); }
}
`
	bag := _run_lint(t, bad, source.descriptor_ts(), {rules = &cfg})
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_USELESS_PROMISE_RESOLVE_REJECT), 5)

	// Negative / FP guards: non-async functions MUST be allowed; nested non-async function inside async MUST be allowed!
	clean := `
function syncResolve() { return Promise.resolve(1); }
function syncReject() { return Promise.reject(new Error("fail")); }
const syncArrow = () => Promise.resolve(42);
async function nestedSync() {
	const helper = () => Promise.resolve(1);
	function inner() { return Promise.reject(new Error("x")); }
	return await helper();
}
async function normalAsync() {
	return 1;
}
`
	bag2 := _run_lint(t, clean, source.descriptor_ts(), {rules = &cfg})
	defer diag.bag_destroy(&bag2)
	testing.expect_value(t, _count_code(&bag2, lint_core.DIAG_X_LINT_NO_USELESS_PROMISE_RESOLVE_REJECT), 0)
}

@(test)
test_svelte_legacy_context_document_query_and_slots :: proc(t: ^testing.T) {
	// 1. svelte/no-legacy-context (X14406): active in standalone TS/JS AND Svelte scripts.
	{
		cfg := _only_rule_cfg(.Svelte_No_Legacy_Context)
		bad := `
import { getContext, setContext, hasContext, untrack } from "svelte";
import { getContext as getCtx } from "svelte";
`
		bag := _run_lint(t, bad, source.descriptor_ts(.Module), {rules = &cfg})
		defer diag.bag_destroy(&bag)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SVELTE_NO_LEGACY_CONTEXT), 4)

		clean := `
import { createContext, untrack, tick } from "svelte";
import { getContext, setContext, hasContext } from "./local-context";
import { getContext as gc } from "svelte/internal";
`
		bag_ok := _run_lint(t, clean, source.descriptor_ts(.Module), {rules = &cfg})
		defer diag.bag_destroy(&bag_ok)
		testing.expect_value(t, _count_code(&bag_ok, lint_core.DIAG_X_LINT_SVELTE_NO_LEGACY_CONTEXT), 0)
	}

	// 2. svelte/no-document-query (X14407): ONLY active when is_svelte_component == true!
	{
		cfg := _only_rule_cfg(.Svelte_No_Document_Query)
		main_ts := `
import { mount } from "svelte";
mount(App, { target: document.getElementById("app")! });
document.querySelector(".root");
`
		// FP GUARD: standalone src/main.ts (is_svelte_component = false) MUST produce 0 diagnostics!
		bag_ts := _run_lint(t, main_ts, source.descriptor_ts(.Module), {rules = &cfg, is_svelte_component = false})
		defer diag.bag_destroy(&bag_ts)
		testing.expect_value(t, _count_code(&bag_ts, lint_core.DIAG_X_LINT_SVELTE_NO_DOCUMENT_QUERY), 0)

		// Inside a .svelte component script (is_svelte_component = true): all 5 DOM query methods flagged!
		svelte_script := `
document.querySelector(".a");
document.querySelectorAll(".b");
document.getElementById("c");
document.getElementsByClassName("d");
document.getElementsByTagName("div");
window.document.querySelector(".w");
globalThis.document.getElementById("g");
document["querySelector"](".comp");
// Allowed: element-scoped query + locally shadowed document.
el.querySelector(".ok");
function f(document: Document) {
	return document.getElementById("shadowed");
}
`
		bag_sv := _run_lint(t, svelte_script, source.descriptor_ts(.Module), {rules = &cfg, is_svelte_component = true})
		defer diag.bag_destroy(&bag_sv)
		testing.expect_value(t, _count_code(&bag_sv, lint_core.DIAG_X_LINT_SVELTE_NO_DOCUMENT_QUERY), 8)
	}

	// 3. svelte/no-legacy-slots (X14414) $$slots in <script>: ONLY active when is_svelte_component == true!
	{
		cfg := _only_rule_cfg(.Svelte_No_Legacy_Slots)
		src := `
const hasHeader = Boolean($$slots.header);
const okProp = obj.$$slots;
function inner() {
	const $$slots = { header: true };
	return $$slots.header;
}
`
		bag_ts := _run_lint(t, src, source.descriptor_ts(.Module), {rules = &cfg, is_svelte_component = false})
		defer diag.bag_destroy(&bag_ts)
		testing.expect_value(t, _count_code(&bag_ts, lint_core.DIAG_X_LINT_SVELTE_NO_LEGACY_SLOTS), 0)

		bag_sv := _run_lint(t, src, source.descriptor_ts(.Module), {rules = &cfg, is_svelte_component = true})
		defer diag.bag_destroy(&bag_sv)
		testing.expect_value(t, _count_code(&bag_sv, lint_core.DIAG_X_LINT_SVELTE_NO_LEGACY_SLOTS), 1)
	}
}

@(test)
test_needs_semantic_and_host_global_guard :: proc(t: ^testing.T) {
	// 1. needs_semantic() returns false when only non-semantic rules are active,
	//    and true for semantic-dependent JS or Svelte-component rules.
	{
		empty_cfg: lint_core.Rule_Config
		testing.expect_value(t, needs_semantic(&empty_cfg, false), false)
		testing.expect_value(t, needs_semantic(&empty_cfg, true), false)

		dbg_cfg := _only_rule_cfg(.No_Debugger)
		testing.expect_value(t, needs_semantic(&dbg_cfg, false), false)
		testing.expect_value(t, needs_semantic(&dbg_cfg, true), false)

		undef_cfg := _only_rule_cfg(.No_Undef)
		testing.expect_value(t, needs_semantic(&undef_cfg, false), true)

		slots_cfg := _only_rule_cfg(.Svelte_No_Legacy_Slots)
		testing.expect_value(t, needs_semantic(&slots_cfg, false), false)
		testing.expect_value(t, needs_semantic(&slots_cfg, true), true)

		doc_cfg := _only_rule_cfg(.Svelte_No_Document_Query)
		testing.expect_value(t, needs_semantic(&doc_cfg, false), false)
		testing.expect_value(t, needs_semantic(&doc_cfg, true), true)
	}

	// 2. Defensive `.Host_Global` guard: synthetic host-global symbols MUST NOT suppress
	//    `no-console`, `throw-new-error`, `svelte/no-document-query`, or `svelte/no-legacy-slots`.
	{
		a: arena.Arena
		testing.expect_value(t, arena.init(&a, {mode = .Growing_VM}), nil)
		defer arena.destroy(&a)

		src := `
console.log("hi");
document.querySelector(".x");
const s = Boolean($$slots.default);
void s;
export function boom(): never {
	throw Error("bad");
}
`
		desc := source.descriptor_ts(.Module)
		sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "Comp.svelte", src, desc)
		testing.expect_value(t, sf_err, nil)

		pr := parser.parse(&a, &sf, nil, {skip_module_record = true})
		testing.expect(t, pr.program != nil)

		inject_host_globals :: proc(ctx: ^semantic.Dialect_Ctx, prog: ^ast.Program) {
			span := sp.empty_at(prog.span.start)
			for name in ([4]string{"console", "document", "Error", "$$slots"}) {
				_ = semantic.dialect_declare_synthetic_symbol(ctx, name, span, {.Const_Variable, .Host_Global})
			}
		}
		hooks := semantic.Dialect_Hooks{
			on_enter_root = inject_host_globals,
		}
		sem_res := semantic.analyze(&a, pr.program, nil, {
			skip_syntax_checks = true,
			skip_class_table   = true,
			dialect_hooks      = &hooks,
		})

		cfg := lint_core.default_rule_config()
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, context.allocator), .None)
		defer diag.bag_destroy(&bag)

		lint_program(
			pr.program,
			&sem_res.semantic,
			src,
			&sf,
			JS_Lint_Options{
				rules               = &cfg,
				is_embedded         = true,
				is_svelte_component = true,
				is_ts               = true,
			},
			&bag,
			&a,
			context.allocator,
		)

		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_CONSOLE), 1)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_THROW_NEW_ERROR), 1)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SVELTE_NO_DOCUMENT_QUERY), 1)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_SVELTE_NO_LEGACY_SLOTS), 1)
	}
}

@(test)
test_unused_vars_scope_range_and_normalization :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a, {mode = .Growing_VM}), nil)
	defer arena.destroy(&a)

	src := `
const unusedRoot = 0;
export function fnOne(): void {
	const unusedInOne = 1;
}
export function fnTwo(): void {
	const unusedInTwo = 2;
}
`
	desc := source.descriptor_ts(.Module)
	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "scopes.ts", src, desc)
	testing.expect_value(t, sf_err, nil)

	pr := parser.parse(&a, &sf, nil, {skip_module_record = true})
	testing.expect(t, pr.program != nil)

	sem_res := semantic.analyze(&a, pr.program, nil, {
		skip_syntax_checks = true,
		skip_class_table   = true,
	})
	sc := &sem_res.semantic.scoping
	total_scopes := syntax.Scope_Id(semantic.scoping_scope_count(sc))
	testing.expect(t, total_scopes >= syntax.Scope_Id(3))

	// Find exact Scope_Id for `unusedInOne` and `unusedInTwo`.
	scope_one := syntax.SCOPE_ID_NONE
	scope_two := syntax.SCOPE_ID_NONE
	for i in 0 ..< int(semantic.scoping_symbol_count(sc)) {
		sid := syntax.Symbol_Id(i)
		name := semantic.scoping_symbol_name(sc, sid)
		if name == "unusedInOne" {
			scope_one = semantic.scoping_symbol_scope(sc, sid)
		} else if name == "unusedInTwo" {
			scope_two = semantic.scoping_symbol_scope(sc, sid)
		}
	}
	testing.expect(t, !syntax.scope_id_is_none(scope_one) && scope_one > syntax.SCOPE_ID_ROOT)
	testing.expect(t, !syntax.scope_id_is_none(scope_two) && scope_two > scope_one)

	cfg := _only_rule_cfg(.No_Unused_Vars)

	// 1. Default (0, 0) -> checks all scopes (3 unused vars: unusedRoot, unusedInOne, unusedInTwo).
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, context.allocator), .None)
		defer diag.bag_destroy(&bag)
		lint_program(pr.program, &sem_res.semantic, src, &sf, {rules = &cfg}, &bag, &a, context.allocator)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_UNUSED_VARS), 3)
	}

	// 2. Symmetric SCOPE_ID_NONE normalization -> behaves identically to (0, 0).
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, context.allocator), .None)
		defer diag.bag_destroy(&bag)
		lint_program(
			pr.program,
			&sem_res.semantic,
			src,
			&sf,
			{rules = &cfg, scope_start = syntax.SCOPE_ID_NONE, scope_end = syntax.SCOPE_ID_NONE},
			&bag,
			&a,
			context.allocator,
		)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_UNUSED_VARS), 3)
	}

	// 3. Sub-range [scope_one, scope_two) -> flags ONLY `unusedInOne`.
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, context.allocator), .None)
		defer diag.bag_destroy(&bag)
		lint_program(
			pr.program,
			&sem_res.semantic,
			src,
			&sf,
			{rules = &cfg, scope_start = scope_one, scope_end = scope_two},
			&bag,
			&a,
			context.allocator,
		)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_UNUSED_VARS), 1)
		testing.expect_value(t, bag.items[0].found, "unusedInOne")
	}

	// 4. Sub-range [scope_two, total_scopes) -> flags ONLY `unusedInTwo`, and with is_embedded=true skips it as top_scope.
	{
		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, context.allocator), .None)
		defer diag.bag_destroy(&bag)
		lint_program(
			pr.program,
			&sem_res.semantic,
			src,
			&sf,
			{rules = &cfg, scope_start = scope_two, scope_end = total_scopes},
			&bag,
			&a,
			context.allocator,
		)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_UNUSED_VARS), 1)
		testing.expect_value(t, bag.items[0].found, "unusedInTwo")

		bag_emb: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag_emb, {unlimited = true}, context.allocator), .None)
		defer diag.bag_destroy(&bag_emb)
		lint_program(
			pr.program,
			&sem_res.semantic,
			src,
			&sf,
			{rules = &cfg, scope_start = scope_two, scope_end = total_scopes, is_embedded = true},
			&bag_emb,
			&a,
			context.allocator,
		)
		testing.expect_value(t, _count_code(&bag_emb, lint_core.DIAG_X_LINT_NO_UNUSED_VARS), 0)
	}
}

@(test)
test_astro_js_rules_glob_zod_view_transitions_and_entry_render :: proc(t: ^testing.T) {
	alloc := context.allocator

	// 1. astro/no-deprecated-astro-glob (X14603): dot, optional chain, computed, shadowed guard, Host_Global.
	{
		cfg := _only_rule_cfg(.Astro_No_Deprecated_Astro_Glob)
		bad := `
const a = await Astro.glob("./posts/*.md");
const b = await Astro?.glob("./docs/*.mdx");
const c = await Astro["glob"]("./pages/*.astro");
const d = await Astro?.["glob"]("./notes/*.md");
// Shadowed Astro in local scope -> MUST NOT flag.
function custom(Astro: { glob: (p: string) => unknown[] }) {
	return Astro.glob("./ok/*.md");
}
{
	const Astro = { glob: (p: string) => [p] };
	Astro.glob("./local/*.md");
}
`
		bag := _run_lint(t, bad, source.descriptor_ts(.Module), {rules = &cfg})
		defer diag.bag_destroy(&bag)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_ASTRO_NO_DEPRECATED_ASTRO_GLOB), 4)

		// Verify Host_Global Astro symbol is NOT treated as local shadowing.
		src_hg := "const posts = await Astro.glob('./posts/*.md');\n"
		a: arena.Arena
		testing.expect_value(t, arena.init(&a, {mode = .Growing_VM}), nil)
		defer arena.destroy(&a)
		sf, sf_err := source.from_string(sp.Source_Id(1), "page.ts", src_hg, source.descriptor_ts(.Module))
		testing.expect_value(t, sf_err, nil)
		pres := parser.parse(&a, &sf, nil, {skip_module_record = true})
		testing.expect(t, pres.program != nil)
		hooks := semantic.Dialect_Hooks{
			on_enter_root = proc(ctx: ^semantic.Dialect_Ctx, _: ^ast.Program) {
				_ = semantic.dialect_declare_synthetic_symbol(
					ctx,
					"Astro",
					sp.SPAN_EMPTY,
					{.Block_Scoped_Variable, .Host_Global},
				)
			},
		}
		sres := semantic.analyze(&a, pres.program, nil, {
			skip_syntax_checks = true,
			skip_class_table   = true,
			dialect_hooks      = &hooks,
		})
		hg_bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&hg_bag, {}, alloc), nil)
		defer diag.bag_destroy(&hg_bag)
		lint_program(pres.program, &sres.semantic, src_hg, &sf, {rules = &cfg}, &hg_bag, &a, alloc)
		testing.expect_value(t, _count_code(&hg_bag, lint_core.DIAG_X_LINT_ASTRO_NO_DEPRECATED_ASTRO_GLOB), 1)
	}

	// 2. astro/no-deprecated-view-transitions (X14604) in standalone JS/TS vs is_astro_frontmatter.
	{
		cfg := _only_rule_cfg(.Astro_No_Deprecated_View_Transitions)

		// Aliased import -> .Safe inline fix replacing imported identifier only.
		aliased := "import { ViewTransitions as VT } from \"astro:transitions\";\n"
		bag_a := _run_lint(t, aliased, source.descriptor_ts(.Module), {rules = &cfg})
		defer diag.bag_destroy(&bag_a)
		testing.expect_value(t, _count_code(&bag_a, lint_core.DIAG_X_LINT_ASTRO_NO_DEPRECATED_VIEW_TRANSITIONS), 1)
		safety, has_fix := diag.diag_fix_safety(&bag_a.items[0])
		testing.expect(t, has_fix && safety == .Safe)
		edits_a := lint_core.collect_applicable_edits(bag_a.items[:], .Safe_Only, alloc, u32(len(aliased)))
		defer if edits_a != nil { delete(edits_a, alloc) }
		fixed_a, err_a := source.apply_edits(aliased, edits_a, alloc)
		testing.expect_value(t, err_a, nil)
		defer delete(fixed_a, alloc)
		testing.expect_value(t, fixed_a, "import { ClientRouter as VT } from \"astro:transitions\";\n")

		// Unaliased import in standalone .ts -> diagnostic WITHOUT breaking fix.
		unaliased := "import { ViewTransitions } from \"astro:transitions\";\nexport const X = ViewTransitions;\n"
		bag_u := _run_lint(t, unaliased, source.descriptor_ts(.Module), {rules = &cfg})
		defer diag.bag_destroy(&bag_u)
		testing.expect_value(t, _count_code(&bag_u, lint_core.DIAG_X_LINT_ASTRO_NO_DEPRECATED_VIEW_TRANSITIONS), 1)
		testing.expect_value(t, diag.diag_fix_count(&bag_u.items[0]), 0)

		// Delegated to lint_web when is_astro_frontmatter == true -> 0 diagnostics from lint_js.
		bag_fm := _run_lint(t, unaliased, source.descriptor_ts(.Module), {rules = &cfg, is_astro_frontmatter = true})
		defer diag.bag_destroy(&bag_fm)
		testing.expect_value(t, _count_code(&bag_fm, lint_core.DIAG_X_LINT_ASTRO_NO_DEPRECATED_VIEW_TRANSITIONS), 0)
	}

	// 3. astro/no-deprecated-zod-import (X14605): solo + mixed imports, quote preservation, type-only,
	//    re-parse verification, and duplicate-import guard.
	{
		cfg := _only_rule_cfg(.Astro_No_Deprecated_Zod_Import)

		Case :: struct {
			input:    string,
			expected: string,
		}
		cases := [?]Case{
			{
				`import { z } from "astro:content";` + "\n",
				`import { z } from "astro/zod";` + "\n",
			},
			{
				`import { z as zod } from 'astro:schema';` + "\n",
				`import { z as zod } from 'astro/zod';` + "\n",
			},
			{
				`import type { z } from "astro:content";` + "\n",
				`import type { z } from "astro/zod";` + "\n",
			},
			{
				`import { defineCollection, z } from "astro:content";` + "\n",
				`import { defineCollection } from "astro:content";` + "\n" + `import { z } from "astro/zod";` + "\n",
			},
			{
				`import { z, defineCollection } from 'astro:content';` + "\n",
				`import { defineCollection } from 'astro:content';` + "\n" + `import { z } from 'astro/zod';` + "\n",
			},
			{
				`import { a, z as zod, b } from "astro:schema";` + "\n",
				`import { a, b } from "astro:schema";` + "\n" + `import { z as zod } from "astro/zod";` + "\n",
			},
			{
				`import { defineCollection, type z } from "astro:content";` + "\n",
				`import { defineCollection } from "astro:content";` + "\n" + `import type { z } from "astro/zod";` + "\n",
			},
			{
				"import {\n  defineCollection,\n  z,\n} from \"astro:content\";\n",
				"import {\n  defineCollection,\n} from \"astro:content\";\nimport { z } from \"astro/zod\";\n",
			},
		}

		for tc in cases {
			bag := _run_lint(t, tc.input, source.descriptor_ts(.Module), {rules = &cfg})
			defer diag.bag_destroy(&bag)
			testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_ASTRO_NO_DEPRECATED_ZOD_IMPORT), 1)
			safety, has_fix := diag.diag_fix_safety(&bag.items[0])
			testing.expect(t, has_fix && safety == .Safe)

			edits := lint_core.collect_applicable_edits(bag.items[:], .Safe_Only, alloc, u32(len(tc.input)))
			defer if edits != nil { delete(edits, alloc) }
			testing.expect(t, len(edits) >= 1)
			fixed, ferr := source.apply_edits(tc.input, edits, alloc)
			testing.expect_value(t, ferr, nil)
			defer delete(fixed, alloc)
			testing.expect_value(t, fixed, tc.expected)

			// Re-parse verification: fixed code MUST have 0 syntax errors and 0 remaining X14605!
			p_arena: arena.Arena
			testing.expect_value(t, arena.init(&p_arena, {mode = .Growing_VM}), nil)
			defer arena.destroy(&p_arena)
			p_bag: diag.Diag_Bag
			testing.expect_value(t, diag.bag_init(&p_bag, {}, alloc), nil)
			defer diag.bag_destroy(&p_bag)
			p_sf, _ := source.from_string(sp.Source_Id(1), "content.config.ts", fixed, source.descriptor_ts(.Module))
			_ = parser.parse(&p_arena, &p_sf, &p_bag, {skip_module_record = true})
			testing.expect_value(t, int(p_bag.error_count), 0)

			bag_after := _run_lint(t, fixed, source.descriptor_ts(.Module), {rules = &cfg})
			defer diag.bag_destroy(&bag_after)
			testing.expect_value(t, _count_code(&bag_after, lint_core.DIAG_X_LINT_ASTRO_NO_DEPRECATED_ZOD_IMPORT), 0)
		}

		// Mixed import when "astro/zod" is ALREADY imported -> diagnostic WITHOUT fix!
		already := "import { z as existingZ } from \"astro/zod\";\nimport { defineCollection, z } from \"astro:content\";\n"
		bag_dup := _run_lint(t, already, source.descriptor_ts(.Module), {rules = &cfg})
		defer diag.bag_destroy(&bag_dup)
		testing.expect_value(t, _count_code(&bag_dup, lint_core.DIAG_X_LINT_ASTRO_NO_DEPRECATED_ZOD_IMPORT), 1)
		testing.expect_value(t, diag.diag_fix_count(&bag_dup.items[0]), 0)
	}

	// 4. astro/no-deprecated-entry-render (X14606): strict 0-FP guards in standalone TS & Astro frontmatter.
	{
		cfg := _only_rule_cfg(.Astro_No_Deprecated_Entry_Render)

		// Standalone TS WITHOUT "astro:content" import -> 0 diagnostics (React/Three.js/Node safe!).
		non_astro := `
await entry.render();
renderer.render();
app.render();
canvas.render(scene, camera);
`
		bag_non := _run_lint(t, non_astro, source.descriptor_ts(.Module), {rules = &cfg, is_astro_frontmatter = false})
		defer diag.bag_destroy(&bag_non)
		testing.expect_value(t, _count_code(&bag_non, lint_core.DIAG_X_LINT_ASTRO_NO_DEPRECATED_ENTRY_RENDER), 0)

		// Standalone TS WITH "astro:content" import -> flags 0-arg collection entry .render(), skips non-collection names & args.
		with_content := `
import { getCollection, type CollectionEntry } from "astro:content";
const posts = await getCollection("blog");
const { Content } = await posts[0].render();
const p = entry.render();
// Allowed (0-FP guards):
const hasArg = entry.render(ctx);
this.render();
super.render();
renderer.render();
canvas.render();
app.render();
root.render();
chart.render();
editor.render();
engine.render();
server.render();
view.render();
component.render();
`
		bag_wc := _run_lint(t, with_content, source.descriptor_ts(.Module), {rules = &cfg, is_astro_frontmatter = false})
		defer diag.bag_destroy(&bag_wc)
		testing.expect_value(t, _count_code(&bag_wc, lint_core.DIAG_X_LINT_ASTRO_NO_DEPRECATED_ENTRY_RENDER), 2)

		// Astro frontmatter WITHOUT "astro:content" import: awaited / .then / Promise.all flagged; sync / non-collection skipped.
		astro_fm := `
const { post, posts } = Astro.props;
const { Content } = await post.render();
const opt = await post?.render();
post.render().then((r) => r.Content);
const all = await Promise.all(posts.map((p) => p.render()));
// Allowed (sync / non-collection / args / nested):
const syncHtml = customThing.render();
await renderer.render();
await post.render(extraArg);
await outer(syncThing.render());
`
		bag_fm := _run_lint(t, astro_fm, source.descriptor_ts(.Module), {rules = &cfg, is_astro_frontmatter = true})
		defer diag.bag_destroy(&bag_fm)
		testing.expect_value(t, _count_code(&bag_fm, lint_core.DIAG_X_LINT_ASTRO_NO_DEPRECATED_ENTRY_RENDER), 4)
	}
}

@(test)
test_astro_js_redteam_edge_cases :: proc(t: ^testing.T) {
	alloc := context.allocator

	// 1. X14603: non-null assertion `Astro!.glob(...)` is caught.
	{
		cfg := _only_rule_cfg(.Astro_No_Deprecated_Astro_Glob)
		bag := _run_lint(t, "const p = await Astro!.glob('./posts/*.md');\n", source.descriptor_ts(.Module), {rules = &cfg})
		defer diag.bag_destroy(&bag)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_ASTRO_NO_DEPRECATED_ASTRO_GLOB), 1)
	}

	// 2. X14605: default+named no-space, trailing comma, leading `type z`, no-semi, CRLF,
	//    comment guard, duplicate z, solo-with-existing-zod guard, and non-zero base_offset.
	{
		cfg := _only_rule_cfg(.Astro_No_Deprecated_Zod_Import)

		Case :: struct {
			input:    string,
			expected: string,
		}
		cases := [?]Case{
			{
				`import def, { z }from "astro:content";` + "\n",
				`import def from "astro:content";` + "\n" + `import { z } from "astro/zod";` + "\n",
			},
			{
				`import def, { z, } from "astro:content";` + "\n",
				`import def from "astro:content";` + "\n" + `import { z } from "astro/zod";` + "\n",
			},
			{
				`import { type z, defineCollection } from "astro:content";` + "\n",
				`import { defineCollection } from "astro:content";` + "\n" + `import type { z } from "astro/zod";` + "\n",
			},
			{
				`import { defineCollection, z } from "astro:content"` + "\n" + `const x = 1` + "\n",
				`import { defineCollection } from "astro:content"` + "\n" + `import { z } from "astro/zod";` + "\n" + `const x = 1` + "\n",
			},
			{
				"import { defineCollection, z } from \"astro:content\";\r\nconst x = 1;\r\n",
				"import { defineCollection } from \"astro:content\";\r\nimport { z } from \"astro/zod\";\r\nconst x = 1;\r\n",
			},
		}

		for tc in cases {
			bag := _run_lint(t, tc.input, source.descriptor_ts(.Module), {rules = &cfg})
			defer diag.bag_destroy(&bag)
			testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_ASTRO_NO_DEPRECATED_ZOD_IMPORT), 1)
			safety, has_fix := diag.diag_fix_safety(&bag.items[0])
			testing.expect(t, has_fix && safety == .Safe)

			edits := lint_core.collect_applicable_edits(bag.items[:], .Safe_Only, alloc, u32(len(tc.input)))
			defer if edits != nil { delete(edits, alloc) }
			fixed, ferr := source.apply_edits(tc.input, edits, alloc)
			testing.expect_value(t, ferr, nil)
			defer delete(fixed, alloc)
			testing.expect_value(t, fixed, tc.expected)

			// Re-parse verification: MUST have 0 syntax errors.
			p_arena: arena.Arena
			testing.expect_value(t, arena.init(&p_arena, {mode = .Growing_VM}), nil)
			defer arena.destroy(&p_arena)
			p_bag: diag.Diag_Bag
			testing.expect_value(t, diag.bag_init(&p_bag, {}, alloc), nil)
			defer diag.bag_destroy(&p_bag)
			p_sf, _ := source.from_string(sp.Source_Id(1), "test.ts", fixed, source.descriptor_ts(.Module))
			_ = parser.parse(&p_arena, &p_sf, &p_bag, {skip_module_record = true})
			testing.expect_value(t, int(p_bag.error_count), 0)
		}

		// Comment between specifiers -> diagnostic WITHOUT fix (never eat comments!).
		{
			src_c := `import { defineCollection, /* keep */ z } from "astro:content";` + "\n"
			bag_c := _run_lint(t, src_c, source.descriptor_ts(.Module), {rules = &cfg})
			defer diag.bag_destroy(&bag_c)
			testing.expect_value(t, _count_code(&bag_c, lint_core.DIAG_X_LINT_ASTRO_NO_DEPRECATED_ZOD_IMPORT), 1)
			testing.expect_value(t, diag.diag_fix_count(&bag_c.items[0]), 0)
		}

		// Duplicate `z` in same import -> diagnostics WITHOUT fix!
		{
			src_d := `import { z, z as z2 } from "astro:content";` + "\n"
			bag_d := _run_lint(t, src_d, source.descriptor_ts(.Module), {rules = &cfg})
			defer diag.bag_destroy(&bag_d)
			testing.expect_value(t, _count_code(&bag_d, lint_core.DIAG_X_LINT_ASTRO_NO_DEPRECATED_ZOD_IMPORT), 2)
			testing.expect_value(t, diag.diag_fix_count(&bag_d.items[0]), 0)
			testing.expect_value(t, diag.diag_fix_count(&bag_d.items[1]), 0)
		}

		// Solo import when "astro/zod" is ALREADY imported -> diagnostic WITHOUT fix!
		{
			src_s := "import { z as z0 } from \"astro/zod\";\nimport { z } from \"astro:content\";\n"
			bag_s := _run_lint(t, src_s, source.descriptor_ts(.Module), {rules = &cfg})
			defer diag.bag_destroy(&bag_s)
			testing.expect_value(t, _count_code(&bag_s, lint_core.DIAG_X_LINT_ASTRO_NO_DEPRECATED_ZOD_IMPORT), 1)
			testing.expect_value(t, diag.diag_fix_count(&bag_s.items[0]), 0)
		}

		// Non-zero base_offset: Fix_Multi spans MUST shift by base_offset!
		{
			base :: u32(40)
			src_b := `import { defineCollection, z } from "astro:content";` + "\n"
			bag_b := _run_lint(t, src_b, source.descriptor_ts(.Module), {rules = &cfg, base_offset = base})
			defer diag.bag_destroy(&bag_b)
			testing.expect_value(t, _count_code(&bag_b, lint_core.DIAG_X_LINT_ASTRO_NO_DEPRECATED_ZOD_IMPORT), 1)
			edits_b := lint_core.collect_applicable_edits(bag_b.items[:], .Safe_Only, alloc, u32(len(src_b)), base)
			defer if edits_b != nil { delete(edits_b, alloc) }
			testing.expect_value(t, len(edits_b), 2)
			testing.expect(t, edits_b[0].span.start >= base)
			testing.expect(t, edits_b[1].span.start >= base)
			fixed_b, ferr_b := source.apply_edits(src_b, edits_b, alloc, base)
			testing.expect_value(t, ferr_b, nil)
			defer delete(fixed_b, alloc)
			testing.expect_value(
				t,
				fixed_b,
				`import { defineCollection } from "astro:content";` + "\n" + `import { z } from "astro/zod";` + "\n",
			)
		}
	}
}

@(test)
test_redteam_autofix_asi_fusion_comments_and_delete :: proc(t: ^testing.T) {
	alloc := context.allocator

	// 1. `no-debugger` ASI corruption guard: deleting `debugger;` between non-semicolon stmt and
	//    ASI-continuation `(`, `[`, `` ` ``, `+`, `-`, `/` MUST emit `;` instead of fusing statements!
	{
		cfg := _only_rule_cfg(.No_Debugger)
		asi_cases := [?]struct {
			input:    string,
			expected: string,
		}{
			{"const x = getFn\ndebugger;\n(run)()\n", "const x = getFn\n;\n(run)()\n"},
			{"const x = getFn // comment;\ndebugger;\n(run)()\n", "const x = getFn // comment;\n;\n(run)()\n"},
			{"const r = /a*/\ndebugger;\n(run)()\n", "const r = /a*/\n;\n(run)()\n"},
			{"if (c) foo()\ndebugger;\n(run)()\n", "if (c) foo()\n;\n(run)()\n"},
			{"const x = arr\ndebugger;\n[0].forEach(fn)\n", "const x = arr\n;\n[0].forEach(fn)\n"},
			{"const x = tag\ndebugger;\n`tpl`\n", "const x = tag\n;\n`tpl`\n"},
			{"const x = a\ndebugger;\n+b\n", "const x = a\n;\n+b\n"},
			{"const x = a\ndebugger;\n-b\n", "const x = a\n;\n-b\n"},
			{"const x = a\ndebugger;\n/re/.test(s)\n", "const x = a\n;\n/re/.test(s)\n"},
			// Preceded by `;`, `{`, or BOF -> clean empty deletion!
			{"const x = getFn;\ndebugger;\n(run)()\n", "const x = getFn;\n\n(run)()\n"},
			{"{ debugger;\n(run)() }\n", "{ \n(run)() }\n"},
			{"debugger;\n(run)()\n", "\n(run)()\n"},
		}
		for tc in asi_cases {
			bag := _run_lint(t, tc.input, source.descriptor_js(), {rules = &cfg})
			defer diag.bag_destroy(&bag)
			testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_DEBUGGER), 1)
			fixed := _apply_fixes(t, tc.input, &bag, .Safe_Only)
			defer delete(fixed, alloc)
			testing.expect_value(t, fixed, tc.expected)
		}
	}

	// 2. `use-isnan`, `no-compare-neg-zero`, `throw-new-error`:
	//    - Token fusion guard (`return(x) === NaN`, `return(x) === -0`, `throw(Error)("boom")`)
	//    - Skip fix when comment lies inside replaced range
	//    - Skip fix when BOTH sides of `use-isnan` are `NaN` (`NaN === NaN` semantic flip!)
	{
		cfg_nan := _only_rule_cfg(.Use_Isnan)
		src_nan := "function f(x) { return(x) === NaN; }\n"
		bag_nan := _run_lint(t, src_nan, source.descriptor_js(), {rules = &cfg_nan})
		defer diag.bag_destroy(&bag_nan)
		fixed_nan := _apply_fixes(t, src_nan, &bag_nan, .Include_Suggestions)
		defer delete(fixed_nan, alloc)
		testing.expect_value(t, fixed_nan, "function f(x) { return Number.isNaN((x)); }\n")

		// NaN === NaN and comment-containing comparisons MUST NOT emit a fix.
		src_skip := "const a = NaN === NaN;\nconst b = x /* keep */ === NaN;\n"
		bag_skip := _run_lint(t, src_skip, source.descriptor_js(), {rules = &cfg_nan})
		defer diag.bag_destroy(&bag_skip)
		testing.expect_value(t, _count_code(&bag_skip, lint_core.DIAG_X_LINT_USE_ISNAN), 2)
		for &d in bag_skip.items {
			testing.expect_value(t, diag.diag_fix_count(&d), 0)
		}

		cfg_nz := _only_rule_cfg(.No_Compare_Neg_Zero)
		src_nz := "function g(x) { return(x) === -0; }\nconst c = x /* keep */ === -0;\n"
		bag_nz := _run_lint(t, src_nz, source.descriptor_js(), {rules = &cfg_nz})
		defer diag.bag_destroy(&bag_nz)
		testing.expect_value(t, _count_code(&bag_nz, lint_core.DIAG_X_LINT_NO_COMPARE_NEG_ZERO), 2)
		testing.expect_value(t, diag.diag_fix_count(&bag_nz.items[0]), 1)
		testing.expect_value(t, diag.diag_fix_count(&bag_nz.items[1]), 0)
		fixed_nz := _apply_fixes(t, src_nz, &bag_nz, .Include_Suggestions)
		defer delete(fixed_nz, alloc)
		testing.expect_value(t, fixed_nz, "function g(x) { return Object.is((x), -0); }\nconst c = x /* keep */ === -0;\n")

		cfg_tne := _only_rule_cfg(.Throw_New_Error)
		src_tne := "function h() { throw(Error)(\"boom\"); }\n"
		bag_tne := _run_lint(t, src_tne, source.descriptor_js(), {rules = &cfg_tne})
		defer diag.bag_destroy(&bag_tne)
		fixed_tne := _apply_fixes(t, src_tne, &bag_tne, .Safe_Only)
		defer delete(fixed_tne, alloc)
		testing.expect_value(t, fixed_tne, "function h() { throw new (Error)(\"boom\"); }\n")
	}

	// 3. `perf/no-delete` `.Suggestion` only attaches when unwrapped argument is a non-optional member expr,
	//    does not start with Object_Expr/Function_Node/Class_Node, and contains no comments!
	{
		cfg := _only_rule_cfg(.Perf_No_Delete)
		src :=
			"delete obj.a;\n" +
			"delete obj[\"k\"];\n" +
			"delete obj?.a;\n" +
			"delete obj?.a.b;\n" +
			"delete fn();\n" +
			"delete x;\n" +
			"delete { a: 1 }.a;\n" +
			"delete /* c */ obj.a;\n"
		bag := _run_lint(t, src, source.descriptor_js(), {rules = &cfg})
		defer diag.bag_destroy(&bag)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_PERF_NO_DELETE), 8)
		testing.expect_value(t, diag.diag_fix_count(&bag.items[0]), 1)
		testing.expect_value(t, diag.diag_fix_count(&bag.items[1]), 1)
		testing.expect_value(t, diag.diag_fix_count(&bag.items[2]), 0)
		testing.expect_value(t, diag.diag_fix_count(&bag.items[3]), 0)
		testing.expect_value(t, diag.diag_fix_count(&bag.items[4]), 0)
		testing.expect_value(t, diag.diag_fix_count(&bag.items[5]), 0)
		testing.expect_value(t, diag.diag_fix_count(&bag.items[6]), 0)
		testing.expect_value(t, diag.diag_fix_count(&bag.items[7]), 0)

		fixed := _apply_fixes(t, src, &bag, .Include_Suggestions)
		defer delete(fixed, alloc)
		testing.expect_value(
			t,
			fixed,
			"obj.a = undefined;\n" +
			"obj[\"k\"] = undefined;\n" +
			"delete obj?.a;\n" +
			"delete obj?.a.b;\n" +
			"delete fn();\n" +
			"delete x;\n" +
			"delete { a: 1 }.a;\n" +
			"delete /* c */ obj.a;\n",
		)
	}
}

@(test)
test_complexity_rules_two_tier_bdd_and_react :: proc(t: ^testing.T) {
	// 1. Default 2-tier severity: warn at >= warn_th, auto-escalate to error at >= error_th.
	{
		cfg := lint_core.default_rule_config()
		for id in lint_core.Rule_Id {
			cfg.severities[id] = .Off
		}
		cfg.severities[.Complexity_Max_Cognitive] = .Warning
		cfg.severities[.Complexity_Max_Nesting] = .Warning
		// Leave explicit_overrides = false to test 2-tier auto-escalation!

		// cog = 1 + 2 + 3 = 6, max_nesting = 3
		src := "function medium(a, b, c) { if (a) { if (b) { if (c) { return 1; } } } return 0; }\n"

		// Warn tier (cog=6 in [5, 8), nest=3 in [3, 5))
		bag_w := _run_lint(t, src, source.descriptor_js(), {
			rules      = &cfg,
			complexity = {cognitive_warn = 5, cognitive_error = 8, nesting_warn = 3, nesting_error = 5},
		})
		defer diag.bag_destroy(&bag_w)
		testing.expect_value(t, _count_code(&bag_w, lint_core.DIAG_X_LINT_COMPLEXITY_MAX_COGNITIVE), 1)
		testing.expect_value(t, _count_code(&bag_w, lint_core.DIAG_X_LINT_COMPLEXITY_MAX_NESTING), 1)
		for d in bag_w.items {
			testing.expect_value(t, d.severity, diag.Severity.Warning)
		}

		// Error tier (cog=6 >= 6, nest=3 >= 3)
		bag_e := _run_lint(t, src, source.descriptor_js(), {
			rules      = &cfg,
			complexity = {cognitive_warn = 3, cognitive_error = 6, nesting_warn = 2, nesting_error = 3},
		})
		defer diag.bag_destroy(&bag_e)
		testing.expect_value(t, _count_code(&bag_e, lint_core.DIAG_X_LINT_COMPLEXITY_MAX_COGNITIVE), 1)
		testing.expect_value(t, _count_code(&bag_e, lint_core.DIAG_X_LINT_COMPLEXITY_MAX_NESTING), 1)
		for d in bag_e.items {
			testing.expect_value(t, d.severity, diag.Severity.Error)
		}

		// Explicit `"warn"` override pins to Warning even when val >= error_th!
		cfg_pin_warn := cfg
		lint_core.apply_rule_overrides(&cfg_pin_warn, {{pattern = "complexity/*", severity = .Warning}})
		bag_pw := _run_lint(t, src, source.descriptor_js(), {
			rules      = &cfg_pin_warn,
			complexity = {cognitive_warn = 3, cognitive_error = 6, nesting_warn = 2, nesting_error = 3},
		})
		defer diag.bag_destroy(&bag_pw)
		testing.expect_value(t, len(bag_pw.items), 2)
		for d in bag_pw.items {
			testing.expect_value(t, d.severity, diag.Severity.Warning)
		}

		// Explicit `"error"` override emits Error at >= warn_th!
		cfg_pin_err := cfg
		lint_core.apply_rule_overrides(&cfg_pin_err, {{pattern = "complexity/max-cognitive", severity = .Error}})
		bag_pe := _run_lint(t, src, source.descriptor_js(), {
			rules      = &cfg_pin_err,
			complexity = {cognitive_warn = 5, cognitive_error = 99, nesting_warn = 10, nesting_error = 20},
		})
		defer diag.bag_destroy(&bag_pe)
		testing.expect_value(t, _count_code(&bag_pe, lint_core.DIAG_X_LINT_COMPLEXITY_MAX_COGNITIVE), 1)
		testing.expect_value(t, bag_pe.items[0].severity, diag.Severity.Error)

		// Explicit `"off"` via `"complexity/*"` disables both!
		cfg_off := cfg
		lint_core.apply_rule_overrides(&cfg_off, {{pattern = "complexity/*", severity = .Off}})
		bag_off := _run_lint(t, src, source.descriptor_js(), {
			rules      = &cfg_off,
			complexity = {cognitive_warn = 1, cognitive_error = 2, nesting_warn = 1, nesting_error = 2},
		})
		defer diag.bag_destroy(&bag_off)
		testing.expect_value(t, len(bag_off.items), 0)
	}

	// 2. BDD suite transparent container guard: describe/suite/context + .only/.each must NOT sum sibling `it()` blocks!
	{
		cfg := _only_rule_cfg(.Complexity_Max_Cognitive)
		cfg.severities[.Complexity_Max_Nesting] = .Warning
		src := `
			describe("outer", () => {
				describe.each([1, 2])("inner %i", () => {
					it("case 1", () => { if (a) { if (b) { return 1; } } });
					it("case 2", () => { if (c) { if (d) { return 2; } } });
					it("case 3", () => { if (e) { if (f) { return 3; } } });
				});
			});
		`
		// Each `it()` has cog=3, max_nesting=2. Without BDD guard, outer describe would have cog>15 and nesting>=4!
		bag := _run_lint(t, src, source.descriptor_js(), {
			rules      = &cfg,
			complexity = {cognitive_warn = 5, cognitive_error = 10, nesting_warn = 3, nesting_error = 5},
		}, nil, "suite.test.js")
		defer diag.bag_destroy(&bag)
		testing.expect_value(t, len(bag.items), 0)
	}

	// 3. React component with separate handlers + inline JSX callback: ZERO double-reporting & ZERO React FP!
	{
		cfg := _only_rule_cfg(.Complexity_Max_Cognitive)
		src := `
			function App(props: { ok: boolean; xs: number[] }) {
				const onSave = () => {
					if (props.ok) { if (props.xs.length > 0) { return 1; } }
					return 0;
				};
				function onCancel() {
					if (props.ok) { if (props.xs.length === 0) { return 1; } }
					return 0;
				}
				return <button onClick={() => { if (props.ok) onSave(); }} />;
			}
		`
		// onSave cog=3, onCancel cog=3, App cog=2 (only inline onClick). None >= 4!
		bag := _run_lint(t, src, source.descriptor_tsx(), {
			rules      = &cfg,
			complexity = {cognitive_warn = 4, cognitive_error = 8, nesting_warn = 10, nesting_error = 20},
		})
		defer diag.bag_destroy(&bag)
		testing.expect_value(t, len(bag.items), 0)

		// Lower threshold to 3 -> reports onSave and onCancel once each (2 total), NOT App (cog=2)!
		bag2 := _run_lint(t, src, source.descriptor_tsx(), {
			rules      = &cfg,
			complexity = {cognitive_warn = 3, cognitive_error = 8, nesting_warn = 10, nesting_error = 20},
		})
		defer diag.bag_destroy(&bag2)
		testing.expect_value(t, len(bag2.items), 2)
	}
}

@(test)
test_complexity_hardening_recursion_bdd_overrides_and_targets :: proc(t: ^testing.T) {
	// 1. P1-1: Recursion FP/FN fixes & `#private` method parity.
	{
		cfg := _only_rule_cfg(.Complexity_Max_Cognitive)

		bag1 := _run_lint(t, "class DateWrap { format() { return format(this.d); } }\n", source.descriptor_ts(), {
			rules      = &cfg,
			complexity = {cognitive_warn = 1, cognitive_error = 2, nesting_warn = 10, nesting_error = 20},
		})
		defer diag.bag_destroy(&bag1)
		testing.expect_value(t, len(bag1.items), 0)

		bag2 := _run_lint(t, "class Repo { load() { return this.#load(); } }\n", source.descriptor_ts(), {
			rules      = &cfg,
			complexity = {cognitive_warn = 1, cognitive_error = 2, nesting_warn = 10, nesting_error = 20},
		})
		defer diag.bag_destroy(&bag2)
		testing.expect_value(t, len(bag2.items), 0)

		bag3 := _run_lint(t, "class C { #run() { this.run(); run(); this.#run(); } }\n", source.descriptor_ts(), {
			rules      = &cfg,
			complexity = {cognitive_warn = 1, cognitive_error = 2, nesting_warn = 10, nesting_error = 20},
		})
		defer diag.bag_destroy(&bag3)
		testing.expect_value(t, len(bag3.items), 1)
		if len(bag3.items) == 1 {
			testing.expect_value(t, bag3.items[0].found, "1")
		}

		bag4 := _run_lint(t, "class Tree { walk = (n: number) => n > 0 ? this.walk(n - 1) : 0; }\n", source.descriptor_ts(), {
			rules      = &cfg,
			complexity = {cognitive_warn = 2, cognitive_error = 4, nesting_warn = 10, nesting_error = 20},
		})
		defer diag.bag_destroy(&bag4)
		testing.expect_value(t, len(bag4.items), 1)
		if len(bag4.items) == 1 {
			testing.expect_value(t, bag4.items[0].found, "2")
		}
	}

	// 2. P1-2: Vitest 2+ BDD modifiers (skipIf/runIf/shuffle/for/each`...`) are FP-free in test files,
	// bloated direct suite setup IS caught, and non-test production `context(...)` IS caught!
	{
		cfg := _only_rule_cfg(.Complexity_Max_Cognitive)
		cfg.severities[.Complexity_Max_Nesting] = .Warning

		vitest_src := `
			describe.skipIf(isCI)("suite", () => {
				describe.runIf(ok).shuffle("inner", () => {
					describe.for([1, 2])("rows", () => {
						describe.each` + "`a\n1`" + `("tbl", () => {
							it("a", () => { if (x) { if (y) { return 1; } } });
							it("b", () => { if (p) { if (q) { return 2; } } });
						});
					});
				});
			});
		`
		bag_test := _run_lint(t, vitest_src, source.descriptor_ts(), {
			rules      = &cfg,
			complexity = {cognitive_warn = 5, cognitive_error = 10, nesting_warn = 3, nesting_error = 5},
		}, nil, "src/app.test.ts")
		defer diag.bag_destroy(&bag_test)
		testing.expect_value(t, len(bag_test.items), 0)

		bloated_suite := `
			describe("bloated", () => {
				if (a) {
					if (b) {
						if (c) {
							it("x", () => {});
						}
					}
				}
			});
		`
		bag_bloated := _run_lint(t, bloated_suite, source.descriptor_ts(), {
			rules      = &cfg,
			complexity = {cognitive_warn = 5, cognitive_error = 10, nesting_warn = 3, nesting_error = 5},
		}, nil, "__tests__/setup.ts")
		defer diag.bag_destroy(&bag_bloated)
		testing.expect_value(t, _count_code(&bag_bloated, lint_core.DIAG_X_LINT_COMPLEXITY_MAX_COGNITIVE), 1)
		testing.expect_value(t, _count_code(&bag_bloated, lint_core.DIAG_X_LINT_COMPLEXITY_MAX_NESTING), 1)

		prod_src := `
			context("req", () => {
				if (a) {
					if (b) {
						if (c) {
							return 1;
						}
					}
				}
				return 0;
			});
		`
		bag_prod := _run_lint(t, prod_src, source.descriptor_ts(), {
			rules      = &cfg,
			complexity = {cognitive_warn = 5, cognitive_error = 10, nesting_warn = 3, nesting_error = 5},
		}, nil, "src/server.ts")
		defer diag.bag_destroy(&bag_prod)
		testing.expect_value(t, _count_code(&bag_prod, lint_core.DIAG_X_LINT_COMPLEXITY_MAX_COGNITIVE), 1)
		testing.expect_value(t, _count_code(&bag_prod, lint_core.DIAG_X_LINT_COMPLEXITY_MAX_NESTING), 1)
	}

	// 3. P2-1 & P2-2: Assignment/for-of left targets, member assignment `is_method`, and clean explicit override `expected`.
	{
		cfg := _only_rule_cfg(.Complexity_Max_Cognitive)
		cfg.severities[.Complexity_Max_Nesting] = .Warning
		lint_core.apply_rule_overrides(&cfg, {
			{pattern = "complexity/max-cognitive", severity = .Warning},
			{pattern = "complexity/max-nesting", severity = .Error},
		})

		bag_mem := _run_lint(t, "obj.run = function(n: number) { return n > 0 ? this.run(n - 1) : 0; };\n", source.descriptor_ts(), {
			rules      = &cfg,
			complexity = {cognitive_warn = 2, cognitive_error = 10, nesting_warn = 10, nesting_error = 20},
		})
		defer diag.bag_destroy(&bag_mem)
		testing.expect_value(t, len(bag_mem.items), 1)
		if len(bag_mem.items) == 1 {
			testing.expect_value(t, bag_mem.items[0].expected, "cognitive complexity < 2")
			testing.expect_value(t, bag_mem.items[0].found, "2")
		}

		bag_targets := _run_lint(t, `
			obj[(() => { if (a) { if (b) return 1; } return 0; })()] = 1;
			for (arr[(() => { if (c) { if (d) return 1; } return 0; })()] of xs) {}
		`, source.descriptor_ts(), {
			rules      = &cfg,
			complexity = {cognitive_warn = 3, cognitive_error = 10, nesting_warn = 2, nesting_error = 5},
		})
		defer diag.bag_destroy(&bag_targets)
		testing.expect_value(t, _count_code(&bag_targets, lint_core.DIAG_X_LINT_COMPLEXITY_MAX_COGNITIVE), 2)
		testing.expect_value(t, _count_code(&bag_targets, lint_core.DIAG_X_LINT_COMPLEXITY_MAX_NESTING), 2)
		for d in bag_targets.items {
			if d.code == lint_core.DIAG_X_LINT_COMPLEXITY_MAX_NESTING {
				testing.expect_value(t, d.expected, "nesting depth < 2")
			}
		}
	}
}

@(test)
test_bug7_perf_no_delete_skips_dom_dataset :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.Perf_No_Delete)

	// DOMStringMap (`*.dataset.*`): `delete` is the standard DOM API (`= undefined` writes literal "undefined"!).
	safe_src := `
		delete node.dataset.blocked;
		delete node.dataset["blocked"];
		delete node?.dataset?.blocked;
		delete node!.dataset.blocked;
		delete dataset.blocked;
	`
	bag_safe := _run_lint(t, safe_src, source.descriptor_ts(), {rules = &cfg})
	defer diag.bag_destroy(&bag_safe)
	testing.expect_value(t, _count_code(&bag_safe, lint_core.DIAG_X_LINT_PERF_NO_DELETE), 0)

	// Non-dataset property deletion MUST still emit X13004 with its suggestion fix.
	bad_src := "delete obj.blocked;\n"
	bag_bad := _run_lint(t, bad_src, source.descriptor_ts(), {rules = &cfg})
	defer diag.bag_destroy(&bag_bad)
	testing.expect_value(t, _count_code(&bag_bad, lint_core.DIAG_X_LINT_PERF_NO_DELETE), 1)
	if len(bag_bad.items) == 1 {
		testing.expect_value(t, diag.diag_fix_count(&bag_bad.items[0]), 1)
	}
}

@(test)
test_bug0009_no_undef_web_audio_dom_webgl_observers :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.No_Undef)

	// Positive FP guards: Web Audio, DOM/HTML/SVG/MathML instanceof, WebGL/WebGPU, Observers,
	// Canvas/OffscreenCanvas, Streams, Events, Temporal, safe browser globals (TS & JS).
	web_src := `
const direct = new AudioContext();
const qualified = new window.AudioContext();
const offline = new OfflineAudioContext(2, 44100, 44100);
void direct.close();
void qualified.close();
void offline.startRendering();

function inspectElement(el: unknown, ctx: unknown, ev: unknown) {
	const isCanvas = el instanceof HTMLCanvasElement;
	const isSvg = el instanceof SVGSVGElement || el instanceof SVGPathElement;
	const isMath = el instanceof MathMLElement;
	const isGl = ctx instanceof WebGLRenderingContext || ctx instanceof WebGL2RenderingContext;
	const isAudio = ctx instanceof BaseAudioContext || ctx instanceof GainNode || ctx instanceof OscillatorNode;
	const isEv = ev instanceof PointerEvent || ev instanceof ToggleEvent || ev instanceof AnimationEvent;
	const ro = new ResizeObserver(() => {});
	const io = new IntersectionObserver(() => {});
	const mo = new MutationObserver(() => {});
	const po = new PerformanceObserver(() => {});
	const oc = new OffscreenCanvas(1, 1);
	const mat = new DOMMatrix();
	const rect = new DOMRectReadOnly(0, 0, 10, 10);
	const utt = new SpeechSynthesisUtterance("hi");
	return [
		isCanvas, isSvg, isMath, isGl, isAudio, isEv,
		ro, io, mo, po, oc, mat, rect, utt,
		indexedDB, visualViewport, speechSynthesis, createImageBitmap,
		GPU, GPUBuffer, GPUDevice, Temporal,
	];
}
export { inspectElement };
`
	bag_ts := _run_lint(t, web_src, source.descriptor_ts(.Module), {rules = &cfg})
	defer diag.bag_destroy(&bag_ts)
	testing.expect_value(t, _count_code(&bag_ts, lint_core.DIAG_X_LINT_NO_UNDEF), 0)

	// Same globals must also pass cleanly in plain JS files.
	js_src := `
const ac = new AudioContext();
const oc = new OffscreenCanvas(1, 1);
const ro = new ResizeObserver(() => {});
const ok = ac instanceof BaseAudioContext && oc instanceof OffscreenCanvas && ro instanceof ResizeObserver;
console.log(ok, indexedDB, speechSynthesis);
`
	bag_js := _run_lint(t, js_src, source.descriptor_js(.Module), {rules = &cfg}, path = "test.js")
	defer diag.bag_destroy(&bag_js)
	testing.expect_value(t, _count_code(&bag_js, lint_core.DIAG_X_LINT_NO_UNDEF), 0)

	// Negative test: genuinely undeclared identifiers MUST still emit E[X10001] no-undef!
	bad_src := `
const direct = new AudioContext();
void direct.close();
definitelyNotDeclared();
const x = new NotARealBrowserApi();
console.log(x);
`
	bag_bad := _run_lint(t, bad_src, source.descriptor_ts(.Module), {rules = &cfg})
	defer diag.bag_destroy(&bag_bad)
	testing.expect_value(t, _count_code(&bag_bad, lint_core.DIAG_X_LINT_NO_UNDEF), 2)
	if len(bag_bad.items) == 2 {
		testing.expect_value(t, bag_bad.items[0].found, "definitelyNotDeclared")
		testing.expect_value(t, bag_bad.items[1].found, "NotARealBrowserApi")
	}
}

@(test)
test_no_undef_modern_web_trusted_types_and_pip_globals :: proc(t: ^testing.T) {
	cfg := _only_rule_cfg(.No_Undef)

	web_src := `
const cw = new CloseWatcher();
const isHtml = (x: unknown) => x instanceof TrustedHTML || x instanceof TrustedScript || x instanceof TrustedScriptURL;
const policy = trustedTypes.createPolicy("safe", { createHTML: (s: string) => s });
const isPolicy = policy instanceof TrustedTypePolicy;
const isFactory = trustedTypes instanceof TrustedTypePolicyFactory;
const pip = documentPictureInPicture;
const isPip = pip instanceof DocumentPictureInPicture;
const isolated = originAgentCluster;
const legacyAudio = webkitAudioContext;
export { cw, isHtml, isPolicy, isFactory, isPip, isolated, legacyAudio, DocumentPictureInPictureEvent };
`
	bag := _run_lint(t, web_src, source.descriptor_ts(.Module), {rules = &cfg})
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_NO_UNDEF), 0)

	// Negative: genuinely unknown identifier must still fail with X10001.
	bad_src := "const nope = new UnknownFutureApi();\nconsole.log(nope);\n"
	bag_bad := _run_lint(t, bad_src, source.descriptor_ts(.Module), {rules = &cfg})
	defer diag.bag_destroy(&bag_bad)
	testing.expect_value(t, _count_code(&bag_bad, lint_core.DIAG_X_LINT_NO_UNDEF), 1)
}
