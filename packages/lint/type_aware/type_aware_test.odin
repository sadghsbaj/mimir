#+vet explicit-allocators
package lint_type_aware

import "core:mem"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:diag"
import "mimir:parser"
import "mimir:source"
import sp "mimir:span"
import astro_check "mimir_check:astro"
import program "mimir_check:program"
import svelte_check "mimir_check:svelte"
import lint_core "mimir_lint:core"

// =============================================================================
// Test Helpers
// =============================================================================

@(private = "file", require_results)
_only_rule :: proc "contextless" (id: lint_core.Rule_Id) -> lint_core.Rule_Config {
	cfg: lint_core.Rule_Config
	cfg.severities[id] = lint_core.ALL_RULES[id].default_severity
	return cfg
}

@(private = "file", require_results)
_lint_ts :: proc(
	src: string,
	rules: ^lint_core.Rule_Config,
	alloc: mem.Allocator,
) -> diag.Diag_Bag {
	bag: diag.Diag_Bag
	_ = diag.bag_init(&bag, diag.Bag_Options{unlimited = true}, alloc)
	lint_single_ts_source(src, "/test.ts", Type_Aware_Options{rules = rules}, &bag, nil, alloc)
	return bag
}

@(private = "file", require_results)
_count_code :: proc "contextless" (bag: ^diag.Diag_Bag, code: diag.Diag_Code) -> int {
	n := 0
	for d in bag.items {
		if d.code == code {
			n += 1
		}
	}
	return n
}

@(private = "file", require_results)
_apply_fixes :: proc(
	src: string,
	bag: ^diag.Diag_Bag,
	mode: lint_core.Fix_Mode,
	alloc: mem.Allocator,
) -> (string, bool) {
	edits := lint_core.collect_applicable_edits(bag.items[:], mode, alloc, u32(len(src)))
	if len(edits) == 0 {
		return src, false
	}
	defer delete(edits, alloc)
	out, err := source.apply_edits(src, edits, alloc)
	if err != nil {
		return src, false
	}
	return out, true
}

// =============================================================================
// Rule 1: ts/no-floating-promises (X15001)
// =============================================================================

@(test)
test_no_floating_promises_positive_and_guards :: proc(t: ^testing.T) {
	alloc := context.allocator
	rules := _only_rule(.Ts_No_Floating_Promises)

	// Positive cases: bare Promise call, Promise.all, 1-arg .then, .finally, custom thenable, union with Promise.
	bad_src := `
async function fetchData(): Promise<string> { return "ok"; }
interface CustomThenable { then(onFulfilled: (v: number) => void): void; }
declare function makeThenable(): CustomThenable;
declare function maybeAsync(): Promise<void> | undefined;

function syncCaller() {
	fetchData();
	Promise.all([fetchData()]);
	fetchData().then((v) => v);
	fetchData().finally(() => {});
	makeThenable();
	maybeAsync();
}
`
	bag := _lint_ts(bad_src, &rules, alloc)
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_TS_NO_FLOATING_PROMISES), 6)
	for &d in bag.items {
		testing.expect_value(t, d.severity, diag.Severity.Error)
		testing.expect_value(t, d.tag, "ts/no-floating-promises")
		safety, has_fix := diag.diag_fix_safety(&d)
		testing.expect(t, has_fix)
		testing.expect_value(t, safety, diag.Fix_Safety.Suggestion)
	}

	// Suggestion fix inside async function proposes `await `; outside proposes `void `.
	async_src := `
async function work(): Promise<void> {}
async function caller() {
	work();
}
`
	abag := _lint_ts(async_src, &rules, alloc)
	defer diag.bag_destroy(&abag)
	testing.expect_value(t, len(abag.items), 1)
	fixed, changed := _apply_fixes(async_src, &abag, .Include_Suggestions, alloc)
	defer if changed {
		delete(fixed, alloc)
	}
	testing.expect(t, changed)
	testing.expect(t, strings.contains(fixed, "await work();"))

	// FP guards: void, await, .catch, 2-arg .then, assignment, return, any/unknown, sync call.
	good_src := `
async function fetchData(): Promise<string> { return "ok"; }
function syncFn(): number { return 1; }
declare const anyFn: any;
declare const unknownVal: unknown;

async function handled() {
	void fetchData();
	await fetchData();
	fetchData().catch(() => {});
	fetchData().then((x) => x, (err) => {});
	let p: Promise<string>;
	p = fetchData();
	const q = fetchData();
	syncFn();
	anyFn();
	unknownVal;
	return q;
}
`
	gbag := _lint_ts(good_src, &rules, alloc)
	defer diag.bag_destroy(&gbag)
	testing.expect_value(t, len(gbag.items), 0)
}

// =============================================================================
// Rule 2: ts/no-misused-promises (X15002)
// =============================================================================

@(test)
test_no_misused_promises_conditionals_and_callbacks :: proc(t: ^testing.T) {
	alloc := context.allocator
	rules := _only_rule(.Ts_No_Misused_Promises)

	// Positive cases: conditionals & void-returning callbacks.
	bad_src := `
async function check(): Promise<boolean> { return true; }
declare function runVoid(cb: () => void): void;
declare const arr: number[];
declare const target: EventTarget;

function bad() {
	const p = check();
	if (p) {}
	while (p) { break; }
	const a = p ? 1 : 2;
	const b = !p;
	const c = p && 1;
	const d = p || 2;
	arr.forEach(async (x) => { await check(); });
	setTimeout(async () => { await check(); }, 10);
	target.addEventListener("click", async () => { await check(); });
	runVoid(async () => { await check(); });
	runVoid(check);
	return [a, b, c, d];
}
`
	bag := _lint_ts(bad_src, &rules, alloc)
	defer diag.bag_destroy(&bag)
	// 6 conditionals (if, while, ?:, !, &&, ||) + 5 void callbacks (forEach, setTimeout, addEventListener, runVoid arrow, runVoid ref) = 11.
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_TS_NO_MISUSED_PROMISES), 11)

	// FP guards: Promise<T> | undefined null check, Array.map (generic U return), Promise-accepting callback, any/unknown.
	good_src := `
async function check(): Promise<boolean> { return true; }
declare function acceptPromise(cb: () => Promise<boolean>): void;
declare const maybePromise: Promise<number> | undefined;
declare const arr: number[];
declare const anyVal: any;
declare const unknownVal: unknown;

function good() {
	if (maybePromise) {}
	if (anyVal) {}
	if (unknownVal) {}
	const mapped = arr.map(async (x) => x + 1);
	acceptPromise(async () => true);
	acceptPromise(check);
	return mapped;
}
`
	gbag := _lint_ts(good_src, &rules, alloc)
	defer diag.bag_destroy(&gbag)
	testing.expect_value(t, len(gbag.items), 0)
}

// =============================================================================
// Rule 3: ts/await-thenable (X15003)
// =============================================================================

@(test)
test_await_thenable_positive_fix_and_guards :: proc(t: ^testing.T) {
	alloc := context.allocator
	rules := _only_rule(.Ts_Await_Thenable)

	bad_src := `
async function bad() {
	const a = await 42;
	const b = await "hello";
	const c = await true;
	const d = await { x: 1 };
	return [a, b, c, d];
}
`
	bag := _lint_ts(bad_src, &rules, alloc)
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_TS_AWAIT_THENABLE), 4)

	// Verify suggestion autofix removes `await `.
	fix_src := `async function f() { return await 42; }`
	fbag := _lint_ts(fix_src, &rules, alloc)
	defer diag.bag_destroy(&fbag)
	testing.expect_value(t, len(fbag.items), 1)
	fixed, changed := _apply_fixes(fix_src, &fbag, .Include_Suggestions, alloc)
	defer if changed {
		delete(fixed, alloc)
	}
	testing.expect(t, changed)
	testing.expect_value(t, fixed, `async function f() { return 42; }`)

	// FP guards: Promise, PromiseLike, custom thenable, union containing thenable, any, unknown, generic T.
	good_src := `
interface CustomThenable { then(cb: (v: string) => void): void; }
declare const p: Promise<number>;
declare const pl: PromiseLike<string>;
declare const ct: CustomThenable;
declare const unionP: Promise<number> | number;
declare const anyV: any;
declare const unkV: unknown;

async function good<T>(genericVal: T) {
	await p;
	await pl;
	await ct;
	await unionP;
	await anyV;
	await unkV;
	await genericVal;
}
`
	gbag := _lint_ts(good_src, &rules, alloc)
	defer diag.bag_destroy(&gbag)
	testing.expect_value(t, len(gbag.items), 0)
}

// =============================================================================
// Rule 4: ts/no-unnecessary-condition (X15004)
// =============================================================================

@(test)
test_no_unnecessary_condition_positive_and_guards :: proc(t: ^testing.T) {
	alloc := context.allocator
	rules := _only_rule(.Ts_No_Unnecessary_Condition)

	bad_src := `
function bad(obj: { a: number }, s: string) {
	if (obj) {}
	const lit: "hi" = "hi";
	if (lit) {}
	const n: null = null;
	if (n) {}
	const z: 0 = 0;
	if (z) {}
	const r1 = s ?? "fallback";
	const r2 = n ?? "fallback";
	const r3 = obj?.a;
	return [r1, r2, r3];
}
`
	bag := _lint_ts(bad_src, &rules, alloc)
	defer diag.bag_destroy(&bag)
	// 7 checks: if(obj), if(lit), if(n), if(z), s ?? "fallback", n ?? "fallback", obj?.a
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_TS_NO_UNNECESSARY_CONDITION), 7)

	// CRITICAL FP guards: while(true), for(;true;), any/unknown/T/boolean/number/string/bigint,
	// indexed access arr[i] / record[k], nullable values, empty {}, branded primitives.
	good_src := `
type BrandedStr = string & { __brand: true };

function good<T>(
	b: boolean,
	n: number,
	s: string,
	bi: bigint,
	a: any,
	u: unknown,
	gen: T,
	arr: { name: string }[],
	rec: Record<string, { name: string }>,
	maybeObj: { a: number } | undefined,
	emptyObj: {},
	branded: BrandedStr,
) {
	while (true) { break; }
	for (; true; ) { break; }
	if (b) {}
	if (n) {}
	if (s) {}
	if (bi) {}
	if (a) {}
	if (u) {}
	if (gen) {}
	if (arr[0]) {}
	if (rec["k"]) {}
	const x1 = arr[0] ?? { name: "x" };
	const x2 = rec["k"]?.name;
	if (maybeObj) {}
	const x3 = maybeObj?.a;
	const x4 = maybeObj ?? { a: 0 };
	if (emptyObj) {}
	if (branded) {}
	return [x1, x2, x3, x4];
}
`
	gbag := _lint_ts(good_src, &rules, alloc)
	defer diag.bag_destroy(&gbag)
	testing.expect_value(t, len(gbag.items), 0)
}

// =============================================================================
// Rule 5: ts/switch-exhaustiveness (X15005)
// =============================================================================

@(test)
test_switch_exhaustiveness_unions_enums_and_guards :: proc(t: ^testing.T) {
	alloc := context.allocator
	rules := _only_rule(.Ts_Switch_Exhaustiveness)

	bad_src := `
type Status = "idle" | "pending" | "failed";
enum Color { Red, Green, Blue }
type Action = { kind: "inc"; n: number } | { kind: "dec"; n: number } | { kind: "reset" };
type Sign = -1 | 0 | 1;

function bad(s: Status, c: Color, a: Action, sign: Sign, flag: boolean) {
	switch (s) {
		case "idle":
			break;
	}
	switch (c) {
		case Color.Red:
		case Color.Green:
			break;
	}
	switch (a.kind) {
		case "inc":
		case "dec":
			break;
	}
	switch (sign) {
		case -1:
		case 0:
			break;
	}
	switch (flag) {
		case true:
			break;
	}
}
`
	bag := _lint_ts(bad_src, &rules, alloc)
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_TS_SWITCH_EXHAUSTIVENESS), 5)

	// Verify exact missing case names appear in diagnostics.
	testing.expect(t, strings.contains(bag.items[0].hint, `"pending"`))
	testing.expect(t, strings.contains(bag.items[0].hint, `"failed"`))
	testing.expect(t, strings.contains(bag.items[1].hint, "Color.Blue"))
	testing.expect(t, strings.contains(bag.items[2].hint, `"reset"`))
	testing.expect(t, strings.contains(bag.items[3].hint, "1"))
	testing.expect(t, strings.contains(bag.items[4].hint, "false"))

	// FP guards: exhaustive switch, default clause, non-finite types (string, number, any, unknown).
	good_src := `
type Status = "idle" | "pending" | "failed";
enum Color { Red, Green, Blue }

function good(s: Status, c: Color, str: string, num: number, anyV: any, unkV: unknown) {
	switch (s) {
		case "idle":
		case "pending":
		case "failed":
			break;
	}
	switch (c) {
		case Color.Red:
			break;
		default:
			break;
	}
	switch (str) {
		case "a":
			break;
	}
	switch (num) {
		case 1:
			break;
	}
	switch (anyV) {
		case 1:
			break;
	}
	switch (unkV) {
		case 1:
			break;
	}
}
`
	gbag := _lint_ts(good_src, &rules, alloc)
	defer diag.bag_destroy(&gbag)
	testing.expect_value(t, len(gbag.items), 0)
}

// =============================================================================
// Rule 6: ts/no-base-to-string (X15006)
// =============================================================================

@(test)
test_no_base_to_string_positive_and_guards :: proc(t: ^testing.T) {
	alloc := context.allocator
	rules := _only_rule(.Ts_No_Base_To_String)

	bad_src := `
class PlainClass { value = 1; }

function bad(obj: { a: number }, pc: PlainClass, mixed: string | { b: number }) {
	const t1 = ` + "`val=${obj}`" + `;
	const t2 = String(obj);
	const t3 = "" + obj;
	const t4 = obj + "";
	const t5 = obj.toString();
	const t6 = ` + "`cls=${pc}`" + `;
	const t7 = ` + "`mix=${mixed}`" + `;
	return [t1, t2, t3, t4, t5, t6, t7];
}
`
	bag := _lint_ts(bad_src, &rules, alloc)
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_TS_NO_BASE_TO_STRING), 7)

	// FP guards: primitives, Date, RegExp, URL, Error, Array, custom toString(), any/unknown/never/T, tagged templates.
	good_src := `
class CustomStr {
	toString(): string { return "custom"; }
}
interface HasToString {
	toString(): string;
}
declare function tag(strings: TemplateStringsArray, ...vals: unknown[]): string;

function good<T>(
	s: string,
	n: number,
	b: boolean,
	bi: bigint,
	d: Date,
	re: RegExp,
	u: URL,
	err: Error,
	arr: number[],
	cs: CustomStr,
	hts: HasToString,
	a: any,
	unk: unknown,
	gen: T,
	plain: { a: number },
) {
	const v1 = ` + "`${s} ${n} ${b} ${bi} ${null} ${undefined}`" + `;
	const v2 = ` + "`${d} ${re} ${u} ${err} ${arr}`" + `;
	const v3 = ` + "`${cs} ${hts} ${a} ${unk} ${gen}`" + `;
	const v4 = String(d) + String(err) + String(cs);
	const v5 = cs.toString() + d.toString() + arr.toString();
	const v6 = tag` + "`id=${plain}`" + `;
	return [v1, v2, v3, v4, v5, v6];
}
`
	gbag := _lint_ts(good_src, &rules, alloc)
	defer diag.bag_destroy(&gbag)
	testing.expect_value(t, len(gbag.items), 0)
}

// =============================================================================
// Rule 7: ts/return-await (X15007)
// =============================================================================

@(test)
test_return_await_and_autofix :: proc(t: ^testing.T) {
	alloc := context.allocator
	rules := _only_rule(.Ts_Return_Await)

	// 1. Redundant `return await` outside try -> Safe fix removes `await `.
	outside_src := `
async function fetchVal(): Promise<number> { return 1; }
async function redundant() {
	return await fetchVal();
}
`
	bag1 := _lint_ts(outside_src, &rules, alloc)
	defer diag.bag_destroy(&bag1)
	testing.expect_value(t, _count_code(&bag1, lint_core.DIAG_X_LINT_TS_RETURN_AWAIT), 1)
	testing.expect_value(t, bag1.items[0].severity, diag.Severity.Warning)
	safety1, has_fix1 := diag.diag_fix_safety(&bag1.items[0])
	testing.expect(t, has_fix1)
	testing.expect_value(t, safety1, diag.Fix_Safety.Safe)

	fixed1, changed1 := _apply_fixes(outside_src, &bag1, .Safe_Only, alloc)
	defer if changed1 {
		delete(fixed1, alloc)
	}
	testing.expect(t, changed1)
	testing.expect(t, strings.contains(fixed1, "return fetchVal();"))

	// 2. Bare `return promise` inside try/catch -> Suggestion fix inserts `await `.
	inside_src := `
async function fetchVal(): Promise<number> { return 1; }
async function skipsCatch() {
	try {
		return fetchVal();
	} catch (e) {
		return 0;
	}
}
`
	bag2 := _lint_ts(inside_src, &rules, alloc)
	defer diag.bag_destroy(&bag2)
	testing.expect_value(t, _count_code(&bag2, lint_core.DIAG_X_LINT_TS_RETURN_AWAIT), 1)
	safety2, has_fix2 := diag.diag_fix_safety(&bag2.items[0])
	testing.expect(t, has_fix2)
	testing.expect_value(t, safety2, diag.Fix_Safety.Suggestion)

	fixed2, changed2 := _apply_fixes(inside_src, &bag2, .Include_Suggestions, alloc)
	defer if changed2 {
		delete(fixed2, alloc)
	}
	testing.expect(t, changed2)
	testing.expect(t, strings.contains(fixed2, "return await fetchVal();"))

	// 3. Valid patterns: `return await` inside try/catch & try/finally, bare `return` outside try, non-promise inside try.
	good_src := `
async function fetchVal(): Promise<number> { return 1; }
async function validTryCatch() {
	try {
		return await fetchVal();
	} catch (e) {
		return 0;
	}
}
async function validTryFinally() {
	try {
		return await fetchVal();
	} finally {
		void 0;
	}
}
async function validOutside() {
	return fetchVal();
}
async function validSyncInTry() {
	try {
		return 42;
	} catch (e) {
		return 0;
	}
}
`
	gbag := _lint_ts(good_src, &rules, alloc)
	defer diag.bag_destroy(&gbag)
	testing.expect_value(t, len(gbag.items), 0)
}

// =============================================================================
// Rule 8: ts/no-unnecessary-type-assertion (X15008)
// =============================================================================

@(test)
test_no_unnecessary_type_assertion_and_autofix :: proc(t: ^testing.T) {
	alloc := context.allocator
	rules := _only_rule(.Ts_No_Unnecessary_Type_Assertion)

	bad_src := `
function bad(s: string, n: number) {
	const a = s!;
	const b = s as string;
	const c = <number>n;
	return [a, b, c];
}
`
	bag := _lint_ts(bad_src, &rules, alloc)
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_TS_NO_UNNECESSARY_TYPE_ASSERTION), 3)

	fixed, changed := _apply_fixes(bad_src, &bag, .Safe_Only, alloc)
	defer if changed {
		delete(fixed, alloc)
	}
	testing.expect(t, changed)
	testing.expect(t, strings.contains(fixed, "const a = s;"))
	testing.expect(t, strings.contains(fixed, "const b = s;"))
	testing.expect(t, strings.contains(fixed, "const c = n;"))

	// FP guards: `as const`, `as unknown`, `as any`, narrowing union, literal widening, necessary `!`, `any!`/`unknown!`.
	good_src := `
function good(u: string | number, maybe: string | undefined, a: any, unk: unknown) {
	const c1 = { x: 1 } as const;
	const c2 = u as unknown;
	const c3 = u as any;
	const c4 = u as string;
	const c5 = "hello" as string;
	let c6 = "hello" as "hello";
	const c7 = maybe!;
	const c8 = a!;
	const c9 = unk!;
	return [c1, c2, c3, c4, c5, c6, c7, c8, c9];
}
`
	gbag := _lint_ts(good_src, &rules, alloc)
	defer diag.bag_destroy(&gbag)
	testing.expect_value(t, len(gbag.items), 0)
}

