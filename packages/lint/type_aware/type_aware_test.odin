#+vet explicit-allocators
package lint_type_aware

import "core:mem"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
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
	//    `true`, `false`, `0`, `"hi"`, `null`, `undefined`, and `obj` (7 diagnostics; `!true` types as `boolean`).
	only_unnecessary := _only_rule(.Ts_No_Unnecessary_Condition)
	bag_only := _lint_ts(src, &only_unnecessary, alloc)
	defer diag.bag_destroy(&bag_only)
	testing.expect_value(t, _count_code(&bag_only, lint_core.DIAG_X_LINT_TS_NO_UNNECESSARY_CONDITION), 7)
}