// =============================================================================
// Multi-File TypeScript Program Test + .d.ts / node_modules Skip
// =============================================================================

@(test)
test_multifile_ts_program_floating_promise :: proc(t: ^testing.T) {
	alloc := context.allocator
	files := [3]program.Memory_File{
		{
			path    = "/project/api.ts",
			content = `export async function fetchUser(id: number): Promise<{ name: string }> { return { name: "Ada" }; }`,
		},
		{
			path    = "/project/main.ts",
			content = `import { fetchUser } from "./api";
function run() {
	fetchUser(1);
}
`,
		},
		{
			path    = "/project/node_modules/pkg/index.ts",
			content = `async function internal(): Promise<void> {}
internal();
`,
		},
	}
	roots := [2]string{"/project/main.ts", "/project/node_modules/pkg/index.ts"}

	cfg := program.default_load_config()
	cfg.base_dir = "/project"
	prog, _ := program.program_load_memory(files[:], roots[:], cfg, alloc)
	testing.expect(t, prog != nil)
	if prog == nil {
		return
	}
	defer program.program_destroy(prog)

	rules := lint_core.default_rule_config()
	bag: diag.Diag_Bag
	_ = diag.bag_init(&bag, diag.Bag_Options{unlimited = true}, alloc)
	defer diag.bag_destroy(&bag)

	lint_checked_program(prog, Type_Aware_Options{rules = &rules}, &bag, nil, alloc)

	// Exactly 1 floating promise from `/project/main.ts`; `node_modules` file MUST be skipped!
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_TS_NO_FLOATING_PROMISES), 1)
	testing.expect_value(t, len(bag.items), 1)

	main_meta, ok := program.program_file_by_path(prog, "/project/main.ts")
	testing.expect(t, ok && main_meta != nil)
	if ok && main_meta != nil {
		testing.expect_value(t, bag.items[0].source_id, main_meta.sf.id)
		sp := bag.items[0].span
		testing.expect_value(t, main_meta.sf.text[sp.start:sp.end], "fetchUser(1)")
	}
}

// =============================================================================
// Svelte 5 Host-Span Remapping Test
// =============================================================================

@(test)
test_svelte5_type_aware_span_mapping :: proc(t: ^testing.T) {
	alloc := context.allocator
	svelte_src := `<script lang="ts">
async function saveItem(): Promise<void> {}
const label: string = "ready";
saveItem();
const clean = label!;
</script>

<p>{clean}</p>
`
	files := [1]program.Memory_File{
		{path = "/app/Widget.svelte", content = svelte_src},
	}
	roots := [1]string{"/app/Widget.svelte"}

	pre_ctx := svelte_check.Svelte_Preprocess_Context{
		check_svelte_runes = true,
		check_unused_css   = false,
		scratch_alloc      = alloc,
	}
	hooks := [1]program.Preprocess_Hook{svelte_check.svelte_preprocess_hook(&pre_ctx)}
	exts := [1]string{".svelte"}

	cfg := program.default_load_config()
	cfg.base_dir = "/app"
	cfg.extra_source_extensions = exts[:]
	cfg.preprocessors = hooks[:]

	prog, _ := program.program_load_memory(files[:], roots[:], cfg, alloc)
	testing.expect(t, prog != nil)
	if prog == nil {
		return
	}
	defer program.program_destroy(prog)

	rules := lint_core.default_rule_config()
	bag: diag.Diag_Bag
	_ = diag.bag_init(&bag, diag.Bag_Options{unlimited = true}, alloc)
	defer diag.bag_destroy(&bag)

	lint_checked_program(prog, Type_Aware_Options{rules = &rules}, &bag, nil, alloc)

	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_TS_NO_FLOATING_PROMISES), 1)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_TS_NO_UNNECESSARY_TYPE_ASSERTION), 1)

	// Verify spans slice the EXACT original `.svelte` source text!
	found_floating := false
	found_assert := false
	for d in bag.items {
		testing.expect(t, int(d.span.end) <= len(svelte_src))
		slice_text := svelte_src[d.span.start:d.span.end]
		if d.code == lint_core.DIAG_X_LINT_TS_NO_FLOATING_PROMISES {
			testing.expect_value(t, slice_text, "saveItem()")
			found_floating = true
		} else if d.code == lint_core.DIAG_X_LINT_TS_NO_UNNECESSARY_TYPE_ASSERTION {
			testing.expect_value(t, slice_text, "label!")
			found_assert = true
		}
	}
	testing.expect(t, found_floating)
	testing.expect(t, found_assert)
}

// =============================================================================
// Astro Host-Span Remapping Test
// =============================================================================

@(test)
test_astro_type_aware_span_mapping :: proc(t: ^testing.T) {
	alloc := context.allocator
	astro_src := `---
async function loadItems(): Promise<string[]> { return []; }
const user: { name: string } = { name: "Ada" };
loadItems();
const msg = ` + "`Hello ${user}`" + `;
---
<h1>{msg}</h1>
`
	files := [1]program.Memory_File{
		{path = "/site/Page.astro", content = astro_src},
	}
	roots := [1]string{"/site/Page.astro"}

	pre_ctx := astro_check.Astro_Preprocess_Context{
		check_astro_directives = true,
		check_unused_css       = false,
		scratch_alloc          = alloc,
	}
	hooks := [1]program.Preprocess_Hook{astro_check.astro_preprocess_hook(&pre_ctx)}
	exts := [1]string{".astro"}

	cfg := program.default_load_config()
	cfg.base_dir = "/site"
	cfg.extra_source_extensions = exts[:]
	cfg.preprocessors = hooks[:]

	prog, _ := program.program_load_memory(files[:], roots[:], cfg, alloc)
	testing.expect(t, prog != nil)
	if prog == nil {
		return
	}
	defer program.program_destroy(prog)

	rules := lint_core.default_rule_config()
	bag: diag.Diag_Bag
	_ = diag.bag_init(&bag, diag.Bag_Options{unlimited = true}, alloc)
	defer diag.bag_destroy(&bag)

	lint_checked_program(prog, Type_Aware_Options{rules = &rules}, &bag, nil, alloc)

	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_TS_NO_FLOATING_PROMISES), 1)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_TS_NO_BASE_TO_STRING), 1)

	found_floating := false
	found_base_str := false
	for d in bag.items {
		testing.expect(t, int(d.span.end) <= len(astro_src))
		slice_text := astro_src[d.span.start:d.span.end]
		if d.code == lint_core.DIAG_X_LINT_TS_NO_FLOATING_PROMISES {
			testing.expect_value(t, slice_text, "loadItems()")
			found_floating = true
		} else if d.code == lint_core.DIAG_X_LINT_TS_NO_BASE_TO_STRING {
			testing.expect_value(t, slice_text, "user")
			found_base_str = true
		}
	}
	testing.expect(t, found_floating)
	testing.expect(t, found_base_str)
}

// =============================================================================
// P11 Scratch Arena Reuse, Rule Config Off, & Zero-Leak Stress Test
// =============================================================================

@(test)
test_scratch_arena_reuse_and_rule_toggle :: proc(t: ^testing.T) {
	alloc := context.allocator
	scratch: arena.Arena
	err := arena.init(&scratch, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 1 * mem.Megabyte,
	})
	testing.expect(t, err == nil)
	defer arena.destroy(&scratch)

	src := `
async function ping(): Promise<void> {}
function go(s: string) {
	ping();
	const x = s!;
	return x;
}
`
	rules := lint_core.default_rule_config()
	for _ in 0 ..< 3 {
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, diag.Bag_Options{unlimited = true}, alloc)
		lint_single_ts_source(src, "/reuse.ts", Type_Aware_Options{rules = &rules}, &bag, &scratch, alloc)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_TS_NO_FLOATING_PROMISES), 1)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_TS_NO_UNNECESSARY_TYPE_ASSERTION), 1)
		diag.bag_destroy(&bag)
		arena.reset(&scratch)
	}

	// All ts/* rules turned off -> immediate O(1) early exit, 0 diagnostics.
	off_rules: lint_core.Rule_Config
	off_bag: diag.Diag_Bag
	_ = diag.bag_init(&off_bag, diag.Bag_Options{unlimited = true}, alloc)
	defer diag.bag_destroy(&off_bag)
	lint_single_ts_source(src, "/off.ts", Type_Aware_Options{rules = &off_rules}, &off_bag, &scratch, alloc)
	testing.expect_value(t, len(off_bag.items), 0)
}

// =============================================================================
// Red-Team Corpus Regression Tests
// =============================================================================

@(test)
test_redteam_base_to_string_narrowed_unknown :: proc(t: ^testing.T) {
	alloc := context.allocator
	rules := _only_rule(.Ts_No_Base_To_String)

	// Narrowed `unknown` (`{}` / TYPE_EMPTY_OBJECT) can hold primitives (string/number/boolean)
	// and must NOT be flagged as `[object Object]`.
	clean := `
function normalizeSpecs(specs: unknown): string[] | undefined {
	if (specs === undefined || specs === null) {
		return undefined;
	}
	return [String(specs)];
}
`
	bag := _lint_ts(clean, &rules, alloc)
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_TS_NO_BASE_TO_STRING), 0)
}

@(test)
test_redteam_unnecessary_assertion_record_and_unresolved_and_indexed :: proc(t: ^testing.T) {
	alloc := context.allocator
	rules := _only_rule(.Ts_No_Unnecessary_Type_Assertion)

	// 1. Narrowed `{}` cast to `Record<string, unknown>` is required for element indexing.
	// 2. `any[] as Unresolved[]` (where Unresolved resolves to error) must NOT be flagged.
	// 3. `arr[0]!` without `noUncheckedIndexedAccess` must NOT be flagged.
	clean := `
import type { ExternalPlugin } from "./nonexistent";

function safe(imports: unknown, plugins: unknown, arr: string[]) {
	if (!imports || typeof imports !== "object") {
		return undefined;
	}
	const target: unknown = (imports as Record<string, unknown>)["#lib"];
	const list = Array.isArray(plugins) ? (plugins as ExternalPlugin[]) : [];
	const first = arr[0]!;
	return [target, list, first];
}
`
	bag := _lint_ts(clean, &rules, alloc)
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_TS_NO_UNNECESSARY_TYPE_ASSERTION), 0)

	// Token-pasting guard on `return<number>n;` -> `return n;` (never `returnn;`).
	paste_src := "function f(n: number) { return<number>n; }\n"
	pbag := _lint_ts(paste_src, &rules, alloc)
	defer diag.bag_destroy(&pbag)
	testing.expect_value(t, _count_code(&pbag, lint_core.DIAG_X_LINT_TS_NO_UNNECESSARY_TYPE_ASSERTION), 1)
	fixed, changed := _apply_fixes(paste_src, &pbag, .Safe_Only, alloc)
	defer if changed {
		delete(fixed, alloc)
	}
	testing.expect(t, changed)
	testing.expect_value(t, fixed, "function f(n: number) { return n; }\n")
}

@(test)
test_redteam_unnecessary_condition_closures_chained_index_and_dedup :: proc(t: ^testing.T) {
	alloc := context.allocator
	rules := _only_rule(.Ts_No_Unnecessary_Condition)

	// 1. Closure-mutated `let` boolean, numeric bitmask, and nullable object must NOT false-positive.
	// 2. Chained indexed accesses `m[1] ?? m[2] ?? m[3] ?? ""` must NOT false-positive without noUncheckedIndexedAccess.
	clean := `
function run(items: number[], m: string[]) {
	let hasProblem = false;
	let mask = 0;
	let found: { id: number } | undefined = undefined;
	items.forEach((n) => {
		if (n > 0) {
			hasProblem = true;
			mask |= 1;
			found = { id: n };
		}
	});
	if (hasProblem) {
		void mask;
	}
	if (mask) {
		void found?.id;
	}
	if (found) {
		void (found ?? { id: 0 });
	}
	const lang = (m[1] ?? m[2] ?? m[3] ?? "").toLowerCase();
	return lang;
}
`
	bag := _lint_ts(clean, &rules, alloc)
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_TS_NO_UNNECESSARY_CONDITION), 0)

	// 3. `if (alwaysFalse && cond)` must emit ONLY 1 diagnostic (not 2 cascading duplicates!).
	//    Unmutated `let neverChanged = false; if (neverChanged)` must STILL be flagged!
	dedup_src := `
function dedup(cond: boolean) {
	let neverChanged = false;
	if (neverChanged && cond) {
		return 1;
	}
	return 0;
}
`
	dbag := _lint_ts(dedup_src, &rules, alloc)
	defer diag.bag_destroy(&dbag)
	testing.expect_value(t, _count_code(&dbag, lint_core.DIAG_X_LINT_TS_NO_UNNECESSARY_CONDITION), 1)
}

@(test)
test_redteam_type_aware_registry_fixable_metadata :: proc(t: ^testing.T) {
	testing.expect_value(t, lint_core.ALL_RULES[.Ts_No_Floating_Promises].fixable, lint_core.Fix_Capability.Suggestion)
	testing.expect_value(t, lint_core.ALL_RULES[.Ts_Await_Thenable].fixable, lint_core.Fix_Capability.Suggestion)
	testing.expect_value(t, lint_core.ALL_RULES[.Ts_Return_Await].fixable, lint_core.Fix_Capability.Safe)
	testing.expect_value(t, lint_core.ALL_RULES[.Ts_No_Unnecessary_Type_Assertion].fixable, lint_core.Fix_Capability.Safe)
	testing.expect_value(t, lint_core.ALL_RULES[.Ts_No_Misused_Promises].fixable, lint_core.Fix_Capability.None)
	testing.expect_value(t, lint_core.ALL_RULES[.Ts_No_Unnecessary_Condition].fixable, lint_core.Fix_Capability.None)
	testing.expect_value(t, lint_core.ALL_RULES[.Ts_Switch_Exhaustiveness].fixable, lint_core.Fix_Capability.None)
	testing.expect_value(t, lint_core.ALL_RULES[.Ts_No_Base_To_String].fixable, lint_core.Fix_Capability.None)
}

@(test)
test_unnecessary_condition_dedup_with_no_constant_condition :: proc(t: ^testing.T) {
	alloc := context.allocator

	src := `
function testLiteralsAndTyped(obj: { a: number }) {
	if (true) {}
	if (false) {}
	if (!true) {}
	if (0) {}
	if ("hi") {}
	if (null) {}
	if (undefined) {}
	if (obj) {}
}
`

	// 1. When `no-constant-condition` is enabled (default), trivial literals skip duplicate X15004,
	//    while typed non-literal `if (obj)` STILL emits X15004!
	both_rules := lint_core.default_rule_config()
	bag_both := _lint_ts(src, &both_rules, alloc)
	defer diag.bag_destroy(&bag_both)
	testing.expect_value(t, _count_code(&bag_both, lint_core.DIAG_X_LINT_TS_NO_UNNECESSARY_CONDITION), 1)

	// 2. When `no-constant-condition` is disabled (.Off), `ts/no-unnecessary-condition` fires on
	//    `true`, `false`, `!true`, `0`, `"hi"`, `null`, `undefined`, and `obj` (8 diagnostics).
	only_unnecessary := _only_rule(.Ts_No_Unnecessary_Condition)
	bag_only := _lint_ts(src, &only_unnecessary, alloc)
	defer diag.bag_destroy(&bag_only)
	testing.expect_value(t, _count_code(&bag_only, lint_core.DIAG_X_LINT_TS_NO_UNNECESSARY_CONDITION), 8)
}

// =============================================================================
// Systemic Autofix Precedence, 1-Pass Convergence, Strict Span Map, & Safety Tests
// =============================================================================

@(private = "file")
_expect_ts_parses_cleanly :: proc(t: ^testing.T, src: string, label: string, alloc: mem.Allocator) {
	ar: arena.Arena
	_ = arena.init(&ar, arena.Arena_Options{mode = .Growing_VM, reserve_size = 256 * mem.Kilobyte})
	defer arena.destroy(&ar)

	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "/roundtrip.ts", src, source.descriptor_ts(.Module))
	testing.expect(t, sf_err == nil, label)
	if sf_err != nil {
		return
	}
	pbag: diag.Diag_Bag
	_ = diag.bag_init(&pbag, diag.Bag_Options{unlimited = true}, alloc)
	defer diag.bag_destroy(&pbag)

	_ = parser.parse(&ar, &sf, &pbag)
	testing.expect_value(t, len(pbag.items), 0)
}

@(private = "file")
_expect_1pass_fix :: proc(
	t: ^testing.T,
	src: string,
	rules: ^lint_core.Rule_Config,
	mode: lint_core.Fix_Mode,
	expected_snippets: []string,
	label: string,
	alloc: mem.Allocator,
) {
	bag1 := _lint_ts(src, rules, alloc)
	defer diag.bag_destroy(&bag1)
	testing.expect(t, len(bag1.items) > 0, label)

	fixed, changed := _apply_fixes(src, &bag1, mode, alloc)
	defer if changed {
		delete(fixed, alloc)
	}
	testing.expect(t, changed, label)

	_expect_ts_parses_cleanly(t, fixed, label, alloc)
	for snippet in expected_snippets {
		testing.expect(t, strings.contains(fixed, snippet), label)
	}

	// Re-lint fixed output: MUST converge in 1 pass with 0 remaining diagnostics!
	bag2 := _lint_ts(fixed, rules, alloc)
	defer diag.bag_destroy(&bag2)
	testing.expect_value(t, len(bag2.items), 0)
}

@(test)
test_autofix_precedence_wrapping_and_1pass_convergence :: proc(t: ^testing.T) {
	alloc := context.allocator

	// 1. ts/no-floating-promises in sync functions: `void (...)` wrapping for lower-precedence exprs.
	{
		rules := _only_rule(.Ts_No_Floating_Promises)
		sync_src := `
async function fetchA(): Promise<string> { return "a"; }
async function fetchB(): Promise<string> { return "b"; }
function syncCaller(ready: boolean, maybe: Promise<string> | undefined, val: unknown) {
	ready && fetchA();
	maybe || fetchA();
	maybe ?? fetchA();
	ready ? fetchA() : fetchB();
	1, ready && fetchA();
	(ready && fetchA());
	val as Promise<string>;
}
`
		// Verify 2-edit multi-fix ordering invariant on every wrapped expression.
		check_bag := _lint_ts(sync_src, &rules, alloc)
		defer diag.bag_destroy(&check_bag)
		testing.expect_value(t, _count_code(&check_bag, lint_core.DIAG_X_LINT_TS_NO_FLOATING_PROMISES), 7)
		for &d in check_bag.items {
			edits := diag.diag_fix_edits(&d)
			testing.expect(t, len(edits) >= 1)
			for i in 1 ..< len(edits) {
				testing.expect(t, edits[i - 1].span.end <= edits[i].span.start)
			}
		}

		expected := [?]string{
			"void (ready && fetchA());",
			"void (maybe || fetchA());",
			"void (maybe ?? fetchA());",
			"void (ready ? fetchA() : fetchB());",
			"1, void (ready && fetchA());",
			"\tvoid (ready && fetchA());",
			"void (val as Promise<string>);",
		}
		_expect_1pass_fix(t, sync_src, &rules, .Include_Suggestions, expected[:], "sync floating promises precedence", alloc)
	}

	// 2. ts/no-floating-promises in async functions: `await (...)` wrapping & 1-pass convergence (no `await await`).
	{
		rules := _only_rule(.Ts_No_Floating_Promises)
		async_src := `
async function fetchA(): Promise<string> { return "a"; }
async function fetchB(): Promise<string> { return "b"; }
async function asyncCaller(ready: boolean, maybe: Promise<string> | undefined) {
	ready && fetchA();
	maybe || fetchA();
	maybe ?? fetchA();
	ready ? fetchA() : fetchB();
	1, ready && fetchA();
	(ready && fetchA());
}
`
		expected := [?]string{
			"await (ready && fetchA());",
			"await (maybe || fetchA());",
			"await (maybe ?? fetchA());",
			"await (ready ? fetchA() : fetchB());",
			"1, await (ready && fetchA());",
		}
		_expect_1pass_fix(t, async_src, &rules, .Include_Suggestions, expected[:], "async floating promises precedence", alloc)
	}

	// 3. ts/return-await inside `try`: `return await (...)` wrapping for &&, ||, ??, ?:, assignment, sequence, and minified return(p).
	{
		rules := _only_rule(.Ts_Return_Await)
		try_src := `
async function fetchA(): Promise<string> { return "a"; }
async function fetchB(): Promise<string> { return "b"; }
function touch(): void {}

async function inTryLogicalAnd(ready: boolean) {
	try {
		return ready && fetchA();
	} catch {
		return false;
	}
}
async function inTryLogicalOr(maybe: Promise<string> | undefined) {
	try {
		return maybe || fetchA();
	} catch {
		return "";
	}
}
async function inTryNullish(maybe: Promise<string> | undefined) {
	try {
		return maybe ?? fetchA();
	} catch {
		return "";
	}
}
async function inTryConditional(ready: boolean) {
	try {
		return ready ? fetchA() : fetchB();
	} catch {
		return "";
	}
}
async function inTryAssignment() {
	let p: Promise<string>;
	try {
		return p = fetchA();
	} catch {
		return "";
	}
}
async function inTrySequence() {
	try {
		return touch(), fetchA();
	} catch {
		return "";
	}
}
async function inTryAlreadyParen(ready: boolean) {
	try {
		return (ready && fetchA());
	} catch {
		return false;
	}
}
async function inTryMinifiedParen() {
	try {
		return(fetchA());
	} catch {
		return "";
	}
}
`
		expected := [?]string{
			"return await (ready && fetchA());",
			"return await (maybe || fetchA());",
			"return await (maybe ?? fetchA());",
			"return await (ready ? fetchA() : fetchB());",
			"return await (p = fetchA());",
			"return await (touch(), fetchA());",
			"return await (ready && fetchA());",
			"return await (fetchA());",
		}
		_expect_1pass_fix(t, try_src, &rules, .Include_Suggestions, expected[:], "return-await try precedence", alloc)
	}
}

@(test)
test_strict_1to1_span_remapping_svelte_and_astro :: proc(t: ^testing.T) {
	alloc := context.allocator

	// --- Svelte Span_Map unit tests ---
	{
		entries := [?]svelte_check.Span_Map_Entry{
			// [10, 30) -> [50, 55): NON-1:1 entry (gen_len=20, orig_len=5).
			{gen_start = 10, gen_end = 30, orig_start = 50, orig_end = 55},
			// [40, 45) -> [100, 105) and [50, 55) -> [115, 120): two 1:1 entries with synthetic glue [45, 50).
			{gen_start = 40, gen_end = 45, orig_start = 100, orig_end = 105},
			{gen_start = 50, gen_end = 55, orig_start = 115, orig_end = 120},
			// [60, 70) -> [200, 210) and [70, 80) -> [300, 310): adjacent 1:1 entries mapping to disjoint orig spans.
			{gen_start = 60, gen_end = 70, orig_start = 200, orig_end = 210},
			{gen_start = 70, gen_end = 80, orig_start = 300, orig_end = 310},
			// [100, 140) -> [400, 440): genuine verbatim 1:1 script block (with an ignored sub-range [130, 136)).
			{gen_start = 100, gen_end = 140, orig_start = 400, orig_end = 440},
		}
		ignores := [?]svelte_check.Ignore_Range{
			{gen_start = 130, gen_end = 136},
		}
		sm := svelte_check.Span_Map{
			entries       = entries[:],
			ignore_ranges = ignores[:],
		}

		// (a) Non-1:1 entry where edit_len == orig_len (5 == 5): MUST REJECT!
		_, ok_a := _remap_fix_edit_svelte(&sm, diag.Fix_Edit{span = sp.from_bounds(10, 15), replacement = "x"})
		testing.expect(t, !ok_a, "svelte: non-1:1 entry with edit_len == orig_len must be rejected")

		// (b) Synthetic-glue overlap spanning 2 entries where orig_span_len == edit_len (20 == 20): MUST REJECT!
		_, ok_b := _remap_fix_edit_svelte(&sm, diag.Fix_Edit{span = sp.from_bounds(35, 55), replacement = "x"})
		testing.expect(t, !ok_b, "svelte: synthetic-glue multi-entry overlap must be rejected")

		// (c) Edit crossing entry boundary [65, 75): MUST REJECT!
		_, ok_c := _remap_fix_edit_svelte(&sm, diag.Fix_Edit{span = sp.from_bounds(65, 75), replacement = "x"})
		testing.expect(t, !ok_c, "svelte: edit crossing entry boundary must be rejected")

		// (d) Ignored span (both fully contained [130, 134) and partially overlapping [125, 132)): MUST REJECT!
		_, ok_d1 := _remap_fix_edit_svelte(&sm, diag.Fix_Edit{span = sp.from_bounds(130, 134), replacement = ""})
		testing.expect(t, !ok_d1, "svelte: ignored span must be rejected")
		_, ok_d2 := _remap_fix_edit_svelte(&sm, diag.Fix_Edit{span = sp.from_bounds(125, 132), replacement = ""})
		testing.expect(t, !ok_d2, "svelte: span overlapping ignore range must be rejected")

		// (e) Genuine 1:1 verbatim script edit [105, 112) -> [405, 412): MUST SUCCEED accurately!
		mapped_e, ok_e := _remap_fix_edit_svelte(&sm, diag.Fix_Edit{span = sp.from_bounds(105, 112), replacement = "void "})
		testing.expect(t, ok_e, "svelte: genuine 1:1 verbatim edit must succeed")
		testing.expect_value(t, mapped_e.span, sp.from_bounds(405, 412))
		testing.expect_value(t, mapped_e.replacement, "void ")

		// (f) Atomic multi-edit validation: reject entire group if ANY edit fails or violates host ordering.
		bad_multi_fail := [2]diag.Fix_Edit{
			{span = sp.empty_at(105), replacement = "await ("},
			{span = sp.empty_at(132), replacement = ")"}, // inside ignore range!
		}
		out_buf: [2]diag.Fix_Edit
		testing.expect(t, !_remap_fix_edits_svelte(&sm, bad_multi_fail[:], out_buf[:]), "svelte: partial failure must drop entire multi-edit")

		// Out-of-order host coordinates: gen [40, 40) -> orig 100, gen [60, 60) -> orig 200 vs reversed entries:
		rev_entries := [?]svelte_check.Span_Map_Entry{
			{gen_start = 10, gen_end = 20, orig_start = 200, orig_end = 210},
			{gen_start = 30, gen_end = 40, orig_start = 100, orig_end = 110},
		}
		rev_sm := svelte_check.Span_Map{entries = rev_entries[:]}
		bad_order := [2]diag.Fix_Edit{
			{span = sp.empty_at(12), replacement = "await ("},
			{span = sp.empty_at(32), replacement = ")"},
		}
		testing.expect(t, !_remap_fix_edits_svelte(&rev_sm, bad_order[:], out_buf[:]), "svelte: host-order inversion must drop entire multi-edit")

		// Valid multi-edit inside genuine 1:1 script block [105, 120) -> [405, 420).
		good_multi := [2]diag.Fix_Edit{
			{span = sp.empty_at(105), replacement = "await ("},
			{span = sp.empty_at(120), replacement = ")"},
		}
		testing.expect(t, _remap_fix_edits_svelte(&sm, good_multi[:], out_buf[:]), "svelte: valid 1:1 multi-edit must succeed")
		testing.expect_value(t, out_buf[0].span, sp.empty_at(405))
		testing.expect_value(t, out_buf[1].span, sp.empty_at(420))
	}

	// --- Astro Span_Map unit tests ---
	{
		entries := [?]astro_check.Span_Map_Entry{
			{gen_start = 10, gen_end = 30, orig_start = 50, orig_end = 55},
			{gen_start = 40, gen_end = 45, orig_start = 100, orig_end = 105},
			{gen_start = 50, gen_end = 55, orig_start = 115, orig_end = 120},
			{gen_start = 60, gen_end = 70, orig_start = 200, orig_end = 210},
			{gen_start = 70, gen_end = 80, orig_start = 300, orig_end = 310},
			{gen_start = 100, gen_end = 140, orig_start = 400, orig_end = 440},
		}
		ignores := [?]astro_check.Ignore_Range{
			{gen_start = 130, gen_end = 136},
		}
		sm := astro_check.Span_Map{
			entries       = entries[:],
			ignore_ranges = ignores[:],
		}

		_, ok_a := _remap_fix_edit_astro(&sm, diag.Fix_Edit{span = sp.from_bounds(10, 15), replacement = "x"})
		testing.expect(t, !ok_a, "astro: non-1:1 entry with edit_len == orig_len must be rejected")

		_, ok_b := _remap_fix_edit_astro(&sm, diag.Fix_Edit{span = sp.from_bounds(35, 55), replacement = "x"})
		testing.expect(t, !ok_b, "astro: synthetic-glue multi-entry overlap must be rejected")

		_, ok_c := _remap_fix_edit_astro(&sm, diag.Fix_Edit{span = sp.from_bounds(65, 75), replacement = "x"})
		testing.expect(t, !ok_c, "astro: edit crossing entry boundary must be rejected")

		_, ok_d := _remap_fix_edit_astro(&sm, diag.Fix_Edit{span = sp.from_bounds(130, 134), replacement = ""})
		testing.expect(t, !ok_d, "astro: ignored span must be rejected")

		mapped_e, ok_e := _remap_fix_edit_astro(&sm, diag.Fix_Edit{span = sp.from_bounds(105, 112), replacement = "void "})
		testing.expect(t, ok_e, "astro: genuine 1:1 verbatim edit must succeed")
		testing.expect_value(t, mapped_e.span, sp.from_bounds(405, 412))

		out_buf: [2]diag.Fix_Edit
		good_multi := [2]diag.Fix_Edit{
			{span = sp.empty_at(105), replacement = "void ("},
			{span = sp.empty_at(120), replacement = ")"},
		}
		testing.expect(t, _remap_fix_edits_astro(&sm, good_multi[:], out_buf[:]), "astro: valid 1:1 multi-edit must succeed")
		testing.expect_value(t, out_buf[0].span, sp.empty_at(405))
		testing.expect_value(t, out_buf[1].span, sp.empty_at(420))
	}

	// --- End-to-end Svelte 5 multi-edit autofix test (`ready && saveItem()` -> `void (ready && saveItem())`) ---
	{
		svelte_src := `<script lang="ts">
async function saveItem(): Promise<void> {}
const ready = true;
ready && saveItem();
</script>
<p>ok</p>
`
		files := [1]program.Memory_File{{path = "/app/Wrap.svelte", content = svelte_src}}
		roots := [1]string{"/app/Wrap.svelte"}
		pre_ctx := svelte_check.Svelte_Preprocess_Context{
			check_svelte_runes = true,
			check_unused_css   = false,
			scratch_alloc      = alloc,
		}
		hooks := [1]program.Preprocess_Hook{svelte_check.svelte_preprocess_hook(&pre_ctx)}
		exts := [1]string{".svelte"}

		cfg := program.default_load_config()
		cfg.base_dir = "/app"
		cfg.extra_source_extensions = exts[:]
		cfg.preprocessors = hooks[:]

		prog, _ := program.program_load_memory(files[:], roots[:], cfg, alloc)
		testing.expect(t, prog != nil)
		if prog != nil {
			defer program.program_destroy(prog)
			rules := _only_rule(.Ts_No_Floating_Promises)
			bag: diag.Diag_Bag
			_ = diag.bag_init(&bag, diag.Bag_Options{unlimited = true}, alloc)
			defer diag.bag_destroy(&bag)

			lint_checked_program(prog, Type_Aware_Options{rules = &rules}, &bag, nil, alloc)
			testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_TS_NO_FLOATING_PROMISES), 1)
			fixed, changed := _apply_fixes(svelte_src, &bag, .Include_Suggestions, alloc)
			defer if changed {
				delete(fixed, alloc)
			}
			testing.expect(t, changed)
			testing.expect(t, strings.contains(fixed, "void (ready && saveItem());"))
		}
	}
}

@(test)
test_token_fusion_and_comment_preservation_autofixes :: proc(t: ^testing.T) {
	alloc := context.allocator

	// Direct unit checks on `_needs_space_between`.
	testing.expect(t, _needs_space_between('n', 'n'))
	testing.expect(t, _needs_space_between('+', '+'))
	testing.expect(t, _needs_space_between('-', '-'))
	testing.expect(t, _needs_space_between('/', '/'))
	testing.expect(t, _needs_space_between('/', '*'))
	testing.expect(t, _needs_space_between('<', '!'))
	testing.expect(t, !_needs_space_between(' ', 'a'))
	testing.expect(t, !_needs_space_between('(', '-'))
	testing.expect(t, !_needs_space_between('+', '-'))

	// 1. Operator & word token fusion in `ts/no-unnecessary-type-assertion`.
	{
		rules := _only_rule(.Ts_No_Unnecessary_Type_Assertion)
		src := `function f(a: number, x: number, s: string, obj: Record<string, number>) {
	const v1 = a-<number>-x;
	const v2 = a+<number>+x;
	const v3 = s!in obj;
	if (v3) { return<number>v1 + v2; }
	return 0;
}
`
		expected := [?]string{
			"const v1 = a- -x;",
			"const v2 = a+ +x;",
			"const v3 = s in obj;",
			"return v1 + v2;",
		}
		_expect_1pass_fix(t, src, &rules, .Safe_Only, expected[:], "type-assertion token fusion", alloc)
	}

	// 2. Operator fusion in `ts/await-thenable`: `a-await-b` -> `a- -b`, `a+await+b` -> `a+ +b`, `a/await/foo/.source.length` -> `a/ /foo/.source.length`.
	{
		rules := _only_rule(.Ts_Await_Thenable)
		src := `async function f(a: number, b: number) {
	const v1 = a-await-b;
	const v2 = a+await+b;
	const v3 = a/await/foo/.source.length;
	return v1 + v2 + v3;
}
`
		expected := [?]string{
			"const v1 = a- -b;",
			"const v2 = a+ +b;",
			"const v3 = a/ /foo/.source.length;",
		}
		_expect_1pass_fix(t, src, &rules, .Include_Suggestions, expected[:], "await-thenable operator fusion", alloc)
	}

	// 3. Comment eating guards: diagnostic MUST still fire, but autofix MUST be skipped!
	{
		rules := _only_rule(.Ts_Return_Await)
		src := `
async function getP(): Promise<number> { return 1; }
async function keepBlockComment() {
	return await /* keep */ getP();
}
async function keepLineComment() {
	return await // keep
		getP();
}
`
		bag := _lint_ts(src, &rules, alloc)
		defer diag.bag_destroy(&bag)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_TS_RETURN_AWAIT), 2)
		for &d in bag.items {
			_, has_fix := diag.diag_fix_safety(&d)
			testing.expect(t, !has_fix, "return-await must skip autofix when comment lies inside deleted span")
		}
	}

	{
		rules := _only_rule(.Ts_Await_Thenable)
		src := `
async function keepAwaitComment() {
	return await /* keep */ 42;
}
`
		bag := _lint_ts(src, &rules, alloc)
		defer diag.bag_destroy(&bag)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_TS_AWAIT_THENABLE), 1)
		_, has_fix := diag.diag_fix_safety(&bag.items[0])
		testing.expect(t, !has_fix, "await-thenable must skip autofix when comment lies inside deleted span")
	}

	{
		rules := _only_rule(.Ts_No_Unnecessary_Type_Assertion)
		src := `
function keepAssertComments(x: number) {
	const a = x /* keep */ as number;
	const b = x as /* keep */ number;
	const c = x /* keep */ !;
	const d = <number> /* keep */ x;
	const e = </* keep */ number> x;
	return [a, b, c, d, e];
}
`
		bag := _lint_ts(src, &rules, alloc)
		defer diag.bag_destroy(&bag)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_TS_NO_UNNECESSARY_TYPE_ASSERTION), 5)
		for &d in bag.items {
			_, has_fix := diag.diag_fix_safety(&d)
			testing.expect(t, !has_fix, "no-unnecessary-type-assertion must skip autofix when comment lies inside deleted span")
		}
	}

	// 4. String literal containing `//` inside redundant `as` assertion MUST still autofix (not falsely treated as comment)!
	{
		rules := _only_rule(.Ts_No_Unnecessary_Type_Assertion)
		src := `
type Endpoint = "https://example.com";
function keepUrlFix(u: Endpoint) {
	return u as "https://example.com";
}
`
		expected := [?]string{"return u;"}
		_expect_1pass_fix(t, src, &rules, .Safe_Only, expected[:], "string literal with // in type assertion", alloc)
	}
}

@(test)
test_redteam_blockers_multi_edit_lifetime_and_host_seams :: proc(t: ^testing.T) {
	alloc := context.allocator

	// BLOCKER 1: ASan lifetime verification for both inline (`len(edits) <= 8`) and heap (`len(edits) > 8`) paths
	// in `_emit_rule_diag_multi` (previously suffered block-scoped defer UAF & stack-use-after-scope!).
	{
		rules := _only_rule(.Ts_No_Floating_Promises)
		local_bag: diag.Diag_Bag
		_ = diag.bag_init(&local_bag, diag.Bag_Options{unlimited = true}, alloc)
		local_bag.owns_cloned_strings = true
		defer diag.bag_destroy(&local_bag)

		ctx := _Lint_Ctx{
			rules      = &rules,
			bag        = &local_bag,
			work_alloc = alloc,
		}

		// Inline path (2 edits <= 8).
		inline_edits := [2]diag.Fix_Edit{
			{span = sp.empty_at(0), replacement = "void ("},
			{span = sp.empty_at(10), replacement = ")"},
		}
		_emit_rule_diag_multi(&ctx, .Ts_No_Floating_Promises, sp.from_bounds(0, 10), "exp", "found", "hint", inline_edits[:], .Suggestion)

		// Heap path (10 edits > 8).
		heap_edits: [10]diag.Fix_Edit
		for i in 0 ..< 10 {
			off := u32(i * 4)
			heap_edits[i] = diag.Fix_Edit{span = sp.from_bounds(off, off + 2), replacement = "ok"}
		}
		_emit_rule_diag_multi(&ctx, .Ts_No_Floating_Promises, sp.from_bounds(0, 40), "exp", "found", "hint", heap_edits[:], .Suggestion)

		testing.expect_value(t, len(local_bag.items), 2)
		testing.expect_value(t, len(diag.diag_fix_edits(&local_bag.items[0])), 2)
		testing.expect_value(t, len(diag.diag_fix_edits(&local_bag.items[1])), 10)
		testing.expect_value(t, diag.diag_fix_edits(&local_bag.items[1])[9].span, sp.from_bounds(36, 38))
		testing.expect_value(t, diag.diag_fix_edits(&local_bag.items[1])[9].replacement, "ok")
	}

	// BLOCKER 2: Multi-edit wrap across 2 disjoint 1:1 entries with glue/gap, enclosing span overlapping
	// Ignore_Range, and zero-width seam after a non-1:1 entry MUST ALL be rejected (Svelte & Astro)!
	{
		s_entries := [?]svelte_check.Span_Map_Entry{
			// Two 1:1 entries separated by synthetic glue [20, 30).
			{gen_start = 10, gen_end = 20, orig_start = 100, orig_end = 110},
			{gen_start = 30, gen_end = 40, orig_start = 120, orig_end = 130},
			// Non-1:1 entry [50, 70) -> [200, 205) immediately followed by 1:1 [70, 90) -> [205, 225) with matching orig_end == orig_start!
			{gen_start = 50, gen_end = 70, orig_start = 200, orig_end = 205},
			{gen_start = 70, gen_end = 90, orig_start = 205, orig_end = 225},
			// Single 1:1 entry [100, 150) -> [300, 350) with an Ignore_Range [120, 125) inside it.
			{gen_start = 100, gen_end = 150, orig_start = 300, orig_end = 350},
		}
		s_ignores := [?]svelte_check.Ignore_Range{
			{gen_start = 120, gen_end = 125},
		}
		sm := svelte_check.Span_Map{entries = s_entries[:], ignore_ranges = s_ignores[:]}
		out_buf: [2]diag.Fix_Edit

		// 2a. Multi-edit wrap spanning 2 disjoint 1:1 entries across glue [12, 38): MUST REJECT!
		cross_glue := [2]diag.Fix_Edit{
			{span = sp.empty_at(12), replacement = "void ("},
			{span = sp.empty_at(38), replacement = ")"},
		}
		testing.expect(t, !_remap_fix_edits_svelte(&sm, cross_glue[:], out_buf[:]), "svelte: multi-edit across disjoint 1:1 entries with glue must be rejected")

		// 2b. Multi-edit wrap inside single 1:1 entry whose enclosing span [105, 140) crosses Ignore_Range [120, 125): MUST REJECT!
		cross_ignore := [2]diag.Fix_Edit{
			{span = sp.empty_at(105), replacement = "await ("},
			{span = sp.empty_at(140), replacement = ")"},
		}
		testing.expect(t, !_remap_fix_edits_svelte(&sm, cross_ignore[:], out_buf[:]), "svelte: multi-edit enclosing ignore range must be rejected")

		// 2c. Zero-width edit sitting on seam [70, 70) right after non-1:1 entry [50, 70)->[200, 205): MUST REJECT!
		_, ok_seam := _remap_fix_edit_svelte(&sm, diag.Fix_Edit{span = sp.empty_at(70), replacement = "void "})
		testing.expect(t, !ok_seam, "svelte: zero-width edit on seam after non-1:1 entry must be rejected")
	}

	{
		a_entries := [?]astro_check.Span_Map_Entry{
			{gen_start = 10, gen_end = 20, orig_start = 100, orig_end = 110},
			{gen_start = 30, gen_end = 40, orig_start = 120, orig_end = 130},
			{gen_start = 50, gen_end = 70, orig_start = 200, orig_end = 205},
			{gen_start = 70, gen_end = 90, orig_start = 205, orig_end = 225},
			{gen_start = 100, gen_end = 150, orig_start = 300, orig_end = 350},
		}
		a_ignores := [?]astro_check.Ignore_Range{
			{gen_start = 120, gen_end = 125},
		}
		am := astro_check.Span_Map{entries = a_entries[:], ignore_ranges = a_ignores[:]}
		out_buf: [2]diag.Fix_Edit

		cross_glue := [2]diag.Fix_Edit{
			{span = sp.empty_at(12), replacement = "void ("},
			{span = sp.empty_at(38), replacement = ")"},
		}
		testing.expect(t, !_remap_fix_edits_astro(&am, cross_glue[:], out_buf[:]), "astro: multi-edit across disjoint 1:1 entries with glue must be rejected")

		cross_ignore := [2]diag.Fix_Edit{
			{span = sp.empty_at(105), replacement = "await ("},
			{span = sp.empty_at(140), replacement = ")"},
		}
		testing.expect(t, !_remap_fix_edits_astro(&am, cross_ignore[:], out_buf[:]), "astro: multi-edit enclosing ignore range must be rejected")

		_, ok_seam := _remap_fix_edit_astro(&am, diag.Fix_Edit{span = sp.empty_at(70), replacement = "void "})
		testing.expect(t, !ok_seam, "astro: zero-width edit on seam after non-1:1 entry must be rejected")
	}
}

@(test)
test_redteam_statement_start_arrow_body_unicode_and_template_comments :: proc(t: ^testing.T) {
	alloc := context.allocator

	// BLOCKER 3: Statement-start & expression-bodied arrow deletion safety (`<T>` and `await`).
	{
		rules := _only_rule(.Ts_No_Unnecessary_Type_Assertion)
		src := `
const f = () => <number>{ a: 1 }.a;
<number>{ a: 1, b: 2 }.a;
<number>function(): number { return 1; }();
<string>class { static k = "v"; }.k;
const g = () => <number>({ a: 1 }.a);
void [f, g];
`
		expected := [?]string{
			"const f = () => ({ a: 1 }.a);",
			"({ a: 1, b: 2 }.a);",
			"(function(): number { return 1; }());",
			`(class { static k = "v"; }.k);`,
			"const g = () => ({ a: 1 }.a);",
		}
		_expect_1pass_fix(t, src, &rules, .Safe_Only, expected[:], "type-assertion statement-start & arrow-body parens", alloc)
	}

	{
		rules := _only_rule(.Ts_Await_Thenable)
		src := `
const f = async () => await { a: 1 };
async function stmtForms() {
	await { a: 1, b: 2 };
	await function() {};
	await class {};
}
void [f, stmtForms];
`
		expected := [?]string{
			"const f = async () => ({ a: 1 });",
			"({ a: 1, b: 2 });",
			"(function() {});",
			"(class {});",
		}
		_expect_1pass_fix(t, src, &rules, .Include_Suggestions, expected[:], "await-thenable statement-start & arrow-body parens", alloc)
	}

	// MINOR 1: `<` + `<` operator fusion (`a<await<number>b` -> `a< <number>b`), Unicode word bytes (`return<number>π;`, `π!in obj`).
	{
		testing.expect(t, _needs_space_between('<', '<'))
		testing.expect(t, _needs_space_between('n', '\\'))
		testing.expect(t, _needs_space_between('n', 0xCF))
		testing.expect(t, _needs_space_between(0x80, 'i'))

		rules_aw := _only_rule(.Ts_Await_Thenable)
		src_lt := `async function f(a: number, b: number) { return a<await<number>b; }`
		expected_lt := [?]string{"return a< <number>b;"}
		_expect_1pass_fix(t, src_lt, &rules_aw, .Include_Suggestions, expected_lt[:], "await-thenable < < fusion", alloc)

		rules_ta := _only_rule(.Ts_No_Unnecessary_Type_Assertion)
		src_uni := "function f(π: number, s: string, obj: Record<string, number>) { const k = s!in obj; if (k) { return<number>π; } return 0; }\n"
		expected_uni := [?]string{"const k = s in obj;", "return π;"}
		_expect_1pass_fix(t, src_uni, &rules_ta, .Safe_Only, expected_uni[:], "unicode word-byte token fusion", alloc)
	}

	// MINOR 2: Comments inside template literal type interpolations `${/* keep */ ...}` MUST be preserved!
	{
		rules := _only_rule(.Ts_No_Unnecessary_Type_Assertion)
		src_keep := "type T = `a${string}`;\nfunction f(v: T) { return v as `a${/* keep */ string}`; }\n"
		bag := _lint_ts(src_keep, &rules, alloc)
		defer diag.bag_destroy(&bag)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_TS_NO_UNNECESSARY_TYPE_ASSERTION), 1)
		_, has_fix := diag.diag_fix_safety(&bag.items[0])
		testing.expect(t, !has_fix, "comment inside template literal ${/* keep */} interpolation must skip autofix")

		// Template literal text containing `//` (URL, NOT a comment) MUST still autofix!
		src_url := "type U = `https://example.com/${string}`;\nfunction f(v: U) { return v as `https://example.com/${string}`; }\n"
		expected_url := [?]string{"return v;"}
		_expect_1pass_fix(t, src_url, &rules, .Safe_Only, expected_url[:], "template literal URL without comments still autofixes", alloc)
	}
}

@(private = "file", require_results)
_lint_svelte :: proc(
	svelte_src: string,
	rules: ^lint_core.Rule_Config,
	alloc: mem.Allocator,
) -> diag.Diag_Bag {
	bag: diag.Diag_Bag
	_ = diag.bag_init(&bag, diag.Bag_Options{unlimited = true}, alloc)

	files := [1]program.Memory_File{{path = "/app/App.svelte", content = svelte_src}}
	roots := [1]string{"/app/App.svelte"}
	pre_ctx := svelte_check.Svelte_Preprocess_Context{
		check_svelte_runes = true,
		check_unused_css   = false,
		scratch_alloc      = alloc,
	}
	hooks := [1]program.Preprocess_Hook{svelte_check.svelte_preprocess_hook(&pre_ctx)}
	exts := [1]string{".svelte"}
	ambient := [1]program.Memory_File{
		{path = svelte_check.SVELTE5_PRELUDE_PATH, content = svelte_check.SVELTE5_PRELUDE_DTS},
	}

	cfg := program.default_load_config()
	cfg.base_dir = "/app"
	cfg.extra_source_extensions = exts[:]
	cfg.extra_ambient_sources = ambient[:]
	cfg.preprocessors = hooks[:]

	prog, _ := program.program_load_memory(files[:], roots[:], cfg, alloc)
	if prog != nil {
		defer program.program_destroy(prog)
		lint_checked_program(prog, Type_Aware_Options{rules = rules}, &bag, nil, alloc)
	}
	return bag
}

@(test)
test_bug_0004_svelte_state_and_closure_mutated_compound_conditions :: proc(t: ^testing.T) {
	alloc := context.allocator
	rules := _only_rule(.Ts_No_Unnecessary_Condition)

	// 1. Exact Bug #0004 Svelte 5 reproduction + all reactive variants MUST produce 0 warnings!
	svelte_clean := `<script lang="ts">
  let air = $state(true);
  let shot = $state(true);
  let flag = $state(false);
  let flag2 = $state(false);
  let count = $state(0);
  let item = $state<{ name: string } | null>(null);
  let checked = $state(false);
  let el: HTMLInputElement | undefined = $state(undefined);
  const both = $derived(air && shot);
  const either = $derived(flag || air);
</script>
<button onclick={() => air = !air}>Air</button>
<button onclick={() => shot = !shot}>Shot</button>
<button onclick={() => flag = !flag}>Flag</button>
<button onclick={() => flag2 = !flag2}>Flag2</button>
<button onclick={() => count++}>Count</button>
<button onclick={() => item = { name: "ok" }}>Item</button>
<input type="checkbox" bind:checked={checked} bind:this={el} />
{#if air && shot}<p>Spin</p>{/if}
{#if air || shot}<p>Or</p>{/if}
{#if !air}<p>Not</p>{/if}
{#if air}<p>Single</p>{/if}
{#if flag}<p>Flag</p>{/if}
{#if !flag}<p>Not flag</p>{/if}
{#if flag || air}<p>Flag or air</p>{/if}
{#if flag || flag2}<p>Flag or flag2</p>{/if}
{#if flag && shot}<p>Flag and shot</p>{/if}
{#if count && air}<p>Count and air</p>{/if}
{#if item && item.name}<p>Item</p>{/if}
{#if both}<p>Derived both</p>{/if}
{#if either}<p>Derived either</p>{/if}
{#if checked && el}<p>Bound</p>{/if}
<p>{air && shot ? "yes" : "no"}</p>
<p>{flag || air ? "yes" : "no"}</p>
<p>{item?.name ?? "none"}</p>
<p>{(item ?? { name: "default" }).name}</p>
`
	sbag_clean := _lint_svelte(svelte_clean, &rules, alloc)
	defer diag.bag_destroy(&sbag_clean)
	testing.expect_value(t, _count_code(&sbag_clean, lint_core.DIAG_X_LINT_TS_NO_UNNECESSARY_CONDITION), 0)

	// 2. Svelte 5 genuine unnecessary conditions MUST STILL trigger X15004!
	svelte_bad := `<script lang="ts">
  let air = $state(true);
  let neverMutated = $state(true);
  const alwaysTrue = true;
  const obj: { a: number } = { a: 1 };
  const alwaysDerived = $derived(true);
</script>
<button onclick={() => air = !air}>Air</button>
{#if alwaysTrue && air}<p>1: alwaysTrue</p>{/if}
{#if true && air}<p>2: true</p>{/if}
{#if air && false}<p>3: air && false</p>{/if}
{#if air || true}<p>4: air || true</p>{/if}
{#if neverMutated}<p>5: neverMutated</p>{/if}
{#if obj}<p>6: obj</p>{/if}
{#if alwaysDerived}<p>7: alwaysDerived</p>{/if}
`
	sbag_bad := _lint_svelte(svelte_bad, &rules, alloc)
	defer diag.bag_destroy(&sbag_bad)
	// Exact 7 genuine diagnostics (note: `alwaysTrue && air` emits 1 on `alwaysTrue` only, NOT 2!).
	testing.expect_value(t, _count_code(&sbag_bad, lint_core.DIAG_X_LINT_TS_NO_UNNECESSARY_CONDITION), 7)

	// 3. Plain TS closures, hoisted functions, destructuring, for-of, property mutations, and `&&`
	//    with falsy-capable LHS + always-truthy RHS MUST produce 0 warnings!
	ts_clean := `
declare function register(cb: () => void): void;

function testClosuresAndLogical<T>(
	count: number,
	s: string,
	b: boolean,
	obj: { a: number },
	gen: T,
	emptyObj: {},
	list: ({ name: string } | null)[],
) {
	let a = true;
	let c = true;
	let flag = false;
	let flag2 = false;
	let maybe: { x: number; sub?: { y: number } } | undefined = undefined;
	register(() => { a = false; });
	register(() => { c = false; });
	register(() => { flag = true; });
	register(() => { flag2 = true; });
	register(() => { maybe = { x: 1, sub: { y: 2 } }; });

	if (a && c) {}
	if (a || c) {}
	if (!a) {}
	if (flag) {}
	if (flag || a) {}
	if (flag || flag2) {}
	if (maybe && maybe.x) {}
	const t1 = a && c ? 1 : 2;
	const t2 = maybe?.x ?? 0;
	const t3 = maybe?.sub?.y ?? 0;

	// Hoisted function mutating a 'let' declared after it.
	function toggleHoisted() { hoisted = !hoisted; }
	let hoisted = true;
	toggleHoisted();
	if (hoisted && a) {}

	// Destructuring & for-of mutation inside closure.
	let destrObj = true;
	let destrArr = false;
	let loopVar: { name: string } | null = null;
	register(() => {
		({ destrObj } = { destrObj: false });
		[destrArr] = [true];
		for (loopVar of list) {}
	});
	if (destrObj && destrArr) {}
	if (loopVar && loopVar.name) {}

	// Object property narrowed then mutated in closure.
	const state: { open: boolean; ready: boolean } = { open: true, ready: true };
	state.open = true;
	state.ready = true;
	register(() => { state.open = false; state.ready = false; });
	if (state.open) {}
	if (state.open && state.ready) {}

	// Logical && with falsy-capable LHS and always-truthy RHS.
	if (count && obj) {}
	if (s && obj) {}
	if (b && obj) {}
	if (b && true) {}
	if (count && true) {}
	if (gen && obj) {}
	if (emptyObj && obj) {}

	return [t1, t2, t3];
}
`
	tsbag_clean := _lint_ts(ts_clean, &rules, alloc)
	defer diag.bag_destroy(&tsbag_clean)
	testing.expect_value(t, _count_code(&tsbag_clean, lint_core.DIAG_X_LINT_TS_NO_UNNECESSARY_CONDITION), 0)

	// 4. Plain TS genuine unnecessary conditions MUST STILL trigger X15004!
	ts_bad := `
declare function register(cb: () => void): void;

function testRealBad(b: boolean, obj: { a: number }) {
	const ca = true;
	const cb = true;
	if (ca && cb) {}

	let unmutated = true;
	if (unmutated && true) {}

	let air = true;
	register(() => { air = false; });
	if (air && false) {}
	if (air || true) {}

	let alwaysObj: { a: number } = { a: 1 };
	register(() => { alwaysObj = { a: 2 }; });
	if (alwaysObj) {}

	if (obj && b) {}
}
`
	tsbag_bad := _lint_ts(ts_bad, &rules, alloc)
	defer diag.bag_destroy(&tsbag_bad)
	// ca (1) + unmutated (2) + air&&false (3) + air||true (4) + alwaysObj (5) + obj (6)
	// (no duplicate outer X15004 on `ca && cb` or `unmutated && true` when LHS already fired!).
	testing.expect_value(t, _count_code(&tsbag_bad, lint_core.DIAG_X_LINT_TS_NO_UNNECESSARY_CONDITION), 6)
}

// Regression test for Bug #0006: optional object properties (`impact?: { time: number }`)
// assigned to locals, accessed directly, chained, on classes, or mutated inside closures
// must preserve `| undefined` under strictNullChecks and never fire X15004 / X15008 false positives,
// while required object properties must still trigger X15004.
@(test)
test_no_unnecessary_condition_optional_properties_bug_0006 :: proc(t: ^testing.T) {
	alloc := context.allocator
	rules := _only_rule(.Ts_No_Unnecessary_Condition)
	rules.severities[.Ts_No_Unnecessary_Type_Assertion] = lint_core.ALL_RULES[.Ts_No_Unnecessary_Type_Assertion].default_severity

	// 1. Positive / clean cases: ALL optional property patterns must produce 0 warnings.
	clean_src := `
interface Path { impact?: { time: number } }
interface Nested { b?: { c?: { d: number } } }
interface Outer { req: { opt?: { val: number } } }
type MaybePath = { impact?: { time: number } } | { impact: { time: number } };

// Exact Bug #0006 repro: local const from optional property in logical &&
export function elapsed(path: Path, seconds: number): number {
	const impact = path.impact;
	if (impact && seconds > impact.time)
		return seconds - impact.time;
	return seconds;
}

// Local const from optional property in direct if, negated if, ternary, ?., ??, and !
export function localPatterns(path: Path): number {
	const impact = path.impact;
	const t1 = impact ? impact.time : 0;
	const t2 = impact?.time ?? 0;
	const t3 = (impact ?? { time: 0 }).time;
	if (!impact) {
		return t1 + t2 + t3;
	}
	return impact.time;
}

export function localNonNull(path: Path): number {
	const impact = path.impact;
	return impact!.time;
}

// Direct optional property conditions
export function directPatterns(path: Path, seconds: number): number {
	if (path.impact && seconds > path.impact.time) {
		return seconds - path.impact.time;
	}
	const a = path.impact ? path.impact.time : 0;
	const b = path.impact?.time ?? 0;
	const c = (path.impact ?? { time: 0 }).time;
	if (!path.impact) {
		return a + b + c;
	}
	return path.impact.time;
}

// Deep optional chains & nested optional properties
export function nestedPatterns(a: Nested, o: Outer): number {
	const b = a.b;
	const c = a.b?.c;
	if (b && c) {
		return c.d;
	}
	if (a.b?.c) {
		return a.b.c.d;
	}
	const inner = o.req.opt;
	if (inner) {
		return inner.val;
	}
	return 0;
}

// Class optional field (public & private)
export class Foo {
	item?: { id: number };
	#secret?: { id: number };
	f(): number {
		const i = this.item;
		if (i) {
			return i.id;
		}
		if (this.item) {
			return this.item.id;
		}
		const s = this.#secret;
		if (s) {
			return s.id;
		}
		return 0;
	}
}

// Destructuring & let reassignment from optional property
export function destrAndLet(path: Path): number {
	const { impact } = path;
	if (impact) {
		return impact.time;
	}
	let reassigned: { time: number } | undefined;
	reassigned = path.impact;
	if (reassigned) {
		return reassigned.time;
	}
	return 0;
}

// Union where property is optional on at least one constituent
export function unionOptional(mp: MaybePath): number {
	const impact = mp.impact;
	if (impact) {
		return impact.time;
	}
	return 0;
}

// Closure-mutated objects with optional properties (exercises _eval_unnarrowed_static_member)
export function closureMutatedOptional(): number {
	const state: Path = {};
	const set = () => { state.impact = { time: 42 }; };
	set();
	if (state.impact) {
		return state.impact.time;
	}
	const nested: Nested = {};
	const setNested = () => { nested.b = { c: { d: 7 } }; };
	setNested();
	if (nested.b?.c) {
		return nested.b.c.d;
	}
	let unionState: Path | { impact: { time: number } } = {};
	const setUnion = () => { unionState = { impact: { time: 1 } }; };
	setUnion();
	if (unionState.impact) {
		return unionState.impact.time;
	}
	return 0;
}
`
	bag_clean := _lint_ts(clean_src, &rules, alloc)
	defer diag.bag_destroy(&bag_clean)
	testing.expect_value(t, _count_code(&bag_clean, lint_core.DIAG_X_LINT_TS_NO_UNNECESSARY_CONDITION), 0)
	testing.expect_value(t, _count_code(&bag_clean, lint_core.DIAG_X_LINT_TS_NO_UNNECESSARY_TYPE_ASSERTION), 0)

	// 2. Index signature under `noUncheckedIndexedAccess: true` must also produce 0 warnings.
	{
		idx_src := `
interface Dict { [k: string]: { time: number } }
export function readDict(d: Dict, key: string): number {
	const a = d.foo;
	if (a) {
		return a.time;
	}
	const b = d[key];
	if (b) {
		return b.time;
	}
	if (d.bar) {
		return d.bar.time;
	}
	return 0;
}
`
		files := [1]program.Memory_File{{path = "/idx.ts", content = idx_src}}
		roots := [1]string{"/idx.ts"}
		cfg := program.default_load_config()
		cfg.emit_unresolved_module_diags = false
		cfg.options.no_unchecked_indexed_access = true
		prog, _ := program.program_load_memory(files[:], roots[:], cfg, alloc)
		testing.expect(t, prog != nil)
		defer program.program_destroy(prog)

		idx_bag: diag.Diag_Bag
		_ = diag.bag_init(&idx_bag, diag.Bag_Options{unlimited = true}, alloc)
		defer diag.bag_destroy(&idx_bag)
		lint_checked_program(prog, Type_Aware_Options{rules = &rules}, &idx_bag, nil, alloc)
		testing.expect_value(t, _count_code(&idx_bag, lint_core.DIAG_X_LINT_TS_NO_UNNECESSARY_CONDITION), 0)
	}

	// 3. Negative cases: required object properties & already-narrowed optional properties MUST still fire X15004!
	bad_src := `
interface Req { impact: { time: number } }
interface Path { impact?: { time: number } }

export function reqLocal(r: Req): number {
	const x = r.impact;
	if (x) {
		return x.time;
	}
	return 0;
}

export function reqDirect(r: Req): number {
	if (r.impact) {
		return r.impact.time;
	}
	return 0;
}

export class Bar {
	item: { id: number } = { id: 1 };
	f(): number {
		const i = this.item;
		if (i) {
			return i.id;
		}
		return 0;
	}
}

export function narrowedOptional(path: Path): number {
	if (path.impact) {
		const x = path.impact;
		if (x) {
			return x.time;
		}
	}
	return 0;
}

export function closureMutatedRequired(): number {
	const reqState: Req = { impact: { time: 1 } };
	const mutate = () => { reqState.impact = { time: 2 }; };
	mutate();
	if (reqState.impact) {
		return reqState.impact.time;
	}
	return 0;
}
`
	bag_bad := _lint_ts(bad_src, &rules, alloc)
	defer diag.bag_destroy(&bag_bad)
	// Exact 5 genuine X15004 diagnostics: reqLocal(x), reqDirect(r.impact), Bar.f(i), narrowedOptional(x), closureMutatedRequired(reqState.impact).
	testing.expect_value(t, _count_code(&bag_bad, lint_core.DIAG_X_LINT_TS_NO_UNNECESSARY_CONDITION), 5)
}

@(test)
test_bug1_unnecessary_as_optional_property_surface :: proc(t: ^testing.T) {
	alloc := context.allocator
	rules := _only_rule(.Ts_No_Unnecessary_Type_Assertion)

	// MUST NOT flag assertions that widen/introduce optional properties or readonly modifiers
	// absent from the expression's surface (deleting `as ...` breaks compilation!).
	safe_src := `
export function getMin(arg?: unknown): number | undefined {
	const opts = (arg ?? {}) as { readonly minLength?: number };
	return opts.minLength;
}

export function addOptionalProp(base: { a: number }): string | undefined {
	const widened = base as { a: number; b?: string };
	return widened.b;
}

export function addReadonly(base: { a: number }): { readonly a: number } {
	return base as { readonly a: number };
}
`
	bag_safe := _lint_ts(safe_src, &rules, alloc)
	defer diag.bag_destroy(&bag_safe)
	testing.expect_value(t, _count_code(&bag_safe, lint_core.DIAG_X_LINT_TS_NO_UNNECESSARY_TYPE_ASSERTION), 0)

	// True redundant assertions with identical surface MUST still trigger X15008 with safe fix.
	redundant_src := `
export function redundant(s: string, obj: { readonly minLength?: number }): string {
	const a = s as string;
	const b = obj as { readonly minLength?: number };
	return a + String(b.minLength ?? 0);
}
`
	bag_red := _lint_ts(redundant_src, &rules, alloc)
	defer diag.bag_destroy(&bag_red)
	testing.expect_value(t, _count_code(&bag_red, lint_core.DIAG_X_LINT_TS_NO_UNNECESSARY_TYPE_ASSERTION), 2)
}

@(test)
test_bug2_misused_promises_var_assign_and_jsx_handlers :: proc(t: ^testing.T) {
	alloc := context.allocator
	rules := _only_rule(.Ts_No_Misused_Promises)

	files := [2]program.Memory_File{
		{
			path = "/src/jsx-runtime.ts",
			content = `
export namespace JSX {
	export interface Element { readonly type: string; }
	export interface IntrinsicElements {
		button: {
			readonly type?: "button" | "submit";
			readonly onClick?: () => void;
			readonly onAsync?: () => Promise<void>;
			readonly children?: unknown;
		};
	}
}
export function jsx(): JSX.Element { return { type: "x" }; }
export const jsxs = jsx;
export const Fragment = jsx;
`,
		},
		{
			path = "/src/App.tsx",
			content = `
import type { JSX } from "./jsx-runtime";

async function save(): Promise<void> {
	await Promise.resolve();
}

interface Holder {
	onClick: () => void;
	onFlexible: (() => void) | (() => Promise<void>);
}

function MyButton(_props: { onPress: () => void }): JSX.Element {
	return <button type="button">ok</button>;
}

export class Widget {
	onTap: () => void = async () => { await save(); };
}

export function App(h: Holder): JSX.Element {
	// Flagged (1): async arrow assigned to () => void variable declaration.
	const handler: () => void = async () => { await save(); };
	handler();

	// Flagged (2): async arrow assigned via '=' to () => void property.
	h.onClick = async () => { await save(); };

	// Allowed (FP guards): inferred async arrow, union accepting Promise, sync wrapper.
	const inferred = async () => { await save(); };
	void inferred;
	h.onFlexible = async () => { await save(); };

	// Flagged (3): async arrow passed to void-returning intrinsic JSX event handler.
	// Flagged (4): async arrow passed to void-returning custom component prop.
	return (
		<button type="button" onClick={async () => { await save(); }} onAsync={async () => { await save(); }}>
			<MyButton onPress={async () => { await save(); }} />
		</button>
	);
}
`,
		},
	}
	roots := [2]string{"/src/jsx-runtime.ts", "/src/App.tsx"}
	cfg := program.default_load_config()
	cfg.options.jsx = .React_JSX
	cfg.options.present += {.Jsx}
	cfg.emit_unresolved_module_diags = false

	prog, _ := program.program_load_memory(files[:], roots[:], cfg, alloc)
	testing.expect(t, prog != nil)
	if prog == nil {
		return
	}
	defer program.program_destroy(prog)

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, alloc), nil)
	defer diag.bag_destroy(&bag)
	bag.owns_cloned_strings = true

	lint_checked_program(prog, {rules = &rules}, &bag, nil, alloc)
	// Exact 5 diagnostics: Widget.onTap, const handler, h.onClick, <button onClick>, <MyButton onPress>.
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_TS_NO_MISUSED_PROMISES), 5)
}

@(test)
test_bug6_floating_promises_finally_chain :: proc(t: ^testing.T) {
	alloc := context.allocator
	rules := _only_rule(.Ts_No_Floating_Promises)

	src := `
export function handled(p: Promise<number>): void {
	p.then((v) => v + 1)
		.catch(() => 0)
		.finally(() => {});
	p.then((v) => v + 1, () => 0).finally(() => {});
	p.catch(() => 0).finally(() => {}).finally(() => {});
}

export function unhandled(p: Promise<number>): void {
	p.finally(() => {});
	p.then((v) => v + 1).finally(() => {});
}
`
	bag := _lint_ts(src, &rules, alloc)
	defer diag.bag_destroy(&bag)
	// Only the 2 genuinely unhandled calls in `unhandled()` should fire.
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_TS_NO_FLOATING_PROMISES), 2)
}

@(test)
test_bug9_unnecessary_binary_nullish_comparisons :: proc(t: ^testing.T) {
	alloc := context.allocator
	rules := _only_rule(.Ts_No_Unnecessary_Condition)

	src := `
export function unnecessaryNullCheck(name: string): number {
	if (name !== null && name !== undefined) {
		return name.length;
	}
	return 0;
}

export function extraCases(s: string, sn: string | null, su: string | undefined, n: null): number {
	let out = 0;
	if (s === null) out += 1;       // flagged (3)
	if (s != null) out += 1;        // flagged (4)
	if (sn === undefined) out += 1; // flagged (5)
	if (n === null) out += 1;       // flagged (6)
	// Allowed: valid nullish checks
	if (sn !== null) out += 1;
	if (sn == null) out += 1;
	if (su !== undefined) out += 1;
	if (su == null) out += 1;
	return out;
}

export function fpGuards(stack: string[], rec: Record<string, string>, getP: () => Promise<void>): number {
	// Unchecked indexed reads when !noUncheckedIndexedAccess -> allowed!
	const fn = stack[0];
	if (fn === undefined) return 0;
	const cat = rec.category;
	if (cat !== undefined) return cat.length;

	// Explicitly nullable annotation widening non-nullish initializer -> allowed!
	const req: Promise<void> | undefined = getP();
	if (req === undefined) return 1;

	// Closure-mutated variable -> allowed!
	let found: string | null = null;
	const setFound = () => { found = "ok"; };
	setFound();
	if (found !== null) return found.length;

	return 2;
}
`
	bag := _lint_ts(src, &rules, alloc)
	defer diag.bag_destroy(&bag)
	// Exact 6 diagnostics: name !== null, name !== undefined, s === null, s != null, sn === undefined, n === null.
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_TS_NO_UNNECESSARY_CONDITION), 6)
}

@(test)
test_bug0010_unchecked_index_optional_chain_and_coalesce :: proc(t: ^testing.T) {
	alloc := context.allocator
	rules := _only_rule(.Ts_No_Unnecessary_Condition)

	// 1. Safe unchecked array/record/tuple-oob index reads & optional chains when !noUncheckedIndexedAccess -> 0 X15004!
	safe_src := `
interface Touch {
	point: { x: number; sub?: { y: number } };
	getPoint(): { x: number };
}

export function first(hits: Touch[]): number {
	return hits[0]?.point.x ?? 0;
}

export function second(hits: Touch[]): Touch | undefined {
	if (hits[0]) return hits[0];
	return undefined;
}

export function third(rec: Record<string, Touch>, k: string): number {
	return rec[k]?.point.x ?? 0;
}

export function fourth(hits: Touch[], rec: Record<string, Touch>, pair: [Touch, Touch], i: number): number {
	const a = hits[0] ? hits[0].point.x : 0;
	const b = hits[0] && hits[0].point.x;
	const c = hits[0]?.getPoint().x ?? 0;
	const d = rec["missing"]?.point.x ?? 0;
	const e = rec.dynamicKey?.point.x ?? 0;
	const f = hits[0]?.point?.x ?? 0;
	const g = pair[i]?.point.x ?? 0; // dynamic index on tuple may be OOB
	const h = pair[2]?.point.x ?? 0; // out-of-bounds literal index on 2-tuple
	const firstHit = hits[0];
	const j = firstHit?.point.x ?? 0;
	if (firstHit) {
		return a + (b || 0) + c + d + e + f + g + h + j + firstHit.point.x;
	}
	return 0;
}
`
	bag_safe := _lint_ts(safe_src, &rules, alloc)
	defer diag.bag_destroy(&bag_safe)
	testing.expect_value(t, _count_code(&bag_safe, lint_core.DIAG_X_LINT_TS_NO_UNNECESSARY_CONDITION), 0)

	// 2. Truly unnecessary conditions MUST STILL emit W[X15004]:
	//    - non-indexed non-nullable object optional chain (`t?.point.x`)
	//    - non-indexed non-nullable number coalesce (`n ?? 0`)
	//    - fixed-length tuple with known in-bounds required literal index (`pair[0]?.point.x`, `if (pair[0])`, `pair[0] ?? fallback`)
	//    - known required named property via string literal (`t["point"]?.x`)
	bad_src := `
interface Touch { point: { x: number } }

export function unnecessaryNonIndexed(t: Touch, n: number): number {
	const a = t?.point.x;          // flagged (1): t is non-nullish
	const b = n ?? 0;              // flagged (2): n is never nullish
	const c = t["point"]?.x;       // flagged (3): "point" is a required named property
	return (a ?? 0) + b + (c ?? 0); // +2 flagged (4, 5): a and c are typed number (non-nullish)
}

export function unnecessaryFixedTuple(a: Touch, b: Touch): number {
	const pair: [Touch, Touch] = [a, b];
	const x = pair[0]?.point.x;    // flagged (6): pair[0] is guaranteed required tuple element
	if (pair[1]) {                 // flagged (7): pair[1] is always truthy Touch
		return x;
	}
	const fallback = pair[0] ?? b; // flagged (8): pair[0] is never nullish
	return fallback.point.x;
}
`
	bag_bad := _lint_ts(bad_src, &rules, alloc)
	defer diag.bag_destroy(&bag_bad)
	testing.expect_value(t, _count_code(&bag_bad, lint_core.DIAG_X_LINT_TS_NO_UNNECESSARY_CONDITION), 8)
}

@(test)
test_await_thenable_interface_extends_promise_and_promise_like :: proc(t: ^testing.T) {
	alloc := context.allocator
	rules := _only_rule(.Ts_Await_Thenable)

	// 1. Valid thenables: interfaces/classes extending Promise<T> or PromiseLike<T> and structural thenables -> 0 X15003!
	valid_src := `
interface Task<V> extends Promise<V> {
	cancel(): void;
}

interface SubTask<V> extends Task<V> {
	priority: number;
}

interface CustomThenable<T> extends PromiseLike<T> {
	id: string;
}

interface StructuralThenable<T> {
	then(onfulfilled?: (value: T) => void): void;
}

declare function startTask(): Task<number>;
declare function startSubTask(): SubTask<string>;
declare function getThenable(): CustomThenable<boolean>;
declare function getStructural(): StructuralThenable<number>;

export async function runAll(): Promise<void> {
	const a = await startTask();
	const b = await startSubTask();
	const c = await getThenable();
	const d = await getStructural();
	void a; void b; void c; void d;
}
`
	bag_ok := _lint_ts(valid_src, &rules, alloc)
	defer diag.bag_destroy(&bag_ok)
	testing.expect_value(t, _count_code(&bag_ok, lint_core.DIAG_X_LINT_TS_AWAIT_THENABLE), 0)

	// 2. Non-thenable values (plain primitive and object with non-callable `.then`) MUST still emit X15003!
	bad_src := `
interface FakeThenable {
	then: number;
}

export async function runBad(n: number, fake: FakeThenable): Promise<void> {
	await n;
	await fake;
}
`
	bag_bad := _lint_ts(bad_src, &rules, alloc)
	defer diag.bag_destroy(&bag_bad)
	testing.expect_value(t, _count_code(&bag_bad, lint_core.DIAG_X_LINT_TS_AWAIT_THENABLE), 2)
}

@(test)
test_bug_0011_no_unchecked_indexed_access_destructuring_x15004 :: proc(t: ^testing.T) {
	alloc := context.allocator
	rules := _only_rule(.Ts_No_Unnecessary_Condition)

	// 1. Positive (Bug #0011 repro): destructuring array / index-signature elements under
	// `noUncheckedIndexedAccess: true` includes `| undefined`, so `strike?.kind` and `foo?.kind`
	// MUST produce 0 X15004 warnings!
	{
		ok_src := `
interface Touch { kind: string }
export function first(hits: Touch[]): boolean {
	const [strike] = hits;
	return strike?.kind === "paddle";
}
export function fromRec(rec: Record<string, Touch>): boolean {
	const { foo } = rec;
	return foo?.kind === "paddle";
}
export function fromParam([strike]: Touch[]): boolean {
	return strike?.kind === "paddle";
}
`
		files := [1]program.Memory_File{{path = "/bug0011_ok.ts", content = ok_src}}
		roots := [1]string{"/bug0011_ok.ts"}
		cfg := program.default_load_config()
		cfg.emit_unresolved_module_diags = false
		cfg.options.strict_null_checks = true
		cfg.options.no_unchecked_indexed_access = true
		cfg.options.present += {.Strict_Null_Checks, .No_Unchecked_Indexed_Access}
		prog, _ := program.program_load_memory(files[:], roots[:], cfg, alloc)
		testing.expect(t, prog != nil)
		defer program.program_destroy(prog)

		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, diag.Bag_Options{unlimited = true}, alloc)
		defer diag.bag_destroy(&bag)
		lint_checked_program(prog, Type_Aware_Options{rules = &rules}, &bag, nil, alloc)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_TS_NO_UNNECESSARY_CONDITION), 0)
	}

	// 2. Negative: destructured default initializer, fixed required tuple element, and declared required
	// object property are guaranteed non-nullish even under `noUncheckedIndexedAccess: true`,
	// so optional chaining on them MUST still emit X15004!
	{
		bad_src := `
interface Touch { kind: string }
interface Mixed { foo: Touch; [k: string]: Touch }
const fallback: Touch = { kind: "fb" };

export function withDefault(hits: Touch[]): boolean {
	const [strike = fallback] = hits;
	return strike?.kind === "paddle";
}
export function fromFixedTuple(pair: [Touch, Touch]): boolean {
	const [first] = pair;
	return first?.kind === "paddle";
}
export function fromDeclaredProp(m: Mixed): boolean {
	const { foo } = m;
	return foo?.kind === "paddle";
}
`
		files := [1]program.Memory_File{{path = "/bug0011_bad.ts", content = bad_src}}
		roots := [1]string{"/bug0011_bad.ts"}
		cfg := program.default_load_config()
		cfg.emit_unresolved_module_diags = false
		cfg.options.strict_null_checks = true
		cfg.options.no_unchecked_indexed_access = true
		cfg.options.present += {.Strict_Null_Checks, .No_Unchecked_Indexed_Access}
		prog, _ := program.program_load_memory(files[:], roots[:], cfg, alloc)
		testing.expect(t, prog != nil)
		defer program.program_destroy(prog)

		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, diag.Bag_Options{unlimited = true}, alloc)
		defer diag.bag_destroy(&bag)
		lint_checked_program(prog, Type_Aware_Options{rules = &rules}, &bag, nil, alloc)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_TS_NO_UNNECESSARY_CONDITION), 3)
	}
}

// =============================================================================
// Phase B Hardening: Destructuring Unchecked Index, Definite Assignment `!`,
// Closure-Mutated `X15008`, Contextual `as` Assertions, & Annotated Nullable `X15004`
// =============================================================================

@(test)
test_hardening_x15004_and_x15008_real_world_fp_guards :: proc(t: ^testing.T) {
	alloc := context.allocator

	// 1. Positive / clean cases: ALL patterns must produce 0 X15004 and 0 X15008 warnings
	//    under default strictNullChecks (noUncheckedIndexedAccess = false).
	{
		rules := _only_rule(.Ts_No_Unnecessary_Condition)
		rules.severities[.Ts_No_Unnecessary_Type_Assertion] = lint_core.ALL_RULES[.Ts_No_Unnecessary_Type_Assertion].default_severity

		clean_src := `
interface Item { name: string }
declare function run(cb: (p: number[]) => void): void;
declare function onReset(cb: () => void): void;
declare function getItem(): Item;

export function arrayDestructUnchecked(xs: Item[]): string {
	const [first] = xs;
	if (first) return first.name;
	if (first !== undefined) return first.name;
	return first?.name ?? "none";
}

export function arrayDestructNonNull(xs: Item[]): string {
	const [first] = xs;
	return first!.name;
}

export function recordDestructUnchecked(rec: Record<string, Item>): string {
	const { foo } = rec;
	if (foo) return foo.name;
	if (foo !== undefined) return foo.name;
	return foo?.name ?? "none";
}

export function uninitLetClosureAssign(): number[] {
	let patches: number[];
	run((p) => { patches = p; });
	return patches!;
}

export function uninitLetConditionalAssign(cond: boolean): string {
	let val: string;
	if (cond) {
		val = "ok";
	}
	return val!;
}

export function closureMutatedNonNullAndAs(init: Item): [string, number] {
	let el: Item | null = init;
	onReset(() => { el = null; });
	let x: number | string = 1;
	onReset(() => { x = "a"; });
	return [el!.name, x as number];
}

export function contextualAsAssertions() {
	const a = [] as string[];
	a.push("x");
	const tup = ["a", 1] as [string, number];
	const fn = ((s) => s.toUpperCase()) as (s: string) => string;
	const obj = { kind: "a" } as { kind: "a" | "b" };
	return [a, tup, fn, obj];
}

export function annotatedNullableConditions(mode: number): number {
	const req: Item | undefined = getItem();
	if (mode === 1 && req) return req.name.length;
	const a = req?.name.length ?? 0;
	const b = (req ?? { name: "" }).name.length;
	return a + b;
}
`
		bag := _lint_ts(clean_src, &rules, alloc)
		defer diag.bag_destroy(&bag)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_TS_NO_UNNECESSARY_CONDITION), 0)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_TS_NO_UNNECESSARY_TYPE_ASSERTION), 0)
	}

	// 2. X15008-only config (with X15004 disabled): pre-scan MUST still run so unchecked index reads
	//    and definite-assignment `!` produce 0 FPs!
	{
		rules_only_assert := _only_rule(.Ts_No_Unnecessary_Type_Assertion)
		src := `
interface Item { name: string }
declare function run(cb: (p: string) => void): void;

export function f(xs: Item[]): [string, string, string] {
	const first = xs[0];
	const [second] = xs;
	let out: string;
	run((v) => { out = v; });
	return [first!.name, second!.name, out!];
}
`
		bag := _lint_ts(src, &rules_only_assert, alloc)
		defer diag.bag_destroy(&bag)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_TS_NO_UNNECESSARY_TYPE_ASSERTION), 0)
	}

	// 3. Negative cases (true positives): genuinely redundant assertions & conditions MUST STILL fire!
	{
		rules := _only_rule(.Ts_No_Unnecessary_Condition)
		rules.severities[.Ts_No_Unnecessary_Type_Assertion] = lint_core.ALL_RULES[.Ts_No_Unnecessary_Type_Assertion].default_severity

		bad_src := `
interface Item { name: string }
const fallback: Item = { name: "fb" };

export function fixedTupleDestruct(pair: [Item, Item]): string {
	const [first] = pair;
	if (first) return first.name;
	return "";
}

export function destructWithDefault(xs: Item[]): string {
	const [first = fallback] = xs;
	if (first) return first.name;
	return "";
}

export function uninitLetStraightLineAssign(): string {
	let val: string;
	val = "ok";
	return val!;
}

export function redundantFullyAnnotatedArrow(): (s: string) => string {
	return ((s: string): string => s.toUpperCase()) as (s: string) => string;
}
`
		bag := _lint_ts(bad_src, &rules, alloc)
		defer diag.bag_destroy(&bag)
		// 2 X15004 (fixedTupleDestruct, destructWithDefault) + 2 X15008 (uninitLetStraightLineAssign, redundantFullyAnnotatedArrow)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_TS_NO_UNNECESSARY_CONDITION), 2)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_TS_NO_UNNECESSARY_TYPE_ASSERTION), 2)
	}
}

// =============================================================================
// Audit Hardening Regression Suite (P0-1..4, P1-1..8, P2/P3 #14..20)
// =============================================================================

@(test)
test_p0_1_x15008_contextual_call_new_await_tagged_template :: proc(t: ^testing.T) {
	alloc := context.allocator
	rules := _only_rule(.Ts_No_Unnecessary_Type_Assertion)

	// 1. All 7 P0-1 repros + tagged template + generic class constructor: MUST emit 0 X15008!
	clean_src := `
function identity<T>(x: T): T { return x; }
declare function create<T>(): T;
declare function parse<T>(s: string): T;
declare function fetchJson<T>(): Promise<T>;
declare function sql<T>(strings: TemplateStringsArray): T;
class Box<T> { constructor(public v?: T) {} }

export async function contextualAssertions() {
	const a = identity([]) as string[];
	const b = create() as string;
	const c = parse("x") as { id: number };
	const d = new Set() as Set<string>;
	const e = Promise.resolve([]) as Promise<string[]>;
	const f = [1, 2].map(() => []) as string[][];
	const g = (await fetchJson()) as { name: string };
	const h = sql` + "`SELECT 1`" + ` as { id: number }[];
	const i = new Box() as Box<string>;
	return { a, b, c, d, e, f, g, h, i };
}
`
	bag_clean := _lint_ts(clean_src, &rules, alloc)
	defer diag.bag_destroy(&bag_clean)
	testing.expect_value(t, _count_code(&bag_clean, lint_core.DIAG_X_LINT_TS_NO_UNNECESSARY_TYPE_ASSERTION), 0)

	// 2. Genuine redundant non-generic calls & explicit type-arg calls MUST STILL trigger X15008!
	bad_src := `
declare function getStr(): string;
declare function fetchStr(): Promise<string>;
function identity<T>(x: T): T { return x; }

export async function redundantCalls(s: string) {
	const a = getStr() as string;
	const b = (await fetchStr()) as string;
	const c = identity<string>(s) as string;
	return [a, b, c];
}
`
	bag_bad := _lint_ts(bad_src, &rules, alloc)
	defer diag.bag_destroy(&bag_bad)
	testing.expect_value(t, _count_code(&bag_bad, lint_core.DIAG_X_LINT_TS_NO_UNNECESSARY_TYPE_ASSERTION), 3)
}

@(test)
test_p0_2_x15008_definite_assignment_var_and_switch_dominance :: proc(t: ^testing.T) {
	alloc := context.allocator
	rules := _only_rule(.Ts_No_Unnecessary_Type_Assertion)

	// 1. Conditional/loop/try `var` and cross-case `switch` `let`: assignment does NOT dominate use -> 0 X15008!
	clean_src := `
export function testVar(cond: boolean): number {
	if (cond) {
		var x: string;
		x = "one";
	}
	return x!.length;
}

export function testVarInit(cond: boolean): number {
	if (cond) {
		var x: string = "one";
	}
	return x!.length;
}

export function testVarFor(n: number): number {
	for (let i = 0; i < n; i++) {
		var x: string;
		x = "one";
	}
	return x!.length;
}

export function testVarWhile(cond: boolean): number {
	while (cond) {
		var x: string;
		x = "one";
		break;
	}
	return x!.length;
}

export function testVarTry(): number {
	try {
		var x: string;
		x = "one";
	} catch {}
	return x!.length;
}

export function testSwitch(k: number): number {
	switch (k) {
		case 1:
			let y: string;
			y = "one";
			return y.length;
		case 2:
			return y!.length;
	}
	return 0;
}

export function testSelfRhs(): string {
	let z: string;
	z = z!.trim();
	return z;
}
`
	bag_clean := _lint_ts(clean_src, &rules, alloc)
	defer diag.bag_destroy(&bag_clean)
	testing.expect_value(t, _count_code(&bag_clean, lint_core.DIAG_X_LINT_TS_NO_UNNECESSARY_TYPE_ASSERTION), 0)

	// 2. Genuine dominating assignments in same block/case MUST STILL trigger X15008!
	bad_src := `
export function testStraightLine(): number {
	let z: string;
	z = "ok";
	return z!.length;
}

export function testSameIfBlock(cond: boolean): number {
	if (cond) {
		var x: string;
		x = "one";
		return x!.length;
	}
	return 0;
}

export function testSameSwitchCase(k: number): number {
	switch (k) {
		case 1:
			let y: string;
			y = "one";
			return y!.length;
	}
	return 0;
}
`
	bag_bad := _lint_ts(bad_src, &rules, alloc)
	defer diag.bag_destroy(&bag_bad)
	testing.expect_value(t, _count_code(&bag_bad, lint_core.DIAG_X_LINT_TS_NO_UNNECESSARY_TYPE_ASSERTION), 3)
}

@(test)
test_p0_3_x15003_asi_token_joining_autofix :: proc(t: ^testing.T) {
	alloc := context.allocator
	rules := _only_rule(.Ts_Await_Thenable)

	// 1. All ASI-hazardous leading tokens after unterminated statements must insert `;`!
	asi_src := `
async function asiHazards(n: number, fn: (x: unknown) => void) {
	const a = 42
	await (n + 1)
	const b = fn
	await (n + 1)
	const c = fn
	await [1, 2].length
	const d = fn
	await ` + "`hi`" + `
	const e = 42
	await /re/
	const f = 42
	await +1
	const g = 42
	await -1
	const h = fn
	await { x: 1 }
	return [a, b, c, d, e, f, g, h]
}
`
	bag := _lint_ts(asi_src, &rules, alloc)
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_TS_AWAIT_THENABLE), 8)

	fixed, changed := _apply_fixes(asi_src, &bag, .Include_Suggestions, alloc)
	defer if changed {
		delete(fixed, alloc)
	}
	testing.expect(t, changed)
	testing.expect(t, strings.contains(fixed, "const a = 42\n\t;(n + 1)"), "must guard `42\\n(n + 1)` with `;`")
	testing.expect(t, strings.contains(fixed, "const b = fn\n\t;(n + 1)"), "must guard `fn\\n(n + 1)` with `;`")
	testing.expect(t, strings.contains(fixed, "const c = fn\n\t;[1, 2].length"), "must guard `fn\\n[1, 2]` with `;`")
	testing.expect(t, strings.contains(fixed, "const d = fn\n\t;`hi`"), "must guard tagged template ASI with `;`")
	testing.expect(t, strings.contains(fixed, "const e = 42\n\t;/re/"), "must guard regex division ASI with `;`")
	testing.expect(t, strings.contains(fixed, "const f = 42\n\t;+1"), "must guard unary `+` ASI with `;`")
	testing.expect(t, strings.contains(fixed, "const g = 42\n\t;-1"), "must guard unary `-` ASI with `;`")
	testing.expect(t, strings.contains(fixed, "const h = fn\n\t;({ x: 1 })"), "must guard object-wrap parens with `;(`")

	// Fixed code must parse with 0 syntax errors and converge to 0 X15003 diagnostics!
	_expect_ts_parses_cleanly(t, fixed, "P0-3 ASI-guarded await autofix", alloc)

	re_bag := _lint_ts(fixed, &rules, alloc)
	defer diag.bag_destroy(&re_bag)
	testing.expect_value(t, _count_code(&re_bag, lint_core.DIAG_X_LINT_TS_AWAIT_THENABLE), 0)

	// 2. Braceless `if (cond)\n  await (n + 1)` and semicolon-terminated `const a = 42;\nawait (n + 1)` MUST NOT insert `;`!
	safe_src := `
async function noExtraSemi(cond: boolean, n: number) {
	const a = 42;
	await (n + 1);
	if (cond)
		await (n + 1);
	return a;
}
`
	bag2 := _lint_ts(safe_src, &rules, alloc)
	defer diag.bag_destroy(&bag2)
	testing.expect_value(t, _count_code(&bag2, lint_core.DIAG_X_LINT_TS_AWAIT_THENABLE), 2)
	fixed2, changed2 := _apply_fixes(safe_src, &bag2, .Include_Suggestions, alloc)
	defer if changed2 {
		delete(fixed2, alloc)
	}
	testing.expect(t, changed2)
	testing.expect(t, !strings.contains(fixed2, ";("), "must not insert spurious `;` after `;` or braceless `if`")
	testing.expect(t, strings.contains(fixed2, "if (cond)\n\t\t(n + 1);"))
}

@(test)
test_p0_4_x15007_using_and_await_using_protection :: proc(t: ^testing.T) {
	alloc := context.allocator
	rules := _only_rule(.Ts_Return_Await)

	// 1. `return await` inside blocks/loops with active `using` / `await using` MUST NOT be flagged!
	clean_src := `
interface Res { [Symbol.dispose](): void; }
interface AsyncRes { [Symbol.asyncDispose](): Promise<void>; }
declare function getRes(): Res;
declare function getAsyncRes(): AsyncRes;
declare function useRes(r: Res | AsyncRes): Promise<number>;

export async function withUsing(): Promise<number> {
	using r = getRes();
	return await useRes(r);
}

export async function withAwaitUsing(): Promise<number> {
	await using r = getAsyncRes();
	return await useRes(r);
}

export async function withNestedBlockUsing(cond: boolean): Promise<number> {
	using r = getRes();
	if (cond) {
		return await useRes(r);
	}
	return await useRes(r);
}

export async function withForOfUsing(items: Res[]): Promise<number> {
	for (using r of items) {
		return await useRes(r);
	}
	return 0;
}

export async function withForOfAwaitUsing(items: AsyncRes[]): Promise<number> {
	for (await using r of items) {
		return await useRes(r);
	}
	return 0;
}
`
	bag_clean := _lint_ts(clean_src, &rules, alloc)
	defer diag.bag_destroy(&bag_clean)
	testing.expect_value(t, _count_code(&bag_clean, lint_core.DIAG_X_LINT_TS_RETURN_AWAIT), 0)

	// 2. Closed inner `using` block does NOT protect outer return, and bare `return promise` inside `using` IS flagged!
	bad_src := `
interface Res { [Symbol.dispose](): void; }
declare function getRes(): Res;
declare function useRes(r: Res): Promise<number>;
declare function fetchVal(): Promise<number>;

export async function closedInnerUsing(): Promise<number> {
	{
		using r = getRes();
		void r;
	}
	return await fetchVal();
}

export async function bareReturnInUsing(): Promise<number> {
	using r = getRes();
	return useRes(r);
}
`
	bag_bad := _lint_ts(bad_src, &rules, alloc)
	defer diag.bag_destroy(&bag_bad)
	testing.expect_value(t, _count_code(&bag_bad, lint_core.DIAG_X_LINT_TS_RETURN_AWAIT), 2)
}

@(test)
test_p1_1_and_p1_2_switch_exhaustiveness_bool_and_neg_bigint :: proc(t: ^testing.T) {
	alloc := context.allocator
	rules := _only_rule(.Ts_Switch_Exhaustiveness)

	clean_src := `
type Sign = -1n | 0n | 1n;

export function dispatchTable(a: number, b: number): number {
	switch (true) {
		case a > 0: return 1;
		case b > 0: return 2;
	}
	switch (false) {
		case a > 0: return -1;
	}
	return 0;
}

export function exhaustiveBigInt(s: Sign): string {
	switch (s) {
		case -1n: return "neg";
		case 0n: return "zero";
		case 1n: return "pos";
	}
}
`
	bag_clean := _lint_ts(clean_src, &rules, alloc)
	defer diag.bag_destroy(&bag_clean)
	testing.expect_value(t, _count_code(&bag_clean, lint_core.DIAG_X_LINT_TS_SWITCH_EXHAUSTIVENESS), 0)

	bad_src := `
type Sign = -1n | 0n | 1n;

export function missingBool(flag: boolean): number {
	switch (flag) {
		case true: return 1;
	}
	return 0;
}

export function missingNegBigInt(s: Sign): string {
	switch (s) {
		case 0n: return "zero";
		case 1n: return "pos";
	}
	return "";
}
`
	bag_bad := _lint_ts(bad_src, &rules, alloc)
	defer diag.bag_destroy(&bag_bad)
	testing.expect_value(t, _count_code(&bag_bad, lint_core.DIAG_X_LINT_TS_SWITCH_EXHAUSTIVENESS), 2)
}

@(test)
test_p1_3_this_prop_closure_mutation_x15004_x15008 :: proc(t: ^testing.T) {
	alloc := context.allocator
	rules := _only_rule(.Ts_No_Unnecessary_Condition)
	rules.severities[.Ts_No_Unnecessary_Type_Assertion] = lint_core.ALL_RULES[.Ts_No_Unnecessary_Type_Assertion].default_severity

	clean_src := `
class Connection {
	open = true;
	val: string | null = "ok";

	run(cb: (fn: () => void) => void): number {
		this.open = true;
		this.val = "hello";
		cb(() => {
			this.open = false;
			this.val = null;
		});
		if (this.open) {
			return this.val!.length;
		}
		return 0;
	}
}
`
	bag_clean := _lint_ts(clean_src, &rules, alloc)
	defer diag.bag_destroy(&bag_clean)
	testing.expect_value(t, _count_code(&bag_clean, lint_core.DIAG_X_LINT_TS_NO_UNNECESSARY_CONDITION), 0)
	testing.expect_value(t, _count_code(&bag_clean, lint_core.DIAG_X_LINT_TS_NO_UNNECESSARY_TYPE_ASSERTION), 0)

	// Control: always-truthy `this.alwaysObj` and unmutated `this.open = true; if (this.open)` MUST still flag!
	bad_src := `
class Plain {
	open = true;
	alwaysObj: { x: number } = { x: 1 };

	check(): number {
		this.open = true;
		if (this.open) {
			if (this.alwaysObj) {
				return this.alwaysObj.x;
			}
		}
		return 0;
	}
}
`
	bag_bad := _lint_ts(bad_src, &rules, alloc)
	defer diag.bag_destroy(&bag_bad)
	testing.expect_value(t, _count_code(&bag_bad, lint_core.DIAG_X_LINT_TS_NO_UNNECESSARY_CONDITION), 2)
}

@(test)
test_p1_4_and_p2_14_15_20_unnecessary_condition_hardening :: proc(t: ^testing.T) {
	alloc := context.allocator
	rules := _only_rule(.Ts_No_Unnecessary_Condition)
	rules.severities[.Ts_No_Misused_Promises] = lint_core.ALL_RULES[.Ts_No_Misused_Promises].default_severity

	// 1. P1-4 (`!obj`, `!!obj`), #15 (`void 0`), #20 (`if (o1 && o2)` no dup, `if (f1 || f2)` no dup)
	bad_src := `
interface Item { id: number; }
interface NonEmptyGeneric<T> { val: T; }

export function testBad(
	obj: Item,
	o1: Item,
	o2: Item,
	f1: null,
	f2: null,
	n: number,
	neg: NonEmptyGeneric<string>,
) {
	if (!obj) {}
	if (!!obj) {}
	if (n === void 0) {}
	if (n !== void 0) {}
	if (o1 && o2) {}
	if (f1 || f2) {}
	if (neg) {}
}
`
	bag_bad := _lint_ts(bad_src, &rules, alloc)
	defer diag.bag_destroy(&bag_bad)
	// !obj (1) + !!obj (2) + n === void 0 (3) + n !== void 0 (4) + o1 (5, no dup on o1&&o2) + f1 (6, no dup on f1||f2) + neg (7)
	testing.expect_value(t, _count_code(&bag_bad, lint_core.DIAG_X_LINT_TS_NO_UNNECESSARY_CONDITION), 7)

	// 2. FP guards: EmptyGeneric<T> (#14), nullable `!maybeObj`, `maybeNum === void 0`, and `!promise` dedup with X15002!
	clean_src := `
interface Item { id: number; }
interface EmptyGeneric<T> {}

export function testClean(
	eg: EmptyGeneric<string>,
	maybeObj: Item | null,
	maybeNum: number | undefined,
	p: Promise<void>,
) {
	if (eg) {}
	if (!maybeObj) {}
	if (maybeNum === void 0) {}
	if (!p) {}
}
`
	bag_clean := _lint_ts(clean_src, &rules, alloc)
	defer diag.bag_destroy(&bag_clean)
	testing.expect_value(t, _count_code(&bag_clean, lint_core.DIAG_X_LINT_TS_NO_UNNECESSARY_CONDITION), 0)
	testing.expect_value(t, _count_code(&bag_clean, lint_core.DIAG_X_LINT_TS_NO_MISUSED_PROMISES), 1)
}

@(test)
test_p1_5_and_p2_16_floating_promises_logical_and_for :: proc(t: ^testing.T) {
	alloc := context.allocator
	rules := _only_rule(.Ts_No_Floating_Promises)

	bad_src := `
declare function fetchData(): Promise<void>;
declare function maybeFetch(): Promise<void> | null;

export function testBad() {
	maybeFetch() ?? void 0;
	maybeFetch() || fetchData().catch(() => {});
	maybeFetch() && fetchData().catch(() => {});
	maybeFetch() && void 0;
	for (fetchData(); false; ) {}
	for (let i = 0; i < 1; fetchData()) {}
}
`
	bag_bad := _lint_ts(bad_src, &rules, alloc)
	defer diag.bag_destroy(&bag_bad)
	testing.expect_value(t, _count_code(&bag_bad, lint_core.DIAG_X_LINT_TS_NO_FLOATING_PROMISES), 6)

	clean_src := `
declare function fetchData(): Promise<void>;

export function testClean(cond: boolean, maybeP: Promise<void> | undefined) {
	cond && fetchData().catch(() => {});
	cond && void fetchData();
	maybeP && maybeP.catch(() => {});
	fetchData().catch(() => {}) || fetchData().catch(() => {});
	for (void fetchData(); false; void fetchData()) {}
}
`
	bag_clean := _lint_ts(clean_src, &rules, alloc)
	defer diag.bag_destroy(&bag_clean)
	testing.expect_value(t, _count_code(&bag_clean, lint_core.DIAG_X_LINT_TS_NO_FLOATING_PROMISES), 0)
}

@(test)
test_p1_6_p1_7_p2_17_misused_promises_expansion :: proc(t: ^testing.T) {
	alloc := context.allocator
	rules := _only_rule(.Ts_No_Misused_Promises)

	// 1. P1-6 (`if (cond && fetchData())`, `if (cond || fetchData())`)
	{
		src := `
declare function fetchData(): Promise<number>;
export function f(cond: boolean) {
	if (cond && fetchData()) {}
	if (cond || fetchData()) {}
}
`
		bag := _lint_ts(src, &rules, alloc)
		defer diag.bag_destroy(&bag)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_TS_NO_MISUSED_PROMISES), 2)
	}

	// 2. P1-7(a): Conditional_Expr, Logical_Expr, Computed_Member_Expr, Private_Field_Expr call args
	{
		src := `
declare function runVoid(cb: () => void): void;
class Holder {
	#asyncFn = async () => {};
	test(cond: boolean, optCb: (() => void) | undefined, map: Record<string, () => Promise<void>>) {
		runVoid(cond ? async () => {} : () => {});
		runVoid(optCb ?? (async () => {}));
		runVoid(map["click"]);
		runVoid(this.#asyncFn);
	}
}
`
		bag := _lint_ts(src, &rules, alloc)
		defer diag.bag_destroy(&bag)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_TS_NO_MISUSED_PROMISES), 4)
	}

	// 3. P1-7(b): Object_Expr properties & shorthand async methods in var-decl and call-arg
	{
		src := `
interface VoidCbs {
	onDone: () => void;
	onSave(): void;
}
declare function registerCbs(cbs: VoidCbs): void;
export function testObjs() {
	const cbs: VoidCbs = {
		onDone: async () => {},
		async onSave() {},
	};
	registerCbs({
		onDone: async () => {},
		async onSave() {},
	});
	return cbs;
}
`
		bag := _lint_ts(src, &rules, alloc)
		defer diag.bag_destroy(&bag)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_TS_NO_MISUSED_PROMISES), 4)
	}

	// 4. P1-7(c): Return_Stmt returning async function where enclosing function returns () => void
	{
		src := `
export function makeVoidFn(): () => void {
	return async () => {};
}
`
		bag := _lint_ts(src, &rules, alloc)
		defer diag.bag_destroy(&bag)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_TS_NO_MISUSED_PROMISES), 1)
	}

	// 5. P1-7(d): class D implements VoidCbs { async onDone() {} }
	{
		src := `
interface VoidCbs {
	onDone: () => void;
	onSave(): void;
}
export class ImplBad implements VoidCbs {
	async onDone() {}
	onSave = async () => {};
}
`
		bag := _lint_ts(src, &rules, alloc)
		defer diag.bag_destroy(&bag)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_TS_NO_MISUSED_PROMISES), 2)
	}

	// 6. P1-7(e): `{ ...promise }` spread of Promise inside Object_Expr
	{
		src := `
declare function fetchData(): Promise<{ a: number }>;
export function testSpread() {
	return { ...fetchData() };
}
`
		bag := _lint_ts(src, &rules, alloc)
		defer diag.bag_destroy(&bag)
		testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_TS_NO_MISUSED_PROMISES), 1)
	}

	// 2. FP guards: value-producing `cond && fetchData()`, Promise-allowing interfaces, non-Promise spreads!
	clean_src := `
declare function fetchData(): Promise<number>;
interface AsyncCbs {
	onDone: () => void | Promise<void>;
	onSave(): Promise<void>;
}
declare function registerAsync(cbs: AsyncCbs): void;

export function testClean(cond: boolean, obj: { a: number }) {
	const p = cond && fetchData();
	const cbs: AsyncCbs = {
		onDone: async () => {},
		async onSave() {},
	};
	registerAsync({
		onDone: async () => {},
		async onSave() {},
	});
	const ok = { ...obj };
	return [p, cbs, ok];
}

export function makeAsyncFn(): () => Promise<void> {
	return async () => {};
}

export class ImplGood implements AsyncCbs {
	async onDone() {}
	async onSave() {}
}
`
	bag_clean := _lint_ts(clean_src, &rules, alloc)
	defer diag.bag_destroy(&bag_clean)
	testing.expect_value(t, _count_code(&bag_clean, lint_core.DIAG_X_LINT_TS_NO_MISUSED_PROMISES), 0)

	// 3. #17: JSX class component (`construct_sigs` + instance `.props` / constructor param)
	tsx_src := `
declare namespace JSX {
	interface Element {}
	interface IntrinsicElements {}
}
declare class Component<P> {
	props: P;
	constructor(props: P);
}
class VoidClassBtn extends Component<{ onClick: () => void }> {}
class AsyncClassBtn extends Component<{ onClick: () => void | Promise<void> }> {}

export function render() {
	const bad = <VoidClassBtn onClick={async () => {}} />;
	const good = <AsyncClassBtn onClick={async () => {}} />;
	return [bad, good];
}
`
	tsx_bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&tsx_bag, {unlimited = true}, alloc), .None)
	defer diag.bag_destroy(&tsx_bag)
	lint_single_ts_source(tsx_src, "/comp.tsx", Type_Aware_Options{rules = &rules}, &tsx_bag, nil, alloc)
	testing.expect_value(t, _count_code(&tsx_bag, lint_core.DIAG_X_LINT_TS_NO_MISUSED_PROMISES), 1)
}

@(test)
test_p1_8_unchecked_index_later_assign_and_nested_destructuring :: proc(t: ^testing.T) {
	alloc := context.allocator
	rules := _only_rule(.Ts_No_Unnecessary_Condition)

	clean_src := `
interface Item { name: string; }

export function testUnchecked(
	arr: Item[],
	matrix: Item[][],
	rec: { a: Record<string, Item> },
	bag: { items: Item[] },
): string {
	let item: Item;
	item = arr[0];
	if (item) return item.name;

	const [[cell]] = matrix;
	if (cell) return cell.name;

	const { a: { sub } } = rec;
	if (sub) return sub.name;

	const { items: [first] } = bag;
	if (first) return first.name;

	return "";
}
`
	bag_clean := _lint_ts(clean_src, &rules, alloc)
	defer diag.bag_destroy(&bag_clean)
	testing.expect_value(t, _count_code(&bag_clean, lint_core.DIAG_X_LINT_TS_NO_UNNECESSARY_CONDITION), 0)

	// Control: guaranteed nested object property MUST still fire X15004!
	bad_src := `
interface Item { name: string; }
export function testFixed(fixed: { a: { sub: Item } }): string {
	const { a: { sub } } = fixed;
	if (sub) return sub.name;
	return "";
}
`
	bag_bad := _lint_ts(bad_src, &rules, alloc)
	defer diag.bag_destroy(&bag_bad)
	testing.expect_value(t, _count_code(&bag_bad, lint_core.DIAG_X_LINT_TS_NO_UNNECESSARY_CONDITION), 1)
}

@(test)
test_p2_18_return_await_arrow_expr_and_non_thenable_dedup :: proc(t: ^testing.T) {
	alloc := context.allocator

	// 1. Expression-bodied async arrow `async () => await p()` triggers W[X15007] with Safe fix.
	rules_ret := _only_rule(.Ts_Return_Await)
	arrow_src := `
declare function fetchVal(): Promise<number>;
export const f = async () => await fetchVal();
`
	bag_arrow := _lint_ts(arrow_src, &rules_ret, alloc)
	defer diag.bag_destroy(&bag_arrow)
	testing.expect_value(t, _count_code(&bag_arrow, lint_core.DIAG_X_LINT_TS_RETURN_AWAIT), 1)
	fixed, changed := _apply_fixes(arrow_src, &bag_arrow, .Safe_Only, alloc)
	defer if changed {
		delete(fixed, alloc)
	}
	testing.expect(t, changed)
	testing.expect(t, strings.contains(fixed, "async () => fetchVal();"))

	// 2. Non-thenable `return await 42` / `async () => await 42`: owned by E[X15003], NO duplicate W[X15007]!
	both_rules := _only_rule(.Ts_Return_Await)
	both_rules.severities[.Ts_Await_Thenable] = lint_core.ALL_RULES[.Ts_Await_Thenable].default_severity
	non_then_src := `
export async function f() {
	return await 42;
}
export const g = async () => await 42;
`
	bag_both := _lint_ts(non_then_src, &both_rules, alloc)
	defer diag.bag_destroy(&bag_both)
	testing.expect_value(t, _count_code(&bag_both, lint_core.DIAG_X_LINT_TS_AWAIT_THENABLE), 2)
	testing.expect_value(t, _count_code(&bag_both, lint_core.DIAG_X_LINT_TS_RETURN_AWAIT), 0)
}

@(test)
test_p2_19_base_to_string_shadowed_arrays_tuples_optional_tostring :: proc(t: ^testing.T) {
	alloc := context.allocator
	rules := _only_rule(.Ts_No_Base_To_String)

	// 1. Shadowed `String`, arrays of primitives/Dates, and valid callable non-optional `toString` -> 0 X15006!
	clean_src := `
interface PlainObj { a: number; }
interface GoodStr1 { toString(): string; }
interface GoodStr2 { toString: () => string; }

export function testClean(
	String: (x: PlainObj) => string,
	o: PlainObj,
	nums: number[],
	tup: [string, number],
	g1: GoodStr1,
	g2: GoodStr2,
) {
	const a = String(o);
	const b = ` + "`${nums} ${tup} ${g1} ${g2}`" + `;
	return [a, b];
}
`
	bag_clean := _lint_ts(clean_src, &rules, alloc)
	defer diag.bag_destroy(&bag_clean)
	testing.expect_value(t, _count_code(&bag_clean, lint_core.DIAG_X_LINT_TS_NO_BASE_TO_STRING), 0)

	// 2. Global `String(o)`, `Array<PlainObj>`, `[string, PlainObj]` tuple, optional/non-callable `toString` -> 6 X15006!
	bad_src := `
interface PlainObj { a: number; }
interface OptToStr { toString?: () => string; }
interface NonCallableToStr { toString: number; }
interface NullableToStr { toString: (() => string) | undefined; }

export function testBad(
	o: PlainObj,
	arr: PlainObj[],
	tup: [string, PlainObj],
	opt: OptToStr,
	nc: NonCallableToStr,
	nu: NullableToStr,
) {
	const s1 = String(o);
	const s2 = ` + "`${arr}`" + `;
	const s3 = ` + "`${tup}`" + `;
	const s4 = ` + "`${opt}`" + `;
	const s5 = ` + "`${nc}`" + `;
	const s6 = ` + "`${nu}`" + `;
	return [s1, s2, s3, s4, s5, s6];
}
`
	bag_bad := _lint_ts(bad_src, &rules, alloc)
	defer diag.bag_destroy(&bag_bad)
	testing.expect_value(t, _count_code(&bag_bad, lint_core.DIAG_X_LINT_TS_NO_BASE_TO_STRING), 6)
}

@(test)
test_rt1_await_member_mutation_class_this_scope_and_negated_logical_dedup :: proc(t: ^testing.T) {
	alloc := context.allocator
	rules := lint_core.default_rule_config()

	// 1. Mutable object property re-checked after `await` must NOT FP (`tischtennis` partner.ts),
	//    while a genuinely non-nullable property after `await` STILL flags X15004!
	await_src := `
interface Group { parent: Group | null; required: { x: number }; }
async function load(): Promise<void> {}

export async function loadPartner(parent: Group): Promise<number> {
	if (!parent.parent) return 0;
	await load();
	if (!parent.parent) return 1;
	if (!parent.required) return 2;
	return 3;
}
`
	bag_await := _lint_ts(await_src, &rules, alloc)
	defer diag.bag_destroy(&bag_await)
	testing.expect_value(t, _count_code(&bag_await, lint_core.DIAG_X_LINT_TS_NO_UNNECESSARY_CONDITION), 1)

	// 2. `this.<prop>` closure mutation in Class A must NOT silence Class UnrelatedB in the same file.
	this_scope_src := `
export class A {
	flag = false;
	setup(cb: (fn: () => void) => void) {
		this.flag = false;
		cb(() => { this.flag = true; });
		if (this.flag) return 1;
		return 0;
	}
}

export class UnrelatedB {
	status: string | null = null;
	check(): number {
		this.status = "ready";
		if (this.status !== null) {
			return this.status!.length;
		}
		return 0;
	}
}
`
	bag_this := _lint_ts(this_scope_src, &rules, alloc)
	defer diag.bag_destroy(&bag_this)
	testing.expect_value(t, _count_code(&bag_this, lint_core.DIAG_X_LINT_TS_NO_UNNECESSARY_CONDITION), 1)
	testing.expect_value(t, _count_code(&bag_this, lint_core.DIAG_X_LINT_TS_NO_UNNECESSARY_TYPE_ASSERTION), 1)

	// 3. `if (!(o1 && o2))` emits 1 deduplicated X15004 (not 2).
	neg_log_src := `
export function f(o1: { a: number }, o2: { b: number }): number {
	if (!(o1 && o2)) return 1;
	return 0;
}
`
	bag_neg := _lint_ts(neg_log_src, &rules, alloc)
	defer diag.bag_destroy(&bag_neg)
	testing.expect_value(t, _count_code(&bag_neg, lint_core.DIAG_X_LINT_TS_NO_UNNECESSARY_CONDITION), 1)
}

// =============================================================================
// Rule 11: react/no-leaked-conditional-rendering (X14811)
// =============================================================================

@(private = "file", require_results)
_lint_tsx :: proc(
	src: string,
	rules: ^lint_core.Rule_Config,
	alloc: mem.Allocator,
	scratch: ^arena.Arena = nil,
) -> diag.Diag_Bag {
	bag: diag.Diag_Bag
	_ = diag.bag_init(&bag, diag.Bag_Options{unlimited = true}, alloc)
	lint_single_ts_source(src, "/test.tsx", Type_Aware_Options{rules = rules}, &bag, scratch, alloc)
	return bag
}

@(test)
test_react_no_leaked_conditional_rendering_positives_and_fixes :: proc(t: ^testing.T) {
	alloc := context.allocator
	rules := _only_rule(.React_No_Leaked_Conditional_Rendering)

	// 1. Classic `{items.length && <List />}` + `.Suggestion` autofix verification.
	len_src := `
declare function List(): any;
export function App({ items }: { items: string[] }) {
	return <div>{items.length && <List />}</div>;
}
`
	len_bag := _lint_tsx(len_src, &rules, alloc)
	defer diag.bag_destroy(&len_bag)
	testing.expect_value(t, _count_code(&len_bag, lint_core.DIAG_X_LINT_REACT_NO_LEAKED_CONDITIONAL_RENDERING), 1)
	if len(len_bag.items) == 1 {
		d := &len_bag.items[0]
		testing.expect_value(t, d.severity, diag.Severity.Warning)
		testing.expect_value(t, d.tag, "react/no-leaked-conditional-rendering")
		safety, has_fix := diag.diag_fix_safety(d)
		testing.expect(t, has_fix)
		testing.expect_value(t, safety, diag.Fix_Safety.Suggestion)
	}
	// Must NOT apply under `.Safe_Only`, MUST apply under `.Include_Suggestions`.
	_, safe_changed := _apply_fixes(len_src, &len_bag, .Safe_Only, alloc)
	testing.expect(t, !safe_changed)
	fixed_len, len_changed := _apply_fixes(len_src, &len_bag, .Include_Suggestions, alloc)
	defer if len_changed {
		delete(fixed_len, alloc)
	}
	testing.expect(t, len_changed)
	testing.expect(t, strings.contains(fixed_len, "<div>{Boolean(items.length) && <List />}</div>"))

	// 2. Numeric & bigint variants: number, number | undefined, number | null, bigint, number | string.
	variants_src := `
declare function Badge(): any;
export function Variants(
	count: number,
	maybeCount: number | undefined,
	nullCount: number | null,
	big: bigint,
	numOrStr: number | string,
) {
	return (
		<div>
			{count && <Badge />}
			{maybeCount && <Badge />}
			{nullCount && <Badge />}
			{big && <Badge />}
			{numOrStr && <Badge />}
		</div>
	);
}
`
	var_bag := _lint_tsx(variants_src, &rules, alloc)
	defer diag.bag_destroy(&var_bag)
	testing.expect_value(t, _count_code(&var_bag, lint_core.DIAG_X_LINT_REACT_NO_LEAKED_CONDITIONAL_RENDERING), 5)

	// 3. Chained `&&` (`flag && items.length && <List />`, `count && items.length && <List />`),
	//    parenthesized LHS, JSX fragment, right-nested `&&`, ternary branch `&&`, fallback `|| &&`, nested JSX.
	chained_src := `
declare function List(): any;
declare function Badge(): any;
export function Chained(flag: boolean, count: number, items: string[], fallback: string) {
	const a = <div>{flag && items.length && <List />}</div>;
	const b = <div>{count && items.length && <List />}</div>;
	const c = <>{count && <span />}</>;
	const d = <div>{(count) && <Badge />}</div>;
	const e = <div>{(count + 1) && <Badge />}</div>;
	const f = <div>{flag && (items.length && <List />)}</div>;
	const g = <div>{flag ? (count && <Badge />) : null}</div>;
	const h = <div>{fallback || (count && <Badge />)}</div>;
	const i = <div>{flag && <section>{count && <Badge />}</section>}</div>;
	return [a, b, c, d, e, f, g, h, i];
}
`
	chain_bag := _lint_tsx(chained_src, &rules, alloc)
	defer diag.bag_destroy(&chain_bag)
	// a:1 (items.length), b:2 (count, items.length), c:1, d:1, e:1, f:1, g:1, h:1, i:1 => 10 total.
	testing.expect_value(t, _count_code(&chain_bag, lint_core.DIAG_X_LINT_REACT_NO_LEAKED_CONDITIONAL_RENDERING), 10)
	fixed_chain, chain_changed := _apply_fixes(chained_src, &chain_bag, .Include_Suggestions, alloc)
	defer if chain_changed {
		delete(fixed_chain, alloc)
	}
	testing.expect(t, chain_changed)
	testing.expect(t, strings.contains(fixed_chain, "{flag && Boolean(items.length) && <List />}"))
	testing.expect(t, strings.contains(fixed_chain, "{Boolean(count) && Boolean(items.length) && <List />}"))
	testing.expect(t, strings.contains(fixed_chain, "<>{Boolean(count) && <span />}</>"))
	testing.expect(t, strings.contains(fixed_chain, "{Boolean(count) && <Badge />}"))
	testing.expect(t, strings.contains(fixed_chain, "{Boolean(count + 1) && <Badge />}"))
}

@(test)
test_react_no_leaked_conditional_rendering_zero_false_positives :: proc(t: ^testing.T) {
	alloc := context.allocator
	rules := _only_rule(.React_No_Leaked_Conditional_Rendering)

	safe_tsx := `
interface User { name: string; }
declare function List(): any;
declare function Badge(): any;
declare function Modal(): any;
declare function Alert(props: { children?: any }): any;
declare function Profile(props: { user: User }): any;
declare function View(): any;
declare function Icon(): any;
declare function Comp(props: { icon?: any }): any;

export function SafeCases(
	items: string[],
	count: number,
	ready: boolean,
	isOpen: boolean,
	maybeBool: boolean | undefined,
	nullBool: boolean | null,
	errorMsg: string | null,
	optStr: string | undefined,
	user: User | undefined,
	obj: object,
	fn: () => void,
	sym: symbol,
	anyVal: any,
	unknownVal: unknown,
	nonZero: 1 | 2,
	narrowable: 0 | 1 | 2,
) {
	const narrowed = narrowable !== 0 ? <div>{narrowable && <Badge />}</div> : null;
	return (
		<div>
			{items.length > 0 && <List />}
			{Boolean(count) && <Badge />}
			{!!count && <Badge />}
			{isOpen && <Modal />}
			{maybeBool && <Modal />}
			{nullBool && <Modal />}
			{true && <Modal />}
			{false && <Modal />}
			{errorMsg && <Alert>{errorMsg}</Alert>}
			{optStr && <Alert>{optStr}</Alert>}
			{"" && <Alert />}
			{user && <Profile user={user} />}
			{items && <List />}
			{obj && <View />}
			{fn && <View />}
			{sym && <View />}
			{anyVal && <View />}
			{unknownVal && <View />}
			{null && <View />}
			{undefined && <View />}
			<button disabled={count && ready} />
			<Comp icon={count && <Icon />} />
			{count ? <Badge /> : null}
			{1 && <Badge />}
			{-1 && <Badge />}
			{1n && <Badge />}
			{nonZero && <Badge />}
			{count}
			{narrowed}
		</div>
	);
}
`
	safe_bag := _lint_tsx(safe_tsx, &rules, alloc)
	defer diag.bag_destroy(&safe_bag)
	testing.expect_value(t, _count_code(&safe_bag, lint_core.DIAG_X_LINT_REACT_NO_LEAKED_CONDITIONAL_RENDERING), 0)

	// Non-JSX `.ts` files must emit 0 warnings and incur zero JSX walk overhead.
	plain_ts := `
export function nonJsx(count: number, doSomething: () => void) {
	return count && doSomething();
}
`
	ts_bag := _lint_ts(plain_ts, &rules, alloc)
	defer diag.bag_destroy(&ts_bag)
	testing.expect_value(t, _count_code(&ts_bag, lint_core.DIAG_X_LINT_REACT_NO_LEAKED_CONDITIONAL_RENDERING), 0)
}

@(test)
test_react_no_leaked_conditional_rendering_advanced_types_and_multifile :: proc(t: ^testing.T) {
	alloc := context.allocator
	rules := _only_rule(.React_No_Leaked_Conditional_Rendering)

	// 1. Zero literals (0, -0, NaN, 0n), type alias, branded numeric intersection,
	//    constrained generics, and numeric enums (with 0 vs without 0).
	adv_src := `
declare function Badge(): any;
type Count = number;
type BrandedNum = number & { readonly __brand: "UserId" };
type BrandedStr = string & { readonly __brand: "Email" };
enum ZeroEnum { Idle = 0, Active = 1 }
enum NonZeroEnum { Ok = 200, Created = 201 }

export function LiteralsAndTypes(
	aliasCount: Count,
	brandedNum: BrandedNum,
	brandedStr: BrandedStr,
	zeroEnum: ZeroEnum,
	nonZeroEnum: NonZeroEnum,
) {
	return (
		<div>
			{0 && <Badge />}
			{-0 && <Badge />}
			{NaN && <Badge />}
			{0n && <Badge />}
			{aliasCount && <Badge />}
			{brandedNum && <Badge />}
			{zeroEnum && <Badge />}
			{brandedStr && <Badge />}
			{nonZeroEnum && <Badge />}
		</div>
	);
}

export function GenericNum<T extends number>(v: T) {
	return <div>{v && <Badge />}</div>;
}

export function GenericUnconstrained<T>(v: T) {
	return <div>{v && <Badge />}</div>;
}

export function GenericStr<T extends string>(v: T) {
	return <div>{v && <Badge />}</div>;
}
`
	adv_bag := _lint_tsx(adv_src, &rules, alloc)
	defer diag.bag_destroy(&adv_bag)
	// 0, -0, NaN, 0n, aliasCount, brandedNum, zeroEnum, GenericNum<T extends number> => 8 warnings.
	// brandedStr, nonZeroEnum, GenericUnconstrained, GenericStr => 0 warnings.
	testing.expect_value(t, _count_code(&adv_bag, lint_core.DIAG_X_LINT_REACT_NO_LEAKED_CONDITIONAL_RENDERING), 8)

	// 2. Multi-file program (non-JSX `.ts` exporting `count` + `.tsx` consuming it) with scratch_arena.
	files := [2]program.Memory_File{
		{
			path    = "/src/state.ts",
			content = "export const count: number = 0;\nexport const label: string = 'ok';\nexport const nonJsx = count && label;\n",
		},
		{
			path    = "/src/App.tsx",
			content = "import { count, label } from './state';\ndeclare function Badge(): any;\nexport function App() {\n\treturn <div>{count && <Badge />}{label && <Badge />}</div>;\n}\n",
		},
	}
	roots := [2]string{"/src/state.ts", "/src/App.tsx"}
	cfg := program.default_load_config()
	cfg.emit_unresolved_module_diags = false

	prog, _ := program.program_load_memory(files[:], roots[:], cfg, alloc)
	testing.expect(t, prog != nil)
	if prog == nil {
		return
	}
	defer program.program_destroy(prog)

	scratch: arena.Arena
	arena_err := arena.init(&scratch, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 1 * mem.Megabyte,
	})
	testing.expect(t, arena_err == nil)
	defer arena.destroy(&scratch)

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {unlimited = true}, alloc), .None)
	defer diag.bag_destroy(&bag)

	lint_checked_program(prog, Type_Aware_Options{rules = &rules}, &bag, &scratch, alloc)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_REACT_NO_LEAKED_CONDITIONAL_RENDERING), 1)
	fixed_app, app_changed := _apply_fixes(files[1].content, &bag, .Include_Suggestions, alloc)
	defer if app_changed {
		delete(fixed_app, alloc)
	}
	testing.expect(t, app_changed)
	testing.expect(t, strings.contains(fixed_app, "{Boolean(count) && <Badge />}"))
}

@(test)
test_rt_p2_7_and_p3_9_react_leaked_cond_coalesce_and_summary :: proc(t: ^testing.T) {
	alloc := context.allocator
	rules := _only_rule(.React_No_Leaked_Conditional_Rendering)

	// P3-9: Rule summary accurately reports numeric/bigint/NaN (not string).
	summary := lint_core.ALL_RULES[.React_No_Leaked_Conditional_Rendering].summary
	testing.expect(t, strings.contains(summary, "numeric/bigint/NaN"))
	testing.expect(t, !strings.contains(summary, "numeric/string/NaN"))

	// P2-7: `0 ?? <Fallback />` evaluates to `0` and leaks `"0"` into DOM -> MUST flag LHS of `??`!
	// By contrast, `0 || <Fallback />` falls through to `<Fallback />` -> MUST NOT flag LHS of `||`!
	src := `
declare function Badge(): any;
declare function Fallback(): any;
export function CoalesceCases(count: number, maybe: number | null) {
	return (
		<div>
			{(count && <Badge />) ?? <Fallback />}
			{maybe ?? (count && <Badge />)}
			{(count && <Badge />) || <Fallback />}
			{count ?? <Fallback />}
		</div>
	);
}
`
	bag := _lint_tsx(src, &rules, alloc)
	defer diag.bag_destroy(&bag)
	// Line 1: count in `(count && <Badge />) ?? <Fallback />` -> 1
	// Line 2: count in `maybe ?? (count && <Badge />)` -> 1
	// Line 3: `(count && <Badge />) || <Fallback />` -> 0 (|| catches 0)
	// Line 4: `count ?? <Fallback />` -> 0 (no &&)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_REACT_NO_LEAKED_CONDITIONAL_RENDERING), 2)

	fixed, changed := _apply_fixes(src, &bag, .Include_Suggestions, alloc)
	defer if changed {
		delete(fixed, alloc)
	}
	testing.expect(t, changed)
	testing.expect(t, strings.contains(fixed, "{(Boolean(count) && <Badge />) ?? <Fallback />}"))
	testing.expect(t, strings.contains(fixed, "{maybe ?? (Boolean(count) && <Badge />)}"))
}

@(test)
test_react_no_leaked_cond_deep_logical_chain_no_crash :: proc(t: ^testing.T) {
	alloc := context.allocator
	rules := _only_rule(.React_No_Leaked_Conditional_Rendering)

	// Deep 2,000-chained left-associative `a && a && ... && <span />` must NEVER stack-overflow.
	// Place a leaking `count` at the very start (deepest left leaf) to also verify iterative spine peeling.
	b: strings.Builder
	strings.builder_init(&b, 0, 16384, alloc)
	defer strings.builder_destroy(&b)
	strings.write_string(&b, "export function Deep(a: boolean, count: number) {\n\treturn <div>{count")
	for _ in 0 ..< 2000 {
		strings.write_string(&b, " && a")
	}
	strings.write_string(&b, " && <span />}</div>;\n}\n")

	bag := _lint_tsx(strings.to_string(b), &rules, alloc)
	defer diag.bag_destroy(&bag)
	testing.expect_value(t, _count_code(&bag, lint_core.DIAG_X_LINT_REACT_NO_LEAKED_CONDITIONAL_RENDERING), 1)
}

@(test)
test_react_no_leaked_cond_framework_gating :: proc(t: ^testing.T) {
	alloc := context.allocator
	rules_only := _only_rule(.React_No_Leaked_Conditional_Rendering)
	rules_default := lint_core.default_rule_config()

	// 1. SolidJS `.tsx` -> 0 X14811 diagnostics (both rule-only and default rule sets).
	solid_src := `
import { createSignal } from "solid-js";
export function Counter() {
	const [count] = createSignal(0);
	const n: number = count();
	return <div>{n && <span />}</div>;
}
`
	solid_bag1 := _lint_tsx(solid_src, &rules_only, alloc)
	defer diag.bag_destroy(&solid_bag1)
	testing.expect_value(t, _count_code(&solid_bag1, lint_core.DIAG_X_LINT_REACT_NO_LEAKED_CONDITIONAL_RENDERING), 0)

	solid_bag2 := _lint_tsx(solid_src, &rules_default, alloc)
	defer diag.bag_destroy(&solid_bag2)
	testing.expect_value(t, _count_code(&solid_bag2, lint_core.DIAG_X_LINT_REACT_NO_LEAKED_CONDITIONAL_RENDERING), 0)

	// 2. SolidJS `import = require("solid-js")` external module reference -> 0 X14811 diagnostics.
	solid_eq_src := `
import Solid = require("solid-js");
export function Counter(count: number) {
	void Solid;
	return <div>{count && <span />}</div>;
}
`
	solid_eq_bag := _lint_tsx(solid_eq_src, &rules_only, alloc)
	defer diag.bag_destroy(&solid_eq_bag)
	testing.expect_value(t, _count_code(&solid_eq_bag, lint_core.DIAG_X_LINT_REACT_NO_LEAKED_CONDITIONAL_RENDERING), 0)

	// 3. Vue JSX `.tsx` -> 0 X14811 diagnostics (both rule-only and default rule sets).
	vue_src := `
import { defineComponent, ref } from "vue";
export const Counter = defineComponent(() => {
	const count = ref(0);
	const n: number = count.value;
	return () => <div>{n && <span />}</div>;
});
`
	vue_bag1 := _lint_tsx(vue_src, &rules_only, alloc)
	defer diag.bag_destroy(&vue_bag1)
	testing.expect_value(t, _count_code(&vue_bag1, lint_core.DIAG_X_LINT_REACT_NO_LEAKED_CONDITIONAL_RENDERING), 0)

	vue_bag2 := _lint_tsx(vue_src, &rules_default, alloc)
	defer diag.bag_destroy(&vue_bag2)
	testing.expect_value(t, _count_code(&vue_bag2, lint_core.DIAG_X_LINT_REACT_NO_LEAKED_CONDITIONAL_RENDERING), 0)

	// 4. File importing BOTH "react" and another helper (even a non-React framework helper) MUST still check normally.
	mixed_src := `
import { useState } from "react";
import { createRouter } from "vue-router";
declare function Badge(): any;
export function Mixed(count: number) {
	void useState;
	void createRouter;
	return <div>{count && <Badge />}</div>;
}
`
	mixed_bag := _lint_tsx(mixed_src, &rules_only, alloc)
	defer diag.bag_destroy(&mixed_bag)
	testing.expect_value(t, _count_code(&mixed_bag, lint_core.DIAG_X_LINT_REACT_NO_LEAKED_CONDITIONAL_RENDERING), 1)
}

@(test)
test_react_no_leaked_cond_ts_wrapper_unwrapping :: proc(t: ^testing.T) {
	alloc := context.allocator
	rules := _only_rule(.React_No_Leaked_Conditional_Rendering)

	// Outer TS assertion / non-null / satisfies wrappers around `&&` MUST be unwrapped and caught.
	bad_src := `
declare function Badge(): any;
export function WrappedBad(count: number, flag: boolean) {
	return (
		<div>
			{(count && <Badge />) as any}
			{(count && <Badge />)!}
			{(count && <Badge />) satisfies any}
			{((count && <Badge />)! as any)}
			{flag && ((count && <Badge />) as any)}
		</div>
	);
}
`
	bad_bag := _lint_tsx(bad_src, &rules, alloc)
	defer diag.bag_destroy(&bad_bag)
	testing.expect_value(t, _count_code(&bad_bag, lint_core.DIAG_X_LINT_REACT_NO_LEAKED_CONDITIONAL_RENDERING), 5)

	fixed, changed := _apply_fixes(bad_src, &bad_bag, .Include_Suggestions, alloc)
	defer if changed {
		delete(fixed, alloc)
	}
	testing.expect(t, changed)
	testing.expect(t, strings.contains(fixed, "{(Boolean(count) && <Badge />) as any}"))
	testing.expect(t, strings.contains(fixed, "{(Boolean(count) && <Badge />)!}"))
	testing.expect(t, strings.contains(fixed, "{(Boolean(count) && <Badge />) satisfies any}"))

	// LHS-level TS assertion (e.g. `(count as unknown as boolean) && <Badge />`) MUST NOT be unwrapped -> 0 FP!
	safe_src := `
declare function Badge(): any;
export function WrappedSafe(count: number) {
	return (
		<div>
			{(count as unknown as boolean) && <Badge />}
			{((count as unknown) as boolean) && <Badge />}
		</div>
	);
}
`
	safe_bag := _lint_tsx(safe_src, &rules, alloc)
	defer diag.bag_destroy(&safe_bag)
	testing.expect_value(t, _count_code(&safe_bag, lint_core.DIAG_X_LINT_REACT_NO_LEAKED_CONDITIONAL_RENDERING), 0)
}
